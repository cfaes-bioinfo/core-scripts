#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=3:00:00
#SBATCH --cpus-per-task=16
#SBATCH --mem=100G
#SBATCH --mail-type=END,FAIL
#SBATCH --job-name=star
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Align RNAseq reads to a STAR genome/transcriptome index with STAR
NOTE: STAR is run with several non-default settings, check this script's code for details."
SCRIPT_VERSION="2026-11-01"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=STAR
TOOL_NAME=STAR
TOOL_DOCS="https://github.com/alexdobin/STAR, https://github.com/alexdobin/STAR/blob/master/doc/STARmanual.pdf"
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generic
env_type=container          # 'conda' / 'container' / 'none'
# Container with STAR v. 2.7.11b and samtools v. 1.23.1
container_url=oras://community.wave.seqera.io/library/samtools_star:952fa4513a08d418
container_dir="$HOME/containers" # Where to download a container to (if needed)
container_path=             # Full path to a pre-downloaded container image
conda_path=                 # Full path to a Conda environment to use

# Defaults - tool parameters
# SEE THE STAR COMMAND BELOW FOR SEVERAL HARDCODED PARAMETERS
quantmode_opt="--quantMode TranscriptomeSAM"
max_map=20
sort_bam=samtools
index_bam=false
output_unmapped=false && unmapped_opt=
single_end=false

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
  - Basic usage example (loop over samples with the same output dir):
      sbatch $0 -i data/fastq/S01_R1.fastq.gz -o results/star -r refdata/star_index --annot ref.gtf
  - Pass extra options to $TOOL_NAME (note the quoting):
      sbatch $0 -i data/fastq/S01_R1.fastq.gz -o results/star -r refdata/star_index --annot ref.gtf \\
          --more_opts \"--outSAMmapqUnique 60\"

REQUIRED OPTIONS:
  -r/--index_dir      <dir>   Input STAR reference genome index dir
                              (First create index with 'core-scripts/rnaseq/star_index.sh')
  -o/--outdir         <dir>   BAM output dir (will be created if needed)
  --annot             <file>  Ref. annotation file (GFF/GTF - GTF preferred)
                              NOTE: If you don't have or want to use an annotation file,
                              omit this option *and* use the option '--no_transcriptome'.

  To specify the input reads, use one of the following options:
  -i/--R1             <file>  Input gzipped (R1) FASTQ file (R2 name inferred unless '--single_end')
  --fofn              <file>  A File of File Names (FOFN), one line per input file (not for >1 sample)

