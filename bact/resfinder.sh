#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=resfinder
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run ResFinder to detect AMR genes and point mutations in a bacterial genome assembly"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=run_resfinder.py
TOOL_NAME=ResFinder
TOOL_DOCS=https://bitbucket.org/genomicepidemiology/resfinder
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container                  # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/resfinder:4.7.2--93977212deab6a11
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
get_db=true                         # Download the databases
point_mut=true                      # Include point mutations
acquired=true                       # Include acquired genes
min_cov=0.90                        # Coverage threshold for BLAST hits
min_id=0.90                         # Identity threshold for BLAST hits
db_dir=                             # Default: <outdir>/dbs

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
      sbatch $0 -i assemblies/sample15.fna -o results/resfinder/sample15 --species salmonella
  - Loop over assemblies -- make sure to use a separate output dir for each:
    NOTE: for some reason it may be necessary to 'sleep' in between, or ResFinder will crash!
      for asm in results/assemblies/*fna; do
          outdir=results/resfinder/\$(basename \"\$asm\" .fna)
          sbatch core-scripts/bact/resfinder.sh -i \"\$asm\" -o \"\$outdir\" --species salmonella
          sleep 10s
      done

REQUIRED OPTIONS:
  -i/--infile         <file>  Input genome assembly FASTA file
  -o/--outdir         <dir>   Output dir (use a separate dir per assembly)
  --species           <str>   Species name -- see ResFinder docs for possible values

OTHER KEY OPTIONS:
  --no_point_mut              Skip point-mutation-based resistance              [default: include]
  --no_acquired               Skip acquired genes                               [default: include]
  --min_cov           <num>   Coverage threshold                                [default: $min_cov]
  --min_id            <num>   Identity threshold                                [default: $min_id]
  --db_dir            <dir>   Dir with/for the ResFinder and PointFinder DBs    [default: <outdir>/dbs]
  --dont_get_db               Don't download the ResFinder DBs                  [default: download]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

TOOL DOCUMENTATION: $TOOL_DOCS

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
species=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile | --assembly ) check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --species )         check_val "$1" "${2:-}"; shift; species=$1 ;;
        --dont_get_db )     get_db=false ;;
        --db_dir )          check_val "$1" "${2:-}"; shift; db_dir=$1 ;;
        --no_point_mut )    point_mut=false ;;
        --no_acquired | --no_aqcuired ) acquired=false ;;
        --min_cov )         check_val "$1" "${2:-}"; shift; min_cov=$1 ;;
        --min_id )          check_val "$1" "${2:-}"; shift; min_id=$1 ;;
        --more_opts | --opts ) check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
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
[[ -z "$species" ]] && die "No species specified, do so with --species" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ -n "$db_dir" && "$get_db" == false && ! -d "$db_dir" ]] && die "DB dir $db_dir does not exist"
[[ "$get_db" == false && -z "$db_dir" ]] &&
    die "You have to specify a DB dir with --db_dir when using --dont_get_db" "$all_opts"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Make paths absolute, since the script moves around (into the DB and output dirs)
infile=$(realpath "$infile")
outdir=$(realpath "$outdir")
[[ -z "$db_dir" ]] && db_dir="$outdir"/dbs
db_dir=$(realpath -m "$db_dir")
mkdir -p "$db_dir"

# Build the tool arguments
point_opt= && [[ "$point_mut" == true ]] && point_opt="--point"
acquired_opt= && [[ "$acquired" == true ]] && acquired_opt="--acquired"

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
echo "Input genome assembly FASTA file:         $infile"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Database dir:                             $db_dir"
echo "Download the databases:                   $get_db"
echo "Species:                                  $species"
echo "Include point mutations:                  $point_mut"
echo "Include acquired genes:                   $acquired"
echo "Min. coverage threshold:                  $min_cov"
echo "Min. identity threshold:                  $min_id"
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

# Download/update the databases
# NOTE: INSTALL.py needs 'kma_index', which is only available inside the
#       container, so it is run with the container prefix
if [[ "$get_db" == true ]]; then
    log_time "Downloading the ResFinder database into $db_dir/resfinder_db ..."
    cd "$db_dir" || die "Can't move to DB dir $db_dir"
    rm -rf resfinder_db

    git clone https://bitbucket.org/genomicepidemiology/resfinder_db
    cd resfinder_db || die "Can't move to resfinder_db"
    ${CONTAINER_PREFIX:-} python3 INSTALL.py

    if [[ "$point_mut" == true ]]; then
        log_time "Downloading the PointFinder database into $db_dir/pointfinder_db ..."
        cd "$db_dir" || die "Can't move to DB dir $db_dir"
        rm -rf pointfinder_db

        git clone https://bitbucket.org/genomicepidemiology/pointfinder_db
        cd pointfinder_db || die "Can't move to pointfinder_db"
        ${CONTAINER_PREFIX:-} python3 INSTALL.py
    fi
fi

# Move into the output dir
log_time "Moving into the output dir $outdir..."
cd "$outdir" || die "Can't move to output dir $outdir"

# Run the tool
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    --inputfasta "$(printf '%q' "$infile")" \
    --outputPath "$(printf '%q' "$outdir")" \
    --species "$(printf '%q' "$species")" \
    --min_cov "$min_cov" \
    --threshold "$min_id" \
    --db_path_res "$(printf '%q' "$db_dir")"/resfinder_db \
    --db_path_point "$(printf '%q' "$db_dir")"/pointfinder_db \
    $acquired_opt \
    $point_opt \
    $more_opts

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$outdir"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
