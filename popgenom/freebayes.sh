#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=24:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=40G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=freebayes
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run FreeBayes for variant calling, producing a bgzipped, indexed VCF file.
FreeBayes itself is single-threaded"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=freebayes
TOOL_NAME=FreeBayes
TOOL_DOCS=https://github.com/freebayes/freebayes
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/freebayes:1.3.10--d8c0349f8e346ad1
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Constants - tool parameters
PLOIDY=2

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
      sbatch $0 --bam results/sample.bam --ref_fasta reference.fa -o results/sample.vcf.gz
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 --bam_list bams.txt --ref_fasta reference.fa -o results/all.vcf.gz \\
        --more_opts \"--min-alternate-count 3\"

REQUIRED OPTIONS:
  --ref_fasta         <file>  Input reference FASTA file
  -o/--vcf            <file>  Output bgzipped VCF file (extension 'vcf.gz')
  USE ONE OF THE FOLLOWING TO SPECIFY INPUT BAM FILE(S):
  --bam               <file>  Input BAM file
  --bam_list          <file>  A file listing all BAM files to be used

OTHER KEY OPTIONS:
  --allsites                  Output ALL sites in the VCF, not just variants
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the VCF file (and its '.tbi' index), '<vcf dir>/logs' will contain:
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
ref_fasta=
bam=
bam_list=
bam_opt=
vcf=
allsites=false
allsites_opt=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref_fasta )       check_val "$1" "${2:-}"; shift; ref_fasta=$1 ;;
        --bam )             check_val "$1" "${2:-}"; shift; bam=$1 ;;
        --bam_list )        check_val "$1" "${2:-}"; shift; bam_list=$1 ;;
        -o | --vcf )        check_val "$1" "${2:-}"; shift; vcf=$1 ;;
        --allsites )        allsites=true; allsites_opt=--report-monomorphic ;;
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
[[ -z "$ref_fasta" ]] && die "No reference FASTA file specified, do so with --ref_fasta" "$all_opts"
[[ -z "$bam" && -z "$bam_list" ]] && die "No BAM file specified, do so with --bam or --bam_list" "$all_opts"
[[ -n "$bam" && -n "$bam_list" ]] && die "Use only one of --bam and --bam_list" "$all_opts"
[[ -z "$vcf" ]] && die "No output VCF file specified, do so with -o/--vcf" "$all_opts"
[[ "$vcf" != *.gz ]] && die "The output VCF file is bgzipped and should have extension '.vcf.gz'" "$all_opts"
[[ ! -f "$ref_fasta" ]] && die "Reference FASTA file $ref_fasta does not exist"
[[ -n "$bam" && ! -f "$bam" ]] && die "BAM file $bam does not exist"
[[ -n "$bam_list" && ! -f "$bam_list" ]] && die "BAM list file $bam_list does not exist"

# Define outputs based on script parameters
outdir=$(dirname "$vcf")

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Set BAM option
[[ -n "$bam" ]] && bam_opt="--bam $bam"
[[ -n "$bam_list" ]] && bam_opt="--bam-list $bam_list"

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
echo "Reference FASTA file:                     $ref_fasta"
[[ -n "$bam" ]] && echo "BAM file:                                 $bam"
[[ -n "$bam_list" ]] && echo "BAM list file:                            $bam_list"
echo "Output VCF file:                          $vcf"
echo "Ploidy:                                   $PLOIDY"
echo "Output all sites in the VCF:              $allsites"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$ref_fasta"
[[ -n "$bam" ]] && ls -lh "$bam"
if [[ -n "$bam_list" ]]; then
    ls -lh "$bam_list"
    echo "BAM files listed in $bam_list:"
    cat "$bam_list"
fi
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
# NOTE: FreeBayes writes an uncompressed VCF to stdout, so bgzip it and index it
#       (bgzip/tabix are available in the container; the prefix is empty with Conda)
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    --fasta-reference "$ref_fasta" \
    --ploidy "$PLOIDY" \
    $bam_opt \
    $allsites_opt \
    $more_opts |
    ${CONTAINER_PREFIX:-} bgzip -c > "$vcf"

log_time "Indexing the output VCF file..."
${CONTAINER_PREFIX:-} tabix -f -p vcf "$vcf"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
