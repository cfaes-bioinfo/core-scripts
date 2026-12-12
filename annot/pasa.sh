#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=48:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=pasa
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Update a gene annotation with transcript evidence using PASA: add UTRs
and alternative isoforms, and fix gene models that the transcripts contradict.
Runs the alignment-assembly step once, then one or more annotation-comparison rounds,
each starting from the previous round's output."
SCRIPT_VERSION="2026-12-02"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
PASA_DIR=/opt/conda/opt/pasa-2.5.3   # PASA install dir inside the container
TOOL_BINARY="$PASA_DIR"/Launch_PASA_pipeline.pl
TOOL_NAME=PASA
TOOL_DOCS=https://github.com/PASApipeline/PASApipeline/wiki
VERSION_COMMAND="ls /opt/conda/opt/"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/pasa:2.5.3--52f4e0fa0863c9f8
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=

# Defaults - tool parameters
rounds=2                    # Number of annotation-comparison rounds
aligners=minimap2           # Spliced aligner(s) for the transcripts
max_intron=100000           # Maximum intron length for the aligner (PASA default)
min_pct_aligned=75          # Alignment validation: min. % of a transcript aligned
min_avg_pct_id=95           # Alignment validation: min. average % identity
prefix=                     # Basename of the final GFF3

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
  - Basic usage, with StringTie transcripts (sequences from 'gffread -w'):
      sbatch $0 -g genome.fa --annot genes.gff3 --transcripts stringtie.fa -o results/pasa
  - With Trinity transcripts plus a StringTie GTF:
      sbatch $0 -g genome.fa --annot genes.gff3 \\
          --transcripts trinity.fa --trans_gtf stringtie.gtf -o results/pasa
  - Pass extra options to the alignment-assembly step (note the quoting):
      sbatch $0 ... --more_opts \"--stringent_alignment_overlap 30.0\"

REQUIRED OPTIONS:
  -g/--genome         <file>  Genome FASTA file
  --annot             <file>  Gene annotation to update (GFF3)
  --transcripts       <file>  Transcript sequences (FASTA), e.g. from
                              'gffread -w' on a StringTie GTF
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --trans_gtf         <file>  StringTie (or Cufflinks) GTF, added as they are      [default: none]
                              (no alignment). Only for transcripts NOT already in
                              --transcripts: PASA extracts their sequences itself,
                              and duplicate IDs make it fail.
  --prefix            <str>   Basename for the final GFF3                         [default: from --annot]
  --rounds            <int>   Number of annotation-comparison rounds              [default: $rounds]
  --aligners          <str>   'minimap2', 'gmap' or 'blat', or a comma-separated  [default: $aligners]
                              combination
  --max_intron        <int>   Maximum intron length                               [default: $max_intron]
  --min_pct_aligned   <int>   Min. % of a transcript that must align              [default: $min_pct_aligned]
  --min_avg_pct_id    <int>   Min. average % identity of an alignment             [default: $min_avg_pct_id]
  --more_opts         <str>   Quoted string with additional options for the
                              alignment-assembly step of $TOOL_NAME

NOTES:
  - The annotation-comparison settings are PASA's recommended defaults; they are
    written to '<outdir>/annotCompare.config', and can be edited there and the
    script rerun.
  - The SQLite database is built in a new dir in \$TMPDIR (node-local in a Slurm
    job) and copied to the output dir at the end.
  - PASA writes many files to its working dir: this script runs it inside the
    output dir, on a symlink to the genome.

