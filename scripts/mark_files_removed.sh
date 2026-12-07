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
# Typical use: rows of an abandoned upload whose files were deleted from the
# inbox, e.g. the 20262 "error" files of DATASET_NPICbpLIV7.
#
# Before changing anything, the selected files are written to
# <folder>.<event>.<timestamp>.selected.txt (id|path|last_event), so the
# change can be traced and, if needed, undone.

target="bp-prod"
user_id=""
dataset_folder=""
states="error"
event="removed"
fileid_list=""
dry_run=false
assume_yes=false

usage="Usage: $0 -u <user_id> -d <dataset_folder> [options]
OPTIONS:
    -u <user_id>         submission user
    -d <dataset_folder>  dataset folder, e.g. DATASET_NPICbpLIV7
    -s <states>          comma-separated last events to select (default: error)
    -e <event>           event to add: removed or disabled (default: removed)
    -f <fileid_list>     only files whose ID is listed in this file (one per line)
    -target <target>     fega-staging, fega-prod, bp-staging or bp-prod (default: bp-prod)
    -n                   dry run: show what would be changed, change nothing
    -y                   do not ask for confirmation
"

while [[ $# -gt 0 ]]; do
    case $1 in
        -u) user_id="$2"; shift 2 ;;
        -d) dataset_folder="$2"; shift 2 ;;
        -s) states="$2"; shift 2 ;;
        -e) event="$2"; shift 2 ;;
        -f) fileid_list="$2"; shift 2 ;;
        -target) target="$2"; shift 2 ;;
        -n) dry_run=true; shift ;;
        -y) assume_yes=true; shift ;;
        -h|--help) echo "$usage"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; echo "$usage" >&2; exit 1 ;;
    esac
done

case $target in
    fega-staging) namespace="fega-staging"; service="svc/fega-staging-sda-postgres-rw" ;;
    fega-prod)    namespace="fega-prod";    service="svc/fega-prod-sda-postgres-rw" ;;
    bp-staging)   namespace="sda-staging";  service="svc/cnpg-sda-staging-rw" ;;
    bp-prod)      namespace="sda-prod";     service="svc/postgres-cluster-rw" ;;
    *) echo "Unknown target environment: $target" >&2; echo "$usage" >&2; exit 1 ;;
esac

if [ -z "$user_id" ] || [ -z "$dataset_folder" ]; then
    echo "$usage" >&2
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

# file ID filter: a VALUES list built from validated UUIDs
fileid_values=""
if [ -n "$fileid_list" ]; then
    if [ ! -s "$fileid_list" ]; then
        echo "Error: file ID list '$fileid_list' not found or empty" >&2; exit 1
    fi
    while read -r fid || [ -n "$fid" ]; do
        fid=$(echo "$fid" | tr -d '[:space:]')
        [ -z "$fid" ] && continue
        if [[ ! $fid =~ ^[0-9a-fA-F-]{36}$ ]]; then
            echo "Error: invalid file ID '$fid' in $fileid_list" >&2; exit 1
        fi
        fileid_values="${fileid_values:+$fileid_values,}('$fid'::uuid)"
    done < "$fileid_list"
    if [ -z "$fileid_values" ]; then
        echo "Error: no file IDs in $fileid_list" >&2; exit 1
    fi
fi

run_psql() {
    kubectl -n "$namespace" exec -i "$service" -c postgres -- \
        psql -X -q -tA -v ON_ERROR_STOP=1 -U postgres -d sda \
        -v user="$user_id" -v folder="$dataset_folder/" -v states="$states" -v event="$event" "$@"
}

# SQL that fills the temp table "sel" with the files to change
select_sql="
CREATE TEMP TABLE sel ON COMMIT DROP AS
SELECT f.id, f.submission_file_path, f.last_event
FROM sda.files f
WHERE f.submission_user = :'user'
  AND f.submission_file_path COLLATE \"C\" >= :'folder'
  AND f.submission_file_path COLLATE \"C\" < :'folder' || chr(1114111)
  AND f.last_event = ANY (string_to_array(:'states', ','))
  AND NOT EXISTS (SELECT 1 FROM sda.file_dataset fd WHERE fd.file_id = f.id)
  ${fileid_values:+AND f.id IN (SELECT v.id FROM (VALUES $fileid_values) AS v(id))};
"

timestamp=$(date +%Y%m%d_%H%M%S)
selected_file="$dataset_folder.$event.$timestamp.selected.txt"

echo "Target:  $target ($namespace $service)"
echo "User:    $user_id"
echo "Folder:  $dataset_folder"
echo "States:  $states -> $event"
[ -n "$fileid_list" ] && echo "Limited to the file IDs in $fileid_list"

# the event must be a known file event ("removed" needs schema version 26 or later)
event_known=$(echo "SELECT count(*) FROM sda.file_events WHERE title = :'event';" | run_psql) \
    || { echo "Error: database query failed" >&2; exit 1; }
if [ "$event_known" != "1" ]; then
    echo "Error: '$event' is not in sda.file_events on $target (the 'removed' event needs schema version 26 or later)" >&2
    exit 1
fi

# 1. list the selected files (read only, rolled back)
if ! run_psql > "$selected_file" <<EOF
BEGIN;
$select_sql
SELECT id || '|' || submission_file_path || '|' || last_event FROM sel ORDER BY submission_file_path;
ROLLBACK;
EOF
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

if [ "$dry_run" = true ]; then
    echo "Dry run: nothing changed."
    exit 0
fi

if [ "$assume_yes" != true ]; then
    read -p "Add a '$event' event and set last_event='$event' for these $num_selected files? (y/n) " -r
    echo
    if [[ ! $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]; then
        echo "Aborted; nothing changed."
        exit 0
    fi
fi

# 2. change them in one transaction; the selection is re-run inside it, and
# the transaction is rolled back if its size differs from what was confirmed
result=$(run_psql -v expected="$num_selected" <<EOF
BEGIN;
$select_sql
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
) || { echo "Error: update failed, the transaction was rolled back" >&2; exit 1; }

case $result in
    "updated $num_selected")
        echo "Done: $num_selected files now have last_event '$event'." ;;
    mismatch*)
        echo "Error: the selection changed to ${result#mismatch } files since it was listed; nothing changed. Run again." >&2
        exit 1 ;;
    *)
        echo "Error: unexpected result: $result" >&2
        exit 1 ;;
esac
