#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=sourmash_compare
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run Sourmash Compare to compute distances among genomes and plot a dendrogram
This script will:
  (1) Create sourmash signatures from FASTA files
  (2) Rename the signatures to get rid of the file extension, for plotting
  (3) Compare the signatures with 'sourmash compare'
  (4) Plot a dendrogram and distance/similarity matrix with 'sourmash plot'"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=sourmash
TOOL_NAME=Sourmash
TOOL_DOCS=https://sourmash.readthedocs.io
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container                  # Use a 'conda' env or a Singularity 'container'
container_url=oras://community.wave.seqera.io/library/sourmash:4.9.4--5e59162a43a0c315
container_dir="$HOME/containers"
container_path=
conda_path=/fs/ess/PAS0471/conda/sourmash_4.9.4

# Defaults - tool parameters
kmer_size=31
use_ani=false && ani_opt=           # By default, don't use ANI as the distance metric
strip_prefix=                       # Prefix to remove from the sample names
out_prefix="compare"                # Output filename prefix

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
      sbatch $0 -i results/assemblies -o results/sourmash_compare
  - Use ANI (Average Nucleotide Identity) as the similarity metric:
      sbatch $0 -i results/assemblies -o results/sourmash_compare --ani
  - Pass extra options to 'sourmash compare' (note the quoting):
      sbatch $0 -i results/assemblies -o results/sourmash_compare --more_opts \"--containment\"

REQUIRED OPTIONS:
  -i/--indir          <dir>   Input dir with FASTA files (searched recursively)
                              Recognized extensions: .fasta, .fa, .fna, and the
                              same with .gz for .fasta/.fa/.fna
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --ani                       Use ANI as the similarity metric                  [default: Jaccard similarity]
  --kmer_size         <int>   Kmer size                                         [default: $kmer_size]
  --strip_prefix      <str>   Remove this prefix from the sample names,         [default: none]
                              which are the file names minus the extension
  --more_opts         <str>   Quoted string with one or more additional options
                              for 'sourmash compare'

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
indir=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --indir )      check_val "$1" "${2:-}"; shift; indir=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --kmer_size )       check_val "$1" "${2:-}"; shift; kmer_size=$1 ;;
        --strip_prefix )    check_val "$1" "${2:-}"; shift; strip_prefix=$1 ;;
        --ani )             use_ani=true ;;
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
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -d "$indir" ]] && die "Input dir $indir does not exist"

# Create an array with the input FASTA files
mapfile -t fastas < <(find "$indir" \( -iname '*.fasta' -or -iname '*.fa' -or -iname '*.fna' \
    -or -iname '*.fasta.gz' -or -iname '*.fa.gz' -or -iname '*.fna.gz' \) | sort)
[[ ${#fastas[@]} -eq 0 ]] && die "No FASTA files found in $indir" "$all_opts"

# Define outputs and options based on script parameters
# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
[[ "$use_ani" == true ]] && ani_opt="--ani" && out_prefix=ani
sig_dir="$outdir"/signatures                # Signatures as created by 'sourmash sketch'
sig_renamed_dir="$outdir"/sig_renamed       # Signatures renamed to just the sample name
res_dir="$outdir"/output
signature_list="$outdir"/renamed_signatures.fofn
csv_out="$res_dir"/"$out_prefix".csv        # Distance/ANI matrix in CSV format
cmp_out="$res_dir"/"$out_prefix".cmp        # Distance/ANI matrix in Python format for 'sourmash plot'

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
echo "Dir with input FASTA files:               $indir"
echo "Number of FASTA files:                    ${#fastas[@]}"
echo "Output dir:                               $outdir"
echo "Output file prefix:                       $out_prefix"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Kmer size:                                $kmer_size"
echo "Use ANI as the similarity metric:         $use_ani"
[[ -n "$strip_prefix" ]] && echo "Prefix to remove from sample names:       $strip_prefix"
[[ -n $more_opts ]] && echo "Additional options for 'sourmash compare':  $more_opts"
log_time "Listing the input FASTA file(s):"
ls -lh "${fastas[@]}"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

mkdir -p "$sig_dir" "$sig_renamed_dir" "$res_dir"

# Create a signature for each FASTA file
# NOTE: this creates one signature per input file, named '<file name>.sig'
log_time "Creating sourmash signatures..."
runstats $TOOL_BINARY sketch dna \
    -p k="$kmer_size" \
    --outdir "$sig_dir" \
    "${fastas[@]}"

# Rename signatures so they have short names, i.e. the file name minus its extension(s)
# (and minus the prefix to strip, if any)
log_time "Renaming sourmash signatures..."
for sig in "$sig_dir"/*.sig; do
    sample=$(basename "$sig" .sig)
    sample=${sample%.gz}              # Remove '.gz' if present
    sample=${sample%.*}               # Remove the FASTA extension
    [[ -n "$strip_prefix" ]] && sample=${sample#"$strip_prefix"}
    runstats $TOOL_BINARY signature rename "$sig" "$sample" \
        -o "$sig_renamed_dir"/"$(basename "$sig")"
done
printf '%s\n' "$sig_renamed_dir"/*.sig > "$signature_list"

# Run sourmash compare
log_time "Running $TOOL_NAME compare..."
eval runstats "$TOOL_BINARY" compare \
    -k "$kmer_size" \
    -p "$threads" \
    $ani_opt \
    --from-file "$signature_list" \
    --csv "$csv_out" \
    $more_opts \
    -o "$cmp_out"

# Make plots - run separately for PNG and PDF output
log_time "Creating plots..."
runstats $TOOL_BINARY plot --labels --output-dir "$res_dir" "$cmp_out"
runstats $TOOL_BINARY plot --labels --pdf --output-dir "$res_dir" "$cmp_out"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$res_dir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $res_dir"
final_reporting
