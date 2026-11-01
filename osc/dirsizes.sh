#!/bin/bash
#SBATCH --account=PAS0471
#SBATCH --time=24:00:00
#SBATCH --job-name=dirsizes
#SBATCH --output=slurm-dirsizes-%j.out

# Purpose:
#   Report disk usage (via `du`) of a dir and its subdirs down to a given depth.
#   Use this to find out which dirs take up the most space.
#   Submitted as a Slurm job because `du` can be slow on large dirs.
#
# Usage:
#   sbatch dirsizes.sh <dir> [depth]
#
#   <dir>    Dir to check
#   [depth]  Max dir depth to report (default: 1, i.e. immediate subdirs)
#
# Examples:
#   # One dir
#   sbatch dirsizes.sh /fs/ess/PAS0471/jelmer 1
#
#   # One job for each subdir of the current dir (useful for very large dirs)
#   script=/path/to/core-scripts/osc/dirsizes.sh
#   for dir in $(find . -mindepth 1 -maxdepth 1 -type d); do
#       sbatch "$script" "$dir" 1
#   done
#
# Output (to the Slurm log): human-readable size and path, one line per dir.
# Runtime: can be long for large dirs, hence the sbatch.

set -euo pipefail

# Parse args
if [[ $# -lt 1 || $# -gt 2 || "$1" == "-h" || "$1" == "--help" ]]; then
    sed -n '/^# Purpose/,/^# Runtime/p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi
dir=$1
depth=${2:-1}
[[ -d "$dir" ]] || { echo "Error: not a directory: $dir" >&2; exit 1; }

# Report
echo "# Checking dir size at depth $depth in directory: $dir"
date
echo

# Check dir sizes
du -h -d "$depth" "$dir"

# Report
echo -e "\n# Done."
date
