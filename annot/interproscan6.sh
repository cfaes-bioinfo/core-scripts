#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=48:00:00
#SBATCH --cpus-per-task=2
#SBATCH --mem=8G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=interproscan6
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Annotate protein domains, families, GO terms and pathways with InterProScan 6 (a Nextflow workflow)"
SCRIPT_VERSION="2026-12-07"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY="nextflow run"
TOOL_NAME=InterProScan
TOOL_DOCS=https://interproscan6.readthedocs.io
VERSION_COMMAND="nextflow -v"

# Constants - specific
WORKFLOW_NAME=ebi-pf-team/interproscan6
OSC_CONFIG_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/nextflow/osc.config

# Defaults - generic
# NOTE: Only Nextflow comes from the Conda env; the workflow's own tools run in
#       Singularity/Apptainer containers that the workflow downloads itself.
env_type=conda              # 'conda' / 'none'
conda_path=/fs/ess/PAS0471/jelmer/conda/nextflow
container_url=
container_dir=              # Set from --work_dir below (Nextflow's image cache)
container_path=
osc_account=PAS0471
[[ -n "${SLURM_JOB_ACCOUNT:-}" ]] && osc_account=$(echo "$SLURM_JOB_ACCOUNT" | tr "[:lower:]" "[:upper:]")

# Defaults - tool parameters
workflow_version=6.0.3.0    # InterProScan version ('-r')
interpro_version=111.0      # InterPro data release; 111.0 is the latest one
                            # compatible with InterProScan 6.0 (2026-12-07)
formats=tsv,gff3            # Output formats (add json if needed: it is ~5x the TSV)
matches_api=true            # Look up precomputed matches for known sequences
                            # with the InterPro Matches API (same results, faster)
work_dir=/fs/scratch/"$osc_account"/$USER/interproscan6
resume=true                 # Resume a previous run with the same work dir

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
  - The workflow submits its own Slurm jobs (core-scripts' nextflow/osc.config),
    so this script itself needs few resources. Don't split the input: the
    workflow batches and parallelises it.
  - On the first run, the InterPro and member-database data are downloaded
    into --datadir (tens of GB). Later runs with the same --datadir and
    --interpro version reuse them.
  - GO terms and pathways are always included ('--goterms --pathways').
  - Deep-learning analyses (DeepTMHMM, SignalP, TMbed) are not run: they are
    off by default in InterProScan 6, and most need separate licences.
  - The TSV has the same 15 columns as InterProScan 5, but some analysis names
    differ (e.g. 'Pfam' rather than 'PFAM', 'MobiDB-lite' rather than 'MOBIDB_LITE').

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 -i proteins.faa -o results/interproscan --datadir data/db/interproscan6
  - Pass extra workflow options (note the quoting):
      sbatch $0 -i proteins.faa -o results/interproscan --datadir data/db/interproscan6 \\
          --more_opts \"--skip-applications MobiDB-lite\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Protein FASTA file
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --datadir           <dir>   Dir for the InterPro and member-database data

OTHER KEY OPTIONS:
  --prefix            <str>   Basename for the output files                     [default: basename of --infile, minus extension]
  --interpro          <str>   InterPro data release ('--interpro')              [default: $interpro_version]
  --workflow_version  <str>   InterProScan version ('-r')                       [default: $workflow_version]
  --formats           <str>   Comma-separated output formats                    [default: $formats]
  --no_matches_api            Compute all matches locally                       [default: use the Matches API]
  --work_dir          <dir>   Nextflow work dir (use scratch)                   [default: $work_dir]
  --no_resume                 Don't resume a previous run                       [default: resume]
  --more_opts         <str>   Quoted string with additional workflow options

OUTPUT:
  <outdir>/<prefix>.tsv       - One line per match (15 columns)
  <outdir>/<prefix>.json      - Full annotations
  <outdir>/<prefix>.gff3      - Matches as GFF3
  Alongside these, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of Nextflow
    shell_env.txt   - The shell environment (credential-like values redacted)
    trace/          - Nextflow report, trace and timeline
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment for Nextflow: 'conda' or 'none' [default: $env_type]
  --conda_path        <dir>   Full path to a Conda environment with Nextflow    [default: ${conda_path:-none}]
  -h/--help                   Print this help message
  -v/--version                Print script and Nextflow versions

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
version_only=false
infile=
outdir=
datadir=
prefix=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )         check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )         check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --datadir )             check_val "$1" "${2:-}"; shift; datadir=$1 ;;
        --prefix )              check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --interpro )            check_val "$1" "${2:-}"; shift; interpro_version=$1 ;;
        --workflow_version )    check_val "$1" "${2:-}"; shift; workflow_version=$1 ;;
        --formats )             check_val "$1" "${2:-}"; shift; formats=$1 ;;
        --no_matches_api )      matches_api=false ;;
        --work_dir )            check_val "$1" "${2:-}"; shift; work_dir=$1 ;;
        --no_resume )           resume=false ;;
        --more_opts )           check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )            check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )          check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        -h | --help )           script_help; exit 0 ;;
        -v | --version)         version_only=true ;;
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

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$datadir" ]] && die "No data dir specified, do so with --datadir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ -z "$prefix" ]] && prefix=$(basename "$infile" | sed -E 's/\.(faa|fa|fasta|pep)(\.gz)?$//')

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
LOG_DIR=$(realpath -m "$outdir")/logs
trace_dir="$LOG_DIR"/trace
mkdir -p "$LOG_DIR" "$trace_dir" "$work_dir" "$datadir"
log_provenance "$LOG_DIR"