OUTPUT:
  <outdir>/<prefix>.pasa.gff3          - the updated annotation (last round)
  <outdir>/round<N>.gff3               - the output of each round
  <outdir>/pasa.sqlite                 - the PASA database
  <outdir>/*.pasa_assemblies.gff3      - the PASA transcript assemblies
  Alongside the tool's own output, '<outdir>/logs' will contain:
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
genome=
annot=
transcripts=
trans_gtf=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -g | --genome )     check_val "$1" "${2:-}"; shift; genome=$1 ;;
        --annot )           check_val "$1" "${2:-}"; shift; annot=$1 ;;
        --transcripts )     check_val "$1" "${2:-}"; shift; transcripts=$1 ;;
        --trans_gtf )       check_val "$1" "${2:-}"; shift; trans_gtf=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --rounds )          check_val "$1" "${2:-}"; shift; rounds=$1 ;;
        --aligners )        check_val "$1" "${2:-}"; shift; aligners=$1 ;;
        --max_intron )      check_val "$1" "${2:-}"; shift; max_intron=$1 ;;
        --min_pct_aligned ) check_val "$1" "${2:-}"; shift; min_pct_aligned=$1 ;;
        --min_avg_pct_id )  check_val "$1" "${2:-}"; shift; min_avg_pct_id=$1 ;;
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
[[ -z "$genome" ]] && die "No genome specified, do so with -g/--genome" "$all_opts"
[[ -z "$annot" ]] && die "No annotation specified, do so with --annot" "$all_opts"
[[ -z "$transcripts" ]] && die "No transcripts specified, do so with --transcripts" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
for f in "$genome" "$annot" "$transcripts" ${trans_gtf:+"$trans_gtf"}; do
    [[ ! -f "$f" ]] && die "Input file $f does not exist"
done
[[ ! "$rounds" =~ ^[1-9][0-9]*$ ]] && die "--rounds should be a positive integer, not '$rounds'"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: all paths are made absolute, because PASA runs inside the output dir
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
outdir=$(realpath "$outdir")
genome=$(realpath "$genome")
annot=$(realpath "$annot")
transcripts=$(realpath "$transcripts")
[[ -n "$trans_gtf" ]] && trans_gtf=$(realpath "$trans_gtf")
[[ -z "$prefix" ]] && prefix=$(basename "$annot" | sed -E 's/\.(gff3?|gtf)$//')
final_gff="$outdir"/"$prefix".pasa.gff3
db_dir=$(mktemp -d "${TMPDIR:-/tmp}"/pasa.XXXXXX)
db="$db_dir"/pasa.sqlite
align_config="$outdir"/alignAssembly.config
compare_config="$outdir"/annotCompare.config
genome_link="$outdir"/$(basename "$genome")
transcripts_link="$outdir"/$(basename "$transcripts")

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
echo "Genome:                                   $genome"
echo "Annotation to update:                     $annot"
echo "Transcript sequences:                     $transcripts"
[[ -n "$trans_gtf" ]] && echo "Transcript GTF:                           $trans_gtf"
echo "Output dir:                               $outdir"
echo "Final output GFF3:                        $final_gff"
echo "Number of annotation-comparison rounds:   $rounds"
echo "Aligner(s):                               $aligners"
echo "Max. intron length:                       $max_intron"
echo "Min. % aligned / min. avg. % identity:    $min_pct_aligned / $min_avg_pct_id"
echo "SQLite database (during the run):         $db"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$genome" "$annot" "$transcripts" ${trans_gtf:+"$trans_gtf"}
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Config files. The annotation-comparison values are PASA's recommended defaults.
cat > "$align_config" <<CONFIG
DATABASE=$db
validate_alignments_in_db.dbi:--MIN_PERCENT_ALIGNED=$min_pct_aligned
validate_alignments_in_db.dbi:--MIN_AVG_PER_ID=$min_avg_pct_id
subcluster_builder.dbi:-m=50
CONFIG

if [[ ! -s "$compare_config" ]]; then
    cat > "$compare_config" <<CONFIG
DATABASE=$db
cDNA_annotation_comparer.dbi:--MIN_PERCENT_OVERLAP=50
cDNA_annotation_comparer.dbi:--MIN_PERCENT_PROT_CODING=40
cDNA_annotation_comparer.dbi:--MIN_PERID_PROT_COMPARE=70
cDNA_annotation_comparer.dbi:--MIN_PERCENT_LENGTH_FL_COMPARE=70
cDNA_annotation_comparer.dbi:--MIN_PERCENT_LENGTH_NONFL_COMPARE=70
cDNA_annotation_comparer.dbi:--MIN_FL_ORF_SIZE=30
cDNA_annotation_comparer.dbi:--MIN_PERCENT_ALIGN_LENGTH=70
cDNA_annotation_comparer.dbi:--MIN_PERCENT_OVERLAP_GENE_REPLACE=80
cDNA_annotation_comparer.dbi:--STOMP_HIGH_PERCENTAGE_OVERLAPPING_GENE=0
cDNA_annotation_comparer.dbi:--TRUST_FL_STATUS=0
cDNA_annotation_comparer.dbi:--MAX_UTR_EXONS=2
CONFIG
else
    # Keep a user-edited file, but point it at this run's database
    sed -i -E "s#^DATABASE=.*#DATABASE=$db#" "$compare_config"
fi

# PASA writes next to its inputs and into its working dir: run it in the output dir
ln -sf "$genome" "$genome_link"
ln -sf "$transcripts" "$transcripts_link"
cd "$outdir"
rm -f "$db"

# Optional StringTie GTF
gtf_opt=
[[ -n "$trans_gtf" ]] && gtf_opt="--trans_gtf $(printf '%q' "$trans_gtf")"

# 1. Align the transcripts and build PASA assemblies
log_time "Running $TOOL_NAME: transcript alignment and assembly..."
eval runstats "$TOOL_BINARY" \
    -c "$(printf '%q' "$align_config")" \
    --create --run \
    -g "$(printf '%q' "$(basename "$genome_link")")" \
    -t "$(printf '%q' "$(basename "$transcripts_link")")" \
    $gtf_opt \
    --ALIGNERS "$aligners" \
    --MAX_INTRON_LENGTH "$max_intron" \
    --CPU "$threads" \
    $more_opts

# 2. Annotation-comparison rounds, each on the previous round's output
current_gff="$annot"
for round in $(seq 1 "$rounds"); do
    log_time "Running $TOOL_NAME: annotation comparison, round $round of $rounds..."
    marker="$outdir"/.round"$round".start
    touch "$marker"
    # NOTE: $TOOL_BINARY is deliberately word-split (it includes the container prefix)
    runstats $TOOL_BINARY \
        -c "$compare_config" \
        --annot_compare -L --annots "$current_gff" \
        -g "$(basename "$genome_link")" \
        -t "$(basename "$transcripts_link")" \
        --CPU "$threads"

    # The updated annotation is the newest 'gene_structures_post_PASA_updates' GFF3
    round_out=$(find "$outdir" -maxdepth 1 -newer "$marker" \
                    -name '*.gene_structures_post_PASA_updates.*.gff3' | head -n 1)
    [[ -z "$round_out" ]] && die "Round $round produced no updated GFF3"
    rm -f "$marker"
    cp -v "$round_out" "$outdir"/round"$round".gff3
    current_gff="$outdir"/round"$round".gff3

    log_time "Feature counts after round $round:"
    awk -F'\t' '!/^#/ && NF == 9 { print $3 }' "$current_gff" | sort | uniq -c
done

cp -v "$current_gff" "$final_gff"

# Keep the database
log_time "Copying the database to the output dir..."
cp -v "$db" "$outdir"/pasa.sqlite && rm -rf "$db_dir"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Feature counts, input vs. final:"
echo "--- input:"; awk -F'\t' '!/^#/ && NF == 9 { print $3 }' "$annot" | sort | uniq -c
echo "--- final:"; awk -F'\t' '!/^#/ && NF == 9 { print $3 }' "$final_gff" | sort | uniq -c

log_time "Listing files in the output dir:"
ls -lhd "$outdir"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
