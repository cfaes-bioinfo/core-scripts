#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=2:00:00
#SBATCH --cpus-per-task=4
#SBATCH --mem=32G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=te-filter
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Flag and remove transposon-derived gene models, by combining CDS-level
overlap with an Earl Grey repeat annotation and DIAMOND blastp hits against a TE
protein set (RepeatPeps) and a rescue set of donor proteomes"
SCRIPT_VERSION="2026-08-29"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=bedtools
TOOL_NAME=BEDTools
TOOL_DOCS=https://bedtools.readthedocs.io
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generics
env_type=container                  # Use a 'conda' env or a Singularity 'container'
container_url=oras://community.wave.seqera.io/library/bedtools:2.31.1--f5fe7d280dd18792
container_dir="$HOME/containers"
container_path=
conda_path=

# Defaults - tool parameters
te_classes="DNA,LINE,LTR,SINE,RC,PLE,Retroposon"  # Repeat classes counted as 'classified TE'
drop_frac=0.80                      # Classified-TE CDS fraction at/above which a model is dropped outright
flag_frac=0.50                      # Classified-TE CDS fraction at/above which a TE-protein hit is enough to drop
rescue_ratio=1.0                    # A donor hit rescues a model if its bitscore > rescue_ratio * best TE bitscore
min_donor_bitscore=100              # Donor bitscore that rescues a high-overlap model with NO TE-protein hit (<=0 disables)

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
  - Two types of evidence are combined, because each gives errors on its own:
    overlap with repeats removes real genes with a domesticated TE domain
    (e.g. RAG1, THAP9), and homology misses TE families without known proteins.
  - Two GFF3 files are written: '<prefix>.full.gff3' with all models, in which
    affected models have a 'TE_status' attribute (dropped, rescued or flagged),
    and '<prefix>.filtered.gff3' without the dropped models.

DECISION RULE (per transcript; a gene is dropped only if all its transcripts are):
  1a. RESCUE A - best DIAMOND hit is a TE protein, but a donor protein scores
      higher (> --rescue_ratio x the TE bitscore)            -> KEEP, flag
      Counted as 'rescued' only if rule 2 or 3 would have dropped the model;
      otherwise labelled 'TE_protein_hit_outscored_by_donor'.
  1b. RESCUE B - NO TE-protein hit, classified-TE CDS fraction
      >= --drop_frac, and best donor bitscore
      >= --min_donor_bitscore                                -> KEEP, flag
  2. Classified-TE CDS fraction >= --drop_frac               -> DROP
  3. Classified-TE CDS fraction >= --flag_frac AND a TE-protein hit
                                                             -> DROP
  4. A TE-protein hit, below those overlap thresholds        -> KEEP, flag
  5. Repeat CDS fraction >= --flag_frac, no TE-protein hit   -> KEEP, flag
  6. Otherwise                                               -> KEEP

  - Rescue B covers models with high TE overlap but no hit to a TE protein,
    which are often real gene families that Earl Grey annotated as TEs. It uses
    a minimum bitscore because almost every transcript has some hit in the
    permissive donor search. Set --min_donor_bitscore to 0 to turn it off.
  - The script reports how many models each rescue keeps. If these numbers are
    very large, raise --rescue_ratio or --min_donor_bitscore.
  - Repeat classes are read from column 3 of the Earl Grey '.filteredRepeats.gff'.
    Only --te_classes count as classified TEs. 'Unknown' is scored separately,
    and Simple_repeat, Low_complexity, Satellite and RNA classes are ignored.
  - E-value and coverage thresholds are not applied here, but in the DIAMOND
    runs that produce --te_hits and --donor_hits. Those tables must be in the
    default output format of diamond.sh.

