#!/usr/bin/env bash

# For each dataset of a batch_submit.sh list file, check that the ingestion is done and,
# if so, tag the uploader's conversation "ingested" and close it.
#
# A dataset is done when BOTH
#   1. bpsubmit_check_dataset_complete.sh reports it COMPLETE, and
#   2. its Kubernetes ingestion job (dataset-xxxxxxx in sda-prod) has the condition Complete.

set -uo pipefail

# The ticket API key is given only to the python3 call that updates the tickets: take it
# out of the environment before any other program (kubectl, the completeness check) runs
# (unset first: an inherited, exported variable of the same name would stay exported)
unset ticket_key
ticket_key="${TICKET_API_KEY:-${TICKET_PASSWORD:-}}"
unset TICKET_API_KEY TICKET_PASSWORD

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
    echo "  A dataset is ingested when it is COMPLETE (by ${CHECK_SCRIPT##*/}) AND its"
    echo "  job in ${NAMESPACE} is Complete. When every dataset listed for a conversation is"
    echo "  ingested, the tag '${INGESTED_TAG}' is added to the conversation and it is closed,"
    echo "  without a reply (the uploader gets no email). A conversation that is already closed"
    echo "  with the tag is left alone. A conversation is not changed if it is outside"
    echo "  TICKET_MAILBOX_ID (default 2); unless, for every dataset folder listed for it, an"
    echo "  agent reply names the folder and says it passed validation (the reply sent by"
    echo "  submit_dataset.sh); if anything but agent replies came after the newest such reply"
    echo "  (e.g. a question of the uploader), or a draft exists; or if it changes while it is"
    echo "  checked. When in doubt, a ticket is left open."
    echo "  Each run writes the completeness check to a new folder OUTDIR/run.XXXXXX."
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
# bash drops NUL bytes when it reads a line, which could join two numbers: refuse such a file
if [[ $(LC_ALL=C tr -cd '\000' < "$LIST_FILE" | wc -c) -gt 0 ]]; then
    echo "[-] Error: List file '$LIST_FILE' contains NUL bytes." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# Prerequisites
# ------------------------------------------------------------------------------
missing=()
for cmd in kubectl awk; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
[[ -f "$CHECK_SCRIPT" ]] || missing+=("$CHECK_SCRIPT")
# Only a run that updates tickets needs python3 and the ticket helper
if [[ $DRY_RUN -eq 0 ]]; then
    command -v python3 >/dev/null 2>&1 || missing+=("python3")
    [[ -f "$SEND_EMAIL_SCRIPT" ]] || missing+=("$SEND_EMAIL_SCRIPT")
