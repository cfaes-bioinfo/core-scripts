#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=4:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=getorf
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Predict ORFs in a nucleotide FASTA with EMBOSS getorf, on both
strands, and additionally write the ORF coordinates as a GFF3. getorf encodes
the coordinates in its FASTA headers as '[start - end]', with start > end for a
reverse-strand ORF; this script parses those into proper GFF3 so that later
steps can intersect ORFs with other features on the contig."
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=getorf
TOOL_NAME="EMBOSS getorf"
TOOL_DOCS=https://emboss.sourceforge.net/apps/release/6.6/emboss/apps/getorf.html
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=conda              # 'conda' / 'container' / 'none'
container_url=
container_dir="$HOME/containers"
container_path=
conda_path=/fs/ess/PAS0471/jelmer/conda/emboss

# Defaults - tool parameters
minsize=240                 # Min ORF size in nucleotides (240 nt = 80 aa)
find_type=1                 # 1 = protein between STOPs; see getorf -help
table=1                     # Genetic code: 1 = standard
reverse=true                # Search both strands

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
      sbatch $0 -i results/derep/contigs.fa -o results/orfs
  - Longer minimum ORF, nucleotide output instead of protein:
      sbatch $0 -i contigs.fa -o results/orfs --minsize 300 --find 3

REQUIRED OPTIONS:
  -i/--infile         <file>  Input nucleotide FASTA
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --minsize           <int>   Minimum ORF size in NUCLEOTIDES                   [default: $minsize]
  --find              <int>   getorf '-find' mode                               [default: $find_type]
                              0 = translation between STOPs
                              1 = protein between STOPs
                              2 = nucleotides START to STOP
                              3 = nucleotides between STOPs
  --table             <int>   Genetic code table                                [default: $table]
  --forward_only              Only search the forward strand                    [default: both strands]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/<id>_orfs.faa      - the ORFs (protein, with the default --find 1)
  <outdir>/<id>_orfs.gff3     - ORF coordinates on the input contigs

  Alongside these, '<outdir>/logs' will contain:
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
        --minsize )         check_val "$1" "${2:-}"; shift; minsize=$1 ;;
        --find )            check_val "$1" "${2:-}"; shift; find_type=$1 ;;
        --table )           check_val "$1" "${2:-}"; shift; table=$1 ;;
        --forward_only )    reverse=false ;;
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
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

sample_id=$(basename "$infile" | sed -E 's/\.(fa|fna|fasta)(\.gz)?$//')
orf_out="$outdir"/"$sample_id"_orfs.faa
gff_out="$outdir"/"$sample_id"_orfs.gff3

reverse_arg="-reverse Y"
[[ "$reverse" == false ]] && reverse_arg="-reverse N"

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
echo "Input FASTA:                              $infile"
echo "Output ORF file:                          $orf_out"
echo "Output GFF3 file:                         $gff_out"
echo
echo "Min ORF size (nt):                        $minsize"
echo "getorf -find mode:                        $find_type"
echo "Genetic code table:                       $table"
echo "Search both strands:                      $reverse"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
# NOTE: getorf is single-threaded, so $threads is not passed to it
log_time "Running $TOOL_NAME..."
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
eval runstats "$TOOL_BINARY" \
    -sequence "$(printf '%q' "$infile")" \
    -outseq "$(printf '%q' "$orf_out")" \
    -minsize "$minsize" \
    -find "$find_type" \
    -table "$table" \
    $reverse_arg \
    $more_opts

# ------------------------------------------------------------------------------
# Turn getorf's header coordinates into GFF3
# ------------------------------------------------------------------------------
# getorf writes headers like:
#   >contig_1_3 [122 - 460] Some description
# where the numeric suffix on the name is the ORF index, and start > end means
# the ORF is on the reverse strand. GFF3 always wants start < end with the
# strand in its own column, so the two are swapped for reverse-strand ORFs.
log_time "Writing the ORF GFF3..."
{
    echo "##gff-version 3"
    grep '^>' "$orf_out" |
        sed 's/^>//' |
        awk -v OFS='\t' '
            match($0, /\[[0-9]+ - [0-9]+\]/) {
                coords = substr($0, RSTART + 1, RLENGTH - 2)
                split(coords, c, " - ")
                start = c[1] + 0; end = c[2] + 0
                orf_id = $1
                # Strip the trailing "_<n>" that getorf appends, to recover the
                # contig name the ORF sits on
                contig = orf_id
                sub(/_[0-9]+$/, "", contig)
                if (start <= end) { strand = "+" } else { strand = "-"; t = start; start = end; end = t }
                print contig, "getorf", "ORF", start, end, ".", strand, ".", "ID=" orf_id
            }
        '
} > "$gff_out"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Number of ORFs predicted: $(grep -c '^>' "$orf_out" || true)"
log_time "Lines in the GFF3 (excluding the header): $(grep -vc '^#' "$gff_out" || true)"

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