USAGE / EXAMPLE COMMANDS:
  - Basic usage example:
      sbatch $0 -i results/tiberius/tiberius.gff3 \\
          --repeat_gff results/earlgrey/Oneirodes_acanthias_EarlGrey/Oneirodes_acanthias_summaryFiles/Oneirodes_acanthias.filteredRepeats.gff \\
          --te_hits results/te-filter/diamond-te/diamond_out.tsv \\
          --donor_hits results/te-filter/diamond-donor/diamond_out.tsv \\
          -o results/te-filter --prefix tiberius
  - Be stricter about which donor hits are allowed to rescue a model:
      sbatch $0 -i ... --rescue_ratio 1.5 --min_donor_bitscore 200
  - Reproduce the pre-2026-08-29 behaviour (rescue B off):
      sbatch $0 -i ... --min_donor_bitscore 0

REQUIRED OPTIONS:
  -i/--infile         <file>  Input gene annotation GFF3
  --repeat_gff        <file>  Earl Grey '<species>.filteredRepeats.gff'
  --te_hits           <file>  DIAMOND blastp output, proteins vs the TE protein set
  --donor_hits        <file>  DIAMOND blastp output, proteins vs the donor/rescue set
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --prefix            <str>   Basename for the output files                     [default: from the input file name]
  --te_classes        <str>   Comma-separated repeat classes counted as         [default: $te_classes]
                              'classified TE' (matched on the part of GFF
                              column 3 before the first '/')
  --drop_frac         <num>   Classified-TE CDS fraction to drop on             [default: $drop_frac]
  --flag_frac         <num>   Classified-TE CDS fraction at which a TE-protein   [default: $flag_frac]
                              hit is enough to drop
  --rescue_ratio      <num>   A donor hit rescues a model when its bitscore is   [default: $rescue_ratio]
                              more than this many times the best TE bitscore
                              (1.0 = any strictly higher donor bitscore)
  --min_donor_bitscore <num>  Donor bitscore that rescues a model with NO         [default: $min_donor_bitscore]
                              TE-protein hit that rule 2 would otherwise drop
                              (0 or less disables this rescue entirely)

OUTPUT:
  <outdir>/<prefix>.full.gff3      - All models; excluded and flagged ones carry
                                     'TE_related=true', 'TE_status=dropped|rescued|flagged',
                                     'TE_evidence=<rule>', 'TE_cds_frac_class',
                                     'TE_cds_frac_unknown' and 'TE_best_hit'
  <outdir>/<prefix>.filtered.gff3  - The release set: dropped models removed
  <outdir>/<prefix>.te-report.tsv  - One row per transcript, with every number the
                                     decision was made from
  <outdir>/<prefix>.dropped.txt    - IDs of the dropped transcripts

  Alongside these, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    conda_env.yml   - The Conda environment (when using Conda)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

  Gene lines are copied through unchanged, so a gene that loses some but not all
  of its transcripts keeps its original span. The AGAT 'gxf2gxf' standardisation
  step that follows recomputes gene boundaries, so this is not fixed here.

  AFTER THIS SCRIPT: re-run BUSCO on the filtered proteins. A correct TE filter
  removes ~0 BUSCOs; if completeness drops, the thresholds are too aggressive.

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
version_only=false  # When true, just print tool & script version info and exit
infile=
repeat_gff=
te_hits=
donor_hits=
outdir=
prefix=
threads=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i | --infile )     check_val "$1" "${2:-}"; shift; infile=$1 ;;
        --repeat_gff )      check_val "$1" "${2:-}"; shift; repeat_gff=$1 ;;
        --te_hits )         check_val "$1" "${2:-}"; shift; te_hits=$1 ;;
        --donor_hits )      check_val "$1" "${2:-}"; shift; donor_hits=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --te_classes )      check_val "$1" "${2:-}"; shift; te_classes=$1 ;;
        --drop_frac )       check_val "$1" "${2:-}"; shift; drop_frac=$1 ;;
        --flag_frac )       check_val "$1" "${2:-}"; shift; flag_frac=$1 ;;
        --rescue_ratio )    check_val "$1" "${2:-}"; shift; rescue_ratio=$1 ;;
        --min_donor_bitscore ) check_val "$1" "${2:-}"; shift; min_donor_bitscore=$1 ;;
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

