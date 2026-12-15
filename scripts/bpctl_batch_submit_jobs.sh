#!/usr/bin/env bash
# Submit sda-bpctl k8s jobs (ingest -> accession -> dataset mapping) for
# dataset folders whose dataset already exists but has files that are not
# mapped yet, e.g. after fix_bpsubmit_submitted_or_archived.sh re-ingested
# stuck files.
#
# Only the dataset folder is needed; everything else is looked up:
#   USER_ID       the submission user of the folder's files (database)
#   DATASET_ID    the dataset the folder's files are already mapped to (database)
#   CLIENT_ACCESS_TOKEN  $ACCESS_TOKEN, or ACCESS_TOKEN from ~/.sda/init_bpsubmit_prod.sh
#
# Run it in the parent folder of the dataset folders. For each dataset it
# writes ./DATASET_FOLDER/bpctl_job_<timestamp>/ with the rendered job manifest
# and a log, and applies the manifest with kubectl.
#
# Mail notifications: no MAIL_UPLOADER* values are set. The job only sends
# mails when every dataset file was mapped in this run; since this script only
# handles datasets that already have mapped files, the job maps the remaining
# files, runs the landing page step and then stops with
#   "not sending mail notifications: stable IDs file ... lists N of M dataset files"
# so the job ends as Failed although the mapping is done. That is expected.

set -uo pipefail

usage() {
    cat <<EOF
Usage: $0 [options] [-l LIST_FILE] [DATASET_FOLDER ...]

  DATASET_FOLDER     One or more dataset folders, e.g. DATASET_0895D1D
  -l LIST_FILE       File with one dataset folder per line (only the first
                     '|' or whitespace separated field is used). Empty lines
                     and lines starting with '#' are ignored.
  -n                 Dry run: look up the values and render the manifests,
                     but do not apply them
  -f                 Submit even if unmapped files are in a state the job
                     cannot finish (error, registered, ...). The job then
                     waits until JOB_TIMEOUT (72 h).
  -replace           Delete an existing job with the same name before
                     applying (by default the dataset is skipped)
  -namespace NS      Namespace (default: sda-prod)
  -db-service SVC    Postgres service (default: svc/postgres-cluster-ro)
  -bpctl PATH        bpctl binary used for rendering (default: bpctl in PATH)
  -h                 Show this help

Requirements: kubectl access to the namespace, bpctl, and an admin API token
in \$ACCESS_TOKEN or in ~/.sda/init_bpsubmit_prod.sh.

The rendered manifests contain the access token; they are written with mode
600 and removed after a successful apply (a copy with the token redacted is
kept as job.redacted.yaml).
EOF
    exit 1
}

LIST_FILE=""
DRY=false
FORCE=false
REPLACE=false
NAMESPACE="sda-prod"
DB_SERVICE="svc/postgres-cluster-ro"
BPCTL="bpctl"
FOLDERS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        -l) LIST_FILE="${2:-}"; shift 2 ;;
        -n) DRY=true; shift ;;
        -f) FORCE=true; shift ;;
        -replace) REPLACE=true; shift ;;
        -namespace) NAMESPACE="${2:-}"; shift 2 ;;
        -db-service) DB_SERVICE="${2:-}"; shift 2 ;;
        -bpctl) BPCTL="${2:-}"; shift 2 ;;
        -h|--help) usage ;;
        -*) echo "[-] Error: unknown option $1" >&2; usage ;;
        *) FOLDERS+=("$1"); shift ;;
    esac
done

if [[ -n "$LIST_FILE" ]]; then
    if [[ ! -f "$LIST_FILE" ]]; then
        echo "[-] Error: list file '$LIST_FILE' not found." >&2
        exit 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        d=$(printf '%s' "$line" | tr '|' ' ' | awk '{print $1}')
        [[ -n "$d" ]] && FOLDERS+=("$d")
    done < "$LIST_FILE"
