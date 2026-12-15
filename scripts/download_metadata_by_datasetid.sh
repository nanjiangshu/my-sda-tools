#!/bin/bash

set -euo pipefail

# this script downloads metadata files for a given dataset ID s3cmd

usage="""
Usage: $0 [-outdir OUTDIR] [-s3cmdFile FILE] dataset_id1 dataset_id2 ...

-s3cmdFile FILE   Path to s3cmd config file (default: s3cmd-bp-master-private.conf)
-h, --help       Show this help message

"""

s3cmdFile="s3cmd-bp-master-private.conf"

if [ $# -lt 1 ]; then
  echo "$usage"
  exit 1
fi
dataset_ids=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        -outdir|-s3cmdFile)
            if [ $# -lt 2 ] || [[ "$2" == -* ]]; then
                echo "Error: $1 needs a value" >&2
                echo "$usage" >&2
                exit 1
            fi
            if [ "$1" = -outdir ]; then outdir="$2"; else s3cmdFile="$2"; fi
            shift ;;
        -h|--help)  echo "$usage"; exit 0 ;;
        *) dataset_ids+=("$1") ;;
    esac
    shift
done
if [ "${#dataset_ids[@]}" -eq 0 ]; then
  echo "Error: no dataset ID given." >&2
  echo "$usage" >&2
  exit 1
fi
outdir="${outdir:-.}"
mkdir -p "$outdir"
if [[ ! -d "$outdir" ]]; then
  echo "Error: $outdir is not a directory."
  exit 1
fi

# The private key goes to a private temp file (mode 0600) that is removed on exit.
keyfile=$(umask 077 && mktemp "${TMPDIR:-/tmp}/c4gh.sec.XXXXXX")
trap 'rm -f "$keyfile"; unset C4GH_PASSPHRASE' EXIT

if ! vault kv get -field=private_key bp-secrets/crypt4gh > "$keyfile" 2>/dev/null || [[ ! -s "$keyfile" ]]; then
  echo "Error: Unable to retrieve private key from Vault. Ensure you are logged in and have access."
  exit 1
fi
C4GH_PASSPHRASE=$(vault kv get -field=password bp-secrets/crypt4gh)
export C4GH_PASSPHRASE

metafileList="$outdir/metadata_files.txt"
s3cmd -c "$s3cmdFile" ls -r s3://metadata-2024-01 | awk '{print $4}' > "$metafileList"

for dataset_id in "${dataset_ids[@]}"; do
  echo "Processing dataset ID: $dataset_id"
  mkdir -p "$outdir/$dataset_id"
  # fixed-string match on "/<dataset_id>/", so DATASET_1 does not match DATASET_12
  { grep -F "/$dataset_id/" "$metafileList" || true; } | while read -r metafile; do
    basename=$(basename "$metafile")
    echo "  Downloading $metafile"
    s3cmd -c "$s3cmdFile" get "$metafile" "$outdir/$dataset_id/" < /dev/null
    crypt4gh_file="$outdir/$dataset_id/$basename"
    if [[ -f "$crypt4gh_file" ]]; then
      echo "  Decrypting $crypt4gh_file"
      crypt4gh decrypt -s "$keyfile" -f "$crypt4gh_file" < /dev/null
    else
      echo "  Warning: Downloaded file not found: $crypt4gh_file"
    fi
  done
done
