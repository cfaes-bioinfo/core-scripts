#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=24:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=mitohifi
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Assemble and annotate a mitochondrial genome from PacBio HiFi reads (or assembled contigs) with MitoHiFi"
SCRIPT_VERSION="2026-11-27"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=mitohifi.py
TOOL_NAME=MitoHiFi
TOOL_DOCS="https://github.com/marcelauliano/MitoHiFi/wiki"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
# NOTE: MitoHiFi can't be fully Conda-installed (conflicting Python versions among
#       its dependencies). The Conda env only has the dependencies, and MitoHiFi
#       itself is run from a git clone. MitoFinder, which MitoHiFi calls, needs
#       Python 2.7 and is in a separate Conda env, whose bin/ is appended to PATH.
#       The clone is on a 'local-fixes' branch with four fixes:
#       - createCoveragePlot.py: skip the representative contig when it is the same
#         sequence as final_mitogenome. The duplicate FASTA header otherwise makes
#         samtools fail, while minimap2 hangs indefinitely (the job keeps running).
#       - parallel_annotation.py: run MitoFinder with '-t arwen', because the
#         bioconda MitoFinder package lacks the default mitfi tRNA annotator.
#       - mitohifi.py, parallel_annotation.py: surface errors in worker processes.
#       - parallel_annotation.py: skip a contig without the reference tRNA (tRNA-Phe)
#         at the rotation step, instead of crashing on an unset variable.
#       Installation:
#         git clone https://github.com/marcelauliano/MitoHiFi.git mitohifi_3.2.3-repo
#         micromamba env create -p mitohifi_3.2.3 -f mitohifi_3.2.3-repo/environment/mitohifi_env.yml \
#             --channel-priority flexible
#         micromamba install -p mitohifi_3.2.3 -c bioconda -c conda-forge blast --channel-priority flexible
#         micromamba env create -p mitofinder_1.4.1 -c bioconda -c conda-forge mitofinder=1.4.1 \
#             --channel-priority flexible
#         In mitofinder_1.4.1/bin: 'touch install.sh.ok', download Mitofinder.config
#         from the MitoFinder v1.4.1 repo, and set 'blastfolder' to that bin dir
#         and 'arwenfolder = installed'.
env_type=conda              # 'conda' / 'container' / 'none'
conda_path=/fs/ess/PAS0471/conda/mitohifi_3.2.3
container_url=
container_dir="$HOME/containers"
container_path=
mitohifi_repo=/fs/ess/PAS0471/conda/mitohifi_3.2.3-repo
mitofinder_conda_path=/fs/ess/PAS0471/conda/mitofinder_1.4.1

# Defaults - tool parameters
mode=reads                  # 'reads' (MitoHiFi -r) or 'contigs' (MitoHiFi -c)
genetic_code=2              # -o: NCBI genetic code; 2 = vertebrate mitochondrial
species=                    # Species name to find a related mitogenome for
min_length=16000            # Minimum length of the related mitogenome to fetch
ref_fasta=                  # -f: related mitogenome FASTA (skips the lookup)
ref_gb=                     # -g: related mitogenome GenBank file (skips the lookup)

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
  - MitoHiFi needs the mitogenome of a related species as a reference. If
    --ref_fasta and --ref_gb are not given, the script downloads one from NCBI
    with MitoHiFi's 'findMitoReference.py', based on --species. Use the most
    closely related species or genus name you can.
  - A HiFi assembly usually contains the mitogenome as a high-coverage circular
    contig, often with multiple copies in tandem. Remove that contig from the
    nuclear assembly.
  - The default genetic code (2) is for vertebrates; change --genetic_code for
    other groups.
  - The default Conda install runs a MitoHiFi clone with four local fixes,
    including one for a hang in the coverage step and one for a crash
    when a candidate contig lacks tRNA-Phe. A container with the
    upstream version can be used with --env_type container, but does not have
    these fixes. See the comments at the top of this script.

