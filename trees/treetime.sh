#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=3:00:00
#SBATCH --cpus-per-task=6
#SBATCH --mem=24G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=treetime
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run TreeTime to date a phylogenetic tree using either tip dates or a clock rate"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=treetime
TOOL_NAME=TreeTime
TOOL_DOCS=https://treetime.readthedocs.io
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container                  # Use a 'conda' env or a Singularity 'container'
container_url=oras://community.wave.seqera.io/library/treetime:0.12.1--7f0a99752f652586
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
confidence_opt="--confidence"       # Not possible with a fixed clock rate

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
  - Basic usage, with a pre-inferred tree and tip dates:
      sbatch $0 -i results/snippy/core.full.aln --tree results/iqtree/aln.treefile \\
        --dates metadata/dates.tsv -o results/treetime
  - Use a fixed clock rate instead of estimating it from the tip dates:
      sbatch $0 -i aln.fa --tree aln.treefile --dates metadata/dates.tsv -o results/treetime --clock_rate 1e-6
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i aln.fa --tree aln.treefile --dates metadata/dates.tsv -o results/treetime --more_opts \"--reroot least-squares\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input alignment file in FASTA, Phylip, or VCF format
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --dates             <file>  Input CSV/TSV with sampling date for each sample
                              The sample name column should be named 'name', 'strain', or 'accession',
                              and there should be a column with 'date' in its name; dates as YYYY-MM-DD
                              If column names are different, use:
                              --more_opts '--date-column <date-column> --name-column <samplename-column>'
  --tree              <file>  Tree file in Nexus or Newick format
                              (Required when using a container, because the container
                              has no software to infer a tree. With Conda or --env_type none,
                              $TOOL_NAME will infer a tree if this is omitted,
                              provided IQ-TREE, FastTree or RAxML is in your PATH.)

OTHER KEY OPTIONS:
  --clock_rate        <num>   Clock rate to assume                              [default: estimate rate from tip dates]
                              Note: even when specifying a clock rate, you still need a dates file
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the tool's own output, '<outdir>/logs' will contain:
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
date_file=
tree= && tree_opt=
clock_rate= && clock_rate_opt=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --dates )           check_val "$1" "${2:-}"; shift; date_file=$1 ;;
        --tree )            check_val "$1" "${2:-}"; shift; tree=$1 ;;
        --clock_rate )      check_val "$1" "${2:-}"; shift; clock_rate=$1 ;;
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
[[ -z "$infile" ]] && die "No input alignment file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$date_file" ]] && die "No dates file specified, do so with --dates" "$all_opts"
[[ ! -f "$infile" ]] && die "Input alignment file $infile does not exist"
[[ ! -f "$date_file" ]] && die "Input dates file $date_file does not exist"
[[ -n "$tree" && ! -f "$tree" ]] && die "Input tree file $tree does not exist"
[[ -z "$tree" && "$env_type" == "container" ]] &&
    die "No tree file specified, do so with --tree (the container can't infer a tree)" "$all_opts"

# Define outputs and options based on script parameters
# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
file_id=$(basename "${infile%.*}")
[[ -n "$tree" ]] && tree_opt="--tree $tree"
if [[ -n "$clock_rate" ]]; then
    clock_rate_opt="--clock-rate $clock_rate"
    confidence_opt=                 # Can't use this option with a fixed rate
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
echo "Input alignment file:                     $infile"
echo "Input dates file:                         $date_file"
[[ -n "$tree" ]] && echo "Input tree file:                          $tree"
[[ -n "$clock_rate" ]] && echo "Clock rate:                               $clock_rate"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile" "$date_file"
[[ -n "$tree" ]] && ls -lh "$tree"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    --aln "$infile" \
    --dates "$date_file" \
    --outdir "$outdir" \
    $tree_opt \
    $clock_rate_opt \
    $confidence_opt \
    --covariation \
    --tip-labels \
    --stochastic-resolve \
    --plot-tree "$file_id".png \
    $more_opts

#? Other TreeTime options:
#> --reroot         min_dev / least-squares / oldest
#> --keep-root

log_time "Showing the contents of the output dates.tsv:"
cat -n "$outdir"/dates.tsv

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
