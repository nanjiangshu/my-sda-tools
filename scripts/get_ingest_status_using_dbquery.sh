#!/bin/bash
# this script checks the file status statistics for user files in a given dataset folder using database queries

set -euo pipefail

# Mode for a cache replaced through mktemp + mv: the old file's mode if it
# exists (as with a plain ">"), else the umask mode. mktemp itself makes 0600.
# stat -L reads the target of a symlink, not the link (777 on Linux), and
# the mode is capped at 0666: no execute, setuid/setgid or sticky bits.
cache_mode() {
    local m=""
    if [ -e "$1" ]; then
        m=$(stat -L -c %a "$1" 2>/dev/null) || m=$(stat -L -f %Lp "$1" 2>/dev/null) || m=""
    fi
    case "$m" in
        ''|*[!0-7]*) m=$(printf '%o' $((0666 & ~0$(umask)))) ;;
    esac
    printf '%o\n' $((0$m & 0666))
}

SCRIPT_DIR=$(dirname "$0")
binpath=$(realpath -- "$SCRIPT_DIR")

usage="Usage: $0 [--overwrite] -u <user> -d <dataset_folder> -o <outdir> [--verbose] [-t|--time]"

user=""
dataset_folder=""
outdir=""
overwrite=false
verbose=false
show_time=false

while [[ $# -gt 0 ]]; do
    key="$1"
    case $key in
        -u)
            [[ $# -lt 2 ]] && { echo "Error: Option -u requires an argument."; echo "$usage"; exit 1; }
            user="$2"
            shift 2
            ;;
        -d)
            [[ $# -lt 2 ]] && { echo "Error: Option -d requires an argument."; echo "$usage"; exit 1; }
            dataset_folder="$2"
            shift 2
            ;;
        -o)
            [[ $# -lt 2 ]] && { echo "Error: Option -o requires an argument."; echo "$usage"; exit 1; }
            outdir="$2"
            shift 2
            ;;
        --overwrite)
            overwrite=true
            shift
            ;;
        --verbose)
            verbose=true
            shift
            ;;
        -t|--time)
            show_time=true
            shift
            ;;
        *)
            echo "Unknown option: $key"
            echo "$usage"
            exit 1
            ;;
    esac
done

if [[ -z "$user" || -z "$dataset_folder" || -z "$outdir" ]]; then
    echo "Error: Missing required arguments."
    echo "$usage"
    exit 1
fi

mkdir -p "$outdir"

# Sanitize user and dataset_folder for use in filenames ('/' and '@' become '_').
# The user is part of the cache name, so another user's results for the same
# folder name are never reused.
user_stem=$(printf '%s' "$user" | tr '/@' '__')
dataset_stem=$(printf '%s' "$dataset_folder" | tr '/' '_')

userfiles_file="$outdir/$user_stem.$dataset_stem.userfiles.txt"

# Helper function to execute and conditionally time commands
run_script() {
    local label="$1"
    shift
    if [[ "$show_time" == "true" ]]; then
        echo "=== Running $label ===" >&2
        # Use a subshell to redirect time's output to stderr
        ( time "$@" )
    else
        "$@"
    fi
}

# Query user files (Runs if --overwrite is set OR output file missing)
if [[ "$overwrite" == "true" || ! -f "$userfiles_file" ]]; then
    if [[ "$verbose" == "true" ]]; then
        cat << EOF
"$binpath/query_userfiles.sh" -u "$user" -d "$dataset_folder" > "$userfiles_file"
EOF
    fi
    # write to a temp file first, so a failed query never leaves a truncated
    # cache that later runs would reuse
    tmp_userfiles=$(mktemp "$userfiles_file.XXXXXX")
    if ! run_script "query_userfiles.sh" bash "$binpath/query_userfiles.sh" -u "$user" -d "$dataset_folder" > "$tmp_userfiles"; then
        rm -f "$tmp_userfiles"
        echo "Error: query_userfiles.sh failed for user $user, folder $dataset_folder" >&2
        exit 1
    fi
    # mktemp makes the file 0600; keep the mode the cache had
    chmod "$(cache_mode "$userfiles_file")" "$tmp_userfiles"
    mv "$tmp_userfiles" "$userfiles_file"
fi

if [[ ! -s "$userfiles_file" ]]; then
    echo "No user files found for user: $user in dataset folder: $dataset_folder"
    exit 1
fi


# Output summary statistics
if [[ "$verbose" == "true" ]]; then
    cat << EOF
awk -F'|' '{print \$4}' "$userfiles_file" | sort | uniq -c
EOF
fi
awk -F'|' '{print $4}' "$userfiles_file" | sort | uniq -c