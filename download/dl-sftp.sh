#!/usr/bin/env bash
#SBATCH --account=PAS0471
#SBATCH --time=12:00:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=dl-sftp
#SBATCH --output=slurm-%x-%j.out

# Strict Bash settings
set -euo pipefail

# ==============================================================================
#                          CONSTANTS AND DEFAULTS
# ==============================================================================
# Constants - generic
DESCRIPTION="Download data from an SFTP server (e.g. from a sequencing facility like
Genewiz/Azenta) with lftp: by default everything in the login dir, or only the
dirs given with --remote_dir. Partial downloads are resumed when the script is rerun.
After downloading, MD5 sums are checked for all '<file>.md5' files in the output dir.
The password is taken from the environment variable LFTP_PASSWORD, so that it
does not show up in the command or the logs."
SCRIPT_VERSION="2026-11-21"
SCRIPT_AUTHOR="Jelmer Poelstra"
REPO_URL=https://github.com/cfaes-bioinfo/core-scripts
FUNCTION_SCRIPT_URL=https://raw.githubusercontent.com/cfaes-bioinfo/core-scripts/main/dev/bash_functions.sh
TOOL_BINARY=lftp
TOOL_NAME=lftp
VERSION_COMMAND="$TOOL_BINARY --version | head -n 1"

# Defaults - generic
env_type=none               # lftp is expected to be in the PATH (it is on OSC)

# Defaults - tool parameters
port=22
parallel=4                  # Number of files to download in parallel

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
  - First, store the password in an environment variable:
      export LFTP_PASSWORD=<password>
  - Download everything in the login dir:
      sbatch $0 --host sftp.genewiz.com -u my_user -o data/raw
  - Download only two dirs:
      sbatch $0 --host sftp.genewiz.com -u my_user -o data/raw \\
          --remote_dir 30-123 --remote_dir 30-456
  - Pass extra options to lftp's 'mirror' command (note the quoting):
      sbatch $0 --host sftp.genewiz.com -u my_user -o data/raw \\
          --more_opts \"--exclude-glob '*.bam'\"

REQUIRED OPTIONS:
  --host              <str>   SFTP host, with or without 'sftp://'
  -u/--user           <str>   SFTP username
  -o/--outdir         <dir>   Output dir (will be created if needed)

OTHER KEY OPTIONS:
  --remote_dir        <str>   Remote dir to download; repeat for multiple dirs  [default: everything]
  --port              <int>   SFTP port                                         [default: $port]
  --parallel          <int>   Number of files to download in parallel           [default: $parallel]
  --more_opts         <str>   Quoted string with one or more additional options
                              for lftp's 'mirror' command

OUTPUT:
  Alongside the downloaded files, '<outdir>/logs' will contain:
    command.txt     - The command that was run, plus this script's Git commit
    versions.txt    - Versions of this script and of $TOOL_NAME
    shell_env.txt   - The shell environment (credential-like values redacted)
    slurm-*.out     - A copy of the Slurm log (when run as a Slurm job)

UTILITY OPTIONS:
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

# Run one lftp command on the server
# - The password is read from LFTP_PASSWORD ('--env-password')
# - 'sftp:auto-confirm' accepts the host key, which would otherwise wait for input
run_lftp() {
    lftp --env-password -u "$user" -p "$port" "sftp://$host" -e "
        set sftp:auto-confirm yes;
        set net:max-retries 5;
        $1;
        bye"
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
host=
user=
outdir=
remote_dirs=()
more_opts=

# Parse command-line options
all_opts="$*"
all_opts_q=$(printf '%q ' "$@")   # Shell-quoted, so it can be re-run exactly
while [[ $# -gt 0 ]]; do
    case "$1" in
        --host )            check_val "$1" "${2:-}"; shift; host=$1 ;;
        -u | --user )       check_val "$1" "${2:-}"; shift; user=$1 ;;
        -o | --outdir )     check_val "$1" "${2:-}"; shift; outdir=$1 ;;
        --remote_dir )      check_val "$1" "${2:-}"; shift; remote_dirs+=("$1") ;;
        --port )            check_val "$1" "${2:-}"; shift; port=$1 ;;
        --parallel )        check_val "$1" "${2:-}"; shift; parallel=$1 ;;
        --more_opts )       check_val "$1" "${2:-}" lax; shift; more_opts=$1 ;;
        -h | --help )       script_help; exit 0 ;;
        -v | --version)     version_only=true ;;
        * )                 die "Invalid option $1" "$all_opts" ;;
    esac
    shift
