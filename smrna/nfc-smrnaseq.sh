#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=24:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=8G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=nfc_smrnaseq
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run the Nextflow/nf-core small RNA-Seq pipeline 'smrnaseq' (https://nf-co.re/smrnaseq)"
SCRIPT_VERSION="2026-11-27"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY="nextflow run"
export TOOL_NAME="nextflow"
VERSION_COMMAND="nextflow -v"

# Constants - parameters
WORKFLOW_NAME=nf-core/smrnaseq                              # The name of the nf-core workflow
PROTOCOL=illumina                                           # See https://nf-co.re/smrnaseq/2.4.1/docs/usage/#protocol
PROFILE="singularity,$PROTOCOL"                             # Run workflow with Singularity containers
OSC_CONFIG_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/nextflow/osc.config

# Parameter defaults - infrastructure
env_type=conda                                              # 'conda' / 'none' (Nextflow itself isn't run in a container)
conda_path=/fs/ess/PAS0471/jelmer/conda/nextflow            # Conda environment with Nextflow
osc_account=PAS0471                                         # If the script is submitted with another project, this will be updated (line below)
[[ -n "${SLURM_JOB_ACCOUNT:-}" ]] && osc_account=$(echo "$SLURM_JOB_ACCOUNT" | tr "[:lower:]" "[:upper:]")

# Parameter defaults - workflow
workflow_version=2.4.1                                      # The version of the nf-core workflow
workflow_dir=                                               # Path to local workflow copy (optional)
resume=true && resume_opt="-resume"
work_dir=/fs/scratch/"$osc_account"/$USER/nfc_smrnaseq      # 'work dir' for initial outputs (note: final outputs go to --outdir instead)
container_dir=/fs/scratch/"$osc_account"/$USER/containers  # The workflow will download containers to this dir

# ==============================================================================
#                                   FUNCTIONS
# ==============================================================================
# Help function
script_help() {
    echo -e "
                        $0
    v. $SCRIPT_VERSION by $SCRIPT_AUTHOR, $REPO_URL
        ==============================================

DESCRIPTION:
$DESCRIPTION

USAGE / EXAMPLE COMMANDS:
  sbatch $0 -o results/nfc_smrnaseq --fq_dir data/fastq -p config/nfc-smrnaseq.yml

REQUIRED OPTIONS:
  -o/--outdir         <dir>   Dir for final workflow output files
                              (will be created if needed)
  -p/--params         <file>  YAML file with workflow parameters.
                              Use 'core-scripts/smrna/nfc-smrnaseq.yml' as
                              a template/starting point

TO POINT TO THE INPUT FASTQ FILES, USE ONE OF THE BELOW TWO OPTIONS:
  -i/--fq_dir         <dir>   Dir with FASTQ files -- assumes
                              single-end Illumina files from a single run
  --samplesheet       <file>  Pre-made CSV samplesheet, see
                              https://nf-co.re/smrnaseq/2.4.1/docs/usage/#samplesheet-input

OTHER OPTIONS:
  --workflow_dir      <dir>   Path to local workflow copy (e.g., software/nf-core-smrnaseq_2.4.1/2_4_1)  [default: use remote version]
                                - When specified, this local copy will be used instead of pulling from nf-core
                                - Useful for testing patched/edited workflows
  --workflow_version  <str>   nf-core smrnaseq workflow version to use          [default: $workflow_version]
  --restart                   Don't attempt to resume workflow: start over      [default: resume workflow]
  --container_dir     <dir>   Directory with container images                   [default: $container_dir]
                                - Required images will be downloaded here when
                                  not already present here
  --config            <file>  Additional config file(s), comma-separated          [default: none]
                                - Settings in this file will override default
                                  settings
                                - Note that the core-scripts OSC config file
                                  will always be included, too
                                  (https://github.com/cfaes-bioinfo/core-scripts/blob/main/nextflow/osc.config)
  --work_dir           <dir>  Scratch (work) dir for the workflow               [default: $work_dir]
                                - This is where the workflow results will be
                                  stored before final results are copied to
                                  the output dir.

UTILITY OPTIONS:
  --env_type          <str>   Software environment for Nextflow: 'conda' or 'none'  [default: $env_type]
                              ('none': Nextflow must already be available in your PATH)
                                - The workflow's own tools always run in containers
  --conda_path        <dir>   Full path to a Conda environment with Nextflow   [default: $conda_path]
  -h/--help                   Print this help message and exit
  -v/--version                Print versions and exit

OUTPUT:
  '<outdir>/logs' contains command.txt, versions.txt, shell_env.txt,
  conda_env.yml, and a copy of the Slurm log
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

nextflow_setup() {
    # Singularity container dir - any downloaded containers will be stored here;
    # if the required container is already there, it won't be re-downloaded
    export NXF_SINGULARITY_CACHEDIR="$container_dir"
    export NXF_SINGULARITY_LIBRARYDIR="$container_dir"
    mkdir -p "$NXF_SINGULARITY_CACHEDIR"

    # Limit memory for Nextflow main process - see https://www.nextflow.io/blog/2021/5_tips_for_hpc_users.html
    export NXF_OPTS='-Xms1g -Xmx4g'
}

# ==============================================================================
#                          INFRASTRUCTURE SETUP I
# ==============================================================================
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
fq_dir=
samplesheet=
outdir=
params_file=
config_file=
workflow_dir=
revision_opt=
threads=

# Parse command-line args
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --fq_dir )                 check_val "$1" "${2:-}"; shift; fq_dir=$1 ;;
        --samplesheet )                 check_val "$1" "${2:-}"; shift; samplesheet=$1 ;;
        -p | --params )                 check_val "$1" "${2:-}"; shift; params_file=$1 ;;
        -o | --outdir )                 check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --workflow_dir )                check_val "$1" "${2:-}"; shift; workflow_dir=$1 ;;
        --workflow_version )            check_val "$1" "${2:-}"; shift; workflow_version=$1 ;;
        --config | -config )            check_val "$1" "${2:-}"; shift; config_file=$1 ;;
        --work_dir | -work )            check_val "$1" "${2:-}"; shift; work_dir=$1 ;;
        --container_dir )               check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --restart | -restart )          resume=false && resume_opt= ;;
        --env_type )                    check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )                  check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        -h | --help )                   script_help; exit 0 ;;
        -v | --version )                version_only=true ;;
        * )                             die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# Check software env
