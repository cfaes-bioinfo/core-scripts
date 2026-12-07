#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=ncrna-filter
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Filter Rfam/cmscan ncRNA hits: remove families that are annotated with other tools, and hits that overlap transposable elements"
SCRIPT_VERSION="2026-08-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
export LC_ALL=C                     # Locale for sorting
TOOL_BINARY=bedtools
TOOL_NAME=BEDTools
TOOL_DOCS=https://bedtools.readthedocs.io
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container
container_url=oras://community.wave.seqera.io/library/bedtools:2.31.1--f5fe7d280dd18792
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
te_classes="DNA,LINE,LTR,SINE,RC,PLE,Retroposon"  # Repeat classes counted as 'classified TE'
te_frac=0.50                        # Drop a hit at this classified-TE fraction of its span
drop_regex="rRNA|^tRNA"             # Families annotated better by a dedicated tool
prefix=rfam                         # Basename for the output files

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
  - Removes hits from families matching --drop_regex (default: tRNAs and rRNAs,
    which come from tRNAscan-SE and barrnap instead).
  - Removes hits for which at least --te_frac of the span overlaps a classified
    TE in the Earl Grey annotation. Several Rfam families are derived from TEs
    (e.g. UnaL2, Alu, B2 SINEs) and produce many hits in TE-rich genomes.
    The thresholds and TE classes are the same as in scripts/te-filter.sh.
  - Overlap with unclassified ('Unknown') repeats is reported but not used to
    remove hits.

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 -i results/cmscan/rfam.gff3 \\
          --repeat_gff results/earlgrey/SPECIES_EarlGrey/SPECIES_summaryFiles/SPECIES.filteredRepeats.gff \\
          -o results/ncrna

REQUIRED OPTIONS:
  -i/--infile         <file>  Input ncRNA GFF3 from cmscan (one line per hit,
                              the Rfam family name in column 3)
  --repeat_gff        <file>  Repeat annotation GFF from Earl Grey/RepeatMasker
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --prefix            <str>   Basename for the output files                     [default: $prefix]
  --drop_regex        <str>   Extended regex; families whose name matches are
                              dropped as redundant with a dedicated tool        [default: '$drop_regex']
  --te_classes        <str>   Comma-separated repeat classes counted as
                              'classified TE' (matched on the part of GFF
                              column 3 before any '/')                          [default: $te_classes]
  --te_frac           <num>   Classified-TE fraction of a hit's span at which
                              the hit is dropped as repeat-derived              [default: $te_frac]

OUTPUT:
  <outdir>/<prefix>.filtered.gff3  - the releasable ncRNA set
  <outdir>/<prefix>.full.gff3      - every input hit, with a 'filter=' attribute
                                     recording keep / redundant / te_derived
  <outdir>/<prefix>.report.tsv     - per-hit table: family, span, TE fractions,
                                     decision
  Alongside these, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tool must
                              already be available in your PATH)
  --container_url     <str>   URL to download a container from                  [default (if any): ${container_url:-none}]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default (if any): ${container_path:-none}]
  --conda_path        <dir>   Full path to a Conda environment to use           [default (if any): ${conda_path:-none}]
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
version_only=false
infile=
repeat_gff=
outdir=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --repeat_gff )      check_val "$1" "${2:-}"; shift; repeat_gff=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --drop_regex )      check_val "$1" "${2:-}" lax; shift; drop_regex=$1 ;;
        --te_classes )      check_val "$1" "${2:-}"; shift; te_classes=$1 ;;
        --te_frac )         check_val "$1" "${2:-}"; shift; te_frac=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )   check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )   check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )  check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )       script_help; exit 0 ;;
        -v | --version )    version_only=true ;;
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

# Load the software environment
load_env   # Note: reads the env_type/conda_path/container_* globals, takes no args
[[ "$version_only" == true ]] && print_version "$VERSION_COMMAND" && exit 0

# Check options provided to the script
[[ -z "$infile" ]] && die "No input GFF3 specified, do so with -i/--infile" "$all_opts"
[[ -z "$repeat_gff" ]] && die "No repeat GFF specified, do so with --repeat_gff" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input GFF3 $infile does not exist"
[[ ! -f "$repeat_gff" ]] && die "Repeat GFF $repeat_gff does not exist"
awk -v f="$te_frac" 'BEGIN { exit !(f > 0 && f <= 1) }' ||
    die "--te_frac must be > 0 and <= 1, but is $te_frac"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
log_provenance "$LOG_DIR"

tmp_dir="$outdir"/intermediates
mkdir -p "$tmp_dir"
hits_bed="$tmp_dir"/hits.bed
class_bed="$tmp_dir"/repeats_classified.bed
unk_bed="$tmp_dir"/repeats_unknown.bed
ovl_class="$tmp_dir"/ovl_classified.tsv
ovl_unk="$tmp_dir"/ovl_unknown.tsv