# Load software
load_env   # Note: reads the env_type/conda_path/container_* globals, takes no args
[[ "$version_only" == true ]] && print_version "$VERSION_COMMAND" && exit 0

# Check options provided to the script
[[ -z "$infile" ]] && die "No input GFF3 specified, do so with -i/--infile" "$all_opts"
[[ -z "$repeat_gff" ]] && die "No repeat GFF specified, do so with --repeat_gff" "$all_opts"
[[ -z "$te_hits" ]] && die "No TE DIAMOND output specified, do so with --te_hits" "$all_opts"
[[ -z "$donor_hits" ]] && die "No donor DIAMOND output specified, do so with --donor_hits" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ ! -f "$infile" ]] && die "Input GFF3 $infile does not exist"
[[ ! -f "$repeat_gff" ]] && die "Repeat GFF $repeat_gff does not exist"
[[ ! -f "$te_hits" ]] && die "TE DIAMOND output $te_hits does not exist"
[[ ! -f "$donor_hits" ]] && die "Donor DIAMOND output $donor_hits does not exist"

# The two fractions have to be orderable, or rules 2 and 3 contradict each other
awk -v d="$drop_frac" -v f="$flag_frac" 'BEGIN { exit !(d + 0 >= f + 0) }' ||
    die "--drop_frac ($drop_frac) must be >= --flag_frac ($flag_frac)" "$all_opts"

# A non-numeric value here would silently disable rescue B (awk would read it as 0)
[[ ! "$min_donor_bitscore" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] &&
    die "--min_donor_bitscore ($min_donor_bitscore) must be a number" "$all_opts"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
[[ -z "$prefix" ]] && prefix=$(basename "$infile" | sed -E 's/\.(gff3?|gtf)$//')
full_gff="$outdir"/"$prefix".full.gff3
filt_gff="$outdir"/"$prefix".filtered.gff3
report="$outdir"/"$prefix".te-report.tsv
dropped_ids="$outdir"/"$prefix".dropped.txt

# Intermediates. Kept rather than sent to $TMPDIR: they are small next to the
# inputs, and they are what you look at when a count comes out wrong.
tmp_dir="$outdir"/intermediates/"$prefix"   # Per prefix: runs can share an output dir
mkdir -p "$tmp_dir"
cds_bed="$tmp_dir"/cds.bed
class_bed="$tmp_dir"/repeats_classified.bed
unk_bed="$tmp_dir"/repeats_unknown.bed
union_bed="$tmp_dir"/repeats_union.bed
tx2gene="$tmp_dir"/tx2gene.tsv
cds_len="$tmp_dir"/cds_len.tsv
ovl_class="$tmp_dir"/ovl_classified.tsv
ovl_unk="$tmp_dir"/ovl_unknown.tsv
ovl_union="$tmp_dir"/ovl_union.tsv
te_best="$tmp_dir"/best_hit_te.tsv
donor_best="$tmp_dir"/best_hit_donor.tsv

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
echo "Input gene GFF3:                          $infile"
echo "Earl Grey repeat GFF:                     $repeat_gff"
echo "DIAMOND hits vs the TE proteins:          $te_hits"
echo "DIAMOND hits vs the donor proteins:       $donor_hits"
echo "Output dir:                               $outdir"
echo "Output prefix:                            $prefix"
echo
echo "Repeat classes counted as classified TE:  $te_classes"
echo "Drop at classified-TE CDS fraction:       $drop_frac"
echo "Flag/drop-with-hit CDS fraction:          $flag_frac"
echo "Donor bitscore ratio needed to rescue:    $rescue_ratio"
echo "Donor bitscore rescuing a no-TE-hit model: $min_donor_bitscore"
log_time "Listing the input files:"
ls -lh "$infile" "$repeat_gff" "$te_hits" "$donor_hits"
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# Keep sorting off the login/compute node's default temp dir, and let it use the
# cores this job asked for
SORT_OPTS=(--parallel="$threads" -S 4G -T "${TMPDIR:-/tmp}")
# NOTE: load_env() already prepends $CONTAINER_PREFIX to $TOOL_BINARY, so adding
#       the prefix again here would run 'apptainer exec ... apptainer exec ...'
BEDTOOLS="$TOOL_BINARY"

# ==============================================================================
#                               RUN
# ==============================================================================
# --- Fail early and clearly on the classic silent-empty-output cause ----------
log_time "Checking that the gene GFF3 and the repeat GFF use the same sequence IDs..."
n_shared=$(comm -12 \
    <(awk -F'\t' '!/^#/ {print $1}' "$infile" | sort -u) \
    <(awk -F'\t' '!/^#/ {print $1}' "$repeat_gff" | sort -u) | wc -l)
echo "Sequence IDs shared between the two GFFs: $n_shared"
[[ "$n_shared" -eq 0 ]] &&
    die "No sequence IDs are shared between $infile and $repeat_gff - every overlap would come out as zero"

# --- Gene model structure ----------------------------------------------------
# NOTE: assumes the standard 3-level gene -> transcript -> exon/CDS hierarchy,
#       and a single Parent per feature (true for Tiberius and for AGAT output)
log_time "Extracting the transcript-to-gene map and the CDS intervals..."
awk -F'\t' -v OFS='\t' '$3 == "mRNA" || $3 == "transcript" {
        match($9, /ID=[^;]+/);     id = substr($9, RSTART + 3, RLENGTH - 3)
        match($9, /Parent=[^;]+/); pa = substr($9, RSTART + 7, RLENGTH - 7)
        print id, pa
    }' "$infile" > "$tx2gene"