fi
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
    if [[ -z "$ticket_key" ]]; then
        command -v vault >/dev/null 2>&1 || { echo "[-] Error: TICKET_API_KEY is not set and vault is not installed." >&2; exit 1; }
        export VAULT_ADDR="${VAULT_ADDR:-https://vault.nbis.se}"
        echo "[+] TICKET_API_KEY is not set, reading it from vault..."
        if ! ticket_key=$(vault kv get -field=apikey bp-secrets/bp-tickets) || [[ -z "$ticket_key" ]]; then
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
# Conversations with a rejected line: never closed, a dataset of theirs may be missing
BLOCKED_CONVS=" "
BLOCK_ALL=0
line_no=0
# Only blank lines and comments are skipped; every other line is validated. The last line
# may have no newline: read still sets it, so it is processed too.
while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line_no=$((line_no + 1))
    line="${line%$'\r'}"
    if [[ -z "$(trim "$line")" || "$(trim "$line")" == \#* ]]; then line=""; continue; fi
    IFS='|' read -r folder conv _ <<< "$line"
    line=""
    folder=$(trim "${folder:-}")
    conv=$(trim "${conv:-}")
    # The conversation id first: a line whose conversation is unknown blocks every close,
    # since it may belong to any conversation of the list
    if [[ ! "$conv" =~ ^[0-9]+$ ]]; then
        echo "[-] Line ${line_no}: CONVERSATION_ID '${conv}' for '${folder}' is missing or not a number. Skipping." >&2
        BAD+=("${folder} (line ${line_no}: missing or invalid CONVERSATION_ID)")
        BLOCK_ALL=1
        continue
    fi
    # One spelling per conversation (00123 and 123 are the same ticket)
    conv="${conv#"${conv%%[!0]*}"}"
    if [[ -z "$conv" || ${#conv} -gt 18 ]]; then
        echo "[-] Line ${line_no}: CONVERSATION_ID for '${folder}' is 0 or longer than 18 digits. Skipping." >&2
        BAD+=("${folder} (line ${line_no}: invalid CONVERSATION_ID)")
        BLOCK_ALL=1
        continue
    fi
    # The folder name becomes a kubectl argument: allow only plain names. A line with a bad
    # folder holds its conversation: one of its datasets cannot be checked
    if [[ ! "$folder" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
        echo "[-] Line ${line_no}: DATASET_FOLDER '${folder}' is not a valid folder name. Skipping." >&2
        BAD+=("${folder} (line ${line_no}: invalid DATASET_FOLDER)")
        BLOCKED_CONVS+="$conv "
        continue
    fi
    FOLDERS+=("$folder")
    CONVS+=("$conv")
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
# Every run checks into its own new folder, so neither a summary.tsv left from an earlier
# run nor one written by another run at the same time can be read
mkdir -p "$OUTDIR" || exit 1
RUN_DIR=$(mktemp -d "$OUTDIR/run.XXXXXX") || exit 1
echo "[+] Completeness check output: ${RUN_DIR}"
check_list="$RUN_DIR/datasets.txt"
printf '%s\n' "${FOLDERS[@]}" > "$check_list"
SUMMARY="$RUN_DIR/summary.tsv"
# Exit code 1 means some dataset is not complete (or an error): the verdicts are in the summary
check_rc=0
bash "$CHECK_SCRIPT" -o "$RUN_DIR" -l "$check_list" < /dev/null || check_rc=$?
if [[ $check_rc -gt 1 || ! -s "$SUMMARY" ]]; then
    echo "[-] Error: the completeness check failed (exit code ${check_rc}) or wrote no ${SUMMARY}. No ticket was changed." >&2
    exit 1
fi
# The columns are found by their header names, so a new column in the check does not shift them
if ! awk -F'\t' 'NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "input") ic = i; if ($i == "verdict") vc = i }; exit !(ic && vc) }' "$SUMMARY"; then
    echo "[-] Error: ${SUMMARY} has no 'input' or 'verdict' column. No ticket was changed." >&2
    exit 1
fi

# Verdict of one input: COMPLETE only if it has rows and all of them are COMPLETE
# (a folder mapped to several accessions has one row per accession)
# Each row of the input must also be for that very folder (the check resolves names that do
# not start with DATASET_ as accessions, which can give another folder).
completeness_of() {
    INP="$1" awk -F'\t' '
        NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "input") ic = i; if ($i == "folder") fc = i; if ($i == "verdict") vc = i; if ($i == "note") nc = i }; next }
        $ic == ENVIRON["INP"] {
            n++
            if (!fc || $fc != ENVIRON["INP"]) { bad = 1; v = "OTHER_FOLDER: " (fc ? $fc : "no folder column") }
            else if ($vc != "COMPLETE") { bad = 1; v = $vc ((nc && $nc != "") ? ": " $nc : "") }
        }
        END { if (n == 0) print "NOT_CHECKED"; else if (bad) print v; else print "COMPLETE" }' "$SUMMARY"
}

# The dataset accessions the check found COMPLETE for a folder, one per line
accessions_of() {
    INP="$1" awk -F'\t' '
        NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "input") ic = i; if ($i == "accession") ac = i; if ($i == "verdict") vc = i }; next }
        ac && $ic == ENVIRON["INP"] && $vc == "COMPLETE" && $ac != "" { print $ac }' "$SUMMARY"
}

# State of the ingestion job of a folder: COMPLETED, FAILED, RUNNING, NOT_FOUND, ERROR, or
# OTHER_FOLDER when the job of that name was made for another folder (DATASET_ABC and
# DATASET_AbC give the same job name): the DATASET_FOLDER of the job must match exactly
job_state() {
    local folder="$1" job="$2" out
    if ! out=$(kubectl -n "$NAMESPACE" get job --request-timeout=20s \
            -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}FOLDER={.spec.template.spec.containers[*].env[?(@.name=="DATASET_FOLDER")].value}{"\n"}DATASET_ID={.spec.template.spec.containers[*].env[?(@.name=="DATASET_ID")].value}{"\n"}' \
            -- "$job" 2>&1); then
        if grep -q 'NotFound' <<< "$out"; then echo "NOT_FOUND"; else echo "ERROR"; fi
        return
    fi
    local dataset_id
    dataset_id=$(sed -n 's/^DATASET_ID=//p' <<< "$out" | head -1)
    if ! grep -qxF "FOLDER=${folder}" <<< "$out"; then echo "OTHER_FOLDER"
    # The job must be the submission the completeness check verified (a folder submitted
    # again gets a new dataset id and a new job)
    elif [[ -z "$dataset_id" ]] || ! grep -qxF -- "$dataset_id" <<< "$(accessions_of "$folder")"; then
        echo "OTHER_DATASET_ID(${dataset_id:-none})"
    elif grep -qx 'Complete=True' <<< "$out"; then echo "COMPLETED"
    elif grep -qx 'Failed=True' <<< "$out"; then echo "FAILED"
    else echo "RUNNING"
    fi
}

# Add the tag to a conversation (keeping its tags) and close it. Arguments: conversation id,
# then the dataset folders listed for it.
# Prints "closed" or "already"; exits non-zero on error. So that a wrong id in the list
# cannot close someone else's ticket, the conversation must be in the mailbox
# TICKET_MAILBOX_ID, and for every folder an agent reply must say that it passed validation
# (submit_dataset.sh's "validation successful" reply names the folder). Whenever anything
# is uncertain, the ticket is left open: it can always be closed by hand.
close_conversation() {
    TICKET_API_KEY="$ticket_key" python3 -I - "$BATCH_SUBMIT_DIR" "$INGESTED_TAG" "$@" <<'PY'
import json, re, sys
from datetime import datetime, timezone
from html.parser import HTMLParser
sys.path.insert(0, sys.argv[1])
import send_email_through_bptickets as t

tag, cid, folders = sys.argv[2], int(sys.argv[3]), sys.argv[4:]
s = t.get_settings(require_send=True)
def read():
    _, raw = t._request(s, "GET", f"/api/conversations/{cid}?embed=threads,tags")
    c = json.loads(raw)
    if not isinstance(c, dict):
        raise t.TicketError("cannot read the conversation")
    return c

def tag_list(c):
    """The conversation's tag names as they are; None if the response has no valid tag list."""
    emb = c.get("_embedded") or {}
    if "tags" in c: tags = c.get("tags")
    elif "tags" in emb: tags = emb.get("tags")
    else: return None
    if not isinstance(tags, list): return None
    names = []
    for x in tags:
        name = x.get("name") if isinstance(x, dict) else x
        if not isinstance(name, str) or not name: return None
        names.append(name)
    return names

def tag_names(c):
    """The conversation's tags (casefolded); None if the response has no valid tag list."""
    names = tag_list(c)
    return None if names is None else {n.casefold() for n in names}

def snapshot(c):
    """What must not change between the checks and the close: status, state, mailbox and
    every thread with its type, state and text (a new or edited reply or note means someone
    is working on it)."""
    ths = (c.get("_embedded") or {}).get("threads", [])
    return (c.get("status"), c.get("state"), c.get("mailboxId"),
            sorted(json.dumps([x.get("id"), x.get("type"), x.get("state"), x.get("createdAt"), x.get("body")], default=str)
                   for x in ths if isinstance(x, dict)))

try:
    conv = read()
    mailbox = conv.get("mailboxId")
    if mailbox is None or str(mailbox) != s["mailbox_id"]:
        raise t.TicketError(f"is in mailbox {mailbox}, not {s['mailbox_id']} (TICKET_MAILBOX_ID); not changed")
    state = conv.get("state")
    if state not in (None, "published"):
        raise t.TicketError(f"has state '{state}' (deleted or draft); not changed")
    status = conv.get("status")
    if status not in ("active", "pending", "closed"):
        raise t.TicketError(f"has status '{status}'; not changed")
    # Before the thread checks: a ticket already closed with the tag is done, whatever happened in it
    names = tag_names(conv)
    if names is None:
        raise t.TicketError("its tags cannot be read; left open")
    has_tag = tag.casefold() in names
    if has_tag:
        if status == "closed":
            print("already")
            sys.exit(0)
        # Tagged before, open again: the uploader wrote back after ingestion (or an earlier
        # close failed). Someone has to read it: never close it again automatically.
        raise t.TicketError(f"already has the tag '{tag}' but is {status} again (uploader replied?); "
                            "not closed again, check it by hand")
    all_threads = [x for x in (conv.get("_embedded") or {}).get("threads", []) if isinstance(x, dict)]
    # Any draft (an agent is writing a reply) means someone is working on it
    if any(x.get("state") not in (None, "published") for x in all_threads):
        raise t.TicketError("has a draft or unpublished thread; left open")
    # The newest message must be a reply sent by an agent: a newer message of the uploader
    # (a question, or a thanks), an internal note or any other kind of thread (e.g. chat) is
    # for a person to read. Only lineitems (status changes, assignments) are not messages.
    talk = [x for x in all_threads if x.get("type") != "lineitem"]
    # The order must be known: every thread needs a valid time (compared as a time in UTC,
    # not as text) and a numeric id
    def when(x):
        v = str(x.get("createdAt") or "")
        if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)", v):
            raise ValueError(v)
        return datetime.fromisoformat(v.replace("Z", "+00:00")).astimezone(timezone.utc)
    try:
        keyed = [((when(x), int(str(x.get("id")))), x) for x in talk]
    except ValueError:
        raise t.TicketError("the order of its threads cannot be read (time or id missing or invalid); left open")
    talk = [x for _, x in sorted(keyed, key=lambda kx: kx[0])]
    if not talk or talk[-1].get("type") != "message":
        last = talk[-1].get("type") if talk else "none"
        raise t.TicketError(f"its newest thread is not a reply sent by an agent ({last}); left open")
    # Only replies sent by an agent count (like submit_dataset.sh's "validation successful"
    # reply): not the subject or the uploader's messages, not drafts, not internal notes
    threads = [x for x in (conv.get("_embedded") or {}).get("threads", [])
               if isinstance(x, dict) and x.get("type") == "message" and x.get("state") in (None, "published")]
    # Visible text only: names inside tags (e.g. a link target), attributes or comments do not
    # count, nor text that is not shown (script, style, display:none, ...). Inline tags join
    # their text (<b>A</b>.v2 is "A.v2"); block tags separate it.
    class Text(HTMLParser):
        # blockquote: text the agent quoted (e.g. the uploader's message) does not count
        HIDDEN = {"script", "style", "head", "title", "template", "noscript", "blockquote"}
        BLOCK = {"p", "br", "div", "li", "ul", "ol", "tr", "td", "th", "table", "blockquote",
                 "h1", "h2", "h3", "h4", "h5", "h6", "hr", "pre"}
        VOID = {"br", "hr", "img", "input", "meta", "link", "wbr", "area", "base", "col"}
        def __init__(self):
            super().__init__(convert_charrefs=True)
            self.parts = []
            self.stack = []  # (tag, hidden) of the open elements
        def hidden(self):
            return any(h for _, h in self.stack)
        def handle_starttag(self, tag, attrs):
            a = dict(attrs or [])
            style = re.sub(r"\s+", "", str(a.get("style") or "")).lower()
            hide = tag in self.HIDDEN or "hidden" in a or "display:none" in style or "visibility:hidden" in style
            # A hidden element takes no space: no line break for it either
            if tag in self.BLOCK and not hide and not self.hidden(): self.parts.append("\n")
            if tag in self.VOID: return
            self.stack.append((tag, hide))
        def handle_startendtag(self, tag, attrs):
            # Browsers ignore the "/" of a non-void element (<div hidden/> opens a div)
            if tag not in self.VOID:
                return self.handle_starttag(tag, attrs)
            a = dict(attrs or [])
            style = re.sub(r"\s+", "", str(a.get("style") or "")).lower()
            hide = tag in self.HIDDEN or "hidden" in a or "display:none" in style or "visibility:hidden" in style
            if tag in self.BLOCK and not hide and not self.hidden(): self.parts.append("\n")
        def handle_endtag(self, tag):
            was_hidden = self.hidden()
            for i in range(len(self.stack) - 1, -1, -1):
                if self.stack[i][0] == tag:
                    del self.stack[i:]
                    break
            if tag in self.BLOCK and not was_hidden: self.parts.append("\n")
        def handle_data(self, data):
            if not self.hidden(): self.parts.append(data)
    def visible(body):
        parser = Text()
        parser.feed(body)
        parser.close()
        return "".join(parser.parts)
    # The validation reply of each folder: an agent reply with the sentence submit_dataset.sh
    # sends, "We are pleased to inform you that your submission in the folder <b>X</b> has
    # successfully passed validation", with exactly this
    # folder in it (not "has not passed", not another folder's sentence). Replies worded
    # differently do not count: the ticket is then left open. The latest such reply of each
    # folder counts, so an earlier "validation failed" reply and the uploader's answer to it
    # come before it.
    def passed(f, txt):
        # The words of the sentence in any case and spacing, the folder name exactly
        return re.search(r"(?i:we\s+are\s+pleased\s+to\s+inform\s+you\s+that\s+your\s+submission\s+in\s+the\s+folder)\s+"
                         + re.escape(f) + r"\s+(?i:has\s+successfully\s+passed\s+validation)\.", txt)
    texts = [(x, visible(str(x.get("body") or ""))) for x in threads]
    missing = [f for f in folders if not any(passed(f, txt) for _, txt in texts)]
    if missing:
        raise t.TicketError(f"no agent reply says that the folder {', '.join(missing)} has successfully passed "
                            "validation (wrong conversation id, or a reply worded differently); left open")
    # Only agent replies may follow the newest validation reply of each folder: anything the
    # uploader (or anyone else) wrote after any of them, even if an agent answered it, may
    # still be pending. (With several datasets, a message between the replies of two of them
    # therefore also leaves the ticket open.)
    def newest(f):
        return max(i for i, x in enumerate(talk) if any(x is y and passed(f, txt) for y, txt in texts))
    anchor = min(newest(f) for f in folders)
    later = [x.get("type") for x in talk[anchor + 1:] if x.get("type") != "message"]
    if later:
        raise t.TicketError(f"has threads after the reply that says the dataset passed validation ({', '.join(later)}); left open")
    before = snapshot(conv)
    again = read()
    if snapshot(again) != before or tag_names(again) != names:
        raise t.TicketError("changed while it was being checked; left open")
    # Replace the tag list with the one read and checked above plus the tag (no second,
    # unchecked read of the tags, which could drop existing ones)
    t._request(s, "PUT", f"/api/conversations/{cid}/tags", {"tags": tag_list(again) + [tag]})
    # Read it once more right before closing: anything new (a reply, a note, a status change)
    # leaves it open. It then has the tag while open and is held for a person on the next run.
    last = read()
    if snapshot(last) != before or tag_names(last) != names | {tag.casefold()}:
        raise t.TicketError(f"changed while it was being tagged; the tag '{tag}' is on it, but it is left open")
    try:
        t._request(s, "PUT", f"/api/conversations/{cid}", {"status": "closed", "byUser": int(s["user_id"])})
    except Exception as e:
        raise t.TicketError(f"the tag '{tag}' is on it, but closing it failed: {e}") from e
    print("closed")
except Exception as e:  # any failure or doubt: report it and leave the ticket as it is
    print(f"conversation #{cid}: {e}", file=sys.stderr)
    sys.exit(1)
PY
}