USAGE / EXAMPLE COMMANDS:
  - From reads, letting the script fetch a related mitogenome:
      sbatch $0 -i data/hifi_reads.fastq.gz -o results/mitohifi --species 'Genus species'
  - From an assembled contig, with a reference you already have:
      sbatch $0 -i mito_contig.fasta -o results/mitohifi --mode contigs \\
          --ref_fasta ref.fasta --ref_gb ref.gb

REQUIRED OPTIONS:
  -i/--infile         <file>  Input FASTQ with HiFi reads (--mode reads),
                              or FASTA with contigs (--mode contigs)
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --species           <str>   Species name to find a related mitogenome for
                              (not needed if --ref_fasta and --ref_gb are given)

OTHER KEY OPTIONS:
  --mode              <str>   'reads' or 'contigs'                              [default: $mode]
  --genetic_code      <int>   NCBI genetic code ('-o')                          [default: $genetic_code]
  --min_length        <int>   Minimum length of the related mitogenome          [default: $min_length]
  --ref_fasta         <file>  Related mitogenome FASTA ('-f')                   [default: fetched by findMitoReference.py]
  --ref_gb            <file>  Related mitogenome GenBank file ('-g')            [default: fetched by findMitoReference.py]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  <outdir>/final_mitogenome.fasta  - The assembled mitogenome
  <outdir>/final_mitogenome.gb     - Its annotation
  <outdir>/contigs_stats.tsv       - Stats for each candidate mito contig found
  Alongside those, '<outdir>/logs' will contain:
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
  --conda_path        <dir>   Conda env with MitoHiFi's dependencies            [default: ${conda_path:-none}]
  --mitohifi_repo     <dir>   Git clone of MitoHiFi, used with --env_type conda [default: $mitohifi_repo]
  --mitofinder_conda_path <dir> Conda env with MitoFinder, used with
                              --env_type conda                                  [default: $mitofinder_conda_path]
  -h/--help                   Print this help message
  -v/--version                Print script and $TOOL_NAME versions

TOOL DOCUMENTATION: $TOOL_DOCS
"
}

# Set TOOL_BINARY/FIND_REF to the way MitoHiFi has to be called.
# In a container, mitohifi.py/findMitoReference.py are on the PATH. With Conda,
# they are run with 'python' from the git clone, with PYTHONPATH set so that
# mitohifi.py's imports of its sibling modules work.
set_mitohifi_binaries() {
    if [[ "$env_type" == "conda" ]]; then
        [[ ! -d "$mitohifi_repo" ]] &&
            die "MitoHiFi repo dir not found: $mitohifi_repo (see --mitohifi_repo)" "$all_opts"
        export PYTHONPATH="$mitohifi_repo/src${PYTHONPATH:+:$PYTHONPATH}"
        TOOL_BINARY="python $mitohifi_repo/src/mitohifi.py"
        VERSION_COMMAND="$TOOL_BINARY --version"
        FIND_REF="python $mitohifi_repo/src/findMitoReference.py"

        [[ ! -d "$mitofinder_conda_path" ]] &&
            die "MitoFinder Conda env not found: $mitofinder_conda_path (see --mitofinder_conda_path)" "$all_opts"
        export PATH="$PATH:$mitofinder_conda_path/bin"
    else
        FIND_REF="${CONTAINER_PREFIX:-} findMitoReference.py"
    fi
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
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --mode )            check_val "$1" "${2:-}"; shift; mode=$1 ;;
        --species )         check_val "$1" "${2:-}"; shift; species=$1 ;;
        --genetic_code )    check_val "$1" "${2:-}"; shift; genetic_code=$1 ;;
        --min_length )      check_val "$1" "${2:-}"; shift; min_length=$1 ;;
        --ref_fasta )       check_val "$1" "${2:-}"; shift; ref_fasta=$1 ;;
        --ref_gb )          check_val "$1" "${2:-}"; shift; ref_gb=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )        check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )      check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --mitohifi_repo )   check_val "$1" "${2:-}"; shift; mitohifi_repo=$1 ;;
        --mitofinder_conda_path ) check_val "$1" "${2:-}"; shift; mitofinder_conda_path=$1 ;;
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
    set_mitohifi_binaries
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$infile" ]] && die "No input file specified, do so with -i/--infile" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input file $infile does not exist"
[[ "$mode" != "reads" && "$mode" != "contigs" ]] &&
    die "--mode should be 'reads' or 'contigs' but is '$mode'" "$all_opts"

