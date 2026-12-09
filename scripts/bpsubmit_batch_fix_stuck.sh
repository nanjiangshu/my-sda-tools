#!/usr/bin/env bash
# Run fix_bpsubmit_submitted_or_archived.sh for several dataset folders.
#
# Run it in the parent folder of the dataset folders. For each dataset it enters
# ./DATASET_FOLDER (created if missing), runs fix_bpsubmit_submitted_or_archived.sh
# there, answers "y" to every confirmation question, and logs the output to
# ./DATASET_FOLDER/fix_bpsubmit_submitted_or_archived.<timestamp>.log

set -uo pipefail

usage() {
    cat <<EOF
Usage: $0 [-l LIST_FILE] [-s STATES] [-i INBOX_LISTING]... [DATASET_FOLDER ...]

  DATASET_FOLDER   One or more dataset folders, e.g. DATASET_0895D1D
  -l LIST_FILE     File with one dataset per line, '|' delimited:
                       DATASET_FOLDER[|USER_ID[|STATES]]
                   Empty lines and lines starting with '#' are ignored.
  -s STATES        Comma-separated states passed to the fix script (-s) for
                   datasets that do not set STATES in the list file.
                   Any of: uploaded,submitted,archived,error,registered
                   (default: all of them, as in the fix script)
  -i INBOX_LISTING An s3cmd recursive listing (s3cmd ls -r) used to find the
                   USER_ID of datasets that do not give it. Can be repeated,
                   e.g. one listing for s3://inbox and one for s3://inbox-2024-01.
                   Without -i, ./bpprod-inbox-all.s3.txt is used (refreshed by
                   get_inbox_filelist.sh if older than one day); it covers
                   s3://inbox only.
  -h               Show this help

Dataset folders given as arguments and in the list file are all processed.
Every confirmation question of the fix script (including the one of
mark_files_removed.sh for the error state) is answered "y".

Example LIST_FILE:
  DATASET_0895D1D|1ab50901f30f8750ce27b08b0bb58697e91d7599@lifescience-ri.eu|submitted
  DATASET_E417282||archived
  DATASET_15E1F6B
EOF
    exit 1
}

SCRIPT_PATH=$(cd "$(dirname "$0")" && pwd)
FIX_SCRIPT="$SCRIPT_PATH/fix_bpsubmit_submitted_or_archived.sh"
if [[ ! -x "$FIX_SCRIPT" ]]; then
    echo "[-] Error: script not found or not executable: $FIX_SCRIPT" >&2
    exit 1
fi

LIST_FILE=""
DEFAULT_STATES=""
INBOX_LISTINGS=()
while getopts "l:s:i:h" opt; do
    case $opt in
        l) LIST_FILE="$OPTARG" ;;
        s) DEFAULT_STATES="$OPTARG" ;;
        i) INBOX_LISTINGS+=("$OPTARG") ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))