[[ ! -s "$tx2gene" ]] &&
    die "No 'mRNA'/'transcript' features with an ID and a Parent found in $infile"

awk -F'\t' -v OFS='\t' '$3 == "CDS" {
        match($9, /Parent=[^;]+/)
        print $1, $4 - 1, $5, substr($9, RSTART + 7, RLENGTH - 7)
    }' "$infile" | sort "${SORT_OPTS[@]}" -k1,1 -k2,2n > "$cds_bed"
[[ ! -s "$cds_bed" ]] && die "No CDS features found in $infile"

# CDS blocks of one transcript never overlap each other, so this sums cleanly
awk -F'\t' -v OFS='\t' '{ len[$4] += $3 - $2 } END { for (t in len) print t, len[t] }' \
    "$cds_bed" > "$cds_len"

# --- Repeat intervals --------------------------------------------------------
# Merged per subset, so a CDS base under two overlapping repeat annotations is
# counted once. Column 3 of the Earl Grey GFF holds the class ('LINE/L2', ...).
log_time "Splitting the repeat annotation into classified TEs and Unknown..."
awk -F'\t' -v OFS='\t' -v classes="$te_classes" '
    BEGIN { n = split(classes, a, ","); for (i = 1; i <= n; i++) keep[a[i]] = 1 }
    !/^#/ { split($3, c, "/"); if (c[1] in keep) print $1, $4 - 1, $5 }
    ' "$repeat_gff" | sort "${SORT_OPTS[@]}" -k1,1 -k2,2n |
    $BEDTOOLS merge -i - > "$class_bed"

awk -F'\t' -v OFS='\t' '!/^#/ && $3 == "Unknown" { print $1, $4 - 1, $5 }' "$repeat_gff" |
    sort "${SORT_OPTS[@]}" -k1,1 -k2,2n | $BEDTOOLS merge -i - > "$unk_bed"

cat "$class_bed" "$unk_bed" | sort "${SORT_OPTS[@]}" -k1,1 -k2,2n |
    $BEDTOOLS merge -i - > "$union_bed"

echo "Classified-TE intervals (merged):         $(wc -l < "$class_bed")"
echo "Unknown-repeat intervals (merged):        $(wc -l < "$unk_bed")"
[[ ! -s "$class_bed" ]] &&
    die "No repeats matched --te_classes ($te_classes) in $repeat_gff - check column 3 of that file"

