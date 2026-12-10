#!/usr/bin/env bash
# Delete inbox left-overs of datasets that are already ingested and mapped.
#
# Input: one or more "s3cmd ls -r" listing files of the objects to consider,
# e.g. the objects of COMPLETE datasets still in s3://inbox-2024-01.
# Lines look like: "2026-04-02 10:11  152M  s3://<bucket>/<user_>/<DATASET_X>/<path>"
#
# An object is deleted only when ALL of these hold:
#   - it is not under LANDING_PAGE/ or PRIVATE/ (those are never mapped; they
#     are moved to the metadata bucket and are left for a separate check),
#   - the database has a file for the same user and path, and the newest such
#     file is mapped to a dataset,
#   - the object is not newer than that file's created_at (+3 hours margin, covers time zones), so
#     a later re-upload of the same path that was never registered is kept.
# Everything else is kept and listed with the reason.
#
# Default is a dry run that writes the plan. With -delete the objects marked
# DELETE are removed with "s3cmd del" after one confirmation (-y skips it).
#
# Usage: delete_inbox_leftovers_mapped.sh [-delete [-y]] [-o OUTDIR] [-c S3CMD_CONFIG]
#            [-namespace NS] [-db-service SVC] [-db-retries N] LISTING_FILE...
set -euo pipefail

namespace="sda-prod"
service="svc/postgres-cluster-ro"
s3cfg="$HOME/.sda/s3cmd-bp-master-inbox.conf"
outdir="inbox_leftovers_$(date +%Y%m%d_%H%M%S)"
do_delete=false
assume_yes=false
db_retries=5
listings=()

usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -delete) do_delete=true; shift ;;
        -y) assume_yes=true; shift ;;
        -o) outdir="$2"; shift 2 ;;
        -c) s3cfg="$2"; shift 2 ;;
        -namespace) namespace="$2"; shift 2 ;;
        -db-service) service="$2"; shift 2 ;;
        -db-retries) db_retries="$2"; shift 2 ;;
        -h|--help) usage 0 ;;
        -*) echo "Unknown option $1" >&2; usage 1 ;;
        *) listings+=("$1"); shift ;;
    esac
