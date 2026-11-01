#!/bin/bash

# Purpose:
#   Report disk usage and number of files per user for an OSC project's
#   /fs/ess storage, from the cluster's quota reports
#   (/users/reporting/storage/quota/).
#   Fast, so no need to submit this with sbatch.
#   The reports are updated periodically, so numbers can lag slightly.
#   Note that this is per user: to count files per dir, use cntfiles.sh.
#
# Usage:
#   du-proj.sh -p <project> [-s size|files] [-t <N>]
#
#   -p/--project  Project ID, e.g. PAS0471
#   -s/--sort     Sort by 'size' (default) or number of 'files', largest first
#   -t/--top      Only show the top N users
#
# Examples:
#   du-proj.sh -p PAS0471
#   du-proj.sh -p PAS0471 --sort files --top 5
#
# Output: tab-aligned columns "<user> <used GiB> <n files>".

set -euo pipefail

usage() {
    sed -n '/^# Purpose/,/^# Output/p' "$0" | sed 's/^# \{0,1\}//'
}

# Parse args
project=
sort_by=size
top=
while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--project) project=$2; shift 2 ;;
        -s|--sort)    sort_by=$2; shift 2 ;;
        -t|--top)     top=$2; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *)            echo "Error: unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

[[ -n "$project" ]] || { echo "Error: -p/--project is required" >&2; usage; exit 1; }
case "$sort_by" in
    size)  sort_col=2 ;;
    files) sort_col=3 ;;
    *)     echo "Error: --sort must be 'size' or 'files'" >&2; exit 1 ;;
esac
if [[ -n "$top" && ! "$top" =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: --top must be a positive integer" >&2; exit 1
fi

quota_dir=/users/reporting/storage/quota

# Each report line looks like:
#   As of <date> userid <user> on /fs/ess/<project> used <N> GiB of quota ...
#   ... <M> files of quota ...
# Match "on /fs/ess/<project> used" so that e.g. PAS0471 doesn't match PAS04711.
# sed keeps only the user ID, the used GiB, and the number of files.
out=$(
    grep -h "on /fs/ess/$project used" "$quota_dir"/*_quota.txt |
        sed -E 's/.*userid ([[:alnum:]]+).*used ([0-9]+) GiB.* and ([0-9]+) files.*/\1\t\2\t\3/' |
        sort -t$'\t' -k"${sort_col},${sort_col}nr"
) || true

if [[ -z "$out" ]]; then
    echo "Error: no usage records found for project $project" >&2
    exit 1
fi

# Keep the top N users, if requested
[[ -n "$top" ]] && out=$(head -n "$top" <<< "$out")

echo -e "# user\tGiB\tfiles in /fs/ess/$project" >&2
column -t <<< "$out"