filt_gff="$outdir"/"$prefix".filtered.gff3
full_gff="$outdir"/"$prefix".full.gff3
report="$outdir"/"$prefix".report.tsv

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input ncRNA GFF3:                         $infile"
echo "Repeat GFF:                               $repeat_gff"
echo "Output dir:                               $outdir"
echo "Output prefix:                            $prefix"
echo
echo "Families dropped as redundant (regex):    $drop_regex"
echo "Repeat classes counted as classified TE:  $te_classes"
echo "Drop at classified-TE span fraction:      $te_frac"
log_time "Listing the input files:"
ls -lh "$infile" "$repeat_gff"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# NOTE: load_env() already prepends $CONTAINER_PREFIX to $TOOL_BINARY, so adding
#       $CONTAINER_PREFIX here again would nest apptainer inside apptainer
BEDTOOLS="$TOOL_BINARY"
SORT_OPTS=(--parallel="$threads" -S 4G -T "${TMPDIR:-/tmp}")

# Companion awk scripts, which must sit next to this one
repeat_bed_awk="$script_dir"/repeat-gff-to-bed.awk
decide_awk="$script_dir"/ncrna-filter-decide.awk
summary_awk="$script_dir"/ncrna-filter-summary.awk
for f in "$repeat_bed_awk" "$decide_awk" "$summary_awk"; do
    [[ ! -f "$f" ]] && die "Cannot find $f - it should sit next to this script"
done

# ==============================================================================
#                               RUN
# ==============================================================================
# --- Input hits --------------------------------------------------------------
# Each cmscan hit is one GFF line; number them so a decision can be joined back
log_time "Reading the ncRNA hits..."
awk -F'\t' -v OFS='\t' '!/^#/ && NF >= 9 { printf "%s\t%d\t%d\tncrna_%06d\n", $1, $4 - 1, $5, ++n }' \
    "$infile" | sort "${SORT_OPTS[@]}" -k1,1 -k2,2n > "$hits_bed"

n_hits=$(wc -l < "$hits_bed")
echo "Number of input hits:                     $n_hits"
[[ "$n_hits" -eq 0 ]] && die "No hits found in $infile"

# --- Repeat intervals --------------------------------------------------------
log_time "Splitting the repeat annotation into classified TEs and Unknown..."
awk -v classes="$te_classes" -f "$repeat_bed_awk" "$repeat_gff" |
    sort "${SORT_OPTS[@]}" -k1,1 -k2,2n |
    $BEDTOOLS merge -i - > "$class_bed"

awk -v classes=Unknown -f "$repeat_bed_awk" "$repeat_gff" |
    sort "${SORT_OPTS[@]}" -k1,1 -k2,2n |
    $BEDTOOLS merge -i - > "$unk_bed"

echo "Classified-TE intervals (merged):         $(wc -l < "$class_bed")"
echo "Unknown-repeat intervals (merged):        $(wc -l < "$unk_bed")"
[[ ! -s "$class_bed" ]] &&
    die "No repeats matched --te_classes ($te_classes) in $repeat_gff - check column 3 of that file"

# --- Overlap -----------------------------------------------------------------
# '-wo' (not '-wao') so only real overlaps are emitted; a hit can overlap more
# than one merged interval, so the per-hit overlap is summed
log_time "Computing the repeat fraction of each hit's span..."
$BEDTOOLS intersect -a "$hits_bed" -b "$class_bed" -wo |
    awk -F'\t' -v OFS='\t' '{ ovl[$4] += $NF } END { for (h in ovl) print h, ovl[h] }' \
    > "$ovl_class"
$BEDTOOLS intersect -a "$hits_bed" -b "$unk_bed" -wo |
    awk -F'\t' -v OFS='\t' '{ ovl[$4] += $NF } END { for (h in ovl) print h, ovl[h] }' \
    > "$ovl_unk"

# --- Decide ------------------------------------------------------------------
log_time "Deciding on each hit..."
awk -v drop_regex="$drop_regex" -v te_frac="$te_frac" \
    -v ovl_class="$ovl_class" -v ovl_unk="$ovl_unk" \
    -v filt_gff="$filt_gff" -v full_gff="$full_gff" \
    -f "$decide_awk" "$infile" > "$report" 2> "$tmp_dir"/summary.txt

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Summary of the filter:"
awk -f "$summary_awk" "$tmp_dir"/summary.txt

# NOTE: "awk 'NR <= 10'" not "head -10" - head closes the pipe as soon as it has
# its 10 lines, which SIGPIPEs sort, and under 'set -o pipefail' that kills the
# script with status 141. awk reads its input to the end.
awk -F'\t' '$1 == "#FAMILY" { printf "    %-24s %7d in  %7d kept  %7d dropped\n", $2, $3, $4, $3 - $4 }' \
    "$tmp_dir"/summary.txt | sort -k4,4nr | awk 'NR <= 10'

echo
log_time "Ten largest families in the filtered set:"
awk -F'\t' '$1 == "#FAMILY" && $4 > 0 { printf "    %-24s %7d\n", $2, $4 }' \
    "$tmp_dir"/summary.txt | sort -k2,2nr | awk 'NR <= 10'

echo
log_time "Hit counts in the two output GFF3 files:"
for f in "$full_gff" "$filt_gff"; do
    printf '  %-30s %8d hits\n' "$(basename "$f")" "$(grep -vc '^#' "$f")"
done

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
