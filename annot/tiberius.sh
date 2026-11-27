#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --clusters=ascend
#SBATCH --time=48:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=32G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=tiberius
#SBATCH --output=slurm-%x-%j.out

# NOTE: This runs on OSC Ascend, not Pitzer: the Tiberius 2.0.7 container needs
#       GPUs with compute capability >= 8.0 (Ascend has A100s), and Pitzer only
#       has V100s (7.0), on which every Tiberius job fails with
#       CUDA_ERROR_NO_BINARY_FOR_GPU. The whole job has to run on Ascend, because
#       Nextflow only tracks Slurm jobs on the cluster it runs on.

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Annotate protein-coding genes with the Tiberius evidence pipeline (deep-learning gene prediction combined with protein evidence)"
SCRIPT_VERSION="2026-11-27"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=tiberius.py
TOOL_NAME="Tiberius evidence pipeline"
TOOL_DOCS=https://github.com/Gaius-Augustus/Tiberius
VERSION_COMMAND="python3 -m pip show tiberius"

# Defaults - generic
# NOTE: The evidence pipeline is a Nextflow workflow whose launcher ('tiberius.py')
#       runs on the host and needs a clone of the repo, so this script uses a
#       Conda env rather than a container. The pipeline's processes run in the
#       Tiberius Singularity image, which Nextflow pulls.
#       Installation:
#         git clone https://github.com/Gaius-Augustus/Tiberius tiberius_2.0.7-repo
#         git -C tiberius_2.0.7-repo checkout v2.0.7
#         micromamba create -p tiberius_2.0.7 -c conda-forge -c bioconda python=3.12 nextflow openjdk
#         micromamba run -p tiberius_2.0.7 pip install ./tiberius_2.0.7-repo
env_type=conda
conda_path=/fs/ess/PAS0471/conda/tiberius_2.0.7
container_dir=                                       # Set from --work_dir below (Nextflow's image cache)

# Defaults - tool parameters
tiberius_repo=/fs/ess/PAS0471/conda/tiberius_2.0.7-repo
nf_config=                                           # Default: tiberius.config next to this script
osc_account=PAS0471
[[ -n "${SLURM_JOB_ACCOUNT:-}" ]] && osc_account=$(echo "$SLURM_JOB_ACCOUNT" | tr "[:lower:]" "[:upper:]")
work_dir=/fs/scratch/"$osc_account"/$USER/tiberius
weights_dir=/fs/scratch/"$osc_account"/$USER/tiberius-model-weights
resume=true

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

NOTES:
  - Runs the Tiberius Nextflow evidence pipeline: proteins are aligned with
    miniprot and turned into gene structures, Tiberius predicts genes on genome
    chunks on GPUs, and the two sets are merged. RNA-seq evidence is optional.
  - Needs GPUs with compute capability >= 8.0 (A100 or newer), so at OSC, this
    runs on Ascend rather than Pitzer.
  - The protein evidence, OrthoDB partitions and Tiberius model are set in the
    params file. See tiberius-params.yml next to this script for an example.
  - When the protein set exceeds 1M sequences (e.g. with an OrthoDB partition),
    the pipeline keeps only the 13 best-matching species, using the FASTA header
    up to the first '_' as the species ID. Give your own proteins a species
    prefix, or they may be dropped without an error.
  - The script sets Nextflow's Singularity cache dir to --work_dir, exports
    TIBERIUS_WEIGHTS_DIR (the Nextflow config mounts it over the container's
    read-only model weights dir), and resumes by default.

USAGE / EXAMPLE COMMANDS:
  - Basic usage:
      sbatch $0 -i data/assembly.fasta -p tiberius-params.yml -o results/tiberius
  - Don't resume a previous run:
      sbatch $0 -i data/assembly.fasta -p tiberius-params.yml -o results/tiberius --no_resume
  - Pass extra arguments to Nextflow (note the quoting):
      sbatch $0 -i ... -p ... -o ... --more_opts \"-dump-hashes\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input assembly nucleotide FASTA (need not be masked)
  -p/--params_yaml    <file>  Pipeline params file
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --nf_config         <file>  Nextflow config for this cluster                  [default: tiberius.config next to this script]
  --tiberius_repo     <dir>   Local clone of the Tiberius repo                  [default: $tiberius_repo]
  --work_dir          <dir>   Nextflow work dir (use scratch)                   [default: $work_dir]
  --weights_dir       <dir>   Writable dir to cache Tiberius model weights in   [default: $weights_dir]
  --no_resume                 Start from scratch rather than resuming           [default: resume]
  --more_opts         <str>   Quoted string with extra arguments for Nextflow

OUTPUT:
  <outdir>/tiberius.gff3      - Final merged gene set
  <outdir>/                   - Also holds the hint files, the evidence-only
                                'training.gff', and Nextflow's reports
  Alongside those, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --conda_path        <dir>   Full path to a Conda environment to use           [default: ${conda_path:-none}]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions

