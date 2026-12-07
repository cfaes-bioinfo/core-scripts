#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=build-release
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Merge the coding, tRNA, rRNA and Rfam ncRNA annotations into one release GFF3 with stable IDs, using build-release-gff3.py"
SCRIPT_VERSION="2026-12-07"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=python3
TOOL_NAME=Python
TOOL_DOCS=https://github.com/The-Sequence-Ontology/Specifications/blob/master/gff3.md
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generics
env_type=none                       # Standard library only; no container needed
conda_path=
container_url=
container_dir="$HOME/containers"
container_path=

# Defaults - tool parameters
id_step=10                          # Gap between gene numbers, so genes can be
                                    # inserted later without renumbering
keep_ncrna_in_cds=false             # Ensembl drops Rfam hits inside coding exons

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
  - See the header of build-release-gff3.py for details.
  - The tRNA, rRNA and Rfam inputs are optional, so a release can be built from
    the coding genes alone. --rfam_types is required with --rfam.

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 \\
          --coding results/agat/genes.std.gff3 \\
          --trna results/trnascan/hc/genome.hc.gff3 \\
          --rrna results/barrnap/genome.rrna.gff3 \\
          --rfam results/ncrna/rfam.filtered.gff3 \\
          --rfam_types data/db/rfam/rfam-types.tsv \\
          --fai data/genome.fasta.fai \\
          -o results/release --prefix Gspecies_v1.0 --id_prefix GSPE

REQUIRED OPTIONS:
  --coding            <file>  Coding GFF3 (gene/mRNA/exon/CDS), from agat-standardise.sh.
                              UTR features are dropped: UTRs follow from exon and CDS
  --fai               <file>  Genome '.fai' index, for sequence order and the
                              '##sequence-region' pragmas
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --prefix            <str>   Release name, used as the output basename
                              (e.g. 'Gspecies_v1.0')
  --id_prefix         <str>   Prefix for the stable release IDs (e.g. 'GSPE')

OTHER KEY OPTIONS:
  --trna              <file>  High-confidence tRNA GFF3, from trnascan.sh ('hc/' dir)
  --rrna              <file>  rRNA GFF3, from barrnap.sh
  --rfam              <file>  Filtered Rfam GFF3, from ncrna-filter.sh
  --rfam_types        <file>  Family type table, from download/dl-rfam-types.sh
  --genome            <file>  Genome FASTA, used to check whether each CDS
                              starts with ATG and ends in a stop codon
                              [default: --fai with '.fai' stripped]
  --keep_ncrna_in_cds         Keep Rfam ncRNA genes that overlap a coding exon
                              [default: drop them, as Ensembl does]
  --exclude           <file>  Gene IDs to drop from the release, one per line
                              ('#' starts a comment). Use the tool's own IDs as
                              they appear in the input GFF3s (e.g. 'gene_016971'),
                              not release IDs - those are assigned after the drop
  --id_step           <int>   Gap between consecutive gene numbers               [default: $id_step]

OUTPUT:
  <outdir>/<prefix>.gff3          - the release annotation
  <outdir>/<prefix>.cis-reg.gff3  - Rfam cis-regulatory hits, held out
  <outdir>/<prefix>.id-map.tsv    - release ID -> original tool ID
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
id_prefix=
coding=
trna=
rrna=
rfam=
rfam_types=
fai=
genome=
exclude=
outdir=
prefix=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --coding )          check_val "$1" "${2:-}"; shift; coding=$1 ;;
        --trna )            check_val "$1" "${2:-}"; shift; trna=$1 ;;
        --rrna )            check_val "$1" "${2:-}"; shift; rrna=$1 ;;
        --rfam )            check_val "$1" "${2:-}"; shift; rfam=$1 ;;
        --rfam_types )      check_val "$1" "${2:-}"; shift; rfam_types=$1 ;;
        --fai )             check_val "$1" "${2:-}"; shift; fai=$1 ;;
        --genome )          check_val "$1" "${2:-}"; shift; genome=$1 ;;
        --keep_ncrna_in_cds ) keep_ncrna_in_cds=true ;;
        --exclude )         check_val "$1" "${2:-}"; shift; exclude=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --id_prefix )       check_val "$1" "${2:-}"; shift; id_prefix=$1 ;;
        --id_step )         check_val "$1" "${2:-}"; shift; id_step=$1 ;;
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
# Load the software environment
load_env   # Note: reads the env_type/conda_path/container_* globals, takes no args
[[ "$version_only" == true ]] && print_version "$VERSION_COMMAND" && exit 0