# --- CDS / repeat overlap ----------------------------------------------------
# '-wo' (not '-wao') so only real overlaps are emitted; the CDS length comes from
# $cds_len instead, because one CDS block can overlap several merged intervals
log_time "Computing the CDS fraction under repeats, per transcript..."
sum_overlap() {
    local bed=$1 out=$2
    $BEDTOOLS intersect -a "$cds_bed" -b "$bed" -wo |
        awk -F'\t' -v OFS='\t' '{ ovl[$4] += $NF } END { for (t in ovl) print t, ovl[t] }' > "$out"
}
# NOTE: called directly, not via runstats - '/usr/bin/time' cannot run a shell
#       function and would fail with exit status 127
sum_overlap "$class_bed" "$ovl_class"
sum_overlap "$unk_bed" "$ovl_unk"
sum_overlap "$union_bed" "$ovl_union"

# --- Best DIAMOND hits -------------------------------------------------------
# Columns 1/2/12 of diamond.sh's default '--out_format': qseqid, sseqid, bitscore.
# '#' lines are DIAMOND's own '--header' block.
log_time "Taking the best hit per query from each DIAMOND table..."
best_hit() {
    local tsv=$1 out=$2
    awk -F'\t' -v OFS='\t' -v src="$tsv" '
        /^#/ { next }
        NF < 12 { next }
        $12 + 0 <= 0 && $12 !~ /^[0-9.eE+-]+$/ {
            print "ERROR: column 12 of " src " is not a bitscore - was --out_format changed?" > "/dev/stderr"
            exit 1
        }
        $12 + 0 > best[$1] + 0 { best[$1] = $12 + 0; subj[$1] = $2 }
        END { for (q in best) print q, best[q], subj[q] }
        ' "$tsv" > "$out"
}
best_hit "$te_hits" "$te_best"
best_hit "$donor_hits" "$donor_best"
echo "Transcripts with a TE-protein hit:        $(wc -l < "$te_best")"
echo "Transcripts with a donor-protein hit:     $(wc -l < "$donor_best")"

