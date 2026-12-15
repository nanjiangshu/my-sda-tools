#!/bin/bash
set -uo pipefail

# This script re-verifies files in BigPicture using the admin-API.
# It requires the accession IDs as arguments and uses the access token from
# s3cmd-bp.conf (or the file in $S3CMD_CONF). The token is given to curl in a
# config read from a file descriptor, so `ps` and the output never show it.

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <accessionID1> <accessionID2> ..."
    exit 1
fi

API_HOST="https://api.bp.nbis.se"
S3CMD_CONF="${S3CMD_CONF:-s3cmd-bp.conf}"

if [ ! -f "$S3CMD_CONF" ]; then
    echo "Error: $S3CMD_CONF not found"
    exit 1
fi
ACCESS_TOKEN=$(awk '$1 == "access_token" {print $NF; exit}' "$S3CMD_CONF")
if [ -z "$ACCESS_TOKEN" ]; then
    echo "Error: no access_token in $S3CMD_CONF"
    exit 1
fi

echo "Number of accession IDs to reverify: $#"

body_tmp=$(mktemp)
trap 'rm -f "$body_tmp"' EXIT
nfailed=0
for accessionID in "$@"; do
    echo
    echo "####### Reverify file $accessionID : $(date) #####"
    # the body goes to a temp file: "-o /dev/stderr" would truncate a
    # redirected log on Linux
    : > "$body_tmp"
    status=$(curl -sS -o "$body_tmp" -w '%{http_code}' -X PUT \
        -K <(printf 'header = "Authorization: Bearer %s"\n' "$ACCESS_TOKEN") \
        "$API_HOST/file/verify/$accessionID")
    cat "$body_tmp" >&2
    echo
    echo "HTTP status: $status"
    if [[ ! "$status" =~ ^2 ]]; then
        nfailed=$((nfailed + 1))
    fi
done

if [ "$nfailed" -gt 0 ]; then
    echo "Error: $nfailed request(s) failed"
    exit 1
fi