# ------------------------------------------------------------------------------
# 2. Job status of every dataset
# ------------------------------------------------------------------------------
CLOSED=()
ALREADY=()
READY=()
NOT_DONE=()
HELD=()
TICKET_FAILED=()
INGESTED_OK=()

for i in "${!FOLDERS[@]}"; do
    folder="${FOLDERS[$i]}"
    conv="${CONVS[$i]}"
    # Job name as made by bpctl render: the folder in lower case, '_' replaced by '-'
    job=$(tr '[:upper:]' '[:lower:]' <<< "${folder//_/-}")
    completeness=$(completeness_of "$folder")
    jstate=$(job_state "$folder" "$job")
    echo "== ${folder} (conversation #${conv}): check=${completeness}, job ${job}=${jstate}"
    if [[ "$completeness" == "COMPLETE" && "$jstate" == "COMPLETED" ]]; then
        INGESTED_OK[i]=1
    else
        INGESTED_OK[i]=0
        NOT_DONE+=("${folder} (conversation #${conv}): check=${completeness}, job=${jstate}")
    fi
done

# ------------------------------------------------------------------------------
# 3. Close each conversation once ALL its datasets are ingested
#    (several datasets of one uploader can share a conversation)
# ------------------------------------------------------------------------------
seen=" "
for i in "${!FOLDERS[@]}"; do
    conv="${CONVS[$i]}"
    [[ "$seen" == *" $conv "* ]] && continue
    seen+="$conv "
    folders=()
    pending=()
    for j in "${!FOLDERS[@]}"; do
        [[ "${CONVS[$j]}" == "$conv" ]] || continue
        folders+=("${FOLDERS[$j]}")
        [[ "${INGESTED_OK[j]}" -eq 1 ]] || pending+=("${FOLDERS[$j]}")
    done
    label="$(echo "${folders[@]}" | tr ' ' ',') (conversation #${conv})"
    if [[ $BLOCK_ALL -eq 1 ]]; then
        HELD+=("${label}: a line of the list has an invalid CONVERSATION_ID, so nothing is closed")
        continue
    fi
    if [[ "$BLOCKED_CONVS" == *" $conv "* ]]; then
        HELD+=("${label}: another line of this conversation is invalid")
        continue
    fi
    if [[ ${#pending[@]} -gt 0 ]]; then
        # Only report the conversation as held if some of its datasets are done
        if [[ ${#pending[@]} -lt ${#folders[@]} ]]; then
            HELD+=("${label}: waiting for $(echo "${pending[@]}" | tr ' ' ',')")
        fi
        continue
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        READY+=("$label")
        continue
    fi
    # Check the jobs again right before the ticket is touched: a job can be replaced (e.g. a
    # restarted job) while the other conversations are handled
    changed=""
    for f in "${folders[@]}"; do
        j=$(tr '[:upper:]' '[:lower:]' <<< "${f//_/-}")
        st=$(job_state "$f" "$j")
        [[ "$st" == "COMPLETED" ]] || changed+="${f}=${st} "
    done
    if [[ -n "$changed" ]]; then
        echo "[-] conversation #${conv}: a job changed during the run (${changed% }); left open." >&2
        TICKET_FAILED+=("$label")
        continue
    fi
    if result=$(close_conversation "$conv" "${folders[@]}" < /dev/null); then
        if [[ "$result" == "already" ]]; then
            echo "   conversation #${conv} was already closed with the tag '${INGESTED_TAG}'."
            ALREADY+=("$label")
        else
            echo "   conversation #${conv}: tag '${INGESTED_TAG}' added, closed."
            CLOSED+=("$label")
        fi
    else
        echo "[-] conversation #${conv} was NOT closed." >&2
        TICKET_FAILED+=("$label")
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
    print_list "Ingested, would be tagged '${INGESTED_TAG}' and closed (ticket state not read)" "+" ${READY[@]+"${READY[@]}"}
else
    echo " Summary"
    echo "=========================================================================="
    print_list "Tagged '${INGESTED_TAG}' and closed" "+" ${CLOSED[@]+"${CLOSED[@]}"}
    print_list "Already closed with the tag" "+" ${ALREADY[@]+"${ALREADY[@]}"}
    print_list "Ingested, but the conversation was NOT closed (refused or API error, see above)" "-" ${TICKET_FAILED[@]+"${TICKET_FAILED[@]}"}
fi
print_list "Not (yet) ingested" "-" ${NOT_DONE[@]+"${NOT_DONE[@]}"}
print_list "Conversation left open: another of its datasets is not ingested or its line is invalid" "-" ${HELD[@]+"${HELD[@]}"}
print_list "Invalid lines" "-" ${BAD[@]+"${BAD[@]}"}

if [[ ${#NOT_DONE[@]} -gt 0 || ${#TICKET_FAILED[@]} -gt 0 || ${#BAD[@]} -gt 0 ]]; then
    exit 1
fi
exit 0