# --- The decision rule -------------------------------------------------------
log_time "Applying the decision rule, per transcript..."
awk -F'\t' -v OFS='\t' \
    -v drop_frac="$drop_frac" -v flag_frac="$flag_frac" -v rescue_ratio="$rescue_ratio" \
    -v min_donor_bs="$min_donor_bitscore" '
    FNR == NR                { gene[$1] = $2; next }                     # tx2gene
    FILENAME == cdslen_f     { cdslen[$1] = $2; next }
    FILENAME == ovlclass_f   { oc[$1] = $2; next }
    FILENAME == ovlunk_f     { ou[$1] = $2; next }
    FILENAME == ovlunion_f   { oa[$1] = $2; next }
    FILENAME == tebest_f     { teb[$1] = $2; tes[$1] = $3; next }
    FILENAME == donorbest_f  { dob[$1] = $2; dos[$1] = $3; next }
    END {
        print "transcript", "gene", "cds_len", "frac_classified", "frac_unknown",
              "frac_repeat", "te_bitscore", "te_hit", "donor_bitscore", "donor_hit",
              "decision", "evidence"
        for (t in cdslen) {
            L  = cdslen[t]
            fc = L > 0 ? oc[t] / L : 0
            fu = L > 0 ? ou[t] / L : 0
            fa = L > 0 ? oa[t] / L : 0
            tb = (t in teb) ? teb[t] : 0
            db = (t in dob) ? dob[t] : 0
            te_hit = (tb > 0)

            # Both rescues are checked before the overlap rules, so donor homology
            # can override even a 0.80 overlap - see the DECISION RULE block in
            # --help. Rescue A compares the two searches and needs a TE hit to
            # compare against; only models the overlap rules would actually have
            # dropped count as "rescued", while an outscored TE hit on a model
            # with little repeat overlap was never at risk and is separated out
            # so the rescue count stays interpretable
            if (te_hit && db > tb * rescue_ratio) {
                dec = "keep"
                ev = (fc >= flag_frac ? "rescued_by_donor_homology" \
                                      : "TE_protein_hit_outscored_by_donor")
            }
            # Rescue B: no TE-protein hit at all, so there is nothing to compare
            # against and rescue A can never fire. Without this, rule 2 drops the
            # model on positional overlap alone - the single-evidence failure mode
            # this script exists to avoid. Gated on an absolute donor bitscore
            # because the donor search is run permissively (no query-coverage
            # filter), so "has a donor hit" on its own is nearly a constant.
            # Restricted to models rule 2 would actually drop, so it cannot flag
            # the tens of thousands of low-overlap models that were never at risk
            else if (!te_hit && fc >= drop_frac && min_donor_bs > 0 && db >= min_donor_bs) {
                dec = "keep"; ev = "rescued_by_donor_homology_no_TE_protein_hit"
            }
            else if (fc >= drop_frac)             { dec = "drop"; ev = "classified_TE_overlap_ge_drop_frac" }
            else if (fc >= flag_frac && te_hit)   { dec = "drop"; ev = "TE_overlap_ge_flag_frac_and_TE_protein_hit" }
            else if (te_hit)                      { dec = "keep"; ev = "TE_protein_best_hit" }
            else if (fa >= flag_frac)             { dec = "keep"; ev = "repeat_overlap_ge_flag_frac_no_TE_protein_hit" }
            else                                  { dec = "keep"; ev = "-" }

            print t, (t in gene ? gene[t] : "NA"), L,
                  sprintf("%.4f", fc), sprintf("%.4f", fu), sprintf("%.4f", fa),
                  tb, (te_hit ? tes[t] : "-"), db, (db > 0 ? dos[t] : "-"), dec, ev
        }
    }' cdslen_f="$cds_len" ovlclass_f="$ovl_class" ovlunk_f="$ovl_unk" \
       ovlunion_f="$ovl_union" tebest_f="$te_best" donorbest_f="$donor_best" \
    "$tx2gene" "$cds_len" "$ovl_class" "$ovl_unk" "$ovl_union" "$te_best" "$donor_best" |
    { read -r hdr; echo "$hdr"; sort "${SORT_OPTS[@]}" -k1,1; } > "$report"

awk -F'\t' 'NR > 1 && $11 == "drop" { print $1 }' "$report" | sort "${SORT_OPTS[@]}" > "$dropped_ids"

# --- Rewrite the GFF3 --------------------------------------------------------
# A gene is dropped only when every one of its transcripts is
log_time "Writing the full and filtered GFF3 files..."
awk -F'\t' -v OFS='\t' -v full_out="$full_gff" -v filt_out="$filt_gff" '
    FNR == NR {
        if (FNR == 1) next                                   # report header
        tx = $1; dec[tx] = $11; ev[tx] = $12
        fc[tx] = $4; fu[tx] = $5; hit[tx] = ($8 != "-" ? $8 : "-")
        n_tx[$2]++; if ($11 == "drop") n_drop[$2]++
        next
    }
    /^#/ { print > full_out; print > filt_out; next }
    NF < 9 { next }
    {
        attr = $9; id = ""; parent = ""
        if (match(attr, /ID=[^;]+/))     id     = substr(attr, RSTART + 3, RLENGTH - 3)
        if (match(attr, /Parent=[^;]+/)) parent = substr(attr, RSTART + 7, RLENGTH - 7)

        status = ""; evidence = ""; key = ""
        if ($3 == "gene") {
            key = id
            if (key in n_tx) {
                if (n_drop[key] == n_tx[key])  status = "dropped"
                else if (n_drop[key] > 0)      status = "flagged"
            }
            evidence = (status == "dropped" ? "all_transcripts_dropped" : \
                        (status == "flagged" ? "some_transcripts_dropped" : "-"))
            drop_line = (status == "dropped")
        } else if ($3 == "mRNA" || $3 == "transcript") {
            key = id
            if (key in dec) {
                if (dec[key] == "drop")                             status = "dropped"
                else if (ev[key] ~ /^rescued_by_donor_homology/)    status = "rescued"
                else if (ev[key] != "-")                            status = "flagged"
                evidence = ev[key]
            }
            drop_line = (key in dec && dec[key] == "drop")
        } else {
            # exon / CDS / UTR: no attributes added, the parent carries them
            drop_line = (parent in dec && dec[parent] == "drop")
        }

        if (status != "") {
            add = ";TE_related=true;TE_status=" status ";TE_evidence=" evidence
            if (key in dec)
                add = add ";TE_cds_frac_class=" fc[key] ";TE_cds_frac_unknown=" fu[key] \
                      ";TE_best_hit=" hit[key]
            $9 = attr add
        }
        print > full_out
        if (!drop_line) { $9 = attr; print > filt_out }
    }' "$report" "$infile"

