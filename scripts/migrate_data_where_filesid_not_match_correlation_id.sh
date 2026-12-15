#!/bin/bash
set -euo pipefail

# This script migrates data in the sda database where file_id does not match
# correlation_id in the file_event_log table.  It updates the files table and
# file_event_log table to set file_id to correlation_id where they do not match,
# and correlation_id is not null.  
# The script also includes pre-checks to show
# how many rows will be affected in the checksums, file_dataset and
# file_references tables, and shows the target rows to be fixed before
# performing the update.  The script can be run in dry-run mode where it will
# execute the SQL commands but roll back at the end, allowing you to see the
# changes that would be made without actually modifying the data.

# The target can be FEGA-staging FEGA-prod BP-staging and BP-prod
# The default is a LIVE run that asks you to type the target name first;
# pass --dry-run to execute everything and roll back, or -y to skip the question.
# usage: ./migrate_data_where_filesid_not_match_correlation_id.sh -target <target-environment>
# Example: ./migrate_data_where_filesid_not_match_correlation_id.sh -target fega-staging

DRY_RUN=false
ASSUME_YES=false
target=""

usage="Usage: $0 -target <target-environment> [--dry-run] [-y]
  -y   live run without asking for the target name
Example: $0 -target fega-staging --dry-run"
if [ "$#" -lt 2 ] ; then
    echo "$usage"
    exit 1
fi

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -target) target="$2"; shift ;;
        --dry-run) DRY_RUN=true ;;
        -y) ASSUME_YES=true ;;
        -*) echo "Unknown option: $1" ; echo "$usage" ; exit 1 ;;
        *) echo "Unknown argument: $1" ; echo "$usage" ; exit 1 ;;
    esac
    shift
done

# The migration writes, so it must go to the read-write (primary) service.
case $target in
    fega-staging)
        namespace="fega-staging"
        service="svc/fega-staging-sda-postgres-rw"
        ;;
    fega-prod)
        namespace="fega-prod"
        service="svc/fega-prod-sda-postgres-rw"
        ;;
    bp-staging)
        namespace="sda-staging"
        service="svc/cnpg-sda-staging-rw"
        ;;
    bp-prod)
        namespace="sda-prod"
        service="svc/postgres-cluster-rw"
        ;;
    *)
        echo "Unknown target environment: $target"
        echo "$usage"
        exit 1
esac

# check db version before running the migration, if db version is > 19, exit, since this migration is only meant to be run on db version 19 or below
echo "Checking database version for target environment: $target"
db_version=$(kubectl -n "$namespace" exec "$service" -c postgres -- psql -tA -U postgres -d sda -c "
SELECT version FROM sda.dbschema_version ORDER BY version DESC LIMIT 1;
")
echo "Database version: $db_version"
if ! [[ "$db_version" =~ ^[0-9]+$ ]]; then
    echo "Could not read the database version. Migration cannot proceed."
    exit 1
fi
if [ "$db_version" -gt 19 ]; then
    echo "Database version is greater than 19. Migration cannot proceed."
    exit 1
fi


if [ "$DRY_RUN" = true ]; then
    echo "========= DRY RUN MODE ========="
    echo "SQL commands will execute but will be ROLLED BACK at the end."
else
    echo "========= LIVE MIGRATION MODE ========="
    echo "WARNING: This will permanently modify data in $target."
    if [ "$ASSUME_YES" = true ]; then
        echo "-y given: continuing without asking."
    else
        if ! { : </dev/tty; } 2>/dev/null; then
            echo "Error: no terminal to ask for confirmation; pass -y to skip it." >&2
            exit 1
        fi
        if ! read -r -p "Type the target name ($target) to continue: " confirm </dev/tty; then
            echo "Aborted (no answer)." >&2
            exit 1
        fi
        if [ "$confirm" != "$target" ]; then
            echo "Aborted."
            exit 1
        fi
    fi
fi

# Every table that references sda.files(id) at schema version <= 19 is re-keyed:
# file_event_log, checksums, file_dataset and file_references. The FKs have no
# ON UPDATE CASCADE, so FK checks are switched off while the ids change, and
# every table is checked for orphans before the transaction is committed.
# Any failed check raises an exception, so psql (ON_ERROR_STOP) aborts and the
# transaction is rolled back.
kubectl -n "$namespace" exec -i "$service" -c postgres -- \
psql -v ON_ERROR_STOP=1 -v dry_run="$DRY_RUN" -U postgres -d sda <<'EOF'

BEGIN;

-- ====================================================================
-- BUILD THE OLD -> NEW ID MAPPING
-- ====================================================================

CREATE TEMP TABLE id_map ON COMMIT DROP AS
SELECT DISTINCT file_id AS old_id, correlation_id AS new_id
FROM sda.file_event_log
WHERE file_id IS NOT NULL
  AND correlation_id IS NOT NULL
  AND file_id != correlation_id;

SELECT '--- Rows to be fixed (old_file_id -> new_file_id) ---' AS log_message;
SELECT old_id AS old_file_id, new_id AS new_file_id FROM id_map ORDER BY old_id;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM id_map GROUP BY old_id HAVING count(*) > 1) THEN
        RAISE EXCEPTION 'A file_id has more than one differing correlation_id; resolve these by hand first';
    END IF;
    IF EXISTS (SELECT 1 FROM id_map GROUP BY new_id HAVING count(*) > 1) THEN
        RAISE EXCEPTION 'Several file_ids map to the same correlation_id; resolve these by hand first';
    END IF;
    IF EXISTS (SELECT 1 FROM id_map m JOIN sda.files f ON f.id = m.new_id) THEN
        RAISE EXCEPTION 'A target correlation_id already exists as a files.id; resolve these by hand first';
    END IF;
    IF EXISTS (SELECT 1 FROM id_map m LEFT JOIN sda.files f ON f.id = m.old_id WHERE f.id IS NULL) THEN
        RAISE EXCEPTION 'A file_id to be migrated does not exist in sda.files';
    END IF;
