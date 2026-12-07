#!/bin/bash
set -euo pipefail

# Mark files of a dataset folder as removed (or disabled) in the sda database:
# for every selected file, add an event to sda.file_event_log and set
# sda.files.last_event to the same event, all in one transaction.
#
# Files are selected by submission user, dataset folder and last event
# (default: error). Files mapped to a dataset are never touched.
# Use -f to restrict the selection to the file IDs listed in a file.
#
# A file is only marked when it does not exist in the s3inbox: the inbox
# buckets are listed under <user>/<dataset_folder>/ (with "@" in the user
# replaced by "_"), and if any selected file is still there the script stops
# without changing anything. With -skip-in-inbox those files are left as they
# are and only the others are marked. If an inbox bucket cannot be listed,
# the script stops.
#
# Typical use: rows of an abandoned upload whose files were deleted from the
# inbox, e.g. the 20262 "error" files of DATASET_NPICbpLIV7.
#
# Before changing anything, the selected files are written to
# <folder>.<event>.<timestamp>.selected.txt (id|path|last_event), so the
# change can be traced and, if needed, undone. Selected files found in the
# inbox are written to <folder>.<event>.<timestamp>.in_inbox.txt.

target="bp-prod"
user_id=""
dataset_folder=""
states="error"
event="removed"
fileid_list=""
inbox_buckets=""
skip_in_inbox=false
dry_run=false
assume_yes=false
S3CMD_CONFIG_INBOX="${S3CMD_CONFIG_INBOX:-$HOME/.sda/s3cmd-bp-master-inbox.conf}"

usage="Usage: $0 -u <user_id> -d <dataset_folder> [options]
OPTIONS:
    -u <user_id>            submission user
    -d <dataset_folder>     dataset folder, e.g. DATASET_NPICbpLIV7
    -s <states>             comma-separated last events to select (default: error)
    -e <event>              event to add: removed or disabled (default: removed)
    -f <fileid_list>        only files whose ID is listed in this file (one per line)
    -target <target>        fega-staging, fega-prod, bp-staging or bp-prod (default: bp-prod)
    -inbox-buckets <list>   inbox buckets to check, space separated
                            (default: \"inbox inbox-2024-01\" for bp-prod,
                            \"staging-inbox\" for bp-staging; required for other targets)
    -skip-in-inbox          leave files that are still in the inbox, mark only the others
                            (default: stop if any selected file is still in the inbox)
    -n                      dry run: show what would be changed, change nothing
    -y                      do not ask for confirmation
ENVIRONMENT:
    S3CMD_CONFIG_INBOX      s3cmd config for the inbox (default: \$HOME/.sda/s3cmd-bp-master-inbox.conf)
"

while [[ $# -gt 0 ]]; do
    case $1 in
        -u) user_id="$2"; shift 2 ;;
        -d) dataset_folder="$2"; shift 2 ;;
        -s) states="$2"; shift 2 ;;
        -e) event="$2"; shift 2 ;;
        -f) fileid_list="$2"; shift 2 ;;
        -target) target="$2"; shift 2 ;;
        -inbox-buckets) inbox_buckets="$2"; shift 2 ;;
        -skip-in-inbox) skip_in_inbox=true; shift ;;
        -n) dry_run=true; shift ;;
        -y) assume_yes=true; shift ;;
        -h|--help) echo "$usage"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; echo "$usage" >&2; exit 1 ;;
    esac
done

case $target in
    fega-staging) namespace="fega-staging"; service="svc/fega-staging-sda-postgres-rw"; default_buckets="" ;;
    fega-prod)    namespace="fega-prod";    service="svc/fega-prod-sda-postgres-rw";    default_buckets="" ;;
    bp-staging)   namespace="sda-staging";  service="svc/cnpg-sda-staging-rw";          default_buckets="staging-inbox" ;;
    bp-prod)      namespace="sda-prod";     service="svc/postgres-cluster-rw";          default_buckets="inbox inbox-2024-01" ;;
    *) echo "Unknown target environment: $target" >&2; echo "$usage" >&2; exit 1 ;;
esac
inbox_buckets="${inbox_buckets:-$default_buckets}"

if [ -z "$user_id" ] || [ -z "$dataset_folder" ]; then
    echo "$usage" >&2
    exit 1
fi
if [ -z "$inbox_buckets" ]; then
    echo "Error: no inbox bucket known for $target; give them with -inbox-buckets" >&2
    exit 1
fi
if [ ! -f "$S3CMD_CONFIG_INBOX" ]; then
    echo "Error: s3cmd config $S3CMD_CONFIG_INBOX not found (set S3CMD_CONFIG_INBOX)" >&2
    exit 1
fi
case $event in
    removed|disabled) ;;
    *) echo "Error: -e must be removed or disabled, not '$event'" >&2; exit 1 ;;
esac

# values end up in SQL through psql variables (:'name'), which quotes them;
# still reject anything that does not look like a user, folder or state name
if [[ ! $user_id =~ ^[A-Za-z0-9._@+-]+$ ]]; then
    echo "Error: invalid user ID '$user_id'" >&2; exit 1
