#!/bin/bash
set -euo pipefail

# Description: This script fixes files stuck in submitted and archived status

binpath="$(dirname "$0")"

usage="Usage: $0 -u <user_id> -d <dataset_folder> [-n]
  -n   do not overwrite <dataset_folder>.userfiles.txt, reuse the existing one"

USER_ID=""
DATASET_FOLDER=""
no_overwrite_userfile=false

while getopts "u:d:n" opt; do
    case $opt in
        u) USER_ID="$OPTARG" ;;
        d) DATASET_FOLDER="$OPTARG" ;;
        n) no_overwrite_userfile=true ;;
        *) echo "$usage"; exit 1 ;;
    esac
done

if [ -z "${USER_ID:-}" ] || [ -z "${DATASET_FOLDER:-}" ]; then
    echo "$usage"
    exit 1
fi

function fix_uploaded() {
    local fileidlist_file="$1"
    if [ ! -s "$fileidlist_file" ]; then
        echo "No files found in uploaded status for dataset folder $DATASET_FOLDER."
        return 0
    fi
    num_files=$(wc -l < "$fileidlist_file" | tr -d " ")
    echo "Found $num_files files in uploaded status. Re-ingesting them."
    # do you want to proceed?
    read -p "Do you want to proceed? (y/n) " -r
    echo    # move to a new line
    if [[ ! $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]; then
        echo "Aborting."
        exit 0
    fi

    ((i=1))
    for fileid in $(cat "$fileidlist_file"); do
        echo "Processed file $i/$num_files: $fileid"
        sda-admin file ingest -fileid "$fileid"
        i=$((i + 1))
    done
}

function fix_submitted_or_archived() {
    local fileidlist_file="$1"
    if [ ! -s "$fileidlist_file" ]; then
        echo "No files found in submitted or archived status for dataset folder $DATASET_FOLDER."
        return 0
    fi
    num_files=$(wc -l < "$fileidlist_file" | tr -d " ")
    echo "Found $num_files files in submitted or archived status. Updating their status to uploaded and re-ingesting them."
    # do you want to proceed?
    read -p "Do you want to proceed? (y/n) " -r
    echo    # move to a new line
    if [[ ! $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]; then
        echo "Aborting."
        exit 0
    fi

    # 2. Loop through the combined list
    ((i=1))
    for fileid in $(cat "$fileidlist_file"); do
        echo "Processed file $i/$num_files: $fileid"
        "$binpath/addevent_fileeventlog_with_fileid.sh" "$fileid" uploaded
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

# grep exits 1 when no line is left after filtering; with pipefail that would abort the script
{ grep -iv "private\|landing" "$DATASET_FOLDER.userfiles.txt" || true; } | awk -F'|' '$4 ~ /^(submitted|archived)$/ { print $1 }' > t1.submitted_or_archived.fileidlist.txt
{ grep -iv "private\|landing" "$DATASET_FOLDER.userfiles.txt" || true; } | awk -F'|' '$4 ~ /^(uploaded)$/ { print $1 }' > t1.uploaded.fileidlist.txt

fix_uploaded t1.uploaded.fileidlist.txt
fix_submitted_or_archived t1.submitted_or_archived.fileidlist.txt
