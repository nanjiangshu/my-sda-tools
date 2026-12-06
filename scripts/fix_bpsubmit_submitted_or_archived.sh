#!/bin/bash
set -euo pipefail

# Description: This script fixes files of a dataset folder that are stuck in
# the ingestion pipeline, based on the last event of each file:
#   uploaded                   re-ingest the file
#   submitted, archived, error add an "uploaded" event to the file event log,
#                              then re-ingest the file
# By default all four states are handled; -s selects some of them.
# PRIVATE and LANDING_PAGE files are skipped.

binpath="$(dirname "$0")"

all_states="uploaded,submitted,archived,error"

usage="Usage: $0 -u <user_id> -d <dataset_folder> [-s <states>] [-n]
  -s   comma-separated states to fix, any of: $all_states
       (default: all of them)
  -n   do not overwrite <dataset_folder>.userfiles.txt, reuse the existing one

Each state is handled separately and asks for confirmation; answering no skips
that state and goes on to the next one."

USER_ID=""
DATASET_FOLDER=""
states="$all_states"
no_overwrite_userfile=false

while getopts "u:d:s:n" opt; do
    case $opt in
        u) USER_ID="$OPTARG" ;;
        d) DATASET_FOLDER="$OPTARG" ;;
        s) states="$OPTARG" ;;
        n) no_overwrite_userfile=true ;;
        *) echo "$usage"; exit 1 ;;
    esac
done

if [ -z "${USER_ID:-}" ] || [ -z "${DATASET_FOLDER:-}" ]; then
    echo "$usage"
    exit 1
fi

# validate the states and drop duplicates, keeping the order given
selected_states=""
for state in $(echo "$states" | tr ',' ' '); do
    case ",$all_states," in
        *",$state,"*) ;;
        *) echo "Error: unknown state '$state', must be one of: $all_states" >&2; exit 1 ;;
    esac
    case " $selected_states " in
        *" $state "*) ;;
        *) selected_states="$selected_states $state" ;;
    esac
done
if [ -z "$selected_states" ]; then
    echo "Error: no state given with -s" >&2
    exit 1
fi

# Fix the files of one state, listed (one file ID per line) in $2.
# uploaded files are only re-ingested; the others first get an "uploaded" event.
function fix_state() {
    local state="$1"
    local fileidlist_file="$2"
    local num_files i fileid
    if [ ! -s "$fileidlist_file" ]; then
        echo "No files found in $state status for dataset folder $DATASET_FOLDER."
        return 0
    fi
    num_files=$(wc -l < "$fileidlist_file" | tr -d " ")
    if [ "$state" = "uploaded" ]; then
        echo "Found $num_files files in uploaded status. Re-ingesting them."
    else
        echo "Found $num_files files in $state status. Updating their status to uploaded and re-ingesting them."
    fi
    read -p "Do you want to proceed with the $state files? (y/n) " -r
    echo    # move to a new line
    if [[ ! $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]; then
        echo "Skipping the $state files."
        return 0
    fi

    i=1
    for fileid in $(cat "$fileidlist_file"); do
        echo "Processed $state file $i/$num_files: $fileid"
        if [ "$state" != "uploaded" ]; then
            "$binpath/addevent_fileeventlog_with_fileid.sh" "$fileid" uploaded
        fi
        sda-admin file ingest -fileid "$fileid"
        i=$((i + 1))
    done
}

if [ "$no_overwrite_userfile" = true ]; then
    if [ ! -f "$DATASET_FOLDER.userfiles.txt" ]; then
        echo "Error: $DATASET_FOLDER.userfiles.txt not found, run without -n first." >&2
        exit 1
    fi
    echo "Using existing userfile: $DATASET_FOLDER.userfiles.txt"
else
    # write to a temp file first so a failed query does not clobber the existing userfile
    tmp_userfile="$DATASET_FOLDER.userfiles.txt.tmp"
    if ! "$binpath/query_userfiles.sh" -u "$USER_ID" -d "$DATASET_FOLDER" > "$tmp_userfile"; then
        echo "Error: query_userfiles.sh failed:" >&2
        cat "$tmp_userfile" >&2
        rm -f "$tmp_userfile"
        exit 1
    fi
    mv "$tmp_userfile" "$DATASET_FOLDER.userfiles.txt"
fi

echo "States to fix:$selected_states"
for state in $selected_states; do
    # grep exits 1 when no line is left after filtering; with pipefail that would abort the script
    { grep -iv "private\|landing" "$DATASET_FOLDER.userfiles.txt" || true; } \
        | awk -F'|' -v s="$state" '$4 == s { print $1 }' > "t1.$state.fileidlist.txt"
    fix_state "$state" "t1.$state.fileidlist.txt"
done
