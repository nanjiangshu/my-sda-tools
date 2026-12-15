#!/bin/bash

# This script logs in to the mongodb of the GDI deployment.
# The password is never put on a command line (where `ps` shows it, locally and
# in the pod): mongosh prompts for it. When a clipboard tool is available, the
# password is copied to the clipboard so it can be pasted at the prompt.
set -euo pipefail

MONGO_INITDB_ROOT_USERNAME=$(kubectl -n gdi-prod get secret mongodb-admin-af-beacon -o jsonpath="{.data.username}" | base64 --decode)

clip_password=""
clip_tool=""

# Clear the clipboard at exit, but only if it still holds the password (the
# user may have copied something else during the session).
clear_clipboard() {
    [[ -n "$clip_password" ]] || return 0
    case "$clip_tool" in
        pbcopy)  [[ "$(pbpaste 2>/dev/null)" == "$clip_password" ]] && printf '' | pbcopy ;;
        wl-copy) [[ "$(wl-paste -n 2>/dev/null)" == "$clip_password" ]] && wl-copy --clear ;;
        xclip)   [[ "$(xclip -o -selection clipboard 2>/dev/null)" == "$clip_password" ]] && printf '' | xclip -selection clipboard ;;
    esac
    return 0
}

copy_password() {
    local password
    password=$(kubectl -n gdi-prod get secret mongodb-admin-af-beacon -o jsonpath="{.data.password}" | base64 --decode) || return 1
    [[ -n "$password" ]] || return 1
    if command -v pbcopy >/dev/null 2>&1 && command -v pbpaste >/dev/null 2>&1; then
        clip_tool=pbcopy
        printf '%s' "$password" | pbcopy || return 1
    elif [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-copy >/dev/null 2>&1 && command -v wl-paste >/dev/null 2>&1; then
        clip_tool=wl-copy
        printf '%s' "$password" | wl-copy || return 1
    elif [[ -n "${DISPLAY:-}" ]] && command -v xclip >/dev/null 2>&1; then
        clip_tool=xclip
        printf '%s' "$password" | xclip -selection clipboard || return 1
    else
        return 1
    fi
    clip_password="$password"
    trap clear_clipboard EXIT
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
