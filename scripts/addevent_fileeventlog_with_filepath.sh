#!/bin/bash
set -euo pipefail

# Adds a new file_event_log entry of <event_type> for the file whose
# submission_file_path is exactly <filepath> (optionally only for
# <submission_user>), in bp-prod. The user_id of the entry is the file's
# submission_user. It refuses unless exactly one file matches.

usage="Usage: $0 <filepath> <event_type> [submission_user]"
if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    echo "$usage"
    exit 1
fi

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
    echo "More than one file has this path; give the submission_user, or use addevent_fileeventlog_with_fileid.sh:" >&2
    printf '%s\n' "$matches" >&2
    exit 1
fi
file_id=${matches%%|*}

echo "Logging event '$event_type' for file: $matches"

# Note: we omit success and started_at to let the DB defaults handle them
inserted=$(psql_on "$service_rw" -v f="$file_id" -v e="$event_type" <<'SQL'
INSERT INTO sda.file_event_log (file_id, event, user_id)
SELECT id, :'e', submission_user
FROM sda.files
WHERE id = :'f'
RETURNING id;
SQL
)

if [ -z "$inserted" ]; then
    echo "Error: no event was inserted for file $file_id." >&2
    exit 1
fi
echo "Log entry $inserted created for event '$event_type' for file $file_id ($filepath)."