# Either both reference files, or neither (in which case --species is needed)
if [[ -n "$ref_fasta" || -n "$ref_gb" ]]; then
    [[ -z "$ref_fasta" || -z "$ref_gb" ]] &&
        die "--ref_fasta and --ref_gb must be given together" "$all_opts"
    [[ ! -f "$ref_fasta" ]] && die "Reference FASTA $ref_fasta does not exist"
    [[ ! -f "$ref_gb" ]] && die "Reference GenBank file $ref_gb does not exist"
    fetch_ref=false
else
    [[ -z "$species" ]] &&
        die "Specify either --species, or both --ref_fasta and --ref_gb" "$all_opts"
    fetch_ref=true
fi

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: MitoHiFi writes its output into the working dir, so this script cd's into
#       the output dir. Every path given to the tool therefore has to be absolute.
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
infile=$(realpath "$infile")
[[ "$fetch_ref" == false ]] && ref_fasta=$(realpath "$ref_fasta") && ref_gb=$(realpath "$ref_gb")
outdir_abs=$(realpath "$outdir")
REF_DIR="$outdir_abs"/related_mito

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
echo "Input type ('--mode'):                    $mode"
echo "Output dir:                               $outdir_abs"
echo "Genetic code:                             $genetic_code"
if [[ "$fetch_ref" == true ]]; then
    echo "Species to find a relative for:           $species"
    echo "Min. length of related mitogenome:        $min_length"
else
    echo "Related mitogenome FASTA:                 $ref_fasta"
    echo "Related mitogenome GenBank file:          $ref_gb"
fi
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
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
set_mitohifi_binaries

# Fetch a related mitogenome, unless one was provided
if [[ "$fetch_ref" == true ]]; then
    log_time "Fetching the closest published mitogenome to '$species' from NCBI..."
    mkdir -p "$REF_DIR"
    runstats $FIND_REF \
        --species "$species" \
        --outfolder "$REF_DIR" \
        --min_length "$min_length"

    ref_fasta=$(find "$REF_DIR" -maxdepth 1 -name "*.fasta" | awk 'NR == 1')
    ref_gb=$(find "$REF_DIR" -maxdepth 1 -name "*.gb" | awk 'NR == 1')
    [[ -z "$ref_fasta" || -z "$ref_gb" ]] &&
        die "findMitoReference.py did not produce a FASTA and a GenBank file in $REF_DIR"

    log_time "Using this related mitogenome:"
    ls -lh "$ref_fasta" "$ref_gb"
    echo "  Header: $(awk 'NR == 1' "$ref_fasta")"
fi

# Run MitoHiFi from inside the output dir, since it writes to the working dir
cd "$outdir_abs"
log_time "Running $TOOL_NAME from within $PWD..."

if [[ "$mode" == "reads" ]]; then
    input_opt="-r $(printf '%q' "$infile")"
else
    input_opt="-c $(printf '%q' "$infile")"
fi

eval runstats "$TOOL_BINARY" \
    $input_opt \
    -f "$(printf '%q' "$ref_fasta")" \
    -g "$(printf '%q' "$ref_gb")" \
    -t "$threads" \
    -o "$genetic_code" \
    $more_opts

# Report the length of the assembled mitogenome and the candidate contigs
if [[ -f final_mitogenome.fasta ]]; then
    log_time "Assembled mitogenome:"
    awk '/^>/ { name = substr($0, 2); next } { len += length($0) }
         END { printf "  %s\n  Length: %d bp\n", name, len }' final_mitogenome.fasta
else
    log_time "WARNING: no 'final_mitogenome.fasta' was produced - check the log above"
fi

[[ -f contigs_stats.tsv ]] && log_time "Stats for the candidate mito contigs:" && cat contigs_stats.tsv

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
ls -lhd "$outdir_abs"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir_abs"
final_reporting