# NOTE: Nextflow itself is not run in a container: it needs to call Slurm and Apptainer
[[ "$env_type" == "container" ]] &&
    die "Nextflow can't be run in a container with this script: use --env_type 'conda' or 'none'" "$all_opts"
[[ "$env_type" == "conda" && -z "$conda_path" ]] &&
    die "No Conda env: set 'conda_path' in this script or use --conda_path" "$all_opts"

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    nextflow_setup
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check arguments
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$params_file" ]] && die "No parameter YAML file specified, do so with -p/--params" "$all_opts"
[[ ! -f "$params_file"  ]] && die "Input parameter YAML file $params_file does not exist"
[[ -z "$fq_dir" && -z "$samplesheet" ]] && die "No input FASTQ dir nor samplesheet specified, specify one of these either with --samplesheet or --fq_dir" "$all_opts"
[[ -n "$fq_dir" && ! -d "$fq_dir"  ]] && die "Input FASTQ file dir $fq_dir does not exist"
[[ -n "$samplesheet" && ! -f "$samplesheet"  ]] && die "Input FASTQ samplesheet file $samplesheet does not exist"
# NOTE: multiple config files can be passed as a comma-separated list
for f in ${config_file//,/ }; do
    [[ ! -f "$f" ]] && die "Input config file $f does not exist"
done
[[ -n "$workflow_dir" && ! -d "$workflow_dir"  ]] && die "Workflow dir $workflow_dir does not exist"

# ==============================================================================
#                          INFRASTRUCTURE SETUP II
# ==============================================================================
# Warn if the output dir already holds results from a previous run
# (not when resuming a run, since the output dir is then expected to hold files)
[[ "$resume" == false ]] && check_outdir "$outdir"

# Set workflow to local copy if provided, otherwise use remote
if [[ -n "$workflow_dir" ]]; then
    WORKFLOW_NAME="$(cd "$workflow_dir" && pwd)"  # Use absolute path
else
     revision_opt="-r $workflow_version"
fi

# Build the config argument
OSC_CONFIG="$outdir"/$(basename "$OSC_CONFIG_URL")
config_opt="-c $OSC_CONFIG"
[[ -n "$config_file" ]] && config_opt="$config_opt -c ${config_file//,/ -c }"

# Other dirs
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Report
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All arguments to this script:                 $all_opts"
echo
echo "INPUT AND OUTPUT:"
[[ -n "$samplesheet" ]] && echo "Samplesheet:                                  $samplesheet"
[[ -n "$fq_dir" ]] && echo "Input FASTQ dir:                              $fq_dir"
echo "Parameter YAML file:                          $params_file"
echo "Output dir:                                   $outdir"
echo
echo "NEXTFLOW-RELATED SETTINGS:"
[[ -n "$workflow_dir" ]] && echo "Local workflow dir:                           $WORKFLOW_NAME"
[[ -z "$workflow_dir" ]] && echo "Workflow (remote):                            $WORKFLOW_NAME"
echo "Resume previous run (if any):                 $resume"
echo "Container dir:                                $container_dir"
echo "Scratch (work) dir:                           $work_dir"
echo "Config file argument:                         $config_opt"
[[ -n "$config_file" ]] && echo "Additional config file:                       $config_file"
echo "=========================================================================="
log_time "Printing the contents of the parameter file:"
cat -n "$params_file"
if [[ -n "$config_file" ]]; then
    for f in ${config_file//,/ }; do
        log_time "Printing the contents of the additional config file $f:"
        cat -n "$f"
    done
fi
echo "=========================================================================="
set_threads "$IS_SLURM"
[[ "$IS_SLURM" = true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment, and set up Nextflow
load_env
nextflow_setup

# Make necessary dirs
log_time "Creating the output directories..."
mkdir -pv "$work_dir" "$container_dir" "$LOG_DIR"

# Download the OSC config file
if [[ ! -f "$OSC_CONFIG" ]]; then
    log_time "Downloading the core-scripts Nextflow OSC config file to $OSC_CONFIG..."
    wget -q -O "$OSC_CONFIG" "$OSC_CONFIG_URL"
fi

# Modify the config file so it has the correct OSC project/account
if [[ "$osc_account" != "PAS0471" ]]; then
    sed -i "s/--account=PAS0471/--account=$osc_account/" "$OSC_CONFIG"
fi

# Create the samplesheet
if [[ -z "$samplesheet" ]]; then
    samplesheet="$outdir"/samplesheet.csv
    log_time "Creating a samplesheet for the pipeline ($samplesheet)..."
    
    compgen -G "$fq_dir/*_R1_*" > /dev/null || die "No files matching '*_R1_*' found in $fq_dir"
    echo "sample,fastq_1" > "$samplesheet"
    ls "$fq_dir"/*_R1_* | sed -E 's@.*/(.*)_S[0-9].*@\1,&@' >> "$samplesheet"

    log_time "Printing the contents of samplesheet $samplesheet:"
    cat "$samplesheet"
fi

# Copy the parameter YAML file (and a user-provided samplesheet) to the output dir for record-keeping
# NOTE: a samplesheet created above is already in the output dir, and 'cp' would fail on that
log_time "Copying the parameter YAML file and samplesheet to the output dir..."
cp -v "$params_file" "$outdir"/
[[ "$(realpath "$samplesheet")" != "$(realpath "$outdir")/$(basename "$samplesheet")" ]] &&
    cp -v "$samplesheet" "$outdir"/

# Run the tool
log_time "Starting the workflow.."
runstats $TOOL_BINARY $WORKFLOW_NAME \
    $revision_opt \
    -params-file "$params_file" \
    --input "$samplesheet" \
    --outdir "$outdir" \
    -work-dir "$work_dir" \
    -ansi-log false \
    -profile "$PROFILE" \
    $config_opt \
    $resume_opt

# List the output, report version, etc
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
