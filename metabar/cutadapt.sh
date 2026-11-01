#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=cutadapt
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Run Cutadapt to remove (metabarcoding) PRIMERS for one FASTQ file
(single-end) or a pair of FASTQ files (paired-end).
The script will also compute and use the reverse complements of the specified primers."
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=cutadapt
TOOL_NAME=Cutadapt
TOOL_DOCS=https://cutadapt.readthedocs.io/en/stable
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container                  # 'conda' / 'container' / 'none'
container_url=oras://community.wave.seqera.io/library/cutadapt:5.2--7e96173061760bf9
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
single_end=false                # Assume that reads are paired-end
discard_untrimmed=true          # Remove untrimmed (= no primer) reads
save_untrimmed=false            # Save untrimmed reads to separate files
pair_filter=any                 # Read removal strategy for paired-end sequences
overlap=10                      # Minimum primer-to-read overlap length for adapter removal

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
      sbatch $0 -i data/sample1_R1.fastq.gz -o results/cutadapt -f GAGTGYCAGCMGCCGCGGTAA -r ACGGACTACNVGGGTWTCTAAT
  - Using a file with multiple primer sequences:
      sbatch $0 -i data/sample1_R1.fastq.gz -o results/cutadapt --primer_file metadata/primers.txt

REQUIRED OPTIONS:
  -i/--R1             <file>  Input R1 FASTQ/FASTA file (may be gzipped)
                              (R2 filename will be inferred for paired-end)
  -o/--outdir         <dir>   Output dir (will be created if needed)

You also have to specify primers, and there are two ways of doing so:
(1) with '-f' and '-r': e.g. '-f GAGTGYCAGCMGCCGCGGTAA -r ACGGACTACNVGGGTWTCTAAT'
(2) with '--primer_file' (use the latter if you have multiple primer pairs)
In either case, the script will also compute and use the reverse complements of
the specified primers.

  -f/--primer_f       <str>   Forward primer sequence (must combine with '-r')
  -r/--primer_r       <str>   Reverse primer sequence (must combine with '-f')
  --primer_file       <file>  File with primer sequences, one pair per line,
                              separated by a space (*alternative* to -f & -r)

OTHER KEY OPTIONS:
  --single_end                Sequences are single-end                          [default: $single_end]
  --overlap           <int>   Minimum overlap length for adapter removal        [default: $overlap]
  --keep_untrimmed            Keep untrimmed sequences                          [default: discard these]
                              (i.e. sequences without the specified primers)
  --save_untrimmed            Save untrimmed sequences to separate file(s)
  --pair_filter       <str>   Read removal strategy for paired-end sequences:   [default: $pair_filter]
                              - 'any':  remove read pair if either read does not
                                        contain the primer
                              - 'both': remove read pair only if both reads do
                                        not contain the primer
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/<input file name(s)>   - Primer-trimmed FASTQ file(s)
  <outdir>/untrimmed/             - Untrimmed sequences (with --save_untrimmed)
  <outdir>/logs/<sample>_log.txt  - The Cutadapt report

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
  --container_url     <str>   URL/URI to download a container from              [default (if any): $container_url]
  --container_dir     <str>   Dir to download a container to                    [default: $container_dir]
  --container_path    <file>  Local container image file ('.sif') to use        [default (if any): $container_path]
  --conda_path        <dir>   Full path to a Conda environment to use           [default (if any): $conda_path]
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

# Reverse-complement a (possibly IUPAC-ambiguous) DNA sequence
revcomp() {
    echo "$1" | tr 'ATCGYRKMBDHVatcgyrkmbdhv' 'TAGCRYMKVHDBtagcrymkvhdb' | rev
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
R2=
outdir=
untrimmed_opt=
primer_f=
primer_r=
primer_file=
primer_opt=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --R1 )         check_val "$1" "${2:-}"; shift; R1=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -f | --primer_f )   check_val "$1" "${2:-}"; shift; primer_f=$1 ;;
        -r | --primer_r )   check_val "$1" "${2:-}"; shift; primer_r=$1 ;;
        --primer_file )     check_val "$1" "${2:-}"; shift; primer_file=$1 ;;
        --pair_filter )     check_val "$1" "${2:-}"; shift; pair_filter=$1 ;;
        --overlap )         check_val "$1" "${2:-}"; shift; overlap=$1 ;;
        --keep_untrimmed )  discard_untrimmed=false ;;
        --save_untrimmed )  save_untrimmed=true ;;
        --single_end )      single_end=true ;;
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
[[ -z "$primer_file" && ( -z "$primer_f" || -z "$primer_r" ) ]] &&
    die "Specify primers with both -f and -r, or with --primer_file" "$all_opts"
[[ -n "$primer_file" && ( -n "$primer_f" || -n "$primer_r" ) ]] &&
    die "Specify primers with EITHER -f and -r OR --primer_file, not both" "$all_opts"
[[ -n "$primer_file" && ! -f "$primer_file" ]] && die "Primer file $primer_file not found"
[[ "$pair_filter" != "any" && "$pair_filter" != "both" ]] &&
    die "--pair_filter should be 'any' or 'both' but is '$pair_filter'" "$all_opts"

# Infer file names from the R1 file name
indir=$(dirname "$R1")
R1_filename=$(basename "$R1")
[[ "$(realpath "$indir")" == "$(realpath -m "$outdir")" ]] &&
    die "Input dir should not be the same as output dir ($indir)"

