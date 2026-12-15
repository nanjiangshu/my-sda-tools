#!/usr/bin/env bash
# Check whether BigPicture datasets are completely ingested, given a dataset
# folder (DATASET_xxx) or a dataset accession ID. The other two values (the
# folder or accession, and the submission user) are looked up in the database.
#
# A dataset is COMPLETE when
#   1. every file listed in METADATA/image.xml (as archived) is in sda.files
#      and mapped to the dataset accession,
#   2. every METADATA/*.xml file submitted for the folder is mapped to the
#      dataset accession,
#   3. for clinical datasets: every LANDING_PAGE file (landing_page.xml and the
#      THUMBNAILS) is in s3://public-metadata/datasets/<accession>/LANDING_PAGE/
#      and none is left in the inbox. This is where sda-bpctl's landingpage
#      step moves them (decrypted, the .c4gh extension is dropped).
#      A file still left in the inbox is only a warning when its copy in
#      public-metadata has the same size as the decrypted inbox file (the
#      decrypted size is computed from the Crypt4GH header, without
#      decrypting); otherwise the dataset is INCOMPLETE.
#      Landing pages are optional (the sda-bpctl validator does not require
#      them): a clinical dataset without any LANDING_PAGE files is COMPLETE,
#      with the note "no landing page (optional)".
#   4. for every dataset: the PRIVATE folder is in the private metadata bucket
#      (default s3://metadata-2024-01/<user>/<accession>/<folder>/PRIVATE/),
#      where the sda-bpctl validator moves it, and holds rems + organisation
#      (+ datacite), or DAC + submission for v1 submissions. A PRIVATE file
#      left in the inbox is only a warning when a file with the same name was
#      moved; otherwise the dataset is INCOMPLETE. bpctl never ingests PRIVATE
#      files, so this is checked in the buckets only. Use -no-private to skip.
#      The bucket is listed once per run; a dataset not in that listing is
#      listed again on its own. The default bucket is the production one: for
#      another -target the check is off unless -private-bucket is given.
#      Not checked: the submission version (any of the allowed file sets is
#      accepted) and, for a PRIVATE file left in the inbox, whether its moved
#      copy has the same content (only the file name is compared).
#
# A dataset is clinical when the folder name is not of the form
# DATASET_<7 hex digits>, or when it has LANDING_PAGE files.
#
# Requirements: kubectl access to the target cluster, s3cmd configs in ~/.sda
# (inbox, metadata and private),
# and a vault login (to decrypt image.xml, via retrieve_c4ghfile_using_fileid.sh).
#
# Database queries always filter on submission_user so that they use the
# (submission_user, submission_file_path COLLATE "C") index, like the API's
# GetUserFiles query. When the user is not given with -u, the users of a folder
# are found first with a fast loose index scan over the distinct users. Queries
# cancelled by a replica recovery conflict are retried.

set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

target="bp-prod"
outdir="check_complete"
listfile=""
reuse=false
skip_complete=false
user_opt=""
db_service=""
db_retries=3
inbox_buckets="inbox inbox-2024-01"
S3CMD_CONFIG_INBOX="${S3CMD_CONFIG_INBOX:-$HOME/.sda/s3cmd-bp-master-inbox.conf}"
S3CMD_CONFIG_METADATA="${S3CMD_CONFIG_METADATA:-$HOME/.sda/s3cmd-bp-master-metadata.conf}"
METADATA_BUCKET="public-metadata"
S3CMD_CONFIG_PRIVATE="${S3CMD_CONFIG_PRIVATE:-$HOME/.sda/s3cmd-bp-master-private.conf}"
private_bucket="metadata-2024-01"
private_bucket_set=false
check_private=true

usage="Usage: $0 [OPTIONS] <DATASET_FOLDER|DATASET_ACCESSION> [...]

Options:
  -l <file>              read dataset folders / accessions from a file, one per line
  -u <user>              submission user (default: looked up in the database)
                         ('#' comments and empty lines are ignored)
  -o <dir>               output directory (default: $outdir)
  -target <target>       bp-prod (default) or bp-staging
  -inbox-buckets <list>  inbox buckets to search for left-over LANDING_PAGE and PRIVATE files
                         (default: \"$inbox_buckets\")
  -db-service <svc>      postgres service to query (default: the target's -ro service)
  -db-retries <n>        retries when a query is cancelled by a recovery conflict
                         (default: $db_retries)
  -private-bucket <b>    bucket the validator moves PRIVATE folders to
                         (default: $private_bucket)
                         (needed for a -target other than bp-prod)
  -no-private            do not check the PRIVATE metadata
  -reuse                 reuse an image.xml already downloaded into the output
                         directory instead of fetching it from the archive again
  -skip-complete         skip datasets that are COMPLETE in <outdir>/summary.tsv
                         of a previous run; their rows are copied to the new
                         summary.tsv (the previous one is kept as summary.tsv.prev)
  -h, --help             show this help

An argument starting with DATASET_ is a dataset folder, anything else a dataset
accession ID. Per-dataset details are written to <outdir>/<folder>/ and a
summary of all datasets to <outdir>/summary.tsv.

Exit code: 0 if every dataset is COMPLETE, 1 otherwise.
"

inputs=()
while [[ $# -gt 0 ]]; do
    case $1 in
        -l) listfile="$2"; shift 2 ;;
        -o) outdir="$2"; shift 2 ;;
        -target) target="$2"; shift 2 ;;
        -u) user_opt="$2"; shift 2 ;;
        -db-service) db_service="$2"; shift 2 ;;
        -db-retries) db_retries="$2"; shift 2 ;;
        -inbox-buckets) inbox_buckets="$2"; shift 2 ;;
        -private-bucket) private_bucket="$2"; private_bucket_set=true; shift 2 ;;
        -no-private) check_private=false; shift ;;
        -reuse) reuse=true; shift ;;
        -skip-complete) skip_complete=true; shift ;;
        -h|--help) echo "$usage"; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; echo "$usage" >&2; exit 1 ;;
        *) inputs+=("$1"); shift ;;
    esac