fi
if [[ ! $dataset_folder =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: invalid dataset folder '$dataset_folder'" >&2; exit 1
fi
if [[ ! $states =~ ^[a-z_]+(,[a-z_]+)*$ ]]; then
    echo "Error: invalid states '$states'" >&2; exit 1
fi
case ",$states," in
    *",$event,"*) echo "Error: files already in state '$event' cannot be selected" >&2; exit 1 ;;
esac
for bucket in $inbox_buckets; do
    if [[ ! $bucket =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "Error: invalid bucket name '$bucket'" >&2; exit 1
    fi
done

# Print a SQL VALUES list of the UUIDs in file $1 (one per line); exit on a bad ID.
uuid_values() {
    local fid values=""
    while read -r fid || [ -n "$fid" ]; do
        fid=$(echo "$fid" | tr -d '[:space:]')
        [ -z "$fid" ] && continue
        if [[ ! $fid =~ ^[0-9a-fA-F-]{36}$ ]]; then
            echo "Error: invalid file ID '$fid' in $1" >&2; return 1
        fi
        values="${values:+$values,}('$fid'::uuid)"
    done < "$1"
    echo "$values"
}

# SQL that fills the temp table "sel" with the files to change;
# $1 is an optional VALUES list of file IDs to restrict the selection to
select_sql() {
    local id_filter=""
    [ -n "${1:-}" ] && id_filter="AND f.id IN (SELECT v.id FROM (VALUES $1) AS v(id))"
    cat <<EOF
CREATE TEMP TABLE sel ON COMMIT DROP AS
SELECT f.id, f.submission_file_path, f.last_event
FROM sda.files f
WHERE f.submission_user = :'user'
  AND f.submission_file_path COLLATE "C" >= :'folder'
  AND f.submission_file_path COLLATE "C" < :'folder' || chr(1114111)
  AND f.last_event = ANY (string_to_array(:'states', ','))
  AND NOT EXISTS (SELECT 1 FROM sda.file_dataset fd WHERE fd.file_id = f.id)
  $id_filter;
EOF
}

run_psql() {
    kubectl -n "$namespace" exec -i "$service" -c postgres -- \
        psql -X -q -tA -v ON_ERROR_STOP=1 -U postgres -d sda \
        -v user="$user_id" -v folder="$dataset_folder/" -v states="$states" -v event="$event" "$@"
}

fileid_values=""
if [ -n "$fileid_list" ]; then
    if [ ! -s "$fileid_list" ]; then
        echo "Error: file ID list '$fileid_list' not found or empty" >&2; exit 1
    fi
    fileid_values=$(uuid_values "$fileid_list")
    if [ -z "$fileid_values" ]; then
        echo "Error: no file IDs in $fileid_list" >&2; exit 1
    fi
fi

timestamp=$(date +%Y%m%d_%H%M%S)
selected_file="$dataset_folder.$event.$timestamp.selected.txt"
in_inbox_file="$dataset_folder.$event.$timestamp.in_inbox.txt"
to_mark_ids="$dataset_folder.$event.$timestamp.to_mark.fileids.txt"

echo "Target:  $target ($namespace $service)"
echo "User:    $user_id"
echo "Folder:  $dataset_folder"
echo "States:  $states -> $event"
echo "Inbox:   $inbox_buckets"
[ -n "$fileid_list" ] && echo "Limited to the file IDs in $fileid_list"

# the event must be a known file event ("removed" needs schema version 26 or later)
event_known=$(echo "SELECT count(*) FROM sda.file_events WHERE title = :'event';" | run_psql) \
    || { echo "Error: database query failed" >&2; exit 1; }
if [ "$event_known" != "1" ]; then
    echo "Error: '$event' is not in sda.file_events on $target (the 'removed' event needs schema version 26 or later)" >&2
    exit 1
fi

# 1. list the selected files (read only, rolled back)
if ! { echo "BEGIN;"; select_sql "$fileid_values"
       echo "SELECT id || '|' || submission_file_path || '|' || last_event FROM sel ORDER BY submission_file_path;"
       echo "ROLLBACK;"; } | run_psql > "$selected_file"
then
    echo "Error: database query failed" >&2
    exit 1
fi

num_selected=$(grep -c . "$selected_file" || true)
if [ "$num_selected" -eq 0 ]; then
    echo "No files selected; nothing to do."
    rm -f "$selected_file"
    exit 0
fi
echo "Selected $num_selected files, listed in $selected_file:"
awk -F'|' '{ print $3 }' "$selected_file" | sort | uniq -c | sed 's/^/  /'
awk -F'|' '{ n = split($2, p, "/"); print (n > 2 ? p[2] : "(top level)") }' "$selected_file" \
    | sed 's/^IMAGE_.*/IMAGE_*/' | sort | uniq -c | sed 's/^/  in /'
if [ -n "$fileid_list" ]; then
    num_listed=$(grep -c . "$fileid_list" || true)
    if [ "$num_listed" -ne "$num_selected" ]; then
        echo "Note: $fileid_list has $num_listed IDs; $((num_listed - num_selected)) of them are not selected (other user/folder/state, or mapped)."
    fi
fi

# 2. check that the selected files are not in the inbox
user_underscore="${user_id//@/_}"
inbox_paths=$(mktemp)
trap 'rm -f "$inbox_paths"' EXIT
for bucket in $inbox_buckets; do
    prefix="s3://$bucket/$user_underscore/"
    if ! listing=$(s3cmd -c "$S3CMD_CONFIG_INBOX" ls -r "$prefix$dataset_folder/" < /dev/null 2>&1); then
        echo "Error: could not list $prefix$dataset_folder/, so the inbox could not be checked; nothing changed:" >&2
        echo "$listing" | sed 's/^/  /' >&2
        exit 1
    fi
    # "DATE TIME SIZE s3://bucket/user/path": keep the path after the user prefix
    echo "$listing" | awk -v p="$prefix" '{ i = index($0, p); if (i > 0) print substr($0, i + length(p)) }' >> "$inbox_paths"
done
num_inbox_objects=$(grep -c . "$inbox_paths" || true)
awk -F'|' 'NR == FNR { inbox[$0] = 1; next } ($2 in inbox)' "$inbox_paths" "$selected_file" > "$in_inbox_file"
num_in_inbox=$(grep -c . "$in_inbox_file" || true)
echo "Inbox check: $num_inbox_objects objects under $dataset_folder/ in the inbox; $num_in_inbox of the selected files are among them."

if [ "$num_in_inbox" -gt 0 ]; then
    echo "Selected files still in the inbox, listed in $in_inbox_file:"
    head -5 "$in_inbox_file" | awk -F'|' '{ print "  " $2 " (" $3 ")" }'
    [ "$num_in_inbox" -gt 5 ] && echo "  ..."
    if [ "$skip_in_inbox" != true ]; then
        echo "Error: $num_in_inbox selected files still exist in the inbox; nothing changed. Use -skip-in-inbox to mark only the others." >&2
        exit 1
    fi
    echo "These $num_in_inbox files are left as they are (-skip-in-inbox)."
else
    rm -f "$in_inbox_file"
fi

# files to mark: the selected files that are not in the inbox
if [ -f "$in_inbox_file" ]; then
    awk -F'|' 'NR == FNR { skip[$1] = 1; next } !($1 in skip) { print $1 }' "$in_inbox_file" "$selected_file" > "$to_mark_ids"
else
    awk -F'|' '{ print $1 }' "$selected_file" > "$to_mark_ids"
fi
num_to_mark=$(grep -c . "$to_mark_ids" || true)
if [ "$num_to_mark" -eq 0 ]; then
    echo "No files left to mark; nothing changed."
    rm -f "$to_mark_ids"
    exit 0
fi

if [ "$dry_run" = true ]; then
    echo "Dry run: $num_to_mark files would be marked '$event'; nothing changed."
    rm -f "$to_mark_ids"
    exit 0
fi

if [ "$assume_yes" != true ]; then
    read -p "Add a '$event' event and set last_event='$event' for these $num_to_mark files? (y/n) " -r
    echo
    if [[ ! $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]; then
        echo "Aborted; nothing changed."
        rm -f "$to_mark_ids"
        exit 0
    fi
fi

# 3. change them in one transaction; the selection is re-run inside it,
# restricted to the files checked above, and the transaction is rolled back
# if its size differs from what was confirmed
to_mark_values=$(uuid_values "$to_mark_ids")
result=$({ echo "BEGIN;"; select_sql "$to_mark_values"; cat <<EOF
SELECT count(*) = :expected AS ok FROM sel \gset
\if :ok
INSERT INTO sda.file_event_log (file_id, event, user_id, message)
SELECT f.id, :'event', 'manual', json_build_object('user', f.submission_user, 'filepath', f.submission_file_path)
FROM sda.files f JOIN sel ON sel.id = f.id;
UPDATE sda.files f SET last_event = :'event' FROM sel WHERE sel.id = f.id;
SELECT 'updated ' || count(*) FROM sda.files f JOIN sel ON sel.id = f.id WHERE f.last_event = :'event';
COMMIT;
\else
SELECT 'mismatch ' || count(*) FROM sel;
ROLLBACK;
\endif
EOF
} | run_psql -v expected="$num_to_mark") || { echo "Error: update failed, the transaction was rolled back" >&2; exit 1; }
rm -f "$to_mark_ids"

case $result in
    "updated $num_to_mark")
        echo "Done: $num_to_mark files now have last_event '$event'." ;;
    mismatch*)
        echo "Error: the selection changed to ${result#mismatch } files since it was listed; nothing changed. Run again." >&2
        exit 1 ;;
    *)
        echo "Error: unexpected result: $result" >&2
        exit 1 ;;
esac