# The extension, e.g. '.fastq.gz'
file_ext=$(echo "$R1_filename" | sed -nE 's/.*(\.(fastq|fq|fasta|fa)(\.gz)?)$/\1/p')
[[ -z "$file_ext" ]] && die "Can't recognize the extension of $R1_filename (expected .fastq/.fq/.fasta/.fa, optionally with .gz)"

# The R1 suffix (e.g. '_R1') and the sample ID (name without the suffix and anything following it)
R1_base=$(basename "$R1_filename" "$file_ext")
R1_suffix=$(echo "$R1_base" | sed -E 's/.*(_R?1)_?[[:digit:]]*$/\1/')
[[ "$R1_suffix" == "$R1_base" ]] && die "Can't find the R1 suffix (e.g. '_R1') in file name $R1_filename"
sample_id=$(echo "$R1_base" | sed -E "s/${R1_suffix}_?[[:digit:]]*$//")

if [[ "$single_end" == false ]]; then
    log_time "Assuming that reads are paired-end: inferring the R2 filename..."
    R2_suffix=${R1_suffix/1/2}
    R2="$indir"/${R1_filename/$R1_suffix/$R2_suffix}
    R2_filename=$(basename "$R2")
    [[ ! -f "$R2" ]] && die "Input file $R2 not found"
fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

# Build the options for dealing with untrimmed reads
if [[ "$save_untrimmed" == true ]]; then
    mkdir -p "$outdir"/untrimmed
    untrimmed_R1="$outdir"/untrimmed/"${R1_base}_untrimmed${file_ext}"
    untrimmed_opt="--untrimmed-output $(printf '%q' "$untrimmed_R1")"

    if [[ "$single_end" == false ]]; then
        untrimmed_R2="$outdir"/untrimmed/"${R2_filename%"$file_ext"}_untrimmed${file_ext}"
        untrimmed_opt+=" --untrimmed-paired-output $(printf '%q' "$untrimmed_R2")"
    fi
elif [[ "$discard_untrimmed" == true ]]; then
    untrimmed_opt="--discard-untrimmed"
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
echo "Input (R1) FASTQ file:                    $R1"
[[ "$single_end" == false ]] && echo "Input R2 FASTQ file:                      $R2"
echo "Output dir:                               $outdir"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
echo "Minimum overlap between primer and read:  $overlap"
echo "Remove untrimmed reads from main output:  $discard_untrimmed"
echo "Save untrimmed reads to separate files:   $save_untrimmed"
echo "Pair-filter option:                       $pair_filter"
echo "Is the input single-end?                  $single_end"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lh "$R1"
[[ "$single_end" == false ]] && ls -lh "$R2"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               DEFINE PRIMERS
# ==============================================================================
# Build the Cutadapt option for one primer pair: linked adapters, with the reverse
# complement of the other primer at the 3' end (-a for R1, -A for R2)
make_primer_opt() {
    local f=$1 r=$2
    if [[ "$single_end" == false ]]; then
        echo "-a $f...$(revcomp "$r") -A $r...$(revcomp "$f")"
    else
        echo "-a $f...$(revcomp "$r")"
    fi
}

if [[ -z "$primer_file" ]]; then
    log_time "Using the forward and reverse primers provided as arguments to the script..."
    primer_opt=$(make_primer_opt "$primer_f" "$primer_r")

    # Report
    log_time "Primer sequences:"
    echo "Forward primer (-f):              $primer_f"
    echo "Reverse primer (-r):              $primer_r"
    echo "Forward primer - rev. comp.:      $(revcomp "$primer_f")"
    echo "Reverse primer - rev. comp.:      $(revcomp "$primer_r")"
    echo "Primer option:                    $primer_opt"
else
    log_time "Using primer file $primer_file to read primers..."
    i=0

    # Read primer pairs: skip blank lines, remove any carriage returns,
    # and also read a last line that has no trailing newline
    while read -r primer_f primer_r || [[ -n "$primer_f" ]]; do
        primer_f=${primer_f//$'\r'/}
        primer_r=${primer_r//$'\r'/}
        [[ -z "$primer_f" ]] && continue
        [[ -z "$primer_r" ]] && die "Primer file $primer_file: no reverse primer on the line with $primer_f"
        i=$((i+1))

        primer_opt_one=$(make_primer_opt "$primer_f" "$primer_r")
        primer_opt+=" $primer_opt_one"

        # Report
        log_time "PRIMER PAIR NUMBER $i"
        echo "Forward primer (-f):              $primer_f"
        echo "Reverse primer (-r):              $primer_r"
        echo "Forward primer - rev. comp.:      $(revcomp "$primer_f")"
        echo "Reverse primer - rev. comp.:      $(revcomp "$primer_r")"
        echo "Primer option:                    $primer_opt_one"
        primer_f=
    done <"$primer_file"

    [[ "$i" -eq 0 ]] && die "No primers found in primer file $primer_file"
    log_time "Full primer option:                    $primer_opt"
fi

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Options and files that only apply to paired-end data
out_R1="$outdir"/"$R1_filename"
paired_opt=
R2_arg=
if [[ "$single_end" == false ]]; then
    out_R2="$outdir"/"$R2_filename"
    paired_opt="--paired-output $(printf '%q' "$out_R2") --pair-filter=$pair_filter"
    R2_arg=$(printf '%q' "$R2")
fi

# Run the tool
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    $primer_opt \
    --output "$(printf '%q' "$out_R1")" \
    $paired_opt \
    --overlap "$overlap" \
    $untrimmed_opt \
    --cores "$threads" \
    $more_opts \
    "$(printf '%q' "$R1")" $R2_arg \
    2>&1 | tee "$LOG_DIR"/"$sample_id"_log.txt

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/"$sample_id"* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
