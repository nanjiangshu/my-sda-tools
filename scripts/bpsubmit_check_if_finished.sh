#!/bin/bash

# This script checks if the dataset has been fully ingested by the big
# picture pipeline. It checks if all files are mapped to the dataset, and if all
# mapped files are synced to the s3 bucket.
# it works only for sda-prod for the moment, could be extended to sda-staging in the future

# add a flag "-no-overwrite" to prevent overwriting existing files

# Mode for a cache replaced through mktemp + mv: the old file's mode if it
# exists (as with a plain ">"), else the umask mode. mktemp itself makes 0600.
# stat -L reads the target of a symlink, not the link (777 on Linux), and
# the mode is capped at 0666: no execute, setuid/setgid or sticky bits.
cache_mode() {
    local m=""
    if [ -e "$1" ]; then
        m=$(stat -L -c %a "$1" 2>/dev/null) || m=$(stat -L -f %Lp "$1" 2>/dev/null) || m=""
    fi
    case "$m" in
        ''|*[!0-7]*) m=$(printf '%o' $((0666 & ~0$(umask)))) ;;
    esac
    printf '%o\n' $((0$m & 0666))
}

# arg parsing
no_overwrite=false
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -no-overwrite) no_overwrite=true ;;
        *) echo "Unknown parameter: $1"; exit 1 ;;
    esac
    shift
done

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
binpath="$SCRIPT_DIR"
S3CMD_CONFIG_SYNC="$HOME/.sda/s3cmd-bp-master-archive-s3a3_for_sync.conf"
S3CMD_CONFIG_PRIVATE="$HOME/.sda/s3cmd-bp-master-private.conf"
S3CMD_CONFIG_METADATA="$HOME/.sda/s3cmd-bp-master-metadata.conf"

# if file dataset_id.txt exists, read the DATASET_ID from it, and show a message
# and show a warning message if $DATASET_ID from the environment does not match the one in dataset_id.txt

if [[ -f "dataset_id.txt" ]]; then
    if [[ -n "$DATASET_ID" && "$DATASET_ID" != "$(cat dataset_id.txt)" ]]; then
        # show in yellow color
        echo -e "\e[33mWarning: DATASET_ID from the environment does not match the one in dataset_id.txt\e[0m"
    fi
    DATASET_ID=$(cat dataset_id.txt)
    echo "Read DATASET_ID from dataset_id.txt: $DATASET_ID"
fi

# == pre-requisites ==

current_folder_name=$(basename "$PWD")
if [[ "$current_folder_name" != "$DATASET_FOLDER" ]]; then
    echo "Error: Current directory '$current_folder_name' does not match expected dataset folder '$DATASET_FOLDER'. Please navigate to the correct directory and try again."
    exit 1
fi

if [[ -z "$DATASET_ID" ]]; then
    echo "Error: DATASET_ID is not set."
    exit 1
fi

if [[ -z "$USER_ID" ]]; then
    echo "Error: USER_ID is not set."
    exit 1
fi

if [[ -z "$DATASET_FOLDER" ]]; then
    echo "Error: DATASET_FOLDER is not set."
    exit 1
fi

# check if s3cmd config file exists
if [[ ! -f "$S3CMD_CONFIG_SYNC" ]]; then
    echo "Error: s3cmd config file not found at $S3CMD_CONFIG_SYNC"
    exit 1
fi

# == main process ==
echo -e "DATASET_ID:\t$DATASET_ID"
echo -e "USER_ID:\t$USER_ID"
echo -e "DATASET_FOLDER:\t$DATASET_FOLDER"

# Determine if the dataset is clinical or non-clinical based on the DATASET_FOLDER name
# if the dataset folder in the following format DATASET_036E159, it should be non-clinical, and otherwise clinical
if [[ "$DATASET_FOLDER" =~ ^DATASET_[0-9A-F]{7}$ ]]; then
    DATASET_TYPE="non-clinical"
else
    DATASET_TYPE="clinical"
fi
echo -e "DATASET_TYPE:\t$DATASET_TYPE"


