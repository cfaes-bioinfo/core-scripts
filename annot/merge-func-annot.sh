#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=1:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=merge-func-annot
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Combine functional annotation evidence (reciprocal best hits, eggNOG-mapper, InterProScan) into gene symbols, product names, GO terms and cross-references, and add these to the release GFF3, using merge-func-annot.py"
SCRIPT_VERSION="2026-12-07"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=python3
TOOL_NAME=Python
TOOL_DOCS=https://www.ncbi.nlm.nih.gov/genbank/genomesubmit_annotation/
VERSION_COMMAND="$TOOL_BINARY --version"

# Defaults - generics
env_type=none                       # Standard library only; no container needed
conda_path=
container_url=
container_dir="$HOME/containers"
container_path=

# Defaults - tool parameters
gff=                                # Annotate a GFF3 ...
protein_list=                       # ... or just a list of proteins
eggnog=
ips=
symbol_donors=                      # Empty: the donors that have an annotation
                                    # table, i.e. the RefSeq ones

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
  - See the header of merge-func-annot.py for the rules that are applied.

USAGE / EXAMPLE COMMANDS:
  - Annotate the release GFF3 (each --rbh is one quoted argument):
      sbatch $0 \\
          --gff results/release/Gspecies_v1.0.gff3 \\
          --rbh 'relative results/rbh/relative.rbh.tsv results/donor-annot/relative.tsv' \\
          --rbh 'model results/rbh/model.rbh.tsv results/donor-annot/model.tsv' \\
          --rbh 'sprot results/rbh/sprot.rbh.tsv' \\
          --eggnog results/eggnog/Gspecies_v1.0.emapper.annotations \\
          --ips results/interproscan/Gspecies_v1.0.ips.tsv \\
          --placeholder_symbol '^C[GR][0-9]+\$' \\
          -o results/func-annot --prefix Gspecies_v1.0

  - Apply the same rules to a donor proteome, to measure how well they work:
      sbatch $0 \\
          --protein_list results/eval/relative.proteins.tsv \\
          --rbh 'model results/eval/rbh/model.rbh.tsv results/donor-annot/model.tsv' \\
          -o results/eval/func-annot --prefix relative

REQUIRED OPTIONS:
  --gff               <file>  Release GFF3 to annotate
                              (exactly one of --gff and --protein_list)
  --protein_list      <file>  'protein<TAB>gene' per line, to annotate a
                              proteome that has no GFF3 here
  --rbh               <str>   One donor, repeatable, in order of preference:
                              a quoted 'LABEL RBH_TSV [ANNOT_TSV]'. Without the
                              third field the names are taken from the
                              Swiss-Prot FASTA title in the 'stitle' column
  -o/--outdir         <dir>   Output dir (will be created if needed)
  --prefix            <str>   Basename for the outputs (e.g. 'Gspecies_v1.0')

OTHER KEY OPTIONS:
  --eggnog            <file>  emapper '.emapper.annotations' file
  --ips               <file>  InterProScan TSV, concatenated over all chunks
  --symbol_donors     <str>   Comma-separated donor labels allowed to donate a
                              gene symbol, in order of preference
                              [default: the donors that have an annotation table]
  --placeholder_symbol <str>  Regex for placeholder symbols that should not be
                              transferred, on top of the built-in ones (NCBI
                              'LOC', ZFIN). Repeatable. E.g. '^C[GR][0-9]+\$'
                              for FlyBase CG/CR IDs
  --more_opts         <str>   Quoted string with additional options for
                              merge-func-annot.py (see its --help)

