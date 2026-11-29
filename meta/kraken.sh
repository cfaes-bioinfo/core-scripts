#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=30
#SBATCH --mem=100G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=kraken
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run Kraken2 to assign taxonomy to sequences in a FASTA/FASTQ/pair of FASTQ file(s)"
SCRIPT_VERSION="2026-11-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=kraken2
TOOL_NAME=Kraken2
TOOL_DOCS=https://github.com/DerrickWood/kraken2
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# NOTE: Kraken2 needs 'gzip' to read gzipped input, so the container has it too
container_url=oras://community.wave.seqera.io/library/kraken2_gzip:77ed50c382cc24c4
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=/fs/ess/PAS0471/conda/kraken_2.1.6

# Defaults - tool parameters
min_conf=0.15                       # Following https://www.microbiologyresearch.org/content/journal/mgen/10.1099/mgen.0.000949
min_hitgroups=3                     # Following https://www.nature.com/articles/s41596-022-00738-y
write_classif=false                 # Don't write output file(s) with classified reads
write_unclassif=false               # Don't write output file(s) with unclassified reads
use_ram=true                        # Load Kraken db into memory
single_end=false                    # Assume paired-end reads, if the input is FASTQ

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
      sbatch $0 -i data/S1_R1.fastq.gz -o results/kraken --db /fs/ess/PAS0471/refdata/kraken/2025-07/standard
  - Also write the classified reads to FASTQ files:
      sbatch $0 -i data/S1_R1.fastq.gz -o results/kraken --db /fs/ess/PAS0471/refdata/kraken/2025-07/standard --classified-out

REQUIRED OPTIONS:
  -i/--infile         <file>  Input sequence file (FASTA, single-end FASTQ, or
                              R1 from paired-end FASTQ)
                                - If an R1 paired-end FASTQ file is provided,
                                  the name of the R2 file will be inferred
                                - FASTA files should be unzipped; FASTQ files
                                  should be gzipped
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --db                <dir>   Directory with an existing Kraken database
                                - A few databases are available at:
                                  /fs/ess/PAS0471/refdata/kraken
                                - Kraken databases can be downloaded from:
                                  https://benlangmead.github.io/aws-indexes/k2
                                  (see 'core-scripts/meta/kraken-download.sh')
                                - Or use 'core-scripts/meta/kraken-build.sh'
                                  to create a database

OTHER KEY OPTIONS:
  --confidence        <num>   Confidence required for assignment:               [default: $min_conf]
                              number between 0 and 1
  --min-hit-groups    <int>   Min. nr of hit groups required for an assignment  [default: $min_hitgroups]
  --memory-mapping            Don't load the full database into RAM memory      [default: load into memory]
                                - Considerably slower, but useful/needed with
                                  very large databases
  --classified-out            Write 'classified' sequences to file in           [default: don't write]
                              '<outdir>/classified'
                              (zipping/renaming only implemented for PE FASTQ)
  --unclassified-out          Write 'unclassified' sequences to file in         [default: don't write]
                              '<outdir>/unclassified'
                              (zipping/renaming only implemented for PE FASTQ)
  --single-end                FASTQ files are single-end                        [default: paired-end]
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
infile=
R1_in= && R2_in=
outdir=
db=
conf_opt=
hitgroup_opt=
classif_opt=
unclassif_opt=
mem_opt=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --db | --db-dir )   check_val "$1" "${2:-}"; shift; db=$1 ;;
        --confidence )      check_val "$1" "${2:-}"; shift; min_conf=$1 ;;
        --min-hit-groups )  check_val "$1" "${2:-}"; shift; min_hitgroups=$1 ;;
        --single-end )      single_end=true ;;
        --classified-out )  write_classif=true ;;
        --unclassified-out ) write_unclassif=true ;;
        --memory-mapping )  use_ram=false ;;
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
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "$db" ]] && die "No Kraken database dir specified, do so with --db" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ ! -d "$db" ]] && die "Kraken database dir $db does not exist"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Build tool options
[[ "$use_ram" == false ]] && mem_opt="--memory-mapping "
[[ -n "$min_conf" ]] && conf_opt="--confidence $min_conf "
[[ -n "$min_hitgroups" ]] && hitgroup_opt="--minimum-hit-groups $min_hitgroups "

