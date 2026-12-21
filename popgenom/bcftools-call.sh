#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=6:00:00
#SBATCH --cpus-per-task=15
#SBATCH --mem=60G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=bcftools-call
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run 'bcftools mpileup' and 'bcftools call' to call variants using BAM files and a reference FASTA"
SCRIPT_VERSION="2026-12-19"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=bcftools
TOOL_NAME=BCFtools
TOOL_DOCS="https://samtools.github.io/bcftools/bcftools.html; https://samtools.github.io/bcftools/howtos/variant-calling.html"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/bcftools:1.25--6d8635d7f1b247d3
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Defaults - tool parameters
allsites=false      # Only output variant sites
consensus_caller=false  # Use 'bcftools call -m' (multiallelic caller), not '-c'
maxdepth=500        # Vs. mpileup default of 250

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
      sbatch $0 --ref_fasta data/assembly.fa --bam_dir results/bwa -o results/mpileup/variants.vcf.gz
  - Pass extra options to mpileup and call (note the quoting):
      sbatch $0 --ref_fasta data/assembly.fa --bam_dir results/bwa -o results/mpileup/variants.vcf.gz \\
        --opts_mpileup \"--min-MQ 20\" --opts_call \"--ploidy 1\"
  - Call all sites with the consensus caller, e.g. as input for PSMC:
      sbatch $0 --ref_fasta data/assembly.fa --bam_dir results/bwa -o results/mpileup/variants.vcf.gz \\
        --allsites --consensus_caller

REQUIRED OPTIONS:
  --ref_fasta         <file>  Input reference FASTA file
  --bam_dir           <dir>   Directory with input BAM files ('*.bam')
  -o/--vcf            <file>  Output gzipped VCF file (extension 'vcf.gz')

OTHER KEY OPTIONS:
  --allsites                  Output ALL sites in the VCF, not just variants
  --maxdepth          <int>   Max depth for mpileup                             [default: $maxdepth]
                                Note: this applies separately for each BAM file.
                                A higher value is mostly needed for BAM files
                                that have been merged across samples.
  --consensus_caller          Use the consensus caller ('bcftools call -c')     [default: multiallelic caller, '-m']
                                This is needed for 'vcfutils.pl vcf2fq' (e.g. for
                                PSMC), which reads the INFO/FQ and INFO/MQ fields
                                that only '-c' writes.
  --opts_mpileup      <str>   Quoted string with additional argument(s) for bcftools mpileup
  --opts_call         <str>   Quoted string with additional argument(s) for bcftools call

OUTPUT:
  Alongside the VCF file, '<vcf dir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    <vcf name>.bam_list.txt - The list of input BAM files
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
fasta=
bam_dir=
vcf=
opts_mpileup=
opts_call=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref_fasta )       check_val "$1" "${2:-}"; shift; fasta=$1 ;;
        --bam_dir )         check_val "$1" "${2:-}"; shift; bam_dir=$1 ;;
        -o | --vcf )        check_val "$1" "${2:-}"; shift; vcf=$1 ;;
        --maxdepth )        check_val "$1" "${2:-}"; shift; maxdepth=$1 ;;
        --allsites )        allsites=true ;;
        --consensus_caller ) consensus_caller=true ;;
        --opts_mpileup )    check_val "$1" "${2:-}" lax; shift; opts_mpileup=$1 ;;
        --opts_call )       check_val "$1" "${2:-}" lax; shift; opts_call=$1 ;;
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
[[ -z "$fasta" ]] && die "No input reference genome FASTA file specified, do so with --ref_fasta" "$all_opts"
[[ -z "$bam_dir" ]] && die "No dir with BAM files specified, do so with --bam_dir" "$all_opts"
[[ -z "$vcf" ]] && die "No output VCF file specified, do so with -o/--vcf" "$all_opts"
[[ ! -f "$fasta" ]] && die "Input reference genome FASTA file $fasta does not exist"
[[ ! -d "$bam_dir" ]] && die "BAM directory $bam_dir does not exist"

# Define outputs based on script parameters
outdir=$(dirname "$vcf")

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
if [[ "$allsites" == true ]]; then allsites_opt=; else allsites_opt="-v"; fi
if [[ "$consensus_caller" == true ]]; then
    VARCALL_METHOD="--consensus-caller"
else
    VARCALL_METHOD="--multiallelic-caller"
fi

# Make a list of the BAM files (a list file avoids command-line length limits)
# Named after the output VCF: jobs that write to the same dir (e.g., one per contig)
# would otherwise overwrite each other's list while it is being read
bam_list="$LOG_DIR"/$(basename "${vcf%.vcf.gz}").bam_list.txt
find "$bam_dir" -maxdepth 1 -name '*.bam' | sort > "$bam_list"
n_bam=$(wc -l < "$bam_list")
[[ "$n_bam" -eq 0 ]] && die "No BAM files ('*.bam') found in $bam_dir" "$all_opts"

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
echo "Input reference genome FASTA file:        $fasta"
echo "BAM directory:                            $bam_dir"
echo "Number of BAM files:                      $n_bam"
echo "Output all sites in the VCF:              $allsites"
echo "Max depth for mpileup:                    $maxdepth"
echo "Calling method:                           $VARCALL_METHOD"
echo "Output VCF file:                          $vcf"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $opts_mpileup ]] && echo "Additional options for mpileup:           $opts_mpileup"
[[ -n $opts_call ]] && echo "Additional options for call:              $opts_call"
log_time "Listing the input file(s):"
ls -lh "$fasta"
xargs ls -lh < "$bam_list"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
# NOTE: '--output-type u/z' => uncompressed BCF / compressed VCF
#       --multiallelic-caller: the default calling method
#       --consensus-caller: the old calling method, needed for 'vcfutils.pl vcf2fq'
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" mpileup \
    --max-depth "$maxdepth" \
    --fasta-ref "$fasta" \
    --bam-list "$bam_list" \
    --output-type u \
    --threads "$threads" \
    $opts_mpileup |
    eval runstats "$TOOL_BINARY" call \
        "$VARCALL_METHOD" \
        --output "$vcf" \
        --output-type z \
        --threads "$threads" \
        --write-index \
        $opts_call \
        $allsites_opt

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the output VCF file:"
ls -lh "$vcf"*
final_reporting
