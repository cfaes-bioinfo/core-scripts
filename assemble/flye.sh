#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=20:00:00
#SBATCH --cpus-per-task=40
#SBATCH --mem=172G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=flye
#SBATCH --output=slurm-flye-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run Flye to assemble a genome with long reads"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=flye
TOOL_NAME=Flye
TOOL_DOCS=https://github.com/fenderglass/Flye/blob/flye/docs/USAGE.md
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generics
#? 2024-09-24: Using a container by default because I regularly get malloc and core dumping with the Conda env
env_type=container                                    # Use a 'conda' env or a Singularity 'container'
conda_path=
container_url=oras://community.wave.seqera.io/library/flye:2.9.6--0c4130a5dcdcfcbf
container_path=
container_dir="$HOME/containers"
version_only=false                 # When true, just print tool & script version info and exit

# Defaults - tool parameters
iterations=1
resume=false && resume_opt=

# ==============================================================================
#                                   FUNCTIONS
# ==============================================================================
script_help() {
    echo -e "\n                          $0"
    echo "      (v. $SCRIPT_VERSION by $SCRIPT_AUTHOR, $REPO_URL)"
    echo "        =============================================================="
    echo "DESCRIPTION:"
    echo "  $DESCRIPTION"
    echo
    echo "USAGE / EXAMPLE COMMANDS:"
    echo "  - Basic usage:"
    echo "      sbatch $0 -i data/minion/my.fastq -o results/flye"
    echo
    echo "REQUIRED OPTIONS:"
    echo "  -o/--outfile        <file>  Output assembly FASTA file (use extension '.fa' or '.fasta')"
    echo "  --read_type         <str>   Read type, one of: 'pacbio-raw', 'pacbio-corr', 'pacbio-hifi',
                                          'nano-raw', 'nano-corr', 'nano-hq' -- see Flye help for details"
    echo "To specify the input read files, use one of the two following options:"
    echo "  -i/--reads          <file>  One or more input FASTQ files"
    echo "                                In case of multiple files, quote the entire string and space-separate paths, e.g.:"
    echo "                                -i \"data/minion/file1.fastq data/minion/file1.fastq\""
    echo "  --fofn              <file>  Text file with list of input FASTQ files one per line (File OF File Names, fofn)"
    echo
    echo "OTHER KEY OPTIONS:"
    echo "  --genome_size       <str>   Genome size estimate, e.g '4.6m' or '1g'    [default: no estimate]"
    echo "  --iterations        <int>   Number of polishing iterations              [default: 1]"
    echo "  --resume                    Resume previous run"
    echo "  --more_opts         <str>   Quoted string with additional options for $TOOL_NAME"
    echo
    echo "UTILITY OPTIONS:"
    echo "  --env_type          <str>   Use a Singularity container ('container') or a Conda env ('conda') [default: $env_type]"
    echo "  --conda_env         <dir>   Full path to a Conda environment to use [default: $conda_path]"
    echo "  --container_url     <str>   URL to download the container from      [default: $container_url]"
    echo "  --container_dir     <str>   Dir to download the container to        [default: $container_dir]"
    echo "  -h/--help                   Print this help message and exit"
    echo "  -v/--version                Print the version of this script and of $TOOL_NAME and exit"
    echo
    echo "TOOL DOCUMENTATION: $TOOL_DOCS"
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
declare -a infiles=()
fofn=
outfile=
read_type=
genome_size= && genome_size_opt=
more_opts=
threads=

# Parse command-line args
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; IFS=" " read -r -a infiles <<< "$1" ;;
        --fofn )            check_val "$1" "${2:-}"; shift; fofn=$1 ;;
        -o | --assembly )   check_val "$1" "${2:-}"; shift; outfile=$1 ;;
        --genome_size )     check_val "$1" "${2:-}"; shift; genome_size=$1 ;;
        --read_type )       check_val "$1" "${2:-}"; shift; read_type=$1 ;;
        --iterations )      check_val "$1" "${2:-}"; shift; iterations=$1 ;;
        --resume )          resume=true && resume_opt="--resume" ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --container_dir )   check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )   check_val "$1" "${2:-}"; shift; container_url=$1 ;;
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
[[ ${#infiles[@]} = 0 && "$fofn" = "" ]] && die "No input file specified, do so with -i/--reads or --fofn" "$all_opts"
[[ -z "$outfile" ]] && die "No output file specified, do so with -o/--assembly" "$all_opts"

# Define outputs based on script parameters
outdir=$(dirname "$outfile")

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

LOG_DIR=$(realpath -m "$outdir")/logs && mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# If a FOFN was provided, read file list into an array
[[ "$fofn" != "" ]] && mapfile -t infiles <"$fofn"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo
[[ "$fofn" != "" ]] && echo "File with list of FASTQs (fofn):      $fofn"
echo "Input files with reads:               ${infiles[*]}"
echo "Number of input files:                ${#infiles[*]}"
echo "Input read type:                      $read_type"
echo "Output assembly file:                 $outfile"
echo "Genome size:                          $genome_size"
echo "Nr of polishing iterations:           $iterations"
echo "Resume previous run:                  $resume"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
for infile in "${infiles[@]}"; do
    [[ ! -f $infile ]] && die "Input file $infile does not exist!"
    ls -lh "$infile"
done
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY \
    --$read_type "${infiles[@]}" \
    --out-dir "$outdir" \
    --iterations "$iterations" \
    --threads "$threads" \
    $resume_opt \
    $genome_size_opt \
    $more_opts

# Copy assembly FASTA
echo -e "\n# Copying the assembly FASTA file:"
cp -v "$outdir"/assembly.fasta "$outfile"

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/*
final_reporting
