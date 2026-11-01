#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=5:00:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=sortmerna
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run SortMeRNA to separate paired-end RNAseq reads into rRNA-derived and other reads.
Produces pairs of FASTQ files with reads classified as rRNA (mapped) and reads not
classified as rRNA (unmapped)."
SCRIPT_VERSION="2026-10-31"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=sortmerna
TOOL_NAME=SortMeRNA
VERSION_COMMAND="$TOOL_BINARY --version 2>&1 | grep 'SortMeRNA version'"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/sortmerna:4.3.7--89261459d04fce50
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/jelmer/conda/sortmerna-env

# Constants - tool parameters
# The rRNA reference FASTA files are not part of the SortMeRNA software, and are
# downloaded from the SortMeRNA Git repo (pinned to the tag of the 4.3.4 release)
DB_REPO_URL=https://github.com/biocore/sortmerna
DB_REPO_TAG=v4.3.4
DB_REPO_SUBDIR=data/rRNA_databases
DB_FILES=(
    silva-euk-18s-id95.fasta
    silva-euk-28s-id98.fasta
    silva-arc-16s-id95.fasta
    silva-arc-23s-id98.fasta
    silva-bac-16s-id90.fasta
    silva-bac-23s-id98.fasta
    rfam-5.8s-database-id98.fasta
    rfam-5s-database-id98.fasta
)

