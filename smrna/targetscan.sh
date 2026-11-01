#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=targetscan
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run TargetScan for miRNA target prediction"
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=perl            # TargetScan itself is a set of Perl scripts
TOOL_NAME=TargetScan
TOOL_DOCS=https://www.targetscan.org/vert_80/
# TargetScan has no version flag, so report the version of the scripts (7.0) and of the other tools
VERSION_COMMAND="bash -c 'echo \"TargetScan 7.0 scripts\"; perl -v | grep version; echo -n \"gffread: \"; gffread --version; RNAplfold --version'"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
#! Note: the container includes 'viennarna' because the context score script needs RNAplfold
container_url="oras://community.wave.seqera.io/library/bedtools_gffread_viennarna:0fd80bd1cfac2357"
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
targetscan_dir=/fs/ess/PAS0471/software/targetscan  # Dir with the TargetScan Perl scripts & parameter files
targetscan_species_id=9999
max_score=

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
      sbatch $0 -m de_mirnas.fa -g genome.fa -a annotation.gtf --utr_table utrs.tsv -o results/targetscan
  - Only retain sites with a context++ score of at most -0.2:
      sbatch $0 -m de_mirnas.fa -g genome.fa -a annotation.gtf --utr_table utrs.tsv -o results/targetscan --max_score -0.2

REQUIRED OPTIONS:
  -m/--mirna_file     <file>  Input miRNA sequences (FASTA format)
  -g/--genome_fasta   <file>  Genome FASTA file
  -a/--gtf            <file>  Annotation GTF file
  --utr_table         <file>  Precomputed TargetScan UTR table
                              (3 columns: tx_id, species_id, sequence)
                              Use 'extract_transcript_utrs.R' to generate.
                              This file is not modified: a copy restricted to
                              transcripts that also have a CDS is written to
                              the output dir.
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --max_score         <num>   Maximum context++ score to retain                 [default: off (no filtering)]
                              (more negative is stronger,
                              -0.2 is a common threshold)
  --species_id        <str>   Species ID to use in TargetScan tables            [default: $targetscan_species_id]
  --targetscan_dir    <dir>   Dir with the TargetScan scripts and parameter     [default: $targetscan_dir]
                              files: 'targetscan_70.pl' and, in a subdir
                              'TargetScan7_context_scores', the context score
                              script, 'targetscan_count_8mers.pl',
                              'Agarwal_2015_parameters.txt' and
                              'TA_SPS_by_seed_region.txt'

OUTPUT:
  <outdir>/targetscan_raw.tsv       - Predicted sites
  <outdir>/targetscan_scored.tsv    - Predicted sites with context++ scores
  <outdir>/targetscan_filtered.tsv  - Scored sites filtered with --max_score
                                      (only when that option is used)
  Additionally, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of the tools it uses
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  --env_type          <str>   Software environment: 'conda', 'container'        [default: $env_type]
                              (Singularity/Apptainer), or 'none' (tools must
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
fa_mirna=
genome_fa=
gtf=
outdir=
utr_table=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -m | --mirna_file )     check_val "$1" "${2:-}"; shift; fa_mirna=$1 ;;
        -g | --genome_fasta )   check_val "$1" "${2:-}"; shift; genome_fa=$1 ;;
        -a | --gtf )            check_val "$1" "${2:-}"; shift; gtf=$1 ;;
        -o | --outdir )         check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --utr_table )           check_val "$1" "${2:-}"; shift; utr_table=$1 ;;
        --max_score )           check_val "$1" "${2:-}" lax; shift; max_score=$1 ;;
        --species_id )          check_val "$1" "${2:-}"; shift; targetscan_species_id=$1 ;;
        --targetscan_dir )      check_val "$1" "${2:-}"; shift; targetscan_dir=$1 ;;
        --env_type )            check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )          check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )       check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )       check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )      check_val "$1" "${2:-}"; shift; container_path=$1 ;;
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
[[ -z "$TOOL_BINARY" ]] && die "TOOL_BINARY has not been set in this script"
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
[[ -z "$fa_mirna" ]] && die "No input miRNA file specified, do so with -m/--mirna_file" "$all_opts"
[[ -z "$genome_fa" ]] && die "No genome FASTA specified, do so with -g/--genome_fasta" "$all_opts"
[[ -z "$gtf" ]] && die "No annotation GTF specified, do so with -a/--gtf" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$utr_table" ]] && die "No precomputed UTR table specified, do so with --utr_table" "$all_opts"
[[ ! -f "$fa_mirna" ]] && die "miRNA file $fa_mirna does not exist"
[[ ! -f "$genome_fa" ]] && die "Genome FASTA $genome_fa does not exist"
[[ ! -f "$gtf" ]] && die "GTF file $gtf does not exist"
[[ ! -f "$utr_table" ]] && die "Precomputed UTR table $utr_table does not exist"
[[ ! -s "$utr_table" ]] && die "Precomputed UTR table is empty: $utr_table"

