#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=2:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=trimgalore
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run TrimGalore for 1 (single-end) or 2 (paired-end) FASTQ file(s) for one sample"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=trim_galore
TOOL_NAME=TrimGalore
TOOL_DOCS=https://github.com/FelixKrueger/TrimGalore/blob/master/Docs/Trim_Galore_User_Guide.md
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/trim-galore:2.3.0--a56e49e832976df4
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Defaults - tool parameters
stringency=2               # => TrimGalore default is 1           (= min. adapter overlap) #!
quality=20                 # => 20 is also the TrimGalore default (= min. Phred score)
length=20                  # => 20 is also the TrimGalore default (= min. read length)
single_end=false           # => paired-end by default
two_color=false            # => Assume non-2-color chemistry (used by NextSeq/NovaSeq)
run_fastqc=true            # => Run FastQC after TrimGalore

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
      sbatch $0 -i data/fastq/S01_R1.fastq.gz -o results/trimgalore
  - Pass extra options to $TOOL_NAME, e.g. a custom adapter sequence (note the quoting):
      sbatch $0 -i data/fastq/S01_R1.fastq.gz -o results/trimgalore --more_opts \"--adapter ACGT\"

REQUIRED OPTIONS:
  -i/--R1             <file>  Gzipped (R1) FASTQ input file (if paired-end, R2 file
                              name will be inferred)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  -q/--quality        <int>   Quality trimming threshold                        [default: $quality]
  -l/--length         <int>   Minimum read length                               [default: $length]
  --stringency        <int>   Minimum adapter overlap length                    [default: $stringency]
                              (NOTE: The $TOOL_NAME default is 1)
  --single_end                Input is a single-end FASTQ file                  [default: $single_end]
  --2colour/--nextseq         Reads are from NextSeq/NovaSeq with 2-color       [default: $two_color]
                              chemistry: this helps remove polyG tails
  --no_fastqc                 Don't run FastQC after trimming                   [default: run FastQC]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Within the output dir (-o), results will be in 3 subdirectories:
    trimmed/        - Trimmed FASTQ files
    fastqc/         - FastQC output
    logs/           - $TOOL_NAME trimming report(s), plus:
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
R1_in=
R2_in=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --R1 )             check_val "$1" "${2:-}"; shift; R1_in=$1 ;;
        -o | --outdir )         check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -q | --quality )        check_val "$1" "${2:-}"; shift; quality=$1 ;;
        -l | --length )         check_val "$1" "${2:-}"; shift; length=$1 ;;
        --stringency )          check_val "$1" "${2:-}"; shift; stringency=$1 ;;
        --single_end )          single_end=true ;;
        --2colour | --nextseq ) two_color=true ;;
        --no_fastqc )           run_fastqc=false ;;
        --more_opts )           check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )            check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )          check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )       check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )       check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )      check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )           script_help; exit 0 ;;
        -v | --version )        version_only=true ;;
        * )                     die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
# Check software env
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
[[ -z "$R1_in" ]] && die "No input file specified, do so with -i/--R1" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$R1_in" ]] && die "Input file $R1_in does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
outdir_trim="$outdir"/trimmed
outdir_fastqc="$outdir"/fastqc
mkdir -p "$LOG_DIR" "$outdir_trim" "$outdir_fastqc"

# NextSeq arg
if [[ "$two_color" == true ]]; then
    quality_arg="--nextseq $quality"
else
    quality_arg="--quality $quality"
fi

# Get file extension (.fastq.gz or .fq.gz)
file_ext=$(basename "$R1_in" | sed -E 's/.*(.fasta|.fastq.gz|.fq.gz)$/\1/')

# Get R2 file, create input argument, define output files
# ('%q' in the input argument so that paths survive the 'eval' below)
if [[ "$single_end" == false ]]; then
    # Paired-end sequences
    R1_suffix=$(basename "$R1_in" "$file_ext" | sed -E "s/.*(_R?1)_?[[:digit:]]*/\1/")
    R2_suffix=${R1_suffix/1/2}
    R2_in=${R1_in/$R1_suffix/$R2_suffix}
    input_arg="--paired $(printf '%q' "$R1_in") $(printf '%q' "$R2_in")"

    [[ ! -f "$R2_in" ]] && die "Input R2 FASTQ file $R2_in does not exist"
    [[ "$R1_in" == "$R2_in" ]] && die "Input R1 and R2 FASTQ files are the same file, $R1_in"

    sample_id=$(basename "$R1_in" "$file_ext" | sed -E "s/${R1_suffix}_?[[:digit:]]*//")
    R1_out="$outdir_trim"/"$sample_id"_R1.fastq.gz
    R2_out="$outdir_trim"/"$sample_id"_R2.fastq.gz
else
    # Single-end sequences
    input_arg=$(printf '%q' "$R1_in")
    sample_id=$(basename "$R1_in" "$file_ext")
    R1_out="$outdir_trim"/"$sample_id".fastq.gz
fi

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
echo "R1 input FASTQ file:                      $R1_in"
[[ "$single_end" == false ]] && echo "R2 input FASTQ file (inferred):           $R2_in"
echo "Output dir:                               $outdir"
echo "Sample ID (inferred):                     $sample_id"
echo "R1 output file:                           $R1_out"
[[ "$single_end" == false ]] && echo "R2 output file:                           $R2_out"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo
echo "Are sequences single-end?                 $single_end"
echo "Are sequences from NextSeq/NovaSeq?       $two_color"
echo "Run FastQC after trimming?                $run_fastqc"
echo
echo "TRIMMING THRESHOLDS:"
echo "Sequence quality threshold:               $quality"
echo "Minimum sequence length:                  $length"
echo "Minimum adapter overlap (stringency):     $stringency"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$R1_in"
[[ "$single_end" == false ]] && ls -lh "$R2_in"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# FastQC arguments (needs $threads, which is set by set_threads above)
fastqc_arg=
if [[ "$run_fastqc" == true ]]; then
    fastqc_arg="--fastqc_args $(printf '%q' "-t $threads --outdir $outdir_fastqc")"
fi

# Run TrimGalore
log_time "Running $TOOL_NAME..."
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
eval runstats "$TOOL_BINARY" \
    --output_dir "$(printf '%q' "$outdir_trim")" \
    $quality_arg \
    --length "$length" \
    --stringency "$stringency" \
    --cores "$threads" \
    $fastqc_arg \
    $more_opts \
    $input_arg

# Process output files
log_time "Moving and renaming the output files..."
mv -v "$outdir_trim"/"$(basename "$R1_in")"_trimming_report.* "$LOG_DIR"
if [[ "$single_end" == false ]]; then
    mv -v "$outdir_trim"/"$(basename "$R2_in")"_trimming_report.* "$LOG_DIR"
    mv -v "$outdir_trim"/"$sample_id"*_val_1.fq.gz "$R1_out"
    mv -v "$outdir_trim"/"$sample_id"*_val_2.fq.gz "$R2_out"
else
    R1_basename="$(basename "$R1_in" "$file_ext")"
    mv -v "$outdir_trim"/"$R1_basename"_trimmed.fq.gz "$R1_out"
fi

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
