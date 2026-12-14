#!/usr/bin/env bash
set -euo pipefail

USAGE="
Usage:
  $0 [-l dataset_id_list.txt] [dataset_folder_id1 dataset_folder_id2 ...]

Retrieve all METADATA XML files for given dataset folder IDs.
"

RUNDIR="$(dirname "$0")"
BINPATH="$(realpath "$RUNDIR")"

datasetIDListFile=""
datasetIDList=()

# -----------------------------
# Parse arguments
# -----------------------------
while getopts ":l:h" opt; do
  case "$opt" in
    l) datasetIDListFile="$OPTARG" ;;
    h) echo "$USAGE"; exit 0 ;;
    \?) echo "Invalid option: -$OPTARG"; echo "$USAGE"; exit 1 ;;
  esac
done

shift $((OPTIND - 1))

# dataset IDs from CLI
if [[ $# -gt 0 ]]; then
  datasetIDList+=("$@")
fi

# Dataset IDs from file, added to those given on the command line.
# Blank lines and '#' comments are skipped: an empty ID would otherwise match
# the METADATA of every dataset.
if [[ -n "$datasetIDListFile" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [[ -n "$line" ]] && datasetIDList+=("$line")
  done < "$datasetIDListFile"
fi

if [[ ${#datasetIDList[@]} -eq 0 ]]; then
  echo "Error: No dataset IDs provided"
  exit 1
fi

# Each ID must be a plain folder name; this also keeps it safe inside the SQL regex.
folder_regex=""
for ds in "${datasetIDList[@]}"; do
  if [[ ! "$ds" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "Error: invalid dataset folder ID: '$ds'"
    exit 1
  fi
  folder_regex+="${folder_regex:+|}${ds//./\\.}"
done
# Matches <folder>/METADATA/ at the start of the path or after a '/', so
# DATASET_X does not match DATASET_X2 or xDATASET_X.
folder_regex="(^|/)(${folder_regex})/METADATA/"

# -----------------------------
# Vault authentication check
# -----------------------------
echo "Checking Vault token..."

if ! vault token renew >/dev/null 2>&1; then
  echo "Error: You must log in to vault.nbis.se before using this script"
  exit 1
fi

# -----------------------------
# Temp files
# -----------------------------
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

fileidFilePathListFile="$tmpdir/fileid_filepath_list.txt"
fileidListFile="$tmpdir/fileid_list.txt"

# -----------------------------
# Query database
# -----------------------------
echo "Querying database..."

  kubectl -n sda-prod exec -i svc/postgres-cluster-ro -c postgres -- \
    psql -X -v ON_ERROR_STOP=1 -tA -U postgres -d sda -v re="$folder_regex" > "$fileidFilePathListFile" <<'SQL'
SELECT id, submission_file_path
FROM sda.files
WHERE submission_file_path ~ :'re'
SQL

if [[ ! -s "$fileidFilePathListFile" ]]; then
  echo "No metadata files found."
  exit 0
fi

awk -F'|' '{print $1}' "$fileidFilePathListFile" > "$fileidListFile"

mapfile -t fileidList < "$fileidListFile"

echo "Found ${#fileidList[@]} metadata files."

# -----------------------------
# Output directories
# -----------------------------
outMetadata="metadata"
finalOutdir="data_all_metadata"

mkdir -p "$outMetadata"
mkdir -p "$finalOutdir"

# -----------------------------
# Parallel file retrieval
# -----------------------------
echo "Retrieving metadata files..."

parallel_jobs=8

printf "%s\n" "${fileidList[@]}" | \
xargs -n 20 -P "$parallel_jobs" bash "$BINPATH/retrieve_c4ghfile_using_fileid.sh" -outdir "$outMetadata"

# -----------------------------
# Map file IDs to paths
# -----------------------------
echo "Mapping files to dataset paths..."

bash "$BINPATH/map_fileid_to_filepath.sh" \
  -m "$fileidFilePathListFile" \
  -s "$outMetadata" \
  -o "$finalOutdir"

echo "Done."
echo "All metadata stored in: $finalOutdir"
