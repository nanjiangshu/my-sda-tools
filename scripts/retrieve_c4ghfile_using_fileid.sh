#!/bin/bash
set -euo pipefail

# Configuration and Defaults
# The archive is spread over several S3 endpoints (s3a2 and s3a5), each with
# its own s3cmd config. Every archive bucket (archive.N, archive-YYYY-MM) on
# every endpoint is searched until the file is found.
default_s3cmdconfs=(
    "$HOME/.sda/s3cmd-bp-master-archive.conf"
    "$HOME/.sda/s3cmd-bp-master-archive-s3a5.conf"
)
s3cmdconfs=()
SCRIPT_PATH=$(dirname "$0")
outdir=.
mapfile=""

usage="
Usage: $0 [OPTIONS] <fileid1> [fileid2] ... [-mapfile MAPFILE]

Provide either fileids or a map file containing them.
The mapfile is a list of fileids and filepath, one per line.

Options:
  -h, --help         Show this help message and exit
  -s3cmdconf <path>  s3cmd configuration file of an archive endpoint; can be given
                     several times (default: ${default_s3cmdconfs[*]})
  -outdir <path>     Output directory (default: current directory)
  -mapfile <path>       Path to the map file (default: none)
"

# --- Function Definition (Must come BEFORE the loop) ---

RetrieveFile(){
    local fileid=$1
    if [[ -z "$fileid" ]]; then
        echo "Error: Empty file ID provided."
        return 1
    fi
    echo "--- Processing file ID: $fileid ---"

    # 1. Get the header.
    # Using 'if !' ensures that if the script fails, we can catch it manually
    # rather than having the whole script crash due to 'set -e'.
    if ! bash "$SCRIPT_PATH/get_header_using_fileid.sh" "$fileid" | xxd -r -p > "$tmpdir/$fileid.header.bin"; then
        echo "Error: Failed to retrieve or convert header for $fileid"
        return 1
    fi

    # 2. Find the file in the archive buckets of all endpoints and download it
    rm -f "$tmpdir/$fileid.newstorage"
    local i conf bucket found=""
    for i in "${!loc_confs[@]}"; do
        conf="${loc_confs[$i]}"
        bucket="${loc_buckets[$i]}"
        # exact key match ("ls" lists by prefix); </dev/null keeps s3cmd from
        # reading the mapfile loop's stdin
        if s3cmd -c "$conf" ls "s3://${bucket}/${fileid}" < /dev/null 2>/dev/null \
            | awk -v k="s3://${bucket}/${fileid}" '$NF == k {f = 1} END {exit !f}'; then
            echo "Found $fileid in s3://$bucket ($(basename "$conf"))"
            if s3cmd -c "$conf" get --force "s3://${bucket}/${fileid}" "$tmpdir/$fileid.newstorage" < /dev/null; then
                found="$bucket"
                break
            fi
            echo "Warning: download of $fileid from s3://$bucket failed, trying the other buckets"
        fi
    done

    if [[ -z "$found" ]]; then
        echo "Error: $fileid not found in any archive bucket (searched: ${searched_locations})"
        return 1
    fi

    # 4. Verify the file actually has content before proceeding
    if [ ! -s "$tmpdir/$fileid.newstorage" ]; then
        echo "Error: Retrieved file $fileid is empty (0 bytes)."
        return 1
    fi

    # 5. Concatenate and Decrypt
    cat "$tmpdir/$fileid.header.bin" "$tmpdir/$fileid.newstorage" > "$tmpdir/$fileid.c4gh"

    # Optional: Backup the encrypted combined file
    cp "$tmpdir/$fileid.c4gh" "$outdir/$fileid.bak.c4gh"

    echo "Decrypting $fileid..."
    if ! crypt4gh decrypt -s "$keyfile" -f "$tmpdir/$fileid.c4gh" ; then
        echo "Error: Decryption failed for $fileid. Check your passphrase or key."
        return 1
    fi
    mv "$tmpdir/$fileid" "$outdir/$fileid"

    echo "Success: $fileid is ready in $outdir"
}

# --- Argument Parsing ---

if [ "$#" -eq 0 ]; then
    echo "$usage"
    exit 1
fi

file_ids=()
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--help)
            echo "$usage"
            exit 0
            ;;
        -s3cmdconf)
            s3cmdconfs+=("$2"); shift 2
            ;;
        -outdir)
            outdir="$2"
            mkdir -p "$outdir"
            shift 2
            ;;
        -mapfile)
            mapfile="$2"
            shift 2
            ;;
        *)
            file_ids+=("$1")
            shift
            ;;
    esac
