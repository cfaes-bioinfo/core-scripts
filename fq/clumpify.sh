#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=16:00:00
#SBATCH --cpus-per-task=24
#SBATCH --mem=150G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=clumpify
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run BBTools Clumpify to remove duplicate read pairs from paired-end
FASTQ files. By default it removes exact PE duplicates and NovaSeq optical/ExAmp
duplicates. Use the output for assembly, not for quantification: deduplication
makes read counts a non-monotone function of abundance."
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=clumpify.sh
TOOL_NAME=Clumpify
TOOL_DOCS="https://sourceforge.net/projects/bbmap - see also clumpify.sh --help"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=conda              # 'conda' / 'container' / 'none'
container_url=
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/jelmer/conda/bbmap

# Defaults - tool parameters
single_end=false
subs=2                      # Substitutions allowed between duplicate reads
optical=true                # Also remove optical/ExAmp duplicates
dupedist=12000              # Duplicate distance - 12000 suits NovaSeq
mem_frac=85                 # Percentage of the Slurm memory allocation for -Xmx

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
      sbatch $0 -i data/A_R1.fastq.gz -o results/dedup
  - Remove exact duplicates only, and no optical duplicates:
      sbatch $0 -i data/A_R1.fastq.gz -o results/dedup --subs 0 --no_optical
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/A_R1.fastq.gz -o results/dedup --more_opts \"containment=t\"

REQUIRED OPTIONS:
  -i/--R1             <file>  Input R1/forward FASTQ file (R2 name will be inferred)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --subs              <int>   Substitutions allowed between two reads for them   [default: $subs]
                              to count as duplicates (0 = exact duplicates only)
  --no_optical                Don't remove optical/ExAmp duplicates              [default: remove them]
  --dupedist          <int>   Max distance on the flow cell for two reads to     [default: $dupedist]
                              count as optical duplicates (NovaSeq: 12000;
                              HiSeq 2500: 40; HiSeq 3000/4000: 2500)
  --single_end                Sequences are single-end: don't look for R2 file   [default: $single_end]
  --mem_frac          <int>   Percent of the Slurm memory allocation to give     [default: $mem_frac]
                              Java via -Xmx
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Deduplicated FASTQ files will be in '<outdir>', with the same names as the
  input files. The duplicate rate is reported in the Slurm log.
  Additionally, '<outdir>/logs' will contain:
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
        -i | --R1 )         check_val "$1" "${2:-}"; shift; R1_in=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --subs )            check_val "$1" "${2:-}"; shift; subs=$1 ;;
        --no_optical )      optical=false ;;
        --dupedist )        check_val "$1" "${2:-}"; shift; dupedist=$1 ;;
        --single_end )      single_end=true ;;
        --mem_frac )        check_val "$1" "${2:-}"; shift; mem_frac=$1 ;;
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
mkdir -p "$LOG_DIR"

file_ext=$(basename "$R1_in" | sed -E 's/.*(.fastq.gz|.fq.gz)$/\1/')
R1_suffix=$(basename "$R1_in" "$file_ext" | sed -E "s/.*(_R?1)_?[[:digit:]]*/\1/")
sample_id=$(basename "$R1_in" "$file_ext" | sed -E "s/${R1_suffix}_?[[:digit:]]*//")
R1_out="$outdir"/"$sample_id""$R1_suffix""$file_ext"
[[ "$(realpath -m "$R1_out")" == "$(realpath "$R1_in")" ]] &&
    die "Output file $R1_out would overwrite the input file - use a different --outdir"

# Build optional arguments ('%q' so that paths survive the 'eval' below)
R2_arg=
if [[ "$single_end" == false ]]; then
    R2_suffix=${R1_suffix/1/2}
    R2_in=${R1_in/$R1_suffix/$R2_suffix}
    [[ ! -f "$R2_in" ]] && die "Input file $R2_in does not exist"
    R2_out="$outdir"/"$sample_id""$R2_suffix""$file_ext"
    R2_arg="in2=$(printf '%q' "$R2_in") out2=$(printf '%q' "$R2_out")"
fi

# Optical duplicate removal needs both 'optical=t' and a duplicate distance
optical_arg="optical=f"
[[ "$optical" == true ]] && optical_arg="optical=t dupedist=$dupedist"

# Derive Clumpify's Java heap size from the Slurm memory allocation: BBTools
# defaults to a fraction of total node memory, which on a shared node is both
# wrong and a way to get the job killed for exceeding its cgroup limit
mem_gb=
if [[ -n "${SLURM_MEM_PER_NODE:-}" ]]; then
    mem_gb=$(( SLURM_MEM_PER_NODE / 1024 * mem_frac / 100 ))
elif [[ -n "${SLURM_MEM_PER_CPU:-}" && -n "${SLURM_CPUS_PER_TASK:-}" ]]; then
    mem_gb=$(( SLURM_MEM_PER_CPU * SLURM_CPUS_PER_TASK / 1024 * mem_frac / 100 ))
fi
mem_arg=
if [[ -n "$mem_gb" && "$mem_gb" -gt 0 ]]; then
    mem_arg="-Xmx${mem_gb}g"
else
    log_time "WARNING: Can't determine the memory allocation, letting Clumpify pick its own -Xmx"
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
echo "Input R1 file:                            $R1_in"
[[ "$single_end" == false ]] && echo "Input R2 file:                            $R2_in"
echo "Output R1 file:                           $R1_out"
[[ "$single_end" == false ]] && echo "Output R2 file:                           $R2_out"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo
echo "Substitutions allowed:                    $subs"
echo "Remove optical duplicates:                $optical"
[[ "$optical" == true ]] && echo "Duplicate distance:                       $dupedist"
echo "Single-end mode:                          $single_end"
echo "Java heap size:                           ${mem_arg:-Clumpify default}"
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

# Run the tool
log_time "Running $TOOL_NAME..."
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
eval runstats "$TOOL_BINARY" \
    in="$(printf '%q' "$R1_in")" \
    out="$(printf '%q' "$R1_out")" \
    $R2_arg \
    dedupe=t \
    subs="$subs" \
    $optical_arg \
    threads="$threads" \
    ${mem_arg:-} \
    $more_opts

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
