#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=48:00:00
#SBATCH --mem=16G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=nfc_rnaseq
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

#TODO - Edit MultiQC config so it doesn't include samtools stats

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run the Nextflow-core RNAseq pipeline from https://nf-co.re/rnaseq
  with aligner option STAR => Salmon"
SCRIPT_VERSION="2026-11-27"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY="nextflow run"
export TOOL_NAME="nextflow"
VERSION_COMMAND="nextflow -v"

# Constants - specific
WORKFLOW_NAME=nf-core/rnaseq                           # The name of the nf-core workflow
OSC_CONFIG_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/nextflow/osc.config # Nextflow <=> OSC config file
ALIGNER_OPT="--aligner star_salmon "                   # Always use STAR => Salmon

# Defaults - pipeline parameters
workflow_version=3.27.0                                # The version of the nf-core workflow
resume=true && resume_arg="-resume"                    # Resume the workflow from wherever it left off
biotype_qc=false                                       # Activate --skip_biotype_qc option of the workflow
salmon_gcbias=true                                     # Pass the --gcBias option to Salmon
salmon_seqbias=true                                    # Pass the --seqBias option to Salmon
rm_rrna=true                                           # Run SortMeRNA to remove rRNA

# Defaults - infrastructure
env_type=conda                                         # 'conda' / 'none' (Nextflow itself isn't run in a container)
conda_path=/fs/ess/PAS0471/jelmer/conda/nextflow       # Conda environment with Nextflow & nf-core tools
osc_account=PAS0471                                    # If the script is submitted with another project, this will be updated (line below)
[[ -n "${SLURM_JOB_ACCOUNT:-}" ]] && osc_account=$(echo "$SLURM_JOB_ACCOUNT" | tr "[:lower:]" "[:upper:]")
container_dir=/fs/scratch/"$osc_account"/$USER/containers # The workflow will download containers to this dir
work_dir=/fs/scratch/"$osc_account"/$USER/nfc-rnaseq   # 'work dir' for initial outputs (selected, final outputs go to the outdir)
profile="singularity"                                  # 'singularity' to have the workflow use containers (alternatively, 'conda')

