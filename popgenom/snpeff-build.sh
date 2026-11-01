#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=2:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=snpeff-build
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Build a SnpEff database for a specific genome"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=snpEff
TOOL_NAME=snpEff
TOOL_DOCS=https://pcingola.github.io/SnpEff/snpeff
VERSION_COMMAND="$TOOL_BINARY -version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/snpeff:5.4.0c--4b6fa71b63342a1f
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/jelmer/conda/snpeff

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
      sbatch $0 --fna genome.fna --gtf genes.gtf \\
        --genome_id GCA_047496595.1 --species Species_name \\
        --config results/snpeff_db/snpEff.config

REQUIRED OPTIONS:
  --fna               <file>  Input genome assembly file in FASTA format
  --gtf               <file>  Input genome annotation file in GTF (v. 2.2) format
                                Don't use GFF3 files: if needed, first convert with
                                core-scripts/convert/gff2gtf_agat.sh
  --genome_id         <str>   Genome ID to use (use this ID again when running SnpEff)
  --species           <str>   Species name with underscore, e.g. 'Triticum_aestivum'
  --config            <file>  Path to a NEW SnpEff config file to create ('.config' extension)
                                Use a dedicated dir for this, as the database
                                files will be created in the same dir.
                                (Use this again when running SnpEff.)

OTHER KEY OPTIONS:
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the config file and the database in '<config dir>/data',
  '<config dir>/logs' will contain:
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
fna=
gtf=
genome_id=
species=
config=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --fna )             check_val "$1" "${2:-}"; shift; fna=$1 ;;
        --gtf )             check_val "$1" "${2:-}"; shift; gtf=$1 ;;
        --genome_id )       check_val "$1" "${2:-}"; shift; genome_id=$1 ;;
        --species )         check_val "$1" "${2:-}"; shift; species=$1 ;;
        --config )          check_val "$1" "${2:-}"; shift; config=$1 ;;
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
[[ -z "$fna" ]] && die "No input assembly file specified, do so with --fna" "$all_opts"
[[ -z "$gtf" ]] && die "No input GTF file specified, do so with --gtf" "$all_opts"
[[ -z "$species" ]] && die "No species name specified, do so with --species" "$all_opts"
[[ -z "$config" ]] && die "No config file specified, do so with --config" "$all_opts"
[[ -z "$genome_id" ]] && die "No genome ID specified, do so with --genome_id" "$all_opts"
[[ ! -f "$fna" ]] && die "Input assembly file $fna does not exist"
[[ ! -f "$gtf" ]] && die "Input GTF file $gtf does not exist"

# Define outputs based on script parameters
# NOTE: SnpEff resolves 'data.dir = ./data/' relative to the config file
outdir=$(dirname "$config")
data_dir="$outdir"/data/"$genome_id"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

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
echo "Input genome FASTA file:                  $fna"
echo "Input genome GTF file:                    $gtf"
echo "Genome ID:                                $genome_id"
echo "Species:                                  $species"
echo "Output config file:                       $config"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$fna" "$gtf"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# Give Java ~80% of the memory requested from Slurm (SnpEff's default is much lower)
if [[ -n "${SLURM_MEM_PER_NODE:-}" ]]; then
    java_mem_gb=$(( SLURM_MEM_PER_NODE / 1024 * 8 / 10 ))
else
    java_mem_gb=4
fi
echo "Java max. heap size (-Xmx):               ${java_mem_gb}g"

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Copy the genome assembly and annotation into the SnpEff data dir
log_time "Copying genome assembly and annotation to the SnpEff data dir..."
mkdir -p "$data_dir"
cp -v "$fna" "$data_dir"/sequences.fa
cp -v "$gtf" "$data_dir"/genes.gtf

# Create the SnpEff config file
log_time "Creating SnpEff config file..."
echo -e "\ndata.dir = ./data/" > "$config"
echo -e "\n# $species genome, version $genome_id" >> "$config"
echo -e "${genome_id}.genome : $species\n" >> "$config"
log_time "Printing the contents of the SnpEff config file:"
cat -n "$config"

# Run SnpEff build
# NOTE: Protein checks seem to usually fail, so skip them.
#       See also https://pcingola.github.io/SnpEff/snpeff/build_db
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" -Xmx"${java_mem_gb}"g build \
    -gtf22 \
    -verbose \
    -noCheckCds \
    -noCheckProtein \
    -nodownload \
    -config "$config" \
    $more_opts \
    "$genome_id"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