done

if [[ -n "$listfile" ]]; then
    if [[ ! -f "$listfile" ]]; then
        echo "Error: list file $listfile not found" >&2
        exit 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="$(echo "$line" | awk '{$1=$1; print}')"
        [[ -z "$line" || "$line" == \#* ]] && continue
        inputs+=("$line")
    done < "$listfile"
fi

if [[ ${#inputs[@]} -eq 0 ]]; then
    echo "$usage" >&2
    exit 1
fi

# drop duplicates, keeping the order (a folder can be listed once per inbox bucket)
deduped=()
for input in "${inputs[@]}"; do
    dup=false
    for seen in ${deduped[@]+"${deduped[@]}"}; do
        [[ "$seen" == "$input" ]] && dup=true && break
    done
    [[ "$dup" == false ]] && deduped+=("$input")
done
inputs=("${deduped[@]}")

case $target in
    bp-prod)    namespace="sda-prod";    service="svc/postgres-cluster-ro" ;;
    bp-staging) namespace="sda-staging"; service="svc/cnpg-sda-staging-ro" ;;
    *) echo "Unknown target: $target" >&2; exit 1 ;;
esac
[[ -n "$db_service" ]] && service="$db_service"
# the default private bucket and s3cmd config are the production ones
if [[ "$target" != "bp-prod" && "$check_private" == true && "$private_bucket_set" != true ]]; then
    echo "Note: no -private-bucket given for $target; the PRIVATE metadata is not checked" >&2
    check_private=false
fi

confs=("$S3CMD_CONFIG_INBOX" "$S3CMD_CONFIG_METADATA")
[[ "$check_private" == true ]] && confs+=("$S3CMD_CONFIG_PRIVATE")
for conf in "${confs[@]}"; do
    if [[ ! -f "$conf" ]]; then
        echo "Error: s3cmd config $conf not found" >&2
        exit 1
    fi
done

if [[ -t 1 ]]; then
    RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; NC=$'\e[0m'
else
    RED=""; GREEN=""; YELLOW=""; NC=""
fi

mkdir -p "$outdir"

# The PRIVATE folders the validator moved, as keys relative to the bucket
# (<user>/<accession>/<folder>/PRIVATE/<file>). The bucket is small, so it is
# listed once for all datasets.
private_keys="$outdir/private_bucket_keys.txt"
if [[ "$check_private" == true ]]; then
    # the listing holds the keys of every user, so keep it private and
    # do not leave the raw listing behind
    private_raw=$(mktemp)
    if ! s3cmd -c "$S3CMD_CONFIG_PRIVATE" ls -r "s3://$private_bucket/" > "$private_raw" 2> "$private_raw.err"; then
        echo "Error: could not list s3://$private_bucket/: $(head -2 "$private_raw.err")" >&2
        rm -f "$private_raw" "$private_raw.err"
        exit 1
    fi
    ( umask 077
      awk -v p="s3://$private_bucket/" '{ for (i = 1; i <= NF; i++) if (index($i, p) == 1) { print substr($i, length(p) + 1); break } }' "$private_raw" \
          | grep '/PRIVATE/[^/]*$' | sort -u > "$private_keys" || true )
    rm -f "$private_raw" "$private_raw.err"
fi

# Run a read-only SQL query given on stdin. Extra arguments are passed to psql,
# e.g. -v folder=X, so values are quoted by psql (:'folder') and not by us.
# A query on a hot-standby replica can be cancelled when it conflicts with WAL
# replay ("canceling statement due to conflict with recovery"); such a query is
# retried up to $db_retries times with an increasing pause.
run_sql() {
    local sql err out attempt=0 rc
    sql=$(cat)
    err=$(mktemp)
    while :; do
        out=$(printf '%s\n' "$sql" | kubectl -n "$namespace" exec -i "$service" -c postgres -- \
            psql -X -q -tA -v ON_ERROR_STOP=1 -U postgres -d sda "$@" 2> "$err")
        rc=$?
        if [[ $rc -eq 0 ]]; then
            [[ -n "$out" ]] && printf '%s\n' "$out"
            rm -f "$err"
            return 0
        fi
        if grep -q 'conflict with recovery' "$err" && (( attempt < db_retries )); then
            attempt=$((attempt + 1))
            echo "  query cancelled by a recovery conflict, retry $attempt/$db_retries in $((attempt * 5)) s" >&2
            sleep $((attempt * 5))
            continue
        fi
        cat "$err" >&2
        rm -f "$err"
        return $rc
    done
}

# Users that have files in a dataset folder. The files indexes all start with
# submission_user, so a prefix match without a user would scan the whole table.
# Instead walk the distinct users with a loose index scan (one index probe per
# user) and probe each user's (user, path COLLATE "C") index for the folder.
query_folder_users() {
    local folder="$1"
    run_sql -v folder="$folder/" <<'SQL'
-- q:folder_users
WITH RECURSIVE users AS (
    SELECT min(submission_user) AS u FROM sda.files
    UNION ALL
    SELECT (SELECT min(f.submission_user) FROM sda.files f WHERE f.submission_user > users.u)
    FROM users WHERE users.u IS NOT NULL
)
SELECT users.u
FROM users
WHERE users.u IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM sda.files f
    WHERE f.submission_user = users.u
      AND f.submission_file_path COLLATE "C" >= :'folder'
      AND f.submission_file_path COLLATE "C" < :'folder' || chr(1114111)
  );
SQL
}

# All files of one user in a dataset folder with their mapping:
# id|submission_user|submission_file_path|stable_id|last_event|mapped accessions (comma separated)
query_user_folder_files() {
    local user="$1" folder="$2"
    run_sql -v user="$user" -v folder="$folder/" <<'SQL'
-- q:folder_files
SELECT f.id, f.submission_user, f.submission_file_path,
       COALESCE(f.stable_id, ''), COALESCE(f.last_event, ''),
       COALESCE(string_agg(d.stable_id, ',' ORDER BY d.stable_id), '')
FROM sda.files f
    LEFT JOIN sda.file_dataset fd ON fd.file_id = f.id
    LEFT JOIN sda.datasets d ON d.id = fd.dataset_id
WHERE f.submission_user = :'user'
  AND f.submission_file_path COLLATE "C" >= :'folder'
  AND f.submission_file_path COLLATE "C" < :'folder' || chr(1114111)
GROUP BY f.id
ORDER BY f.submission_file_path, f.created_at;
SQL
}

# All files of a dataset folder: of the -u user if given, else of every user
# that has files in it.
query_folder_files() {
    local folder="$1" users u
    if [[ -n "$user_opt" ]]; then
        users="$user_opt"
    else
        users=$(query_folder_users "$folder") || return 1
    fi
    for u in $users; do
        query_user_folder_files "$u" "$folder" || return 1
    done
}

# Dataset folders (first path component) of the files mapped to an accession.
# Uses datasets.stable_id (unique), file_dataset(dataset_id, id) and the files
# primary key, so it is index-backed.
query_folders_of_accession() {
    local accession="$1"
    run_sql -v accession="$accession" <<'SQL'
-- q:folders_of_accession
SELECT DISTINCT split_part(f.submission_file_path, '/', 1)
FROM sda.datasets d
    JOIN sda.file_dataset fd ON fd.dataset_id = d.id
    JOIN sda.files f ON f.id = fd.file_id
WHERE d.stable_id = :'accession';
SQL
}

summary_file="$outdir/summary.tsv"
prev_summary=""
prev_ignored=false
if [[ "$skip_complete" == true && -s "$summary_file" ]]; then
    prev_summary="$summary_file.prev"
    cp -f "$summary_file" "$prev_summary"
fi
summary_header=$'input\tfolder\taccession\tuser\ttype\tn_expected\tn_mapped\tn_missing_in_db\tn_not_mapped\tn_landing_page\tn_landing_page_moved\tn_landing_page_left_in_inbox\tn_private\tn_private_left_in_inbox\tverdict\tnote'
if [[ -n "$prev_summary" && "$(head -1 "$prev_summary")" != "$summary_header" ]]; then
    echo "${YELLOW}Note: $prev_summary has other columns (made by an older version of this script); nothing is skipped${NC}"
    prev_summary=""
    prev_ignored=true
fi
printf '%s\n' "$summary_header" > "$summary_file"

write_summary() {
    # input folder accession user type n_expected n_mapped n_missing n_not_mapped lp lp_moved lp_left private private_left verdict note
    local IFS=$'\t'
    echo "$*" >> "$summary_file"
}

# Rows of the previous summary for input $1, printed only if there is at least
# one and every one is COMPLETE (an accession can have one row per folder).
previous_complete_rows() {
    [[ -n "$prev_summary" ]] || return 1
    # with the PRIVATE check on, a row from a -no-private run (empty
    # n_private) is not reused
    awk -F'\t' -v inp="$1" -v cp="$check_private" '
        NR == 1 { for (i = 1; i <= NF; i++) { if ($i == "verdict") vc = i; if ($i == "n_private") pc = i }; next }
        $1 == inp { rows = rows $0 "\n"; n++; if ($vc != "COMPLETE" || (cp == "true" && $pc == "")) bad = 1 }
        END { if (n == 0 || bad) exit 1; printf "%s", rows }' "$prev_summary"
}

# Size of the plaintext of a Crypt4GH file, computed from the file size and
# the header length: the body is a sequence of 64 KiB plaintext segments, each
# encrypted with a 12-byte nonce and a 16-byte MAC (28 bytes overhead per
# segment). Prints the size, or fails if the file is not Crypt4GH.
c4gh_plain_size() {
    local f="$1" magic npackets off len i total body nseg
    magic=$(head -c 8 "$f" 2>/dev/null)
    [[ "$magic" == "crypt4gh" ]] || return 1
    # little-endian uint32 values; od uses the host byte order, which is
    # little-endian on x86-64 and arm64
    npackets=$(od -An -tu4 -j12 -N4 "$f" | tr -d ' ')
    [[ "$npackets" =~ ^[0-9]+$ ]] || return 1
    off=16
    for ((i = 0; i < npackets; i++)); do
        len=$(od -An -tu4 -j"$off" -N4 "$f" | tr -d ' ')
        [[ "$len" =~ ^[0-9]+$ && "$len" -gt 4 ]] || return 1
        off=$((off + len))
    done
    total=$(wc -c < "$f" | tr -d ' ')
    body=$((total - off))
    (( body >= 0 )) || return 1
    nseg=$(( (body + 65564 - 1) / 65564 ))
    echo $((body - 28 * nseg))
}

# Size in bytes of an object in the metadata bucket, from "s3cmd info"
# ("File size: N"); empty if it cannot be read.
public_object_size() {
    s3cmd -c "$S3CMD_CONFIG_METADATA" info "$1" < /dev/null 2>/dev/null \
        | awk -F': *' '$1 ~ /^[[:space:]]*File size$/ { gsub(/[^0-9]/, "", $2); print $2; exit }'
}

# Check one (folder, accession) pair. Arguments: input folder accession(optional) multi(optional)
# "multi" is set when the folder is mapped to several accessions; each one then
# gets its own output directory, so their results (and reused image.xml) are
# kept apart.
check_folder() {
    local input="$1" folder="$2" accession="${3:-}" multi="${4:-}"
    local dir="$outdir/$folder"
    mkdir -p "$dir"
    local db="$dir/db_files.txt"

    echo "== $folder (input: $input)"

    if ! query_folder_files "$folder" > "$db" 2> "$dir/db_error.txt"; then
        echo "${RED}  Error: database query failed: $(grep -v "recovery conflict, retry" "$dir/db_error.txt" | head -3)${NC}"
        write_summary "$input" "$folder" "$accession" "" "" "" "" "" "" "" "" "" "" "" "ERROR" "database query failed"
        return
    fi
    if [[ ! -s "$db" ]]; then
        echo "${RED}  No files found in the database for $folder${NC}"
        write_summary "$input" "$folder" "$accession" "" "" "" "" "" "" "" "" "" "" "" "NOT_FOUND" "no files in database"
        return
    fi

    # accessions the folder's files are mapped to
    local accessions
    accessions=$(awk -F'|' '$6 != "" { n = split($6, a, ","); for (i = 1; i <= n; i++) print a[i] }' "$db" | sort -u)
    if [[ -z "$accession" ]]; then
        local n_acc
        n_acc=$(printf '%s' "$accessions" | grep -c . || true)
        if [[ "$n_acc" -eq 0 ]]; then
            local users
            users=$(awk -F'|' '{print $2}' "$db" | sort -u | paste -sd, -)
            echo "${RED}  No file of $folder is mapped to any dataset (users: $users)${NC}"
            write_summary "$input" "$folder" "" "$users" "" "" "0" "" "" "" "" "" "" "" "NOT_MAPPED" "no file mapped to a dataset"
            return
        elif [[ "$n_acc" -gt 1 ]]; then
            echo "${YELLOW}  Files of $folder are mapped to several datasets: $(echo $accessions); checking each${NC}"
            local a
            for a in $accessions; do
                check_folder "$input" "$folder" "$a" multi
            done
            return
        fi
        accession="$accessions"
    elif ! grep -qxF "$accession" <<< "$accessions"; then
        echo "${YELLOW}  Warning: no file of $folder is mapped to $accession (mapped to: $(echo $accessions))${NC}"
    fi

    if [[ "$multi" == multi ]]; then
        dir="$dir/$accession"
        mkdir -p "$dir"
    fi

    # The submission user is the owner of the files mapped to this accession
    # (a folder can have been uploaded by several users or to several buckets).
    local user
    user=$(awk -F'|' -v acc="$accession" 'index("," $6 ",", "," acc ",") > 0 {print $2}' "$db" | sort | uniq -c | sort -rn | awk 'NR == 1 {print $2}')
    if [[ -z "$user" ]]; then
        user=$(awk -F'|' '{print $2}' "$db" | sort | uniq -c | sort -rn | awk 'NR == 1 {print $2}')
    fi
    local other_users
    other_users=$(awk -F'|' -v u="$user" '$2 != u {print $2}' "$db" | sort -u | paste -sd, -)

    local type="non-clinical"
    if [[ ! "$folder" =~ ^DATASET_[0-9A-F]{7}$ ]] || awk -F'|' -v u="$user" '$2 == u && $3 ~ /\/LANDING_PAGE\//' "$db" | grep -q .; then
        type="clinical"
    fi

    echo "  accession: $accession"
    echo "  user:      $user"
    echo "  type:      $type"
    [[ -n "$other_users" ]] && echo "${YELLOW}  note: the folder also has files from other users: $other_users (ignored)${NC}"

    # rows of this user only, keyed by the path relative to the folder
    awk -F'|' -v u="$user" -v OFS='|' -v f="$folder/" '$2 == u { rel = substr($3, length(f) + 1); print rel, $1, $4, $5, $6 }' "$db" > "$dir/user_files.txt"

    # --- image.xml ---
    local xml="$dir/image.xml"
    if [[ "$reuse" != true || ! -s "$xml" ]]; then
        local xml_id
        # prefer the image.xml mapped to the accession, else the latest one
        xml_id=$(awk -F'|' -v acc="$accession" '$1 == "METADATA/image.xml.c4gh" && index("," $5 ",", "," acc ",") > 0 {print $2}' "$dir/user_files.txt" | tail -1)
        [[ -z "$xml_id" ]] && xml_id=$(awk -F'|' '$1 == "METADATA/image.xml.c4gh" {print $2}' "$dir/user_files.txt" | tail -1)
        if [[ -z "$xml_id" ]]; then
            echo "${RED}  METADATA/image.xml is not in the database${NC}"
            write_summary "$input" "$folder" "$accession" "$user" "$type" "" "" "" "" "" "" "" "" "" "INCOMPLETE" "image.xml not in database"
            return
        fi
        echo "  fetching image.xml ($xml_id) from the archive"
        rm -rf "$dir/archive"
        if ! bash "$SCRIPT_DIR/retrieve_c4ghfile_using_fileid.sh" -outdir "$dir/archive" "$xml_id" > "$dir/retrieve_image_xml.log" 2>&1 \
            || [[ ! -s "$dir/archive/$xml_id" ]]; then
            echo "${RED}  Error: could not fetch or decrypt image.xml, see $dir/retrieve_image_xml.log${NC}"
            write_summary "$input" "$folder" "$accession" "$user" "$type" "" "" "" "" "" "" "" "" "" "ERROR" "could not fetch image.xml"
            return
        fi
        mv "$dir/archive/$xml_id" "$xml"
        rm -rf "$dir/archive"
    else
        echo "  reusing $xml"
    fi

    # --- expected files: image.xml FILE entries + METADATA xml files ---
    # image.xml paths are relative to the folder and without .c4gh
    grep -o '<FILE[[:space:]][^>]*filename="[^"]*"' "$xml" \
        | sed -E 's/.*filename="([^"]*)".*/\1/' \
        | awk -v f="$folder/" '{ if (index($0, f) == 1) $0 = substr($0, length(f) + 1); if ($0 !~ /\.c4gh$/) $0 = $0 ".c4gh"; print }' \
        | sort -u > "$dir/expected_image_files.txt"
    awk -F'|' '$1 ~ /^METADATA\/[^\/]*\.xml\.c4gh$/ {print $1}' "$dir/user_files.txt" | sort -u > "$dir/expected_xml_files.txt"
    sort -u "$dir/expected_image_files.txt" "$dir/expected_xml_files.txt" > "$dir/expected_files.txt"

    if [[ ! -s "$dir/expected_image_files.txt" ]]; then
        echo "${RED}  image.xml has no FILE entries${NC}"
    fi

    # status of each expected path: mapped if any row with that path is mapped to the accession
    awk -F'|' -v acc="$accession" -v OFS='|' '
        NR == FNR {
            seen[$1] = 1
            if (index("," $5 ",", "," acc ",") > 0) mapped[$1] = 1
            else if (!($1 in info)) info[$1] = "stable_id=" ($3 == "" ? "-" : $3) " last_event=" ($4 == "" ? "-" : $4) " mapped_to=" ($5 == "" ? "-" : $5)
            next
        }
        { if ($1 in mapped) print "MAPPED", $1; else if ($1 in seen) print "NOT_MAPPED", $1, info[$1]; else print "MISSING_IN_DB", $1 }
    ' "$dir/user_files.txt" "$dir/expected_files.txt" > "$dir/expected_status.txt"

    grep '^NOT_MAPPED|' "$dir/expected_status.txt" | cut -d'|' -f2- > "$dir/not_mapped.txt" || true
    grep '^MISSING_IN_DB|' "$dir/expected_status.txt" | cut -d'|' -f2- > "$dir/missing_in_db.txt" || true

    local n_expected n_xml n_mapped n_missing n_not_mapped
    n_expected=$(wc -l < "$dir/expected_files.txt" | tr -d ' ')
    n_xml=$(wc -l < "$dir/expected_xml_files.txt" | tr -d ' ')
    n_mapped=$(grep -c '^MAPPED|' "$dir/expected_status.txt" || true)
    n_missing=$(wc -l < "$dir/missing_in_db.txt" | tr -d ' ')
    n_not_mapped=$(wc -l < "$dir/not_mapped.txt" | tr -d ' ')

    # files mapped to the accession that are not expected (info only)
    awk -F'|' -v acc="$accession" 'index("," $5 ",", "," acc ",") > 0 {print $1}' "$dir/user_files.txt" | sort -u \
        | comm -23 - "$dir/expected_files.txt" > "$dir/mapped_not_expected.txt"

    echo "  expected files:  $n_expected ($(wc -l < "$dir/expected_image_files.txt" | tr -d ' ') from image.xml, $n_xml metadata xml)"
    echo "  mapped:          $n_mapped"
    report_list "missing in db" "$n_missing" "$dir/missing_in_db.txt"
    report_list "not mapped" "$n_not_mapped" "$dir/not_mapped.txt"
    if [[ -s "$dir/mapped_not_expected.txt" ]]; then
        echo "${YELLOW}  note: $(wc -l < "$dir/mapped_not_expected.txt" | tr -d ' ') mapped file(s) are not in image.xml, see $dir/mapped_not_expected.txt${NC}"
    fi

    # --- landing pages (clinical) ---
    local n_lp="" n_lp_moved="" n_lp_left="" lp_ok=true lp_note="" lp_warn="" lp_info=""
    if [[ "$type" == "clinical" ]]; then
        # expected keys relative to datasets/<accession>/; rows marked removed
        # (stale uploads replaced by later ones) are not expected
        awk -F'|' '$1 ~ /^LANDING_PAGE\// && $4 != "removed" { sub(/\.c4gh$/, "", $1); print $1 }' "$dir/user_files.txt" | sort -u > "$dir/landing_page_expected.txt"
        local prefix="s3://$METADATA_BUCKET/datasets/$accession/"
        if ! s3cmd -c "$S3CMD_CONFIG_METADATA" ls -r "$prefix" > "$dir/landing_page_s3.raw" 2> "$dir/landing_page_s3.err"; then
            echo "${RED}  Error: could not list $prefix: $(head -2 "$dir/landing_page_s3.err")${NC}"
            lp_ok=false; lp_note="could not list $prefix"
        fi
        awk -v p="$prefix" '{ for (i = 1; i <= NF; i++) if (index($i, p) == 1) { print substr($i, length(p) + 1); break } }' "$dir/landing_page_s3.raw" \
            | grep -v '^$' | sort -u > "$dir/landing_page_s3.txt" || true

        # left-overs in the inbox: url|size (size as listed, possibly human-readable)
        local user_underscore="${user//@/_}" bucket
        : > "$dir/landing_page_left_in_inbox.txt"
        for bucket in $inbox_buckets; do
            s3cmd -c "$S3CMD_CONFIG_INBOX" ls -r "s3://$bucket/$user_underscore/$folder/LANDING_PAGE/" 2>/dev/null \
                | awk '$NF ~ /^s3:\/\// {print $NF "|" $3}' >> "$dir/landing_page_left_in_inbox.txt" || true
        done

        # A left-over is harmless if its moved copy exists with the same size
        # as the decrypted inbox file: SAME_SIZE|url|key|decrypted size|public size
        # Anything else (SIZE_DIFFERS, NOT_IN_PUBLIC, UNREADABLE) is a problem.
        : > "$dir/landing_page_left_in_inbox_check.txt"
        local url key psize plain tmpf
        while IFS='|' read -r url _; do
            [[ -z "$url" ]] && continue
            key="${url#s3://*/$user_underscore/$folder/}"
            key="${key%.c4gh}"
            if ! grep -qxF "$key" "$dir/landing_page_s3.txt"; then
                echo "NOT_IN_PUBLIC|$url|$key||" >> "$dir/landing_page_left_in_inbox_check.txt"
                continue
            fi
            # exact size in bytes: "s3cmd ls" prints rounded sizes (e.g. 250K)
            # when human_readable_sizes is set in the config, "s3cmd info" never does
            psize=$(public_object_size "$prefix$key")
            if [[ -z "$psize" ]]; then
                echo "UNREADABLE|$url|$key||" >> "$dir/landing_page_left_in_inbox_check.txt"
                continue
            fi
            tmpf="$dir/inbox_leftover.c4gh"
            rm -f "$tmpf"
            if s3cmd -c "$S3CMD_CONFIG_INBOX" get --force "$url" "$tmpf" < /dev/null > /dev/null 2>&1 \
                && plain=$(c4gh_plain_size "$tmpf"); then
                if [[ "$plain" == "$psize" ]]; then
                    echo "SAME_SIZE|$url|$key|$plain|$psize" >> "$dir/landing_page_left_in_inbox_check.txt"
                else
                    echo "SIZE_DIFFERS|$url|$key|$plain|$psize" >> "$dir/landing_page_left_in_inbox_check.txt"
                fi
            else
                echo "UNREADABLE|$url|$key||$psize" >> "$dir/landing_page_left_in_inbox_check.txt"
            fi
            rm -f "$tmpf"
        done < "$dir/landing_page_left_in_inbox.txt"
        grep '^SAME_SIZE|' "$dir/landing_page_left_in_inbox_check.txt" > "$dir/landing_page_left_in_inbox_same_size.txt" || true
        grep -v '^SAME_SIZE|' "$dir/landing_page_left_in_inbox_check.txt" > "$dir/landing_page_left_in_inbox_problem.txt" || true

        comm -23 "$dir/landing_page_expected.txt" "$dir/landing_page_s3.txt" > "$dir/landing_page_not_moved.txt"
        n_lp=$(wc -l < "$dir/landing_page_expected.txt" | tr -d ' ')
        n_lp_moved=$((n_lp - $(wc -l < "$dir/landing_page_not_moved.txt")))
        n_lp_left=$(wc -l < "$dir/landing_page_left_in_inbox.txt" | tr -d ' ')
        local n_left_same n_left_problem
        n_left_same=$(wc -l < "$dir/landing_page_left_in_inbox_same_size.txt" | tr -d ' ')
        n_left_problem=$(wc -l < "$dir/landing_page_left_in_inbox_problem.txt" | tr -d ' ')
        local n_thumb_exp n_thumb_moved
        n_thumb_exp=$(grep -c '^LANDING_PAGE/THUMBNAILS/' "$dir/landing_page_expected.txt" || true)
        n_thumb_moved=$(comm -12 "$dir/landing_page_expected.txt" "$dir/landing_page_s3.txt" | grep -c '^LANDING_PAGE/THUMBNAILS/' || true)

        echo "  landing page files: $n_lp uploaded ($n_thumb_exp thumbnails), $n_lp_moved in $prefix ($n_thumb_moved thumbnails)"
        if [[ "$n_lp" -eq 0 ]]; then
            # Landing pages are optional: the sda-bpctl validator accepts a
            # dataset without a LANDING_PAGE folder, so this is only a note.
            echo "${YELLOW}  note: no landing page files were uploaded (optional)${NC}"
            lp_info="no landing page (optional)"
        elif ! grep -qx 'LANDING_PAGE/landing_page.xml' "$dir/landing_page_expected.txt"; then
            echo "${YELLOW}  note: no LANDING_PAGE/landing_page.xml among the uploaded landing page files${NC}"
        fi
        report_list "landing page files not moved" "$(wc -l < "$dir/landing_page_not_moved.txt" | tr -d ' ')" "$dir/landing_page_not_moved.txt"
        report_list "landing page files left in inbox, not (correctly) moved" "$n_left_problem" "$dir/landing_page_left_in_inbox_problem.txt"
        if [[ "$n_left_same" -gt 0 ]]; then
            echo "${YELLOW}  warning: $n_left_same landing page file(s) are still in the inbox, but their copies in $prefix have the same size; see $dir/landing_page_left_in_inbox_same_size.txt${NC}"
            lp_warn="$n_left_same landing page file(s) still in inbox (moved copies have the same size)"
        fi
        if [[ -s "$dir/landing_page_not_moved.txt" ]]; then lp_ok=false; lp_note="${lp_note:+$lp_note; }landing page files not moved"; fi
        if [[ "$n_left_problem" -gt 0 ]]; then lp_ok=false; lp_note="${lp_note:+$lp_note; }$n_left_problem landing page file(s) left in inbox without a same-size moved copy"; fi
    fi

    # --- PRIVATE metadata (all datasets) ---
    # The validator requires a PRIVATE folder with rems + organisation
    # (+ datacite), or DAC + submission for v1 submissions, and moves it to
    # s3://<private bucket>/<user>/<accession>/<folder>/PRIVATE/, deleting it
    # from the inbox. bpctl never ingests PRIVATE files, so they are not in
    # sda.file_dataset and are checked in the bucket only.
    local n_priv="" n_priv_left="" priv_ok=true priv_note="" priv_warn=""
    if [[ "$check_private" == true ]]; then
        local user_us="${user//@/_}" ppref names
        ppref="$user_us/$accession/$folder/PRIVATE/"
        awk -v p="$ppref" 'index($0, p) == 1 { print substr($0, length(p) + 1) }' "$private_keys" > "$dir/private_moved.txt"
        # not in the listing made at the start: the folder may have been
        # moved since, so list its prefix again
        if [[ ! -s "$dir/private_moved.txt" ]]; then
            s3cmd -c "$S3CMD_CONFIG_PRIVATE" ls -r "s3://$private_bucket/$ppref" < /dev/null 2>/dev/null \
                | awk -v p="s3://$private_bucket/$ppref" '{ for (i = 1; i <= NF; i++) if (index($i, p) == 1) { print substr($i, length(p) + 1); break } }' \
                | grep -v '/' > "$dir/private_moved.txt" || true
        fi
        awk -F/ -v u="$user_us" -v a="$accession" -v f="$folder" '$1 == u && $2 != a && $3 == f { print $2 }' "$private_keys" \
            | sort -u > "$dir/private_other_accessions.txt"
        : > "$dir/private_left_in_inbox.txt"
        local pbucket plist_failed=""
        for pbucket in $inbox_buckets; do
            if s3cmd -c "$S3CMD_CONFIG_INBOX" ls -r "s3://$pbucket/$user_us/$folder/PRIVATE/" < /dev/null \
                    > "$dir/private_inbox.raw" 2> "$dir/private_inbox.err"; then
                awk '$NF ~ /^s3:\/\// { print $NF }' "$dir/private_inbox.raw" >> "$dir/private_left_in_inbox.txt"
            else
                plist_failed="${plist_failed:+$plist_failed, }$pbucket"
                echo "${RED}  Error: could not list s3://$pbucket/$user_us/$folder/PRIVATE/: $(head -2 "$dir/private_inbox.err")${NC}"
            fi
        done
        rm -f "$dir/private_inbox.raw"
        n_priv=$(wc -l < "$dir/private_moved.txt" | tr -d ' ')
        n_priv_left=$(wc -l < "$dir/private_left_in_inbox.txt" | tr -d ' ')
        # file names in lower case up to the first dot, sorted, joined with "+"
        # (the validator matches the prefix "<name>.")
        local n_names
        names=$(tr 'A-Z' 'a-z' < "$dir/private_moved.txt" | sed -E 's/\..*$//' | sort -u | paste -sd+ -)
        n_names=$(tr 'A-Z' 'a-z' < "$dir/private_moved.txt" | sed -E 's/\..*$//' | sort -u | grep -c . || true)

        echo "  PRIVATE files: $n_priv in s3://$private_bucket/$ppref${names:+ ($names)}"
        if [[ "$n_priv" -eq 0 ]]; then
            priv_ok=false; priv_note="PRIVATE not in $private_bucket"
            if [[ -s "$dir/private_other_accessions.txt" ]]; then
                priv_note="$priv_note (found under $(paste -sd, - < "$dir/private_other_accessions.txt"))"
            fi
            echo "${RED}  $priv_note${NC}"
        else
            case "$names" in
                organisation+rems|datacite+organisation+rems|dac+submission) ;;
                *) priv_ok=false; priv_note="unexpected PRIVATE files: $names"
                   echo "${RED}  $priv_note (expected rems+organisation[+datacite], or DAC+submission)${NC}" ;;
            esac
            if [[ "$priv_ok" == true && "$n_priv" -ne "$n_names" ]]; then
                priv_ok=false; priv_note="$n_priv PRIVATE files for $n_names names ($names), see $dir/private_moved.txt"
                echo "${RED}  $priv_note${NC}"
            fi
            if [[ -s "$dir/private_other_accessions.txt" ]]; then
                echo "${YELLOW}  note: PRIVATE of $folder is also under $(paste -sd, - < "$dir/private_other_accessions.txt")${NC}"
            fi
        fi

        # left-overs in the inbox: harmless if the file was moved (same name),
        # otherwise it was never moved
        local purl pname n_pl_moved=0 n_pl_not_moved=0
        : > "$dir/private_left_in_inbox_not_moved.txt"
        while IFS= read -r purl; do
            [[ -z "$purl" ]] && continue
            pname="${purl##*/}"
            if grep -qxF -- "$pname" "$dir/private_moved.txt"; then
                n_pl_moved=$((n_pl_moved + 1))
            else
                echo "$purl" >> "$dir/private_left_in_inbox_not_moved.txt"
                n_pl_not_moved=$((n_pl_not_moved + 1))
            fi
        done < "$dir/private_left_in_inbox.txt"
        report_list "PRIVATE files left in inbox and not moved" "$n_pl_not_moved" "$dir/private_left_in_inbox_not_moved.txt"
        if [[ -n "$plist_failed" ]]; then
            priv_ok=false; priv_note="${priv_note:+$priv_note; }could not list PRIVATE in $plist_failed"
        fi
        if [[ "$n_pl_not_moved" -gt 0 ]]; then
            priv_ok=false; priv_note="${priv_note:+$priv_note; }$n_pl_not_moved PRIVATE file(s) left in inbox, not moved"
        fi
        if [[ "$n_pl_moved" -gt 0 ]]; then
            priv_warn="$n_pl_moved PRIVATE file(s) still in inbox (also in $private_bucket)"
            echo "${YELLOW}  warning: $priv_warn, see $dir/private_left_in_inbox.txt${NC}"
        fi
    fi

    local verdict="COMPLETE" note="" warn
    warn="$lp_warn${lp_warn:+${priv_warn:+; }}$priv_warn"
    if [[ ! -s "$dir/expected_image_files.txt" ]]; then verdict="INCOMPLETE"; note="no FILE entries in image.xml"; fi
    if [[ "$n_missing" -gt 0 || "$n_not_mapped" -gt 0 ]]; then
        verdict="INCOMPLETE"; note="${note:+$note; }$n_missing missing in db, $n_not_mapped not mapped"
    fi
    if [[ "$lp_ok" != true ]]; then verdict="INCOMPLETE"; note="${note:+$note; }$lp_note"; fi
    if [[ "$priv_ok" != true ]]; then verdict="INCOMPLETE"; note="${note:+$note; }$priv_note"; fi

    if [[ "$verdict" == "COMPLETE" ]]; then
        if [[ -n "$warn" ]]; then
            note="warning: $warn"
            echo "  ${GREEN}COMPLETE${NC} ${YELLOW}(with warning: $warn)${NC}"
        else
            echo "  ${GREEN}COMPLETE${NC}"
        fi
    else
        [[ -n "$warn" ]] && note="$note; warning: $warn"
        echo "  ${RED}INCOMPLETE: $note${NC}"
    fi
    if [[ -n "$lp_info" ]]; then note="${note:+$note; }$lp_info"; fi
    write_summary "$input" "$folder" "$accession" "$user" "$type" "$n_expected" "$n_mapped" "$n_missing" "$n_not_mapped" "$n_lp" "$n_lp_moved" "$n_lp_left" "$n_priv" "$n_priv_left" "$verdict" "$note"
}

