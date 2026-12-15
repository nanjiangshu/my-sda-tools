#!/bin/bash

# This script logs in to the mongodb of the GDI deployment.
# The password is never put on a command line (where `ps` shows it, locally and
# in the pod): mongosh prompts for it. When a clipboard tool is available, the
# password is copied to the clipboard so it can be pasted at the prompt.
set -euo pipefail

MONGO_INITDB_ROOT_USERNAME=$(kubectl -n gdi-prod get secret mongodb-admin-af-beacon -o jsonpath="{.data.username}" | base64 --decode)

copy_password() {
    local password
    password=$(kubectl -n gdi-prod get secret mongodb-admin-af-beacon -o jsonpath="{.data.password}" | base64 --decode) || return 1
    [[ -n "$password" ]] || return 1
    if command -v pbcopy >/dev/null 2>&1; then
        printf '%s' "$password" | pbcopy && trap 'printf "" | pbcopy' EXIT
    elif command -v wl-copy >/dev/null 2>&1; then
        printf '%s' "$password" | wl-copy && trap 'wl-copy --clear' EXIT
    elif command -v xclip >/dev/null 2>&1; then
        printf '%s' "$password" | xclip -selection clipboard && trap 'printf "" | xclip -selection clipboard' EXIT
    else
        return 1
    fi
}

if copy_password; then
    echo "The MongoDB password is in your clipboard; paste it at the prompt (it is cleared when mongosh exits)."
else
    echo "Get the MongoDB password with:"
    echo "  kubectl -n gdi-prod get secret mongodb-admin-af-beacon -o jsonpath='{.data.password}' | base64 --decode"
fi

kubectl -n gdi-prod exec -it mongodb-0 -- mongosh \
  -u "$MONGO_INITDB_ROOT_USERNAME" \
  -p \
  --authenticationDatabase admin \
  beacon
