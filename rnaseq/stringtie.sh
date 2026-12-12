#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=3:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=stringtie
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Assemble transcripts from an RNA-seq BAM file with StringTie,
or merge per-sample StringTie assemblies into one set (--merge)"
SCRIPT_VERSION="2026-12-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=stringtie
TOOL_NAME=StringTie
TOOL_DOCS=https://ccb.jhu.edu/software/stringtie/index.shtml?t=manual
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/stringtie:3.0.3--ae06d80c9a6fe5fa
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Defaults - tool parameters
strand=                     # Empty = unstranded; 'rf' or 'fr' for stranded libraries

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
  - Assemble one sample (loop over samples with the same output dir):
      sbatch $0 -i results/star/bam/S01.bam -o results/stringtie
  - Merge the per-sample assemblies:
      ls results/stringtie/*.gtf > gtfs.txt
      sbatch $0 --merge gtfs.txt -o results/stringtie/merged --prefix stringtie_merged
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i results/star/bam/S01.bam -o results/stringtie --more_opts \"-f 0.05\"

REQUIRED OPTIONS:
  -o/--outdir         <dir>   Output dir (will be created if needed)
  To specify the input, use one of the following options:
  -i/--infile         <file>  Input coordinate-sorted BAM file (assembly mode)
  --merge             <file>  File with the paths to per-sample GTF files,
                              one per line (merge mode)

OTHER KEY OPTIONS:
  --prefix            <str>   Basename for the output GTF                       [default: BAM basename, or 'stringtie_merged']
  --guide             <file>  Reference annotation (GTF/GFF3) to guide assembly [default: none]
  --strand            <str>   Library strandedness: 'rf' (e.g. dUTP/TruSeq      [default: unstranded]
                              stranded) or 'fr'. Assembly mode only.
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

NOTES:
  - In assembly mode, StringTie uses the XS tag to set the strand of spliced
    reads, so align with STAR's '--outSAMstrandField intronMotif' (as
    core-scripts/rnaseq/star.sh does) when the library is unstranded.
  - Without --guide, assemblies are independent of any existing annotation,
    which is what you want when using them to evaluate that annotation.

OUTPUT:
  <outdir>/<prefix>.gtf       - assembled (or merged) transcripts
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
merge_list=
outdir=
prefix=
guide=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --merge )           check_val "$1" "${2:-}"; shift; merge_list=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --guide )           check_val "$1" "${2:-}"; shift; guide=$1 ;;
        --strand )          check_val "$1" "${2:-}"; shift; strand=$1 ;;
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
[[ -z "$infile" && -z "$merge_list" ]] && die "No input specified, do so with -i/--infile or --merge" "$all_opts"
[[ -n "$infile" && -n "$merge_list" ]] && die "Use either -i/--infile or --merge, not both" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -n "$infile" && ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ -n "$merge_list" && ! -f "$merge_list" ]] && die "Input file $merge_list does not exist"
[[ -n "$guide" && ! -f "$guide" ]] && die "Guide annotation $guide does not exist"
[[ -n "$strand" && "$strand" != "rf" && "$strand" != "fr" ]] && die "--strand should be 'rf' or 'fr', not '$strand'"
[[ -n "$merge_list" && -n "$strand" ]] && die "--strand only applies in assembly mode"
if [[ -n "$merge_list" ]]; then
    while read -r gtf; do
        [[ -z "$gtf" ]] && continue
        [[ ! -f "$gtf" ]] && die "GTF file $gtf (listed in $merge_list) does not exist"
    done < "$merge_list"
fi

# Define outputs based on script parameters
if [[ -z "$prefix" ]]; then
    if [[ -n "$infile" ]]; then
        prefix=$(basename "$infile" .bam)
    else
        prefix=stringtie_merged
    fi
fi
outfile="$outdir"/"$prefix".gtf

# Optional arguments
guide_opt=
[[ -n "$guide" ]] && guide_opt="-G $(printf '%q' "$guide")"
strand_opt=
[[ -n "$strand" ]] && strand_opt="--$strand"

# NOTE: Samples are run separately with the same outdir, so in assembly mode the
#       check for previous results and the log dir are per sample
if [[ -n "$infile" ]]; then
    [[ -e "$outfile" ]] && log_time "WARNING: output file $outfile already exists and will be overwritten"
    LOG_DIR=$(realpath -m "$outdir")/logs/"$prefix"
else
    check_outdir "$outdir"
    LOG_DIR=$(realpath -m "$outdir")/logs
fi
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
[[ -n "$infile" ]] && echo "Input BAM file:                           $infile"
[[ -n "$merge_list" ]] && echo "List of GTF files to merge:               $merge_list"
echo "Output file:                              $outfile"
[[ -n "$guide" ]] && echo "Guide annotation:                         $guide"
[[ -n "$strand" ]] && echo "Library strandedness:                     $strand"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
if [[ -n "$infile" ]]; then
    ls -lh "$infile"
else
    echo "Number of GTF files to merge: $(grep -c . "$merge_list")"
fi
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
log_time "Running $TOOL_NAME..."
if [[ -n "$infile" ]]; then
    eval runstats "$TOOL_BINARY" \
        "$(printf '%q' "$infile")" \
        -o "$(printf '%q' "$outfile")" \
        -l "$(printf '%q' "$prefix")" \
        -p "$threads" \
        $guide_opt \
        $strand_opt \
        $more_opts
else
    eval runstats "$TOOL_BINARY" --merge \
        -o "$(printf '%q' "$outfile")" \
        -l "$(printf '%q' "$prefix")" \
        -p "$threads" \
        $guide_opt \
        $more_opts \
        "$(printf '%q' "$merge_list")"
fi

# Count genes and transcripts
log_time "Number of genes (loci) and transcripts in the output:"
awk -F'\t' '$3 == "transcript" {
        n_tx++
        if (match($9, /gene_id "[^"]+"/)) genes[substr($9, RSTART, RLENGTH)] = 1
    }
    END { print length(genes), "genes,", n_tx + 0, "transcripts" }' "$outfile"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the output file:"
ls -lh "$outfile"
final_reporting