OTHER KEY OPTIONS:
  --no_transcriptome          Don't use '--quantMode TranscriptomeSAM'      [default: use it for Salmon]
  --output_unmapped           Output unmapped reads as FASTQ                [default: don't output]
  --R2                <file>  Input R2 FASTQ file (for non-standard naming) [default: infer from R1]
  --single_end                FASTQ files are single-end                    [default: $single_end]
  --sort              <str>   'false', 'star', or 'samtools'                [default: $sort_bam]
  --index_bam                 Index the output BAM file with samtools       [default: $index_bam]
  --max_map           <int>   Max. nr. of mapping locations for a read      [default: $max_map]
  --intron_min        <int>   Min. intron size                              [default: STAR default]
  --intron_max        <int>   Max. intron size                              [default: STAR default]
  --more_opts         <str>   Quoted string with one or more additional options
                              for $TOOL_NAME

OUTPUT:
  - '<outdir>/bam' will contain the BAM file(s) for all samples
  - '<outdir>/star_logs' will contain STAR's own log files
  - '<outdir>/logs/<sample_id>' will contain, for each sample:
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
R1_in= && R2_in= && fofn=
declare -a infiles
index_dir=
annot=
intron_min=
intron_max=
outdir=
more_opts=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o | --outdir )         check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        -i | --R1 )             check_val "$1" "${2:-}"; shift; R1_in=$1 ;;
        --R2 )                  check_val "$1" "${2:-}"; shift; R2_in=$1 ;;
        --fofn )                check_val "$1" "${2:-}"; shift; fofn=$1 ;;
        -r | --index_dir )      check_val "$1" "${2:-}"; shift; index_dir=$1 ;;
        -a | --annot )          check_val "$1" "${2:-}"; shift; annot=$1 ;;
        --max_map )             check_val "$1" "${2:-}"; shift; max_map=$1 ;;
        --intron_min )          check_val "$1" "${2:-}"; shift; intron_min=$1 ;;
        --intron_max )          check_val "$1" "${2:-}"; shift; intron_max=$1 ;;
        --output_unmapped )     output_unmapped=true ;;
        --no_transcriptome )    quantmode_opt= ;;
        --index_bam )           index_bam=true ;;
        --sort )                check_val "$1" "${2:-}"; shift; sort_bam=$1 ;;
        --single_end )          single_end=true ;;
        --more_opts )           check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        --env_type )            check_val "$1" "${2:-}"; shift; env_type=$1 ;;
        --conda_path )          check_val "$1" "${2:-}"; shift; conda_path=$1 ;;
        --container_dir )       check_val "$1" "${2:-}"; shift; container_dir=$1 ;;
        --container_url )       check_val "$1" "${2:-}"; shift; container_url=$1 ;;
        --container_path )      check_val "$1" "${2:-}"; shift; container_path=$1 ;;
        -h | --help )           script_help; exit 0 ;;
        -v | --version )        version_only=true ;;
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
[[ -z "$R1_in" && -z "$fofn" ]] && die "No input FASTQ file specified, do so with -i/--R1 or --fofn" "$all_opts"
[[ -z "$index_dir" ]] && die "No index dir specified, do so with -r/--index_dir" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -n "$R1_in" && ! -f "$R1_in" ]] && die "Input file $R1_in does not exist"
[[ ! -d "$index_dir" ]] && die "Index dir $index_dir does not exist"
[[ -n "$annot" && ! -f "$annot" ]] && die "Input annotation file (-a) $annot does not exist"
[[ "$sort_bam" != "star" && "$sort_bam" != "samtools" && "$sort_bam" != "false" ]] && die "--sort should be 'false', 'star', or 'samtools', but is $sort_bam"
[[ -n "$quantmode_opt" && -z "$annot" ]] && die "No annotation file provided. Either provide one with '--annot' or use '--no_transcriptome'"

