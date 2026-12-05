#!/usr/bin/env bash
# Extract FILE filename="..." entries from a BP image.xml and prefix them
# with the dataset folder name.
#
# Usage: extract_image_paths.sh <image.xml> [dataset_name]
#   dataset_name defaults to the folder two levels above the xml,
#   e.g. .../DATASET_NPICbpLIV6/xml-files/image.xml -> DATASET_NPICbpLIV6
#
# Output (stdout), one per line:
#   DATASET_NPICbpLIV6/IMAGES/IMAGE_xxx/<uid>.dcm

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: $0 <image.xml> [dataset_name]" >&2
    exit 1
fi

xml=$1
[[ -f $xml ]] || { echo "Error: $xml not found" >&2; exit 1; }

if [[ $# -eq 2 ]]; then
    dataset=$2
else
    dataset=$(basename "$(dirname "$(dirname "$(cd "$(dirname "$xml")" && pwd)/x")")")
fi

grep -o '<FILE [^>]*filename="[^"]*"' "$xml" \
    | sed -E 's/.*filename="([^"]*)".*/\1/' \
    | sed "s|^|${dataset}/|"
