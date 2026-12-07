#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --job-name=longest_tx
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Create a longest-transcript/isoform proteome FASTA.
- Works with a matching proteome FASTA and an annotation file in GTF or GFF3
  format (the format is auto-detected)
- Also works with proteome FASTA files only, if transcripts/isoforms are
  IDed by .t1/.p1-style suffices
- If multiple isoforms have the same length, the first one is chosen
"
SCRIPT_VERSION="2026-11-27"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=seqkit
TOOL_NAME=seqkit
VERSION_COMMAND="seqkit | sed -n '3p'"
export LC_ALL=C                     # Locale for sorting

# Defaults - generics
env_type=container
container_url=oras://community.wave.seqera.io/library/seqkit:2.13.0--2d7ca0a01459540d
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
keep_intermed=false                 # Remove intermediate files
t1_style=true                       # Isoforms have .t1/.p1 suffices in proteome file
                                    # Currently the only supported format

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
      sbatch $0 -i my.faa --gtf my.gtf -o results/longest_iso
      sbatch $0 -i my.faa --gff my.gff3 -o results/longest_iso
      sbatch $0 -i my.faa -o results/longest_iso
    
REQUIRED OPTIONS:
  -i/--faa            <file>  Input proteome FASTA file with multiple isoforms per gene
  -o/--outdir         <dir>   Output dir (will be created if needed)
    
OTHER KEY OPTIONS:
  --gtf/--gff         <file>  Input annotation file in GTF or GFF3 format.
                              Both flags do the same thing: the format is
                              auto-detected from the CDS attribute column.
                              GTF needs CDS 'gene_id' attributes, and takes the
                              protein ID from 'protein_id' (e.g. NCBI) if present,
                              else from 'transcript_id' (e.g. BRAKER, whose gffread
                              proteomes are named by transcript).
                              GFF3 needs CDS 'Parent' attributes plus
                              mRNA/transcript 'ID'+'Parent'. In GFF3, the
                              protein ID is taken from the CDS 'protein_id'
                              attribute if present, else from the CDS 'Parent'
                              (i.e. the transcript ID, which is what gffread
                              writes into its protein FASTA headers).
  --keep_intermed             Keep intermediate files                           [default: remove]
    
OUTPUT:
  Alongside the tool's own output, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
  NOTE: The software used in this script is Seqkit (https://bioinf.shenwei.me/seqkit)
  --env_type          <str>   Use a Singularity container ('container')         [default: $env_type]
                              or a Conda environment ('conda') 
  --conda_path        <dir>   Full path to a Conda environment to use           [default: $conda_path]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_url     <str>   URL to download a container from                  [default (if any): $container_url]
  --container_path    <file>  Local singularity image file (.sif) to use        [default (if any): $container_path]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions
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
version_only=false                  # When true, just print tool & script version info and exit
infile=
gtf=
outdir=

# Parse command-line args
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --faa )        check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --gtf | --gff | --gff3 ) check_val "$1" "${2:-}"; shift; gtf=$1 ;;
        --keep_intermed )   keep_intermed=true ;;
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

# Print version info and exit, if requested (this needs the software env loaded)
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$infile" ]] && die "No input FASTA file specified, do so with -i/--faa" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input FASTA file $infile does not exist"
[[ -n "$gtf" && ! -f "$gtf" ]] && die "Input annotation file $gtf does not exist"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Further processing
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"
indir=$(dirname "$infile")
[[ "$indir" == "$outdir" ]] && die "Input dir can't be the same as the output dir ($indir)"

# Define outputs
file_id=$(basename "${infile%.*}")
gene2iso="$outdir"/"$file_id"_gene2iso.tsv
iso_lens="$outdir"/"$file_id"_iso_lens.tsv
longest_iso_ids="$outdir"/"$file_id"_longest_iso_ids.txt
outfile="$outdir"/"$file_id".faa

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Input FASTA file:                         $infile"
[[ -n "$gtf" ]] && echo "Input annotation file:                    $gtf"
log_time "Listing the input file(s):"
ls -lh "$infile" 
[[ -n "$gtf" ]] && ls -lh "$gtf" 
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               MAIN
# ==============================================================================
# Load the software environment
load_env

# Create a table with the length of each isoform
log_time "Getting the isoform lengths..."
awk '{print $1}' "$infile" |
    ${CONTAINER_PREFIX:-} seqkit fx2tab --length --name |
    sort -k1,1 > "$iso_lens"

