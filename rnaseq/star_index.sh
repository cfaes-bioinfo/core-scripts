#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=2:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=star_index
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Index a genome or transcriptome with STAR"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=STAR
TOOL_NAME=STAR
TOOL_DOCS="https://github.com/alexdobin/STAR, https://github.com/alexdobin/STAR/blob/master/doc/STARmanual.pdf"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# Container with STAR v. 2.7.11b and samtools v. 1.23.1
container_url=oras://community.wave.seqera.io/library/samtools_star:952fa4513a08d418
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
index_size="auto"
mem_bytes=4000000000        # Only used outside of Slurm; in a Slurm job, the job's memory is used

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
      sbatch $0 -i data/ref/genome.fa --annot data/ref/annotation.gtf -o results/star_index
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/ref/genome.fa -o results/star_index --more_opts \"--genomeChrBinNbits 16\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input nucleotide FASTA file (genome or transcriptome)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --annot             <file>  Reference annotation (GFF/GFF3/GTF) file          [default: none, but recommended]
                              (GTF preferred)
  --index_size        <int>   Value for --genomeSAindexNbases                   [default: $index_size => min(14, log2(genome size)/2 - 1)]
  --read_len          <int>   Read length (only applies with --annot)           [default: unset => STAR's default overhang of 100]
                              Determines the overhang length (read_len - 1).
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

NOTES:
  In a Slurm job, the memory allocated to the job is passed to STAR via
  'limitGenomeGenerateRAM': allocate more memory for larger genomes.

OUTPUT:
  Alongside the STAR index files, '<outdir>/logs' will contain:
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
annot=
read_len=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --annot )           check_val "$1" "${2:-}"; shift; annot=$1 ;;
        --index_size )      check_val "$1" "${2:-}"; shift; index_size=$1 ;;
        --read_len )        check_val "$1" "${2:-}"; shift; read_len=$1 ;;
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
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ -n "$annot" && ! -f "$annot" ]] && die "Annotation file $annot does not exist" "$all_opts"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# In a Slurm job, give STAR the memory that was allocated to the job (SLURM_MEM_PER_NODE is in MB)
if [[ "$IS_SLURM" == true ]]; then
    if [[ -n "${SLURM_MEM_PER_NODE:-}" ]]; then
        mem_bytes=$((SLURM_MEM_PER_NODE * 1000000))
    elif [[ -n "${SLURM_MEM_PER_CPU:-}" ]]; then
        mem_bytes=$((SLURM_MEM_PER_CPU * ${SLURM_CPUS_ON_NODE:-1} * 1000000))
    fi
fi

# Build other arguments
annot_opt=
annot_tags=
if [[ -n "$annot" ]]; then
    annot_opt="--sjdbGTFfile $annot"
    # GFF (as opposed to GTF) files need to be told which attribute links exons to transcripts
    [[ "$annot" =~ \.gff3?$ ]] && annot_tags="--sjdbGTFtagExonParentTranscript Parent"
fi
overhang_opt=

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input assembly FASTA:                     $infile"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n "$annot" ]] && echo "Input annotation file:                    $annot"
[[ -n "$read_len" ]] && echo "Read length (for overhang size):          $read_len"
[[ "$index_size" != "auto" ]] && echo "Index size:                               $index_size"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile"
[[ -n "$annot" ]] && ls -lh "$annot"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# STAR doesn't accept zipped FASTA files -- unzip if needed
if [[ "$infile" = *.gz ]]; then
    infile_unzip=${infile%.gz}
    if [[ ! -f "$infile_unzip" ]]; then
        log_time "Unzipping the currently gzipped FASTA file..."
        gunzip -c "$infile" > "$infile_unzip"
    else
        log_time "Using unzipped version of the FASTA file"
        ls -lh "$infile_unzip"
    fi
    infile="$infile_unzip"
fi

# Determine index size: STAR recommends min(14, log2(genome size)/2 - 1)
if [[ "$index_size" == "auto" ]]; then
    log_time "Automatically determining the index size..."
    genome_size=$(grep -v "^>" "$infile" | wc -c)
    # awk: log2(x) = log(x)/log(2); take the integer part, and cap at 14
    index_size=$(awk -v g="$genome_size" 'BEGIN {n = int(log(g) / log(2) / 2 - 1); print (n > 14 ? 14 : n)}')
    log_time "Genome size (autom. determined):  $genome_size"
    log_time "Index size (autom. determined):   $index_size"
fi

# If read length is provided, determine overhang
if [[ -n "$read_len" ]]; then
    overhang=$(( read_len - 1 ))
    overhang_opt="--sjdbOverhang $overhang"
    log_time "Based on read length $read_len, setting overhang to: $overhang"
fi

# Run the tool
# NOTE: --outFileNamePrefix makes STAR write its Log.out to the output dir, not the working dir
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    --runMode genomeGenerate \
    --limitGenomeGenerateRAM "$mem_bytes" \
    --genomeDir "$outdir" \
    --genomeFastaFiles "$infile" \
    --genomeSAindexNbases "$index_size" \
    --runThreadN "$threads" \
    --outFileNamePrefix "$outdir"/ \
    $annot_opt \
    $annot_tags \
    $overhang_opt \
    $more_opts

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