# Define the TargetScan scripts and parameter files, and check they exist
context_dir="$targetscan_dir"/TargetScan7_context_scores
script_main="$targetscan_dir"/targetscan_70.pl
script_context="$context_dir"/targetscan_70_context_scores.pl
script_count8mers="$context_dir"/targetscan_count_8mers.pl
params_file="$context_dir"/Agarwal_2015_parameters.txt
seed_file="$context_dir"/TA_SPS_by_seed_region.txt
for f in "$script_main" "$script_context" "$script_count8mers" "$params_file" "$seed_file"; do
    [[ ! -f "$f" ]] && die "TargetScan file $f does not exist - check the --targetscan_dir option" "$all_opts"
done

# Validate species ID consistency
bad_species=$(awk -v sid="$targetscan_species_id" 'NF >= 2 && $2 != sid {n++} END {print n+0}' "$utr_table")
[[ "$bad_species" -gt 0 ]] && die "Precomputed UTR table has rows with species IDs different from --species_id=$targetscan_species_id" "$all_opts"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
mkdir -p "$outdir"
outdir="$(realpath "$outdir")"
LOG_DIR="$outdir"/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Use absolute paths for inputs, then work from within the output directory.
fa_mirna="$(realpath "$fa_mirna")"
genome_fa="$(realpath "$genome_fa")"
gtf="$(realpath "$gtf")"
utr_table="$(realpath "$utr_table")"
cd "$outdir"

# Define main output files
out_raw=targetscan_raw.tsv
out_scored=targetscan_scored.tsv
out_filtered=targetscan_filtered.tsv

# Define other output files
fa_cds=cds.fa
txt_mirna=mirnas.txt
txt_mirna_context=mirnas.context.txt
txt_utrs=utrs.txt
txt_orfs=orfs.txt
ids_utr=utrs.ids
ids_orf=orfs.ids
ids_common=common.ids
out_orf_8mers=ORF_8mer_counts.txt
context_binary_custom=targetscan_70_context_scores.custom.pl

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input miRNA file:                         $fa_mirna"
echo "Input genome FASTA:                       $genome_fa"
echo "Input annotation GTF:                     $gtf"
echo "Precomputed UTR table:                    $utr_table"
echo "TargetScan species ID:                    $targetscan_species_id"
echo "TargetScan scripts dir:                   $targetscan_dir"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Max context++ score:                      ${max_score:-none}"
echo "Environment type:                         $env_type"
[[ "$env_type" == "container" ]] && echo "Container URL:                            $container_url"
[[ "$env_type" == "conda" ]] && echo "Conda env path:                           $conda_path"
log_time "Listing the input file(s):"
ls -lh "$fa_mirna" "$genome_fa" "$gtf" "$utr_table"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                       GET UTR AND CDS SEQUENCES
# ==============================================================================
# Load the software environment
# NOTE: in container mode, TOOL_BINARY now includes the container prefix ('apptainer exec <sif> perl'),
#       and CONTAINER_PREFIX can be used for other tools than Perl
load_env
CONTAINER_PREFIX=${CONTAINER_PREFIX:-}

# CDS
log_time "Creating CDS FASTA from genome + GTF..."
runstats $CONTAINER_PREFIX gffread "$gtf" -g "$genome_fa" -x "$fa_cds"
log_time "Done creating CDS FASTA, output file:"
ls -lh "$fa_cds"
[[ ! -s "$fa_cds" ]] && die "Generated CDS FASTA is empty"

# ==============================================================================
#                CONVERT FASTA FILES TO TARGETSCAN INPUT FORMAT
# ==============================================================================
# Convert input miRNA file
log_time "Converting input miRNA file to $TOOL_NAME format..."
log_time "NOTE: Writing separate miRNA-family and mature-miRNA tables for TargetScan..."
awk -v species_id="$targetscan_species_id" '/^>/ {
    if (seq != "") {
        seq_rna = toupper(seq)
        gsub(/T/, "U", seq_rna)
        seed = substr(seq_rna, 2, 7)
        print header "\t" seed "\t" species_id > family_file
        print header "\t" species_id "\t" header "\t" seq_rna > context_file
    }
    header = substr($1, 2)
    seq = ""
    next
}
!/^>/ { seq = seq $0 }
END {
    if (seq != "") {
        seq_rna = toupper(seq)
        gsub(/T/, "U", seq_rna)
        seed = substr(seq_rna, 2, 7)
        print header "\t" seed "\t" species_id > family_file
        print header "\t" species_id "\t" header "\t" seq_rna > context_file
    }
}' family_file="$txt_mirna" context_file="$txt_mirna_context" "$fa_mirna"

log_time "Listing the converted miRNA files:"
ls -lh "$txt_mirna" "$txt_mirna_context"

# Convert input CDS file
log_time "Converting input CDS file to $TOOL_NAME format..."
awk '
/^>/ {
    if (seq != "") { print tx "\t" species_id "\t" seq }
    tx = substr($1, 2)
    split(tx, parts, " ")
    tx = parts[1]
    seq = ""
}
!/^>/ { seq = seq $0 }
END {
    if (seq != "") { print tx "\t" species_id "\t" seq }
}' species_id="$targetscan_species_id" "$fa_cds" > "$txt_orfs"