# Create a gene to isoform ID lookup table
if [[ -n "$gtf" ]]; then
    # Auto-detect the annotation format from the attribute column of CDS lines.
    # awk stops by itself after 100 CDS lines: piping into 'head' would kill it
    # with SIGPIPE, and under 'set -o pipefail' that fails the whole test.
    cds_sample=$(awk -F'\t' '!/^#/ && $3 == "CDS" { print; n++ } n >= 100 { exit }' "$gtf")
    [[ -z "$cds_sample" ]] && die "No CDS lines found in $gtf - cannot build a
    gene-to-isoform table from it"

    if grep -q 'gene_id "' <<< "$cds_sample"; then
        annot_format=GTF
    elif grep -q "Parent=" <<< "$cds_sample"; then
        annot_format=GFF3
    else
        die "Cannot tell whether $gtf is GTF or GFF3: its CDS lines have neither
    a 'gene_id \"...\"' attribute (GTF) nor a 'Parent=' attribute (GFF3)"
    fi
    log_time "Detected annotation format: $annot_format"

    log_time "Creating a gene2isoform lookup file using the $annot_format file..."
    if [[ "$annot_format" == "GTF" ]]; then
        # GTF: gene and protein IDs are both on the CDS line. The protein ID is the
        # 'protein_id' attribute if present (e.g. NCBI), else the 'transcript_id'
        # (e.g. BRAKER/AUGUSTUS, whose gffread proteomes use transcript IDs).
        # Attributes are split on ';' into 'key "value"' pairs; lines without a
        # gene ID or a protein/transcript ID are skipped.
        awk -F'\t' -v OFS='\t' '
            !/^#/ && $3 == "CDS" {
                delete att
                n = split($9, a, ";")
                for (i = 1; i <= n; i++) {
                    kv = a[i]; sub(/^ +/, "", kv)                         # Leading spaces
                    key = kv; sub(/ .*/, "", key)                         # Key: up to 1st space
                    val = kv; sub(/^[^ ]+ +/, "", val); gsub(/"/, "", val) # Value, unquoted
                    if (key != "") att[key] = val
                }
                prot = ("protein_id" in att) ? att["protein_id"] : att["transcript_id"]
                if (att["gene_id"] != "" && prot != "") print att["gene_id"], prot
            }' "$gtf" |
            sort -u |
            sort -t$'\t' -k2,2 > "$gene2iso"
    else
        # GFF3: the CDS line only points at its transcript, so the file is read
        # twice - see the header of gff3-gene2iso.awk
        gene2iso_awk="$script_dir"/gff3-gene2iso.awk
        [[ ! -f "$gene2iso_awk" ]] &&
            die "Cannot find $gene2iso_awk - it should sit next to this script"
        awk -f "$gene2iso_awk" "$gtf" "$gtf" |
            sort -u |
            sort -t$'\t' -k2,2 > "$gene2iso"
    fi

    [[ ! -s "$gene2iso" ]] &&
        die "The gene2isoform lookup file $gene2iso is empty - the attributes in
    $gtf do not match what the $annot_format parser expects"

    n_genes_gtf=$(grep -v "^#" "$gtf" | awk -F'\t' '$3 == "gene"' | wc -l)
    log_time "Total number of genes in the $annot_format file quantified by counting
    'gene' entries in third column (may include non-coding genes): $n_genes_gtf"

elif [[ "$t1_style" == true ]]; then
    # Extract gene2iso lookup directly from the FASTA file
    log_time "Creating a gene2isoform lookup file using the FASTA file..."
    awk -v OFS="\t" '{print $1,$1}' "$iso_lens" |
        sed -E 's/\.[pt][0-9]+//' |
        sort -t$'\t' -k2,2 > "$gene2iso"
fi

# Check that the lookup table has two columns (gene, isoform), and that its
# isoform IDs match the FASTA IDs: a parser mismatch would otherwise go unnoticed
# and only show up as an empty output file
n_bad_lines=$(awk -F'\t' 'NF != 2' "$gene2iso" | wc -l)
[[ "$n_bad_lines" -gt 0 ]] &&
    die "$n_bad_lines lines in the gene2isoform lookup file $gene2iso do not have
    exactly two tab-separated columns (gene and isoform ID)"
n_fasta=$(wc -l < "$iso_lens")
n_matched=$(join -t$'\t' -1 2 -2 1 "$gene2iso" "$iso_lens" | wc -l)
[[ "$n_matched" -eq 0 ]] &&
    die "None of the isoform IDs in the gene2isoform lookup file match the FASTA IDs
    in $infile (e.g. '$(head -n 1 "$iso_lens" | cut -f1)' in the FASTA vs.
    '$(head -n 1 "$gene2iso" | cut -f2)' in the lookup file)"
if [[ "$n_matched" -lt "$n_fasta" ]]; then
    log_time "WARNING: $((n_fasta - n_matched)) of $n_fasta FASTA entries have no gene
    in the lookup file, and will not be in the output"
fi

log_time "First lines of the gene2iso lookup file:"
head -n 5 "$gene2iso"

# Get a list with the longest isoform for each gene
log_time "Getting the IDs of the longest isoforms..."
join -t$'\t' -1 2 -2 1 "$gene2iso" "$iso_lens" | 
    sort -k3,3nr |
    sort -k2,2 -u |
    cut -f1 > "$longest_iso_ids"

# Create the final output file, a protein FASTA containing only the longest
# isoform for each gene
log_time "Extracting the longest isoforms..."
${CONTAINER_PREFIX:-} seqkit grep -f "$longest_iso_ids" "$infile" > "$outfile"

# Report
n_iso=$(cut -f2 "$gene2iso" | sort -u | wc -l)
n_genes=$(cut -f1 "$gene2iso" | sort -u | wc -l)
n_ids=$(wc -l < "$longest_iso_ids")
n_in=$(grep -c "^>" "$infile")
n_out=$(grep -c "^>" "$outfile")
log_time "Done. Numbers of genes and isoforms:"
echo "Number of isoforms/genes:                      $n_iso / $n_genes"
echo "Number of entries in the in-/output file:      $n_in / $n_out"

# Check that all proteins were found in the input file,
# and that the number of isoforms is higher than the number of genes
if [[ ! "$n_ids" -eq "$n_out" ]]; then
    log_time "WARNING: Nr of longest-isoform IDs ($n_ids) is not the same as the
    nr of proteins in the output file ($n_out)"
fi
if [[ "$n_iso" -eq "$n_genes" ]]; then
    log_time "WARNING: The number of isoforms is the same as the number of genes"
fi

# Remove intermediate files
if [[ "$keep_intermed" == false ]]; then
    log_time "Removing intermediate files..."
    rm "$gene2iso" "$iso_lens" "$longest_iso_ids"
fi

# Final reporting
log_time "Listing the output file(s):"
[[ "$keep_intermed" == false ]] && ls -lh "$outfile"
[[ "$keep_intermed" == true ]] && ls -lh "$outfile" "$gene2iso" "$iso_lens" "$longest_iso_ids"
final_reporting
