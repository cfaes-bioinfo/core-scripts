#!/bin/bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --job-name=cntfiles
#SBATCH --output=slurm-cntfiles-%j.out

# Purpose:
#   Count the files (recursively) in each top-level dir of a focal dir.
#   Useful to find out which dirs hold large numbers of files, e.g. when
#   approaching a file-count quota.
#   Files directly in the focal dir are counted together as "(top-level files)".
#
# Usage:
#   sbatch cntfiles.sh <focal-dir>
#
# Example:
#   sbatch cntfiles.sh /fs/ess/PAS0471/jelmer
#
# Output (to the Slurm log): one line per top-level dir, as "<count> <name>",
# sorted by name.
# Runtime: can be long for dirs with millions of files, hence the sbatch.

set -euo pipefail

# Parse args
if [[ $# -ne 1 || "$1" == "-h" || "$1" == "--help" ]]; then
    sed -n '/^# Purpose/,/^# Runtime/p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi
focaldir=$1
[[ -d "$focaldir" ]] || { echo "Error: not a directory: $focaldir" >&2; exit 1; }

# Report
echo "# Starting script cntfiles.sh"
date
echo -e "\n# Focal dir: $focaldir \n"

# Count files per top-level dir:
# - '%P' prints each path relative to the focal dir
# - awk keeps the first path component, or uses a placeholder for files
#   that are directly in the focal dir (no '/' in the path)
find "$focaldir" -type f -printf '%P\n' |
    awk '{
        i = index($0, "/")
        print (i ? substr($0, 1, i - 1) : "(top-level files)")
    }' |
    sort |
    uniq -c

# Report
echo -e "\n# Done."
date
