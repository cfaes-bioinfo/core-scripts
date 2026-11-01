#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=30:00:00
#SBATCH --mem=100G
#SBATCH --cpus-per-task=1
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=kraken_build
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Build a custom Kraken database
  Note: Standard Kraken databases can be downloaded from https://benlangmead.github.io/aws-indexes"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=kraken2-build
TOOL_NAME=Kraken-build
TOOL_DOCS=https://github.com/DerrickWood/kraken2/blob/master/docs/MANUAL.markdown
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/kraken2:2.17.2--30af40137eed4f5f
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/conda/kraken_2.1.6

# Defaults - tool parameters
libs=false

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
  - Build a DB with custom genomes:
      sbatch $0 -o refdata/kraken/my_db --genome_dir refdata/kraken/my_db/genomes
  - Build a DB with standard reference libraries:
      sbatch $0 -o refdata/kraken/my_db --libs 'archaea,bacteria,viral'

REQUIRED OPTIONS:
  -o/--db_dir         <dir>   Dir for the Kraken DB

OTHER KEY OPTIONS:
  --libs              <str>   Comma-separated list of reference libraries       [default: none]
                              to include in the DB (see below for options)
                              Options: 'archaea', 'bacteria', 'viral', 'plasmid',
                              'human', 'fungi', 'plant', 'protozoa',
                              'UniVec', 'UniVec_Core', 'nr', 'nt'
                              See https://github.com/DerrickWood/kraken2/blob/master/docs/MANUAL.markdown#custom-databases
  --genome_fa         <file>  Custom genome FASTA file to be added to the db
                              (use this to add a single genome/file)
  --genome_dir        <dir>   Dir with custom genome FASTA files
                              (use this to add multiple genomes/files)
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the tool's own output, '<db_dir>/logs' will contain:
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
db_dir=
genome_fa=
genome_dir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o | --db_dir )     check_val "$1" "${2:-}"; shift; db_dir=$1 ;;
        --genome_fa )       check_val "$1" "${2:-}"; shift; genome_fa=$1 ;;
        --genome_dir )      check_val "$1" "${2:-}"; shift; genome_dir=$1 ;;
        --libs )            check_val "$1" "${2:-}"; shift; libs=$1 ;;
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
[[ -z "$db_dir" ]] && die "No db dir specified, do so with -o/--db_dir" "$all_opts"
[[ -n "$genome_fa" && ! -f "$genome_fa" ]] && die "Genome FASTA file $genome_fa does not exist"
[[ -n "$genome_dir" && ! -d "$genome_dir" ]] && die "Genome dir $genome_dir does not exist"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$db_dir")/logs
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
echo "Output database dir:                      $db_dir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $genome_fa ]] && echo "Genome to be added to DB:                 $genome_fa"
[[ -n $genome_dir ]] && echo "Dir with genomes to be added to DB:       $genome_dir"
[[ $libs != false ]] && echo "Libraries to download:                    $libs"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
if [[ -n $genome_fa ]]; then
    log_time "Listing the input genome:"
    ls -lh "$genome_fa"
fi
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Download NCBI taxonomy
if [[ ! -d "$db_dir"/taxonomy ]]; then
    log_time "Downloading taxonomy..."
    runstats $TOOL_BINARY --download-taxonomy --db "$db_dir" --threads "$threads"
else
    log_time "Taxonomy dir already exists, not downloading again"
fi

# Download taxon-specific 'libraries'
if [[ "$libs" != "false" ]]; then

    IFS="," read -ra lib_array <<< "$libs"

    for lib in "${lib_array[@]}"; do
        if [[ ! -d "$db_dir"/library/"$lib" ]]; then
            log_time "Downloading library: $lib..."
            $TOOL_BINARY --download-library "$lib" --db "$db_dir" --threads "$threads"
        else
            log_time "Library dir for $lib already exists, not downloading again"
        fi
    done
fi

# Add custom genomes
if [[ -n "$genome_fa" ]]; then
    # If there is a single genome to be added
    log_time "Adding custom genome $genome_fa to Kraken library..."
    $TOOL_BINARY --add-to-library "$genome_fa" --db "$db_dir" --threads "$threads"
elif [[ -n "$genome_dir" ]]; then
    # If all genomes in a dir should be added
    shopt -s nullglob
    for genome_fa in "$genome_dir"/*.{fa,fasta,fna}; do
        log_time "Adding custom genome $genome_fa to Kraken library..."
        $TOOL_BINARY --add-to-library "$genome_fa" --db "$db_dir" --threads "$threads"
    done
else
    log_time "Not adding any custom genomes"
fi

# Build the database
log_time "Building the database..."
eval runstats $TOOL_BINARY \
    --build \
    --db "$(printf '%q' "$db_dir")" \
    --threads "$threads" \
    $more_opts

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the database dir:"
ls -lhd "$(realpath "$db_dir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the database dir $db_dir"
final_reporting
