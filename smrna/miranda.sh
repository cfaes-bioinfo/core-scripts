#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=8G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=miranda
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run Miranda for miRNA target prediction"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=miranda
TOOL_NAME=Miranda
TOOL_DOCS=http://www.microrna.org/microrna/getDownloads.do
VERSION_COMMAND="$TOOL_BINARY --version 2>&1 | grep 'microRNA Target'"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url="oras://community.wave.seqera.io/library/miranda:3.3a--e4b92f5b9bbf6eb1"
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Constants - tool parameters
DEFAULT_SC=140
DEFAULT_EN=-20

# Defaults - tool parameters
sc=$DEFAULT_SC
en=$DEFAULT_EN
strict=true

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
      sbatch $0 -m mirnas.fa -u utr_sequences.fa -o results/miranda
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -m mirnas.fa -u utr_sequences.fa -o results/miranda --more_opts \"-scale 4\"

REQUIRED OPTIONS:
  -m/--mirna_file     <file>  Input miRNA sequences (FASTA format)
  -u/--utr_file       <file>  Input 3' UTR sequences (FASTA format)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --sc                <int>   Score threshold                                   [default: $DEFAULT_SC]
  --en                <int>   Energy threshold (kcal/mol, negative)             [default: $DEFAULT_EN]
  --no_strict                 Don't use the strict seed model, which demands    [default: use strict model]
                              perfect 5' seed pairing (no mismatches/wobbles)
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/miranda_results.txt  - Raw $TOOL_NAME output
  <outdir>/miranda_parsed.tsv   - Table with one row per miRNA-target pair
  Additionally, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tool must
                              already be available in your PATH)
  --container_url     <str>   URL/URI to download a container from              [default: ${container_url:-none}]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default: ${container_path:-none}]
  --conda_path        <dir>   Full path to a Conda environment to use           [default: ${conda_path:-none}]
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
version_only=false  # When true, just print tool & script version info and exit
mirna_file=
utr_file=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m | --mirna_file )   check_val "$1" "${2:-}"; shift; mirna_file=$1 ;;
        -u | --utr_file )     check_val "$1" "${2:-}"; shift; utr_file=$1 ;;
        -o | --outdir )       check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --sc )                check_val "$1" "${2:-}" lax; shift; sc=$1 ;;
        --en )                check_val "$1" "${2:-}" lax; shift; en=$1 ;;
        --no_strict )         strict=false ;;
        --more_opts )         check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )          check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )        check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )     check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )     check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )    check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )         script_help; exit 0 ;;
        -v | --version)       version_only=true ;;
        * )                   die "Invalid option $1" "$all_opts" ;;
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
[[ -z "$mirna_file" ]] && die "No miRNA file specified, do so with -m/--mirna_file" "$all_opts"
[[ -z "$utr_file" ]] && die "No UTR file specified, do so with -u/--utr_file" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$mirna_file" ]] && die "miRNA file $mirna_file does not exist"
[[ ! -f "$utr_file" ]] && die "UTR file $utr_file does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
out_raw="$outdir"/miranda_results.txt
out_parsed="$outdir"/miranda_parsed.tsv
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Build Miranda command options
miranda_opts="-sc $sc -en $en"
[[ "$strict" == true ]] && miranda_opts="$miranda_opts -strict"
[[ -n "$more_opts" ]] && miranda_opts="$miranda_opts $more_opts"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "miRNA file:                               $mirna_file"
echo "UTR file:                                 $utr_file"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Score threshold (--sc):                   $sc"
echo "Energy threshold (--en):                  $en"
echo "Strict mode:                              $strict"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
echo "Miranda command options:                  $miranda_opts"
echo "Raw output file:                          $out_raw"
echo "Parsed output file:                       $out_parsed"
log_time "Listing the input file(s):"
ls -lh "$mirna_file" "$utr_file"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run Miranda
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    "$mirna_file" \
    "$utr_file" \
    $miranda_opts \
    -out "$out_raw"

# Post-process the raw Miranda output into a more usable format (tab-delimited with header)
# Create the header row and append the parsed data into a final file
log_time "Parsing $TOOL_NAME output into a TSV file with per-transcript results..."
echo -e "miRNA\tTarget\tTot_Score\tTot_Energy\tMax_Score\tMax_Energy\tStrand\tLen_miRNA\tLen_Target\tPositions" \
    > "$out_parsed"
# NOTE: 'grep' exits with 1 when there are no hits, which should not abort the script
grep ">>" "$out_raw" | sed 's/>>//g' >> "$out_parsed" || true

nhits=$(( $(wc -l < "$out_parsed") - 1 ))
log_time "Number of miRNA-target pairs with hits: $nhits"
[[ "$nhits" -eq 0 ]] && log_time "WARNING: $TOOL_NAME found no hits - consider relaxing --sc/--en"

echo "# Showing the first few lines of the parsed output file:"
head -n 5 "$out_parsed"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lh "$out_raw" "$out_parsed"
final_reporting
