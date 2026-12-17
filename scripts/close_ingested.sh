#!/usr/bin/env bash

# For each dataset of a batch_submit.sh list file, check that the ingestion is done and,
# if so, tag the uploader's conversation "ingested" and close it.
#
# A dataset is done when BOTH
#   1. bpsubmit_check_dataset_complete.sh reports it COMPLETE, and
#   2. its Kubernetes ingestion job (dataset-xxxxxxx in sda-prod) has the condition Complete.

set -uo pipefail

INGESTED_TAG="ingested"
NAMESPACE="sda-prod"
SCRIPT_PATH=$(cd "$(dirname "$0")" && pwd)
# The completeness check lives next to this script
CHECK_SCRIPT="${CHECK_SCRIPT:-$SCRIPT_PATH/bpsubmit_check_dataset_complete.sh}"
# The ticket helper comes from sda-bpctl's batch-submit folder
BATCH_SUBMIT_DIR="${BATCH_SUBMIT_DIR:-/data3/project-sda/sda-bpctl/batch-submit}"
SEND_EMAIL_SCRIPT="$BATCH_SUBMIT_DIR/send_email_through_bptickets.py"

usage() {
    echo "Usage: $0 [--dry-run] [-o OUTDIR] LIST_FILE"
    echo ""
    echo "  LIST_FILE  The list file given to batch_submit.sh, '|' delimited:"
    echo "             DATASET_FOLDER|CONVERSATION_ID[|MAIL_UPLOADER|MAIL_UPLOADER_NAME]"
    echo "             Empty lines and lines starting with '#' are ignored; the email and name"
    echo "             columns are not used."
    echo "  --dry-run  Only check and report; the tickets are not changed."
    echo "  -o OUTDIR  Output directory of the completeness check (default: check_complete)."
    echo ""
    echo "  For every dataset that is COMPLETE (by ${CHECK_SCRIPT##*/}) AND whose job"
    echo "  in ${NAMESPACE} is Complete, the tag '${INGESTED_TAG}' is added to the conversation and"
    echo "  the conversation is closed. A conversation that is already closed with the tag is"
    echo "  left alone."
    echo ""
    echo "  Environment: CHECK_SCRIPT (default ${CHECK_SCRIPT}),"
    echo "  BATCH_SUBMIT_DIR, the sda-bpctl folder with send_email_through_bptickets.py (default"
    echo "  ${BATCH_SUBMIT_DIR}), KUBECONFIG (default"
    echo "  ~/.sda/kubeconfig_bp.yaml), TICKET_USER_ID (your agent id, required unless --dry-run),"
    echo "  TICKET_API_KEY (read from vault if not set)."
    echo ""
    echo "Exit code: 0 if every dataset was closed (or already was), 1 otherwise."
    exit 1
}

DRY_RUN=0
OUTDIR="check_complete"
LIST_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        -o) [[ $# -ge 2 ]] || usage; OUTDIR="$2"; shift 2 ;;
        -h|--help) usage ;;
        -*) echo "[-] Error: unknown option '$1'." >&2; usage ;;
        *)
            [[ -z "$LIST_FILE" ]] || { echo "[-] Error: give only one LIST_FILE." >&2; usage; }
            LIST_FILE="$1"; shift ;;
    esac
done
[[ -n "$LIST_FILE" ]] || usage
[[ -f "$LIST_FILE" ]] || { echo "[-] Error: List file '$LIST_FILE' not found." >&2; exit 1; }

# ------------------------------------------------------------------------------
# Prerequisites
# ------------------------------------------------------------------------------
missing=()
for cmd in kubectl python3 awk; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
[[ -f "$CHECK_SCRIPT" ]] || missing+=("$CHECK_SCRIPT")
[[ -f "$SEND_EMAIL_SCRIPT" ]] || missing+=("$SEND_EMAIL_SCRIPT")
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "[-] Error: missing: ${missing[*]}" >&2
    exit 1
fi

export KUBECONFIG="${KUBECONFIG:-$HOME/.sda/kubeconfig_bp.yaml}"
if ! kubectl -n "$NAMESPACE" get jobs --request-timeout=20s >/dev/null 2>&1; then
    echo "[-] Error: 'kubectl -n ${NAMESPACE} get jobs' failed with KUBECONFIG '${KUBECONFIG}' (expired credentials, VPN, wrong file?)." >&2
    exit 1