# Print a count and the first few entries of a list file
report_list() {
    local label="$1" n="$2" file="$3"
    if [[ "$n" -gt 0 ]]; then
        echo "${RED}  $label: $n, see $file${NC}"
        head -5 "$file" | sed 's/^/      /'
        [[ "$n" -gt 5 ]] && echo "      ..."
    fi
}

n_skipped=0
for input in "${inputs[@]}"; do
    if [[ "$skip_complete" == true ]] && rows=$(previous_complete_rows "$input"); then
        echo "${GREEN}== $input: COMPLETE in the previous summary, skipped${NC}"
        printf '%s\n' "$rows" >> "$summary_file"
        n_skipped=$((n_skipped + 1))
        continue
    fi
    if [[ "$input" == DATASET_* ]]; then
        check_folder "$input" "$input"
    else
        if ! folders=$(query_folders_of_accession "$input" 2> "$outdir/db_error.txt"); then
            echo "${RED}== $input: database query failed: $(grep -v "recovery conflict, retry" "$outdir/db_error.txt" | head -3)${NC}"
            write_summary "$input" "" "$input" "" "" "" "" "" "" "" "" "" "" "" "ERROR" "database query failed"
            continue
        fi
        folders=$(echo "$folders" | awk 'NF')
        if [[ -z "$folders" ]]; then
            echo "${RED}== $input: no files are mapped to this accession${NC}"
            write_summary "$input" "" "$input" "" "" "" "0" "" "" "" "" "" "" "" "NOT_FOUND" "no files mapped to accession"
            continue
        fi
        for folder in $folders; do
            check_folder "$input" "$folder" "$input"
        done
    fi
    echo
done

if [[ "$skip_complete" == true ]]; then
    if [[ -n "$prev_summary" ]]; then
        echo "$n_skipped of ${#inputs[@]} inputs were COMPLETE in the previous summary ($prev_summary) and were skipped."
    elif [[ "$prev_ignored" == true ]]; then
        echo "The previous summary has other columns; all inputs were checked."
    else
        echo "No previous $summary_file found; all inputs were checked."
    fi
fi
echo "Summary ($summary_file):"
# empty fields as "-" so that column does not merge them
awk -F'\t' -v OFS='\t' '{ for (i = 1; i <= NF; i++) if ($i == "") $i = "-"; print }' "$summary_file" \
    | column -t -s $'\t'

if awk -F'\t' 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "verdict") vc = i; next } $vc != "COMPLETE" { bad = 1 } END { exit bad ? 0 : 1 }' "$summary_file"; then
    exit 1
fi
exit 0