# Keep only transcript IDs present in both UTR and CDS tables
# NOTE: the input UTR table is left untouched: the restricted copy goes in the output dir
cut -f1 "$utr_table" | sort -u > "$ids_utr"
cut -f1 "$txt_orfs" | sort -u > "$ids_orf"
comm -12 "$ids_utr" "$ids_orf" > "$ids_common"
num_common=$(wc -l < "$ids_common")
[[ "$num_common" -eq 0 ]] && die "No overlapping transcript IDs between generated UTR and CDS tables"

awk 'NR==FNR { keep[$1]=1; next } ($1 in keep)' "$ids_common" "$utr_table" > "$txt_utrs"
awk 'NR==FNR { keep[$1]=1; next } ($1 in keep)' "$ids_common" "$txt_orfs" > "$txt_orfs.common"
mv "$txt_orfs.common" "$txt_orfs"

log_time "Retained transcript IDs present in both UTR and CDS: $num_common"
log_time "Listing the converted UTR and CDS/ORF files:"
ls -lh "$txt_utrs" "$txt_orfs"

# ==============================================================================
#                               RUN TARGETSCAN
# ==============================================================================
# Remove old TargetScan output files if they exist, to avoid confusion
rm -f "$out_raw" "$out_scored" "$out_filtered"

# Run TargetScan
log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY "$script_main" \
    "$txt_mirna" "$txt_utrs" "$out_raw"

# Get ORF 8-mer counts
# NOTE: this script also writes the file 'orfs.lengths.txt'
log_time "Getting ORF 8-mer counts..."
runstats $TOOL_BINARY "$script_count8mers" \
    "$txt_mirna" "$txt_orfs" > "$out_orf_8mers"
log_time "Done counting ORF 8-mers, output files:"
ls -lh "$out_orf_8mers" orfs.lengths.txt

# The context score script reads its parameter files from the working dir
# Create a dummy UTR profile file (AIRs) -- the available one is for human cell lines
log_time "Copying params and seed files, and creating an empty UTR profile file..."
cp -v "$params_file" "$seed_file" .
touch All_cell_lines.AIRs.txt

# The hard-coded species settings are rewritten from human (reference species) and the
# default vertebrate whitelist to the custom species ID before scoring
log_time "Preparing a context-score script configured for species ID $targetscan_species_id..."
$TOOL_BINARY -0pe 's/\$REF_SPECIES = \d+;/\$REF_SPECIES = '"$targetscan_species_id"';/; s/\@SPECIES = qw\([^)]*\);/\@SPECIES = qw('"$targetscan_species_id"');/' \
    "$script_context" > "$context_binary_custom"
chmod u+x "$context_binary_custom"

# Get context scores
log_time "Running $TOOL_NAME context scores..."
runstats $TOOL_BINARY "$context_binary_custom" \
    "$txt_mirna_context" \
    "$txt_utrs" \
    "$out_raw" \
    orfs.lengths.txt \
    "$out_orf_8mers" \
    "$out_scored"

#? Required input files:
#?         miRNA_file       => mature miRNA data [not used by targetscan_70.pl]
#?         UTR_file         => aligned UTRs (same as for targetscan_70.pl)
#?         PredictedTargets => output from targetscan_70_BL_PCT.pl
#?         ORF lengths      => length of each ORF corresponding to aligned 3' UTRs
#?         ORF 8mer counts  => number of 8mer sites in ORFs of previous file
#?         TA_SPS_FILE      => TA and SPS parameters (same as for targetscan_70_BL_PCT.pl)
#?                             called "TA_SPS_by_seed_region.txt"
#?         CS++ parameters  => Parameters for context++ score model (Agarwal et al., 2015)
#?                             called "Agarwal_2015_parameters.txt"
#?         UTR profiles     => Affected isoform ratios (AIRs) by 3' UTR region
#?                             called "All_cell_lines.AIRs.txt"
#? Output file:
#?         ContextScoresOutput => Lists context scores and contributions
#? For a description of input file formats, run the context score script with the '-h' option

# Filter the output
if [[ -n "$max_score" ]]; then
    log_time "Filtering TargetScan results with context++ score <= $max_score..."
    awk -F'\t' -v OFS='\t' -v max_score="$max_score" '
    NR==1 {
        # Scan the header to find which column is the context++ score
        for (i=1; i<=NF; i++) { if ($i == "context++ score") { score_col = i } }
        if (score_col == "") { print "ERROR: no \"context++ score\" column found" > "/dev/stderr"; exit 1 }
        print $0 # Print the header to the new file
        next
    }
    {
        # Only numeric scores are compared (non-numeric ones, e.g. "NULL", are dropped)
        if ($score_col ~ /^-?[0-9.]+$/ && $score_col <= max_score) { print $0 }
    }' "$out_scored" > "$out_filtered"
    #? Not using additional Site Type filter, which would be to exclude 7mer matches
    #? using $4 != "7mer-1a"
else
    log_time "No context++ score filtering applied, retaining all results"
fi

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the output files:"
ls -lh "$outdir"/"$out_raw" "$outdir"/"$out_scored"
[[ -n "$max_score" ]] && ls -lh "$outdir"/"$out_filtered"
final_reporting
