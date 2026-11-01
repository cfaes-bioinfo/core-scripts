#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=3:00:00
#SBATCH --cpus-per-task=10
#SBATCH --mem=40G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=fqsub
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Subsample FASTQ files using seqtk"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY="seqtk sample"
TOOL_NAME=seqtk
TOOL_DOCS=https://github.com/lh3/seqtk
VERSION_COMMAND="seqtk 2>&1 | sed -n '3p'"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/seqtk:1.5--b412ffc6c41672e0
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Defaults - tool parameters
rand=$RANDOM
n_reads=100000
single_end=false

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
      sbatch $0 -i data/fastq/sampleA_R1.fastq.gz -o data/fastq_subset
  - Select 10% of reads instead of a fixed number:
      sbatch $0 -i data/fastq/sampleA_R1.fastq.gz -o data/fastq_subset -p 0.1

REQUIRED OPTIONS:
  -i/--R1             <file>  Input R1 FASTQ file (if paired-end, R2 file name
                              will be inferred)
  -o/--outdir         <dir>   Output dir (will be created if needed; can't be
                              the same as the input dir)

OTHER KEY OPTIONS:
  -n/--n_reads        <int>   Number of reads to select                         [default: $n_reads]
  -p/--prop_reads     <num>   Proportion of reads to select, e.g. '0.1'         [default: off]
                              (overrides -n/--n_reads)
  --single_end                Sequences are single-end                          [default: $single_end]
  --more_opts         <str>   Quoted string with one or more additional options
                              for '$TOOL_BINARY'

OUTPUT:
  Subsampled FASTQ files will be in '<outdir>'. Additionally, '<outdir>/logs'
  will contain:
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
R1_in=
R2_in=
outdir=
prop_reads=
more_opts=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --R1 )         check_val "$1" "${2:-}"; shift; R1_in=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -n | --n_reads )    check_val "$1" "${2:-}"; shift; n_reads=$1 ;;
        -p | --prop_reads ) check_val "$1" "${2:-}"; shift; prop_reads=$1 ;;
        --single_end )      single_end=true ;;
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
[[ -z "$R1_in" ]] && die "No input file specified, do so with -i/--R1" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$R1_in" ]] && die "Input R1 FASTQ file $R1_in does not exist"
[[ "$(realpath -m "$(dirname "$R1_in")")" == "$(realpath -m "$outdir")" ]] &&
    die "Input and output dirs can't be the same"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# FASTQ filename parsing
extension=$(echo "$R1_in" | sed -E 's/.*(\.fa?s?t?q\.gz$)/\1/')
R1_basename=$(basename "$R1_in" | sed -E 's/.fa?s?t?q.gz//')
if [[ "$single_end" == false ]]; then
    # Paired-end sequences
    R1_suffix=$(echo "$R1_in" | sed -E 's/.*(_R?1).*fa?s?t?q.gz/\1/')
    R2_suffix=${R1_suffix/1/2}
    R2_in=${R1_in/$R1_suffix/$R2_suffix}

    [[ ! -f "$R2_in" ]] && die "Input R2 FASTQ file $R2_in does not exist"
    [[ "$R1_in" == "$R2_in" ]] && die "Input R1 and R2 FASTQ files are the same file, $R1_in"

    sample_id=${R1_basename/"$R1_suffix"/}
    R1_out="$outdir"/"$sample_id"_R1.fastq.gz
    R2_out="$outdir"/"$sample_id"_R2.fastq.gz
else
    sample_id=$(basename "$R1_in" | sed -E "s/${extension}//")
    R1_out="$outdir"/"$sample_id".fastq.gz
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
echo "Input R1 FASTQ file:                      $R1_in"
[[ "$single_end" == false ]] && echo "Input R2 FASTQ file:                      $R2_in"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Reads are single-end:                     $single_end"
echo "Random seed:                              $rand"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$R1_in"
[[ "$single_end" == false ]] && ls -lh "$R2_in"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# STEP A: Count nr of input reads ---------------------------------------------
log_time "Counting the number of reads in the input..."
# Number of reads in input FASTQ file (4 lines per read):
n_total=$(zcat "$R1_in" | awk '{s++} END {print s/4}')
# If prop_reads is given, calculate n_reads (rounded down to an integer):
[[ -n $prop_reads ]] &&
    n_reads=$(awk -v n="$n_total" -v p="$prop_reads" 'BEGIN {printf "%d", n * p}')
# Report:
echo "Input nr of reads:                        $n_total"
[[ -n $prop_reads ]] && echo "Proportion of reads to keep:              $prop_reads"
echo "Output number of reads:                   $n_reads"

# STEP B: Run seqtk ------------------------------------------------------------
# NOTE: the same seed is used for R1 and R2, so that read pairs are kept intact.
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    -s"$rand" $more_opts "$(printf '%q' "$R1_in")" "$n_reads" | gzip > "$R1_out"
if [[ "$single_end" == false ]]; then
    log_time "Running $TOOL_NAME for the reverse reads..."
    eval runstats "$TOOL_BINARY" \
        -s"$rand" $more_opts "$(printf '%q' "$R2_in")" "$n_reads" | gzip > "$R2_out"
fi

# STEP C: Count reads in output ------------------------------------------------
log_time "Counting the number of reads in the output..."
n_R1_out=$(zcat "$R1_out" | awk '{s++} END {print s/4}')
log_time "Number of reads in output file(s):"
echo "R1: $n_R1_out"
if [[ "$single_end" == false ]]; then
    n_R2_out=$(zcat "$R2_out" | awk '{s++} END {print s/4}')
    echo "R2: $n_R2_out"
fi

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/"$sample_id"* 2>/dev/null ||
    log_time "WARNING: No output files found in the output dir $outdir"
final_reporting
