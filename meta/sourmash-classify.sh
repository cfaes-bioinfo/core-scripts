#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=5
#SBATCH --mem=20G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=sourmash_classify
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Taxonomically classify the sequence contained in a FASTA file using 'sourmash tax'"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=sourmash
TOOL_NAME=Sourmash
TOOL_DOCS=https://sourmash.readthedocs.io/
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/sourmash:4.9.4--5e59162a43a0c315
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/conda/sourmash_4.9.4

# Constants - tool parameters etc
GTDB_DB=rs220
DB_FILENAME_PREFIX=gtdb-"$GTDB_DB"-k
URL_PREFIX="https://farm.cse.ucdavis.edu/~ctbrown/sourmash-db.new/gtdb"
K21_DB_URL="$URL_PREFIX"-"$GTDB_DB"/"$DB_FILENAME_PREFIX"21.dna.zip
K31_DB_URL="$URL_PREFIX"-"$GTDB_DB"/"$DB_FILENAME_PREFIX"31.dna.zip
K51_DB_URL="$URL_PREFIX"-"$GTDB_DB"/"$DB_FILENAME_PREFIX"51.dna.zip
TAX_CSV_FILENAME=gtdb-"$GTDB_DB".lineages.csv
TAX_CSV_URL="$URL_PREFIX"-"$GTDB_DB"/"$TAX_CSV_FILENAME"

# Defaults - tool parameters
kmer=31
threshold_bp=10000
db_dir=/fs/ess/PAS0471/refdata/sourmash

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
      sbatch $0 -i results/spades/my_asm.fna -o results/sourmash
  - Use a different kmer size:
      sbatch $0 -i results/spades/my_asm.fna -o results/sourmash --kmer 51

REQUIRED OPTIONS:
  -i/--infile         <file>  Input FASTA file
                              This is typically be a (meta)genome assembly and
                              can contain multiple contigs/entries.
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --kmer              <int>   Kmer size: 21, 31, or 51                          [default: $kmer]
  --threshold_bp      <int>   Min. contig size (smaller contigs are excluded)   [default: $threshold_bp]
  --db                <file>  Path to a .zip sourmash database                  [default: download GTDB database]
                              Current version of the automatically downloaded
                              GTDB database is: $GTDB_DB.
                              For DB info, see:
                              https://sourmash.readthedocs.io/en/latest/databases.html
  --db_dir            <dir>   Directory to download GTDB database to            [default: $db_dir]

OUTPUT:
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
outdir=
db=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --kmer )            check_val "$1" "${2:-}"; shift; kmer=$1 ;;
        --threshold_bp )    check_val "$1" "${2:-}"; shift; threshold_bp=$1 ;;
        --db )              check_val "$1" "${2:-}"; shift; db=$1 ;;
        --db_dir )          check_val "$1" "${2:-}"; shift; db_dir=$1 ;;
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
[[ ! "$kmer" =~ ^(21|31|51)$ ]] && die "Kmer size should be 21, 31, or 51, but is $kmer"
[[ -n "$db" && ! -f "$db" ]] && die "Database file $db does not exist"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR" "$db_dir"
sigfile="$outdir"/$(basename "$infile").sig # Sourmash signature file
file_id=$(basename "$infile" | sed -E 's/\.fn?as?t?a?//')
gather_csv="$outdir"/"$file_id"_gather.csv
[[ -z "$db" ]] && db="$db_dir"/"$DB_FILENAME_PREFIX""$kmer".zip
tax_csv="$db_dir"/"$TAX_CSV_FILENAME"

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
echo "Input file:                               $infile"
echo "File ID:                                  $file_id"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Kmer size:                                $kmer"
echo "Min. contig size (threshold_bp):          $threshold_bp"
echo "Taxonomic database file:                  $db"
echo "Taxonomy CSV file:                        $tax_csv"
log_time "Listing the input file(s):"
ls -lh "$infile"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Download the taxonomic database
if [[ ! -f "$db" ]]; then
    log_time "Downloading database for k=$kmer (see https://sourmash.readthedocs.io/en/latest/databases.html)"
    [[ "$kmer" = 21 ]] && runstats curl --insecure -JLsS -o "$db" "$K21_DB_URL"
    [[ "$kmer" = 31 ]] && runstats curl --insecure -JLsS -o "$db" "$K31_DB_URL"
    [[ "$kmer" = 51 ]] && runstats curl --insecure -JLsS -o "$db" "$K51_DB_URL"
    [[ ! -f "$db" ]] && die "Downloaded DB file does not exist/have expected name $db"
else
    log_time "Database file $db already exists, not downloading"
fi
if [[ ! -f "$tax_csv" ]]; then
    log_time "Downloading taxonomy CSV file to $tax_csv..."
    runstats curl --insecure -JLsS -o "$tax_csv" "$TAX_CSV_URL"
else
    log_time "Taxonomy CSV file $tax_csv already exists, not downloading"
fi

# Create a signature for the FASTA file
if [[ ! -f "$sigfile" ]]; then
    log_time "Create sourmash signature for query file... ($sigfile)"
    runstats $TOOL_BINARY sketch dna \
        -p abund,k="$kmer" \
        --output "$sigfile" \
        "$infile"
    #! Can use --singleton to generate signature for each sequence record separately
else
    log_time "Sourmash signature file for query already exists ($sigfile)"
fi

# Run sourmash gather
log_time "Running sourmash gather..."
runstats $TOOL_BINARY gather \
    --output "$gather_csv" \
    --threshold-bp "$threshold_bp" \
    "$sigfile" \
    "$db"

#? The command line option `--threshold-bp` sets the threshold below
#? which matches are no longer reported; by default, this is set to
#? 50kb. see the Appendix in Classifying Signatures [1] for details.

# Run sourmash tax
log_time "Running sourmash tax..."
runstats $TOOL_BINARY tax metagenome \
    --gather-csv "$gather_csv" \
    --taxonomy-csv "$tax_csv" \
    --use-abundances \
    --rank species \
    --output-format human \
    --output-format csv_summary \
    --output-format krona \
    --output-format lineage_summary \
    --output-format kreport \
    --output-dir "$outdir" \
    --output-base "$file_id"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