done

# ==============================================================================
#                          INFRASTRUCTURE SETUP
# ==============================================================================
# Print version info and exit, if requested
if [[ "$version_only" == true ]]; then
    load_env
    print_version "$VERSION_COMMAND"
    exit 0
fi

# Check options provided to the script
[[ -z "$host" ]] && die "No host specified, do so with --host" "$all_opts"
[[ -z "$user" ]] && die "No user specified, do so with -u/--user" "$all_opts"
[[ -z "$outdir" ]] && die "No output dir specified, do so with -o/--outdir" "$all_opts"
[[ -z "${LFTP_PASSWORD:-}" ]] &&
    die "No password: set the environment variable LFTP_PASSWORD before running this script"
host=${host#sftp://}   # Remove the 'sftp://' prefix, if present

# Warn if the output dir already holds results from a previous run
# (expected when resuming an incomplete download)
check_outdir "$outdir"

# Define outputs based on script parameters
# NOTE: LOG_DIR is made absolute so that log paths keep resolving if the
#       script (or the tool) changes the working dir later on
LOG_DIR=$(realpath -m "$outdir")/logs
mkdir -p "$LOG_DIR"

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
echo "Host and port:                            $host:$port"
echo "User:                                     $user"
echo "Remote dirs to download:                  ${remote_dirs[*]:-<everything>}"
echo "Output dir:                               $outdir"
echo "Number of parallel downloads:             $parallel"
[[ -n $more_opts ]] && echo "Additional options for 'mirror':          $more_opts"
[[ "$IS_SLURM" == true ]] && slurm_resources

# ==============================================================================
#                               RUN
# ==============================================================================
# Load the software environment
load_env

# List the files on the server (this also checks the login)
log_time "Listing the files in the login dir on the server:"
run_lftp "cls -l"

# Download with lftp's 'mirror': '--continue' resumes partial downloads
mirror_cmd="mirror --continue --parallel=$parallel --verbose $more_opts"
if [[ ${#remote_dirs[@]} -eq 0 ]]; then
    log_time "Downloading everything in the login dir..."
    run_lftp "$mirror_cmd . $outdir"
else
    for remote_dir in "${remote_dirs[@]}"; do
        log_time "Downloading $remote_dir..."
        run_lftp "$mirror_cmd $remote_dir $outdir/$remote_dir"
    done
fi

# Check MD5 sums: each '<file>.md5' should contain the checksum for '<file>'
# as its first field
log_time "Checking MD5 sums..."
n_md5=0
n_fail=0
while IFS= read -r md5_file; do
    n_md5=$((n_md5 + 1))
    data_file=${md5_file%.md5}
    if [[ ! -f "$data_file" ]]; then
        echo "MISSING: $data_file"
        n_fail=$((n_fail + 1))
        continue
    fi
    expected=$(awk '{print $1}' "$md5_file")
    observed=$(md5sum "$data_file" | awk '{print $1}')
    if [[ "$expected" == "$observed" ]]; then
        echo "OK:      $data_file"
    else
        echo "FAILED:  $data_file"
        n_fail=$((n_fail + 1))
    fi
done < <(find "$outdir" -type f -name "*.md5" | sort)
log_time "Number of MD5 checks: $n_md5 / failed: $n_fail"
[[ "$n_md5" -eq 0 ]] && log_time "WARNING: No '.md5' files found, so no MD5 sums were checked"
[[ "$n_fail" -gt 0 ]] && log_time "WARNING: $n_fail files failed the MD5 check - delete them and rerun the script"

# ==============================================================================
#                               WRAP-UP
# ==============================================================================
log_time "Listing files in the output dir:"
du -sh "$(realpath "$outdir")"/* 2>/dev/null ||
    log_time "WARNING: No files found in the output dir $outdir"
final_reporting