OUTPUT:
  <outdir>/<prefix>.func.tsv              - per-transcript evidence table
  <outdir>/<prefix>.func.genes.tsv        - per-gene summary
  <outdir>/<prefix>.func.report.txt       - text report
  With --gff, additionally:
  <outdir>/<prefix>.func.gff3             - the release GFF3, annotated
  <outdir>/<prefix>.func.submission.gff3  - the same, reduced to INSDC-safe
                                            attributes and databases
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
outdir=
prefix=
more_opts=
threads=
declare -a rbh_specs=()
declare -a placeholder_opts=()

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --gff )             check_val "$1" "${2:-}"; shift; gff=$1 ;;
        --protein_list )    check_val "$1" "${2:-}"; shift; protein_list=$1 ;;
        --rbh )             check_val "$1" "${2:-}"; shift; rbh_specs+=("$1") ;;
        --eggnog )          check_val "$1" "${2:-}"; shift; eggnog=$1 ;;
        --ips )             check_val "$1" "${2:-}"; shift; ips=$1 ;;
        --symbol_donors )   check_val "$1" "${2:-}"; shift; symbol_donors=$1 ;;
        --placeholder_symbol ) check_val "$1" "${2:-}"; shift; placeholder_opts+=(--placeholder_symbol "$1") ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --prefix )          check_val "$1" "${2:-}"; shift; prefix=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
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
[[ -z "$prefix" ]] && die "No output prefix specified, do so with --prefix" "$all_opts"
[[ -z "$gff" && -z "$protein_list" ]] &&
    die "Specify what to annotate with --gff or --protein_list" "$all_opts"
[[ -n "$gff" && -n "$protein_list" ]] &&
    die "Specify only one of --gff and --protein_list" "$all_opts"
[[ -n "$gff" && ! -f "$gff" ]] && die "Input GFF3 $gff does not exist"
[[ -n "$protein_list" && ! -f "$protein_list" ]] && die "Input file $protein_list does not exist"
[[ -n "$eggnog" && ! -f "$eggnog" ]] && die "eggNOG file $eggnog does not exist"
[[ -n "$ips" && ! -f "$ips" ]] && die "InterProScan file $ips does not exist"
[[ "${#rbh_specs[@]}" -eq 0 ]] && die "No donor specified, do so with --rbh" "$all_opts"

# Each --rbh is a quoted 'LABEL RBH_TSV [ANNOT_TSV]'; check its parts here, so
# a typo is reported before a long job starts rather than after
rbh_opts=()
for spec in "${rbh_specs[@]}"; do
    # shellcheck disable=SC2206  # Deliberate word splitting: the spec is a list
    parts=($spec)
    [[ "${#parts[@]}" -lt 2 || "${#parts[@]}" -gt 3 ]] &&
        die "--rbh takes a quoted 'LABEL RBH_TSV [ANNOT_TSV]', got '$spec'"
    for i in 1 2; do
        [[ -n "${parts[$i]:-}" && ! -f "${parts[$i]}" ]] &&
            die "File ${parts[$i]} from --rbh '$spec' does not exist"
    done
    rbh_opts+=(--rbh "${parts[@]}")
done

# The Python script that does the work must sit next to this one
merger="$script_dir"/merge-func-annot.py
[[ ! -f "$merger" ]] && die "Cannot find $merger - it should sit next to this script"

# Warn if the output dir already holds results from a previous run
check_outdir "$outdir"

# Define outputs based on script parameters
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"
log_provenance "$LOG_DIR"

out_tsv="$outdir"/"$prefix".func.tsv
out_gene_tsv="$outdir"/"$prefix".func.genes.tsv
out_report="$outdir"/"$prefix".func.report.txt
out_gff="$outdir"/"$prefix".func.gff3
out_gff_sub="$outdir"/"$prefix".func.submission.gff3

# GFF3 outputs only make sense when a GFF3 went in
gff_opts=()
if [[ -n "$gff" ]]; then
    gff_opts=(--gff "$gff" --out_gff "$out_gff" --out_gff_submission "$out_gff_sub")
else
    gff_opts=(--protein_list "$protein_list")
fi