# Defaults - tool parameters
db_dir=                     # Default: <outdir>/sortmerna_db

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
      sbatch $0 -i data/S1_R1.fastq.gz -o results/sortmerna
  - Loop over samples (use the same output dir for all of them, so that they
    share a single copy of the rRNA databases):
      for R1 in data/fastq/*_R1.fastq.gz; do
          sbatch $0 -i \$R1 -o results/sortmerna
      done
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/S1_R1.fastq.gz -o results/sortmerna --more_opts \"--sam\"

REQUIRED OPTIONS:
  -i/--R1             <file>  Input R1 FASTQ file (the name of the R2 file is
                              inferred: _R1 -> _R2 or _1 -> _2)
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --db_dir            <dir>   Dir with the rRNA reference FASTA files
                              [default: '<outdir>/sortmerna_db', which will be
                              downloaded if it doesn't exist yet]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  - '<outdir>/mapped' and '<outdir>/unmapped' will contain the FASTQ files
    with rRNA and non-rRNA reads, respectively (for all samples)
  - '<outdir>/by_sample/<sample_id>' will contain $TOOL_NAME's working dir
    (with its index), and in '<outdir>/by_sample/<sample_id>/logs':
      sortmerna log - $TOOL_NAME's own log, including the % of reads aligned
      command.txt   - The command that was run, plus this script's Git commit
      versions.txt  - Versions of this script and of $TOOL_NAME
      shell_env.txt - The shell environment (credential-like values redacted)
      conda_env.yml - The Conda environment (when using Conda)
      slurm-*.out   - A copy of the Slurm log (when run as a Slurm job)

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

# Download the rRNA reference FASTA files into a new dir ($1)
# NOTE: this runs on the host rather than inside a container, since it needs Git
download_db() {
    local target_dir=$1 tmp_dir

    # Download into a temp dir and then rename it into place, so that jobs
    # running in parallel never use a half-downloaded database dir
    mkdir -p "$(dirname "$target_dir")"
    tmp_dir=$(mktemp -d "$target_dir".tmp.XXXXXX)

    log_time "Downloading the rRNA databases (tag $DB_REPO_TAG of $DB_REPO_URL)..."
    git clone --quiet --depth 1 --branch "$DB_REPO_TAG" \
        --filter=blob:none --sparse "$DB_REPO_URL" "$tmp_dir"/repo
    git -C "$tmp_dir"/repo sparse-checkout set "$DB_REPO_SUBDIR"

    # If another job moved its copy into place first, just use that one
    if ! mv -T "$tmp_dir"/repo/"$DB_REPO_SUBDIR" "$target_dir" 2>/dev/null; then
        log_time "The database dir $target_dir was created by another job in the meantime, using that"
    fi
    rm -rf "$tmp_dir"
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
R1=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --R1 )         check_val "$1" "${2:-}"; shift; R1=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --db_dir )          check_val "$1" "${2:-}"; shift; db_dir=$1 ;;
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
[[ -z "$R1" ]] && die "No input file specified, do so with -i/--R1" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$R1" ]] && die "Input file $R1 does not exist"

# Infer the R2 file name and the sample ID from the R1 file name
# (e.g. 'S1_R1_001.fastq.gz' => sample 'S1', R1 suffix '_R1', R2 file 'S1_R2_001.fastq.gz')
R1_name=$(basename "$R1")
[[ ! "$R1_name" =~ \.(fastq|fq)\.gz$ ]] &&
    die "Input file $R1 should have the extension .fastq.gz or .fq.gz"
file_ext=${BASH_REMATCH[0]}
R1_base=${R1_name%"$file_ext"}
[[ ! "$R1_base" =~ ^(.+)(_R?1)(_?[[:digit:]]*)$ ]] &&
    die "Can't infer the R2 file name from $R1_name: the R1 file name should contain _R1 or _1"
sample_id=${BASH_REMATCH[1]}
R1_suffix=${BASH_REMATCH[2]}
R1_tail=${BASH_REMATCH[3]}
R2_suffix=${R1_suffix/1/2}
R2=$(dirname "$R1")/"$sample_id""$R2_suffix""$R1_tail""$file_ext"
[[ ! -f "$R2" ]] && die "Input file $R2 does not exist"

# Define output files
outdir_sample="$outdir"/by_sample/"$sample_id"
mapped_prefix="$outdir_sample"/mapped/"$sample_id"
unmapped_prefix="$outdir_sample"/unmapped/"$sample_id"
R1_mapped="$outdir"/mapped/"$sample_id""$R1_suffix".fastq.gz
R2_mapped="$outdir"/mapped/"$sample_id""$R2_suffix".fastq.gz
R1_unmapped="$outdir"/unmapped/"$sample_id""$R1_suffix".fastq.gz
R2_unmapped="$outdir"/unmapped/"$sample_id""$R2_suffix".fastq.gz

# Warn if the sample's dir already holds results from a previous run
check_outdir "$outdir_sample"

# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir_sample")/logs
mkdir -p "$LOG_DIR" "$outdir"/mapped "$outdir"/unmapped

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Get the rRNA reference FASTA files, downloading them if needed
[[ -z "$db_dir" ]] && db_dir="$outdir"/sortmerna_db
if [[ ! -f "$db_dir"/${DB_FILES[0]} ]]; then
    [[ -e "$db_dir" ]] &&
        die "Database dir $db_dir exists, but doesn't contain the reference FASTA files (e.g. ${DB_FILES[0]})"
    download_db "$db_dir"
fi

# Build the --ref arguments for SortMeRNA, and check that all files are there
ref_args=
for db_file in "${DB_FILES[@]}"; do
    [[ ! -f "$db_dir"/"$db_file" ]] && die "Reference FASTA file $db_dir/$db_file not found"
    ref_args+=$(printf -- '--ref %q ' "$db_dir"/"$db_file")
done

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Sample ID:                                $sample_id"
echo "R1 input FASTQ:                           $R1"
echo "R2 input FASTQ:                           $R2"
echo "Output dir:                               $outdir"
echo "rRNA database dir:                        $db_dir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$R1" "$R2"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Remove the kvdb dir if it already exists (SortMeRNA will error out otherwise)
[[ -d "$outdir_sample"/kvdb ]] && rm -rf "$outdir_sample"/kvdb

# Run the tool
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    $ref_args \
    --reads "$R1" \
    --reads "$R2" \
    --num_alignments 1 \
    --paired_in \
    --out2 \
    --fastx \
    --aligned "$mapped_prefix" \
    --other "$unmapped_prefix" \
    --workdir "$outdir_sample" \
    --threads "$threads" \
    $more_opts

#? --paired_in        => Flags the paired-end reads as aligned, when either of them is aligned
#? --out2             => Output paired reads into separate files
#? --num_alignments 1 => Outputs best alignment only, following the nf-core/rnaseq workflow

# Move & rename files
log_time "Moving output files..."
mv -v "$mapped_prefix"_fwd.fq.gz "$R1_mapped"
mv -v "$mapped_prefix"_rev.fq.gz "$R2_mapped"
mv -v "$unmapped_prefix"_fwd.fq.gz "$R1_unmapped"
mv -v "$unmapped_prefix"_rev.fq.gz "$R2_unmapped"
mv -v "$outdir_sample"/mapped/"$sample_id"*log "$LOG_DIR"
rmdir "$outdir_sample"/mapped "$outdir_sample"/unmapped

# Quantify mapping success (number of read pairs = number of R1 reads)
n_mapped=$(zcat "$R1_mapped" | awk 'END {print NR / 4}')
n_unmapped=$(zcat "$R1_unmapped" | awk 'END {print NR / 4}')
pct=$(awk -v m="$n_mapped" -v u="$n_unmapped" 'BEGIN {t = m + u; if (t > 0) printf "%.2f", m / t * 100; else print "NA"}')
log_time "Number of read pairs mapped/unmapped, and % mapped:"
echo -e "sample\tn_mapped\tn_unmapped\tpct_mapped\n$sample_id\t$n_mapped\t$n_unmapped\t$pct"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
ls -lh "$R1_mapped" "$R2_mapped" "$R1_unmapped" "$R2_unmapped"
final_reporting
