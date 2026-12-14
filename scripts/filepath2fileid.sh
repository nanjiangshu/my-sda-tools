#!/bin/bash
set -euo pipefail

# Prints the file id(s) of the file(s) whose submission_file_path is exactly
# <filepath> (optionally only for <submission_user>), in bp-prod. With more
# than one match, every match is printed as id|submission_user and the exit
# status is 2.

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "$1" ]; then
    echo "Usage: $0 <filepath> [submission_user]" >&2
    exit 1
fi

filepath=$1
user=${2:-}

matches=$(kubectl -n sda-prod exec -i svc/postgres-cluster-ro -c postgres -- \
    psql -X -v ON_ERROR_STOP=1 -U postgres -d sda -tA -v p="$filepath" -v u="$user" <<'SQL'
SELECT id, submission_user
FROM sda.files
WHERE submission_file_path = :'p'
  AND (:'u' = '' OR submission_user = :'u')
ORDER BY created_at;
SQL
)

if [ -z "$matches" ]; then
    echo "No file has submission_file_path exactly '$filepath'." >&2
    exit 1
fi
if [ "$(printf '%s\n' "$matches" | wc -l)" -gt 1 ]; then
    echo "More than one file has this path:" >&2
    printf '%s\n' "$matches"
    exit 2
fi
printf '%s\n' "${matches%%|*}"