# Run a command into a cache file: the output goes to a temp file that replaces
# the cache only when the command succeeds, so a failure never leaves an empty
# or truncated cache that later runs (-no-overwrite) would reuse.
# Usage: refresh_cache <outfile> <command> [args...]
refresh_cache() {
    local out="$1" tmp
    shift
    tmp=$(mktemp "$out.XXXXXX")
    if "$@" > "$tmp"; then
        # mktemp makes the file 0600; keep the mode the cache had
        chmod "$(cache_mode "$out")" "$tmp"
        mv "$tmp" "$out"
    else
        rm -f "$tmp"
        echo -e "\e[31mError: '$*' failed; $out was not updated\e[0m" >&2
        exit 1
    fi
}

# check if all files are mapped to the dataset, run command only when no_overwrite is false or the mapped file is empty
if [[ "$no_overwrite" = false || ! -s "$DATASET_FOLDER.mapped_stableids.txt" ]]; then
    refresh_cache "$DATASET_FOLDER.mapped_stableids.txt" bash "$binpath/get_file_stableids_from_datasetid.sh" "$DATASET_ID" -target bp-prod
fi

mkdir -p data
if [[ "$no_overwrite" = false || ! -s "data/${DATASET_FOLDER}-stableIDs.txt" ]]; then
    refresh_cache "data/${DATASET_FOLDER}-stableIDs.txt" bash "$binpath/get_stableid_filepath_list.sh" "$DATASET_FOLDER"
fi

numFileTotal=$(cat data/${DATASET_FOLDER}-stableIDs.txt | wc -l)


if [ ! -s "$DATASET_FOLDER.filelist.txt" ];then
    user_underscore=$(echo $USER_ID | tr '@' '_')
    bash $binpath/get_filelist_for_datasetfolder.sh -u $user_underscore $DATASET_FOLDER
fi
numFileInbox=$(cat $DATASET_FOLDER.filelist.txt | wc -l)

numMapped=$(cat $DATASET_FOLDER.mapped_stableids.txt | wc -l)

# check if all files are synced
# the trailing "/" keeps the listing inside this folder (not DATASET_FOLDER2...)
refresh_cache "$DATASET_FOLDER.syncedfile.txt" s3cmd -c "$S3CMD_CONFIG_SYNC" ls -r "s3://csc-sync-replacement.1/$DATASET_FOLDER/"
numSynced=$(cat $DATASET_FOLDER.syncedfile.txt | wc -l)

echo -e "NumFileTotal:\t$numFileTotal"
echo -e "NumFileInbox:\t$numFileInbox"
echo -e "NumMapped:\t$numMapped"
echo -e "NumSynced:\t$numSynced"

# check if mapped stable ids are the same as those in the file ${DATASET_FOLDER}-stableIDs.txt
map_tmpdir=$(mktemp -d)
trap 'rm -rf "$map_tmpdir"' EXIT
sort -u "$DATASET_FOLDER.mapped_stableids.txt" > "$map_tmpdir/map_1.txt"
awk '{print $1}' "data/${DATASET_FOLDER}-stableIDs.txt" | sort -u > "$map_tmpdir/map_2.txt"

if ! diff -q "$map_tmpdir/map_1.txt" "$map_tmpdir/map_2.txt" > /dev/null; then
    # show in red color
    echo -e "\e[31mstable ids in $DATASET_FOLDER.mapped_stableids.txt and ${DATASET_FOLDER}-stableIDs.txt differ\e[0m"
fi


# check private files in the private bucket

user_underscore=$(echo $USER_ID | tr '@' '_')
echo -e "\nListing private files in the bucket s3://metadata-2024-01"
s3cmd -c $S3CMD_CONFIG_PRIVATE ls -r  s3://metadata-2024-01/$user_underscore/$DATASET_ID/$DATASET_FOLDER/

# check landing page files if there are any
# if DATASET_TYPE is clinical but no landing pages are found, show a warning and with red color
echo -e "\nListing landing page files in the bucket s3://public-metadata/datasets/$DATASET_ID/"
s3cmd -c $S3CMD_CONFIG_METADATA ls -r  s3://public-metadata/datasets/$DATASET_ID/
if [[ "$DATASET_TYPE" == "clinical" ]]; then
    landing_page_count=$(s3cmd -c $S3CMD_CONFIG_METADATA ls -r  s3://public-metadata/datasets/$DATASET_ID/ | wc -l)
    if [[ "$landing_page_count" -eq 0 ]]; then
        echo -e "\e[31mWarning: No landing page files found for clinical dataset $DATASET_ID\e[0m"
    fi
fi