fi
if [[ ${#FOLDERS[@]} -eq 0 ]]; then
    usage
fi

for cmd in kubectl "$BPCTL"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[-] Error: $cmd not found." >&2
        exit 1
    fi
done

if [[ -z "${ACCESS_TOKEN:-}" && -f "$HOME/.sda/init_bpsubmit_prod.sh" ]]; then
    # shellcheck disable=SC1091
    set +u; source "$HOME/.sda/init_bpsubmit_prod.sh" >/dev/null; set -u
fi
if [[ -z "${ACCESS_TOKEN:-}" ]]; then
    echo "[-] Error: ACCESS_TOKEN is not set (export it, or set it in ~/.sda/init_bpsubmit_prod.sh)." >&2
    exit 1
fi

if [[ "$DRY" == false ]] && ! kubectl -n "$NAMESPACE" auth can-i create jobs >/dev/null 2>&1; then
    echo "[-] Error: you cannot create jobs in namespace $NAMESPACE." >&2
    exit 1
fi

# Read-only SQL from stdin; extra arguments go to psql (e.g. -v folder=X).
run_sql() {
    kubectl -n "$NAMESPACE" exec -i "$DB_SERVICE" -c postgres -- \
        psql -X -q -tA -v ON_ERROR_STOP=1 -U postgres -d sda "$@"
}

# Users that have files in the folder (loose index scan over the users, see
# bpsubmit_check_dataset_complete.sh).
query_folder_users() {
    run_sql -v folder="$1/" <<'SQL'
WITH RECURSIVE users AS (
    SELECT min(submission_user) AS u FROM sda.files
    UNION ALL
    SELECT (SELECT min(f.submission_user) FROM sda.files f WHERE f.submission_user > users.u)
    FROM users WHERE users.u IS NOT NULL
)
SELECT users.u FROM users
WHERE users.u IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM sda.files f
    WHERE f.submission_user = users.u
      AND f.submission_file_path COLLATE "C" >= :'folder'
      AND f.submission_file_path COLLATE "C" < :'folder' || chr(1114111)
  );
SQL
}

# Dataset files of the folder (no PRIVATE or LANDING_PAGE files, as in bpctl),
# counted by mapped dataset and last event:  dataset|last_event|count
# dataset is '-' for files that are not mapped.
query_folder_states() {
    run_sql -F '|' -v user="$1" -v folder="$2/" <<'SQL'
SELECT COALESCE(d.stable_id, '-'), COALESCE(f.last_event, ''), count(*)
FROM sda.files f
    LEFT JOIN sda.file_dataset fd ON fd.file_id = f.id
    LEFT JOIN sda.datasets d ON d.id = fd.dataset_id
WHERE f.submission_user = :'user'
  AND f.submission_file_path COLLATE "C" >= :'folder'
  AND f.submission_file_path COLLATE "C" < :'folder' || chr(1114111)
  AND strpos(f.submission_file_path, 'PRIVATE') = 0
  AND strpos(f.submission_file_path, 'LANDING_PAGE') = 0
GROUP BY 1, 2
ORDER BY 1, 2;
SQL
}

WORK_DIR="$PWD"
SUBMITTED=()
SKIPPED=()
FAILED=()
total=${#FOLDERS[@]}
n=0
umask 077

for DATASET_FOLDER in "${FOLDERS[@]}"; do
    n=$((n + 1))
    DATASET_FOLDER="${DATASET_FOLDER%/}"
    echo "=========================================================================="
    echo " [$n/$total] Dataset: $DATASET_FOLDER"
    echo "=========================================================================="

    if [[ ! "$DATASET_FOLDER" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "[-] Error: invalid dataset folder name '$DATASET_FOLDER'." >&2
        FAILED+=("$DATASET_FOLDER (invalid name)")
        continue
    fi

    # ---- USER_ID
    if ! users=$(query_folder_users "$DATASET_FOLDER"); then
        FAILED+=("$DATASET_FOLDER (database query failed)")
        continue
    fi
    nusers=$(printf '%s' "$users" | grep -c . || true)
    if [[ "$nusers" -ne 1 ]]; then
        if [[ "$nusers" -eq 0 ]]; then
            echo "[-] No files of $DATASET_FOLDER in the database." >&2
        else
            echo "[-] $DATASET_FOLDER has files of $nusers users:" >&2
            printf '      %s\n' $users >&2
        fi
        SKIPPED+=("$DATASET_FOLDER (users: $nusers)")
        continue
    fi
    USER_ID="$users"
    echo "[+] USER_ID: $USER_ID"

    # ---- DATASET_ID and file states
    if ! states=$(query_folder_states "$USER_ID" "$DATASET_FOLDER"); then
        FAILED+=("$DATASET_FOLDER (database query failed)")
        continue
    fi
    datasets=$(printf '%s\n' "$states" | awk -F'|' '$1 != "-" && $1 != "" {print $1}' | sort -u)
    ndatasets=$(printf '%s' "$datasets" | grep -c . || true)
    if [[ "$ndatasets" -eq 0 ]]; then
        echo "[-] No file of $DATASET_FOLDER is mapped to a dataset yet. This script only completes" >&2
        echo "    existing datasets; submit a new dataset with bpsubmit_submit.sh." >&2
        SKIPPED+=("$DATASET_FOLDER (no dataset yet)")
        continue
    fi
    if [[ "$ndatasets" -gt 1 ]]; then
        echo "[-] Files of $DATASET_FOLDER are mapped to $ndatasets datasets:" >&2
        printf '      %s\n' $datasets >&2
        SKIPPED+=("$DATASET_FOLDER (several datasets)")
        continue
    fi
    DATASET_ID="$datasets"
    echo "[+] DATASET_ID: $DATASET_ID"

    n_mapped=$(printf '%s\n' "$states" | awk -F'|' '$1 != "-" {s += $3} END {print s + 0}')
    # The job waits for the files bpctl lists: not mapped and not removed
    n_pending=$(printf '%s\n' "$states" | awk -F'|' '$1 == "-" && $2 != "removed" {s += $3} END {print s + 0}')
    n_stuck=$(printf '%s\n' "$states" | awk -F'|' '$1 == "-" && $2 !~ /^(removed|uploaded|submitted|archived|verified|ready)$/ {s += $3} END {print s + 0}')
    echo "[+] Files: $n_mapped mapped, $n_pending not mapped"
    printf '%s\n' "$states" | awk -F'|' '$1 == "-" {printf "      not mapped, %-10s %s\n", ($2 == "" ? "(none)" : $2), $3}'

    if [[ "$n_pending" -eq 0 ]]; then
        echo "[=] All files are mapped; nothing to do."
        SKIPPED+=("$DATASET_FOLDER (complete)")
        continue
    fi
    if [[ "$n_stuck" -gt 0 && "$FORCE" == false ]]; then
        echo "[-] $n_stuck unmapped files are in a state the job cannot finish; fix them first or use -f." >&2
        SKIPPED+=("$DATASET_FOLDER ($n_stuck files stuck)")
        continue
    fi

    # ---- existing job with the same name
    JOB_NAME=$(printf '%s' "$DATASET_FOLDER" | tr '[:upper:]_' '[:lower:]-')
    if kubectl -n "$NAMESPACE" get job "$JOB_NAME" >/dev/null 2>&1; then
        if [[ "$REPLACE" == true && "$DRY" == false ]]; then
            echo "[+] Deleting existing job $JOB_NAME"
            if ! kubectl -n "$NAMESPACE" delete job "$JOB_NAME" --wait=true; then
                FAILED+=("$DATASET_FOLDER (could not delete old job)")
                continue
            fi
        elif [[ "$REPLACE" == true ]]; then
            echo "[!] Job $JOB_NAME exists; it would be deleted (dry run)."
        else
            echo "[-] Job $JOB_NAME already exists in $NAMESPACE; use -replace to delete it first." >&2
            SKIPPED+=("$DATASET_FOLDER (job exists)")
            continue
        fi
    fi

    # ---- render
    JOB_DIR="$WORK_DIR/$DATASET_FOLDER/bpctl_job_$(date +%Y%m%d_%H%M%S)"
    if ! mkdir -p "$JOB_DIR"; then
        FAILED+=("$DATASET_FOLDER (mkdir failed)")
        continue
    fi
    # config.yaml and job.yaml hold the token: created owner-only (umask 077)
    (umask 077 && cat > "$JOB_DIR/config.yaml") <<EOF
USER_ID: "$USER_ID"
DATASET_ID: "$DATASET_ID"
DATASET_FOLDER: "$DATASET_FOLDER"
CLIENT_ACCESS_TOKEN: "$ACCESS_TOKEN"
EOF
    if ! (umask 077 && cd "$JOB_DIR" && "$BPCTL" render -c config.yaml -o job.yaml) > "$JOB_DIR/render.log" 2>&1; then
        echo "[-] bpctl render failed, see $JOB_DIR/render.log" >&2
        # a partly written job.yaml can hold the token too
        rm -f "$JOB_DIR/config.yaml" "$JOB_DIR/job.yaml"
        FAILED+=("$DATASET_FOLDER (render failed)")
        continue
    fi
    rm -f "$JOB_DIR/config.yaml"
    redact_rc=0
    awk '/name: CLIENT_ACCESS_TOKEN/ {print; getline; sub(/value:.*/, "value: <redacted>")} {print}' \
        "$JOB_DIR/job.yaml" > "$JOB_DIR/job.redacted.yaml" || redact_rc=$?
    # the redaction depends on bpctl's output layout; never keep a copy that
    # still holds the token. The pattern comes from a file descriptor, so the
    # token is not in grep's argv. grep exits 1 only when the token is not
    # found; a read error (2) or a failed redaction is treated as a leak.
    grep_rc=0
    grep -qF -f <(printf '%s\n' "$ACCESS_TOKEN") -- "$JOB_DIR/job.redacted.yaml" "$JOB_DIR/render.log" || grep_rc=$?
    if [[ "$redact_rc" -ne 0 || "$grep_rc" -ne 1 ]]; then
        echo "[-] the token is still in job.redacted.yaml or render.log, or they could not be checked; removing the job files" >&2
        rm -f "$JOB_DIR/job.yaml" "$JOB_DIR/job.redacted.yaml" "$JOB_DIR/render.log"
        FAILED+=("$DATASET_FOLDER (token redaction failed)")
        continue
    fi
    printf 'USER_ID=%s\nDATASET_ID=%s\nDATASET_FOLDER=%s\nJOB_NAME=%s\nNAMESPACE=%s\n' \
        "$USER_ID" "$DATASET_ID" "$DATASET_FOLDER" "$JOB_NAME" "$NAMESPACE" > "$JOB_DIR/job.info"
    printf '%s\n' "$states" > "$JOB_DIR/file_states_before.txt"

    if [[ "$DRY" == true ]]; then
        rm -f "$JOB_DIR/job.yaml"
        echo "[=] Dry run: rendered $JOB_DIR/job.redacted.yaml, not applied."
        SUBMITTED+=("$DATASET_FOLDER (dry run, job $JOB_NAME)")
        continue
    fi

    # ---- apply
    if kubectl -n "$NAMESPACE" apply --server-side -f "$JOB_DIR/job.yaml" > "$JOB_DIR/apply.log" 2>&1; then
        rm -f "$JOB_DIR/job.yaml"
        cat "$JOB_DIR/apply.log"
        echo "[+] Submitted job $JOB_NAME. Follow it with:"
        echo "      kubectl -n $NAMESPACE logs -f job/$JOB_NAME"
        SUBMITTED+=("$DATASET_FOLDER (job $JOB_NAME)")
    else
        cat "$JOB_DIR/apply.log" >&2
        rm -f "$JOB_DIR/job.yaml"
        FAILED+=("$DATASET_FOLDER (apply failed)")
    fi
done

echo
echo "=========================================================================="
echo " Summary: ${#SUBMITTED[@]} submitted, ${#SKIPPED[@]} skipped, ${#FAILED[@]} failed, $total in total"
[[ "$DRY" == true ]] && echo " (dry run: nothing was applied)"
echo "=========================================================================="
for i in ${SUBMITTED[@]+"${!SUBMITTED[@]}"}; do echo "  SUBMITTED  ${SUBMITTED[$i]}"; done
for i in ${SKIPPED[@]+"${!SKIPPED[@]}"}; do echo "  SKIPPED    ${SKIPPED[$i]}"; done
for i in ${FAILED[@]+"${!FAILED[@]}"}; do echo "  FAILED     ${FAILED[$i]}"; done

[[ ${#FAILED[@]} -eq 0 ]]
