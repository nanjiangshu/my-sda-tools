#!/bin/bash
set -euo pipefail

usage="Usage: $0 -dataset-id <dataset_id> [-dry-run] [-y] [-all | -file-id-list <file_id_list_file>]
  -y   with -all, do not ask for the dataset id before deleting"

dataset_id=""
file_id_list_file=""
is_all=false
is_dry_run=false
assume_yes=false

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

if [[ "$#" -eq 0 ]]; then
    echo "$usage"
    exit 1
fi

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -dataset-id) dataset_id="$2"; shift ;;
        -file-id-list) file_id_list_file="$2"; shift ;;
        -all) is_all=true ;;
        -dry-run) is_dry_run=true ;;
        -y) assume_yes=true ;;
        *) echo "Unknown parameter: $1"; echo "$usage"; exit 1 ;;
    esac
    shift
done

# Validation: Must have a dataset ID AND exactly one of -all or -file-id-list
if [[ -z "$dataset_id" ]] || { [[ "$is_all" = false ]] && [[ -z "$file_id_list_file" ]]; }; then
    echo "Error: Missing required arguments."
    echo "$usage"
    exit 1
fi
if [[ "$is_all" = true ]] && [[ -n "$file_id_list_file" ]]; then
    echo "Error: -all and -file-id-list cannot be used together."
    echo "$usage"
    exit 1
fi

namespace="sda-prod"
service_ro="svc/postgres-cluster-ro"
service_rw="svc/postgres-cluster-rw"

# Lookup Digital ID (using -tA for clean output); the stable id is passed as a
# psql variable, which psql quotes.
digit_dataset_id=$(kubectl -n "$namespace" exec -i "$service_ro" -c postgres -- \
    psql -X -v ON_ERROR_STOP=1 -U postgres -tA -d sda -v sid="$dataset_id" <<'SQL'
SELECT id FROM sda.datasets WHERE stable_id = :'sid';
SQL
)

if [[ ! "$digit_dataset_id" =~ ^[0-9]+$ ]]; then
    echo "Error: No dataset found with stable_id '$dataset_id'"
    exit 1
fi

# Logic for -all
if [[ "$is_all" = true ]]; then
    count=$(kubectl -n "$namespace" exec -i "$service_ro" -c postgres -- \
        psql -X -v ON_ERROR_STOP=1 -U postgres -tA -d sda -v dsid="$digit_dataset_id" <<'SQL'
SELECT count(*) FROM sda.file_dataset WHERE dataset_id = :'dsid';
SQL
)
    echo "Dataset $dataset_id ($digit_dataset_id) has $count file(s) in sda.file_dataset."
    if [[ "$is_dry_run" = true ]]; then
        echo "Dry run: nothing deleted."
        exit 0
    fi
    if [[ "$assume_yes" = true ]]; then
        echo "-y given: deleting without asking."
    else
        if ! { : </dev/tty; } 2>/dev/null; then
            echo "Error: no terminal to ask for confirmation; pass -y to skip it." >&2
            exit 1
        fi
        if ! read -r -p "Type the dataset id ($dataset_id) to PERMANENTLY remove all $count file(s) from it: " confirm </dev/tty; then
            echo "Aborted (no answer)." >&2
            exit 1
        fi
        if [[ "$confirm" != "$dataset_id" ]]; then
            echo "Aborted."
            exit 1
        fi
    fi
    echo "PERMANENTLY deleting all files for dataset $dataset_id ($digit_dataset_id)..."
    kubectl -n "$namespace" exec -i "$service_rw" -c postgres -- \
        psql -X -v ON_ERROR_STOP=1 -U postgres -d sda -v dsid="$digit_dataset_id" <<'SQL'
DELETE FROM sda.file_dataset WHERE dataset_id = :'dsid';
SQL
    exit 0 # We are done if -all was processed
fi

# Logic for -file-id-list
if [[ ! -f "$file_id_list_file" ]]; then
    echo "Error: File '$file_id_list_file' not found."
    exit 1
fi

# Read the ids: blank lines are skipped, whitespace and CR are stripped, and
# anything that is not a UUID aborts the run.
file_ids=()
while IFS= read -r line || [[ -n "$line" ]]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [[ -z "$line" ]] && continue
    if [[ ! "$line" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        echo "Error: not a file id (UUID) in $file_id_list_file: '$line'"
        exit 1
    fi
    file_ids+=("$line")
done < "$file_id_list_file"

if [[ ${#file_ids[@]} -eq 0 ]]; then
    echo "Error: no file ids in $file_id_list_file"
    exit 1
fi

if [[ "$is_dry_run" = true ]]; then
    echo "Dry run: the deletion runs and is rolled back, for dataset $dataset_id"
else
    echo "Deleting specific files from $file_id_list_file for dataset $dataset_id..."
fi

# One transaction: the rows are removed from the dataset, and a 'disabled'
# event is added only for the files that were really removed (DELETE ...
# RETURNING). Any error rolls back both. In dry-run the transaction is rolled
# back at the end.
{
    cat <<'SQL'
BEGIN;
CREATE TEMP TABLE to_delete (f_id UUID) ON COMMIT DROP;
COPY to_delete FROM STDIN;
SQL
    printf '%s\n' "${file_ids[@]}"
    printf '%s\n' '\.'
    cat <<'SQL'
SELECT count(DISTINCT t.f_id) AS listed_ids,
       count(DISTINCT fd.file_id) AS ids_in_dataset
FROM to_delete t
LEFT JOIN sda.file_dataset fd ON fd.file_id = t.f_id AND fd.dataset_id = :'dsid';

WITH deleted AS (
    DELETE FROM sda.file_dataset
    WHERE dataset_id = :'dsid' AND file_id IN (SELECT f_id FROM to_delete)
    RETURNING file_id
)
INSERT INTO sda.file_event_log (file_id, event, user_id, message)
SELECT f.id, 'disabled', 'manual', json_build_object('user', f.submission_user, 'filepath', f.submission_file_path)
FROM sda.files f
JOIN deleted d ON d.file_id = f.id
RETURNING file_id AS removed_and_disabled;

\if :dry_run
SELECT 'DRY RUN: rolling back' AS log_message;
ROLLBACK;
\else
COMMIT;
\endif
SQL
} | kubectl -n "$namespace" exec -i "$service_rw" -c postgres -- \
    psql -X -v ON_ERROR_STOP=1 -U postgres -d sda -v dsid="$digit_dataset_id" -v dry_run="$is_dry_run"
