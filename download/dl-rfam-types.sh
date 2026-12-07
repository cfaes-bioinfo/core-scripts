#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=rfam-types
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Download Rfam's family table and extract the accession, ID, description and type of each family"
SCRIPT_VERSION="2026-12-07"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=wget
TOOL_NAME=wget
TOOL_DOCS=https://docs.rfam.org/en/latest/database.html
VERSION_COMMAND="$TOOL_BINARY --version | head -n 1"

# Defaults - generics
env_type=none                       # wget is in PATH everywhere; no container needed
conda_path=
container_url=
container_dir="$HOME/containers"
container_path=

# Defaults - tool parameters
rfam_url=https://ftp.ebi.ac.uk/pub/databases/Rfam/CURRENT   # 'CURRENT' = latest release
n_fields=35                         # Expected fields per row in family.txt
acc_field=1                         # Rfam accession, e.g. RF00003
id_field=2                          # Family name, e.g. U1
desc_field=4                        # Description, e.g. 'U1 spliceosomal RNA'
type_field=19                       # Type, e.g. 'Gene; snRNA; splicing;'

# ==============================================================================
#                                   FUNCTIONS
# ==============================================================================
script_help() {
    echo -e "
                        $0
    v. $SCRIPT_VERSION by $SCRIPT_AUTHOR, $REPO_URL
            =================================================

DESCRIPTION:
$DESCRIPTION

NOTES:
  - The family type (e.g. 'Gene; snRNA; splicing;' or 'Cis-reg; riboswitch;')
    is not in cmscan output or in Rfam.cm. It is needed to assign SO terms and
    to separate ncRNA genes from cis-regulatory elements.

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 -o data/db/rfam

REQUIRED OPTIONS:
  -o/--outdir         <dir>   Output dir (will be created if needed).
                              Use the same dir as dl-rfam.sh, so
                              the type table sits next to the models it describes

OTHER KEY OPTIONS:
  --rfam_url          <str>   Base URL of the Rfam release to download        [default: $rfam_url]

OUTPUT:
  <outdir>/rfam-types.tsv     - accession, family, type, description;
                                one line per family
  Alongside that, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tool must
                              already be available in your PATH)
  --container_url     <str>   URL to download a container from                  [default (if any): ${container_url:-none}]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default (if any): ${container_path:-none}]
  --conda_path        <dir>   Full path to a Conda environment to use           [default (if any): ${conda_path:-none}]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions

TOOL DOCUMENTATION:
  $TOOL_DOCS
"
}

# Function to source the script with Bash functions
source_function_script() {
    # NOTE: the argument is optional - some call sites pass none and rely on
    #       the IS_SLURM global instead
    local is_slurm=${1:-${IS_SLURM:-false}} candidate

    # Determine the location of this script, and based on that, the function script
    # NOTE: Slurm runs a submitted (sbatch) script from a copy named 'slurm_script', so
    #       only then do we need to ask Slurm for the original path. In an interactive
    #       job (SLURM_JOB_ID is set, too) $0 is already the real path.
    if [[ "$is_slurm" == true && "$(basename "$0")" == slurm_script ]]; then
        script_path=$(scontrol show job "$SLURM_JOB_ID" | awk '/Command=/ {print $1}' | sed 's/Command=//')
        script_dir=$(dirname "$script_path")
        SCRIPT_NAME=$(basename "$script_path")
    else
        script_dir="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
        SCRIPT_NAME=$(basename "$0")
    fi
    function_script_name="$(basename "$FUNCTION_SCRIPT_URL")"

    # Look for a local copy first, in order of preference, and only download as a
    # last resort: the download writes into the working dir, which many jobs share
    for candidate in "$script_dir"/../dev/"$function_script_name" \
                     "$script_dir"/../core-scripts/dev/"$function_script_name" \
                     "$function_script_name"; do
        if [[ -s "$candidate" ]]; then
            source "$candidate"
            check_functions_loaded
            return 0
        fi
    done

    # Download to a temp file, then move into place, so that concurrent jobs
    # can never source a half-written file
    echo "Can't find script with Bash functions ($function_script_name), downloading from GitHub..."
    tmp_script=$(mktemp "$function_script_name".XXXXXX)
    if ! wget -q "$FUNCTION_SCRIPT_URL" -O "$tmp_script"; then
        rm -f "$tmp_script"
        echo "ERROR: Failed to download $FUNCTION_SCRIPT_URL" >&2
        exit 1
    fi
    mv -f "$tmp_script" "$function_script_name"
    source "$function_script_name"
    check_functions_loaded
}

# Make sure the function script really provided the functions we rely on
check_functions_loaded() {
    if ! declare -F log_time check_val die load_env >/dev/null; then
        echo "ERROR: Sourced $function_script_name but its functions are missing" >&2
        echo "       (an outdated or truncated copy may be in the way - try deleting it)" >&2
        exit 1
    fi
}

# Check if this is a SLURM job, then load the Bash functions
if [[ -z "${SLURM_JOB_ID:-}" ]]; then IS_SLURM=false; else IS_SLURM=true; fi
source_function_script "$IS_SLURM"

# Report clearly if this script exits with a non-zero status
trap report_on_exit EXIT

# ==============================================================================
#                          PARSE COMMAND-LINE ARGS
# ==============================================================================
# Initiate variables
version_only=false
outdir=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --rfam_url )        check_val "$1" "${2:-}"; shift; rfam_url=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )   check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )   check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )  check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )       script_help; exit 0 ;;
        -v | --version )    version_only=true ;;
        * )                 die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
# Load the software environment
load_env   # Note: reads the env_type/conda_path/container_* globals, takes no args
[[ "$version_only" == true ]] && print_version "$VERSION_COMMAND" && exit 0

# Check options provided to the script
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"

# Define outputs based on script parameters
mkdir -p "$outdir"
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
log_provenance "$LOG_DIR"

raw_file="$outdir"/family.txt.gz
type_file="$outdir"/rfam-types.tsv

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Output dir:                               $outdir"
echo "Rfam base URL:                            $rfam_url"
echo "Output type table:                        $type_file"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
log_time "Downloading the Rfam family table..."
runstats wget -q --show-progress -O "$raw_file" "$rfam_url"/database_files/family.txt.gz

log_time "Checking that every row has $n_fields fields..."
# A row with a different count would mean an embedded tab or newline in one of
# the free-text fields, which would silently shift the type into another column
bad_rows=$(zcat "$raw_file" | awk -F'\t' -v n="$n_fields" 'NF != n' | wc -l)
[[ "$bad_rows" -ne 0 ]] &&
    die "$bad_rows rows in $raw_file do not have $n_fields fields - the layout of
    Rfam's family table has changed, so field $type_field is no longer the type"

log_time "Writing the type table..."
{
    printf '#rfam_acc\trfam_id\trfam_type\trfam_description\n'
    zcat "$raw_file" |
        awk -F'\t' -v OFS='\t' -v a="$acc_field" -v i="$id_field" \
            -v t="$type_field" -v d="$desc_field" \
            '{ print $a, $i, $t, $d }' |
        sort -k1,1
} > "$type_file"

rm -f "$raw_file"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Number of families in the type table:"
grep -vc '^#' "$type_file"

log_time "The ten most common types:"
awk -F'\t' '!/^#/ { n[$3]++ } END { for (t in n) printf "  %6d  %s\n", n[t], t }' "$type_file" |
    sort -rn | awk 'NR <= 10'

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