# Check options provided to the script
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$prefix" ]] && die "No release prefix specified, do so with --prefix" "$all_opts"
[[ -z "$id_prefix" ]] && die "No release ID prefix specified, do so with --id_prefix" "$all_opts"
for opt in coding fai; do
    [[ -z "${!opt}" ]] && die "No --$opt file specified" "$all_opts"
done
[[ -n "$rfam" && -z "$rfam_types" ]] && die "--rfam needs --rfam_types" "$all_opts"
for opt in coding fai trna rrna rfam rfam_types; do
    [[ -n "${!opt}" && ! -f "${!opt}" ]] && die "Input file for --$opt (${!opt}) does not exist"
done
[[ -n "$exclude" && ! -f "$exclude" ]] && die "Gene exclusion file ($exclude) does not exist"

# The Python script that does the work must sit next to this one
builder="$script_dir"/build-release-gff3.py
[[ ! -f "$builder" ]] && die "Cannot find $builder - it should sit next to this script"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
log_provenance "$LOG_DIR"

out_gff="$outdir"/"$prefix".gff3
out_cisreg="$outdir"/"$prefix".cis-reg.gff3
out_idmap="$outdir"/"$prefix".id-map.tsv

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Coding GFF3:                              $coding"
echo "tRNA GFF3:                                ${trna:-none}"
echo "rRNA GFF3:                                ${rrna:-none}"
echo "Rfam GFF3:                                ${rfam:-none}"
echo "Rfam type table:                          ${rfam_types:-none}"
echo "Genome index:                             $fai"
echo "Output dir:                               $outdir"
echo "Release prefix:                           $prefix"
echo "Stable-ID prefix / step:                  $id_prefix / $id_step"
echo "Gene exclusion list:                      ${exclude:-none}"
log_time "Listing the input files:"
ls -lh "$coding" "$fai" $trna $rrna $rfam $rfam_types
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
log_time "Building the release GFF3..."
runstats "$TOOL_BINARY" "$builder" \
    --coding "$coding" \
    ${trna:+--trna "$trna"} \
    ${rrna:+--rrna "$rrna"} \
    ${rfam:+--rfam "$rfam"} \
    ${rfam_types:+--rfam_types "$rfam_types"} \
    --fai "$fai" \
    --out_gff "$out_gff" \
    --out_cisreg "$out_cisreg" \
    --out_idmap "$out_idmap" \
    --id_prefix "$id_prefix" \
    --id_step "$id_step" \
    ${genome:+--genome "$genome"} \
    ${exclude:+--exclude "$exclude"} \
    $([[ "$keep_ncrna_in_cds" == true ]] && echo --keep_ncrna_in_cds)

[[ ! -s "$out_gff" ]] && die "No release GFF3 was written to $out_gff"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Feature types in the release GFF3:"
awk -F'\t' '!/^#/ { n[$3]++ } END { for (t in n) printf "  %-10s %8d\n", t, n[t] }' "$out_gff" |
    sort -k2,2nr

log_time "Sources in the release GFF3:"
awk -F'\t' '!/^#/ { n[$2]++ } END { for (s in n) printf "  %-24s %8d\n", s, n[s] }' "$out_gff" |
    sort -k2,2nr

log_time "Checking that every Parent reference resolves..."
n_dangling=$(awk -F'\t' '!/^#/ {
        match($9, /(^|;)ID=[^;]*/);     id = substr($9, RSTART, RLENGTH); sub(/(^|;)ID=/, "", id)
        match($9, /(^|;)Parent=[^;]*/); p  = substr($9, RSTART, RLENGTH); sub(/(^|;)Parent=/, "", p)
        if (id != "") seen[id] = 1
        if (p != "") need[p] = 1
    } END { for (k in need) if (!(k in seen)) n++; print n + 0 }' "$out_gff")
echo "  Dangling Parent references:             $n_dangling"
[[ "$n_dangling" -ne 0 ]] && die "$n_dangling Parent references do not resolve in $out_gff"

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
