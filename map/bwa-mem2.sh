#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=2:00:00
#SBATCH --cpus-per-task=10
#SBATCH --mem=40G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=bwa-mem2
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Map short reads to a reference using BWA MEM, and output a sorted and indexed BAM file and a 'samtools flagstat' QC stats file"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=bwa-mem2
TOOL_NAME=BWA-MEM2
TOOL_DOCS=https://github.com/bwa-mem2/bwa-mem2
VERSION_COMMAND='bwa-mem2 version 2>/dev/null && ${CONTAINER_PREFIX:-} samtools --version | head -n 1'

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# With bwa-mem2 2.3 and samtools 1.25
# (NOTE: bwa-mem2 2.3 still reports its version as 2.2.1)
container_url=oras://community.wave.seqera.io/library/bwa-mem2_samtools:a780ba1fc3919ad3
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
single_end=false            # Assume that reads are PE
use_secondary=true          # Use bwa mem's -M option: output additional shorter hits as secondary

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
      sbatch $0 -i data/fastq/A_R1.fastq.gz --index_dir results/bwa_index -o results/bwa
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/fastq/A_R1.fastq.gz --index_dir results/bwa_index -o results/bwa --more_opts \"-k 25\"

REQUIRED OPTIONS:
  -i/--R1             <file>  Input FASTQ file (for paired-end: only pass R1;
                              R2 will be inferred)
  --index_dir         <dir>   Input genome index directory (with bwa index files)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --no_secondary              Don't use BWA MEM's '-M' option to output shorter
                              additional hits as 'secondary'                    [default: use -M]
  --readgroup         <str>   Readgroup string to be added to the BAM file
  --single_end                Reads are single-end - don't look for R2 file     [default: PE reads]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  - <outdir>/<sample ID>.bam + .bam.bai
  - <outdir>/flagstat/<sample ID>.flagstat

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
outdir=
index_dir=
R2=
readgroup_string= && readgroup_arg=
threads=
more_opts=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --R1 )         check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --index_dir )       check_val "$1" "${2:-}"; shift; index_dir=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --single_end )      single_end=true ;;
        --no_secondary )    use_secondary=false ;;
        --readgroup )       check_val "$1" "${2:-}"; shift; readgroup_string=$1 ;;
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
[[ -z "$infile" ]] && die "No input FASTQ file specified, do so with -i/--R1" "$all_opts"
[[ -z "$index_dir" ]] && die "No input index dir specified, do so with --index_dir" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -d "$index_dir" ]] && die "Input index dir $index_dir does not exist"

# Determine R2 file, output prefix, etc
R1_basename=$(basename "$infile" | sed -E 's/.fa?s?t?q.gz//')
if [[ "$single_end" == false ]]; then
    R1_suffix=$(echo "$infile" | sed -E 's/.*(_R?1).*fa?s?t?q.gz/\1/')
    sampleID=${R1_basename/"$R1_suffix"/}

    # Determine name of R2 file
    if [[ -z "$R2" ]]; then
        R2_suffix=${R1_suffix/1/2}
        R2=${infile/$R1_suffix/$R2_suffix}
    fi

    [[ ! -f "$R2" ]] && die "R2 input file $R2 does not exist"
    [[ "$infile" == "$R2" ]] && die "Input file R1 is the same as R2 ($infile)"
else
    sampleID="$R1_basename"
fi

# Reference index prefix
n_index=$(find "$index_dir" -name "*amb" | wc -l)
[[ "$n_index" == 0 ]] && die "No BWA index files found in index dir $index_dir"
[[ "$n_index" -gt 1 ]] && log_time "WARNING: More than one BWA indices found, using the first"
index_prefix=$(find "$index_dir" -name "*amb" | head -n 1 | sed 's/.amb//')

# Other
[[ -n "$readgroup_string" ]] && readgroup_arg="-R $readgroup_string"
if [[ "$use_secondary" == true ]]; then secondary_arg="-M"; else secondary_arg=; fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
bam=$outdir/"$sampleID".bam
flagstat_file="$outdir"/flagstat/"$sampleID".flagstat
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR" "$outdir"/flagstat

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
echo "Input (R1) FASTQ file:                    $infile"
[[ -n "$R2" ]] && echo "Input R2 FASTQ file:                      $R2"
echo "Reads are single end:                     $single_end"
echo "Shorter hits are output as secondary:     $use_secondary"
echo "Index prefix:                             $index_prefix"
echo "Output BAM file:                          $bam"
echo "Output flagstat file:                     $flagstat_file"
[[ -n "$readgroup_string" ]] && echo "Readgroup string:                         $readgroup_string"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile" ${R2:+"$R2"}
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env
samtools_binary="${CONTAINER_PREFIX:-} samtools"

# Run the tool
# NOTE: '${R2:+"$R2"}' passes nothing at all (rather than an empty argument)
#       when the reads are single-end
log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY mem \
    -t "$threads" \
    $readgroup_arg \
    $secondary_arg \
    $more_opts \
    "$index_prefix" \
    "$infile" \
    ${R2:+"$R2"} |
    runstats $samtools_binary sort \
    --threads "$threads" \
    -o "$bam" -

#? Useful bwa flags:
#?  -t nr of threads
#?  -a alignments for single-end / unpaired reads are also output, as secondary alignments
#?  -M shorter split reads are output as secondary alignments, for Picard compatibility
#?  -R "@RG\tID:group1\tSM:$IND\tPL:illumina\tLB:lib1"

log_time "Indexing the BAM file..."
runstats $samtools_binary index -@ "$threads" "$bam"

# Get mapping stats
log_time "Getting mapping stats with Samtools flagstat:"
$samtools_binary flagstat "$bam" > "$flagstat_file"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the output BAM file:"
ls -lh "$bam"
log_time "Number of mapped reads:"
grep "primary mapped" "$flagstat_file"
[[ -n "$R2" ]] && grep "properly paired" "$flagstat_file"
final_reporting
