#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=6:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=purge_dups
#SBATCH --output=slurm-purge_dups-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run purge_dups to remove very similar contigs (likely haplotypic variants from a genome assembly)"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=run_purge_dups.py
TOOL_NAME="purge_dups"
TOOL_DOCS=https://github.com/dfguan/purge_dups
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generics
env_type=container                       # Use a 'conda' env or a Singularity 'container'
conda_path=
container_path=
container_url=docker://quay.io/biocontainers/purge_dups:1.2.6--h577a1d6_3
container_dir="$HOME/containers"
version_only=false                 # When true, just print tool & script version info and exit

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
    echo "  - Basic usage example:"
    echo "      sbatch $0 --assembly results/flye/asm.fasta --reads data/minion/my.fastq.gz -o results/purge_dups/asm.fasta"
    echo
    echo "REQUIRED OPTIONS:"
    echo "  --assembly          <file>  Input FASTA file with genome assembly"
    echo "  --reads             <file>  Input long-read FASTQ file"
    echo "  -o/--outfile        <dir>   Output assembly FASTA file (dir will be created if needed)"
    echo
    echo "OTHER KEY OPTIONS:"
    echo "  --config            <file>  Input config file"
    echo "  --more_opts         <str>   Quoted string with additional options for $TOOL_NAME"
    echo
    echo "UTILITY OPTIONS:"
    echo "  --env_type          <str>   Software environment: 'conda' or 'container'      [default: $env_type]"
    echo "                              (Singularity/Apptainer)"
    echo "  --container_url     <str>   URL/URI to download a container from              [default: ${container_url:-none}]"
    echo "  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]"
    echo "  --container_path    <file>  Local container image file ('.sif') to use        [default: ${container_path:-none}]"
    echo "  --conda_path        <dir>   Full path to a Conda environment to use           [default: ${conda_path:-none}]"
    echo "  -h/--help                   Print this help message"
    echo "  -v/--version                Print script and $TOOL_NAME versions"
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
assembly=
reads=
outfile=
config=
more_opts=

# Parse command-line args
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --assembly )        check_val "$1" "${2:-}"; shift; assembly=$1 ;;
        --reads )           check_val "$1" "${2:-}"; shift; reads=$1 ;;
        -o | --outfile )    check_val "$1" "${2:-}"; shift; outfile=$1 ;;
        --config )          check_val "$1" "${2:-}"; shift; config=$1 ;;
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
[[ -z "$assembly" ]] && die "No input assembly file specified, do so with --assembly" "$all_opts"
[[ -z "$reads" ]] && die "No input reads file specified, do so with --reads" "$all_opts"
[[ -z "$outfile" ]] && die "No output file specified, do so with -o/--outfile" "$all_opts"
[[ ! -f "$assembly" ]] && die "Input assembly file $assembly does not exist"
[[ ! -f "$reads" ]] && die "Input file $reads does not exist"

# Define outputs based on script parameters
[[ ! "$outfile" =~ ^/ ]] && outfile="$PWD"/"$outfile"
outdir=$(dirname "$outfile")

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

LOG_DIR=$(realpath -m "$outdir")/logs && mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"
file_ext=$(basename "$assembly" | sed -E 's/.*(.fasta|.fa|.fna)$/\1/')
genome_id=$(basename "$assembly" "$file_ext")
assembly=$(realpath "$assembly")
reads=$(realpath "$reads")
if [[ "$env_type" == "container" ]]; then
    BIN_DIR=/usr/local/bin    # Where the purge_dups binaries live inside the Biocontainer
else
    BIN_DIR="$conda_path"/bin
fi

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Input assembly FASTA:                     $assembly"
echo "Input long reads FASTQ:                   $reads"
echo "Output dir:                               $outdir"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$assembly" "$reads"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Move into the outdir
cd "$outdir" || exit 1

# Create a reads fofn
ls -1 "$reads" > reads.fofn

# Prepare the config file
if [[ -z "$config" ]]; then
    log_time "Now Preparing the config file..."
    config="$outdir"/config.json
    runstats $CONTAINER_PREFIX pd_config.py \
        --name "$config" \
        "$assembly" \
        reads.fofn

    # Disable the BUSCO step: the purge_dups Biocontainer doesn't include BUSCO,
    # so this step always fails with exit code 127 (BUSCO is run separately elsewhere)
    jq '.busco.skip = 1' "$config" > "$config".tmp && mv "$config".tmp "$config"
fi
log_time "Showing the contents of the config file..."
cat "$config"
echo

# Run Purge-dups
log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY \
    --platform bash \
    $more_opts \
    $config \
    $BIN_DIR \
    "$genome_id"

log_time "Copying the output file:"
cp -v "$genome_id"/seqs/"$genome_id".purged.fa "$outfile"

# Check in- vs output
log_time "Number of contigs in the input file: $(grep -c ">" "$assembly")"
log_time "Number of contigs in the output file: $(grep -c ">" "$outfile")"
log_time "Stats on the input file:"
seqkit stats "$assembly"
log_time "Stats on the output file:"
seqkit stats "$outfile"

# Final reporting
log_time "Listing files in the output dir:"
ls -lh "$outfile"
final_reporting
