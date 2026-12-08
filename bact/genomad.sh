#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=24:00:00
#SBATCH --cpus-per-task=40
#SBATCH --mem=160G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=genomad
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run geNomad's 'end-to-end' pipeline to identify virus and plasmid
sequences in a nucleotide FASTA of contigs. Reports a per-contig score, a count
of virus or plasmid hallmark genes and a taxonomic assignment, and writes the
virus and plasmid contigs to their own FASTA files.

geNomad's virus marker set is weighted towards DNA viruses, so for RNA viruses
it is best used alongside a protein search."
SCRIPT_VERSION="2026-11-30"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=genomad
TOOL_NAME=geNomad
TOOL_DOCS=https://portal.nersc.gov/genomad
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/genomad:1.13.0--86f8a0c15bb23feb
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
genomad_db=                 # geNomad database dir (from 'genomad download-database')
                            # A copy of the v1.9 DB is at /fs/ess/PAS0471/refdata/genomad/v1.9/genomad_db
preset=                     # '' (geNomad's own defaults) / 'conservative' / 'relaxed'
splits=0                    # MMseqs2 search splits; raise to cut peak memory
cleanup=true                # Delete geNomad's intermediate files when done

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
  - Basic usage:
      sbatch $0 -i results/contigs.fa -o results/genomad --genomad_db data/ref/genomad/genomad_db
  - Split the MMseqs2 search into 8 chunks, to cut peak memory:
      sbatch $0 -i contigs.fa -o results/genomad --genomad_db \$db --splits 8
  - Use the conservative preset, for a more strongly supported virus set:
      sbatch $0 -i contigs.fa -o results/genomad --genomad_db \$db --preset conservative
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i contigs.fa -o results/genomad --genomad_db \$db --more_opts \"--min-score 0.8\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input nucleotide FASTA with contigs
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --genomad_db        <dir>   geNomad database dir, as downloaded by
                              'genomad download-database'
                              A copy of the v1.9 DB is at:
                              /fs/ess/PAS0471/refdata/genomad/v1.9/genomad_db

OTHER KEY OPTIONS:
  --preset            <str>   'conservative' (stricter post-classification      [default: geNomad's defaults]
                              filters) or 'relaxed' (no such filters).
                              NOTE: geNomad rejects either preset together
                              with --min-score and the other filter options,
                              so don't combine them via --more_opts.
  --splits            <int>   Split the MMseqs2 marker search into this many    [default: $splits]
                              chunks. Higher is slower but uses less memory;
                              raise it if the search runs out of memory.
  --no_cleanup                Keep geNomad's intermediate files                 [default: delete them]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/<id>_summary/      - The results to use:
      <id>_virus_summary.tsv      per-contig score, hallmark count, taxonomy
      <id>_virus.fna              virus contigs, nucleotide
      <id>_virus_proteins.faa     their proteins
      <id>_plasmid_summary.tsv    the same for plasmids
      <id>_plasmid.fna            plasmid contigs, nucleotide
      <id>_plasmid_proteins.faa   their proteins
  <outdir>/<id>_annotate/     - Per-gene marker annotation
  <outdir>/logs               - See the 'UTILITY OPTIONS' note below

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tool must
                              already be available in your PATH)
  --container_url     <str>   URL/URI to download a container from              [default: $container_url]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default: ${container_path:-none}]
  --conda_path        <dir>   Full path to a Conda environment to use           [default: ${conda_path:-none}]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions

DOCUMENTATION:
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
        --genomad_db )      check_val "$1" "${2:-}"; shift; genomad_db=$1 ;;
        --preset )          check_val "$1" "${2:-}"; shift; preset=$1 ;;
        --splits )          check_val "$1" "${2:-}"; shift; splits=$1 ;;
        --no_cleanup )      cleanup=false ;;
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
[[ -z "$genomad_db" ]] && die "No geNomad database specified, do so with --genomad_db" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -d "$genomad_db" ]] && die "geNomad database dir $genomad_db does not exist"

# The DB dir must really be a geNomad DB, not the dir it was downloaded into:
# 'download-database X' creates 'X/genomad_db', and passing X is an easy slip
[[ ! -f "$genomad_db"/genomad_db.dbtype ]] &&
    die "$genomad_db does not look like a geNomad database (no 'genomad_db.dbtype' in it).
     Note that 'genomad download-database DIR' puts the database in DIR/genomad_db."

# Validate the preset, since a typo would otherwise reach geNomad as an option
if [[ -n "$preset" ]]; then
    [[ "$preset" != "conservative" && "$preset" != "relaxed" ]] &&
        die "--preset should be 'conservative' or 'relaxed' but is '$preset'" "$all_opts"
fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Build the optional-argument strings
preset_arg=
[[ -n "$preset" ]] && preset_arg="--$preset"
cleanup_arg=
[[ "$cleanup" == true ]] && cleanup_arg="--cleanup"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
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
echo "Input FASTA:                              $infile"
echo "Output dir:                               $outdir"
echo "geNomad database:                         $genomad_db"
echo "Filtering preset:                         ${preset:-geNomad defaults}"
echo "MMseqs2 search splits:                    $splits"
echo "Delete intermediate files:                $cleanup"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:         $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile"
ls -lhd "$genomad_db"
log_time "Number of contigs in the input:"
grep -c "^>" "$infile" || true
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the tool
# NOTE: 'end-to-end' takes INPUT, OUTPUT and DATABASE as positional arguments,
#       in that order, after the options
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" end-to-end \
    --threads "$threads" \
    --splits "$splits" \
    $cleanup_arg \
    $preset_arg \
    $more_opts \
    "$(printf '%q' "$infile")" \
    "$(printf '%q' "$outdir")" \
    "$(printf '%q' "$genomad_db")"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
# Report the headline numbers, so the log alone shows whether anything was found
sample_id=$(basename "$infile" | sed -E 's/\.(fa|fna|fasta)(\.gz)?$//')
virus_summary="$outdir"/"$sample_id"_summary/"$sample_id"_virus_summary.tsv
if [[ -f "$virus_summary" ]]; then
    log_time "Virus contigs found (excluding the header line):"
    echo "  $(($(wc -l < "$virus_summary") - 1))"
fi

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
