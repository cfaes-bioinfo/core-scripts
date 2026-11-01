#!/bin/bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --job-name=du-dir
#SBATCH --output=slurm-du-dir-%j.out

# Purpose:
#   Report how much disk space each user uses within a dir (recursively),
#   based on file ownership. Useful for finding out who is using the space
#   in a shared dir.
#   For per-user usage across a whole project, use du-proj.sh, which is much
#   faster because it reads the cluster's quota reports.
#
# Usage:
#   sbatch du-dir.sh [dir]
#
#   [dir]  Dir to check (default: current dir)
#
# Example:
#   sbatch du-dir.sh /fs/ess/PAS0471/shared
#
# Output (to the Slurm log): tab-separated "<user> <size in GiB>",
# largest first. Size is allocated disk space, like `du` reports.
# Runtime: can be long for dirs with millions of files, hence the sbatch.

set -euo pipefail

# Parse args
if [[ $# -gt 1 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '/^# Purpose/,/^# Runtime/p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi
dir=${1:-.}
[[ -d "$dir" ]] || { echo "Error: not a directory: $dir" >&2; exit 1; }

# Walk the dir tree once, and sum the allocated size per file owner:
# - '%u' is the owner, '%b' the allocated size in 512-byte blocks
# - awk sums blocks per user, then converts to GiB
find "$dir" -type f -printf '%u\t%b\n' |
    awk -F'\t' '
        { blocks[$1] += $2 }
        END {
            for (u in blocks) printf "%s\t%.2f\n", u, blocks[u] * 512 / 1024^3
        }' |
    sort -t$'\t' -k2,2nr