done

# --- Validations ---

if [ ${#s3cmdconfs[@]} -eq 0 ]; then
    # defaults: use the ones that exist
    for conf in "${default_s3cmdconfs[@]}"; do
        if [ -f "$conf" ]; then
            s3cmdconfs+=("$conf")
        else
            echo "Warning: s3cmd config $conf not found, skipping that endpoint"
        fi
    done
    if [ ${#s3cmdconfs[@]} -eq 0 ]; then
        echo "Error: none of the s3cmd config files exist: ${default_s3cmdconfs[*]}"
        exit 1
    fi
else
    for conf in "${s3cmdconfs[@]}"; do
        if [ ! -f "$conf" ]; then
            echo "S3CMD config file not found: $conf"
            exit 1
        fi
    done
fi

if [ ${#file_ids[@]} -eq 0 ] && [ -z "$mapfile" ]; then
    echo "$usage"
    exit 1
fi

if [ ! -f "$SCRIPT_PATH/get_header_using_fileid.sh" ]; then
    echo "Script not found: $SCRIPT_PATH/get_header_using_fileid.sh"
    exit 1
fi

# Vault retrieval
if ! vault kv get -field=private_key bp-secrets/crypt4gh > /dev/null 2>&1; then
  echo "Error: Unable to retrieve private key from Vault."
  exit 1
fi


# --- Archive locations ---
# List the archive buckets of every endpoint once: (config, bucket) pairs,
# newest bucket first on each endpoint (archive.3, archive.2, archive.1,
# archive-2025-11, archive-2024-01).
loc_confs=()
loc_buckets=()
searched_locations=""
for conf in "${s3cmdconfs[@]}"; do
    if ! buckets=$(s3cmd -c "$conf" ls s3:// < /dev/null); then
        echo "Warning: could not list buckets with $conf, skipping that endpoint"
        continue
    fi
    for bucket in $(echo "$buckets" | awk '{print $NF}' | sed 's|^s3://||' \
                    | grep -E '^archive([.][0-9]+|-[0-9]{4}-[0-9]{2})$' \
                    | awk '{ if ($0 ~ /^archive[.]/) { n = substr($0, 9); print 1, n, $0 }
                             else { d = substr($0, 9); gsub(/-/, "", d); print 0, d, $0 } }' \
                    | sort -k1,1nr -k2,2nr | awk '{print $3}'); do
                    # archive.N numerically, newest first, then archive-YYYY-MM newest first
        loc_confs+=("$conf")
        loc_buckets+=("$bucket")
        searched_locations="$searched_locations $(basename "$conf" .conf):$bucket"
    done
done
if [ ${#loc_buckets[@]} -eq 0 ]; then
    echo "Error: no archive buckets found on any endpoint"
    exit 1
fi
echo "Archive buckets to search:$searched_locations"

# --- Main Execution ---

# The temp dir (mode 0700) holds the private key; the trap is set before the
# key is written, so it is removed on every exit path.
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
keyfile="$tmpdir/c4gh.sec.pem"

(umask 077 && vault kv get -field=private_key bp-secrets/crypt4gh > "$keyfile")
C4GH_PASSPHRASE=$(vault kv get -field=password bp-secrets/crypt4gh)
export C4GH_PASSPHRASE

# when a mapfile is provided, read fileids from the mapfile and then use the
# script map_fileid_to_filepath.sh to store files in the appropriate locations based on the map file

# A file that cannot be retrieved is reported and skipped; the exit code is 1
# if any file failed.
nfailed=0
if [[ -n "$mapfile" ]]; then
    while IFS= read -r line; do
        fileid=$(echo "$line" | awk '{print $1}')
        [[ -z "$fileid" ]] && continue
        RetrieveFile "$fileid" || nfailed=$((nfailed + 1))
    done < "$mapfile"
    bash "$SCRIPT_PATH/map_fileid_to_filepath.sh" -m "$mapfile" -s "$outdir" -o "$outdir"
    echo "Files have been organized based on the map file and output to $outdir."
else
    for fileid in "${file_ids[@]}"; do
        RetrieveFile "$fileid" || nfailed=$((nfailed + 1))
    done
    echo "Files have been retrieved and are available in $outdir."
fi

if [ "$nfailed" -gt 0 ]; then
    echo "Error: $nfailed file(s) could not be retrieved"
    exit 1
fi
