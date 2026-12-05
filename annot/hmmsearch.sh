#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --cpus-per-task=40
#SBATCH --mem=48G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=hmmsearch
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run HMMER's hmmsearch (profiles vs a sequence DB) or hmmscan
(sequences vs a profile DB) and write both --tblout and --domtblout. The
domain table has per-domain envelope coordinates, which can be used to extract
the matching region from each sequence."
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=hmmsearch
TOOL_NAME=HMMER
TOOL_DOCS=http://hmmer.org
VERSION_COMMAND="$TOOL_BINARY -h | sed -n '2p'"

# Defaults - generic
env_type=conda              # 'conda' / 'container' / 'none'
container_url=
container_dir="$HOME/containers"
container_path=
conda_path=/fs/ess/PAS0471/jelmer/conda/hmmer

# Defaults - tool parameters
mode=hmmsearch              # 'hmmsearch' or 'hmmscan'
hmm=
cut_ga=true                 # Use each profile's curated gathering threshold
evalue=                     # Only used when --no_cut_ga is passed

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
  - Search a profile set against predicted ORF proteins:
      sbatch $0 -i results/orfs/A_orfs.faa --hmm data/ref/profiles.hmm -o results/hmm/A
  - Scan each sequence against Pfam-A (note: --hmm must be hmmpress-ed):
      sbatch $0 -i proteins.faa --hmm data/ref/pfam/Pfam-A.hmm --mode hmmscan -o results/pfam
  - Use an E-value cutoff instead of the gathering thresholds:
      sbatch $0 -i proteins.faa --hmm my.hmm -o out --no_cut_ga --evalue 1e-5

REQUIRED OPTIONS:
  -i/--infile         <file>  Input protein FASTA (the sequence database)
  --hmm               <file>  Input HMM profile file. For --mode hmmscan it
                              must have been indexed with 'hmmpress'.
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --mode              <str>   'hmmsearch' (profiles vs sequences) or           [default: $mode]
                              'hmmscan' (sequences vs profiles)
  --no_cut_ga                 Don't use the profiles' gathering thresholds      [default: use --cut_ga]
                              (needed for profile sets that have none, which
                              includes most sets built outside Pfam)
  --evalue            <num>   E-value threshold, with --no_cut_ga               [default: HMMER default]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/<id>.tblout        - per-sequence hits
  <outdir>/<id>.domtblout     - per-domain hits, with envelope coordinates
  <outdir>/<id>.out           - the main human-readable output

  Alongside these, '<outdir>/logs' will contain:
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
infile=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --hmm )             check_val "$1" "${2:-}"; shift; hmm=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --mode )            check_val "$1" "${2:-}"; shift; mode=$1 ;;
        --no_cut_ga )       cut_ga=false ;;
        --evalue )          check_val "$1" "${2:-}"; shift; evalue=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )   check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )   check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )  check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )       script_help; exit 0 ;;
        -v | --version)     version_only=true ;;
        * )                 die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
# The binary depends on the mode, so set it before any version reporting
[[ "$mode" != "hmmsearch" && "$mode" != "hmmscan" ]] &&
    die "--mode should be 'hmmsearch' or 'hmmscan' but is '$mode'" "$all_opts"
TOOL_BINARY=$mode
VERSION_COMMAND="$TOOL_BINARY -h | sed -n '2p'"

# Check software env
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
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$hmm" ]] && die "No HMM file specified, do so with --hmm" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -f "$hmm" ]] && die "HMM file $hmm does not exist"

# hmmscan reads a pressed profile DB, so fail early rather than deep inside HMMER
if [[ "$mode" == "hmmscan" && ! -f "$hmm".h3i ]]; then
    die "--mode hmmscan needs an hmmpress-ed --hmm file, but $hmm.h3i is missing"
fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

sample_id=$(basename "$infile" | sed -E 's/\.(fa|faa|fasta|fna)(\.gz)?$//')

# Thresholding: --cut_ga uses each profile's own curated threshold, which is
# the right default for Pfam. Most sets built outside Pfam carry no GA lines
# and so need --no_cut_ga: they fail under --cut_ga with "GA bit thresholds
# unavailable on model". Check a new profile set before assuming it has them.
thresh_arg="--cut_ga"
if [[ "$cut_ga" == false ]]; then
    thresh_arg=
    [[ -n "$evalue" ]] && thresh_arg="-E $evalue"
fi

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input sequence file:                      $infile"
echo "Input HMM file:                           $hmm"
echo "Output dir:                               $outdir"
echo
echo "Mode:                                     $mode"
echo "Thresholding:                             ${thresh_arg:-HMMER default}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile" "$hmm"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
log_time "Running $TOOL_NAME $mode..."
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
# NOTE: hmmsearch takes the HMM first and the sequence DB second; hmmscan takes
#       the same order, so one argument order serves both modes.
eval runstats "$TOOL_BINARY" \
    --tblout "$(printf '%q' "$outdir/$sample_id.tblout")" \
    --domtblout "$(printf '%q' "$outdir/$sample_id.domtblout")" \
    -o "$(printf '%q' "$outdir/$sample_id.out")" \
    $thresh_arg \
    --cpu "$threads" \
    $more_opts \
    "$(printf '%q' "$hmm")" \
    "$(printf '%q' "$infile")"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Number of hits (excluding comment lines):"
echo "  per-sequence (tblout): $(grep -vc '^#' "$outdir/$sample_id.tblout" || true)"
echo "  per-domain (domtblout): $(grep -vc '^#' "$outdir/$sample_id.domtblout" || true)"

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
