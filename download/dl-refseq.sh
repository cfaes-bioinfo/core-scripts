#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=48:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=dl_refseq
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Download and concatenate the genomic or protein FASTA files of an NCBI RefSeq release library"
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=wget
TOOL_NAME="wget (RefSeq download)"
TOOL_DOCS=https://ftp.ncbi.nlm.nih.gov/refseq/release/
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
# NOTE: 'none' - this only needs wget, which is always available
env_type=none
container_url=
container_dir="$HOME/containers"
container_path=
conda_path=

# Constants - tool parameters
BASE_URL=ftp://ftp.ncbi.nlm.nih.gov/refseq/release
#? See also https://github.com/DerrickWood/kraken2/issues/115

# Defaults - tool parameters
molecule=genomic            # 'genomic' (nucleotide) or 'protein' (amino acid)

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
      sbatch $0 --lib fungi -o results/refseq
  - Download the proteins rather than the genomes:
      sbatch $0 --lib viral --molecule protein -o results/refseq_viral_prot

REQUIRED OPTIONS:
  --lib               <str>   RefSeq library: one of the dir names at
                              $BASE_URL
                              (e.g. 'fungi', 'plant', 'viral', 'bacteria')
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --molecule          <str>   'genomic' (nucleotide) or 'protein'               [default: $molecule]
  --more_opts         <str>   Quoted string with one or more additional options
                              for wget

OUTPUT:
  - '<outdir>/refseq_<lib>.fna.gz' (--molecule genomic) or
    '<outdir>/refseq_<lib>.faa.gz' (--molecule protein): all of the library's
    FASTA files for that molecule type, concatenated (still gzipped)
  - The separate downloaded '*genomic.fna.gz' / '*protein.faa.gz' files
  Alongside these, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of wget
    shell_env.txt   - The shell environment (credential-like values redacted)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  -h/--help                   Print this help message
  -v/--version                Print script and wget versions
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
refseq_lib=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --lib )             check_val "$1" "${2:-}"; shift; refseq_lib=$1 ;;
        --molecule )        check_val "$1" "${2:-}"; shift; molecule=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        -h | --help )       script_help; exit 0 ;;
        -v | --version)     version_only=true ;;
        * )                 die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
# Print version info and exit, if requested
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$refseq_lib" ]] && die "No RefSeq library specified, do so with --lib" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ "$molecule" != "genomic" && "$molecule" != "protein" ]] &&
    die "--molecule should be 'genomic' or 'protein' but is '$molecule'" "$all_opts"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# RefSeq names its release files '*.genomic.fna.gz' and '*.protein.faa.gz',
# so the molecule type sets both the file glob and the output extension
if [[ "$molecule" == "protein" ]]; then
    file_glob="*protein.faa.gz"
    outfile="$outdir"/refseq_"$refseq_lib".faa.gz
else
    file_glob="*genomic.fna.gz"
    outfile="$outdir"/refseq_"$refseq_lib".fna.gz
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
echo "RefSeq library:                           $refseq_lib"
echo "Molecule type:                            $molecule"
echo "Output dir:                               $outdir"
echo "Output file:                              $outfile"
[[ -n $more_opts ]] && echo "Additional options for wget:              $more_opts"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
load_env

# NOTE: the URL is quoted so that wget, not the shell, expands the FTP wildcard
log_time "Starting the download..."
eval runstats "$TOOL_BINARY" \
    "'$BASE_URL/$refseq_lib/$file_glob'" \
    -P "$outdir" \
    $more_opts

# Concatenated gzip files form a valid gzip file, so no need to unzip first
log_time "Concatenating the FASTA files..."
cat "$outdir"/$file_glob > "$outfile"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the main output file:"
ls -lh "$outfile"
final_reporting
