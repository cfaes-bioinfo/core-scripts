#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=6:00:00
#SBATCH --cpus-per-task=12
#SBATCH --mem=50G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=clonalframeml
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run ClonalFrameML to infer recombination (HGT) in bacterial genomes,
and run maskrc-svg to mask recombinant regions.
A starting tree is first built with IQ-TREE or FastTree"
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=ClonalFrameML
TOOL_NAME=ClonalFrameML
TOOL_DOCS=https://github.com/xavierdidelot/ClonalFrameML
VERSION_COMMAND="$TOOL_BINARY | head -n 1"

# Defaults - generic
# NOTE: The 'container' env_type is for ClonalFrameML only, IQ-TREE and maskrc-svg
#       are run from their own containers (below). With the 'conda' env_type,
#       ClonalFrameML, IQ-TREE and FastTree are all taken from the Conda env.
env_type=container                  # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/clonalframeml:1.20--d09c923f55f837ae
container_dir="$HOME/containers"
container_path=
conda_path=/fs/ess/PAS0471/jelmer/conda/clonalframeml

# Defaults - containers for the other tools
iqtree_container_url=oras://community.wave.seqera.io/library/iqtree:3.1.4--ac1bcca7a98d6055
iqtree_container_path=              # Default: downloaded to the container dir
maskrc_container_path=/fs/ess/PAS0471/containers/keep/maskrc-svg_for-clonalframeml.img
                                    # NOTE: maskrc-svg doesn't work from the Conda env

# Defaults - tool parameters
tree_tool=iqtree                    # ClonalFrameML may not accept FastTree trees: had problems with this
force_tree=false                    # If tree is found, don't rerun tree-building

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
      sbatch $0 -i results/roary/core_gene_alignment.aln -o results/clonalframeml
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i results/roary/core_gene_alignment.aln -o results/clonalframeml --more_opts \"-emsim 100\"

REQUIRED OPTIONS:
  -i/--infile         <file>  Input alignment file from Roary/Panaroo or similar
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --out_prefix        <str>   Output file prefix                                [default: basename of input file]
  --tree_tool         <str>   Tool to build the initial tree: 'iqtree' or 'fasttree' [default: $tree_tool]
                              ('fasttree' is only available with '--env_type conda')
  --force_tree                Even if an initial tree file is found, rebuild it [default: use existing tree]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  Alongside the tool's own output, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tools must
                              already be available in your PATH)
  --container_url     <str>   URL/URI to download the $TOOL_NAME container from [default: ${container_url:-none}]
  --container_dir     <str>   Dir to download containers to                     [default: $container_dir]
  --container_path    <file>  Local $TOOL_NAME container image file ('.sif')    [default: ${container_path:-none}]
  --conda_path        <dir>   Full path to a Conda environment to use           [default: ${conda_path:-none}]
  --iqtree_container_url <str> URL/URI to download the IQ-TREE container from   [default: ${iqtree_container_url:-none}]
  --iqtree_container_path <file> Local IQ-TREE container image file ('.sif')    [default: ${iqtree_container_path:-none}]
  --maskrc_container_path <file> Local container image file with maskrc-svg     [default: $maskrc_container_path]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions

TOOL DOCUMENTATION:
  - ClonalFrameML: $TOOL_DOCS
  - maskrc-svg: https://github.com/kwongj/maskrc-svg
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
out_prefix=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --out_prefix )      check_val "$1" "${2:-}"; shift; out_prefix=$1 ;;
        --tree_tool )       check_val "$1" "${2:-}"; shift; tree_tool=$1 ;;
        --force_tree )      force_tree=true ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )   check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )   check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )  check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        --iqtree_container_url )  check_val "$1" "${2:-}"; shift; iqtree_container_url=$1 ;;
        --iqtree_container_path ) check_val "$1" "${2:-}"; shift; iqtree_container_path=$1 ;;
        --maskrc_container_path ) check_val "$1" "${2:-}"; shift; maskrc_container_path=$1 ;;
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
[[ "$tree_tool" != "iqtree" && "$tree_tool" != "fasttree" ]] &&
    die "--tree_tool should be 'iqtree' or 'fasttree' but is '$tree_tool'" "$all_opts"
