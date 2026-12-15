#!/bin/bash
set -euo pipefail

# Deletes the latest file_event_log entry of <event_type> for the file whose
# submission_file_path is exactly <filepath> (optionally only for
# <submission_user>), in bp-prod.
# It refuses unless exactly one file matches, shows the entry to be deleted and
# asks for confirmation first (-y skips the question, e.g. in a batch run).

usage="Usage: $0 [-y] [--] <filepath> <event_type> [submission_user]
  -y   do not ask for confirmation before deleting
  --   end of options (for a filepath that starts with '-')"
assume_yes=false
# options come first; the first other argument, or "--", ends them
while [ "$#" -gt 0 ]; do
    case $1 in
        -y) assume_yes=true; shift ;;
        --) shift; break ;;
        -?*) echo "Unknown option: $1" >&2; echo "$usage"; exit 1 ;;
        *) break ;;
    esac
done
if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "$usage"
    exit 1
fi
# an option after the filepath (e.g. a trailing -y) would be taken as the
# event type or the submission user
for arg in "${@:2}"; do
    case $arg in
        -?*) echo "Error: options must come before the filepath ($arg)" >&2; echo "$usage" >&2; exit 1 ;;
    esac
done

filepath=$1
event_type=$2
user=${3:-}

namespace="sda-prod"
service_ro="svc/postgres-cluster-ro"
service_rw="svc/postgres-cluster-rw"

# Values are passed as psql variables (:'name'), which psql quotes.
psql_on() {
    local service=$1
    shift
    kubectl -n "$namespace" exec -i "$service" -c postgres -- \
        psql -X -q -v ON_ERROR_STOP=1 -U postgres -d sda -tA "$@"
}

matches=$(psql_on "$service_ro" -v p="$filepath" -v u="$user" <<'SQL'
SELECT id, submission_user, submission_file_path
FROM sda.files
WHERE submission_file_path = :'p'
  AND (:'u' = '' OR submission_user = :'u');
SQL
)

if [ -z "$matches" ]; then
    echo "No file has submission_file_path exactly '$filepath'${user:+ for user $user}." >&2
    exit 1
fi
if [ "$(printf '%s\n' "$matches" | wc -l)" -gt 1 ]; then
    echo "More than one file has this path; give the submission_user, or use delete_fileeventlog_with_fileid.sh:" >&2
    printf '%s\n' "$matches" >&2
    exit 1
fi
file_id=${matches%%|*}

entry=$(psql_on "$service_ro" -v f="$file_id" -v e="$event_type" <<'SQL'
SELECT id, file_id, event, started_at
FROM sda.file_event_log
WHERE file_id = :'f' AND event = :'e'
ORDER BY started_at DESC, id DESC
LIMIT 1;
SQL
)

if [ -z "$entry" ]; then
    echo "File $file_id has no '$event_type' event; nothing to delete." >&2
    exit 1
fi

echo "File: $matches"
echo "Entry to delete (id|file_id|event|started_at): $entry"
if [ "$assume_yes" = true ]; then
    echo "-y given: deleting without asking."
else
    if ! { : </dev/tty; } 2>/dev/null; then
        echo "Error: no terminal to ask for confirmation; pass -y to skip it." >&2
        exit 1
    fi
    if ! read -r -p "Delete this entry from $namespace? [y/N] " answer </dev/tty; then
        echo "Aborted (no answer)." >&2
        exit 1
    fi
    if [[ "$answer" != [yY] ]]; then
        echo "Aborted."
        exit 1
    fi
fi

deleted=$(psql_on "$service_rw" -v id="${entry%%|*}" <<'SQL'
DELETE FROM sda.file_event_log
WHERE id = :'id'
RETURNING id, file_id, event, started_at;
SQL
)
# the entry was chosen on the replica; it may be gone on the primary
if [ -z "$deleted" ]; then
    echo "Error: entry ${entry%%|*} was not deleted (no longer exists?)" >&2
    exit 1
fi
echo "Deleted: $deleted"
