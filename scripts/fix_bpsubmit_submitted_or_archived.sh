#!/bin/bash
set -euo pipefail

# Description: This script fixes files of a dataset folder that are stuck in
# the ingestion pipeline, based on the last event of each file:
#   uploaded             re-ingest the file
#   submitted, archived  add an "uploaded" event to the file event log,
#                        then re-ingest the file
#   error, registered    check the s3inbox: files still in the inbox get an
#                        "uploaded" event and are re-ingested.
#                        error files no longer in the inbox are marked as
#                        removed (mark_files_removed.sh); registered files no
#                        longer in the inbox are listed and left as they are
#                        (the upload never finished, ask for a re-upload)
# By default all five states are handled; -s selects some of them.
# PRIVATE and LANDING_PAGE files are skipped.

binpath="$(dirname "$0")"

all_states="uploaded,submitted,archived,error,registered"
inbox_buckets="inbox inbox-2024-01"
S3CMD_CONFIG_INBOX="${S3CMD_CONFIG_INBOX:-$HOME/.sda/s3cmd-bp-master-inbox.conf}"

usage="Usage: $0 -u <user_id> -d <dataset_folder> [-s <states>] [-b <inbox_buckets>] [-n]
  -s   comma-separated states to fix, any of: $all_states
       (default: all of them)
  -b   space-separated inbox buckets checked for error and registered files
       (default: \"$inbox_buckets\")
  -n   do not overwrite <dataset_folder>.userfiles.txt, reuse the existing one

Each step asks for confirmation; answering no skips it and goes on to the
next one. For error and registered files the s3inbox is listed first (s3cmd
config: \$S3CMD_CONFIG_INBOX, default \$HOME/.sda/s3cmd-bp-master-inbox.conf):
files still in the inbox are re-ingested; error files no longer in the inbox
are marked as removed by mark_files_removed.sh, which checks the inbox again
and asks for confirmation; registered files no longer in the inbox are only
listed."

USER_ID=""
DATASET_FOLDER=""
states="$all_states"
no_overwrite_userfile=false

while getopts "u:d:s:b:n" opt; do
    case $opt in
        u) USER_ID="$OPTARG" ;;
        d) DATASET_FOLDER="$OPTARG" ;;
        s) states="$OPTARG" ;;
        b) inbox_buckets="$OPTARG" ;;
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