# ==============================================================================
#                                FUNCTIONS
# ==============================================================================
script_help() {
    echo -e "\n                          $0"
    echo "      (v. $SCRIPT_VERSION by $SCRIPT_AUTHOR, $REPO_URL)"
    echo "        =============================================="
    echo "DESCRIPTION:"
    echo "  $DESCRIPTION"
    echo
    echo "USAGE / EXAMPLES:"
    echo "  sbatch $0 -i samplesheet.csv --ref_fasta data/ref/my.fa --ref_annot data/ref/my.gtf -o results/nfc_rnaseq"
    echo "  sbatch $0 -i samplesheet.csv --ref_fasta data/ref/my.fa --ref_annot data/ref/my.gtf -o results/nfc_rnaseq \\"
    echo "    --more_opts \"--skip_bbsplit false --bbsplit_fasta_list contaminant_refs.csv\""
    echo
    echo "REQUIRED OPTIONS:"
    echo "  -i/--samplesheet    <file>  Sample sheet containing paths to FASTQ files and sample info"
    echo "                                - See example code below, and https://nf-co.re/rnaseq/docs/usage#samplesheet-input for more details"
    echo "  -o/--outdir         <dir>   Output directory (will be created if needed)"
    echo "  --ref_fasta         <file>  Reference genome FASTA file"
    echo "  --ref_annot         <file>  Reference genome annotation file (GTF/GFF - GTF format preferred)"
    echo
    echo "OTHER KEY OPTIONS:"
    echo "  --workflow_version  <str>   Nf-core rnaseq workflow version         [default: $workflow_version]"
    echo "  --biotype_qc                Run FeatureCounts' biotype QC           [default: $biotype_qc]"
    echo "                                Turned off by default because this will often result in runtime errors"
    echo "  --no_gcbias                 Don't use the Salmon '--gcBias' option  [default: use this option]"
    echo "  --no_seqbias                Don't use the Salmon '--seqBias' option [default: use this option]"
    echo "  --no_rrna_removal           Don't run SortMeRNA to remove rRNA      [default: remove rRNA]"
    echo "  --more_opts         <str>   Additional workflow parameters, for usage see example above"
    echo "                                 Available workflow parameters are listed at https://nf-co.re/rnaseq/parameters"
    echo "                                 Some useful ones include:"
    echo "                                   - '--save_reference' to save the reference genome index file"
    echo "                                   - '--save_merged_fastq' to save merged FASTQ files (in case of technical duplicates)"
    echo "                                   - '--save_non_ribo_reads' to save the FASTQ files after rRNA filtering (= final FASTQ before mapping)"
    echo
    echo "NEXTFLOW-RELATED OPTIONS:"
    echo "  --restart                   Restart workflow from the beginning     [default: resume workflow if possible]"
    echo "  --container_dir     <dir>   Directory with container images         [default: $container_dir]"
    echo "                                - Required container images will be downloaded here when not already present" 
    echo "  --config            <file>  Additional Nextflow config file         [default: none]"
    echo "                                - Settings in this file will override default settings"
    echo "                                - Note that the core-scripts OSC config file will always be included"
    echo "                                  (https://github.com/cfaes-bioinfo/core-scripts/blob/main/nextflow/osc.config)"
    echo "  --profile            <str>  Name of a 'profile' from a config file that should be used [default: $profile]"
    echo "  --work_dir           <dir>  Scratch (work) dir for the workflow     [default: $work_dir]"
    echo "                                - This is where the workflow results will be stored before final results are copied to the output dir."
    echo
    echo "UTILITY OPTIONS"
    echo "  --env_type          <str>   Software environment for Nextflow: 'conda' or 'none'  [default: $env_type]"
    echo "                                ('none': Nextflow must already be available in your PATH)"
    echo "                                - The workflow's own tools always run in containers or Conda envs, see '--profile'"
    echo "  --conda_path        <dir>   Full path to a Conda environment with Nextflow [default: $conda_path]"
    echo "  -h/--help                   Print this help message and exit"
    echo "  -v/--version                Print script and Nextflow versions and exit"
    echo
    echo "HARDCODED WORKFLOW OPTIONS & DEFAULTS THAT DIFFER FROM THE WORKFLOW DEFAULTS:"
    echo "  - The option '--aligner star_salmon' is hardcoded (always used)"
    echo "  - Defaults of this script that differ from the workflow's defaults:"
    echo "      - Using the Salmon '--gcBias' and '--seqBias' options (see '--no_gcbias' and '--no_seqbias' script options above)"
    echo "      - Removing rRNA with SortmeRNA using the --remove_ribo_rna option"
    echo "      - Using the workflow's '--skip_biotype_qc' option, since FeatureCounts biotype QC often results in errors due to GTF file differences"
    echo "          (see the '--biotype_qc' option of this script above)"
    echo
    echo "SOME KEY OUTPUT FILES:"
    echo "  - '<outdir>/logs' contains command.txt, versions.txt, shell_env.txt, conda_env.yml, and a copy of the Slurm log"
    echo "  - HTML file with summary of results: <outdir>/multiqc/star_salmon/multiqc_report.html"
    echo "  - Gene counts for use with DESeq2 in <outdir>/star_salmon/salmon.merged.gene_counts_length_scaled.rds"
    echo
    echo "NFCORE RNASEQ WORKFLOW DOCUMENTATION:"
    echo "   - https://nf-co.re/rnaseq "
    echo
    echo "EXAMPLE CODE FOR CREATING THE SAMPLE SHEET:"
    echo "  wget -L https://raw.githubusercontent.com/nf-core/rnaseq/master/bin/fastq_dir_to_samplesheet.py"
    echo "  fqdir=data/fastq                         # Dir with your FASTQ files"
    echo "  samplesheet=data/meta/samplesheet.csv    # Output samplesheet"
    echo "  python3 fastq_dir_to_samplesheet.py \$fqdir \$samplesheet --strandedness reverse"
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
#                     PARSE COMMAND-LINE OPTIONS
# ==============================================================================
version_only=false  # When true, just print tool & script version info and exit
samplesheet=
ref_annot=
ref_fasta=
outdir=
config_file=
more_opts=
threads=
salmon_opts=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --samplesheet )        check_val "$1" "${2:-}"; shift; samplesheet=$1 ;;
        -o | --outdir )             check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --ref_annot )               check_val "$1" "${2:-}"; shift; ref_annot=$1 ;;
        --ref_fasta )               check_val "$1" "${2:-}"; shift; ref_fasta=$1 ;;
        --biotype_qc )              biotype_qc=true ;;
        --no_gcbias )               salmon_gcbias=false ;;
        --no_seqbias )              salmon_seqbias=false ;;
        --no_rrna_removal )         rm_rrna=false ;;
        --more_opts )               check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --workflow_version )        check_val "$1" "${2:-}"; shift; workflow_version=$1 ;;
        --container_dir )           check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --config | -config )        check_val "$1" "${2:-}"; shift; config_file=$1 ;;
        --profile | -profile )      check_val "$1" "${2:-}"; shift; profile=$1 ;;
        --work_dir | -work-dir )    check_val "$1" "${2:-}"; shift; work_dir=$1 ;;
        --restart | -restart )      resume=false && resume_arg= ;;
        --env_type )                check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )              check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        -h | --help )               script_help; exit 0 ;;
        -v | --version )            version_only=true ;;
        * )                         die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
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