if [[ -z "$LIST_FILE" && $# -eq 0 ]]; then
    usage
fi
if [[ -n "$LIST_FILE" && ! -f "$LIST_FILE" ]]; then
    echo "[-] Error: list file '$LIST_FILE' not found." >&2
    exit 1
fi

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Collect the jobs as "DATASET_FOLDER|USER_ID|STATES"
JOBS=()
for d in "$@"; do
    d=$(trim "${d%/}")
    [[ -n "$d" ]] && JOBS+=("$d||")
done
if [[ -n "$LIST_FILE" ]]; then
    while IFS='|' read -r d u s _ || [[ -n "${d:-}" ]]; do
        d=$(trim "${d:-}"); d="${d%/}"
        u=$(trim "${u:-}")
        s=$(trim "${s:-}")
        [[ -z "$d" || "$d" == \#* ]] && continue
        JOBS+=("$d|$u|$s")
    done < "$LIST_FILE"
fi
if [[ ${#JOBS[@]} -eq 0 ]]; then
    echo "[-] Error: no dataset folders given." >&2
    exit 1
fi

WORK_DIR="$PWD"

# The inbox listing(s) used to look up missing user IDs, prepared on first need
LISTINGS_READY=false
prepare_listings() {
    [[ "$LISTINGS_READY" == true ]] && return 0
    LISTINGS_READY=true
    if [[ ${#INBOX_LISTINGS[@]} -eq 0 ]]; then
        bash "$SCRIPT_PATH/get_inbox_filelist.sh" -t bp-prod -o "$WORK_DIR" -a 86400 >&2
        INBOX_LISTINGS=("$WORK_DIR/bpprod-inbox-all.s3.txt")
    fi
    local f
    for f in "${INBOX_LISTINGS[@]}"; do
        [[ -f "$f" ]] || echo "[!] Warning: inbox listing not found: $f" >&2
    done
}

# Print the user ID of dataset folder $1, from the inbox listing(s).
# A listing line ends with s3://<bucket>/<user>_lifescience-ri.eu/<DATASET_FOLDER>/...
lookup_user() {
    local folder="$1" f users
    prepare_listings
    users=$(
        for f in "${INBOX_LISTINGS[@]}"; do
            [[ -f "$f" ]] && awk -v d="$folder" '{ n = split($NF, p, "/"); if (n >= 5 && p[5] == d) print p[4] }' "$f"
        done | sort -u
    )
    if [[ -z "$users" ]]; then
        echo "[-] Error: dataset folder $folder not found in the inbox listing(s): ${INBOX_LISTINGS[*]}" >&2
        return 1
    fi
    if [[ $(printf '%s\n' "$users" | wc -l) -gt 1 ]]; then
        echo "[-] Error: dataset folder $folder belongs to more than one user; give USER_ID in the list file:" >&2
        printf '      %s\n' $users >&2
        return 1
    fi
    printf '%s' "$users" | sed 's/_lifescience-ri\.eu$/@lifescience-ri.eu/'
}

SUCCEEDED=()
FAILED=()
total=${#JOBS[@]}
n=0
for job in "${JOBS[@]}"; do
    n=$((n + 1))
    IFS='|' read -r DATASET_FOLDER USER_ID STATES <<< "$job"
    STATES="${STATES:-$DEFAULT_STATES}"

    echo "=========================================================================="
    echo " [$n/$total] Dataset: $DATASET_FOLDER"
    echo "=========================================================================="

    if [[ "$DATASET_FOLDER" == */* ]]; then
        echo "[-] Error: '$DATASET_FOLDER' must be a folder name, not a path." >&2
        FAILED+=("$DATASET_FOLDER (bad name)")
        continue
    fi

    if [[ -z "$USER_ID" ]]; then
        if ! USER_ID=$(lookup_user "$DATASET_FOLDER"); then
            FAILED+=("$DATASET_FOLDER (no user ID)")
            continue
        fi
    fi
    echo "[+] USER_ID: $USER_ID"
    echo "[+] States: ${STATES:-all}"

    if ! mkdir -p "$WORK_DIR/$DATASET_FOLDER"; then
        FAILED+=("$DATASET_FOLDER (mkdir failed)")
        continue
    fi

    args=(-u "$USER_ID" -d "$DATASET_FOLDER")
    [[ -n "$STATES" ]] && args+=(-s "$STATES")
    log="$WORK_DIR/$DATASET_FOLDER/fix_bpsubmit_submitted_or_archived.$(date +%Y%m%d_%H%M%S).log"

    # Answer "y" to every question. yes runs in a process substitution, so it
    # cannot fail the pipeline when the fix script stops reading.
    (
        cd "$WORK_DIR/$DATASET_FOLDER" && "$FIX_SCRIPT" "${args[@]}" < <(yes y)
    ) 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}

    if [[ $rc -eq 0 ]]; then
        echo "[+] Done: $DATASET_FOLDER (log: $log)"
        SUCCEEDED+=("$DATASET_FOLDER")
    else
        echo "[-] Failed: $DATASET_FOLDER, exit code $rc (log: $log)" >&2
        FAILED+=("$DATASET_FOLDER (exit $rc)")
    fi
done

echo
echo "=========================================================================="
echo " Summary: ${#SUCCEEDED[@]} succeeded, ${#FAILED[@]} failed, $total in total"
echo "=========================================================================="
for d in ${SUCCEEDED[@]+"${SUCCEEDED[@]}"}; do echo "  OK      $d"; done
for d in ${FAILED[@]+"${FAILED[@]}"}; do echo "  FAILED  $d"; done

[[ ${#FAILED[@]} -eq 0 ]]
