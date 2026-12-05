#!/bin/bash

set -euo pipefail

# This script checks file status statistics during ingestion.

useCLI=false
user=""
dataset_folder=""

usage() {
  cat <<EOF
Usage: $0 [-usecli] -u <user> -d <dataset_folder>

Options:
  -u <user>             The username (required)
  -d <dataset_folder>   The dataset folder path (required)
  -usecli               Use the admin-api CLI instead of curl
EOF
}

# Parse arguments
if [ $# -eq 0 ]; then
  usage
  exit 1
fi

while [[ $# -gt 0 ]]; do
  key="$1"
  case $key in
    -u)
      user="$2"
      shift 2
      ;;
    -d)
      dataset_folder="$2"
      shift 2
      ;;
    -usecli)
      useCLI=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $key"
      usage
      exit 1
      ;;
  esac
done

# Ensure required args are set
if [ -z "$user" ] || [ -z "$dataset_folder" ]; then
  echo "Error: Both -u <user> and -d <dataset_folder> are required."
  usage
  exit 1
fi

# Check required environment variables
: "${ACCESS_TOKEN:?Error: ACCESS_TOKEN environment variable is not set.}"
: "${API_HOST:?Error: API_HOST environment variable is not set.}"

echo "API Host: $API_HOST"

# Main logic
if [ "$useCLI" = true ]; then
  # Using admin-api CLI
  sda-admin file list --user "$user" \
    | jq -r --arg ds "$dataset_folder" '.[] | select(.inboxPath | contains($ds)) | .fileStatus' \
    | sort | uniq -c
else
  # Using direct API call. The endpoint is paginated (default 1000 rows per
  # page, max 10000); the next page's cursor comes in the X-Next-Cursor header
  # and there are no more pages when that header is absent.
  page_limit=10000
  urienc() { jq -rn --arg v "$1" '$v|@uri'; }
  base_url="$API_HOST/users/$(urienc "$user")/files?path_prefix=$(urienc "$dataset_folder")&limit=$page_limit"

  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' EXIT
  : > "$tmpdir/statuses"

  cursor=""
  page=0
  while :; do
    page=$((page + 1))
    url="$base_url"
    if [ -n "$cursor" ]; then
      url="$url&cursor=$(urienc "$cursor")"
    fi
    http_code=$(curl -sS -H "Authorization: Bearer $ACCESS_TOKEN" \
                     -D "$tmpdir/headers" -o "$tmpdir/body" \
                     -w '%{http_code}' -X GET "$url")
    if [ "$http_code" != "200" ]; then
      echo "Error: API returned HTTP $http_code on page $page: $(cat "$tmpdir/body")" >&2
      exit 1
    fi
    jq -r '.[] | .fileStatus' "$tmpdir/body" >> "$tmpdir/statuses"
    cursor=$(awk 'tolower($1) == "x-next-cursor:" { sub(/\r$/, "", $2); print $2 }' "$tmpdir/headers")
    [ -n "$cursor" ] || break
  done

  echo "Fetched $(wc -l < "$tmpdir/statuses" | tr -d ' ') files in $page page(s)" >&2
  sort "$tmpdir/statuses" | uniq -c
fi
