#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=120G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=dedupe
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run BBTools Dedupe to dereplicate a set of assembly contigs: it
removes duplicate and contained sequences, including reverse-complement ones.
Takes one or more FASTA files, concatenates them, dereplicates the pool, and
then length-filters the result. Contig names are prefixed with the source
file's basename, so a contig can still be traced back to the assembly it came
from after pooling."
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=dedupe.sh
TOOL_NAME=Dedupe
TOOL_DOCS="https://sourceforge.net/projects/bbmap - see also dedupe.sh --help"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=conda              # 'conda' / 'container' / 'none'
container_url=
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/jelmer/conda/bbmap

# Defaults - tool parameters
minidentity=99              # Min % identity for two contigs to be duplicates
minlength=300               # Min contig length to keep, after dereplication
containment=true            # Absorb contigs fully contained in a longer one
rc=true                     # Also absorb reverse-complement duplicates
no_prefix=false             # Don't prefix contig names with the file basename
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
      sbatch $0 -i 'results/spades/A/contigs.fasta,results/spades/B/contigs.fasta' -o results/derep
  - Keep contigs down to 200 bp, and only remove exact duplicates:
      sbatch $0 -i results/spades/A/contigs.fasta -o results/derep --minlength 200 --minidentity 100
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i results/spades/A/contigs.fasta -o results/derep --more_opts \"minoverlappercent=50\"

REQUIRED OPTIONS:
  -i/--infiles        <str>   Comma-separated list of input FASTA files
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --minidentity       <int>   Min % identity for two contigs to count as        [default: $minidentity]
                              duplicates (100 = exact duplicates only)
  --minlength         <int>   Min contig length to keep after dereplication     [default: $minlength]
                              (0 to skip the length filter)
  --no_containment            Don't absorb contigs contained in a longer one    [default: absorb them]
  --no_rc                     Don't absorb reverse-complement duplicates        [default: absorb them]
  --no_prefix                 Don't prefix contig names with the source file's  [default: $no_prefix]
                              basename (only safe when contig names are already
                              unique across the input files)
  --mem_frac          <int>   Percent of the Slurm memory allocation to give    [default: $mem_frac]
                              Java via -Xmx
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/derep.fasta        - the dereplicated, length-filtered contigs
  <outdir>/derep_all.fasta    - the dereplicated contigs before length filtering
                                (only when --minlength > 0)
  <outdir>/contig_counts.tsv  - contig and base counts at each stage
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

# Count sequences and bases in a FASTA, and append the result to the count table
# NOTE: awk, not 'seqkit stats', so that this script needs nothing but BBTools
count_fasta() {
    local label=$1 fasta=$2
    awk -v label="$label" -v OFS='\t' '
        /^>/ { n++; next }
        { bp += length($0) }
        END { print label, n, bp }
    ' "$fasta" >> "$counts"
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
infiles=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infiles )    check_val "$1" "${2:-}"; shift; infiles=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --minidentity )     check_val "$1" "${2:-}"; shift; minidentity=$1 ;;
        --minlength )       check_val "$1" "${2:-}"; shift; minlength=$1 ;;
        --no_containment )  containment=false ;;
        --no_rc )           rc=false ;;
        --no_prefix )       no_prefix=true ;;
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
[[ -z "$infiles" ]] && die "No input files specified, do so with -i/--infiles" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"

# Check every input up front: concatenating several multi-GB FASTAs takes long
# enough that failing on a missing file afterwards would be a waste
IFS=',' read -r -a infile_arr <<< "$infiles"
for infile in "${infile_arr[@]}"; do
    [[ ! -s "$infile" ]] && die "Input file $infile does not exist or is empty"
done

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

pooled="$outdir"/pooled.fasta
counts="$outdir"/contig_counts.tsv
if [[ "$minlength" -gt 0 ]]; then
    derep="$outdir"/derep_all.fasta     # Dedupe's own output
    final="$outdir"/derep.fasta         # After the length filter
else
    derep="$outdir"/derep.fasta
    final="$derep"
fi

# Build optional arguments
containment_arg="absorbcontainment=f"
[[ "$containment" == true ]] && containment_arg="absorbcontainment=t"
rc_arg="absorbrc=f"
[[ "$rc" == true ]] && rc_arg="absorbrc=t"