done
[[ ${#listings[@]} -gt 0 ]] || { echo "Error: no listing file given" >&2; usage 1; }
[[ -f "$s3cfg" ]] || { echo "Error: s3cmd config $s3cfg not found" >&2; exit 1; }

mkdir -p "$outdir"
objects="$outdir/objects.txt"   # time|url|bucket|user_|user|path
awk '$NF ~ /^s3:\/\// {
        url = $NF; rest = url; sub(/^s3:\/\//, "", rest)
        n = index(rest, "/"); bucket = substr(rest, 1, n - 1); rest = substr(rest, n + 1)
        n = index(rest, "/"); uu = substr(rest, 1, n - 1); path = substr(rest, n + 1)
        u = uu; sub(/_lifescience-ri\.eu$/, "@lifescience-ri.eu", u); sub(/_elixir-europe\.org$/, "@elixir-europe.org", u)
        print $1 " " $2 "|" url "|" bucket "|" uu "|" u "|" path
     }' "${listings[@]}" | sort -u > "$objects"
echo "Objects to consider: $(wc -l < "$objects" | tr -d ' ')"

# Newest file row per path for one user and folder:
# path|created_at + 3 hours (UTC, YYYY-MM-DD HH24:MI)|mapped accessions
query_newest() {
    printf '%s\n' "
SELECT DISTINCT ON (f.submission_file_path)
       f.submission_file_path,
       to_char((f.created_at AT TIME ZONE 'UTC') + interval '3 hours', 'YYYY-MM-DD HH24:MI'),
       COALESCE((SELECT string_agg(d.stable_id, ',') FROM sda.file_dataset fd
                 JOIN sda.datasets d ON d.id = fd.dataset_id WHERE fd.file_id = f.id), '')
FROM sda.files f
WHERE f.submission_user = :'user'
  AND f.submission_file_path COLLATE \"C\" >= :'folder'
  AND f.submission_file_path COLLATE \"C\" < :'folder' || chr(1114111)
ORDER BY f.submission_file_path, f.created_at DESC;" |
    kubectl -n "$namespace" exec -i "$service" -c postgres -- \
        psql -X -q -tA -v ON_ERROR_STOP=1 -U postgres -d sda -v user="$1" -v folder="$2/"
}

# A query on the hot-standby replica can be cancelled when it conflicts with
# WAL replay ("canceling statement due to conflict with recovery"). Retry such
# queries up to $db_retries times with an increasing pause; any other error, or
# running out of retries, stops the script so no plan is made from partial data.
query_newest_retry() {
    local user="$1" folder="$2" attempt=0 out err
    out=$(mktemp); err=$(mktemp)
    while :; do
        if query_newest "$user" "$folder" < /dev/null > "$out" 2> "$err"; then
            sed "s#^#$user|#" "$out"
            rm -f "$out" "$err"
            return 0
        fi
        if grep -q 'conflict with recovery' "$err" && (( attempt < db_retries )); then
            attempt=$((attempt + 1))
            echo "    query cancelled by a recovery conflict, retry $attempt/$db_retries in $((attempt * 5)) s" >&2
            sleep $((attempt * 5))
            continue
        fi
        cat "$err" >&2
        rm -f "$out" "$err"
        return 1
    done
}

db="$outdir/db_newest.txt"      # user|path|created+3h|accessions
: > "$db"
while IFS='|' read -r user folder; do
    echo "  querying $user $folder"
    if ! query_newest_retry "$user" "$folder" >> "$db"; then
        echo "Error: database query failed for $user $folder; no plan written" >&2
        exit 1
    fi
done < <(awk -F'|' '{ split($6, p, "/"); print $5 "|" p[1] }' "$objects" | sort -u)

# compare object time with created_at + margin (string compare of YYYY-MM-DD HH:MM)
plan="$outdir/plan.tsv"
awk -F'|' -v OFS='\t' '
    FILENAME == ARGV[1] { k = $1 "|" $2; sub(/\.c4gh$/, "", k); created[k] = $3; acc[k] = $4; known[k] = 1
                          k2 = $1 "|" $2; created[k2] = $3; acc[k2] = $4; known[k2] = 1; next }
    {
        k = $5 "|" $6; kp = k; sub(/\.c4gh$/, "", kp)
        if (!(k in known) && (kp in known)) k = kp
        if ($6 ~ /^[^\/]+\/(LANDING_PAGE|PRIVATE)\//) { act = "KEEP"; why = "LANDING_PAGE/PRIVATE not handled" }
        else if (!(k in known)) { act = "KEEP"; why = "not in database" }
        else if (acc[k] == "") { act = "KEEP"; why = "newest database row not mapped" }
        else if ($1 > created[k]) { act = "KEEP"; why = "object newer than database row (" created[k] " incl. 3h)" }
        else { act = "DELETE"; why = "mapped to " acc[k] }
        print act, $2, why
    }' "$db" "$objects" > "$plan"

n_del=$(awk -F'\t' '$1 == "DELETE"' "$plan" | wc -l | tr -d ' ')
n_keep=$(awk -F'\t' '$1 == "KEEP"' "$plan" | wc -l | tr -d ' ')
echo
echo "Plan written to $plan: $n_del to DELETE, $n_keep to KEEP"
echo "KEEP reasons:"
awk -F'\t' '$1 == "KEEP" { sub(/ \(.*/, "", $3); print $3 }' "$plan" | sort | uniq -c | sed 's/^/  /'
awk -F'\t' '$1 == "DELETE" { print $2 }' "$plan" > "$outdir/to_delete.txt"

if [[ "$do_delete" != true ]]; then
    echo
    echo "Dry run. Check $plan, then rerun with -delete to remove the $n_del objects."
    exit 0
fi
[[ "$n_del" -gt 0 ]] || { echo "Nothing to delete."; exit 0; }

if [[ "$assume_yes" != true ]]; then
    read -r -p "Permanently delete $n_del objects listed in $outdir/to_delete.txt? [y/N] " ans < /dev/tty
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "Aborted."; exit 1; }
fi

log="$outdir/delete.log"
n_fail=0
while read -r url <&3; do
    if s3cmd -c "$s3cfg" del "$url" >> "$log" 2>&1 < /dev/null; then
        echo "DELETED $url" >> "$outdir/deleted.txt"
    else
        echo "FAILED $url" | tee -a "$outdir/failed.txt"
        n_fail=$((n_fail + 1))
    fi
done 3< "$outdir/to_delete.txt"
echo "Deleted $(wc -l < "$outdir/deleted.txt" 2>/dev/null | tr -d ' ' || echo 0), failed $n_fail. Log: $log"
[[ "$n_fail" -eq 0 ]]