# Check options provided to the script
[[ -z "$samplesheet" ]] && die "Please specify a samplesheet with -i/--samplesheet" "$all_opts"
[[ -z "$ref_fasta" ]] && die "Please specify a genome FASTA file with --ref_fasta" "$all_opts"
[[ -z "$ref_annot" ]] && die "Please specify an annotation (GFF/GTF) file with --ref_annot" "$all_opts"
[[ -z "$outdir" ]] && die "Please specify an output dir with -o/--outdir" "$all_opts"
[[ ! -f "$samplesheet" ]] && die "Samplesheet $samplesheet does not exist"
[[ ! -f "$ref_fasta" ]] && die "Reference FASTA file $ref_fasta does not exist"
[[ ! -f "$ref_annot" ]] && die "Reference annotation file $ref_annot does not exist"

# Warn if the output dir already holds results from a previous run
# (not when resuming a run, since the output dir is then expected to hold files)
[[ "$resume" == false ]] && check_outdir "$outdir"

# Build the config argument
OSC_CONFIG="$outdir"/$(basename "$OSC_CONFIG_URL")
config_arg="-c $OSC_CONFIG"
[[ -n "$config_file" ]] && config_arg="$config_arg -c ${config_file//,/ -c }"

# Setup Nextflow arguments: annotation filetype
if [[ "$ref_annot" =~ .*\.gff ]]; then
    annot_opt="--gff $ref_annot"
elif [[ "$ref_annot" =~ .*\.gtf ]]; then
    annot_opt="--gtf $ref_annot"
else
    die "Annotation file $ref_annot should have extension '.gff'. or '.gtf' - please rename .gff3 files to .gff"
fi

# Other opts
# Boolean workflow parameters go in a params file: bare CLI flags like '--remove_ribo_rna'
# are passed as the string "true" by recent Nextflow versions (>=26.04), which fails validation
[[ "$biotype_qc" == false ]] && skip_biotype_qc=true || skip_biotype_qc=false
params_file="$outdir"/nfc-rnaseq_params.json
# NOTE: salmon_opts is a string with embedded quotes, which are interpreted by 'eval' below
if [[ "$salmon_gcbias" == true && "$salmon_seqbias" == true ]]; then
    salmon_opts="--extra_salmon_quant_args '--gcBias --seqBias'"