# ==============================================================================
#                           REPORT & WRAP UP
# ==============================================================================
log_time "Filtering summary:"
awk -F'\t' -v drop_frac="$drop_frac" -v min_donor_bs="$min_donor_bitscore" '
    NR > 1 {
        tx++; g[$2] = 1
        if ($11 == "drop") { d_tx++; gd[$2]++ } else { gk[$2] = 1 }
        # "rescued" is reported on its own line, so it is not also counted as flagged
        if ($12 != "-" && $11 == "keep" && $12 !~ /^rescued_by_donor_homology/) flagged++
        if ($12 == "rescued_by_donor_homology") { resc_a++; if ($4 + 0 >= drop_frac + 0) resc_a_hi++ }
        if ($12 == "rescued_by_donor_homology_no_TE_protein_hit") resc_b++
        if ($12 == "TE_protein_hit_outscored_by_donor") outscored++
        reason[$12]++
    }
    END {
        for (x in g) genes++
        for (x in gk) genes_kept++
        printf "  Transcripts in:                         %d\n", tx
        printf "  Transcripts dropped:                    %d (%.1f%%)\n", d_tx, 100 * d_tx / tx
        printf "  Transcripts kept but flagged:           %d\n", flagged + 0
        printf "  Transcripts kept by a donor rescue:     %d\n", resc_a + resc_b + 0
        printf "  Genes in:                               %d\n", genes
        printf "  Genes dropped (all transcripts gone):   %d\n", genes - genes_kept
        printf "  Genes in the filtered set:              %d\n", genes_kept
        printf "\n  Rescue A (donor outscores the TE hit):  %d\n", resc_a + 0
        printf "  ...of which would otherwise be dropped\n"
        printf "     by the >= %s overlap rule alone:      %d\n", drop_frac, resc_a_hi + 0
        printf "  Rescue B (no TE hit, donor bitscore >= %s):\n", min_donor_bs
        printf "     all would otherwise be dropped:      %d\n", resc_b + 0
        printf "  TE hits outscored on low-overlap models:  %d (never at risk)\n", outscored + 0
        printf "\n  Transcripts per rule:\n"
        for (r in reason) printf "    %-52s %d\n", r, reason[r]
    }' "$report"

echo
echo "  Expectation to calibrate against: ~21-23k protein-coding genes"
echo "  (A. striatus 21,475; Takifugu 22,090; Gasterosteus 22,899; Oryzias 23,581)"
echo
log_time "NEXT: re-run BUSCO on the proteins of the filtered set. A correct TE"
echo "      filter removes ~0 BUSCOs - if completeness drops, lower the thresholds."

log_time "Gene and transcript counts in the two output GFF3 files:"
for f in "$full_gff" "$filt_gff"; do
    printf '  %-30s %8d genes  %8d transcripts\n' "$(basename "$f")" \
        "$(awk -F'\t' '$3 == "gene"' "$f" | wc -l)" \
        "$(awk -F'\t' '$3 == "mRNA" || $3 == "transcript"' "$f" | wc -l)"
done

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
