#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --cpus-per-task=10
#SBATCH --mem=170G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=qiime-classify
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Classify ASV sequences with Qiime2's feature-classifier classify-sklearn,
optionally training the classifier first from a reference FASTA and taxonomy file.
NOTE: a pre-trained classifier ('--classifier') must have been trained with the same
QIIME 2 release as the one used here, because the scikit-learn version has to match."
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=qiime
TOOL_NAME=Qiime
TOOL_DOCS=https://docs.qiime2.org/
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container                  # 'conda' / 'container' / 'none'
container_url=docker://quay.io/qiime2/amplicon:2026.1
container_dir="$HOME/containers"
container_path=
conda_path=/fs/ess/PAS0471/jelmer/conda/qiime2-amplicon-2024.10   # Only used with '--env_type conda'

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
  - Include the training of the classifier:
      sbatch $0 --query_fasta ASVs.fa --ref_fasta REF.fa --ref_tax TAX.tsv -o results/qiime --prefix eukaryome
  - With a pre-trained classifier:
      sbatch $0 --query_fasta ASVs.fa --classifier classifier.qza -o results/qiime --prefix eukaryome

REQUIRED OPTIONS:
  --query_fasta       <file>  Input query (ASV) FASTA file
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --prefix            <str>   Output file prefix

REQUIRED MUTUALLY EXCLUSIVE OPTIONS:
  Either use a pre-trained classifier:
  --classifier        <file>  Pre-trained classifier (.qza)
  Or train a classifier with:
  --ref_fasta         <file>  Input reference FASTA file
  --ref_tax           <file>  Input reference TSV taxonomy file

OTHER KEY OPTIONS:
  --more_opts         <str>   Quoted string with one or more additional options
                              for the 'feature-classifier classify-sklearn' command

OUTPUT:
  <outdir>/<prefix>_taxonomy.tsv   - The taxonomic assignments
  <outdir>/<prefix>_taxonomy.qza   - The same, as a Qiime2 artifact
  <outdir>/<prefix>_classifier.qza - The trained classifier (when not provided)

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
  --container_url     <str>   URL/URI to download a container from              [default (if any): $container_url]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default (if any): $container_path]
  --conda_path        <dir>   Full path to a Conda environment to use           [default (if any): $conda_path]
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
query_fasta=
ref_fasta=
ref_tax=
classifier=
prefix=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --query_fasta )     check_val "$1" "${2:-}"; shift; query_fasta=$1 ;;
        --ref_fasta )       check_val "$1" "${2:-}"; shift; ref_fasta=$1 ;;
        --ref_tax )         check_val "$1" "${2:-}"; shift; ref_tax=$1 ;;
        --classifier )      check_val "$1" "${2:-}"; shift; classifier=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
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
[[ -z "$query_fasta" ]] && die "No input query FASTA file specified, do so with --query_fasta" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$prefix" ]] && die "No output file prefix specified, do so with --prefix" "$all_opts"
[[ ! -f "$query_fasta" ]] && die "Input query FASTA file $query_fasta does not exist"

if [[ -n "$classifier" ]]; then
    [[ -n "$ref_fasta" || -n "$ref_tax" ]] && die "If a classifier is provided, don't specify --ref_fasta or --ref_tax" "$all_opts"
    [[ ! -f "$classifier" ]] && die "Input classifier file $classifier does not exist"
else
    [[ -z "$ref_fasta" && -z "$ref_tax" ]] && die "No classifier, input reference FASTA, or taxonomy file specified" "$all_opts"
    [[ -z "$ref_fasta" ]] && die "Reference taxonomy but no reference FASTA specified, do so with --ref_fasta" "$all_opts"
    [[ -z "$ref_tax" ]] && die "Reference FASTA but no reference taxonomy specified, do so with --ref_tax" "$all_opts"
    [[ ! -f "$ref_fasta" ]] && die "Input reference FASTA file $ref_fasta does not exist"
    [[ ! -f "$ref_tax" ]] && die "Input reference taxonomy file $ref_tax does not exist"
fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
query_qza="$outdir"/"$prefix"_query-seq.qza
tax_qza="$outdir"/"$prefix"_taxonomy.qza
tax_tsv="$outdir"/"$prefix"_taxonomy.tsv
tax_export_dir="$outdir"/"$prefix"_taxonomy_export
classifier_qza=$classifier
[[ -z "$classifier" ]] && classifier_qza="$outdir"/"$prefix"_classifier.qza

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
echo "Input query FASTA file:                   $query_fasta"
[[ -n "$ref_fasta" ]] && echo "Input reference FASTA file:               $ref_fasta"
[[ -n "$ref_tax" ]] && echo "Input reference taxonomy file:            $ref_tax"
[[ -n "$classifier" ]] && echo "Pre-trained classifier:                   $classifier"
echo "Output dir:                               $outdir"
echo "Output prefix:                            $prefix"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$query_fasta"
[[ -n "$ref_fasta" ]] && ls -lh "$ref_fasta"
[[ -n "$ref_tax" ]] && ls -lh "$ref_tax"
[[ -n "$classifier" ]] && ls -lh "$classifier"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Import the ASV sequences
log_time "Importing the ASV sequences..."
eval runstats "$TOOL_BINARY" tools import \
    --type "'FeatureData[Sequence]'" \
    --input-path "$(printf '%q' "$query_fasta")" \
    --output-path "$(printf '%q' "$query_qza")"

if [[ -z "$classifier" ]]; then
    # Import the reference taxonomy
    log_time "Importing the reference taxonomy..."
    eval runstats "$TOOL_BINARY" tools import \
        --type "'FeatureData[Taxonomy]'" \
        --input-path "$(printf '%q' "$ref_tax")" \
        --output-path "$(printf '%q' "$outdir"/"$prefix"_ref-tax.qza)"

    # Import the reference sequences
    log_time "Importing the reference sequences..."
    eval runstats "$TOOL_BINARY" tools import \
        --type "'FeatureData[Sequence]'" \
        --input-path "$(printf '%q' "$ref_fasta")" \
        --output-path "$(printf '%q' "$outdir"/"$prefix"_ref-seq.qza)"

    # Train the classifier
    log_time "Training the classifier..."
    eval runstats "$TOOL_BINARY" feature-classifier fit-classifier-naive-bayes \
        --i-reference-reads "$(printf '%q' "$outdir"/"$prefix"_ref-seq.qza)" \
        --i-reference-taxonomy "$(printf '%q' "$outdir"/"$prefix"_ref-tax.qza)" \
        --o-classifier "$(printf '%q' "$classifier_qza")"
else
    log_time "Classifier provided, skipping training..."
fi

# Run the classifier
log_time "Running the classifier..."
eval runstats "$TOOL_BINARY" feature-classifier classify-sklearn \
    --i-classifier "$(printf '%q' "$classifier_qza")" \
    --i-reads "$(printf '%q' "$query_qza")" \
    --o-classification "$(printf '%q' "$tax_qza")" \
    --p-n-jobs "$threads" \
    $more_opts

# Export the classification results to a TSV file
# (Qiime always names this file 'taxonomy.tsv', so we export to a temp dir and rename)
log_time "Exporting the classification results to a TSV file..."
eval runstats "$TOOL_BINARY" tools export \
    --input-path "$(printf '%q' "$tax_qza")" \
    --output-path "$(printf '%q' "$tax_export_dir")"
mv -f "$tax_export_dir"/taxonomy.tsv "$tax_tsv"
rmdir "$tax_export_dir"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
