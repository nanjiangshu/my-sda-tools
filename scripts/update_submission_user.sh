#!/bin/bash
set -euo pipefail

# Changes sda.files.submission_user from -old-user to -new-user for the listed
# file ids, in one transaction. The update is rolled back unless every listed
# id is a file owned by -old-user. -dry-run runs everything and rolls back.

# Default values
DRY_RUN=false
FILE_LIST=""
OLD_USER=""
NEW_USER=""
NAMESPACE="sda-prod"
SVC="svc/postgres-cluster-rw"

usage() {
    echo "Usage: $0 -file-id-list <file> -old-user <id> -new-user <id> [-dry-run]"
    echo ""
    echo "Options:"
    echo "  -file-id-list    Path to file containing UUIDs (one per line)"
    echo "  -old-user        The current submission_user value"
    echo "  -new-user        The new submission_user value"
    echo "  -dry-run         Show what would happen without executing the update"
    exit 1
}

# Parse arguments
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -file-id-list) FILE_LIST="$2"; shift ;;
        -old-user) OLD_USER="$2"; shift ;;
        -new-user) NEW_USER="$2"; shift ;;
        -dry-run) DRY_RUN=true ;;
        *) usage ;;
    esac
    shift
done

# Validate inputs
if [[ -z "$FILE_LIST" || ! -f "$FILE_LIST" ]]; then
    echo "Error: File list not found."
    usage
fi

if [[ -z "$OLD_USER" || -z "$NEW_USER" ]]; then
    echo "Error: Both old-user and new-user must be specified."
    usage
fi

# Read the ids: blank lines are skipped, whitespace and CR are stripped, and
# anything that is not a UUID aborts the run.
file_ids=()
while IFS= read -r line || [[ -n "$line" ]]; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [[ -z "$line" ]] && continue
    if [[ ! "$line" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        echo "Error: not a file id (UUID) in $FILE_LIST: '$line'"
        exit 1
    fi
    file_ids+=("$line")
done < "$FILE_LIST"
if [[ ${#file_ids[@]} -eq 0 ]]; then
    echo "Error: no file ids in $FILE_LIST"
    exit 1
fi

if [ "$DRY_RUN" = true ]; then
    echo "--- DRY RUN MODE: the update runs and is rolled back ---"
else
    echo "Updating submission_user from $OLD_USER to $NEW_USER for ${#file_ids[@]} file id(s)..."
fi

# The users are passed as psql variables (:'name'), which psql quotes.
{
    cat <<'SQL'
BEGIN;
CREATE TEMP TABLE update_batch (f_id UUID) ON COMMIT DROP;
COPY update_batch FROM STDIN;
SQL
    printf '%s\n' "${file_ids[@]}"
    printf '%s\n' '\.'
    cat <<'SQL'
SELECT f.id, f.stable_id, f.submission_user AS current_user, :'new_user' AS target_user
FROM sda.files f
JOIN (SELECT DISTINCT f_id FROM update_batch) b ON f.id = b.f_id
ORDER BY f.id;

CREATE TEMP TABLE updated_ids (id UUID) ON COMMIT DROP;

WITH upd AS (
    UPDATE sda.files
    SET
        submission_user = :'new_user',
        last_modified = clock_timestamp(),
        last_modified_by = CURRENT_USER
    FROM (SELECT DISTINCT f_id FROM update_batch) b
    WHERE sda.files.id = b.f_id
    AND sda.files.submission_user = :'old_user'
    RETURNING sda.files.id
)
INSERT INTO updated_ids SELECT id FROM upd;

SELECT (SELECT count(DISTINCT f_id) FROM update_batch) AS listed_ids,
       (SELECT count(*) FROM updated_ids) AS updated;

-- Every listed id must have been updated; otherwise the exception makes psql
-- stop (ON_ERROR_STOP) and the transaction is rolled back.
DO $$
BEGIN
    IF (SELECT count(*) FROM updated_ids) <> (SELECT count(DISTINCT f_id) FROM update_batch) THEN
        RAISE EXCEPTION 'Not every listed file is owned by the old user (see the counts above); rolling back';
    END IF;
END
$$;

\if :dry_run
\echo 'DRY RUN: rolling back'
ROLLBACK;
\else
COMMIT;
\echo 'Update committed.'
\endif
SQL
} | kubectl -n "$NAMESPACE" exec -i "$SVC" -c postgres -- \
    psql -X -v ON_ERROR_STOP=1 -U postgres -d sda -v old_user="$OLD_USER" -v new_user="$NEW_USER" -v dry_run="$DRY_RUN"