[[ "$tree_tool" == "fasttree" && "$env_type" == "container" ]] &&
    die "FastTree is only available with '--env_type conda'" "$all_opts"

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -f "$maskrc_container_path" ]] && die "maskrc-svg container $maskrc_container_path does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
mem_gb=4G
[[ "$IS_SLURM" == true && -n "${SLURM_MEM_PER_NODE:-}" ]] &&
    mem_gb=$((8 * (SLURM_MEM_PER_NODE / 1000) / 10))G   # 80% of the job's memory
[[ -z "$out_prefix" ]] && out_prefix=$(basename "${infile%.*}")
treefile="$outdir"/"$out_prefix".treefile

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
echo "Input file:                               $infile"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Output file prefix:                       $out_prefix"
echo "Tool to build initial tree:               $tree_tool"
echo "Force tree-building even if file exists:  $force_tree"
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

# Prefix for running IQ-TREE: its own container, unless using a Conda env,
# which also contains IQ-TREE. A container is only downloaded if needed.
tree_prefix=
if [[ "$env_type" == "container" && "$tree_tool" == "iqtree" ]]; then
    if [[ -z "$iqtree_container_path" ]]; then
        iqtree_basename=$(basename "$iqtree_container_url")
        iqtree_container_path="$container_dir"/${iqtree_basename/:/_}.sif
        if [[ ! -f "$iqtree_container_path" ]]; then
            log_time "Downloading IQ-TREE container from $iqtree_container_url to $iqtree_container_path"
            mkdir -p "$container_dir"
            tmp_sif=$(mktemp "$iqtree_container_path".XXXXXX)
            apptainer pull --force "$tmp_sif" "$iqtree_container_url" ||
                { rm -f "$tmp_sif"; die "Failed to download container from $iqtree_container_url"; }
            mv -f "$tmp_sif" "$iqtree_container_path"
        fi
    fi
    [[ ! -f "$iqtree_container_path" ]] && die "IQ-TREE container $iqtree_container_path does not exist"
    tree_prefix="apptainer exec $iqtree_container_path"
fi

# Step 1: Create starting tree
if [[ ! -f "$treefile" || "$force_tree" == true ]]; then
    log_time "Running $tree_tool to get a starting tree for $TOOL_NAME..."

    if [[ "$tree_tool" == "iqtree" ]]; then
        eval runstats "$tree_prefix" iqtree \
            -s "$(printf '%q' "$infile")" \
            --prefix "$(printf '%q' "$outdir"/"$out_prefix")" \
            -m MFP -fast -redo -T "$threads" -mem "$mem_gb"
    else
        eval runstats fasttree -nt -gtr \
            < "$(printf '%q' "$infile")" \
            > "$(printf '%q' "$treefile")"
    fi
else
    log_time "Tree file $treefile exists, skipping tree-building..."
fi
log_time "Tree file:"
ls -lh "$treefile"

# Step 2: Run ClonalFrameML
if [[ ! -s "$outdir"/"$out_prefix".labelled_tree.newick ]]; then
    log_time "Running $TOOL_NAME..."
    eval runstats "$TOOL_BINARY" \
        "$(printf '%q' "$treefile")" \
        "$(printf '%q' "$infile")" \
        "$(printf '%q' "$outdir"/"$out_prefix")" \
        $more_opts
else
    log_time "$TOOL_NAME output file $outdir/$out_prefix.labelled_tree.newick exists, skipping $TOOL_NAME..."
fi

# Step 3: Run maskrc-svg.py to HGT-mask the alignment
# NOTE: It has to be run from a container because the Conda env doesn't work
#       '--symbol' is the symbol used for masking (default: '?')
#       The positional argument is the prefix used for ClonalFrameML (or Gubbins) output files
log_time "Running maskrc-svg.py..."
runstats apptainer exec "$maskrc_container_path" \
    maskrc-svg.py \
    --aln "$infile" \
    --symbol '-' \
    --out "$outdir"/"$out_prefix".masked.aln \
    "$outdir"/"$out_prefix"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
