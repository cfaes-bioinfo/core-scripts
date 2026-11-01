#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=6:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=20G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=bowtie1
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Map single-end reads to a reference genome with Bowtie1, and sort and index the output BAM with Samtools"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=bowtie
TOOL_NAME=Bowtie
TOOL_DOCS=https://bowtie-bio.sourceforge.net/index.shtml
VERSION_COMMAND='bowtie --version | head -n 1 && ${CONTAINER_PREFIX:-} samtools --version | head -n 1'

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# With bowtie 1.3.1 and samtools 1.23.1
container_url=oras://community.wave.seqera.io/library/bowtie_samtools:b5ddb8d24794f560
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
max_alignments=1       # Report up to this many valid alignments per read (-k)
report_all=false       # Report all valid alignments (-a); overrides -k
max_mismatches=2       # Max mismatches in the entire read (-v)
best_strata=true       # Use --best --strata for best-stratum alignments
exclude_unmapped=false
unmapped_out=          # Output unmapped reads to FASTQ file (--un)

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
      sbatch $0 -i data/reads.fastq.gz --index results/bowtie1_index/genome -o results/bowtie1
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/reads.fastq.gz --index results/bowtie1_index/genome -o results/bowtie1 --more_opts \"--trim5 2\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input FASTQ file (single-end reads)
  --index             <str>   Bowtie1 index prefix (as created by bowtie-build)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  -k/--max_alignments <int>   Report up to this many valid alignments per read  [default: $max_alignments]
  -a/--report_all             Report all valid alignments (overrides -k)        [default: $report_all]
  --max_mismatches    <int>   Max number of mismatches in the entire read (0-3) [default: $max_mismatches]
  --no_best_strata            Don't use --best --strata (best-stratum reporting)[default: best_strata=$best_strata]
  --exclude_unmapped          Exclude unmapped reads from the output BAM        [default: $exclude_unmapped]
  --unmapped_out      <dir>   Write unmapped reads to FASTQ file(s) in this dir [default: off]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  - <outdir>/<sample ID>.bam + .bam.bai
    (the sample ID is the input file name up to the first '.')
  - <unmapped_out>/<sample ID>_unmapped.fastq (with '--unmapped_out')

  Alongside these, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script, $TOOL_NAME, and Samtools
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
  -v/--version                Print script, $TOOL_NAME, and Samtools versions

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
index=
best_opts=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )         check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --index )               check_val "$1" "${2:-}"; shift; index=$1 ;;
        -o | --outdir )         check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -k | --max_alignments ) check_val "$1" "${2:-}"; shift; max_alignments=$1 ;;
        -a | --report_all )     report_all=true ;;
        --max_mismatches )      check_val "$1" "${2:-}"; shift; max_mismatches=$1 ;;
        --no_best_strata )      best_strata=false ;;
        --exclude_unmapped )    exclude_unmapped=true ;;
        --unmapped_out )        check_val "$1" "${2:-}"; shift; unmapped_out=$1 ;;
        --more_opts )           check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )            check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )          check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )       check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )       check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )      check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )           script_help; exit 0 ;;
        -v | --version)         version_only=true ;;
        * )                     die "Invalid option $1" "$all_opts" ;;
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
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$index" ]] && die "No index prefix specified, do so with --index" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
# NOTE: take the basename before removing extensions, so dots in dir names don't matter
sample_id=$(basename "$infile")
sample_id=${sample_id%%.*}
outfile="$outdir"/"$sample_id".bam
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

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
echo "Input file:                               $infile"
echo "Index prefix:                             $index"
echo "Output dir:                               $outdir"
echo "Output BAM file:                          $outfile"
echo
echo "Report all alignments (-a):               $report_all"
echo "Max alignments per read (-k):             $max_alignments"
echo "Max mismatches per read (-v):             $max_mismatches"
echo "Use --best --strata:                      $best_strata"
echo "Exclude unmapped reads:                   $exclude_unmapped"
echo "Write unmapped reads to:                  ${unmapped_out:-off}"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env
samtools_binary="${CONTAINER_PREFIX:-} samtools"

# Run the tool
log_time "Running $TOOL_NAME..."
# NOTE: Bowtie exits with an error if '--strata' is used with '-k 1' (without -a/-m)
if [[ "$best_strata" == true ]]; then
    best_opts="--best"
    [[ "$report_all" == true || "$max_alignments" -gt 1 ]] && best_opts="--best --strata"
fi

if [[ "$report_all" == true ]]; then
    align_opts="-a"
else
    align_opts="-k $max_alignments"
fi

un_opts=""
if [[ -n "$unmapped_out" ]]; then
    mkdir -p "$unmapped_out"
    un_opts="--un ${unmapped_out}/${sample_id}_unmapped.fastq"
fi

if [[ "$exclude_unmapped" == true ]]; then
    runstats $TOOL_BINARY \
        -x "$index" \
        "$infile" \
        $align_opts \
        -v "$max_mismatches" \
        $best_opts \
        $un_opts \
        --threads "$threads" \
        --sam \
        $more_opts |
        runstats $samtools_binary view -@ "$threads" -F 4 -b |
        runstats $samtools_binary sort -@ "$threads" -o "$outfile"
else
    runstats $TOOL_BINARY \
        -x "$index" \
        "$infile" \
        $align_opts \
        -v "$max_mismatches" \
        $best_opts \
        $un_opts \
        --threads "$threads" \
        --sam \
        $more_opts |
        runstats $samtools_binary sort -@ "$threads" -o "$outfile"
fi

log_time "Indexing the BAM file..."
runstats $samtools_binary index -@ "$threads" "$outfile"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