# Derive Dedupe's Java heap size from the Slurm memory allocation: BBTools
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
    log_time "WARNING: Can't determine the memory allocation, letting Dedupe pick its own -Xmx"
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
echo "Number of input FASTA files:              ${#infile_arr[@]}"
echo "Output dir:                               $outdir"
echo "Final output file:                        $final"
echo
echo "Min % identity for duplicates:            $minidentity"
echo "Min contig length to keep:                ${minlength:-no filter}"
echo "Absorb contained contigs:                 $containment"
echo "Absorb reverse-complement duplicates:     $rc"
echo "Prefix contig names with the file name:   $([[ "$no_prefix" == true ]] && echo false || echo true)"
echo "Java heap size:                           ${mem_arg:-Dedupe default}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input files:"
ls -lh "${infile_arr[@]}"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# ------------------------------------------------------------------------------
# Pool the input FASTAs
# ------------------------------------------------------------------------------
# SPAdes names its contigs 'NODE_1_length_..._cov_...' in every assembly, so
# pooling without renaming would produce duplicate names - and Dedupe would then
# make an arbitrary choice about which 'NODE_1' survives. Prefixing with the
# input file's parent dir (the sample ID, for 'results/spades/<sample>/contigs.fasta')
# keeps names unique and keeps the source traceable after dereplication.
: > "$counts"
printf 'stage\tn_contigs\tn_bases\n' >> "$counts"

log_time "Pooling ${#infile_arr[@]} input FASTA file(s)..."
: > "$pooled"
for infile in "${infile_arr[@]}"; do
    if [[ "$no_prefix" == true ]]; then
        cat "$infile" >> "$pooled"
    else
        # Use the parent dir name, which for per-sample assembly output is the
        # sample ID; fall back to the file's own basename if that is unhelpful
        prefix=$(basename "$(dirname "$(realpath "$infile")")")
        [[ -z "$prefix" || "$prefix" == "/" ]] && prefix=$(basename "$infile" | sed 's/\..*//')
        # sed only touches the first character of header lines, so the rest of
        # the header (with SPAdes' length and coverage fields) is preserved
        sed "s/^>/>${prefix}|/" "$infile" >> "$pooled"
    fi
    log_time "  pooled: $infile"
done
count_fasta pooled "$pooled"
log_time "Pooled contigs: $(awk -F'\t' '$1=="pooled" {print $2}' "$counts")"

# ------------------------------------------------------------------------------
# Dereplicate
# ------------------------------------------------------------------------------
log_time "Running $TOOL_NAME..."
# 'eval' so that quoting inside --more_opts is honored, and '%q' so that paths
# containing spaces survive it. $TOOL_BINARY is deliberately word-split
# (it may include a container prefix).
eval runstats "$TOOL_BINARY" \
    in="$(printf '%q' "$pooled")" \
    out="$(printf '%q' "$derep")" \
    minidentity="$minidentity" \
    $containment_arg \
    $rc_arg \
    threads="$threads" \
    ${mem_arg:-} \
    $more_opts

[[ ! -s "$derep" ]] && die "$TOOL_NAME produced no output ($derep)"
count_fasta dereplicated "$derep"

# ------------------------------------------------------------------------------
# Length-filter
# ------------------------------------------------------------------------------
# A plain awk filter rather than 'seqkit seq -m': one less dependency, and the
# FASTA here is SPAdes output, so it is well-formed
if [[ "$minlength" -gt 0 ]]; then
    log_time "Removing contigs shorter than $minlength bp..."
    awk -v minlen="$minlength" '
        /^>/ {
            # Print the previous record if it was long enough, then start a new one
            if (hdr != "" && length(seq) >= minlen) print hdr "\n" seq
            hdr = $0; seq = ""; next
        }
        { seq = seq $0 }
        END { if (hdr != "" && length(seq) >= minlen) print hdr "\n" seq }
    ' "$derep" > "$final"
    [[ ! -s "$final" ]] && die "No contigs left after the length filter - is --minlength too high?"
    count_fasta "length_filtered_min${minlength}" "$final"
fi

# The pooled FASTA is a pure intermediate and can be several GB: Dedupe has
# already read it, and it can be rebuilt from the inputs
log_time "Removing the pooled intermediate FASTA..."
rm -f "$pooled"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Contig counts at each stage:"
column -t "$counts"
echo
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