# Input files via FOFN
if [[ -n "$fofn" ]]; then
    [[ ! -f "$fofn" ]] && die "FOFN $fofn does not exist"
    mapfile -t infiles <"$fofn"
    R1_in=${infiles[0]}
    [[ ${#infiles[@]} -eq 2 ]] && R2_in=${infiles[1]}
    [[ ${#infiles[@]} -gt 2 ]] && die "FOFN should contain 1 or 2 filenames, not ${#infiles[@]}"
    [[ ! -f "$R1_in" ]] && die "Input file $R1_in does not exist"
fi

# Determine R2 file, sample ID, etc
# (e.g. 'S1_R1_001.fastq.gz' => sample ID 'S1_001', R2 file 'S1_R2_001.fastq.gz')
R1_name=$(basename "$R1_in")
R1_basename=$(echo "$R1_name" | sed -E 's/\.f(ast)?q\.gz$//')
[[ "$R1_basename" == "$R1_name" ]] && die "Input file $R1_in should have the extension .fastq.gz or .fq.gz"
fq_ext=${R1_name#"$R1_basename"}

if [[ "$single_end" == false ]]; then
    if [[ "$R1_basename" =~ ^(.*)(_R?1)([._-].*)?$ ]]; then
        sampleID=${BASH_REMATCH[1]}${BASH_REMATCH[3]}
        R2_suffix=${BASH_REMATCH[2]/1/2}
        [[ -z "$R2_in" ]] && R2_in=$(dirname "$R1_in")/${BASH_REMATCH[1]}${R2_suffix}${BASH_REMATCH[3]}"$fq_ext"
    else
        [[ -z "$R2_in" ]] && die "Can't infer the R2 file name from $R1_name: the R1 file name should contain _R1 or _1 (or provide the R2 file with --R2)"
        sampleID="$R1_basename"
    fi

    [[ ! -f "$R2_in" ]] && die "Input file R2 $R2_in does not exist"
    [[ "$R1_in" == "$R2_in" ]] && die "Input file R1 is the same as R2"
else
    R2_in=
    sampleID="$R1_basename"
fi

# Define outputs based on script parameters
outfile_prefix="$outdir/$sampleID"_
starlog_dir="$outdir"/star_logs
final_bam="$outdir"/bam/"$sampleID".bam
map2trans_bam="$outdir"/bam/"$sampleID"_map2trans.bam

# NOTE: Samples are run separately with the same outdir, so the check for results from a previous run is per sample.
#       LOG_DIR is per sample for the same reason, and is made absolute so that log paths keep resolving
#       if the script (or the tool) changes the working dir later on
[[ -e "$final_bam" ]] && log_time "WARNING: output BAM file $final_bam already exists and will be overwritten"
LOG_DIR=$(realpath -m "$outdir")/logs/"$sampleID"
mkdir -p "$LOG_DIR" "$outdir"/bam "$starlog_dir"

# Record how this script was called (and, under Slurm, which job ran it)
log_provenance "$LOG_DIR"

# Build annotation argument
annot_opt=
annot_tags=
if [[ -n "$annot" ]]; then
    annot_opt="--sjdbGTFfile $annot"
    if [[ "$annot" =~ .*\.gff3? ]]; then
        annot_tags="--sjdbGTFtagExonParentTranscript Parent"
    fi
fi

# Sorted output or not
if [[ "$sort_bam" == "star" ]]; then
    output_opt="--outSAMtype BAM SortedByCoordinate --outBAMsortingBinsN 100"
else
    output_opt="--outSAMtype BAM Unsorted"
fi

# Output unmapped reads in a FASTQ file
if [[ "$output_unmapped" == true ]]; then
    unmapped_opt="--outReadsUnmapped Fastx"
    unmapped_dir="$outdir"/unmapped
    mkdir -p "$unmapped_dir"
fi

# Other options
intron_min_opt=
intron_max_opt=
[[ -n "$intron_min" ]] && intron_min_opt="--alignIntronMin $intron_min"
[[ -n "$intron_max" ]] && intron_max_opt="--alignIntronMax $intron_max"

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Output BAM dir:                           $outdir"
echo "Input R1 FASTQ file:                      $R1_in"
[[ -n "$R2_in" ]] && echo "Input R2 FASTQ file:                      $R2_in"
echo "Are FASTQ reads single-end?               $single_end"
echo "Input STAR genome index dir:              $index_dir"
[[ -n "$annot" ]] && echo "Input annotation file:                    $annot"
echo "Output unmapped reads as FASTQ:           $output_unmapped"
echo "Max nr of alignments for a read:          $max_map"
[[ -n "$intron_min" ]] && echo "Minimum intron size:                      $intron_min"
[[ -n "$intron_max" ]] && echo "Maximum intron size:                      $intron_max"
echo "Sort the output BAM file:                 $sort_bam"
echo "Index the output BAM file:                $index_bam"
echo "Sample ID (as inferred by the script):    $sampleID"
echo "Temp dir (\$TMPDIR):                       ${TMPDIR:-<unset>}"
[[ -n $more_opts ]] && echo "Additional options for $TOOL_NAME:        $more_opts"
log_time "Listing the input file(s):"
ls -lhd "$index_dir"
ls -lh "$R1_in"
[[ -n "$R2_in" ]] && ls -lh "$R2_in"
[[ -n "$annot" ]] && ls -lh "$annot"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# Remove STAR's temp dir if it exists from a previous run (STAR will error out otherwise)
rm -rf "$outfile_prefix"_STARtmp

# Run the tool
log_time "Running $TOOL_NAME..."
eval runstats "$TOOL_BINARY" \
    --genomeDir "$index_dir" \
    --readFilesIn "$R1_in" $R2_in \
    --outFilterMultimapNmax "$max_map" \
    --outFileNamePrefix "$outfile_prefix" \
    --runThreadN "$threads" \
    --outSAMattrRGline ID:"$sampleID" SM:"$sampleID" \
    --readFilesCommand zcat \
    --twopassMode Basic \
    --outSAMstrandField intronMotif \
    --outSAMattributes NH HI AS NM MD \
    --runRNGseed 0 \
    --alignSJDBoverhangMin 1 \
    --quantTranscriptomeSAMoutput "BanSingleEnd" \
    $intron_min_opt \
    $intron_max_opt \
    $annot_opt \
    $annot_tags \
    $quantmode_opt \
    $unmapped_opt \
    $output_opt \
    $more_opts

# Sort BAM with samtools sort
# NOTE: samtools is part of the container, so it needs the container prefix (empty with Conda)
if [[ "$sort_bam" == "samtools" ]]; then
    log_time "Sorting the main BAM file with samtools sort..."
    bam_unsorted="$outfile_prefix"Aligned.out.bam
    bam_sorted="$outfile_prefix"Aligned.sortedByCoord.out.bam
    runstats ${CONTAINER_PREFIX:-} samtools sort -@ "$threads" -o "$bam_sorted" "$bam_unsorted"
    [[ -s "$bam_sorted" ]] && rm -v "$bam_unsorted"
fi

# ==============================================================================
#                           ORGANIZE THE OUTPUT
# ==============================================================================
# Move the output BAM file(s)
log_time "Moving the output BAM file(s)..."
if [[ "$sort_bam" != "false" ]]; then
    mv -v "$outfile_prefix"Aligned.sortedByCoord.out.bam "$final_bam"
else
    mv -v "$outfile_prefix"Aligned.out.bam "$final_bam"
fi
if [[ -n "$quantmode_opt" ]]; then
    mv -v "$outfile_prefix"Aligned.toTranscriptome.out.bam "$map2trans_bam"
fi

# Index the output BAM file(s)
if [[ "$index_bam" == true ]]; then
    log_time "Indexing the output BAM file(s)..."
    runstats ${CONTAINER_PREFIX:-} samtools index "$final_bam"
    [[ -n "$quantmode_opt" ]] && runstats ${CONTAINER_PREFIX:-} samtools index "$map2trans_bam"
fi

# Organize unmapped FASTQ files
if [[ "$output_unmapped" == true ]]; then
    log_time "Moving, renaming and zipping unmapped FASTQ files..."
    for oldpath in "$outfile_prefix"*Unmapped.out.mate*; do
        oldname=$(basename "$oldpath")
        newname=$(echo "$oldname" | sed -E s'/_Unmapped.out.mate([12])/_R\1.fastq.gz/')
        newpath="$unmapped_dir"/"$newname"

        # STAR writes '0:N:' in the header of both mates: fix the mate number
        log_time "Fixing FASTQ format for $oldpath and outputting $newpath..."
        [[ "$newpath" = *R1.fastq.gz ]] && sed -E 's/(^@.*) 0:N: (.*)/\1 1:N: \2/' "$oldpath" | gzip -f > "$newpath"
        [[ "$newpath" = *R2.fastq.gz ]] && sed -E 's/(^@.*) 1:N: (.*)/\1 2:N: \2/' "$oldpath" | gzip -f > "$newpath"
        rm "$oldpath"
    done
fi

# Move STAR log files
log_time "Moving the STAR log files..."
mv -v "$outfile_prefix"Log*out "$starlog_dir"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
# Show alignment % lines from STAR log
log_time "Showing alignment rate from STAR log..."
grep "Uniquely mapped reads %" "$starlog_dir"/"$sampleID"_Log.final.out
grep "% of reads mapped to multiple loci" "$starlog_dir"/"$sampleID"_Log.final.out

log_time "Listing the output BAM file(s):"
ls -lh "$final_bam"
[[ -n "$quantmode_opt" ]] && ls -lh "$map2trans_bam"
if [[ "$output_unmapped" == true ]]; then
    log_time "Listing the FASTQ files with unmapped reads:"
    ls -lh "$unmapped_dir/$sampleID"*fastq.gz
fi

final_reporting