# Ask for confirmation; returns 0 for yes.
function confirm() {
    read -p "$1 (y/n) " -r
    echo    # move to a new line
    [[ $REPLY =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Re-ingest the files listed (one file ID per line) in $2; $1 is their state.
# Files that are not "uploaded" first get an "uploaded" event.
function reingest() {
    local state="$1"
    local fileidlist_file="$2"
    local num_files i fileid
    num_files=$(wc -l < "$fileidlist_file" | tr -d " ")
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

# List the inbox once: paths relative to the user's folder, e.g.
# DATASET_X/IMAGES/IMAGE_Y/image-level-0.dcm.c4gh, written to $inbox_paths_file.
inbox_paths_file="$DATASET_FOLDER.inbox_paths.txt"
inbox_listed=false
function list_inbox() {
    local bucket prefix listing
    [ "$inbox_listed" = true ] && return 0
    if [ ! -f "$S3CMD_CONFIG_INBOX" ]; then
        echo "Error: s3cmd config $S3CMD_CONFIG_INBOX not found (set S3CMD_CONFIG_INBOX)" >&2
        return 1
    fi
    : > "$inbox_paths_file"
    for bucket in $inbox_buckets; do
        prefix="s3://$bucket/${USER_ID//@/_}/"
        if ! listing=$(s3cmd -c "$S3CMD_CONFIG_INBOX" ls -r "$prefix$DATASET_FOLDER/" < /dev/null 2>&1); then
            echo "Error: could not list $prefix$DATASET_FOLDER/:" >&2
            echo "$listing" | sed 's/^/  /' >&2
            return 1
        fi
        # "DATE TIME SIZE s3://bucket/user/path": keep the path after the user prefix
        echo "$listing" | awk -v p="$prefix" '{ i = index($0, p); if (i > 0) print substr($0, i + length(p)) }' >> "$inbox_paths_file"
    done
    echo "Inbox: $(grep -c . "$inbox_paths_file" || true) objects under $DATASET_FOLDER/ in $inbox_buckets"
    inbox_listed=true
}

# Fix the files of one state, listed in $2 as "file_id|path" lines.
function fix_state() {
    local state="$1"
    local filelist_file="$2"
    local num_files num_in num_gone
    if [ ! -s "$filelist_file" ]; then
        echo "No files found in $state status for dataset folder $DATASET_FOLDER."
        return 0
    fi
    num_files=$(wc -l < "$filelist_file" | tr -d " ")
    cut -d'|' -f1 "$filelist_file" > "t1.$state.fileidlist.txt"

    case "$state" in
    uploaded|submitted|archived)
        if [ "$state" = "uploaded" ]; then
            echo "Found $num_files files in uploaded status. Re-ingesting them."
        else
            echo "Found $num_files files in $state status. Updating their status to uploaded and re-ingesting them."
        fi
        if ! confirm "Do you want to proceed with the $state files?"; then
            echo "Skipping the $state files."
            return 0
        fi
        reingest "$state" "t1.$state.fileidlist.txt"
        ;;
    error|registered)
        echo "Found $num_files files in $state status. Checking which of them are still in the s3inbox."
        if ! list_inbox; then
            echo "Warning: skipping the $state files, the inbox could not be checked." >&2
            return 0
        fi
        awk -F'|' 'FILENAME == ARGV[1] { inbox[$0] = 1; next } ($2 in inbox) { print $1 }' \
            "$inbox_paths_file" "$filelist_file" > "t1.$state.in_inbox.fileidlist.txt"
        awk -F'|' 'FILENAME == ARGV[1] { inbox[$0] = 1; next } !($2 in inbox)' \
            "$inbox_paths_file" "$filelist_file" > "t1.$state.not_in_inbox.txt"
        num_in=$(grep -c . "t1.$state.in_inbox.fileidlist.txt" || true)
        num_gone=$(grep -c . "t1.$state.not_in_inbox.txt" || true)
        echo "$num_in of the $num_files $state files are still in the inbox, $num_gone are not."

        if [ "$num_in" -gt 0 ]; then
            echo "Still in the inbox (t1.$state.in_inbox.fileidlist.txt):"
            awk -F'|' 'FILENAME == ARGV[1] { s[$1] = 1; next } ($1 in s) { print "  " $2 }' \
                "t1.$state.in_inbox.fileidlist.txt" "$filelist_file" | head -10
            if [ "$num_in" -gt 10 ]; then echo "  ..."; fi
            if confirm "Add an uploaded event to these $num_in $state files and re-ingest them?"; then
                reingest "$state" "t1.$state.in_inbox.fileidlist.txt"
            else
                echo "Skipping the $state files that are in the inbox."
            fi
        fi

        if [ "$num_gone" -gt 0 ]; then
            if [ "$state" = "error" ]; then
                echo "Marking the $num_gone error files that are no longer in the s3inbox as removed."
                cut -d'|' -f1 "t1.$state.not_in_inbox.txt" > "t1.$state.not_in_inbox.fileidlist.txt"
                if ! "$binpath/mark_files_removed.sh" -u "$USER_ID" -d "$DATASET_FOLDER" -s error \
                        -f "t1.$state.not_in_inbox.fileidlist.txt" -inbox-buckets "$inbox_buckets" -skip-in-inbox; then
                    echo "Warning: marking the error files as removed failed; see above." >&2
                fi
            else
                echo "Not in the inbox, left as they are; the upload did not finish, ask for a re-upload (t1.$state.not_in_inbox.txt):"
                awk -F'|' '{ print "  " $2 }' "t1.$state.not_in_inbox.txt" | head -10
                if [ "$num_gone" -gt 10 ]; then echo "  ..."; fi
            fi
        fi
        ;;
    esac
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
    # the trailing "/" keeps the prefix match inside this folder (DATASET_X must not match DATASET_X2)
    if ! "$binpath/query_userfiles.sh" -u "$USER_ID" -d "$DATASET_FOLDER/" > "$tmp_userfile"; then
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
        | awk -F'|' -v s="$state" -v OFS='|' '$4 == s { print $1, $2 }' > "t1.$state.filelist.txt"
    fix_state "$state" "t1.$state.filelist.txt"
done
