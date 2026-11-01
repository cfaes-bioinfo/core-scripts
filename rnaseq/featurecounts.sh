#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=5:00:00
#SBATCH --cpus-per-task=10
#SBATCH --mem=40G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=featurecounts
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Use featureCounts to create a matrix with per-gene read counts, from a directory of BAM files.
NOTE - by default, reads are assumed to be paired-end (--read_type paired), and these
featureCounts options are then used: -p, --countReadPairs, -B, -C.
Set '--read_type single' to run for single-end reads.
BAM files with names ending in '_map2trans.bam' (STAR's transcriptome-aligned BAMs) are skipped."
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=featureCounts
TOOL_NAME=featureCounts
VERSION_COMMAND="$TOOL_BINARY -v 2>&1"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# Container with subread (featureCounts) v. 2.1.1
container_url=oras://community.wave.seqera.io/library/subread:2.1.1--bae420bffb4edf16
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
strand=reverse
feature_type=exon                  # Same default as featureCounts itself
read_type=paired
count_multimap=true && multimap_opt="-M" # Count reads that mapped to multiple locations (-M option)
use_fraction=true && fraction_opt="--fraction"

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
      sbatch $0 -i results/star/bam --annot data/ref/my.gff -o results/featurecounts/counts.tsv
  - Single-end, unstranded reads, and pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i results/star/bam --annot data/ref/my.gtf -o results/featurecounts/counts.tsv \\
          --read_type single --strand unstranded --more_opts \"--minOverlap 10\"

REQUIRED OPTIONS:
  -i/--indir          <dir>   Dir with input BAM files
  -a/--annot          <file>  Input reference annotation (GFF/GTF) file
  -o/--outfile        <file>  Count matrix output file (its dir will be created if needed)

OTHER KEY OPTIONS:
  --strand            <str>   Strandedness: 'forward', 'reverse', or 'unstranded'   [default: $strand]
  --read_type         <str>   Read type: 'paired' or 'single'                       [default: $read_type]
  --feature_type      <str>   Feature type to count                                 [default: $feature_type]
                              (This should correspond to a value in the 3rd column in the GFF/GTF file)
  --gene_key          <str>   Key (identifier) for the gene ID                      [default: 'Name' for GFF, 'gene_id' for GTF]
  --no_multimap               Don't count multi-mapped reads                        [default: count them with featureCounts' -M option]
  --no_fraction               Don't use featureCounts' --fraction option            [default: $use_fraction]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the count matrix and its '.summary' file, '<outdir>/logs' will contain:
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
indir=
outfile=
annot=
gene_key=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --indir )      check_val "$1" "${2:-}"; shift; indir=$1 ;;
        -o | --outfile )    check_val "$1" "${2:-}"; shift; outfile=$1 ;;
        -a | --annot )      check_val "$1" "${2:-}"; shift; annot=$1 ;;
        --strand )          check_val "$1" "${2:-}"; shift; strand=$1 ;;
        --feature_type )    check_val "$1" "${2:-}"; shift; feature_type=$1 ;;
        --read_type )       check_val "$1" "${2:-}"; shift; read_type=$1 ;;
        --gene_key )        check_val "$1" "${2:-}"; shift; gene_key=$1 ;;
        --no_multimap )     count_multimap=false && multimap_opt= ;;
        --no_fraction )     use_fraction=false && fraction_opt= ;;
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
[[ -z "$indir" ]] && die "No input dir specified, do so with -i/--indir" "$all_opts"
[[ -z "$annot" ]] && die "No annotation file specified, do so with -a/--annot" "$all_opts"
[[ -z "$outfile" ]] && die "No output file specified, do so with -o/--outfile" "$all_opts"
[[ ! -d "$indir" ]] && die "Input dir $indir does not exist"
[[ ! -f "$annot" ]] && die "Annotation file $annot does not exist"

# Find the input BAM files, skipping STAR's transcriptome-aligned BAMs
declare -a bams
for bam in "$indir"/*.bam; do
    [[ -f "$bam" && "$bam" != *_map2trans.bam ]] && bams+=("$bam")
done
[[ ${#bams[@]} -eq 0 ]] && die "No BAM files found in $indir"
bam_args=$(printf '%q ' "${bams[@]}")   # Shell-quoted, for use with 'eval' below

# RNA-seq library strandedness
if [[ $strand == "reverse" ]]; then
    strand_opt="-s 2"
elif [[ $strand == "forward" ]]; then
    strand_opt="-s 1"
elif [[ $strand == "unstranded" ]]; then
    strand_opt=
else
    die "RNAseq library strandedness ('--strand') is $strand but should be one of 'forward', 'reverse', or 'unstranded'"
fi

# Read type and featureCounts options
if [[ $read_type == "paired" ]]; then
    paired_opts="-p --countReadPairs -B -C"
elif [[ $read_type == "single" ]]; then
    paired_opts=
else
    die "Read type ('--read_type') is $read_type but should be 'paired' or 'single'"
fi

if [[ "$use_fraction" == true && "$count_multimap" == false ]]; then
    die "--fraction was requested while multi-mapping reads are disabled (--no_multimap). --fraction only applies when counting multi-mapped reads (-M)."
fi

# Annotation format
if [[ -z "$gene_key" ]]; then
    if [[ "$annot" =~ \.gff3?(\.gz)?$ ]]; then
        log_time "Annotation format is GFF, setting aggregation ID to 'Name'"
        gene_key="Name"
    elif [[ "$annot" =~ \.gtf(\.gz)?$ ]]; then
        log_time "Annotation format is GTF, setting aggregation ID to 'gene_id'"
        gene_key="gene_id"
    else
        die "Unknown annotation file format: the file should have the extension .gff, .gff3 or .gtf"
    fi
fi

# Define outputs based on script parameters
# NOTE: The output file's dir may be the working dir, so rather than checking the whole dir
#       for results of a previous run, just check for the output file itself.
#       LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
outdir=$(dirname "$outfile")
[[ -e "$outfile" ]] && log_time "WARNING: output file $outfile already exists and will be overwritten"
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
echo "Input dir with BAM files:                 $indir"
echo "Number of BAM files:                      ${#bams[@]}"
echo "Annotation file:                          $annot"
echo "Output file:                              $outfile"
echo "Library strandedness:                     $strand"
echo "Read type:                                $read_type"
echo "Feature type in GFF/GTF:                  $feature_type"
echo "Gene ID key in GFF/GTF:                   $gene_key"
echo "Count multi-mapping reads?                $count_multimap"
echo "Use fractional multi-map assignment?      $use_fraction"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input BAM file(s):"
ls -lh "${bams[@]}"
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
    $strand_opt \
    $multimap_opt \
    $fraction_opt \
    -t "$feature_type" \
    -g "$gene_key" \
    -a "$annot" \
    -o "$outfile" \
    -T "$threads" \
    $paired_opts \
    $more_opts \
    $bam_args

# Options used:
#? -s 2             => Reverse-stranded library like TruSeq
#? -p               => Count fragments for paired-end reads
#? --countReadPairs => Count fragments, not reads (paired-end)
#? -B               => Require both members of a read pair to be aligned (paired-end)
#? -C               => Don't count pairs with discordant mates (paired-end)
#? -M               => Include multi-mapping reads
#? --fraction       => Assign fractional counts to multi-mapping reads (1 / nr of mapping locations)

# Other possible options:
#? -O               => Assign reads that overlap multiple features
#? --minOverlap     => Min nr of overlapping bases required for read assignment (default: 1)

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