# Nextflow settings
#  - The Singularity image cache sits in the work dir (on scratch)
#  - NXF_CACHE_DIR gives this workflow its own session dir, so that '-resume'
#    finds the right run, and NXF_LOG_FILE keeps .nextflow.log out of the launch dir
container_dir="$work_dir"/containers
export NXF_SINGULARITY_CACHEDIR="$container_dir"
export NXF_OPTS='-Xms1g -Xmx4g'
export NXF_CACHE_DIR="$work_dir"/.nextflow
export NXF_LOG_FILE="$LOG_DIR"/.nextflow.log
mkdir -p "$NXF_SINGULARITY_CACHEDIR" "$NXF_CACHE_DIR"

resume_opt= && [[ "$resume" == true ]] && resume_opt="-resume"
matches_opt= && [[ "$matches_api" == false ]] && matches_opt="--no-matches-api"

# The OSC config sends the workflow's processes to Slurm under the right account.
# Use the copy in this repo if there is one, else download it.
osc_config="$LOG_DIR"/osc.config
if [[ -s "$script_dir"/../nextflow/osc.config ]]; then
    cp "$script_dir"/../nextflow/osc.config "$osc_config"
else
    wget -q -O "$osc_config" "$OSC_CONFIG_URL"
fi
sed -i "s/--account=PAS0471/--account=$osc_account/" "$osc_config"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input file:                               $infile"
echo "Output dir:                               $outdir"
echo "Output prefix:                            $prefix"
echo "Data dir:                                 $datadir"
echo "InterProScan version:                     $workflow_version"
echo "InterPro data release:                    $interpro_version"
echo "Output formats:                           $formats"
echo "Use the Matches API:                      $matches_api"
echo "Nextflow work dir:                        $work_dir"
echo "Resume a previous run:                    $resume"
[[ -n $more_opts ]] && echo "Additional workflow options:              $more_opts"
log_time "Listing the input file:"
ls -lh "$infile"
echo "Number of sequences:                      $(grep -c '^>' "$infile")"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" "$WORKFLOW_NAME" \
    -r "$workflow_version" \
    -profile singularity \
    -c "$(printf '%q' "$osc_config")" \
    -work-dir "$(printf '%q' "$work_dir")" \
    -with-report "$(printf '%q' "$trace_dir")"/report.html \
    -with-trace "$(printf '%q' "$trace_dir")"/trace.txt \
    -with-timeline "$(printf '%q' "$trace_dir")"/timeline.html \
    -ansi-log false \
    $resume_opt \
    --input "$(printf '%q' "$(realpath "$infile")")" \
    --datadir "$(printf '%q' "$(realpath "$datadir")")" \
    --interpro "$interpro_version" \
    --outdir "$(printf '%q' "$(realpath "$outdir")")" \
    --outprefix "$(printf '%q' "$prefix")" \
    --formats "$formats" \
    --goterms \
    --pathways \
    $matches_opt \
    $more_opts

[[ ",$formats," == *",tsv,"* && ! -s "$outdir"/"$prefix".tsv ]] &&
    die "No TSV output was written to $outdir/$prefix.tsv"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
if [[ -s "$outdir"/"$prefix".tsv ]]; then
    log_time "Proteins with >= 1 match:                 $(cut -f1 "$outdir"/"$prefix".tsv | sort -u | wc -l)"
    log_time "Matches per analysis:"
    cut -f4 "$outdir"/"$prefix".tsv | sort | uniq -c | sort -k1,1nr
fi
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