END
$$;

-- ====================================================================
-- PRE-CHECKS
-- ====================================================================

SELECT '--- Rows to be re-keyed per table ---' AS log_message;

SELECT 'file_event_log' AS table_name, count(*) FROM sda.file_event_log t JOIN id_map m ON t.file_id = m.old_id
UNION ALL
SELECT 'file_event_log (correlation_id = old id)', count(*) FROM sda.file_event_log t JOIN id_map m ON t.file_id = m.old_id AND t.correlation_id = m.old_id
UNION ALL
SELECT 'checksums', count(*) FROM sda.checksums t JOIN id_map m ON t.file_id = m.old_id
UNION ALL
SELECT 'file_dataset', count(*) FROM sda.file_dataset t JOIN id_map m ON t.file_id = m.old_id
UNION ALL
SELECT 'file_references', count(*) FROM sda.file_references t JOIN id_map m ON t.file_id = m.old_id;

-- ====================================================================
-- RE-KEY FILES AND ALL REFERENCING TABLES
-- ====================================================================

SET LOCAL session_replication_role = replica;

UPDATE sda.files f SET id = m.new_id FROM id_map m WHERE f.id = m.old_id;
UPDATE sda.file_event_log t SET file_id = m.new_id FROM id_map m WHERE t.file_id = m.old_id;
-- events of a re-keyed file that still carry the old id as correlation_id
-- (e.g. the inbox events) would otherwise become new mismatches
UPDATE sda.file_event_log t SET correlation_id = m.new_id FROM id_map m
WHERE t.file_id = m.new_id AND t.correlation_id = m.old_id;
UPDATE sda.checksums t SET file_id = m.new_id FROM id_map m WHERE t.file_id = m.old_id;
UPDATE sda.file_dataset t SET file_id = m.new_id FROM id_map m WHERE t.file_id = m.old_id;
UPDATE sda.file_references t SET file_id = m.new_id FROM id_map m WHERE t.file_id = m.old_id;

SET LOCAL session_replication_role = DEFAULT;

-- ====================================================================
-- VALIDATION (aborts the transaction on failure)
-- ====================================================================

SELECT '--- Validation ---' AS log_message;

SELECT
    (SELECT count(*) FROM sda.file_event_log WHERE file_id != correlation_id AND correlation_id IS NOT NULL) AS remaining_mismatches,
    (SELECT count(*) FROM sda.file_event_log t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL) AS orphan_events,
    (SELECT count(*) FROM sda.checksums t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL) AS orphan_checksums,
    (SELECT count(*) FROM sda.file_dataset t LEFT JOIN sda.files f ON f.id = t.file_id WHERE f.id IS NULL) AS orphan_file_dataset,
    (SELECT count(*) FROM sda.file_references t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL) AS orphan_file_references;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM sda.file_event_log WHERE file_id != correlation_id AND correlation_id IS NOT NULL)
       OR EXISTS (SELECT 1 FROM sda.file_event_log t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL)
       OR EXISTS (SELECT 1 FROM sda.checksums t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL)
       OR EXISTS (SELECT 1 FROM sda.file_dataset t LEFT JOIN sda.files f ON f.id = t.file_id WHERE f.id IS NULL)
       OR EXISTS (SELECT 1 FROM sda.file_references t LEFT JOIN sda.files f ON f.id = t.file_id WHERE t.file_id IS NOT NULL AND f.id IS NULL)
    THEN
        RAISE EXCEPTION 'Validation failed: mismatches or orphaned rows remain; rolling back';
    END IF;
END
$$;

\if :dry_run
SELECT '--- DRY RUN: rolling back ---' AS log_message;
ROLLBACK;
\else
COMMIT;
\endif

EOF

if [ "$DRY_RUN" = true ]; then
    echo "========= DRY RUN COMPLETED CLEANLY (No changes saved) ========="
else
    echo "========= MIGRATION COMPLETED SUCCESSFULLY ========="
fi