elif [[ "$salmon_gcbias" == true ]]; then
    salmon_opts="--extra_salmon_quant_args ' --gcBias'"
elif [[ "$salmon_seqbias" == true ]]; then
    salmon_opts="--extra_salmon_quant_args ' --seqBias'"
fi

# Check nr of samples
nsamples=$(tail -n+2 "$samplesheet" | wc -l)

# Other output dirs
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
trace_dir="$outdir"/pipeline_info

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# ==============================================================================
#                               REPORT
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script: $all_opts"
echo
echo "INPUT AND OUTPUT:"
echo "Sample sheet:                     $samplesheet"
echo "Nr of samples in the samplesheet: $nsamples"
echo "Reference genome FASTA file:      $ref_fasta"
echo "Reference genome annotation file: $ref_annot"
echo "Output dir:                       $outdir"
echo "Working directory:                $PWD"
echo
echo "OTHER WORKFLOW SETTINGS:"
echo "Run biotype QC?                   $biotype_qc"
echo "Use Salmon '--gcBias' option?     $salmon_gcbias"
echo "Use Salmon '--seqBias' option?    $salmon_seqbias"
echo "Remove rRNA with sortMeRNA?       $rm_rrna"
[[ -n "$more_opts" ]] && echo "Additional options:               $more_opts"
echo
echo "NEXTFLOW-RELATED SETTINGS:"
echo "Resume previous run?              $resume"
echo "Container dir:                    $container_dir"
echo "Scratch (work) dir:               $work_dir"
echo "Config 'profile':                 $profile"
[[ -n "$config_file" ]] && echo "Additional config file:           $config_file"
echo "Config file argument:             $config_arg"
echo "=========================================================================="
echo "Listing the input files and showing the first lines of the samplesheet:"
ls -lh "$ref_fasta" "$ref_annot"
echo
head "$samplesheet"
echo "=========================================================================="
set_threads "$IS_SLURM"
[[ "$IS_SLURM" = true ]] && slurm_resources

# ==============================================================================
#                              RUN
# ==============================================================================
# Load the software environment, and set up Nextflow
load_env
nextflow_setup

# Make necessary dirs
log_time "Creating the output directories..."
mkdir -pv "$work_dir" "$container_dir" "$outdir"/logs "$trace_dir"

# Write the params file with the boolean workflow parameters
printf '{\n    "remove_ribo_rna": %s,\n    "skip_biotype_qc": %s\n}\n' \
    "$rm_rrna" "$skip_biotype_qc" > "$params_file"

# Download the OSC config file
if [[ ! -f "$OSC_CONFIG" ]]; then
    log_time "Downloading the core-scripts Nextflow OSC config file to $OSC_CONFIG..."
    wget -q -O "$OSC_CONFIG" "$OSC_CONFIG_URL"
fi

# Modify the config file so it has the correct OSC project/account
if [[ "$osc_account" != "PAS0471" ]]; then
    sed -i "s/--account=PAS0471/--account=$osc_account/" "$OSC_CONFIG"
fi

# Run the workflow
log_time "Starting the workflow.."
eval runstats "$TOOL_BINARY" "$WORKFLOW_NAME" \
    -r $workflow_version \
    --input "$samplesheet" \
    --outdir "$outdir" \
    --fasta "$ref_fasta" \
    $annot_opt \
    $ALIGNER_OPT \
    $salmon_opts \
    -params-file "$params_file" \
    -work-dir "$work_dir" \
    -with-report "$trace_dir"/report.html \
    -with-trace "$trace_dir"/trace.txt \
    -with-timeline "$trace_dir"/timeline.html \
    -with-dag "$trace_dir"/dag.png \
    -ansi-log false \
    -profile "$profile" \
    $config_arg \
    $resume_arg \
    $more_opts

# Report
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