TOOL DOCUMENTATION: $TOOL_DOCS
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
params_yaml=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -p | --params_yaml ) check_val "$1" "${2:-}"; shift; params_yaml=$1 ;;
        --nf_config )       check_val "$1" "${2:-}"; shift; nf_config=$1 ;;
        --tiberius_repo )   check_val "$1" "${2:-}"; shift; tiberius_repo=$1 ;;
        --work_dir )        check_val "$1" "${2:-}"; shift; work_dir=$1 ;;
        --weights_dir )     check_val "$1" "${2:-}"; shift; weights_dir=$1 ;;
        --no_resume )       resume=false ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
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
[[ -z "$conda_path" ]] &&
    die "No Conda env: set 'conda_path' in this script or use --conda_path" "$all_opts"

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Use the Nextflow config next to this script, unless another one was given
[[ -z "$nf_config" ]] && nf_config="$script_dir"/tiberius.config

# Check options provided to the script
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$params_yaml" ]] && die "No params file specified, do so with -p/--params_yaml" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -f "$params_yaml" ]] && die "Params file $params_yaml does not exist"
[[ ! -f "$nf_config" ]] && die "Nextflow config $nf_config does not exist"
[[ ! -d "$tiberius_repo" ]] &&
    die "Tiberius repo clone $tiberius_repo does not exist"
[[ ! -f "$tiberius_repo/tiberius.py" ]] &&
    die "No 'tiberius.py' in $tiberius_repo - is that really a Tiberius clone?"
[[ ! -f "$tiberius_repo/tiberius/main.nf" ]] &&
    die "No pipeline entry point at $tiberius_repo/tiberius/main.nf - update the clone"

# Check that the protein FASTA files in the params file exist, before Nextflow starts
missing_prot=$(awk '/^proteins:/ {p=1; next} /^[^ -]/ {p=0} p && /^ *- / {gsub(/^ *- */, ""); print}' \
               "$params_yaml" | while read -r f; do [[ -f "$f" ]] || echo "$f"; done)
[[ -n "$missing_prot" ]] &&
    die "Protein FASTA file(s) listed in $params_yaml not found: $missing_prot"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR" "$work_dir" "$weights_dir"
GFF_OUT="$outdir"/tiberius.gff3
resume_opt= && [[ "$resume" == true ]] && resume_opt="--resume"

# Nextflow environment:
#  - Cache Singularity images on scratch, so they are pulled once and don't fill $HOME
#  - Cap the memory of the Nextflow head process. NOTE: the head process also
#    builds the (large) Singularity image on the first run, which is why this
#    job requests 32G (8G was not enough)
#  - TIBERIUS_WEIGHTS_DIR and OSC_ACCOUNT are read by the Nextflow config
#  - NXF_CACHE_DIR gives this pipeline its own session dir, so that '-resume'
#    does not pick up a session from another pipeline launched from the same dir
#  - NXF_LOG_FILE keeps .nextflow.log out of the launch dir
container_dir="$work_dir"/containers
export NXF_SINGULARITY_CACHEDIR="$container_dir"
export NXF_OPTS='-Xms1g -Xmx4g'
export NXF_CACHE_DIR="$work_dir"/.nextflow
export NXF_LOG_FILE="$LOG_DIR"/.nextflow.log
export TIBERIUS_WEIGHTS_DIR=$(realpath "$weights_dir")
export OSC_ACCOUNT="$osc_account"
mkdir -p "$NXF_SINGULARITY_CACHEDIR" "$NXF_CACHE_DIR"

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
echo "Input assembly:                           $infile"
echo "Output dir:                               $outdir"
echo "Params file:                              $params_yaml"
echo "Nextflow config:                          $nf_config"
echo "Tiberius repo clone:                      $tiberius_repo"
echo "Nextflow work dir:                        $work_dir"
echo "Singularity image cache:                  $container_dir"
echo "Model-weights dir (bind-mounted):         $TIBERIUS_WEIGHTS_DIR"
echo "OSC account for pipeline jobs:            $osc_account"
echo "Resume a previous run:                    $resume"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional arguments for Nextflow:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$infile"
log_time "Protein evidence listed in $params_yaml:"
awk '/^proteins:/ {p=1; next} /^[^ -]/ {p=0} p && /^ *- / {gsub(/^ *- */, ""); print}' \
    "$params_yaml" | xargs -r ls -lh
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Run the pipeline
# NOTE: this job is only the Nextflow head process - it stays mostly idle while
#       the actual work runs as separate Slurm jobs that Nextflow submits.
log_time "Running the $TOOL_NAME..."
eval runstats python3 "$tiberius_repo"/"$TOOL_BINARY" \
    --params_yaml "$params_yaml" \
    --nf_config "$(realpath "$nf_config")" \
    --genome "$(realpath "$infile")" \
    --outdir "$(realpath -m "$outdir")" \
    --work_dir "$work_dir" \
    $resume_opt \
    $more_opts

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
if [[ -f "$GFF_OUT" ]]; then
    log_time "Predicted gene and transcript counts in $(basename "$GFF_OUT"):"
    awk -F'\t' '$3 == "gene" { g++ } $3 == "mRNA" || $3 == "transcript" { t++ }
                END { printf "  %d genes, %d transcripts\n", g, t }' "$GFF_OUT"
else
    log_time "WARNING: No final gene set found at $GFF_OUT"
fi

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
