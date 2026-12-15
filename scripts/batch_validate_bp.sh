#!/bin/bash
# set -euo pipefail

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

usage="Usage: $0 [-l listfile] [--run] [--check-vault] [dataset_folder_id1 dataset_folder_id2 ...]

Batch validate dataset folders using the validator.sh script. 

Options:
  -l, --list       Path to a file containing dataset IDs (one per line)
  --run            Execute the validation (defaults to dry-run)
  -h, --help       Display this help message"

dataset_folder_list=()
list_file=""
dry_run=true
verify_vault=true

# Function to check Vault status
check_vault_login() {
    echo "Checking Vault authentication..."
    if ! vault token lookup > /dev/null 2>&1; then
        echo "Error: You are not logged into Vault or your token has expired."
        echo "Please run 'vault login' first."
        exit 1
    fi
    echo "Vault authentication verified."
}

# Argument parsing
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            echo "$usage"
            exit 0
            ;;
        -l|--list)
            if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                list_file="$2"
                shift 2
            else
                echo "Error: --list requires a file argument."
                exit 1
            fi
            ;;
        --run)
            dry_run=false
            shift
            ;;
        --check-vault)
            verify_vault=true
            shift
            ;;
        -*)
            echo "Error: Unknown flag $1"
            echo "$usage"
            exit 1
            ;;
        *)
            dataset_folder_list+=("$1")
            shift
            ;;
    esac
done

# Perform Vault check if requested
if [[ "$verify_vault" == true ]]; then
    check_vault_login
fi

validator=/data3/project-sda/BigPicture-Deployment/helpers/dev-tools/validator.sh
if [[ ! -f "$validator" ]]; then
    echo "Error: Validator script not found at $validator"
    exit 1
fi

# Load IDs from list file
if [[ -n "$list_file" ]]; then
    if [[ -f "$list_file" ]]; then
        # Read dataset folder IDs from the list file, trimming whitespace
        mapfile -t file_folders < <(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$list_file")
        dataset_folder_list+=("${file_folders[@]}")
    else
        echo "Error: List file '$list_file' not found."
        exit 1
    fi
fi

if [[ ${#dataset_folder_list[@]} -eq 0 ]]; then
    echo "Error: No dataset folder IDs provided."
    echo "$usage"
    exit 1
fi

# Update inbox file list
# The listing goes to a temp file and replaces the old one only when s3cmd
# succeeds: a failed listing would otherwise look like "no user" for every
# dataset, and two runs at once would write the same file.
inbox_file="/data3/project-sda/misc/bp-submission/inbox-all.s3.txt"
inbox_tmp=$(mktemp "$inbox_file.XXXXXX")
if ! s3cmd -c "$HOME/.sda/s3cmd-bp-master-inbox.conf" ls -r s3://inbox > "$inbox_tmp" || [[ ! -s "$inbox_tmp" ]]; then
    rm -f "$inbox_tmp"
    echo "Error: could not list s3://inbox"
    exit 1
fi
# mktemp makes the file 0600; keep the mode the cache had
chmod "$(cache_mode "$inbox_file")" "$inbox_tmp"
mv "$inbox_tmp" "$inbox_file"

passed=()
skipped=()
failed=()

for dataset_folder in "${dataset_folder_list[@]}"; do
    [[ -z "$dataset_folder" ]] && continue

    echo "----------------------------------------------------------"
    echo "Processing: $dataset_folder"
    echo "----------------------------------------------------------"

    mkdir -p "$dataset_folder"
    
    (
        cd "$dataset_folder" || { echo "Failed to change directory to $dataset_folder"; exit 1; }
        
        # compare the folder field exactly (DATASET_X must not match DATASET_X2)
        users=$(awk -v d="$dataset_folder" '{ n = split($NF, p, "/"); if (n >= 5 && p[5] == d) print p[4] }' "$inbox_file" | sort -u)

        if [[ -z "$users" ]]; then
            echo "Warning: Could not find user for $dataset_folder. Skipping..."
            exit 99  # distinct from the validator's own exit codes
        fi
        if [[ $(printf '%s\n' "$users" | wc -l) -gt 1 ]]; then
            echo "Error: $dataset_folder belongs to more than one user: $(echo $users). Skipping..."
            exit 1
        fi
        # only the domain suffix's "_" becomes "@"
        user=$(printf '%s' "$users" | sed -E 's/_(lifescience-ri\.eu|elixir-europe\.org)$/@\1/')

        bash "$validator" --clean 
        
        cmd=(bash "$validator" -c prod -u "$user" -d "$dataset_folder")
        [[ "$dry_run" == true ]] && cmd+=(--dry-run)
        
        "${cmd[@]}"
    )
    rc=$?
    case $rc in
        0) passed+=("$dataset_folder") ;;
        99) skipped+=("$dataset_folder (no user found)") ;;
        *) failed+=("$dataset_folder (exit $rc)") ;;
    esac
done

echo "=========================================================="
echo "Passed: ${#passed[@]}, skipped: ${#skipped[@]}, failed: ${#failed[@]}"
[[ ${#skipped[@]} -gt 0 ]] && printf '  SKIPPED: %s\n' "${skipped[@]}"
[[ ${#failed[@]} -gt 0 ]] && printf '  FAILED:  %s\n' "${failed[@]}"
if [[ ${#failed[@]} -gt 0 || ${#skipped[@]} -gt 0 ]]; then
    exit 1
fi