fi

if [[ $DRY_RUN -eq 0 ]]; then
    if ! [[ "${TICKET_USER_ID:-}" =~ ^[0-9]+$ ]]; then
        echo "[-] Error: TICKET_USER_ID must be set to a number (your agent id, the number in https://tickets.nbis.se/users/profile/<id>)." >&2
        exit 1
    fi
    export TICKET_MAILBOX_ID="${TICKET_MAILBOX_ID:-2}"
    if [[ -z "${TICKET_API_KEY:-${TICKET_PASSWORD:-}}" ]]; then
        export VAULT_ADDR="${VAULT_ADDR:-https://vault.nbis.se}"
        echo "[+] TICKET_API_KEY is not set, reading it from vault..."
        if TICKET_API_KEY=$(vault kv get -field=apikey bp-secrets/bp-tickets) && [[ -n "$TICKET_API_KEY" ]]; then
            export TICKET_API_KEY
        else
            echo "[-] Error: could not read TICKET_API_KEY from vault (bp-secrets/bp-tickets)." >&2
            exit 1
        fi
    fi
else
    echo "[batch] DRY RUN: only checking; no ticket is changed."
fi

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# ------------------------------------------------------------------------------
# Read the list file
# ------------------------------------------------------------------------------
FOLDERS=()
CONVS=()
BAD=()
line_no=0
while IFS='|' read -r folder conv _ || [[ -n "${folder:-}" ]]; do
    line_no=$((line_no + 1))
    folder=$(trim "${folder:-}"); folder="${folder%$'\r'}"
    conv=$(trim "${conv:-}"); conv="${conv%$'\r'}"
    if [[ -z "$folder" || "$folder" == \#* ]]; then folder=""; continue; fi
    if [[ ! "$conv" =~ ^[0-9]+$ ]]; then
        echo "[-] Line ${line_no}: CONVERSATION_ID '${conv}' for '${folder}' is missing or not a number. Skipping." >&2
        BAD+=("${folder} (line ${line_no}: missing or invalid CONVERSATION_ID)")
        folder=""; continue
    fi
    FOLDERS+=("$folder")
    CONVS+=("$conv")
    folder=""
done < "$LIST_FILE"

if [[ ${#FOLDERS[@]} -eq 0 ]]; then
    echo "[-] Error: no dataset in '$LIST_FILE'." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# 1. Completeness check, once for all datasets
# ------------------------------------------------------------------------------
echo "=========================================================================="
echo " [batch] Checking completeness of ${#FOLDERS[@]} dataset(s) (output: ${OUTDIR})"
echo "=========================================================================="
check_list=$(mktemp "${TMPDIR:-/tmp}/close_ingested.XXXXXX") || exit 1
trap 'rm -f "$check_list"' EXIT
printf '%s\n' "${FOLDERS[@]}" > "$check_list"
# Exit code 1 only means some dataset is not complete: read the verdicts from the summary
bash "$CHECK_SCRIPT" -o "$OUTDIR" -l "$check_list" < /dev/null
SUMMARY="$OUTDIR/summary.tsv"
if [[ ! -s "$SUMMARY" ]]; then
    echo "[-] Error: the completeness check wrote no ${SUMMARY}. No ticket was changed." >&2
    exit 1
fi

# Verdict of one input: COMPLETE only if it has rows and all of them are COMPLETE
# (a folder mapped to several accessions has one row per accession)
completeness_of() {
    awk -F'\t' -v inp="$1" '
        NR > 1 && $1 == inp { n++; if ($13 != "COMPLETE") { bad = 1; v = $13 ($14 != "" ? ": " $14 : "") } }
        END { if (n == 0) print "NOT_CHECKED"; else if (bad) print v; else print "COMPLETE" }' "$SUMMARY"
}

# State of the ingestion job: COMPLETED, FAILED, RUNNING or NOT_FOUND
job_state() {
    local job="$1" out
    if ! out=$(kubectl -n "$NAMESPACE" get job "$job" --request-timeout=20s \
            -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' 2>&1); then
        if grep -q 'NotFound' <<< "$out"; then echo "NOT_FOUND"; else echo "ERROR"; fi
        return
    fi
    if grep -qx 'Complete=True' <<< "$out"; then echo "COMPLETED"
    elif grep -qx 'Failed=True' <<< "$out"; then echo "FAILED"
    else echo "RUNNING"
    fi
}

# Add the tag to a conversation (keeping its tags) and close it.
# Prints "closed" or "already"; exits non-zero on error.
close_conversation() {
    python3 - "$BATCH_SUBMIT_DIR" "$1" "$INGESTED_TAG" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import send_email_through_bptickets as t

cid, tag = int(sys.argv[2]), sys.argv[3]
s = t.get_settings(require_send=True)
try:
    _, raw = t._request(s, "GET", f"/api/conversations/{cid}?embed=tags")
    conv = json.loads(raw)
    tags = conv.get("tags") or (conv.get("_embedded") or {}).get("tags") or []
    names = [x.get("name", "") if isinstance(x, dict) else str(x) for x in tags]
    if conv.get("status") == "closed" and tag in names:
        print("already")
        sys.exit(0)
    if tag not in names:
        t.add_tags(s, cid, [tag], keep_existing=True)
    uid = int(s["user_id"])
    t._request(s, "PUT", f"/api/conversations/{cid}", {"status": "closed", "byUser": uid})
    print("closed")
except (t.TicketError, ValueError) as e:
    print(f"conversation #{cid}: {e}", file=sys.stderr)
    sys.exit(1)
PY
}

# ------------------------------------------------------------------------------
# 2. Job status and 3. close the conversation
# ------------------------------------------------------------------------------
CLOSED=()
ALREADY=()
READY=()
NOT_DONE=()
TICKET_FAILED=()

for i in "${!FOLDERS[@]}"; do
    folder="${FOLDERS[$i]}"
    conv="${CONVS[$i]}"
    # Job name as made by bpctl render: the folder in lower case, '_' replaced by '-'
    job=$(tr '[:upper:]' '[:lower:]' <<< "${folder//_/-}")
    completeness=$(completeness_of "$folder")
    jstate=$(job_state "$job")
    echo "== ${folder} (conversation #${conv}): check=${completeness}, job ${job}=${jstate}"

    if [[ "$completeness" != "COMPLETE" || "$jstate" != "COMPLETED" ]]; then
        NOT_DONE+=("${folder} (conversation #${conv}): check=${completeness}, job=${jstate}")
        continue
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        READY+=("${folder} (conversation #${conv})")
        continue
    fi
    if result=$(close_conversation "$conv" < /dev/null); then
        if [[ "$result" == "already" ]]; then
            echo "   conversation #${conv} was already closed with the tag '${INGESTED_TAG}'."
            ALREADY+=("${folder} (conversation #${conv})")
        else
            echo "   conversation #${conv}: tag '${INGESTED_TAG}' added, closed."
            CLOSED+=("${folder} (conversation #${conv})")
        fi
    else
        echo "[-] ${folder}: updating conversation #${conv} FAILED." >&2
        TICKET_FAILED+=("${folder} (conversation #${conv})")
    fi
done

# ------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------
print_list() {
    local label="$1" mark="$2"; shift 2
    echo "${label} ($#):"
    for x in "$@"; do echo "    ${mark} $x"; done
}

echo ""
echo "=========================================================================="
if [[ $DRY_RUN -eq 1 ]]; then
    echo " DRY RUN summary (no ticket was changed)"
    echo "=========================================================================="
    print_list "Ingested, would be tagged '${INGESTED_TAG}' and closed" "+" ${READY[@]+"${READY[@]}"}
else
    echo " Summary"
    echo "=========================================================================="
    print_list "Tagged '${INGESTED_TAG}' and closed" "+" ${CLOSED[@]+"${CLOSED[@]}"}
    print_list "Already closed with the tag" "+" ${ALREADY[@]+"${ALREADY[@]}"}
    print_list "Ingested, but updating the conversation FAILED" "-" ${TICKET_FAILED[@]+"${TICKET_FAILED[@]}"}
fi
print_list "Not (yet) ingested" "-" ${NOT_DONE[@]+"${NOT_DONE[@]}"}
print_list "Invalid lines" "-" ${BAD[@]+"${BAD[@]}"}

if [[ ${#NOT_DONE[@]} -gt 0 || ${#TICKET_FAILED[@]} -gt 0 || ${#BAD[@]} -gt 0 ]]; then
    exit 1
fi
exit 0