# ==============================================================================
#                         REPORT PARSED OPTIONS
# ==============================================================================
log_time "Starting script $SCRIPT_NAME, version $SCRIPT_VERSION"
echo "=========================================================================="
echo "All options passed to this script:        $all_opts"
echo "Working directory:                        $PWD"
echo
echo "Input GFF3:                               ${gff:-none}"
echo "Input protein list:                       ${protein_list:-none}"
echo "Number of donors:                         ${#rbh_specs[@]}"
for spec in "${rbh_specs[@]}"; do echo "  $spec"; done
echo "eggNOG annotations:                       ${eggnog:-none}"
echo "InterProScan TSV:                         ${ips:-none}"
echo "Donors allowed to donate a symbol:        ${symbol_donors:-those with an annotation table}"
echo "Output dir:                               $outdir"
echo "Output prefix:                            $prefix"
[[ -n "$more_opts" ]] && echo "Additional options:                       $more_opts"
log_time "Listing the input files:"
ls -lh ${gff:+"$gff"} ${protein_list:+"$protein_list"} ${eggnog:+"$eggnog"} ${ips:+"$ips"}
set_threads "$IS_SLURM"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
log_time "Merging the functional annotation..."
# No eval here: the option arrays are already correctly quoted, and
# $more_opts only needs plain word splitting
runstats "$TOOL_BINARY" "$merger" \
    "${gff_opts[@]}" \
    "${rbh_opts[@]}" \
    ${eggnog:+--eggnog "$eggnog"} \
    ${ips:+--ips "$ips"} \
    ${symbol_donors:+--symbol_donors "$symbol_donors"} \
    "${placeholder_opts[@]}" \
    --out_tsv "$out_tsv" \
    --out_gene_tsv "$out_gene_tsv" \
    --out_report "$out_report" \
    $more_opts

[[ ! -s "$out_tsv" ]] && die "No annotation table was written to $out_tsv"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Symbol and product totals from the gene table:"
# An unnamed awk array element is the empty string, and $"" is $0, so a renamed
# column would silently make every row count as filled - hence the header check
awk -F'\t' 'NR == 1 {
        for (i = 1; i <= NF; i++) col[$i] = i
        split("symbol product antifam", need, " ")
        for (i in need) if (!(need[i] in col)) {
            printf "  WARNING: no %s column in the gene table, skipping totals\n", need[i]
            bad = 1
        }
        if (bad) exit
        next
    } {
        n_gene++
        if ($col["symbol"] != "") n_sym++
        if ($col["product"] != "hypothetical protein") n_prod++
        if ($col["antifam"] != "") n_antifam++
    } END {
        if (bad) exit
        if (n_gene == 0) { print "  WARNING: no genes in the table"; exit }
        printf "  Genes:                                  %8d\n", n_gene
        printf "  With a gene symbol:                     %8d (%.1f%%)\n", n_sym, 100 * n_sym / n_gene
        printf "  With a product name:                    %8d (%.1f%%)\n", n_prod, 100 * n_prod / n_gene
        printf "  With an AntiFam hit (suspect models):   %8d\n", n_antifam
    }' "$out_gene_tsv"

if [[ -f "$out_gff_sub" ]]; then
    log_time "Checking the submission-safe GFF3 for attributes INSDC does not take:"
    # The allowlist comes from the Python script, so the two can never drift
    ok_attrs=$("$TOOL_BINARY" "$merger" --print_submission_attrs)
    [[ -z "$ok_attrs" ]] && die "Could not get the attribute allowlist from $merger"
    echo "  Allowed: $ok_attrs"
    awk -F'\t' -v ok="$ok_attrs" '
        BEGIN { split(ok, a, " "); for (i in a) allowed[a[i]] = 1 }
        !/^#/ {
            n = split($9, kvs, ";")
            for (i = 1; i <= n; i++) { split(kvs[i], kv, "="); seen[kv[1]]++ }
        } END {
            for (k in seen)
                printf "  %-16s %8d%s\n", k, seen[k], \
                       (k in allowed ? "" : "   <-- NOT ACCEPTED BY INSDC")
        }' "$out_gff_sub" |
        sort -k2,2nr
    n_bad=$(awk -F'\t' -v ok="$ok_attrs" '
        BEGIN { split(ok, a, " "); for (i in a) allowed[a[i]] = 1 }
        !/^#/ {
            n = split($9, kvs, ";")
            for (i = 1; i <= n; i++) { split(kvs[i], kv, "="); seen[kv[1]] = 1 }
        } END { for (k in seen) if (!(k in allowed)) n_bad++; print n_bad + 0 }' "$out_gff_sub")
    [[ "$n_bad" -gt 0 ]] &&
        die "$n_bad attribute(s) in $out_gff_sub are not on the INSDC allowlist"
    log_time "All attributes in the submission-safe GFF3 are on the allowlist"
fi

log_time "Listing files in the output dir:"
ls -lhd "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting   # Note: reads the LOG_DIR global, takes no args