# Make sure input file argument is correct based on file type
if [[ "$infile" =~ \.fa?s?t?q.gz$ ]]; then
    R1_in="$infile"
    R1_basename=$(basename "$R1_in" | sed -E 's/\.fa?s?t?q\.gz//')
    R1_suffix=$(echo "$R1_basename" | sed -E 's/.*(_R?[12]).*/\1/')

    if [[ "$single_end" == false ]]; then
        file_type=pe
        R2_suffix=${R1_suffix/1/2}
        R2_in=$(echo "$R1_in" | sed -E "s/${R1_suffix}([._])/${R2_suffix}\1/")

        sample_id=${R1_basename/"$R1_suffix"/}
        infile_opt="--gzip-compressed --paired $R1_in $R2_in"

        [[ ! -f "$R2_in" ]] && die "R2 file ($R2_in) does not exist"
        [[ "$R1_in" == "$R2_in" ]] && die "R1 file ($R1_in) is the same as R2 file ($R2_in)"

        if [[ "$write_classif" == true ]]; then
            classif_opt="--classified-out $outdir/classified/$sample_id#.fastq "
        fi
        if [[ "$write_unclassif" == true ]]; then
            unclassif_opt="--unclassified-out $outdir/unclassified/$sample_id#.fastq "
        fi
    else
        file_type=se
        sample_id=$R1_basename
        infile_opt="--gzip-compressed $R1_in"

        if [[ "$write_classif" == true ]]; then
            classif_opt="--classified-out $outdir/classified/$sample_id.fastq "
        fi
        if [[ "$write_unclassif" == true ]]; then
            unclassif_opt="--unclassified-out $outdir/unclassified/$sample_id.fastq "
        fi

    fi
elif [[ "$infile" =~ \.fn?a?s?t?a$ ]]; then
    file_type=fasta
    infile_basename=$(basename "$infile")
    sample_id=${infile_basename%%.*}
    infile_opt="$infile"

    if [[ "$write_classif" == true ]]; then
        classif_opt="--classified-out $outdir/classified/$sample_id.fa "
    fi
    if [[ "$write_unclassif" == true ]]; then
        unclassif_opt="--unclassified-out $outdir/unclassified/$sample_id.fa "
    fi
else
    die "Unknown input file type"
fi

# Define output text files
outfile_main="$outdir"/"$sample_id".main.txt
outfile_report="$outdir"/"$sample_id".report.txt

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input file type:                          $file_type"
echo "Sample ID (inferred):                     $sample_id"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Kraken database dir:                      $db"
echo "Write classified reads?                   $write_classif"
echo "Write unclassified reads?                 $write_unclassif"
[[ -n $min_conf ]] && echo "Minimum confidence:                       $min_conf"
[[ -n $min_hitgroups ]] && echo "Minimum nr of hit groups:                 $min_hitgroups"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
[[ -n $R1_in ]] && ls -lh "$R1_in"
[[ -n $R2_in ]] && ls -lh "$R2_in"
[[ -z $R1_in && -n $infile ]] && ls -lh "$infile"
log_time "Listing the k2d database file(s):"
ls -lh "$db"/*k2d
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Create output dirs
[[ "$write_classif" = true ]] && mkdir -p "$outdir"/classified
[[ "$write_unclassif" = true ]] && mkdir -p "$outdir"/unclassified

# Run Kraken
log_time "Running $TOOL_NAME..."
runstats $TOOL_BINARY \
    ${more_opts}--threads "$threads" \
    ${mem_opt}${hitgroup_opt}${conf_opt}--report-minimizer-data \
    ${classif_opt}--db "$db" \
    ${unclassif_opt}--report "$outfile_report" \
    ${infile_opt}> "$outfile_main"

# Kraken2 exits with status 0 even when it has read no sequences at all,
# so check that it produced output
[[ ! -s "$outfile_main" ]] &&
    die "$TOOL_NAME did not classify any sequences - its output file $outfile_main is empty"

# Rename and zip FASTQ files - only implemented for PE FASTQ
if  [[ "$file_type" = "pe" ]]; then
    if [[ "$write_classif" = true ]]; then
        log_time "Zipping FASTQ files with classified reads..."
        mv "$outdir"/classified/"$sample_id"_1.fastq "$outdir"/classified/"$sample_id"_R1.fastq
        gzip -f "$outdir"/classified/"$sample_id"_R1.fastq

        mv "$outdir"/classified/"$sample_id"_2.fastq "$outdir"/classified/"$sample_id"_R2.fastq
        gzip -f "$outdir"/classified/"$sample_id"_R2.fastq
    fi
    if [[ "$write_unclassif" = true ]]; then
        log_time "Zipping FASTQ files with unclassified reads..."
        mv "$outdir"/unclassified/"$sample_id"_1.fastq "$outdir"/unclassified/"$sample_id"_R1.fastq
        gzip -f "$outdir"/unclassified/"$sample_id"_R1.fastq

        mv "$outdir"/unclassified/"$sample_id"_2.fastq "$outdir"/unclassified/"$sample_id"_R2.fastq
        gzip -f "$outdir"/unclassified/"$sample_id"_R2.fastq
    fi
fi

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing the Kraken output reports:"
ls -lh "$outfile_main" "$outfile_report"
final_reporting
