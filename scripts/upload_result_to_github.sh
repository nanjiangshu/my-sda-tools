#!/bin/bash

set -euo pipefail

encode_base64() {
  # Cross-platform base64 encoding without line breaks
  if command -v base64 >/dev/null 2>&1; then
    base64 "$1" | tr -d '\n'
  else
    echo "base64 command not found" >&2
    return 1
  fi
}

# Check required environment
if [[ -z "${GITHUB_TOKEN:-}" ]]; then
  echo "Error: GITHUB_TOKEN is not defined."
  exit 1
fi

TOKEN="$GITHUB_TOKEN"
REPO="nanjiangshu/my-plots"
BRANCH="main"

if [ $# -lt 1 ]; then
  echo "Usage: $0 <folder>"
  exit 1
fi

folder="$1"
if [[ ! -d "$folder" ]]; then
  echo "Error: $folder is not a directory."
  exit 1
fi

# Allowed files
allowed_files=(
  "plot_runtime_boxplot.pdf"
  "plot_runtime_boxplot.png"
  "plot_upload_status.pdf"
  "plot_upload_status.png"
  "sda_cli_200M.runtime.txt"
  "sda_cli_200M.txt"
  "sda_cli_200M.upload_status.txt"
  "sda_cli_20M.runtime.txt"
  "sda_cli_20M.txt"
  "sda_cli_20M.upload_status.txt"
  "sda_cli_2M.runtime.txt"
  "sda_cli_2M.txt"
  "sda_cli_2M.upload_status.txt"
  "info.json"
)

# Find newest file among allowed
newest_file=$(ls -t "${folder}"/* 2>/dev/null | grep -F -f <(printf "%s\n" "${allowed_files[@]}") | head -n 1 || true)
if [[ -z "$newest_file" ]]; then
  echo "Error: No allowed files found in $folder"
  exit 1
fi

DATE_TIME=$(date -r "$newest_file" +"%Y-%m-%d_%H-%M")

echo "Using DATE_TIME=$DATE_TIME (from newest allowed file: $(basename "$newest_file"))"

# Upload allowed files
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
body_file="$tmpdir/body.json"
response_file="$tmpdir/response.json"
nfailed=0
for filename in "${allowed_files[@]}"; do
  file="$folder/$filename"
  if [[ -f "$file" ]]; then
    path="plots/$DATE_TIME/$filename"
    content=$(encode_base64 "$file")

    echo "Uploading $filename → $path"

    # The JSON body goes through a private temp file, and the token goes to
    # curl in a config read from a file descriptor, so `ps` does not show it.
    printf '{\n  "message": "Add plot %s at %s",\n  "content": "%s",\n  "branch": "%s"\n}\n' \
      "$filename" "$DATE_TIME" "$content" "$BRANCH" > "$body_file"
    : > "$response_file"
    status=$(curl -sS -o "$response_file" -w '%{http_code}' -X PUT \
      -K <(printf 'header = "Authorization: token %s"\n' "$TOKEN") \
      -H "Content-Type: application/json" \
      "https://api.github.com/repos/$REPO/contents/$path" \
      -d @"$body_file" || true)
    if [[ "$status" =~ ^2 ]]; then
      echo "  done (HTTP $status)"
    else
      echo "  Error: upload of $filename failed (HTTP ${status:-none}):" >&2
      head -c 500 "$response_file" >&2 || true
      echo >&2
      nfailed=$((nfailed + 1))
    fi
  else
    echo "Skipping missing file: $filename"
  fi
done

if [[ "$nfailed" -gt 0 ]]; then
  echo "Error: $nfailed file(s) could not be uploaded" >&2
  exit 1
fi
