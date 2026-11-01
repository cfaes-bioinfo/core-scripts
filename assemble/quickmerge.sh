#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=30:00:00
#SBATCH --cpus-per-task=10
#SBATCH --mem=40G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=quickmerge
#SBATCH --output=slurm-quickmerge-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Merge long-read assemblies with Quickmerge"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=merge_wrapper.py
TOOL_NAME=Quickmerge
TOOL_DOCS="https://github.com/mahulchak/quickmerge / https://github.com/mahulchak/quickmerge/wiki"
VERSION_COMMAND= # No version command

# Defaults - generics
env_type=container
container_url=oras://community.wave.seqera.io/library/quickmerge:0.3--b419dab9d75de8f3
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
minlen_merge=10000
minlen_anchor=100000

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

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 --query results/assembly1.fasta --ref results/assembly2.fasta -o results/quickmerge/merged.fasta

REQUIRED OPTIONS:
  --query           <file>  Input assembly FASTA #1, used as 'query'
                            Quickmerge uses --ref to improve --query, so the output
                            will be most like the --query. Use the best assembly as --query.
  --ref             <file>  Input assembly FASTA #2, used as 'reference'
  -o/--merged       <file>  Output merged assembly FASTA file

OTHER KEY OPTIONS:
  --minlen_merge    <int>   Min alignment length for merging (Quickmerge -ml)  [default: $minlen_merge]
  --minlen_anchor   <int>   Min anchor contig length (Quickmerge -l)           [default: $minlen_anchor]
  --more_opts       <str>   Quoted string with one or more additional options
                            for $TOOL_NAME

UTILITY OPTIONS:
  --env_type        <str>   Whether to use a Singularity/Apptainer container  [default: $env_type]
                            ('container') or a Conda environment ('conda')
  --container_url   <str>   URL to download a container from                  [default (if any): $container_url]
  --container_dir   <str>   Dir to download a container to                    [default: $container_dir]
  --container_path  <file>  Local container image file ('.sif') to use        [default (if any): $container_path]
  --conda_path      <dir>   Full path to a Conda environment to use           [default: $conda_path]
  -h/--help                 Print this help message
  -v/--version              Print script and $TOOL_NAME versions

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
query=
ref=
merged=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o | --merged )     check_val "$1" "${2:-}"; shift; merged=$1 ;;
        --query )           check_val "$1" "${2:-}"; shift; query=$1 ;;
        --ref )             check_val "$1" "${2:-}"; shift; ref=$1 ;;
        --minlen_merge )    check_val "$1" "${2:-}"; shift; minlen_merge=$1 ;;
        --minlen_anchor )   check_val "$1" "${2:-}"; shift; minlen_anchor=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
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
# Check software env
[[ -z "$TOOL_BINARY" ]] && die "TOOL_BINARY has not been set in this script"
[[ "$env_type" == "conda" && -z "$conda_path" ]] &&
    die "No Conda env: set 'conda_path' in this script or use --conda_path" "$all_opts"
[[ "$env_type" == "container" && -z "$container_url" && -z "$container_path" ]] &&
    die "No container: set 'container_url' in this script or use --container_url/--container_path" "$all_opts"

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$query" ]] && die "No query assembly specified, do so with --query" "$all_opts"
[[ -z "$ref" ]] && die "No reference assembly specified, do so with --ref" "$all_opts"
[[ -z "$merged" ]] && die "No output file specified, do so with -o/--merged" "$all_opts"
[[ ! -f "$query" ]] && die "Input query file $query does not exist"
[[ ! -f "$ref" ]] && die "Input reference file $ref does not exist"

# Define outputs based on script parameters
outdir=$(dirname "$merged")

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Make paths absolute (quickmerge creates files in its working dir)
[[ ! "$query" =~ ^/ ]] && query="$PWD"/"$query"
[[ ! "$ref" =~ ^/ ]] && ref="$PWD"/"$ref"
[[ ! "$merged" =~ ^/ ]] && merged="$PWD"/"$merged"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Query assembly (input 1):                 $query"
echo "Reference assembly (input 2):             $ref"
echo "Merged assembly (output):                 $merged"
echo "Min. anchor length (Quickmerge -l):       $minlen_anchor"
echo "Min. merging length (Quickmerge -ml):     $minlen_merge"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$query" "$ref"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Move into outdir (Quickmerge creates files in working dir)
cd "$outdir" || exit

# Load the software environment
load_env

log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY \
    -ml "$minlen_merge" \
    -l "$minlen_anchor" \
    $more_opts \
    "$query" \
    "$ref"

log_time "Renaming the output file:"
mv -v merged_out.fasta "$merged"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the output assembly:"
ls -lh "$merged"
final_reporting
