#!/bin/bash
# shellcheck disable=SC1091
set -e
# Files written here are read inside the containers by other users than
# root (www-data reads the GeoIP database, mysql its init files), and a
# stricter umask on the host (027 on a hardened one) would hide them.
# Secrets get their own 600 below.
umask 022

#################################################################
# Debug Logging Setup
#################################################################
readonly LOG_DIR="/opt/kvs/logs"
readonly DEBUG_LOG="${LOG_DIR}/setup-debug.log"

# The directory of this script, absolute and physical, taken before anything
# changes directory. setup_enter_script_dir moves there, and every library
# and helper of the script is named from it: a path computed from a relative
# BASH_SOURCE (bash docker/setup.sh from the repository root, or
# ../kvs/docker/setup.sh) would be resolved again from the new directory and
# lead nowhere once the script has moved.
SETUP_SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 1

# Import of an existing site (experimental): an archive, a directory plus a
# dump, or the old server over SSH. The functions live in lib/import.sh,
# shared with the standalone installer. Only an import needs the library,
# so a copy of this script running alone still installs a fresh site.
IMPORT_LIB="$SETUP_SCRIPT_DIR/lib/import.sh"
if [ -f "$IMPORT_LIB" ]; then
    # shellcheck source=lib/import.sh
    source "$IMPORT_LIB"
fi
if [ -f "$SETUP_SCRIPT_DIR/lib/database.sh" ]; then
    # shellcheck source=lib/database.sh
    source "$SETUP_SCRIPT_DIR/lib/database.sh"
fi
if [ -f "$SETUP_SCRIPT_DIR/lib/native-import.sh" ]; then
    # shellcheck source=lib/native-import.sh
    source "$SETUP_SCRIPT_DIR/lib/native-import.sh"
fi
if [ -f "$SETUP_SCRIPT_DIR/lib/import-cli.sh" ]; then
    # shellcheck source=lib/import-cli.sh
    source "$SETUP_SCRIPT_DIR/lib/import-cli.sh"
fi
if [ -f "$SETUP_SCRIPT_DIR/lib/host-validation.sh" ]; then
    # shellcheck source=lib/host-validation.sh
    source "$SETUP_SCRIPT_DIR/lib/host-validation.sh"
fi

# The compose file, .env and the staging directories are named relative to
# the directory of this script. A run started elsewhere (bash
# docker/setup.sh from the repository root, or from /root) would write
# them where it stands and find no compose file, so it moves here first.
# The paths an operator named stay relative to where the command was typed.
# Another directory with a compose file of its own (another project) is no
# reason to stay: its .env would be read and changed in place of this one.
setup_enter_script_dir() {
    local script_dir=$SETUP_SCRIPT_DIR start_dir name

    if [ "$PWD" -ef "$script_dir" ] || [ ! -f "$script_dir/docker-compose.yml" ]; then
        return 0
    fi
    start_dir=$PWD
    for name in IMPORT_ARCHIVE IMPORT_SITE_DIR IMPORT_DB_DUMP IMPORT_SSH_KEY IMPORT_NGINX_REWRITES; do
        case ${!name:-} in
            '' | /*) ;;
            *) printf -v "$name" '%s/%s' "$start_dir" "${!name}" ;;
        esac
    done
    echo "Working in $script_dir (started from $start_dir)"
    cd "$script_dir"
}
setup_enter_script_dir || exit 1

# The version that runs, shown in the setup header and with the file
# transfer: a server left on an older version shows it in the lines an
# operator copies from the terminal. A release kvsctl laid names itself on
# the first line of docker/RELEASE, also in a git checkout, whose commit
# then no longer says what runs; any other git checkout gives its commit.
# Empty otherwise. The header prints it with echo -e, so a first line that
# is not a plain version name is ignored.
kvs_install_version() {
    local dir release=""

    dir=$SETUP_SCRIPT_DIR
    if [ -f "$dir/RELEASE" ]; then
        IFS= read -r release 2>/dev/null < "$dir/RELEASE" || true
        release=${release%$'\r'}
        if [[ "$release" =~ ^[0-9A-Za-z][0-9A-Za-z.+_-]*$ ]]; then
            printf '%s\n' "$release"
            return 0
        fi
    fi
    git -C "$dir" log -1 --format='%h, %cd' --date=short 2>/dev/null || true
}
KVS_INSTALL_VERSION=$(kvs_install_version)

#################################################################
# Dev mode flag parsing
# Usage: ./setup.sh --dev
# Enables: no-cache builds, self-signed SSL, skip GeoIP, and deletes the
# database volume of an existing installation (VOLUME_CHOICE=1)
DEV_MODE=false
RESUME_IMPORT=false
DOCKER_BUILD_FLAGS=""
# What the end of the setup repeats when the PHP series selected differs
# from the one an installation kvsctl manages keeps (kvsctl_note_php_change).
KVSCTL_PHP_CHANGE=""
SETUP_RUN_FLAGS=()
# shellcheck disable=SC2034  # Read by lib/database.sh after .env is loaded.
MARIADB_BUFFER_POOL_SIZE_REQUEST="${MARIADB_BUFFER_POOL_SIZE:-}"
# shellcheck disable=SC2034  # Read by lib/database.sh after .env is loaded.
MARIADB_REDO_LOG_SIZE_REQUEST="${MARIADB_REDO_LOG_SIZE:-}"

validate_domain() {
    local LC_ALL=C domain=$1
    [ "${#domain}" -le 64 ] && valid_public_hostname "$domain"
}

# The supported LTS series, newest first; planning uses the same choices
# as installation (tests/test_mariadb_versions.sh).
readonly MARIADB_LTS_VERSIONS=("12.3" "11.8" "11.4")
readonly MARIADB_DEFAULT_VERSION="${MARIADB_LTS_VERSIONS[0]}"

DRY_RUN=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --resume-import)
            RESUME_IMPORT=true
            shift
            ;;
        --dev)
            DEV_MODE=true
            shift
            ;;
        --help)
            cat << 'EOF'
KVS Docker Setup Script

USAGE:
    ./setup.sh [OPTIONS]

OPTIONS:
    --dev       Development mode (fast iteration)
                - Deletes the database volume of an existing installation:
                  the site starts again with an empty database
                - Keeps the domain and email saved in .env; a first run
                  needs DOMAIN (DOMAIN=mysite.test ./setup.sh --dev)
                - Docker builds without cache
                - Self-signed SSL (no Let's Encrypt wait)
                - Skip GeoIP download
                - Skip Manticore (faster startup)
                - Bypass pre-flight warnings (disk space, internet)

    --dry-run   Preview an explicitly selected import without changing the
                installation, installing tools or contacting an SSH source.

    --resume-import
                Finish an already staged import using its existing MariaDB
                container, files and saved .env. No transfer or database restart.
                Incompatible with --dev. Imports wait without a deadline unless
                MARIADB_WAIT_SECONDS is explicitly set to a positive budget.

    --help      Show this help message

ENVIRONMENT VARIABLES:
    PREFLIGHT_BYPASS=y    Bypass pre-flight warnings (disk space, internet)
                          Note: Critical checks (Docker, commands) cannot be bypassed
    Import an existing KVS site (experimental), one source at a time; no
    KVS archive is needed, the site brings its version, its encoding and
    its nginx rewrites (an archive in kvs-archive/ must then be of the
    site's version). Interactive runs ask instead. See README, "Importing
    an existing site".
    IMPORT_ARCHIVE=FILE   An archive holding the site directory and its
                          database dump: zip, 7z, tar, tar.gz, tar.zst,
                          tar.xz or tar.bz2 (kvs-export.sh makes one)
    IMPORT_SITE_DIR=DIR   The site files (admin/include/setup.php), copied to
                          /var/www/<domain> unless they already are there...
    IMPORT_DB_DUMP=FILE   ... with the database dump (.sql, .sql.gz, .sql.xz,
                          .sql.zst or .mariadb.tar.gz/.zst). Both go together.
    IMPORT_REMOTE_HOST=H  The old server, reached over SSH; optional
                          IMPORT_REMOTE_PORT (22), IMPORT_REMOTE_USER (root,
                          or a user with passwordless sudo), IMPORT_REMOTE_DIR
                          (site directory, searched for when empty) and
                          IMPORT_SSH_KEY (identity file) or
                          IMPORT_REMOTE_PASSWORD (the user's password, handed
                          to sshpass, never stored). Headless runs need one
                          of the two, and IMPORT_SSH_ACCEPT_NEW=y to trust a
                          host key that is not in known_hosts yet. A supplied
                          password requires a known key unless you opt in.
    IMPORT_SSH_LEGACY_ALGORITHMS=yes
                          Allow RSA/SHA-1 for old SSH servers. Key login
                          needs an RSA key authorized on the source.
    IMPORT_SIZE_TIMEOUT=S Seconds the old server spends measuring the site
                          size (300); past that the import goes on with what
                          was counted and the space used on the old server's
                          filesystem as the upper bound. 0 measures it all.
                          Parallel file planning always scans the whole site.
                          A pass after one whose count ran out of this time
                          does not count again.
    IMPORT_TRANSFER_JOBS=N Concurrent rsync file transfers (1, range 1-32).
                          One stream reads hard disks fastest; more can help
                          a source on SSD. Separate SSH connections
                          are used when authentication allows it. All files
                          are planned before workers start; a final
                          pass reconciles the site and removes stale files.
    IMPORT_TRANSFER_CHUNK=N Files a worker's rsync copies at a time (20000,
                          range 1-1000000; 1 GB of data at most). The
                          workers take the chunks in the order of the scan:
                          copying starts with the first chunk, not after
                          the list of every file, and the memory of each
                          rsync stays bounded.
    IMPORT_TRANSFER_RETRIES=N Attempts after the first at a chunk whose
                          connection to the old server dropped (8, range
                          0-100): it starts again after a pause of 15 s
                          that doubles up to 5 minutes, while the other
                          workers go on. The planning scan and the final
                          rsync pass get the same attempts.
    IMPORT_TRANSFER_ORDER=name|disk
                          A single worker uses rsync by default. Set disk
                          to read regular files in disk order on the source
                          before the final rsync pass (requires Perl, GNU
                          tar and a filesystem with block mappings).
    IMPORT_DISKSTATS_INTERVAL=S Seconds between two readings of how busy
                          the disks of the old server are, shown with the
                          transfer progress (30, range 0-300; 0 for none).
                          A read of /proc/diskstats over the open SSH
                          connection, nothing written there.
    IMPORT_REUSE_DUMP=yes Take the database dump received by a run that
                          stopped during the file transfer instead of
                          exporting the database again (hours on a large
                          site). It must come from the same old server and
                          be whole. Not on the last pass, which needs a
                          fresh dump of the frozen site. Never kept.
    IMPORT_FILES_ONLY=yes Bring the site files up to date from the old
                          server and stop there: no dump, no database
                          load, no image built and no container started
                          or stopped (a bulk copy, or a catch-up right
                          before the old site is frozen, so the last pass
                          has little left). With IMPORT_REMOTE_HOST; the
                          site directory must be empty or come from the
                          same old server. Never kept.
    IMPORT_DATABASE_FORMAT=auto|sql|directory
                          Remote database export format. Auto uses native
                          MariaDB bulk loading when the source supports it,
                          otherwise grouped SQL INSERTs. Default: auto.
    IMPORT_DATABASE_JOBS=auto|N
                          Native SQL loading connections (1-32). Auto uses
                          CPU and available memory, at most 8 connections.
                          Independent of IMPORT_TRANSFER_JOBS.
    MARIADB_BUFFER_POOL_SIZE=SIZE
                          InnoDB cache, for example 2G or auto. The automatic
                          value is 50% of available RAM within host/container
                          limits. The selected value is kept in .env.
    MARIADB_REDO_LOG_SIZE=SIZE
                          Redo size on disk, for example 2G or auto. The
                          automatic value is half the selected buffer pool,
                          bounded to 128M..2G and kept in .env.
    IMPORT_EXCLUDE=PATHS  Directories left behind, space separated, relative
                          to the site directory (contents/videos_sources
                          backup). Temporary files, compiled templates,
                          hidden entries and network mounts stay behind on
                          their own; IMPORT_INCLUDE=PATHS takes a hidden
                          entry or a mount along. Kept in .env for the next
                          pass.
    IMPORT_EXTERNAL_LINKS=copy
                          Copy what the symbolic links leading out of the
                          site point to without asking. The setup lists
                          them first, since what they point to is read as
                          root and lands as files PHP owns. contents, or an
                          entry right under it, linked to a directory on
                          another disk owned by the site's owner or by the
                          owner of its admin/data or tmp (not root) goes on
                          without a question; any other link is asked
                          about, and a headless run stops on it without
                          this. The set agreed to is kept in .env, so a
                          later pass asks again only when it changes; this
                          setting is not. A link to a device, a FIFO or a
                          socket always stops the import. The links are
                          listed again once the files are copied: one that
                          appeared meanwhile stops the import, and what it
                          brought is removed.
    IMPORT_REUSE_SITE_DIR=DIR
                          The site directory of an earlier import of the
                          same old server under another domain (a
                          development subdomain tried first). Confirmation
                          and compatibility checks come before the move to
                          /var/www/<domain> at the start of the transfer.
                          Both paths must be on the same filesystem.
                          With IMPORT_REMOTE_HOST only.
    IMPORT_NGINX_REWRITES=FILE|source
                          Explicit server-context nginx fragment, ready for
                          Docker. Takes priority over the site and archive,
                          including on re-runs. Copied unchanged and kept for
                          later runs; keep custom blocks and their conditions
                          intact. Use an absolute path outside the site
                          directory. Without this option, automatic recovery
                          only accepts unambiguous server-level rewrites.
                          Use source to recover complete included routing
                          fragments from the old server, preserving their
                          blocks and adapting local PHP sockets to Docker.
                          No prepared file is needed on a fresh destination.

EXAMPLES:
    # Production installation
    ./setup.sh

    # Development mode (fast testing). On an installed site it deletes the
    # database volume and starts again with an empty database.
    ./setup.sh --dev
    # Development mode, first run
    DOMAIN=mysite.test ./setup.sh --dev

    # Headless production (CI/CD)
    HEADLESS=y DOMAIN=mysite.com EMAIL=admin@mysite.com ./setup.sh

    # Bypass pre-flight warnings (e.g., low disk space)
    PREFLIGHT_BYPASS=y ./setup.sh
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Run '$0 --help' for usage"
            exit 1
            ;;
    esac
done

if [ "$DRY_RUN" = true ]; then
    if [ "$RESUME_IMPORT" = true ]; then
        echo 'ERROR: --dry-run previews a new import and cannot be combined with --resume-import' >&2
        exit 1
    fi
    # shellcheck source=lib/import-plan.sh
    source "$SETUP_SCRIPT_DIR/lib/import-plan.sh"
    import_plan "$DEV_MODE"
    exit $?
fi

if [ "$RESUME_IMPORT" = true ] && [ "$DEV_MODE" = true ]; then
    echo "ERROR: --resume-import cannot be combined with --dev" >&2
    exit 1
fi
if [ "$RESUME_IMPORT" = true ] && [[ "${IMPORT_FILES_ONLY:-}" =~ ^(y|Y|yes|YES|true)$ ]]; then
    echo "ERROR: --resume-import finishes a staged database import and cannot be combined with IMPORT_FILES_ONLY" >&2
    exit 1
fi

# Keep help and option validation available to every user, but reject any
# operational invocation before logs, network checks, or host changes.
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: Please run as root" >&2
    exit 1
fi

# kvsctl changes the stack under its lock, kvsctl/lock beside the docker
# directory, and a run of it that did not finish leaves kvsctl/journal.json,
# from which kvsctl recover finishes or undoes that run: containers started
# meanwhile, or before that recover, are not the ones kvsctl expects. Both
# are refused before anything changes. When recover cannot finish a run, it
# leaves the run to be finished by hand and the journal to be removed: the
# refusal says so, or the setup and recover would each send the operator to
# the other. The setup then holds that lock shared until it ends, on a
# descriptor of its own: a kvsctl run takes it exclusive, so one started
# meanwhile is refused (exit 6) instead of changing the stack beside the
# setup, while kvsctl status, which reads it shared, still answers. The
# children of the setup inherit the descriptor, and so hold it as long as
# they run. On an installation kvsctl never ran on, the lock file is made
# the way kvsctl makes it. reconfigure.sh and kvs-install.sh do the same.
# An update of kvs-install.sh sets kvsctl/ aside in
# <install dir>.kvsctl.XXXXXX while it swaps the copy, and one stopped
# outright (kill -9, a power cut), or whose move back failed, leaves it
# there, where kvsctl does not look: the next run of kvs-install.sh moves
# it back, but only into an installation with no kvsctl/ or an empty one.
# The lock file made here would keep it out, its logs and the journal of a
# run to recover with it, so the setup is refused until it is back. Beside
# a kvsctl/ the installation has of its own, it could not go back anyway:
# the setup goes on.
refuse_during_kvsctl_run() {
    local root="$1"
    local lock="$1/kvsctl/lock"
    local status=0
    local holding move

    if [ ! -L "$root/kvsctl" ] && { [ ! -e "$root/kvsctl" ] || (shopt -s nullglob dotglob; set -- "$root/kvsctl"/*; [ -d "$root/kvsctl" ] && [ "$#" -eq 0 ]); }; then
        for holding in "$root".kvsctl.??????; do
            [ -d "$holding" ] && [ ! -L "$holding" ] || continue
            [ -e "$holding/kvsctl" ] || [ -L "$holding/kvsctl" ] || continue
            printf -v move 'mv -T -- %q %q' "$holding/kvsctl" "$root/kvsctl"
            echo "ERROR: ${holding}/kvsctl holds the files of kvsctl that kvs-install.sh set aside for an update and has not moved back to ${root}/kvsctl: the update still runs, was stopped before it could, or could not move them, and the lock this setup makes there would keep them out. Once no update runs, run kvs-install.sh again, which moves them back first, or move them back yourself: ${move}. Then run setup.sh again. Nothing was changed." >&2
            return 1
        done
    fi
    if [ ! -e "$lock" ]; then
        if ! { [ -d "$root/kvsctl" ] || mkdir -m 0750 "$root/kvsctl"; } || ! (umask 077 && : >> "$lock"); then
            echo "ERROR: could not create ${lock}, the lock kvsctl and this setup share. Nothing was changed." >&2
            return 1
        fi
    fi
    if ! exec {KVSCTL_LOCK_FD}< "$lock"; then
        echo "ERROR: could not open ${lock}, the lock kvsctl and this setup share. Nothing was changed." >&2
        return 1
    fi
    # A shared lock is refused exactly while a kvsctl run holds its own.
    flock --shared --nonblock "$KVSCTL_LOCK_FD" || status=$?
    if [ "$status" -eq 1 ]; then
        echo "ERROR: kvsctl is running on this installation (it holds ${lock}): wait until it is done; 'kvsctl status' shows what it does. Nothing was changed." >&2
        return 1
    elif [ "$status" -ne 0 ]; then
        echo "ERROR: could not tell whether kvsctl is running: flock ${lock} failed with status ${status}. Nothing was changed." >&2
        return 1
    fi
    if [ -e "$root/kvsctl/journal.json" ]; then
        echo "ERROR: an interrupted kvsctl run left ${root}/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes setup.sh, remove that file, then run setup.sh again. Nothing was changed." >&2
        return 1
    fi
}
refuse_during_kvsctl_run "$(cd .. && pwd)" || exit 1

# setup.sh and reconfigure.sh both rewrite .env from what they read when
# they started (COMPOSE_PROFILES among it) and start or stop containers:
# two runs at once lose each other's changes, such as the profile of the
# ACME client or of Manticore. Each holds an exclusive lock on
# .kvs-scripts.lock, in the docker directory, until it ends, on a
# descriptor of its own, and a run that finds it held stops before it
# changes anything. The children of the script inherit the descriptor, and
# so hold it as long as they run; kvs-install.sh takes none, so the
# setup.sh it starts takes it. The status options of reconfigure.sh only
# read, and take none. The file is made private, as the kvsctl lock.
hold_scripts_lock() {
    local lock="$PWD/.kvs-scripts.lock"
    local status=0

    if ! (umask 077 && : >> "$lock") || ! exec {KVS_SCRIPTS_LOCK_FD}< "$lock"; then
        echo "ERROR: could not open ${lock}, the lock setup.sh, reconfigure.sh and site-manager.sh share. Nothing was changed." >&2
        return 1
    fi
    flock --exclusive --nonblock "$KVS_SCRIPTS_LOCK_FD" || status=$?
    if [ "$status" -eq 1 ]; then
        echo "ERROR: another setup.sh, reconfigure.sh or site-manager.sh run is changing this installation (it holds ${lock}): wait until it is done. Nothing was changed." >&2
        return 1
    elif [ "$status" -ne 0 ]; then
        echo "ERROR: could not tell whether setup.sh, reconfigure.sh or site-manager.sh runs: flock ${lock} failed with status ${status}. Nothing was changed." >&2
        return 1
    fi
}
hold_scripts_lock || exit 1

# Create logs only after the privilege requirement has been satisfied.
mkdir -p "$LOG_DIR" 2>/dev/null || true
chmod 700 "$LOG_DIR" 2>/dev/null || true
# Remove traces created by older releases because they may contain credentials.
rm -f "${LOG_DIR}/setup-trace.log" 2>/dev/null || true

{
    echo "========================================"
    echo "KVS Docker Setup - $(date '+%Y-%m-%d %H:%M:%S')"
    echo "========================================"
    echo ""
} >> "$DEBUG_LOG" 2>/dev/null || true
chmod 600 "$DEBUG_LOG" 2>/dev/null || true


# Shared finalization helpers are also available when preparation is skipped.
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# read for a question the setup asks again until the answer is valid. At
# the end of its input (answers piped in that ran out, a detached run) the
# question has no answer, and asking it again would never end.
prompt_read() {
    read -r "$@" && return 0
    echo ""
    echo -e "${RED}ERROR: no answer left on standard input for the question above. Run the setup from a terminal, or set HEADLESS=y with the variables the README lists.${NC}" >&2
    exit 1
}
PROGRESS_TOTAL=12
PROGRESS_CURRENT=0
# The gum run_step and the progress boxes draw with, or empty for plain
# text. Only a gum that runs counts: the helpers used to take any gum
# command -v found, and a broken one crashed the first step it drew.
# install_gum sets it again once it has installed or replaced one; a
# --resume-import run installs nothing and keeps this one.
GUM_BIN=$(command -v gum 2>/dev/null) || true
if [ -n "$GUM_BIN" ] && ! "$GUM_BIN" --version >/dev/null 2>&1; then
    GUM_BIN=
fi

# log_command and run_step keep a command's output in a file of its own,
# made by mktemp in TMPDIR (/tmp by default): readable by root only, under
# a name nobody can create or link beforehand, which a name made from the
# PID in /tmp was not.
log_command() {
    local logfile
    local result=0

    logfile=$(mktemp "${TMPDIR:-/tmp}/kvs-setup-step.XXXXXX") || return 1

    {
        echo ">>> [$(date '+%Y-%m-%d %H:%M:%S')] EXECUTING: $*"
    } >> "$DEBUG_LOG" 2>/dev/null || true

    if "$@" >"$logfile" 2>&1; then
        result=0
    else
        result=$?
    fi

    {
        cat "$logfile" 2>/dev/null || echo "(no output)"
        echo "<<< EXIT CODE: $result"
        echo ""
    } >> "$DEBUG_LOG" 2>/dev/null || true

    rm -f "$logfile"
    return $result
}

report_step_failure() {
    local logfile="$1"

    [ -s "$logfile" ] || return 0
    echo "    Error (last lines, full output in ${DEBUG_LOG:-the debug log}):"
    if grep -q '^------$' "$logfile"; then
        # A failed BuildKit step ends with the Dockerfile lines of the
        # instruction and its whole command once more, which push the cause
        # out of a tail. Between the ------ lines before them, BuildKit names
        # the step and repeats the last lines of its output: show that, then
        # the exit code without the command.
        awk '
            /^------$/ { block++; next }
            block % 2 == 0 { next }
            $1 == ">" && length($0) > 120 { $0 = substr($0, 1, 117) "..." }
            { print }
        ' "$logfile" | tail -n 20 | sed 's/^/    /'
        grep -E '^(ERROR: )?failed to solve' "$logfile" | tail -n 1 |
            sed 's/process ".*" did not complete successfully: //; s/^/    /'
    else
        tail -n 20 "$logfile" | sed 's/^/    /'
    fi
    if grep -q 'No space left on device' "$logfile"; then
        echo "    The filesystem is full: free space on the Docker image store (docker system df,"
        echo "    docker builder prune) or move it to a larger disk (README, Disk layout)."
    fi
}

run_step() {
    local title="$1"
    shift
    local logfile
    local result=0

    logfile=$(mktemp "${TMPDIR:-/tmp}/kvs-setup-step.XXXXXX") || return 1

    if [ -n "${GUM_BIN:-}" ]; then
        # With gum: show spinner, log output to file
        # Note: $@ and $0 must be expanded by sh -c, not the parent shell
        # shellcheck disable=SC2016
        if "$GUM_BIN" spin --spinner dot --title "$title" -- sh -c '"$@" >"$0" 2>&1' "$logfile" "$@"; then
            echo -e "  ${GREEN}✓${NC} $title"
            result=0
        else
            echo -e "  ${RED}✗${NC} $title"
            report_step_failure "$logfile"
            result=1
        fi
    else
        # Fallback without gum
        echo -n "  $title..."
        if "$@" >"$logfile" 2>&1; then
            echo -e " ${GREEN}✓${NC}"
            result=0
        else
            echo -e " ${RED}✗${NC}"
            report_step_failure "$logfile"
            result=1
        fi
    fi

    # Append step output to debug log with timestamp and title
    {
        echo "--- [$(date '+%Y-%m-%d %H:%M:%S')] $title $([ $result -eq 0 ] && echo '[SUCCESS]' || echo '[FAILED]') ---"
        cat "$logfile" 2>/dev/null || echo "(no output)"
        echo ""
    } >> "$DEBUG_LOG" 2>/dev/null || true

    rm -f "$logfile"
    return $result
}

progress_bar() {
    local title="$1"
    local pct filled empty bar i
    PROGRESS_CURRENT=$((PROGRESS_CURRENT + 1))
    pct=$((PROGRESS_CURRENT * 100 / PROGRESS_TOTAL))
    filled=$((pct / 5))
    empty=$((20 - filled))
    bar=""
    for ((i=0; i<filled; i++)); do
        bar+="█"
    done
    for ((i=0; i<empty; i++)); do
        bar+="░"
    done

    echo ""
    if [ -n "${GUM_BIN:-}" ]; then
        "$GUM_BIN" style --foreground 212 --border-foreground 99 --border rounded --width 50 --padding "0 1" \
            "[$bar] $pct% ($PROGRESS_CURRENT/$PROGRESS_TOTAL)" "→ $title"
    else
        echo -e "${CYAN}[$bar] $pct% ($PROGRESS_CURRENT/$PROGRESS_TOTAL)${NC}"
        echo -e "${CYAN}→ $title${NC}"
    fi
}

progress_header() {
    local title="$1"
    local subtitle="${2:-}"
    echo ""
    if [ -n "${GUM_BIN:-}" ]; then
        if [[ -n "$subtitle" ]]; then
            "$GUM_BIN" style --foreground 212 --border-foreground 99 --border double --align center --width 60 --margin "1 2" --padding "1 2" "$title" "$subtitle"
        else
            "$GUM_BIN" style --foreground 212 --border-foreground 99 --border double --align center --width 60 --margin "1 2" --padding "1 2" "$title"
        fi
    else
        echo "========================================"
        echo "  $title"
        [[ -n "$subtitle" ]] && echo "  $subtitle"
        echo "========================================"
    fi
}

progress_success() {
    local msg="${1:-Setup Complete!}"
    echo ""
    if [ -n "${GUM_BIN:-}" ]; then
        "$GUM_BIN" style --foreground 82 --border-foreground 82 --border double --align center --width 50 --padding "1 2" \
            "✓ $msg" "All $PROGRESS_TOTAL steps finished"
    else
        echo -e "${GREEN}========================================"
        echo "  ✓ $msg"
        echo "  All $PROGRESS_TOTAL steps finished"
        echo -e "========================================${NC}"
    fi
}

run_root_mariadb() {
    local argument
    # shellcheck disable=SC2016  # Expanded inside the container.
    local -a query=(docker compose exec -T mariadb sh -c '
        [ -n "${MARIADB_ROOT_PASSWORD:-}" ] || exit 1
        MYSQL_PWD=$MARIADB_ROOT_PASSWORD
        export MYSQL_PWD
        exec mariadb "$@"
    ' sh "$@")
    # Argument-based queries must not let Compose read the installer's terminal.
    # Keep stdin available when SQL is supplied through a pipe or heredoc.
    for argument in "$@"; do
        case "$argument" in
            -e*|--execute|--execute=*)
                "${query[@]}" </dev/null
                return $?
                ;;
        esac
    done
    "${query[@]}"
}

configure_disk_space_limit() {
    echo ""
    echo -e "${CYAN}Configuring KVS disk space limit...${NC}"

    # Get total disk space in MB for the KVS directory
    # Use root partition as fallback if /var/www/$DOMAIN doesn't exist yet
    if [ -d "/var/www/$DOMAIN" ]; then
        TOTAL_DISK_MB=$(df -m "/var/www/$DOMAIN" 2>/dev/null | awk 'NR==2 {print $2}')
    else
        TOTAL_DISK_MB=$(df -m / 2>/dev/null | awk 'NR==2 {print $2}')
    fi

    # Validate we got a number before doing arithmetic
    # Use positive check to avoid issues with ! and set -e
    if [[ "$TOTAL_DISK_MB" =~ ^[0-9]+$ ]] && [ "$TOTAL_DISK_MB" -gt 0 ]; then
        TOTAL_DISK_GB=$((TOTAL_DISK_MB / 1024))
    else
        echo -e "${YELLOW}Could not detect disk size. Using KVS default (30 GB).${NC}"
        return
    fi

    # Formula: min_free = MAX(2048, MIN(32768, total_disk_mb × 5%))
    # Using binary units: 2 GB = 2048 MB, 32 GB = 32768 MB
    CALCULATED=$((TOTAL_DISK_MB * 5 / 100))
    MIN_FLOOR=2048    # 2 GB minimum
    MAX_CEIL=32768    # 32 GB maximum

    # Apply floor
    if [ "$CALCULATED" -lt "$MIN_FLOOR" ]; then
        MIN_FREE_SPACE=$MIN_FLOOR
    # Apply ceiling
    elif [ "$CALCULATED" -gt "$MAX_CEIL" ]; then
        MIN_FREE_SPACE=$MAX_CEIL
    else
        MIN_FREE_SPACE=$CALCULATED
    fi

    MIN_FREE_SPACE_GB=$((MIN_FREE_SPACE / 1024))
    PERCENT_OF_DISK=$((MIN_FREE_SPACE * 100 / TOTAL_DISK_MB))

    # Warning for small disks (< 20 GB)
    if [ "$TOTAL_DISK_GB" -lt 20 ]; then
        echo ""
        echo -e "${YELLOW}══════════════════════════════════════════════════════════════════${NC}"
        echo -e "${YELLOW}⚠️  WARNING: Limited disk space detected (${TOTAL_DISK_GB} GB)${NC}"
        echo -e "${YELLOW}══════════════════════════════════════════════════════════════════${NC}"
        echo -e "${YELLOW}This configuration is suitable for development/testing only.${NC}"
        echo -e "${YELLOW}For production use, we recommend increasing your disk space${NC}"
        echo -e "${YELLOW}as KVS requires storage for:${NC}"
        echo -e "${YELLOW}  • Video thumbnails and screenshots${NC}"
        echo -e "${YELLOW}  • Temporary video processing files${NC}"
        echo -e "${YELLOW}  • Database and log files${NC}"
        echo -e "${YELLOW}══════════════════════════════════════════════════════════════════${NC}"
        echo ""
    fi

    # Find the KVS options table and update the setting
    # KVS uses different table prefixes, so we detect it dynamically
    # Use || true to prevent set -e from crashing if DB query fails
    OPTIONS_TABLE=$(run_root_mariadb -u root "$DOMAIN" -N -e \
        "SHOW TABLES LIKE '%options%';" 2>/dev/null | grep -E 'options$' | head -1) || OPTIONS_TABLE=""

    if [ -n "$OPTIONS_TABLE" ]; then
        # Update the disk space limit setting (|| true to prevent set -e crash)
        # KVS uses 'variable' column, not 'name'
        run_root_mariadb -u root "$DOMAIN" -e \
            "UPDATE $OPTIONS_TABLE SET value='$MIN_FREE_SPACE' WHERE variable='MAIN_SERVER_MIN_FREE_SPACE_MB';" 2>/dev/null || true

        # Also update storage server group limit
        run_root_mariadb -u root "$DOMAIN" -e \
            "UPDATE $OPTIONS_TABLE SET value='$MIN_FREE_SPACE' WHERE variable='SERVER_GROUP_MIN_FREE_SPACE_MB';" 2>/dev/null || true

        echo -e "${GREEN}✓ KVS disk space limit configured${NC}"
    else
        echo -e "${YELLOW}Could not find KVS options table. You can configure this manually in:${NC}"
        echo -e "${YELLOW}  Admin Panel → Settings → System → Minimum free disc space${NC}"
    fi

    # Display information message
    echo ""
    echo -e "${CYAN}┌──────────────────────────────────────────────────────────────────┐${NC}"
    echo -e "${CYAN}│             KVS Disk Space Configuration                         │${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────────────┤${NC}"
    echo -e "${CYAN}│${NC} KVS default alert threshold: ${RED}30000 MB${NC} (30 GB)                    ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC} Adjusted to: ${GREEN}${MIN_FREE_SPACE} MB${NC} (~${MIN_FREE_SPACE_GB} GB) based on your server         ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}                                                                  ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC} Your disk: ${GREEN}${TOTAL_DISK_MB} MB${NC} (~${TOTAL_DISK_GB} GB)                                 ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC} Reserved:  ${GREEN}${PERCENT_OF_DISK}%${NC} of total disk                                  ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}                                                                  ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC} Formula: MAX(2048, MIN(32768, total_disk × 5%))                  ${CYAN}│${NC}"
    echo -e "${CYAN}├──────────────────────────────────────────────────────────────────┤${NC}"
    echo -e "${CYAN}│${NC} ${YELLOW}ℹ${NC}  KVS needs disk space for thumbnails, screenshots, and        ${CYAN}│${NC}"
    echo -e "${CYAN}│${NC}    temporary files. Upgrade disk if hosting many videos.        ${CYAN}│${NC}"
    echo -e "${CYAN}└──────────────────────────────────────────────────────────────────┘${NC}"
}

# Setup, kvs-init and add share the archive selector. A standalone copy can
# locate a single archive during preflight. Reading the table prefix from
# that archive or an installed site requires init/lib/kvs-archive.sh.
setup_kvs_archive() {
    local lib="${SETUP_SCRIPT_DIR:-.}/init/lib/kvs-archive.sh" path
    if [ -f "$lib" ]; then
        # shellcheck source=/dev/null
        source "$lib" || return 1
        select_kvs_archive kvs-archive "${DOMAIN:-}"
        return
    fi
    local -a archives=()
    for path in kvs-archive/KVS_*.zip; do
        [ -f "$path" ] && [ ! -L "$path" ] || continue
        archives+=("$path")
    done
    case ${#archives[@]} in
        0) return 0 ;;
        1) printf '%s\n' "${archives[0]}"; return ;;
    esac
    echo "kvs-archive/ holds ${#archives[@]} KVS archives; keep one or restore $lib to select by domain:" >&2
    printf '  %s\n' "${archives[@]}" >&2
    return 1
}

require_single_kvs_archive() {
    setup_kvs_archive >/dev/null
}

# Fold only ASCII letters, even when the caller's locale maps other
# characters to ASCII (for example, the Kelvin sign maps to k).
lowercase_domain() {
    local LC_ALL=C
    DOMAIN=${DOMAIN,,}
}

# MARIADB_STOP_GRACE_PERIOD, when set, as Compose reads stop_grace_period:
# a duration with its unit. Compose rejects anything else for the whole
# project, so every docker compose command of the setup would fail.
check_mariadb_stop_grace_period() {
    [ -n "${MARIADB_STOP_GRACE_PERIOD:-}" ] || return 0
    [[ "$MARIADB_STOP_GRACE_PERIOD" =~ ^([0-9]+(ms|s|m|h))+$ ]] && return 0
    echo "ERROR: MARIADB_STOP_GRACE_PERIOD must be a duration with its unit, such as 600s or 15m, got '$MARIADB_STOP_GRACE_PERIOD'" >&2
    return 1
}

include_www_for_domain() {
    local dot_count

    [ "${USE_WWW:-false}" = "true" ] && return 0
    dot_count=$(printf '%s' "$DOMAIN" | tr -cd '.' | wc -c)
    [ "$dot_count" -eq 1 ]
}

# Only a filesystem that refuses directory syncing gets a global retry.
env_sync_failed() {
    local target=$1 error=$2
    if [[ $env_sync_help == *--file-system* ]]; then
        case "$error" in
            *": Invalid argument"|*": Operation not supported"|*": Not supported")
                sync && return 0 ;;
        esac
    fi
    echo "ERROR: $target is in place but its durability is not confirmed. $error" >&2
    return 1
}

remove_env_value() {
    local key="$1" env_file="${2:-.env}" data output="" offset=0 record begin end word character complete
    local index following removed cursor temporary preceding
    local export_result="${3:-}" export_prefix=""
    local -a words starts ends drop

    # A trailing marker preserves every newline through command substitution.
    data=$(cat -- "$env_file" && printf '.') || return 1
    data=${data%.}
    while [ "$offset" -lt "${#data}" ]; do
        record=$offset
        words=() starts=() ends=() drop=()
        while [ "$offset" -lt "${#data}" ]; do
            character=${data:offset:1}
            case "$character" in
                $'\n') offset=$((offset + 1)); break ;;
                ' '|$'\t'|$'\r') offset=$((offset + 1)); continue ;;
                '#')
                    while [ "$offset" -lt "${#data}" ] && [ "${data:offset:1}" != $'\n' ]; do
                        offset=$((offset + 1))
                    done
                    continue
                    ;;
            esac
            begin=$offset
            complete=false
            while [ "$offset" -lt "${#data}" ]; do
                character=${data:offset:1}
                case "$character" in
                    ' '|$'\t'|$'\r'|$'\n')
                        word=${data:begin:offset-begin}
                        # Parse only: quotes, substitutions and escaped spaces
                        # stay in their word without evaluating any value.
                        if BASH_ENV=/dev/null "$BASH" -n <<< "for kvs_env_word in $word; do :; done" 2>/dev/null; then
                            complete=true
                            break
                        fi
                        ;;
                esac
                offset=$((offset + 1))
            done
            word=${data:begin:offset-begin}
            if [ "$complete" != true ] && ! BASH_ENV=/dev/null "$BASH" -n <<< "for kvs_env_word in $word; do :; done" 2>/dev/null; then
                echo "ERROR: Could not safely remove $key from .env; the file was not changed." >&2
                return 1
            fi
            words+=("$word") starts+=("$begin") ends+=("$offset")
            drop+=(false)
        done
        removed=0
        for index in "${!words[@]}"; do
            case "${words[$index]}" in
                "$key="*)
                    drop[index]=true
                    removed=$((removed + 1))
                    for ((preceding = 0; preceding < index; preceding++)); do
                        if [ "${words[$preceding]}" = export ]; then
                            export_prefix="export "
                            break
                        fi
                    done
                    ;;
            esac
        done
        if [ "$removed" -eq 0 ]; then
            output+=${data:record:offset-record}
            continue
        fi
        # Compose takes the rest of a bare value as that value, while
        # Bash can read following words as separate assignments.
        for index in "${!words[@]}"; do
            [ "$index" -lt "$((${#words[@]} - 1))" ] || break
            [[ "${words[$index]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
            case "${words[$index]#*=}" in
                \"*\"|\'*\') ;;
                *)
                    echo "ERROR: Could not safely remove $key: .env has different settings in Bash and Compose on the affected line. The file was not changed." >&2
                    return 1
                    ;;
            esac
        done
        for index in "${!words[@]}"; do
            [ "${words[$index]}" = export ] || continue
            following=$((index + 1))
            while [ "$following" -lt "${#words[@]}" ] && [ "${drop[$following]}" = true ]; do
                following=$((following + 1))
            done
            if [ "$following" -eq "${#words[@]}" ]; then
                drop[index]=true
                removed=$((removed + 1))
            fi
        done
        [ "$removed" -ne "${#words[@]}" ] || continue
        cursor=$record
        for index in "${!words[@]}"; do
            [ "${drop[$index]}" = true ] || continue
            begin=${starts[$index]}
            end=${ends[$index]}
            output+=${data:cursor:begin-cursor}
            cursor=$end
        done
        output+=${data:cursor:offset-cursor}
    done
    if [ -n "$export_result" ]; then
        # set_env_value owns this private working copy and publishes it once.
        printf -v "$export_result" '%s' "$export_prefix"
        [ "$output" = "$data" ] || printf '%s' "$output" > "$env_file"
        return
    fi
    [ "$output" != "$data" ] || return 0
    temporary=$(mktemp "${env_file}.tmp.XXXXXX") || return 1
    : "${env_sync_help=$(LC_ALL=C sync --help 2>/dev/null || :)}"
    if ! cp -p -- "$env_file" "$temporary" || ! printf '%s' "$output" > "$temporary" ||
        { [[ $env_sync_help == *--file-system* ]] && ! sync -- "$temporary"; } ||
        ! mv -f -- "$temporary" "$env_file"; then
        rm -f -- "$temporary"
        return 1
    fi
    local sync_error parent=.
    local -a directory_args=()
    if [[ $env_sync_help == *--file-system* ]]; then
        if [[ $env_file == */* ]]; then parent=${env_file%/*}; fi
        directory_args=(-- "${parent:-/}")
    fi
    sync_error=$(LC_ALL=C sync "${directory_args[@]}" 2>&1) || env_sync_failed "$env_file" "$sync_error"
}

set_env_value() {
    local key="${1-}" value env_owner temporary temporary_owner line last_line env_prefix
    (( $# >= 2 && $# % 2 == 0 )) || return 1
    if ! env_owner=$(stat -c '%u:%g' .env) ||
        ! temporary=$(mktemp ./.env.tmp.XXXXXX); then
        return 1
    fi
    if ! cat .env > "$temporary" || ! chmod 600 "$temporary"; then
        rm -f -- "$temporary"
        return 1
    fi
    # Publish related settings together. Preserve export prefixes and verify
    # each appended assignment before the only rename visible to .env readers.
    while (( $# )); do
        key=$1 value=$2 env_prefix="" last_line=""
        shift 2
        if ! [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ && "$value" != *$'\n'* && "$value" != *$'\r'* ]] ||
            ! remove_env_value "$key" "$temporary" env_prefix ||
            # An editor may have saved .env without its final newline.
            { [ -n "$(tail -c 1 -- "$temporary")" ] && ! echo >> "$temporary"; } ||
            ! printf '%s%s=%s\n' "$env_prefix" "$key" "$value" >> "$temporary"; then
            rm -f -- "$temporary"
            return 1
        fi
        while IFS= read -r line || [ -n "$line" ]; do
            last_line=$line
        done < "$temporary"
        if [ "$last_line" != "${env_prefix}${key}=${value}" ]; then
            rm -f -- "$temporary"
            return 1
        fi
    done
    if ! temporary_owner=$(stat -c '%u:%g' "$temporary"); then
        rm -f -- "$temporary"
        return 1
    fi
    if [ "$temporary_owner" != "$env_owner" ] &&
        ! chown "$env_owner" "$temporary"; then
        rm -f -- "$temporary"
        return 1
    fi
    : "${env_sync_help=$(LC_ALL=C sync --help 2>/dev/null || :)}"
    if { [[ $env_sync_help == *--file-system* ]] && ! sync -- "$temporary"; } ||
        ! mv -f -- "$temporary" .env; then
        rm -f -- "$temporary"
        return 1
    fi
    local sync_error
    local -a directory_args=()
    if [[ $env_sync_help == *--file-system* ]]; then directory_args=(-- .); fi
    sync_error=$(LC_ALL=C sync "${directory_args[@]}" 2>&1) || env_sync_failed .env "$sync_error"
}

# Save the earlier resource identities before replacing the domain or prefix.
# Reset/ready distinguish an interrupted prefix reset from a completed custom
# selection. A later invocation can validate its mode before retiring those IDs.
retirement_root() {
    local physical sum
    physical=$(pwd -P) || return 1
    sum=$(printf '%s' "$physical" | sha256sum) || return 1
    printf '%s\n' "${sum%% *}"
}

retirement_ids_ok() {
    local value="$1" id
    local -A seen=()
    local -a ids
    [ "$value" != - ] || return 0
    [[ "$value" =~ ^[0-9a-f]{64}(,[0-9a-f]{64})*$ ]] || return 1
    IFS=, read -r -a ids <<< "$value"
    for id in "${ids[@]}"; do
        [ -z "${seen[$id]:-}" ] || return 1
        seen[$id]=yes
    done
}

retirement_engine() {
    local engine
    if ! engine=$(database_docker_query info --format '{{.ID}}') || [[ ! "$engine" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]]; then
        echo 'ERROR: could not read a valid Docker engine identity. The pending retirement and resources were kept.' >&2
        return 1
    fi
    printf '%s\n' "$engine"
}

retirement_load() {
    local record="${KVS_IMPORT_PENDING_RETIREMENT:-}" version separators expected_root expected_engine
    RETIRE_PHASE='' RETIRE_ROOT='' RETIRE_ENGINE='' RETIRE_OLD_DOMAIN='' RETIRE_TARGET='' RETIRE_PROJECT='' RETIRE_IDS='' RETIRE_NETWORKS=''
    [ -n "$record" ] || return 0
    separators=${record//[!|]/}
    if [ "${#separators}" -ne 8 ]; then
        echo 'ERROR: unsupported pending retirement record or missing engine identity. The record and resources were kept.' >&2
        return 1
    fi
    IFS='|' read -r version RETIRE_PHASE RETIRE_ROOT RETIRE_ENGINE RETIRE_OLD_DOMAIN RETIRE_TARGET RETIRE_PROJECT RETIRE_IDS RETIRE_NETWORKS <<< "$record"
    expected_root=$(retirement_root) || return 1
    if [ "$version" != v2 ] || [[ ! "$RETIRE_PHASE" =~ ^(reset|ready)$ ]] ||
        [ "$RETIRE_ROOT" != "$expected_root" ] || [[ ! "$RETIRE_ENGINE" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || ! validate_domain "$RETIRE_OLD_DOMAIN" ||
        ! validate_domain "$RETIRE_TARGET" || ! validate_site_prefix "$RETIRE_PROJECT" ||
        [ "$RETIRE_PROJECT" = kvs ] || ! retirement_ids_ok "$RETIRE_IDS" ||
        ! retirement_ids_ok "$RETIRE_NETWORKS" || { [ "$RETIRE_IDS" = - ] && [ "$RETIRE_NETWORKS" = - ]; }; then
        echo 'ERROR: pending retirement does not belong to this installation or has invalid resource identities.' >&2
        return 1
    fi
    if [ "$RETIRE_TARGET" != "$DOMAIN" ]; then
        echo "ERROR: pending retirement targets $RETIRE_TARGET; the requested domain is $DOMAIN. The record and containers were kept." >&2
        return 1
    fi
    expected_engine=$(retirement_engine) || return 1
    if [ "$expected_engine" != "$RETIRE_ENGINE" ]; then
        echo 'ERROR: pending retirement belongs to a different Docker engine. The record and resources were kept.' >&2
        return 1
    fi
    if [ "${1:-}" = initial ]; then
        if { [ "$RETIRE_PHASE" = ready ] && [ "$PREVIOUS_DOMAIN" != "$RETIRE_TARGET" ]; } ||
            { [ "$RETIRE_PHASE" = reset ] && [ "$PREVIOUS_DOMAIN" != "$RETIRE_TARGET" ] && [ "$PREVIOUS_DOMAIN" != "$RETIRE_OLD_DOMAIN" ]; }; then
            echo 'ERROR: the saved domain changed after retirement preparation. The record and containers were kept.' >&2
            return 1
        fi
        retirement_validate_ids || return 1
        retirement_list "$RETIRE_PROJECT" || return 1
        if ! retirement_subset "$RETIRE_CURRENT_IDS" "$RETIRE_IDS" || ! retirement_subset "$RETIRE_CURRENT_NETWORKS" "$RETIRE_NETWORKS"; then
            echo 'ERROR: retirement resources were replaced. Preparation was stopped before cache/TLS changes.' >&2
            return 1
        fi
    fi
}

retirement_validate_ids() {
    local id found owner
    local -a ids
    if [ "$RETIRE_IDS" != - ]; then
        IFS=, read -r -a ids <<< "$RETIRE_IDS"
        for id in "${ids[@]}"; do
            found=$(database_docker_query ps -aq --no-trunc --filter "id=$id") || {
                echo 'ERROR: could not check a recorded container identity.' >&2; return 1;
            }
            [ -n "$found" ] || continue
            owner=$(database_docker_query inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$id") || return 1
            if [ "$found" != "$id" ] || [ "$owner" != "$RETIRE_PROJECT" ]; then
                echo 'ERROR: a recorded container belongs to a different project. The record and resources were kept.' >&2
                return 1
            fi
        done
    fi
    if [ "$RETIRE_NETWORKS" != - ]; then
        IFS=, read -r -a ids <<< "$RETIRE_NETWORKS"
        for id in "${ids[@]}"; do
            found=$(database_docker_query network ls --no-trunc --filter "id=$id" --format '{{.ID}}') || {
                echo 'ERROR: could not check a recorded network identity.' >&2; return 1;
            }
            [ -n "$found" ] || continue
            owner=$(database_docker_query network inspect --format '{{index .Labels "com.docker.compose.project"}}' "$id") || return 1
            if [ "$found" != "$id" ] || [ "$owner" != "$RETIRE_PROJECT" ]; then
                echo 'ERROR: a recorded network belongs to a different project. The record and resources were kept.' >&2
                return 1
            fi
        done
    fi
}

retirement_list() {
    local project="$1" networks id name ids
    RETIRE_CURRENT_IDS='' RETIRE_CURRENT_NETWORKS=''
    if ! ids=$(database_docker_query ps -aq --no-trunc --filter "label=com.docker.compose.project=$project") ||
        ! networks=$(database_docker_query network ls --no-trunc --filter "label=com.docker.compose.project=$project" --format '{{.ID}}|{{.Name}}'); then
        echo 'ERROR: could not read retirement resources. No missing resource was inferred.' >&2
        return 1
    fi
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
        RETIRE_CURRENT_IDS+="${RETIRE_CURRENT_IDS:+,}$id"
    done <<< "$ids"
    while IFS='|' read -r id name; do
        [ -n "$id" ] || continue
        [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
        [ "$name" = "${project}_kvs-network" ] || continue
        RETIRE_CURRENT_NETWORKS+="${RETIRE_CURRENT_NETWORKS:+,}$id"
    done <<< "$networks"
}

retirement_write() {
    local record="v2|$RETIRE_PHASE|$RETIRE_ROOT|$RETIRE_ENGINE|$RETIRE_OLD_DOMAIN|$RETIRE_TARGET|$RETIRE_PROJECT|$RETIRE_IDS|$RETIRE_NETWORKS"
    if ! set_env_value KVS_IMPORT_PENDING_RETIREMENT "'$record'"; then
        echo 'ERROR: could not save the pending retirement record. Preparation was stopped.' >&2
        return 1
    fi
    KVS_IMPORT_PENDING_RETIREMENT=$record
}

retirement_mask_completion() {
    RETIRE_CLEAR_COMPLETION=no
    if [ -n "$PREVIOUS_DOMAIN" ] && [ "$PREVIOUS_DOMAIN" != "$DOMAIN" ] && [ -n "${KVS_IMPORT_COMPLETED:-}" ]; then
        echo -e "${YELLOW}The domain changes from $PREVIOUS_DOMAIN to $DOMAIN: the import completed under the old one does not count for it.${NC}"
        RETIRE_CLEAR_COMPLETION=yes
        unset KVS_IMPORT_COMPLETED
    fi
}

retirement_prepare_identity() {
    local reset_prefix=no
    if [ -n "${KVS_IMPORT_PENDING_RETIREMENT:-}" ]; then
        [ "$IMPORT_MODE" = true ] || { echo 'ERROR: a pending retirement requires the import to be selected again.' >&2; return 1; }
        retirement_load initial || return 1
    elif [ "$IMPORT_MODE" = true ] && [ -n "$PREVIOUS_DOMAIN" ] && [ "$PREVIOUS_DOMAIN" != "$DOMAIN" ] &&
        [ "$PREVIOUS_DOMAIN" != example.com ] && [ "${MODE:-}" != multi ]; then
        reset_prefix=yes
        RETIRE_PROJECT=${COMPOSE_PROJECT_NAME:-}
        if [ -n "$RETIRE_PROJECT" ] && [ "$RETIRE_PROJECT" != kvs ]; then
            validate_site_prefix "$RETIRE_PROJECT" || return 1
            retirement_list "$RETIRE_PROJECT" || return 1
            if [ -n "$RETIRE_CURRENT_IDS" ]; then
                RETIRE_ENGINE=$(retirement_engine) || return 1
                COMPOSE_FILE=$(compose_files_for "${MODE:-}") require_compose_config || return 1
                RETIRE_PHASE=reset
                RETIRE_ROOT=$(retirement_root) || return 1
                RETIRE_OLD_DOMAIN=$PREVIOUS_DOMAIN
                RETIRE_TARGET=$DOMAIN
                RETIRE_IDS=${RETIRE_CURRENT_IDS:--}
                RETIRE_NETWORKS=${RETIRE_CURRENT_NETWORKS:--}
                retirement_write || return 1
            fi
        fi
    fi
    if [ "${RETIRE_CLEAR_COMPLETION:-no}" = yes ]; then
        remove_env_value KVS_IMPORT_COMPLETED || return 1
    fi
    if [ "${RETIRE_PHASE:-}" = reset ]; then
        set_env_value DOMAIN "$RETIRE_TARGET" || return 1
        retirement_request_prefix_selection || return 1
        RETIRE_PHASE=ready
        retirement_write || return 1
    elif [ "${RETIRE_PHASE:-}" != ready ]; then
        if [ "$reset_prefix" = yes ]; then
            retirement_request_prefix_selection || return 1
        fi
        set_env_value DOMAIN "$DOMAIN" || return 1
    fi
}

# A new domain gets its own prefix: put the kvs placeholder back and record
# in .env that a prefix must be chosen, so a run stopped before the selection
# (or at its question) still chooses one next time instead of keeping kvs as
# a saved legacy prefix. The record is written first, so no stopping point
# leaves the placeholder without it.
retirement_request_prefix_selection() {
    set_env_value SITE_PREFIX_RESELECT yes || return 1
    remove_env_value SITE_PREFIX_LEGACY || return 1
    set_env_value SITE_PREFIX kvs || return 1
    SITE_PREFIX_RESELECT=yes
    unset SITE_PREFIX_LEGACY
}

retirement_subset() {
    local current="$1" saved="$2" id
    local -a ids
    [ -n "$current" ] || return 0
    IFS=, read -r -a ids <<< "$current"
    for id in "${ids[@]}"; do
        case ",$saved," in *",$id,"*) ;; *) return 1 ;; esac
    done
}

retirement_validate_ready() {
    [ -n "${KVS_IMPORT_PENDING_RETIREMENT:-}" ] || return 0
    # No extra source: validate the value loaded by the existing setup reads.
    retirement_load || return 1
    [ "$RETIRE_PHASE" = ready ] || return 1
    retirement_validate_ids || return 1
    retirement_list "$RETIRE_PROJECT" || return 1
    if ! retirement_subset "$RETIRE_CURRENT_IDS" "$RETIRE_IDS" || ! retirement_subset "$RETIRE_CURRENT_NETWORKS" "$RETIRE_NETWORKS"; then
        echo 'ERROR: retirement resources were replaced. The new resources and pending record were kept.' >&2
        return 1
    fi
}

retirement_finish() {
    local id
    local -a ids networks
    [ -n "${KVS_IMPORT_PENDING_RETIREMENT:-}" ] || return 0
    retirement_validate_ready || return 1
    COMPOSE_FILE=$(compose_files_for "$MODE") require_compose_config 'Remaining earlier-project resources were kept; cache/TLS choices may already have changed their containers.' || return 1
    if [ -n "$RETIRE_CURRENT_IDS$RETIRE_CURRENT_NETWORKS" ]; then
        echo -e "${YELLOW}Removing the containers of ${RETIRE_PROJECT} (${RETIRE_OLD_DOMAIN}); its volumes stay: docker volume ls --filter name=${RETIRE_PROJECT}_${NC}"
    fi
    IFS=, read -r -a ids <<< "$RETIRE_CURRENT_IDS"
    IFS=, read -r -a networks <<< "$RETIRE_CURRENT_NETWORKS"
    for id in "${ids[@]}"; do
        [ -n "$id" ] || continue
        docker stop "$id" >/dev/null || { echo 'ERROR: earlier-container stop failed; the pending record was kept.' >&2; return 1; }
        docker rm "$id" >/dev/null || { echo 'ERROR: earlier-container removal failed; the pending record was kept.' >&2; return 1; }
    done
    for id in "${networks[@]}"; do
        [ -n "$id" ] || continue
        docker network rm "$id" >/dev/null || { echo 'ERROR: earlier-network removal failed; the pending record was kept.' >&2; return 1; }
    done
    retirement_list "$RETIRE_PROJECT" || return 1
    if [ -n "$RETIRE_CURRENT_IDS$RETIRE_CURRENT_NETWORKS" ]; then
        echo 'ERROR: earlier-project resources remain; the pending record was kept.' >&2
        return 1
    fi
    remove_env_value KVS_IMPORT_PENDING_RETIREMENT || { echo 'ERROR: retirement completed but its pending record could not be cleared.' >&2; return 1; }
    unset KVS_IMPORT_PENDING_RETIREMENT
}

parse_publish_endpoint() {
    local endpoint="$1"
    local host=""
    local port=""
    local octet
    local -a octets

    if [[ "$endpoint" =~ ^([0-9]+)$ ]]; then
        port="${BASH_REMATCH[1]}"
    elif [[ "$endpoint" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
        local literal=$host tail group='[0-9a-fA-F]{1,4}' ipv4='(0|[1-9][0-9]{0,2})'
        local -a groups
        if [[ "$literal" == *.* ]]; then
            tail=${literal##*:}
            [[ "$tail" =~ ^($ipv4\.){3}$ipv4$ ]] || return 1
            IFS=. read -r -a octets <<< "$tail"
            for octet in "${octets[@]}"; do
                (( octet <= 255 )) || return 1
            done
            # A dotted tail occupies two IPv6 groups.
            literal=${literal%"$tail"}0:0
        fi
        if [[ "$host" == *:* ]]; then
            if [[ "$literal" == *::* ]]; then
                [[ "$literal" =~ ^($group(:$group)*)?::($group(:$group)*)?$ ]] || return 1
                IFS=' ' read -r -a groups <<< "${literal//:/ }"
                (( ${#groups[@]} < 8 )) || return 1
            else
                [[ "$literal" =~ ^$group(:$group){7}$ ]] || return 1
            fi
        else
            [[ "$host" == *.* ]] || return 1
        fi
    elif [[ "$endpoint" =~ ^(([0-9]{1,3}\.){3}[0-9]{1,3}):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[3]}"
        IFS='.' read -r -a octets <<< "$host"
        for octet in "${octets[@]}"; do
            [ "$((10#$octet))" -le 255 ] || return 1
        done
    else
        return 1
    fi

    [ "${#port}" -le 5 ] || return 1
    [ "$((10#$port))" -ge 1 ] || return 1
    [ "$((10#$port))" -le 65535 ] || return 1
    PUBLISH_HOST="$host"
    PUBLISH_PORT=$((10#$port))
}

# Reject a port override before it is written to .env and later sourced as
# shell by setup.sh, reconfigure.sh and kvsctl. HTTP_PORT and HTTPS_PORT accept
# a bare port or a host:port binding, so they are checked with the endpoint
# parser, which matches only digits into the port before any arithmetic and so
# never evaluates an injected value. The loopback ports are published as
# 127.0.0.1:<port>, so they must be a bare 1-65535 port number.
function validate_port_override() {
    local name="$1" value="$2"
    case "$name" in
    HTTP_PORT | HTTPS_PORT)
        parse_publish_endpoint "$value"
        ;;
    *)
        [[ "$value" =~ ^[0-9]{1,5}$ ]] &&
            [ "$((10#$value))" -ge 1 ] &&
            [ "$((10#$value))" -le 65535 ]
        ;;
    esac
}

# A numeric key for a validated publish address. Expand IPv6 compression and
# represent IPv4-mapped addresses the same way as their IPv4 spelling.
publish_address_key() {
    local host=$1 left right tail group zeros hex key=""
    local -a octets groups
    if [ -z "$host" ]; then echo any; return; fi
    if [[ "$host" == *.* ]]; then
        tail=${host##*:}
        IFS=. read -r -a octets <<< "$tail"
        printf -v tail '%02x%02x:%02x%02x' "$((10#${octets[0]}))" "$((10#${octets[1]}))" \
            "$((10#${octets[2]}))" "$((10#${octets[3]}))"
        if [[ "$host" == *:* ]]; then host=${host%:*}:$tail; else host=::ffff:$tail; fi
    fi
    if [[ "$host" == *::* ]]; then
        left=${host%%::*} right=${host#*::}
        IFS=' ' read -r -a groups <<< "${left//:/ } ${right//:/ }"
        printf -v zeros '%*s' "$((8 - ${#groups[@]}))" ''
        host=${left:+$left:}${zeros// /0:}$right
    fi
    IFS=: read -r -a groups <<< "$host"
    for group in "${groups[@]}"; do
        printf -v hex '%04x' "$((16#$group))"
        key+=$hex
    done
    case "$key" in
        00000000000000000000ffff00000000) echo '4:any' ;;
        00000000000000000000ffff*) echo "4:${key:24}" ;;
        00000000000000000000000000000000) echo '6:any' ;;
        *) echo "6:$key" ;;
    esac
}

resolve_public_port_configuration() {
    local http_host https_key http_key
    if [ "$MODE" = "multi" ]; then
        PUBLIC_HTTP_ENDPOINT=80
        PUBLIC_HTTPS_ENDPOINT=443
    else
        PUBLIC_HTTP_ENDPOINT=${HTTP_PORT:-80}
        PUBLIC_HTTPS_ENDPOINT=${HTTPS_PORT:-443}
    fi

    if ! parse_publish_endpoint "$PUBLIC_HTTP_ENDPOINT"; then
        echo -e "${RED}ERROR: Invalid HTTP_PORT endpoint: ${PUBLIC_HTTP_ENDPOINT}${NC}"
        return 1
    fi
    PUBLIC_HTTP_PORT=$PUBLISH_PORT
    http_host=$PUBLISH_HOST

    if ! parse_publish_endpoint "$PUBLIC_HTTPS_ENDPOINT"; then
        echo -e "${RED}ERROR: Invalid HTTPS_PORT endpoint: ${PUBLIC_HTTPS_ENDPOINT}${NC}"
        return 1
    fi
    PUBLIC_HTTPS_PORT=$PUBLISH_PORT
    if [ "$PUBLIC_HTTP_PORT" = "$PUBLIC_HTTPS_PORT" ]; then
        http_key=$(publish_address_key "$http_host") || return 1
        https_key=$(publish_address_key "$PUBLISH_HOST") || return 1
        # A bare port publishes on both families. An explicit wildcard
        # conflicts with any address of its own family.
        if [[ $http_key = "$https_key" || $http_key = any || $https_key = any ||
              $http_key = "${https_key%:*}:any" || $https_key = "${http_key%:*}:any" ]]; then
            echo "ERROR: HTTP_PORT=$PUBLIC_HTTP_ENDPOINT and HTTPS_PORT=$PUBLIC_HTTPS_ENDPOINT overlap on a host TCP socket." >&2
            return 1
        fi
    fi
}

setup_resume_docker_query() {
    local message=$1 status
    shift
    echo "$message" >&2
    if database_docker_query "$@"; then
        return 0
    else
        status=$?
        echo "ERROR: the Docker metadata check failed or exceeded its time limit; recovery stopped without changing MariaDB." >&2
        return "$status"
    fi
}

setup_resume_database_snapshot() {
    setup_resume_docker_query "Checking MariaDB state and its existing data volume..." inspect --format \
        '{{index .Config.Labels "com.docker.compose.project"}}{{printf "\t"}}{{.State.Status}} {{.RestartCount}} {{.State.OOMKilled}}{{printf "\t"}}{{range .Mounts}}{{if eq .Destination "/var/lib/mysql"}}{{.Type}}:{{.Name}}:{{.Source}}{{end}}{{end}}{{printf "\t"}}{{.State.StartedAt}}' "$1"
}

setup_resume_assert_database() {
    local container snapshot project mount state started

    container=$(compose_service_container mariadb "" setup_resume_docker_query "Locating the existing MariaDB container...") || return 1
    if [ "$container" != "$IMPORT_RESUME_CONTAINER" ]; then
        echo "ERROR: the MariaDB container changed during import recovery; stopping finalization." >&2
        return 1
    fi
    snapshot=$(setup_resume_database_snapshot "$container") || return 1
    IFS=$'\t' read -r project state mount started <<< "$snapshot"
    if [ "$project" != "$COMPOSE_PROJECT_NAME" ] || [ "$mount" != "$IMPORT_RESUME_MOUNT" ] ||
        [ "$state" != 'running 0 false' ] ||
        [ "$started" != "$IMPORT_RESUME_STARTED_AT" ]; then
        echo "ERROR: the MariaDB volume or running state changed during import recovery." >&2
        return 1
    fi
}

setup_start_runtime_services() {
    local service configured
    local -a services=()

    SETUP_CRON_PENDING=false
    SETUP_RUNTIME_FLAGS=(-d --no-deps)
    if [ "$RESUME_IMPORT" = true ]; then
        SETUP_RUNTIME_FLAGS+=(--no-recreate)
    fi
    SETUP_RUNTIME_FLAGS+=(--no-build --pull missing)
    configured=$(setup_resume_docker_query "Reading the saved runtime service configuration..." compose config --services) || return 1
    while IFS= read -r service; do
        case "$service" in
            mariadb|phpmyadmin-init|kvs-init|'') continue ;;
            cron) SETUP_CRON_PENDING=true; continue ;;
        esac
        [[ "$service" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
        services+=("$service")
    done <<< "$configured"
    [ "${#services[@]}" -gt 0 ] || return 1
    if [ "$RESUME_IMPORT" = true ]; then
        setup_resume_assert_database || return 1
    fi
    # A previous attempt may already have started cron. Keep background jobs
    # out of the final row counts, including during recovery of older setups.
    if [ "$IMPORT_MODE" = true ] && [ "$SETUP_CRON_PENDING" = true ]; then
        echo "  Keeping cron stopped until import verification completes..."
        log_command docker compose stop cron || return 1
    fi
    # MariaDB was started and verified earlier. Never recreate it here.
    SETUP_RUNTIME_SERVICES=("${services[@]}")
    log_command docker compose up "${SETUP_RUNTIME_FLAGS[@]}" "${services[@]}"
}

setup_start_cron() {
    if [ "$SETUP_CRON_PENDING" = true ]; then
        run_step "Starting cron" docker compose up "${SETUP_RUNTIME_FLAGS[@]}" cron || return 1
    fi
    SETUP_CRON_STOPPED=false
}

# A run that ends between the stop of cron before MariaDB and
# setup_start_cron leaves cron stopped, and restart: unless-stopped keeps it
# stopped after a reboot too: the exit says so. Run from the EXIT trap.
SETUP_CRON_STOPPED=false
setup_cron_stopped_notice() {
    [ "$SETUP_CRON_STOPPED" = true ] || return 0
    echo -e "${YELLOW}cron is stopped: docker compose start cron, or re-run setup.sh${NC}"
}

# setup_add_exit_trap <command>: runs the command on exit before the EXIT
# trap already set, which an import over SSH uses to close its connection.
setup_add_exit_trap() {
    local command="$1" current

    current=$(trap -p EXIT)
    if [ -n "$current" ]; then
        eval "set -- $current"
        command="${command}; $3"
    fi
    # shellcheck disable=SC2064 # The command is complete now.
    trap "$command" EXIT
}

# docker compose up -d returns once the containers are started, whatever
# they do next: a PHP-FPM that exits at once restarts in a loop while Nginx
# answers 502, and an Nginx that does not serve the domain fails its probe.
# Before the setup calls itself complete, every service it started
# (setup_start_runtime_services, then cron) must run without restarting,
# and be healthy where the compose file gives it a healthcheck. The first
# probe of a container can come up to its interval (30 s) after it starts,
# so a service this run recreated is waited for, up to
# SETUP_RUNTIME_WAIT_SECONDS. No page is requested: a PHP error on every
# page, or a certificate problem, is not seen here. Each container is
# looked at twice at least, 2 s apart: one caught between two restarts
# runs, and only its restart count growing in between, or the restarting
# state Docker reports while it waits to start it again, shows the loop.
# The containers docker compose run leaves beside a service (kvsctl, a
# Manticore rebuild request or a command run by hand, exited or still
# running) are not the service and are skipped. Manticore must run without
# restarting, but its probe may fail meanwhile: Docker reports it starting
# during its start period, and a start that builds every index before
# searchd answers, on the request an import, a fresh database or search
# switched on again leaves (setup_request_manticore_rebuild), turns
# unhealthy after that period until the build ends, which a large import
# reaches before this check. So starting is enough for Manticore, and
# unhealthy too while that build goes on (setup_manticore_builds). A
# container that is missing, has exited, restarts or turns unhealthy fails
# at once, one still starting at the limit fails then, each with its state
# on standard error. Succeeds once every service is up.
SETUP_RUNTIME_WAIT_SECONDS=300
setup_verify_runtime_services() {
    local -a services=("${SETUP_RUNTIME_SERVICES[@]}")
    local -A restarts=() looks=()
    local service ids id state status health count code oneoff found pending deadline

    if [ "$SETUP_CRON_PENDING" = true ]; then
        services+=(cron)
    fi
    deadline=$((SECONDS + SETUP_RUNTIME_WAIT_SECONDS))
    while :; do
        pending=""
        for service in "${services[@]}"; do
            ids=$(database_docker_query compose ps -a -q "$service") || ids=""
            found=false
            while IFS= read -r id; do
                [ -n "$id" ] || continue
                state=$(database_docker_query inspect --format \
                    '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.RestartCount}} {{.State.ExitCode}} {{index .Config.Labels "com.docker.compose.oneoff"}}' "$id") || state=""
                read -r status health count code oneoff <<< "$state"
                if [ -z "${count:-}" ]; then
                    echo "ERROR: the state of the ${service} container could not be read." >&2
                    return 1
                fi
                [ "$oneoff" != True ] || continue
                found=true
                looks[$id]=$((${looks[$id]:-0} + 1))
                [ -n "${restarts[$id]+set}" ] || restarts[$id]=$count
                if [ "$count" != "${restarts[$id]}" ] || [ "$status" = restarting ]; then
                    echo "ERROR: the ${service} container restarts (exit code ${code}, ${count} restarts)." >&2
                    return 1
                fi
                case "$status:$health" in
                    exited:* | dead:* | removing:*)
                        echo "ERROR: the ${service} container has stopped (${status}, exit code ${code})." >&2
                        return 1
                        ;;
                    running:unhealthy)
                        if [ "$service" != manticore ] || ! setup_manticore_builds "$id"; then
                            echo "ERROR: the ${service} container is unhealthy: its healthcheck fails." >&2
                            return 1
                        fi
                        ;;
                    *:unhealthy)
                        echo "ERROR: the ${service} container is unhealthy: its healthcheck fails." >&2
                        return 1
                        ;;
                    running:none | running:healthy) ;;
                    running:starting)
                        [ "$service" = manticore ] || pending+=" ${service}"
                        ;;
                    *) pending+=" ${service}" ;;
                esac
                [ "${looks[$id]}" -ge 2 ] || pending+=" ${service}"
            done <<< "$ids"
            if [ "$found" != true ]; then
                echo "ERROR: the ${service} service has no container." >&2
                return 1
            fi
        done
        [ -n "$pending" ] || return 0
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "ERROR: still starting after ${SETUP_RUNTIME_WAIT_SECONDS} s:${pending}." >&2
            return 1
        fi
        sleep 2
    done
}

# Whether the Manticore container <id> builds every index on a rebuild
# request, before searchd answers: its entrypoint keeps kvs-requested-build
# in /var/run/manticore during that build (manticore/docker-entrypoint.sh,
# lib/manticore.sh), and no build of this start has left the reason it
# failed there (kvs-build-failed, kvs-rebuild-failed), which also fails its
# probe.
setup_manticore_builds() {
    # The shell of the container expands the arguments.
    # shellcheck disable=SC2016
    database_docker_query exec "$1" sh -c 'test -e "$1" && test ! -e "$2" && test ! -e "$3"' sh \
        /var/run/manticore/kvs-requested-build /var/run/manticore/kvs-build-failed \
        /var/run/manticore/kvs-rebuild-failed > /dev/null 2>&1
}

# KVS initialization was built before the SQL import started. Compose run
# has no --no-build flag, so refuse a missing cached image before it can build.
setup_resume_require_init_image() {
    local images image
    images=$(setup_resume_docker_query "Checking the saved initialization image..." \
        compose --profile setup config --images kvs-init) || return 1
    if [ -z "$images" ]; then
        echo "ERROR: the saved KVS initialization image could not be resolved; recovery stopped." >&2
        return 1
    fi
    while IFS= read -r image; do
        [ -n "$image" ] || continue
        if ! setup_resume_docker_query "Checking cached initialization images..." \
            image inspect --format '{{.Id}}' "$image" >/dev/null; then
            echo "ERROR: a previously built initialization image is unavailable ($image); recovery will not rebuild it. MariaDB and the staged import are preserved." >&2
            return 1
        fi
    done <<< "$images"
}

check_cloudflare_configuration() {
    case "${CLOUDFLARE_ENABLED:-false}" in
        true|false) ;;
        *) echo "ERROR: CLOUDFLARE_ENABLED must be true or false" >&2; return 1 ;;
    esac
    if [ "${CLOUDFLARE_ENABLED:-false}" = true ] && [ "${MODE:-single}" != single ]; then
        echo "ERROR: CLOUDFLARE_ENABLED=true supports single-site mode only; Caddy multi-site is not supported" >&2
        return 1
    fi
}

# Snapshot the selected rules in private staging. With no source the site
# supplies them. During recovery the source is already the saved record.
import_vouch_nginx_rewrites() {
    local site=$1 source=$2 mode=${3:-install} temporary sum record snapshot_output=/dev/null status=0
    if [ "$mode" = resume ]; then
        record=$source
        temporary=$record
    else
        record="$IMPORT_STAGING/${DOMAIN}.nginx_config.vouched"
        mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" || return 1
        temporary=$(mktemp "$IMPORT_STAGING/.nginx-rewrites.XXXXXX") || return 1
    fi
    if [ -n "$source" ] && [ "$mode" != resume ] && ! cp -- "$source" "$temporary"; then
        rm -f -- "$temporary"
        return 1
    fi
    if [ -n "$source" ] && ! sum=$(sha256sum < "$temporary"); then
        if [ "$mode" != resume ]; then rm -f -- "$temporary"; fi
        return 1
    fi
    if [ -z "$source" ]; then snapshot_output=$temporary; fi
    # Open the trusted snapshot before changing directory. All site-side
    # names below are relative to the pinned working directory.
    (
        set -o pipefail
        local name=nginx_config.txt identity pending current
        if [ -n "$source" ]; then
            mkdir -p -- "$site" || exit 1
        fi
        cd -P -- "$site" || exit 1
        if [ ! -e _INSTALL ] && [ ! -L _INSTALL ]; then mkdir _INSTALL || exit 1; fi
        identity=$(stat -c '%d:%i' -- _INSTALL) || exit 1
        if [ -L _INSTALL ] || [ ! -d _INSTALL ] ||
            ! cd -P -- _INSTALL || [ "$(stat -c '%d:%i' .)" != "$identity" ]; then
            echo "ERROR: refusing unsafe rewrite directory at $site/_INSTALL" >&2
            exit 1
        fi
        if [ -L "$name" ] || { [ -e "$name" ] && [ ! -f "$name" ]; }; then
            echo "ERROR: refusing unsafe rewrite file at $site/_INSTALL/$name" >&2
            exit 1
        fi
        if [ -z "$source" ]; then
            dd if="$name" iflag=nofollow,nonblock status=none >&4 || exit 1
            exit 0
        fi
        if [ "$mode" = resume ] && [ -f "$name" ]; then
            current=$(dd if="$name" iflag=nofollow,nonblock status=none | sha256sum) || exit 1
            [ "$current" != "$sum" ] || exit 0
        fi
        # The name is only a candidate until dd creates it exclusively.
        pending=$(mktemp -u .nginx-rewrites.XXXXXXXXXX) || exit 1
        umask 022
        dd of="$pending" conv=excl status=none <&3 || exit 1
        if ! mv -fT -- "$pending" "$name"; then rm -f -- "$pending"; exit 1; fi
        if [ "$mode" = resume ]; then echo "  Nginx rewrites:  the rules of the interrupted pass put back into $site/_INSTALL/$name"; fi
    ) 3< "$temporary" 4>> "$snapshot_output" || status=$?
    if [ "$status" != 0 ] || { [ -z "$source" ] && ! sum=$(sha256sum < "$temporary"); }; then
        if [ "$mode" != resume ]; then rm -f -- "$temporary"; fi
        return 1
    fi
    if [ "$mode" != resume ]; then mv -f -- "$temporary" "$record" || return 1; fi
    export KVS_NGINX_REWRITES_SHA256="${sum%% *}"
}

# import_resume_nginx_rewrites <staging directory>
# --resume-import skips the transfer and the choice of rules
# (import_ensure_nginx_rewrites, which records them), so the init
# gets the rules the interrupted pass vouched for from its record. They go
# back into _INSTALL/nginx_config.txt when the site no longer has them as
# they were. Without a record that pass vouched for none, and the init
# takes the rules of the archive or the include already in place.
import_resume_nginx_rewrites() {
    local record="$1/${DOMAIN}.nginx_config.vouched"

    unset KVS_NGINX_REWRITES_SHA256
    [ -e "$record" ] || [ -L "$record" ] || return 0
    if [ ! -f "$record" ] || [ ! -s "$record" ]; then
        echo "ERROR: the nginx rewrite rules kept for this import ($record) are unreadable or empty; recovery stopped." >&2
        return 1
    fi
    import_vouch_nginx_rewrites "$IMPORT_SITE_DIR" "$record" resume || {
        echo "ERROR: the nginx rewrite rules of this import could not be put back into $IMPORT_SITE_DIR/_INSTALL/nginx_config.txt; recovery stopped." >&2
        return 1
    }
}

nginx_has_public_certificate() {
    local expected_provider="${1:-public}"

    local -a probe=(exec -T -e KVS_CERT_PROVIDER="$expected_provider" nginx sh)
    if [ "${2:-}" = volume ]; then
        probe=(run --rm --no-deps -T --entrypoint sh -e KVS_CERT_PROVIDER="$expected_provider" nginx)
    fi

    docker compose "${probe[@]}" -c '
        # Reserve 42 for a certificate that was successfully examined.
        export LC_ALL=C
        probe_error() { echo "ERROR: Nginx certificate probe: $*" >&2; exit 1; }
        cert="/etc/nginx/ssl/${DOMAIN}/cert.pem"
        key="/etc/nginx/ssl/${DOMAIN}/key.pem"
        ca_bundle=/etc/ssl/certs/ca-certificates.crt
        # An empty mount is expected on first install. A dangling link is still an entry.
        if [ "$KVS_CERT_PROVIDER" = public ] && [ ! -e "$cert" ] && [ ! -L "$cert" ] &&
            [ ! -e "$key" ] && [ ! -L "$key" ]; then
            require_directory() {
                [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ] || probe_error "inaccessible $1"
            }
            require_directory /etc/nginx/ssl
            site_dir=${cert%/*}
            if [ -e "$site_dir" ] || [ -L "$site_dir" ]; then require_directory "$site_dir"; fi
            exit 43
        fi
        for file in "$cert" "$key" "$ca_bundle"; do
            [ -r "$file" ] && [ -s "$file" ] || probe_error "missing, empty or unreadable $file"
        done
        san=$(openssl x509 -in "$cert" -noout -ext subjectAltName) || probe_error "openssl x509 subjectAltName"
        names=$(sed "1d; s/^[[:space:]]*//; s/[[:space:]]*$//" <<EOF
$san
EOF
        ) || probe_error "sed subjectAltName"
        www=${USE_WWW:-false}
        case "$DOMAIN" in *.*.*) ;; *.*) www=true ;; esac
        if [ "$www" = true ]; then
            case "$names" in
                "DNS:$DOMAIN, DNS:www.$DOMAIN"|"DNS:www.$DOMAIN, DNS:$DOMAIN") ;;
                *) exit 42 ;;
            esac
        else
            [ "$names" = "DNS:$DOMAIN" ] || exit 42
        fi
        start=$(openssl x509 -in "$cert" -noout -startdate) || probe_error "openssl x509 startdate"
        end=$(openssl x509 -in "$cert" -noout -enddate) || probe_error "openssl x509 enddate"
        start=$(date -u -d "${start#notBefore=}" +%s) || probe_error "date notBefore"
        end=$(date -u -d "${end#notAfter=}" +%s) || probe_error "date notAfter"
        now=$(date -u +%s) || probe_error "date current time"
        [ "$start" -le "$now" ] && [ "$now" -lt "$end" ] || {
            [ "$?" = 1 ] || probe_error "invalid date output"
            exit 42
        }
        subject=$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253) || probe_error "openssl x509 subject"
        issuer=$(openssl x509 -in "$cert" -noout -issuer -nameopt RFC2253) || probe_error "openssl x509 issuer"
        [ "${subject#subject=}" != "${issuer#issuer=}" ] || exit 42
        verify_status=0
        verification=$(openssl verify -purpose sslserver -CAfile "$ca_bundle" -untrusted "$cert" "$cert" 2>&1) || verify_status=$?
        if [ "$verify_status" != 0 ]; then
            # verify returns 2 for a chain rejection. Require a certificate
            # diagnostic as well: an invocation or trust-store error is fatal.
            if [ "$verify_status" = 2 ]; then
                rejected=false
                while IFS=" " read -r label number at depth reason; do
                    [ "$label" = error ] && [ "$at" = at ] || continue
                    case "$depth:$reason" in [0-9]*:"depth lookup: "*) ;; *) continue ;; esac
                    case "$number" in
                        2|7|9|10|18|19|20|21|22|23|25|26|27|28|32|34|47|66|67|68|79) rejected=true ;;
                        *) probe_error "openssl verify: $verification" ;;
                    esac
                done <<EOF
$verification
EOF
                [ "$rejected" = false ] || exit 42
            fi
            probe_error "openssl verify ($verify_status): $verification"
        fi
        case "$KVS_CERT_PROVIDER" in
            public) ;;
            letsencrypt)
                case "$issuer" in
                    *"O=Let"*"s Encrypt"*) ;;
                    *) exit 42 ;;
                esac
                ;;
            zerossl)
                case "$issuer" in
                    *"O=ZeroSSL"*|*"CN=ZeroSSL"*) ;;
                    *) exit 42 ;;
                esac
                ;;
            *) probe_error "unknown provider $KVS_CERT_PROVIDER" ;;
        esac
        cert_public_key=$(openssl x509 -in "$cert" -pubkey -noout) || probe_error "openssl x509 public key"
        private_public_key=$(openssl pkey -in "$key" -pubout -passin pass:) || probe_error "openssl pkey"
        [ "$cert_public_key" = "$private_public_key" ] || exit 42
    ' >/dev/null
}

# Print the installed version for diagnostics and check it against a stable
# minimum. At the minimum core, kvsctl's planCompose accepts packaging
# revisions and Docker Desktop builds but requires a final release.
compose_version_at_least() {
    local minimum=$1 version core suffix
    local build='^(\+[A-Za-z0-9.-]+(~[0-9][0-9.]*)?|-desktop\.[0-9]+|-[0-9]+)$'
    version=$(docker compose version 2>/dev/null) || return 1
    version=${version#Docker Compose version }
    version=${version#v}
    printf '%s\n' "$version"
    [[ $version =~ ^([0-9]+\.[0-9]+\.[0-9]+)(.*)$ ]] || return 1
    core=${BASH_REMATCH[1]}
    suffix=${BASH_REMATCH[2]}
    [[ ! $core =~ (^|\.)0[0-9] ]] || return 1
    if [[ $core == "$minimum" ]]; then
        [[ -z $suffix || $suffix =~ $build ]]
    else
        [[ $(printf '%s\n' "$minimum" "$core" | sort -V | head -n 1) == "$minimum" ]]
    fi
}

# The receipt is saved before the marker and the staged dump go, and before
# the last services are checked: a resume run after that finds neither. The
# volume is never replaced without dropping the receipt first.
setup_resume_completed_notice() {
    [ -n "${KVS_IMPORT_COMPLETED:-}" ] || return 0
    echo "The import did complete on ${KVS_IMPORT_COMPLETED}, there is nothing left to resume. Run ./setup.sh without --resume-import and without an import source: it keeps the database, finishes the cleanup and starts the services." >&2
}

setup_resume_import() {
    local key site_info snapshot state project marker resume_library wait_budget="${MARIADB_WAIT_SECONDS:-0}" compose_version
    # The initializers run with "docker compose run --pull missing", which
    # Docker Compose has from 2.32.2 on. A resume skips the pre-flight
    # checks, so say it here rather than after the wait for the replay.
    if ! compose_version=$(compose_version_at_least 2.32.2); then
        echo "ERROR: --resume-import needs Docker Compose 2.32.2 or newer, the first whose docker compose run takes --pull; found ${compose_version:-none}. Nothing was changed: upgrade Docker Compose, then resume again." >&2
        return 1
    fi
    echo "Inspecting the saved import configuration and existing MariaDB container..."
    resume_library="$SETUP_SCRIPT_DIR/lib/import-resume.sh"

    if [ ! -f .env ] || [ ! -f docker-compose.yml ] || [ ! -f "$resume_library" ]; then
        echo "ERROR: run --resume-import from the existing docker directory with its saved .env and recovery helpers." >&2
        return 1
    fi
    import_protect_supplied_dump || return 1
    import_remove_transfers validate || return 1
    # Resume the saved installation. Ignore shell overrides from the initial
    # import command, including alternate Compose files, images and domains.
    unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE
    unset DOMAIN SITE_PREFIX TABLES_PREFIX MODE SSL_PROVIDER DEV_SSL_INTELLIGENT KVS_ADMIN_PASSWORD
    while IFS= read -r key; do
        [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
        unset "$key"
    done < <(sed -n -E 's/^([A-Z][A-Z0-9_]*)=.*/\1/p' .env .env.example 2>/dev/null | sort -u)
    set -a
    source .env
    set +a
    check_cloudflare_configuration || return 1
    MARIADB_WAIT_SECONDS=$wait_budget
    if ! validate_domain "${DOMAIN:-}"; then
        echo "ERROR: restore the installed ASCII hostname (punycode for an international domain) in DOMAIN in .env before recovery." >&2
        return 1
    fi
    if [[ ! "${TABLES_PREFIX:-}" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
        if LC_ALL=C.UTF-8 expr + "${TABLES_PREFIX:-}" : '[[:alnum:]_]\{1,32\}$' >/dev/null; then
            echo "WARNING: keeping non-ASCII TABLES_PREFIX '$TABLES_PREFIX' only because this site already uses it. To migrate, rename the database tables and update tables_prefix in setup.php and TABLES_PREFIX in .env together." >&2
        else
            echo "ERROR: check TABLES_PREFIX in .env against the installed tables and setup.php before recovery." >&2
            return 1
        fi
    fi
    if [[ ! "${COMPOSE_PROJECT_NAME:-}" =~ ^[abcdefghijklmnopqrstuvwxyz0123456789][abcdefghijklmnopqrstuvwxyz0123456789_-]*$ ]]; then
        echo "ERROR: restore the installed ASCII Compose project name in COMPOSE_PROJECT_NAME and SITE_PREFIX in .env before recovery." >&2
        return 1
    fi
    check_mariadb_stop_grace_period || return 1
    MODE=${MODE:-single}
    SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
    USE_WWW=${USE_WWW:-false}
    DISABLE_KVS_SUPPORT_ACCESS=${DISABLE_KVS_SUPPORT_ACCESS:-false}
    resolve_public_port_configuration || return 1
    IMPORT_RESUME_CONTAINER=$(compose_service_container mariadb "" setup_resume_docker_query "Locating the existing MariaDB container...") || return 1
    if [[ ! "$IMPORT_RESUME_CONTAINER" =~ ^[a-f0-9]{12,64}$ ]]; then
        echo "ERROR: recovery requires exactly one existing MariaDB container; it will not create one." >&2
        return 1
    fi
    snapshot=$(setup_resume_database_snapshot "$IMPORT_RESUME_CONTAINER") || return 1
    IFS=$'\t' read -r project state IMPORT_RESUME_MOUNT IMPORT_RESUME_STARTED_AT <<< "$snapshot"
    if [ "$project" != "$COMPOSE_PROJECT_NAME" ] || [ "$state" != 'running 0 false' ] ||
        [ -z "$IMPORT_RESUME_MOUNT" ] || [ -z "$IMPORT_RESUME_STARTED_AT" ]; then
        echo "ERROR: the saved project must have a running, unrestarted MariaDB container with its existing data volume." >&2
        return 1
    fi
    IMPORT_MODE=true
    IMPORT_SOURCE=resume
    IMPORT_SITE_DIR="/var/www/$DOMAIN"
    if ! site_info=$(import_validate_site "$IMPORT_SITE_DIR" "$TABLES_PREFIX"); then
        echo "ERROR: the previously copied site is unavailable; recovery will not transfer or replace files." >&2
        return 1
    fi
    IMPORT_SITE_VERSION=$(import_field "$site_info" 1)
    IMPORT_TABLES_PREFIX=$(import_field "$site_info" 3)
    if [ "$IMPORT_TABLES_PREFIX" != "$TABLES_PREFIX" ]; then
        echo "ERROR: the copied site's table prefix differs from saved .env." >&2
        return 1
    fi
    IMPORT_RAW_DUMP=""
    IMPORT_STAGING=""
    IMPORT_NATIVE_STAGE=""
    IMPORT_DUMP_TABLES=""
    KVS_ADMIN_PASSWORD_PROVIDED=false
    KVS_ADMIN_PASSWORD_GENERATED=false
    KEEP_EXISTING_DB=true
    # Missing service images may not have been pulled before the import wait.
    # Reuse cached images and allow the unfinished services to fetch theirs.
    SETUP_RUN_FLAGS=(--pull missing)
    # shellcheck source=lib/import-resume.sh
    source "$resume_library"
    import_resume_discover mariadb/init "$DOMAIN" "$TABLES_PREFIX" || { setup_resume_completed_notice; return 1; }
    echo "Resuming the staged import with the existing MariaDB container and saved configuration."
    database_wait_ready "$MARIADB_WAIT_SECONDS" || return 1
    setup_resume_assert_database || return 1
    marker=$(import_resume_marker "$DOMAIN" "$TABLES_PREFIX") || { setup_resume_completed_notice; return 1; }
    echo "Checking the final token in the staged dump (compressed SQL is read once; no SQL is replayed)."
    IMPORT_TOKEN=$(import_resume_token "$IMPORT_STAGED_DUMP") || return 1
    [ "$marker" = "$IMPORT_TOKEN" ] || {
        echo "ERROR: the database marker differs from this staged import; finalization is refused." >&2
        return 1
    }
    import_resume_verify "$DOMAIN" "$TABLES_PREFIX" "$IMPORT_TOKEN" || return 1
    import_resume_nginx_rewrites "$(pwd)/import" || return 1
    setup_resume_assert_database
}

import_protect_supplied_dump() {
    local supplied=${1-${IMPORT_DB_DUMP:-}} match
    [ -n "$supplied" ] || return 0
    IMPORT_OPERATOR_DUMP=$supplied
    [ -d mariadb/init ] && [ -e "$supplied" ] || return 0
    supplied=$(realpath -e -- "$supplied") || return 1
    # Include the payload inside a reserved native stage. A second mount
    # of the init directory can give the same input another absolute path.
    match=$(find -H mariadb/init -mindepth 1 \
        ! -path 'mariadb/init/*kvs-import*' ! -path mariadb/init/.import-transfers -prune -o \
        -samefile "$supplied" -printf x -quit) || return 1
    if [ -n "$match" ]; then
        echo "WARNING: keeping IMPORT_DB_DUMP at $IMPORT_OPERATOR_DUMP. Move the supplied dump outside mariadb/init before running setup." >&2
        return 1
    fi
}

# Used by both normal completion and --resume-import.
import_remove_transfers() {
    local record=mariadb/init/.import-transfers name expected file identity i
    local complete=false identity_pattern='^[0-9]+:[0-9]+:[0-9]+:[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{9} [+]0000$'
    local -a names=() identities=()
    [ -e "$record" ] || [ -L "$record" ] || return 0
    if [ ! -f "$record" ] || [ -L "$record" ] || [ -L import ]; then
        echo "ERROR: check $record and the import directory before retrying cleanup." >&2
        return 1
    fi
    while :; do
        IFS= read -r -d '' name || break
        if [ -z "$name" ]; then
            # The empty name terminates the registry. Require EOF after it.
            if [ "${#names[@]}" -gt 0 ] && ! IFS= read -r -d '' name && [ -z "$name" ]; then
                complete=true
            fi
            break
        fi
        if ! IFS= read -r -d '' expected || [[ ! $expected =~ $identity_pattern ]]; then break; fi
        case "$name" in
            */*) break ;;
            *.sql|*.sql.gz|*.sql.xz|*.sql.zst|*.mariadb.tar.gz|*.mariadb.tar.zst|kvs-export.manifest) ;;
            *) break ;;
        esac
        names+=("$name")
        identities+=("$expected")
    done < "$record" || return 1
    if [ "$complete" != true ]; then
        echo "ERROR: check $record for an incomplete or invalid transfer name or identity before retrying cleanup." >&2
        return 1
    fi
    [ "${1:-}" != validate ] || return 0
    for i in "${!names[@]}"; do
        file=import/${names[i]}
        [ -e "$file" ] || [ -L "$file" ] || continue
        if [ -f "$file" ] && [ ! -L "$file" ] &&
            [ ! "$file" -ef "${IMPORT_OPERATOR_DUMP:-}" ] &&
            identity=$(import_transfer_identity "$file") && [ "$identity" = "${identities[i]}" ]; then
            rm -f -- "$file" || return 1
        else
            echo "WARNING: keeping $file because it changed or was supplied as IMPORT_DB_DUMP." >&2
        fi
    done
    rm -f -- "$record"
}

if [ "$RESUME_IMPORT" != true ]; then
if [ "$DEV_MODE" = true ]; then
    echo ""
    echo "🔧 DEV MODE ENABLED"
    echo "  • Docker builds without cache (force fresh build)"
    echo "  • Intelligent SSL: reuse Let's Encrypt if exists, else self-signed"
    echo "  • Skip GeoIP database download"
    echo "  • Stops existing containers and deletes the database volume of an"
    echo "    existing installation (the site starts with an empty database)"
    echo "  • Manticore defaults to disabled; explicit and saved choices are kept"
    echo ""

    # Enable headless mode with dev-specific overrides
    export HEADLESS=y
    export DEV_SSL_INTELLIGENT=true  # Smart SSL detection (check existing cert)
    export GEOIP_CHOICE=2            # Skip GeoIP download
    export VOLUME_CHOICE=1           # Delete volumes (clean slate)
    export STOP_EXISTING=Y           # Always stop existing
    export DNS_CHOICE=2              # Continue anyway (localhost testing)
    # The headless search selector defaults to disabled, while preserving
    # an explicit choice or an enabled search service from .env.
    # DOMAIN and EMAIL are not given defaults here: an exported default
    # counts as an explicit override and replaced the saved domain and
    # address. The saved ones are kept; the dev address only fills in where
    # none was given or saved (after .env is read).

    # Docker build flags
    DOCKER_BUILD_FLAGS="--no-cache"
fi

#################################################################
# Headless mode defaults (inherit from parent kvs-install.sh)
# VOLUME_CHOICE_DEFAULT records that VOLUME_CHOICE below is the headless
# default, not the operator's answer: a change of MariaDB series in place
# needs the answer (ask_existing_volume).
VOLUME_CHOICE_DEFAULT=false
if [[ "$HEADLESS" == "y" ]]; then
    # PREFIX_CHOICE, SSL_CHOICE and CACHE_CHOICE are left unset on purpose: a
    # default of 1 here overrides what .env already holds (a saved prefix, SSL
    # provider or cache) on every headless re-run. When one is not given, the
    # selection points below keep the saved value, and a prefix that is really
    # being chosen (a fresh .env, or a new domain) takes the default 1.
    DB_CHOICE=${DB_CHOICE:-1}               # 1=the newest LTS (MARIADB_LTS_VERSIONS)
    IONCUBE_CHOICE=${IONCUBE_CHOICE:-1}     # 1=yes, 2=no
    # An existing database volume: 1=delete it, 2=keep it, 3=exit. Kept by
    # default; on a change of MariaDB series only an explicit 2 upgrades it.
    [ -n "${VOLUME_CHOICE:-}" ] || VOLUME_CHOICE_DEFAULT=true
    VOLUME_CHOICE=${VOLUME_CHOICE:-2}
    STOP_EXISTING=${STOP_EXISTING:-Y}       # Y=stop existing containers
    DNS_CHOICE=${DNS_CHOICE:-2}             # 1=retry, 2=continue anyway, 3=exit
    GEOIP_CHOICE=${GEOIP_CHOICE:-1}         # 1=download GeoLite2-Country, 2=skip
    KEEP_VERSION=${KEEP_VERSION:-Y}         # Keep existing MariaDB version from .env by default
    SKIP_PRESS_ENTER=1                      # Skip "press enter" prompts
    # Note: PREFLIGHT_BYPASS can be set as environment variable (no default)
fi

# DNS_CHOICE and the pace of its retries, given beforehand (headless runs,
# or exported in an interactive one), are checked here, before anything is
# written or stopped, so a typo changes nothing: the DNS check refused an
# unknown DNS_CHOICE only once .env had been rewritten and, on a re-run,
# the running stack stopped for the port check. The counts are read in
# base 10: with a leading zero, bash arithmetic took them as octal (08 an
# error, 010 eight).
validate_dns_settings() {
    local name unit value
    case ${DNS_CHOICE:-} in
        ''|1|2|3) ;;
        *)
            echo -e "${RED}ERROR: DNS_CHOICE=${DNS_CHOICE} is not one of 1 (retry), 2 (continue anyway) or 3 (exit)${NC}" >&2
            return 1
            ;;
    esac
    for name in DNS_RETRY_ATTEMPTS DNS_RETRY_DELAY; do
        value=${!name:-}
        [ -n "$value" ] || continue
        if [[ ! "$value" =~ ^[0-9]{1,6}$ ]]; then
            unit=retries
            [ "$name" = DNS_RETRY_DELAY ] && unit=seconds
            echo -e "${RED}ERROR: ${name}=${value} is not a number of ${unit} from 0 to 999999${NC}" >&2
            return 1
        fi
        printf -v "$name" '%d' "$((10#$value))"
    done
    DNS_RETRY_ATTEMPTS=${DNS_RETRY_ATTEMPTS:-10}
    DNS_RETRY_DELAY=${DNS_RETRY_DELAY:-30}
}
validate_dns_settings || exit 1

# A numbered choice given beforehand and not offered by its menu would fall
# through to a default there, such as Let's Encrypt for SSL_CHOICE=selfsigned:
# refused here too. DB_CHOICE and MODE_CHOICE have their own checks.
for numbered_choice in PREFIX_CHOICE:3 SSL_CHOICE:3 IONCUBE_CHOICE:2 CACHE_CHOICE:2 GEOIP_CHOICE:2 MANTICORE_CHOICE:2; do
    choice_name=${numbered_choice%:*}
    if [ -n "${!choice_name:-}" ] && [[ ! "${!choice_name}" =~ ^[1-${numbered_choice#*:}]$ ]]; then
        echo -e "${RED}ERROR: ${choice_name}=${!choice_name} is not a choice from 1 to ${numbered_choice#*:}${NC}" >&2
        exit 1
    fi
done

# Import of an existing site: one source at a time (lib/import.sh).
# Interactive runs choose in the questionnaire; headless runs set the
# variables.
IMPORT_MODE=false
IMPORT_SOURCE=""
IMPORT_ARCHIVE="${IMPORT_ARCHIVE:-}"
IMPORT_SITE_DIR="${IMPORT_SITE_DIR:-}"
IMPORT_DB_DUMP="${IMPORT_DB_DUMP:-}"
IMPORT_REMOTE_HOST="${IMPORT_REMOTE_HOST:-}"
IMPORT_REMOTE_PORT="${IMPORT_REMOTE_PORT:-}"
IMPORT_REMOTE_USER="${IMPORT_REMOTE_USER:-root}"
IMPORT_REMOTE_DIR="${IMPORT_REMOTE_DIR:-}"
IMPORT_SSH_KEY="${IMPORT_SSH_KEY:-}"
# The password of the SSH user, for runs nobody attends: handed to sshpass
# through its environment, never written to .env or anywhere else.
IMPORT_REMOTE_PASSWORD="${IMPORT_REMOTE_PASSWORD:-}"
# An explicit nginx fragment overrides automatic sources, including on re-runs.
IMPORT_NGINX_REWRITES="${IMPORT_NGINX_REWRITES:-}"
if [ -n "$IMPORT_NGINX_REWRITES" ] && [ "$IMPORT_NGINX_REWRITES" != source ] &&
    { [ ! -f "$IMPORT_NGINX_REWRITES" ] || [ ! -r "$IMPORT_NGINX_REWRITES" ] || [ ! -s "$IMPORT_NGINX_REWRITES" ]; }; then
    echo "ERROR: IMPORT_NGINX_REWRITES is not a readable, non-empty file" >&2
    exit 1
fi
# The site directory of an earlier import of the same old server under
# another domain (a development subdomain tried before the real one):
# taken over instead of transferred again.
IMPORT_REUSE_SITE_DIR="${IMPORT_REUSE_SITE_DIR:-}"
IMPORT_TAKEOVER_PLAN="" IMPORT_TAKEOVER_HELD="" IMPORT_TAKEOVER_MARKER=""
IMPORT_SIZE_TIMEOUT="${IMPORT_SIZE_TIMEOUT:-300}"
IMPORT_TRANSFER_JOBS="${IMPORT_TRANSFER_JOBS:-1}"
IMPORT_TRANSFER_CHUNK="${IMPORT_TRANSFER_CHUNK:-20000}"
IMPORT_TRANSFER_RETRIES="${IMPORT_TRANSFER_RETRIES:-8}"
IMPORT_TRANSFER_ORDER="${IMPORT_TRANSFER_ORDER:-name}"
IMPORT_DISKSTATS_INTERVAL="${IMPORT_DISKSTATS_INTERVAL:-30}"
# Each run decides on its own whether it takes the dump an earlier run
# received (import_reuse_dump): never written to .env, since the last pass
# needs a fresh dump.
case "${IMPORT_REUSE_DUMP:-}" in
    y|Y|yes|YES|true) IMPORT_REUSE_DUMP=yes ;;
    ''|n|N|no|NO|false) IMPORT_REUSE_DUMP=no ;;
    *) echo "ERROR: IMPORT_REUSE_DUMP must be yes or no" >&2; exit 1 ;;
esac
# A pass of the site files alone (import_files_only), decided by each run
# on its own like the dump reuse: never written to .env, since the pass
# that ends the migration loads a fresh dump.
case "${IMPORT_FILES_ONLY:-}" in
    y|Y|yes|YES|true) IMPORT_FILES_ONLY=yes ;;
    ''|n|N|no|NO|false) IMPORT_FILES_ONLY=no ;;
    *) echo "ERROR: IMPORT_FILES_ONLY must be yes or no" >&2; exit 1 ;;
esac
IMPORT_DATABASE_FORMAT="${IMPORT_DATABASE_FORMAT:-auto}"
IMPORT_DATABASE_FORMAT_REQUEST=$IMPORT_DATABASE_FORMAT
IMPORT_DATABASE_JOBS="${IMPORT_DATABASE_JOBS:-auto}"
IMPORT_DATABASE_JOBS_REQUEST=$IMPORT_DATABASE_JOBS
IMPORT_REMOTE_DATABASE_FORMAT=sql
case "$IMPORT_DATABASE_FORMAT" in
    auto|sql|directory) ;;
    *) echo "ERROR: IMPORT_DATABASE_FORMAT must be auto, sql or directory" >&2; exit 1 ;;
esac
if [[ "$IMPORT_DATABASE_JOBS" != auto && ! "$IMPORT_DATABASE_JOBS" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then
    echo "ERROR: IMPORT_DATABASE_JOBS must be auto or an integer from 1 to 32" >&2
    exit 1
fi
# What the transfer leaves behind and takes along, on top of what the
# exporter decides on its own; the choice of the first pass is kept in
# .env so the second pass repeats it.
IMPORT_EXCLUDE="${IMPORT_EXCLUDE-}"
IMPORT_INCLUDE="${IMPORT_INCLUDE-}"
IMPORT_EXCLUDE_PATTERNS=()
IMPORT_CHOICE="${IMPORT_CHOICE:-}"
IMPORT_SOURCES_GIVEN=0
if [ -n "$IMPORT_ARCHIVE" ]; then
    IMPORT_SOURCE=archive
    IMPORT_SOURCES_GIVEN=$((IMPORT_SOURCES_GIVEN + 1))
fi
if [ -n "$IMPORT_SITE_DIR" ] || [ -n "$IMPORT_DB_DUMP" ]; then
    if [ -z "$IMPORT_SITE_DIR" ] || [ -z "$IMPORT_DB_DUMP" ]; then
        echo "ERROR: IMPORT_SITE_DIR and IMPORT_DB_DUMP must be set together" >&2
        exit 1
    fi
    IMPORT_SOURCE=directory
    IMPORT_SOURCES_GIVEN=$((IMPORT_SOURCES_GIVEN + 1))
fi
if [ -n "$IMPORT_REMOTE_HOST" ]; then
    IMPORT_SOURCE=remote
    IMPORT_SOURCES_GIVEN=$((IMPORT_SOURCES_GIVEN + 1))
fi
if [ "$IMPORT_SOURCES_GIVEN" -gt 1 ]; then
    echo "ERROR: IMPORT_ARCHIVE, IMPORT_SITE_DIR with IMPORT_DB_DUMP, and IMPORT_REMOTE_HOST are exclusive" >&2
    exit 1
fi
if [ -n "$IMPORT_REUSE_SITE_DIR" ] && [ "$IMPORT_SOURCE" != remote ]; then
    echo "ERROR: IMPORT_REUSE_SITE_DIR goes with IMPORT_REMOTE_HOST: it takes over the files of an earlier import of the same old server" >&2
    exit 1
fi
if [ "$IMPORT_FILES_ONLY" = yes ] && [ "$IMPORT_SOURCE" != remote ]; then
    echo "ERROR: IMPORT_FILES_ONLY goes with IMPORT_REMOTE_HOST: it brings the site files up to date from the old server" >&2
    exit 1
fi
if [ "$IMPORT_FILES_ONLY" = yes ] && [ "$IMPORT_REUSE_DUMP" = yes ]; then
    echo "ERROR: IMPORT_FILES_ONLY receives no dump and loads none; IMPORT_REUSE_DUMP is for a pass that loads one" >&2
    exit 1
fi
if [ -n "$IMPORT_SOURCE" ]; then
    IMPORT_MODE=true
fi
IMPORT_SITE_VERSION=""
IMPORT_OLD_PATH=""
IMPORT_TABLES_PREFIX=""
IMPORT_DETECTED_DOMAIN=""
IMPORT_DUMP_TABLES=""
IMPORT_DUMP_INFO=""
IMPORT_DUMP_IDENTITY=""
IMPORT_STAGED_DUMP=""
IMPORT_NATIVE_STAGE=""
IMPORT_RAW_DUMP=""
IMPORT_RAW_MANIFEST=""
IMPORT_TOKEN=""
IMPORT_VOLUME_TO_DELETE=""
IMPORT_ARCHIVE_COMMAND=""
IMPORT_ARCHIVE_ROOT=""
IMPORT_ARCHIVE_DUMP=""
IMPORT_ARCHIVE_MANIFEST=""
IMPORT_ARCHIVE_MB=""
IMPORT_ARCHIVE_IGNORED=""
IMPORT_CLI_PACKAGE=false
IMPORT_CLI_APPLICATION_ARCHIVE=""
IMPORT_CLI_PACKAGE_IDENTITY=""
IMPORT_CLI_APPLICATION_IDENTITY=""
IMPORT_REMOTE_RSYNC=""
IMPORT_REMOTE_RSYNC_VERSION=""
IMPORT_REMOTE_COMPRESSOR=""
IMPORT_REMOTE_REPORT=""
# yes, no or empty: what the imported site's own files say of their encoding.
IMPORT_SITE_IONCUBE=""
# The nginx configuration of the old server, saved next to the import marker.
IMPORT_NGINX_CONFIG=""
# Raw dumps taken out of an archive or received from the old server wait
# here, outside the webroot, until they are prepared for MariaDB; the
# marker that binds /var/www/<domain> to its source lives here too.
IMPORT_STAGING="$(pwd)/import"
# shellcheck disable=SC2034  # Read by docker/lib/import.sh.
IMPORT_MARKER_DIR="$IMPORT_STAGING"
IMPORT_EXPORTER="$SETUP_SCRIPT_DIR/../kvs-export.sh"
# The links report of a site directory the operator saw, kept until the
# copy is over (import_check_site_links, import_recheck_site_links).
IMPORT_LINKS_SHOWN=""

# A completed import recorded in .env turns a repeated command line into an
# ordinary re-run; the database is replaced only on explicit consent.
import_check_completed() {
    local completed_on answer

    import_protect_supplied_dump || exit 1

    [ "$IMPORT_MODE" = true ] || return 0
    completed_on=${KVS_IMPORT_COMPLETED:-}
    [ -n "$completed_on" ] || return 0
    if [ "${VOLUME_CHOICE:-}" = "1" ]; then
        echo ""
        echo -e "${YELLOW}An import already completed on ${completed_on}; importing again (VOLUME_CHOICE=1 replaces the database).${NC}"
        return 0
    fi
    if [ "${HEADLESS:-}" != "y" ]; then
        echo ""
        echo -e "${YELLOW}An import already completed on ${completed_on}.${NC}"
        echo -n "Import again and replace the database? [y/N]: "
        prompt_read answer
        if [[ "$answer" =~ ^[Yy]$ ]]; then
            VOLUME_CHOICE=1
            return 0
        fi
    fi
    echo ""
    echo -e "${YELLOW}An import already completed on ${completed_on}; the import source is ignored for this run.${NC}"
    IMPORT_MODE=false
    IMPORT_SOURCE=""
}

# The table prefix the site runs with: the imported site's, the one of a
# site already in place, or the one of the KVS archive (ktvs_ for every
# archive KVS ships). The init reads setup.php itself inside the
# container; .env carries the value for the Manticore container and
# reconfigure.sh. Only identifier characters pass, since it lands in SQL.
kvs_tables_prefix() {
    local prefix archive setup="/var/www/$DOMAIN/admin/include/setup.php" saved=${TABLES_PREFIX:-}
    if [ "$IMPORT_MODE" = true ] && [ -n "$IMPORT_TABLES_PREFIX" ]; then
        prefix=$IMPORT_TABLES_PREFIX
    elif [ -f "$setup" ]; then
        # shellcheck source=/dev/null
        source "${SETUP_SCRIPT_DIR:-.}/init/lib/kvs-archive.sh" || return 1
        prefix=$(kvs_read_tables_prefix "$setup") || return 1
        if [ "${PREVIOUS_DOMAIN:-$DOMAIN}" = "$DOMAIN" ] && [ -n "$saved" ] && [ "$saved" != "$prefix" ]; then
            echo "ERROR: TABLES_PREFIX in $PWD/.env differs from tables_prefix in $setup. Check both against the installed tables before continuing." >&2
            return 1
        fi
        printf '%s\n' "$prefix"
        return 0
    else
        archive=$(setup_kvs_archive) || return 1
        if [ -n "$archive" ]; then
            # shellcheck source=/dev/null
            source "${SETUP_SCRIPT_DIR:-.}/init/lib/kvs-archive.sh" || return 1
            kvs_read_archive_prefix "$(realpath -- "$archive")"
            return
        fi
        prefix=ktvs_
        if [ -n "$saved" ] && [ "${PREVIOUS_DOMAIN:-$DOMAIN}" = "$DOMAIN" ] && [ "$IMPORT_MODE" != true ]; then
            prefix=$saved
            if LC_ALL=C.UTF-8 expr + "$prefix" : '[[:alnum:]_]\{1,32\}$' >/dev/null &&
                [[ ! "$prefix" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
                echo "WARNING: keeping non-ASCII TABLES_PREFIX '$prefix' only because this site already uses it. To migrate, rename the database tables and update tables_prefix in $setup and TABLES_PREFIX in .env together." >&2
                printf '%s\n' "$prefix"
                return 0
            fi
        fi
    fi
    if [[ ! "$prefix" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
        echo "ERROR: cannot use the table prefix. Check the imported setup.php or $PWD/.env before continuing." >&2
        return 1
    fi
    printf '%s\n' "$prefix"
}

# Keep the names and identities of the private copies that belong to this
# stage. A local IMPORT_DB_DUMP, even one under import/, has no entry.
import_record_transfers() {
    local record=mariadb/init/.import-transfers file identity temporary

    [ "$IMPORT_MODE" = true ] || return 0
    if [ -z "$IMPORT_RAW_DUMP" ]; then
        rm -f -- "$record"
        return
    fi
    temporary=$(mktemp mariadb/init/.import-transfers.XXXXXX) || return 1
    for file in "$IMPORT_RAW_DUMP" "${IMPORT_RAW_MANIFEST:-}"; do
        [ -n "$file" ] || continue
        identity=${IMPORT_RAW_DUMP_ID:-}
        if [ "$file" = "${IMPORT_RAW_MANIFEST:-}" ]; then identity=${IMPORT_RAW_MANIFEST_ID:-}; fi
        if [ "${file%/*}" != "$IMPORT_STAGING" ] || [ -L import ] || [ -z "$identity" ] ||
            ! printf '%s\0%s\0' "${file##*/}" "$identity" >> "$temporary"; then
            rm -f -- "$temporary"
            return 1
        fi
    done
    printf '\0' >> "$temporary" || { rm -f -- "$temporary"; return 1; }
    mv -fT -- "$temporary" "$record"
}

# The receipt is saved before the database marker and init files are removed.
# Without it, the volume may hold a partial import and must not be adopted.
import_check_leftover_dump() {
    local leftover prefix saved database record=mariadb/init/.import-transfers
    local scan_complete=false
    local -a entries=()

    [ "$IMPORT_MODE" != true ] || return 0
    [ -d mariadb/init ] || return 0
    # Only a successful scan emits the empty terminator. Keep the full
    # list, including dotfiles, before deciding whether cleanup can run.
    while IFS= read -r -d '' leftover; do
        if [ -z "$leftover" ]; then scan_complete=true; break; fi
        entries+=("$leftover")
    done < <(find -H mariadb/init -maxdepth 1 -name '*kvs-import*' -print0 && printf '\0')
    [ "$scan_complete" = true ] || exit 1
    [ "${#entries[@]}" -gt 0 ] || [ -e "$record" ] || [ -L "$record" ] || return 0
    leftover=${entries[0]:-$record}
    if [ -n "${KVS_IMPORT_COMPLETED:-}" ]; then
        echo "Finishing interrupted cleanup of the import completed on $KVS_IMPORT_COMPLETED."
        # Read only the saved installation's settings. Both a direct shell
        # override and an inherited variable interpolated by .env can name
        # another existing options table.
        # shellcheck disable=SC2016  # The clean child validates its own value.
        if [ -L mariadb ] || [ -L mariadb/init ] || ! saved=$(env -i "$BASH" -c '
            source ./.env >/dev/null || exit 1
            LC_ALL=C
            [[ ${DOMAIN:-} =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,63}$ ]] || exit 1
            # Pass exactly two fields to the caller. The saved prefix is
            # checked there under the same collation as an installed site.
            [[ ${TABLES_PREFIX:-} != *[[:space:]]* ]] || exit 1
            printf "%s %s" "$DOMAIN" "${TABLES_PREFIX:-}"
        '); then
            echo "WARNING: cleanup skipped. Check the MariaDB init directory and the saved DOMAIN and TABLES_PREFIX in .env." >&2
            exit 1
        fi
        read -r database prefix <<< "$saved"
        if ! LC_ALL=C.UTF-8 expr + "$prefix" : '[[:alnum:]_]\{1,32\}$' >/dev/null; then
            echo "WARNING: cleanup skipped. Check the saved TABLES_PREFIX in .env against the installed tables." >&2
            exit 1
        fi
        if [ -f "/var/www/$database/admin/include/setup.php" ]; then
            DOMAIN=$database PREVIOUS_DOMAIN=$database TABLES_PREFIX=$prefix kvs_tables_prefix >/dev/null || exit 1
        fi
        import_protect_supplied_dump "${IMPORT_OPERATOR_DUMP:-${IMPORT_DB_DUMP:-}}" || exit 1
        import_remove_transfers validate || exit 1
        for leftover in "${entries[@]}"; do
            if [ ! -L "$leftover" ]; then
                case "${leftover##*/}" in
                    10-kvs-import.sql|10-kvs-import.sql.gz|10-kvs-import.sql.xz|10-kvs-import.sql.zst|10-kvs-import-native.sh)
                        [ -f "$leftover" ] && continue ;;
                    10-kvs-import-native) [ -d "$leftover" ] && continue ;;
                esac
            fi
            echo "ERROR: inspect the unrecognized staged entry $leftover before retrying cleanup." >&2
            exit 1
        done
        if ! run_root_mariadb -u root "$database" -e "DELETE FROM ${prefix}options WHERE variable='KVS_INSTALL_IMPORT';"; then
            echo "ERROR: restore access to the existing database and rerun setup to finish cleanup. The stage was kept." >&2
            exit 1
        fi
        import_remove_transfers || exit 1
        for leftover in "${entries[@]}"; do
            if [ "$leftover" = mariadb/init/10-kvs-import-native ]; then
                rm -rf -- "$leftover" || exit 1
            else
                rm -f -- "$leftover" || exit 1
            fi
        done
        return 0
    fi
    echo -e "${RED}ERROR: an earlier import did not complete ($leftover is still staged) and the database may be partial.${NC}"
    echo "Run the import again with VOLUME_CHOICE=1 to replace the database, or remove the staged dump to keep the database as it is."
    exit 1
}

# Default PHP runtime based on the KVS release and its ionCube encoding.
# Versions with an official php:<version>-fpm image this stack can build.
# PHP 7.4 is not one of them (refuse_unbuildable_kvs_php says why).
readonly SUPPORTED_PHP_VERSIONS="8.1 8.2 8.3 8.4"

php_version_is_supported() {
    local candidate="$1"
    local supported

    for supported in $SUPPORTED_PHP_VERSIONS; do
        [ "$candidate" = "$supported" ] && return 0
    done
    return 1
}

# Read the recommended PHP version for the KVS release that will run. An
# import says its version itself, then the archive in kvs-archive/ (setup
# refuses an archive that does not match the imported site), then the site
# in place when the import copied it already. Outside an import, a site in
# place decides before the archive: kvs-init extracts the archive only into
# an empty directory, and a site updated from the KVS admin panel since then
# runs a newer release than the archive name says. The archive name decides
# for a new installation. Prints the KVS version, the PHP version and the
# source that gave them (import, archive or site), separated by tabs; prints
# nothing and fails when none gives a version.
kvs_documented_php_version() {
    local site="${1:-/var/www/${DOMAIN:-}}"
    local kvs_file
    local kvs_version=""
    local source
    local major
    local minor
    local patch
    local -a sources=(site archive)

    if [ "${IMPORT_MODE:-false}" = true ]; then
        sources=(import archive site)
    fi
    for source in "${sources[@]}"; do
        case "$source" in
            import)
                kvs_version=$(printf '%s' "${IMPORT_SITE_VERSION:-}" | grep -oP '^[0-9]+\.[0-9]+\.[0-9]+' || echo "")
                ;;
            archive)
                kvs_file=$(setup_kvs_archive) || return 1
                if [ -n "$kvs_file" ]; then
                    kvs_version=$(basename "$kvs_file" | grep -oP 'KVS_\K[0-9]+\.[0-9]+\.[0-9]+' || echo "")
                fi
                ;;
            site)
                if [ -f "$site/admin/include/version.php" ] &&
                    declare -F import_read_kvs_version > /dev/null; then
                    kvs_version=$(import_read_kvs_version "$site" 2>/dev/null | grep -oP '^[0-9]+\.[0-9]+\.[0-9]+' || echo "")
                fi
                ;;
        esac
        [ -z "$kvs_version" ] || break
    done
    [ -n "$kvs_version" ] || return 1

    major=$(echo "$kvs_version" | cut -d. -f1)
    minor=$(echo "$kvs_version" | cut -d. -f2)
    patch=$(echo "$kvs_version" | cut -d. -f3)

    # 7.0.3+ archives can target the PHP 8.2 Encoder, incompatible with
    # PHP 8.1. PHP 8.3 runs those files and is recommended by Kernel Team.
    # 6.2.1 through 7.0.2 keep PHP 8.1; older releases keep PHP 7.4.
    if [ "$major" -lt 6 ] ||
        { [ "$major" -eq 6 ] && [ "$minor" -lt 2 ]; } ||
        { [ "$major" -eq 6 ] && [ "$minor" -eq 2 ] && [ "$patch" -eq 0 ]; }; then
        printf '%s\t%s\t%s\n' "$kvs_version" "7.4" "$source"
    elif [ "$major" -gt 7 ] ||
        { [ "$major" -eq 7 ] && { [ "$minor" -gt 0 ] || [ "$patch" -ge 3 ]; }; }; then
        printf '%s\t%s\t%s\n' "$kvs_version" "8.3" "$source"
    else
        printf '%s\t%s\t%s\n' "$kvs_version" "8.1" "$source"
    fi
}

# The PHP series the site in place runs, as an earlier run of this script
# selected it and saved it in .env (PHP_VERSION). It is printed only on a
# re-run outside an import, with a site in place under /var/www/<domain>:
# an import selects for the site it brings. A run saves the build base of
# the series it selected right after (set_php_bases), so PHP_FPM_BASE must
# name the same series: the PHP_VERSION of a .env copied from .env.example
# (by setup.sh or kvs-install.sh), whose PHP_FPM_BASE is empty, is a
# fallback no run selected, as is one changed by hand since. A .env of a
# release before 26.10.0 has no PHP_FPM_BASE either: the series is selected
# as before, and saved with its base for the next run. Prints nothing and
# fails otherwise, or when the saved series is not one this stack builds.
saved_php_version() {
    local saved base

    [ "${IMPORT_MODE:-false}" != true ] || return 1
    [ -f "/var/www/${DOMAIN:-}/admin/include/setup.php" ] || return 1
    [ -f .env ] || return 1
    # .env is read as setup.sh reads it, in a subshell: a PHP_VERSION of the
    # shell is not the one saved.
    # shellcheck disable=SC1091
    saved=$(PHP_VERSION='' PHP_FPM_BASE=''; source ./.env > /dev/null 2>&1; printf '%s\t%s' "${PHP_VERSION:-}" "${PHP_FPM_BASE:-}") || return 1
    base=${saved#*$'\t'}
    saved=${saved%%$'\t'*}
    php_version_is_supported "$saved" || return 1
    case "$base" in
        "php:${saved}-"*) ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$saved"
}

# KVS 6.2.0 and older documents PHP 7.4, which this stack does not build:
# the php:7.4 images are Debian 11, which lacks packages the PHP-FPM and cron
# images install, and PHP 7.4 no longer receives security fixes. Such a site
# is refused before anything is stopped or built, unless KVS_PHP_VERSION
# names a version this stack builds, which only unencoded files can run on,
# or a re-run finds the site in place on such a version (saved_php_version):
# only KVS_PHP_VERSION could have put it there. It runs once the version of
# the site can be known (the site in place, the archive, or the site of an
# import) and again when the PHP version is selected, since the archive may
# be copied in meanwhile. Fails with the reason printed; succeeds for any
# other site, or when no version is known. A site in place that decided is
# named: kvs-init does not extract an archive over it, so a newer archive in
# kvs-archive/ changes nothing.
refuse_unbuildable_kvs_php() {
    local marker kvs_version documented source

    if [ -n "${KVS_PHP_VERSION:-}" ]; then
        php_version_is_supported "$KVS_PHP_VERSION" && return 0
        echo -e "${RED}ERROR: Unsupported PHP version: $KVS_PHP_VERSION${NC}"
        echo "Supported versions: $SUPPORTED_PHP_VERSIONS"
        return 1
    fi
    marker=$(kvs_documented_php_version) || return 0
    IFS=$'\t' read -r kvs_version documented source <<< "$marker"
    php_version_is_supported "$documented" && return 0
    saved_php_version > /dev/null && return 0
    echo -e "${RED}ERROR: KVS ${kvs_version} needs PHP ${documented}, which this Docker installation does not build.${NC}"
    echo "The php:${documented} images are based on Debian 11, which lacks packages the PHP-FPM and cron"
    echo "images install, and PHP ${documented} no longer receives security fixes. Nothing was stopped or built."
    if [ "$source" = site ] && [ "${IMPORT_MODE:-false}" != true ]; then
        echo "  - The site in /var/www/${DOMAIN:-} is KVS ${kvs_version}, and kvs-init does not extract an archive"
        echo "    over a site: update that site itself to KVS 6.2.1 or newer, which runs on PHP 8.1."
    else
        echo "  - Use an archive, or for an import a site, of KVS 6.2.1 or newer, which runs on PHP 8.1."
    fi
    echo "  - Or install KVS ${kvs_version} without Docker: the standalone installation of kvs-install.sh"
    echo "    installs PHP ${documented}."
    echo "  - Or, only if its files are not IonCube encoded, run setup.sh again with KVS_PHP_VERSION set"
    echo "    to one of ${SUPPORTED_PHP_VERSIONS}, which Kernel Team has not tested with this release."
    return 1
}

# The questionnaire: which source, then what it holds. Headless runs come
# here with the source already chosen through the environment.
select_import_source() {
    local answer chosen=no unfinished

    if [ -z "$IMPORT_SOURCE" ] && [ "${HEADLESS:-}" != "y" ]; then
        echo ""
        echo -e "${CYAN}Import an existing KVS site (experimental)?${NC}"
        echo "  1) No, install a fresh site (default)"
        echo "  2) Yes, from an archive on this server (zip, 7z, tar)"
        echo "  3) Yes, from a directory and a database dump on this server"
        echo "  4) Yes, from the old server over SSH"
        if [[ ! "$IMPORT_CHOICE" =~ ^[1-4]$ ]]; then
            echo -n "Select [1-4] (default: 1): "
            prompt_read IMPORT_CHOICE
            IMPORT_CHOICE=${IMPORT_CHOICE:-1}
        fi
        case "$IMPORT_CHOICE" in
            2)
                IMPORT_SOURCE=archive
                while [ -z "$IMPORT_ARCHIVE" ]; do
                    echo -n "Path to the archive: "
                    prompt_read IMPORT_ARCHIVE
                done
                ;;
            3)
                IMPORT_SOURCE=directory
                while [ -z "$IMPORT_SITE_DIR" ]; do
                    echo -n "Path to the site directory (the one holding admin/include/setup.php): "
                    prompt_read IMPORT_SITE_DIR
                done
                while [ -z "$IMPORT_DB_DUMP" ]; do
                    echo -n "Path to the database dump (.sql, .sql.gz, .sql.xz or .sql.zst): "
                    prompt_read IMPORT_DB_DUMP
                done
                ;;
            4)
                IMPORT_SOURCE=remote
                while [ -z "$IMPORT_REMOTE_HOST" ]; do
                    echo -n "Old server host name or IP address: "
                    prompt_read IMPORT_REMOTE_HOST
                done
                echo -n "SSH port [22]: "
                prompt_read answer
                IMPORT_REMOTE_PORT=${answer:-22}
                echo -n "SSH user [root]: "
                prompt_read answer
                IMPORT_REMOTE_USER=${answer:-root}
                echo -n "SSH private key file (empty: your usual keys, or the password ssh asks for): "
                prompt_read IMPORT_SSH_KEY
                echo -n "Site directory on the old server (empty: search for it): "
                prompt_read IMPORT_REMOTE_DIR
                ;;
            *)
                return 0
                ;;
        esac
        IMPORT_MODE=true
        chosen=yes
    fi
    [ "$IMPORT_MODE" = true ] || return 0
    import_check_completed
    [ "$IMPORT_MODE" = true ] || return 0
    if ! declare -F import_validate_site >/dev/null; then
        echo -e "${RED}ERROR: the import library $IMPORT_LIB is missing; run setup.sh from a full checkout of the repository${NC}"
        exit 1
    fi
    echo ""
    echo -e "${CYAN}Import of an existing KVS site (experimental)${NC}"
    # The preflight came before this choice and gave the kernel a plain
    # line: the import gets its warning now.
    if [ "$chosen" = yes ]; then
        preflight_kernel_writeback_warning "$(uname -r 2>/dev/null)"
    fi
    # What native_import_prepare was unpacking when an earlier run was killed:
    # a copy of the whole database that MariaDB never reads, and the room the
    # inspection is about to check for.
    for unfinished in mariadb/init/.native-import.??????; do
        [ -d "$unfinished" ] && [ ! -L "$unfinished" ] || continue
        echo "  Removing the unfinished database preparation of an earlier run: $unfinished"
        rm -rf -- "$unfinished" || exit 1
    done
    case "$IMPORT_SOURCE" in
        archive) import_inspect_archive ;;
        directory) import_inspect_directory ;;
        remote) import_inspect_remote ;;
    esac
    case "$IMPORT_SOURCE" in
        archive) import_is_native_dump "${IMPORT_ARCHIVE_DUMP:-}" || import_require_perl || exit 1 ;;
        directory) import_is_native_dump "${IMPORT_DB_DUMP:-}" || import_require_perl || exit 1 ;;
        remote) [ "${IMPORT_REMOTE_DATABASE_FORMAT:-sql}" = directory ] || import_require_perl || exit 1 ;;
    esac
    import_check_kvs_archive_version
    # Before the operator is asked to confirm, and before .env records the
    # source: a site this stack cannot run stops here.
    refuse_unbuildable_kvs_php || exit 1
    import_record_source_domain
    import_check_domain
    import_confirm
}

# The domain the imported site was served from reaches the init through
# .env: the storage URLs on it move to this installation's host, which
# matters when the site is tried on a development subdomain before the
# real domain.
import_record_source_domain() {
    local LC_ALL=C
    [ -f .env ] || return 0
    if [[ "$IMPORT_DETECTED_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
        IMPORT_DETECTED_DOMAIN=${IMPORT_DETECTED_DOMAIN,,}
        set_env_value IMPORT_SOURCE_DOMAIN "$IMPORT_DETECTED_DOMAIN" || {
            echo "ERROR: Could not save IMPORT_SOURCE_DOMAIN to .env; the import was stopped before transfer." >&2
            exit 1
        }
    else
        remove_env_value IMPORT_SOURCE_DOMAIN || {
            echo "ERROR: Could not remove IMPORT_SOURCE_DOMAIN from .env; the import was stopped before transfer." >&2
            exit 1
        }
        unset IMPORT_SOURCE_DOMAIN
    fi
}

# import_record_site_origin
# The init writes /var/www/kvs and the new domain into the setup.php of a
# site imported in place, the only text that named the old project path and
# domain: a repeated import would then leave the storage paths and URLs of
# a fresh copy of the old database as they are. Both are kept outside the
# webroot, and serve again once setup.php holds the values of the init,
# which writes the path first and may stop before the domain.
import_record_site_origin() {
    local record="$IMPORT_STAGING/${DOMAIN}.site-origin" path="" domain="" temporary

    import_same_path "$IMPORT_SITE_DIR" "/var/www/$DOMAIN" || return 0
    if [ "$IMPORT_SOURCE" = directory ] && [ "$IMPORT_OLD_PATH" = /var/www/kvs ] && [ -f "$record" ]; then
        { IFS= read -r path && IFS= read -r domain; } < "$record" || path=""
        if [ -n "$path" ] && { [ "$IMPORT_DETECTED_DOMAIN" = "$(import_url_domain "$DOMAIN")" ] || [ "$IMPORT_DETECTED_DOMAIN" = "$domain" ]; }; then
            IMPORT_OLD_PATH=$path
            IMPORT_DETECTED_DOMAIN=$domain
            return 0
        fi
    fi
    mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" &&
        temporary=$(mktemp "$IMPORT_STAGING/.site-origin.XXXXXX") || return 1
    if ! printf '%s\n%s\n' "$IMPORT_OLD_PATH" "$IMPORT_DETECTED_DOMAIN" > "$temporary" ||
        ! mv -f -- "$temporary" "$record"; then
        rm -f -- "$temporary"
        return 1
    fi
}

# The site and the dump, once both are on this server: version, prefix,
# tables, and whether the dump ends where the dump tool left it.
import_validate_local_materials() {
    local site_info dump_info dump_initial_version dump_statements dump_completed dump_databases

    site_info=$(import_validate_site "$IMPORT_SITE_DIR") || exit 1
    IMPORT_SITE_VERSION=$(import_field "$site_info" 1)
    IMPORT_OLD_PATH=$(import_field "$site_info" 2)
    IMPORT_TABLES_PREFIX=$(import_field "$site_info" 3)
    IMPORT_SITE_IONCUBE=$(import_field "$site_info" 4)
    IMPORT_DETECTED_DOMAIN=$(import_url_domain "$(import_read_php_config_value "$IMPORT_SITE_DIR/admin/include/setup.php" project_url)")
    import_record_site_origin || {
        echo -e "${RED}ERROR: could not record the old path and domain of the site in $IMPORT_STAGING${NC}"
        exit 1
    }
    echo "  Site: $IMPORT_SITE_DIR (KVS $IMPORT_SITE_VERSION, project path $IMPORT_OLD_PATH)"
    import_check_site_links
    import_note_external_search
    IMPORT_DUMP_IDENTITY=$(import_dump_identity "$IMPORT_DB_DUMP") || exit 1
    dump_info=$(import_inspect_dump "$IMPORT_DB_DUMP" "$IMPORT_TABLES_PREFIX") || exit 1
    IMPORT_DUMP_INFO=$dump_info
    IMPORT_DUMP_TABLES=$(import_field "$dump_info" 1)
    dump_initial_version=$(import_field "$dump_info" 2)
    dump_statements=$(import_field "$dump_info" 3)
    dump_completed=$(import_field "$dump_info" 4)
    dump_databases=$(import_field "$dump_info" 5)
    if [ "${IMPORT_DUMP_TABLES:-0}" -lt 1 ]; then
        echo -e "${RED}ERROR: $IMPORT_DB_DUMP holds no CREATE TABLE for the ${IMPORT_TABLES_PREFIX} tables${NC}"
        exit 1
    fi
    case $dump_databases in
        *,*)
            echo -e "${RED}ERROR: $IMPORT_DB_DUMP holds several databases (${dump_databases//,/, }) and the import loads one; dump the KVS database alone (kvs-export.sh --dump-only, or mariadb-dump without --databases or --all-databases)${NC}"
            exit 1
            ;;
    esac
    echo "  Database dump: $IMPORT_DB_DUMP ($IMPORT_DUMP_TABLES tables, INITIAL_VERSION ${dump_initial_version:-missing, recorded as $IMPORT_SITE_VERSION})"
    if [ "$dump_completed" != yes ]; then
        if [ "$IMPORT_SOURCE" = remote ]; then
            echo -e "${RED}ERROR: the dump does not end with the completion line of the dump tool; the transfer broke off${NC}"
            exit 1
        fi
        echo -e "  ${YELLOW}The dump does not end with the 'Dump completed' line mariadb-dump writes; make sure it is complete.${NC}"
    fi
    if [ "${dump_statements:-0}" -gt 0 ]; then
        echo "  $dump_statements CREATE DATABASE/USE statements will be dropped (the dump loads into the $DOMAIN database)"
    fi
    if [ "$IMPORT_OLD_PATH" != "/var/www/kvs" ]; then
        echo "  Server paths: $IMPORT_OLD_PATH -> /var/www/kvs"
    fi
}

# A site whose search ran through the External Search plugin (Sphinx or
# Manticore on the old server) changes behaviour here: with Manticore
# enabled the init points the plugin at the stack's own Manticore, which
# indexes the imported database at start and hourly; without it the init
# removes the plugin configuration and KVS falls back to its MySQL search.
import_note_external_search() {
    local host

    host=$(import_external_search_host "$IMPORT_SITE_DIR") || return 0
    if [ "${MANTICORE_CHOICE:-}" = "1" ] ||
        { [ -z "${MANTICORE_CHOICE:-}" ] && [ "${ENABLE_MANTICORE:-false}" = true ]; }; then
        echo "  Search: the site uses the External Search plugin (${host:-unknown host}); Manticore is enabled here and takes it over"
    else
        echo -e "  ${YELLOW}Search: the site uses the External Search plugin (${host:-unknown host}); Manticore is not enabled in the destination Docker stack. The old server may run it outside Docker. Use MANTICORE_CHOICE=1 now or ./reconfigure.sh --manticore enable after import; otherwise KVS uses its MySQL search here.${NC}"
    fi
}

# Symbolic links that leave the site directory resolve on this server at
# best and never in the container, which mounts the site directory alone.
# The exporter's links command looks for them, through every directory
# they lead to (IMPORT_SITE_LINKS then tells import_place_site whether the
# site holds any link at all). The copy the setup makes from a directory
# follows them: rsync brings what they point to, read as root, into files
# PHP owns here, so the layout of a contents directory on another disk
# goes on and any other link is asked about first
# (import_confirm_external_links); the report stays in IMPORT_LINKS_SHOWN
# for import_recheck_site_links, which searches again once the copy is
# over. A site already in place or extracted from an archive keeps them
# as they are and has to be fixed first.
import_check_site_links() {
    local report count dangling total lines status copy=no

    if [ ! -f "$IMPORT_EXPORTER" ]; then
        echo -e "${RED}ERROR: $IMPORT_EXPORTER is missing; run setup.sh from a full checkout of the repository${NC}"
        exit 1
    fi
    report=$(mktemp) || exit 1
    if ! bash "$IMPORT_EXPORTER" links "$IMPORT_SITE_DIR" > "$report" ||
        [ "$(import_kv "$report" kvs_export)" != 1 ]; then
        rm -f "$report"
        echo -e "${RED}ERROR: could not look for the symbolic links of $IMPORT_SITE_DIR${NC}"
        exit 1
    fi
    total=$(import_kv "$report" links)
    count=$(import_kv "$report" external_links)
    dangling=$(import_kv "$report" dangling_links)
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    [[ "$dangling" =~ ^[0-9]+$ ]] || dangling=0
    # shellcheck disable=SC2034  # Read by import_place_site.
    if [ "$total" -eq 0 ]; then IMPORT_SITE_LINKS=no; else IMPORT_SITE_LINKS=yes; fi
    if [ "$IMPORT_SOURCE" = directory ] && ! import_same_path "$IMPORT_SITE_DIR" "/var/www/$DOMAIN"; then
        copy=yes
    fi
    rm -f "${IMPORT_LINKS_SHOWN:-}"
    IMPORT_LINKS_SHOWN=""
    if [ "$count" -eq 0 ] && [ "$dangling" -eq 0 ]; then
        if [ "$(import_kv "$report" external_links_complete)" = no ]; then
            rm -f "$report"
            echo -e "${RED}ERROR: the search for the symbolic links of $IMPORT_SITE_DIR could not run (see the message above); free some space in ${TMPDIR:-/tmp}, then run the setup again.${NC}"
            exit 1
        fi
        # Nothing to ask about: a set an earlier run agreed to is forgotten,
        # as the source over SSH does.
        if [ "$IMPORT_SOURCE" = directory ]; then
            # shellcheck disable=SC2034  # Read by import_remember_external_links.
            IMPORT_EXTERNAL_LINKS_DIGEST=""
            import_remember_external_links || {
                rm -f "$report"
                echo -e "${RED}ERROR: Could not remove IMPORT_EXTERNAL_LINKS_ACCEPTED from .env; the import was stopped before the copy.${NC}"
                exit 1
            }
        fi
        if [ "$copy" = yes ]; then import_keep_links_report "$report"; else rm -f "$report"; fi
        return 0
    fi
    if [ "$copy" = yes ] && [ "$dangling" -eq 0 ]; then
        import_show_external_links "$report" "as root"
        status=0
        import_confirm_external_links "$report" \
            "Replace them by copies of their targets (cp -a --dereference) or remove them, then run the setup again." || status=$?
        if [ "$status" -ne 0 ]; then
            rm -f "$report"
            [ "$status" -ne 2 ] || exit 0
            exit 1
        fi
        import_remember_external_links || {
            rm -f "$report"
            echo -e "${RED}ERROR: Could not save IMPORT_EXTERNAL_LINKS_ACCEPTED to .env; the import was stopped before the copy.${NC}"
            exit 1
        }
        import_keep_links_report "$report"
        return 0
    fi
    lines=$(sed -n -e 's/^external_link_[0-9]*=[^|]*|[^|]*|//p' -e 's/^dangling_link_[0-9]*=\(.*\)$/\1 (dangling)/p' "$report")
    rm -f "$report"
    echo -e "${RED}ERROR: symbolic links in $IMPORT_SITE_DIR point outside the site or nowhere; the container mounts the site directory alone, so they would break there:${NC}"
    printf '%s\n' "$lines" | sed 's/^/    /'
    if [ "$((count + dangling))" -gt "$(printf '%s\n' "$lines" | wc -l)" ]; then
        echo "    and more ($((count + dangling)) in all)"
    fi
    echo "Replace them by copies of their targets (cp -a --dereference), remove the dangling ones, or mount the targets in docker-compose.override.yml, then run the setup again."
    exit 1
}

# import_keep_links_report <report>: IMPORT_LINKS_SHOWN, the report the
# operator saw, kept for import_recheck_site_links in the logs next to the
# report of an old server, or where it is when there is no log directory.
import_keep_links_report() {
    IMPORT_LINKS_SHOWN=$1
    if [ -n "${LOG_DIR:-}" ] && [ -d "$LOG_DIR" ] && mv -f -- "$1" "$LOG_DIR/import-links.txt"; then
        IMPORT_LINKS_SHOWN="$LOG_DIR/import-links.txt"
    fi
}

# import_recheck_site_links <destination>
# After the copy of a site directory, which may come long after its links
# were listed: the same search again, compared with what the operator saw
# (import_compare_external_links). A link added in between stops the
# import here, before the init hands the files to PHP, and what it brought
# leaves the destination.
import_recheck_site_links() {
    local destination="$1" after status=0

    [ -n "${IMPORT_LINKS_SHOWN:-}" ] || return 0
    after=$(mktemp) || exit 1
    # A search that fails says nothing for sure, whatever it printed.
    bash "$IMPORT_EXPORTER" links "$IMPORT_SITE_DIR" > "$after" || : > "$after"
    import_compare_external_links "$IMPORT_LINKS_SHOWN" "$after" "$destination" "$IMPORT_SITE_DIR" || status=$?
    rm -f "$after" "$IMPORT_LINKS_SHOWN"
    IMPORT_LINKS_SHOWN=""
    [ "$status" -eq 0 ] || exit 1
}

import_inspect_directory() {
    import_validate_local_materials
    if import_same_path "$IMPORT_SITE_DIR" "/var/www/$DOMAIN"; then
        echo "  Files: already in /var/www/$DOMAIN"
    else
        if ! import_free_space_ok "$IMPORT_SITE_DIR" "/var/www/$DOMAIN"; then
            echo -e "${RED}ERROR: not enough free space to copy $IMPORT_SITE_DIR to /var/www/$DOMAIN${NC}"
            exit 1
        fi
        import_resolve_path "$IMPORT_SITE_DIR" || exit 1
        import_destination_ready "/var/www/$DOMAIN" "$IMPORT_RESOLVED" || exit 1
        echo "  Files: copied to /var/www/$DOMAIN"
    fi
}

# import_remove_stale_stages <destination>
# The extraction directories of an earlier run that was killed or lost its
# power before it could remove them (import_stage_dir_for and
# import_extract_cli_package name them). They hold a copy of the site and
# its dump, and the room this run checks for. One setup runs at a time.
import_remove_stale_stages() {
    local destination="$1" resolved stage

    resolved=$(readlink -f -- "$destination" 2>/dev/null) || resolved=$destination
    for stage in "${resolved%/*}/.kvs-import-${resolved##*/}" "$resolved"/.kvs-import-stage.???????? \
        "${destination%/*}/.kvs-import-${destination##*/}.cli."??????; do
        [ -d "$stage" ] && [ ! -L "$stage" ] && [ -O "$stage" ] && [ "$(stat -c %a -- "$stage")" = 700 ] || continue
        echo "  Removing the unfinished extraction of an earlier run: $stage"
        rm -rf -- "$stage" || return 1
    done
}

# An archive is listed and analysed before anything is extracted: the site
# root, the dump, the uncompressed size, and nothing else that would land
# in the webroot. The configuration files come out alone for the checks.
import_inspect_archive() {
    local listing analysis peek site_info

    if [ ! -f "$IMPORT_ARCHIVE" ]; then
        echo -e "${RED}ERROR: IMPORT_ARCHIVE is not a file: $IMPORT_ARCHIVE${NC}"
        exit 1
    fi
    IMPORT_ARCHIVE=$(readlink -f -- "$IMPORT_ARCHIVE")
    IMPORT_ARCHIVE_COMMAND=$(import_archive_tools "$IMPORT_ARCHIVE") || exit 1
    import_remove_stale_stages "/var/www/$DOMAIN" || exit 1
    echo "  Reading the archive listing..."
    listing=$(mktemp) || exit 1
    if ! import_archive_list "$IMPORT_ARCHIVE" "$IMPORT_ARCHIVE_COMMAND" > "$listing"; then
        rm -f "$listing"
        echo -e "${RED}ERROR: could not list $IMPORT_ARCHIVE${NC}"
        exit 1
    fi
    if import_cli_archive_is_package "$listing"; then
        rm -f "$listing"
        import_inspect_cli_package
        return
    fi
    analysis=$(import_archive_analyze "$listing") || { rm -f "$listing"; exit 1; }
    rm -f "$listing"
    IMPORT_ARCHIVE_ROOT=$(import_field "$analysis" 1)
    IMPORT_ARCHIVE_DUMP=$(import_field "$analysis" 2)
    IMPORT_ARCHIVE_MANIFEST=$(import_field "$analysis" 3)
    IMPORT_ARCHIVE_MB=$(import_field "$analysis" 4)
    IMPORT_ARCHIVE_IGNORED=$(import_field "$analysis" 5)
    peek=$(mktemp -d) || exit 1
    if ! import_archive_peek "$IMPORT_ARCHIVE" "$IMPORT_ARCHIVE_COMMAND" "$IMPORT_ARCHIVE_ROOT" "$peek"; then
        rm -rf "$peek"
        echo -e "${RED}ERROR: could not read admin/include/setup.php, setup_db.php and version.php from the archive${NC}"
        exit 1
    fi
    site_info=$(import_validate_site "$peek" "" "$IMPORT_ARCHIVE:${IMPORT_ARCHIVE_ROOT:+$IMPORT_ARCHIVE_ROOT/}admin/include/setup.php") || { rm -rf "$peek"; exit 1; }
    IMPORT_SITE_VERSION=$(import_field "$site_info" 1)
    IMPORT_OLD_PATH=$(import_field "$site_info" 2)
    IMPORT_TABLES_PREFIX=$(import_field "$site_info" 3)
    IMPORT_SITE_IONCUBE=$(import_field "$site_info" 4)
    IMPORT_DETECTED_DOMAIN=$(import_url_domain "$(import_read_php_config_value "$peek/admin/include/setup.php" project_url)")
    rm -rf "$peek"
    echo "  Archive: $IMPORT_ARCHIVE (${IMPORT_ARCHIVE_MB} MB uncompressed)"
    echo "  Site: $(import_archive_display_name "${IMPORT_ARCHIVE_ROOT:-at the top of the archive}") (KVS $IMPORT_SITE_VERSION, project path $IMPORT_OLD_PATH)"
    echo "  Database dump: $(import_archive_display_name "$IMPORT_ARCHIVE_DUMP")"
    if [ -n "$IMPORT_ARCHIVE_IGNORED" ]; then
        echo "  Ignored (not part of the site): $IMPORT_ARCHIVE_IGNORED"
    fi
    if ! import_free_space_mb_ok "$IMPORT_ARCHIVE_MB" "/var/www/$DOMAIN"; then
        echo -e "${RED}ERROR: not enough free space to extract ${IMPORT_ARCHIVE_MB} MB into /var/www/$DOMAIN${NC}"
        exit 1
    fi
    import_destination_ready "/var/www/$DOMAIN" "archive:$IMPORT_ARCHIVE" || exit 1
    echo "  Files: extracted into /var/www/$DOMAIN"
    if [ "$IMPORT_OLD_PATH" != "/var/www/kvs" ]; then
        echo "  Server paths: $IMPORT_OLD_PATH -> /var/www/kvs"
    fi
}

# Legacy CLI packages hold data only. The matching application ZIP supplies
# the PHP files; both inputs are validated before any target files are moved.
import_inspect_cli_package() {
    local info destination="${1:-/var/www/$DOMAIN}"

    import_ensure_tool python3 || exit 1
    import_ensure_tool zstd || exit 1
    IMPORT_CLI_APPLICATION_ARCHIVE=$(import_cli_application_archive "$(pwd)/kvs-archive") || exit 1
    IMPORT_CLI_PACKAGE_IDENTITY=$(import_dump_identity "$IMPORT_ARCHIVE") || exit 1
    IMPORT_CLI_APPLICATION_IDENTITY=$(import_dump_identity "$IMPORT_CLI_APPLICATION_ARCHIVE") || exit 1
    info=$(import_cli_inspect "$IMPORT_ARCHIVE" "$IMPORT_CLI_APPLICATION_ARCHIVE") || exit 1
    IMPORT_SITE_VERSION=$(import_field "$info" 1)
    IMPORT_OLD_PATH=$(import_field "$info" 2)
    IMPORT_TABLES_PREFIX=$(import_field "$info" 3)
    IMPORT_ARCHIVE_MB=$(import_field "$info" 5)
    IMPORT_SITE_IONCUBE=$(import_field "$info" 6)
    IMPORT_CLI_PACKAGE=true
    IMPORT_ARCHIVE_ROOT=www/
    IMPORT_ARCHIVE_DUMP=database.sql.zst
    IMPORT_ARCHIVE_MANIFEST=''
    echo "  Legacy KVS CLI data package: KVS $IMPORT_SITE_VERSION, prefix $IMPORT_TABLES_PREFIX, content $(import_field "$info" 4)"
    echo "  Application files: $IMPORT_CLI_APPLICATION_ARCHIVE (custom application files and settings are not in the data package)"
    if ! import_free_space_mb_ok "$IMPORT_ARCHIVE_MB" "$destination"; then
        echo "ERROR: not enough free space to prepare the legacy package in $destination" >&2
        exit 1
    fi
    import_destination_ready "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
}

# The private stage is removed on rejection or interruption. SQL is checked
# before the destination marker, site files or database staging are changed.
import_cli_inputs_unchanged() {
    if [ "$(import_dump_identity "$IMPORT_ARCHIVE")" != "$IMPORT_CLI_PACKAGE_IDENTITY" ] ||
        [ "$(import_dump_identity "$IMPORT_CLI_APPLICATION_ARCHIVE")" != "$IMPORT_CLI_APPLICATION_IDENTITY" ]; then
        echo 'ERROR: a legacy package input changed after inspection; run setup again' >&2
        return 1
    fi
}

import_extract_cli_package() {
    local destination="$1" stage settled
    settled=$(
        set -e
        import_cli_inputs_unchanged || exit 1
        import_destination_ready "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
        # Keep the SQL and the application ZIP outside the site even if
        # the destination is a mount point.
        stage=$(mktemp -d "$(dirname -- "$destination")/.kvs-import-${destination##*/}.cli.XXXXXX") || exit 1
        trap 'rm -rf -- "$stage"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        import_cli_prepare "$IMPORT_ARCHIVE" "$IMPORT_CLI_APPLICATION_ARCHIVE" "$stage" >&2 || exit 1
        import_cli_inputs_unchanged || exit 1
        IMPORT_SITE_DIR="$stage/www" IMPORT_DB_DUMP="$stage/database.sql.zst" import_validate_local_materials >&2 || exit 1
        import_destination_ready "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
        import_cli_inputs_unchanged || exit 1
        import_mark_destination "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
        mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" || exit 1
        import_archive_settle "$stage" www/ database.sql.zst '' "$IMPORT_STAGING" "$destination"
    ) || return 1
    IMPORT_DB_DUMP=$(import_field "$settled" 1)
    IMPORT_RAW_DUMP=$IMPORT_DB_DUMP
    IMPORT_RAW_DUMP_ID=$(import_field "$settled" 3)
    IMPORT_SITE_DIR=$destination
}

# import_remote_size_text <report>: the site size for the summary. The
# exporter measures it within IMPORT_SIZE_TIMEOUT seconds; past that the
# report carries what was counted and the usage of the filesystem holding
# the site, the bounds shown here.
import_remote_size_text() {
    local report="$1"
    local status size used total required budget=""

    status=$(import_kv "$report" site_size_status)
    size=$(import_kv "$report" site_size_mb)
    required=$(import_kv "$report" site_required_mb)
    if [[ "$required" =~ ^[0-9]+$ && "$required" != "$size" ]]; then
        budget=", $required MB budgeted on destination"
    fi
    used=$(import_kv "$report" site_fs_used_mb)
    case "$status" in
        exact|"")
            total=$(import_kv "$report" site_total_mb)
            if [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" != "$size" ]; then
                echo "${size:-?} MB to transfer ($total MB measured on source)$budget"
            else
                echo "${size:-?} MB$budget"
            fi
            ;;
        upper_bound) echo "at most ${size:-?} MB to transfer (unfiltered root)$budget" ;;
        incomplete)
            echo "${size:-0} MB measured on source ($(import_kv "$report" site_size_entries) of $(import_kv "$report" site_size_entries_total) entries measured in $(import_kv "$report" site_size_seconds) s), filesystem usage ${used:-?} MB"
            ;;
        *)
            echo "not measured, at most ${used:-?} MB (the filesystem usage)"
            ;;
    esac
}

# import_remote_show_entries <report>
# The directories of the old site, largest first, with what stays behind
# and why: temporary files and compiled templates KVS rebuilds, hidden
# entries, network mounts (a storage server, most likely) and the query
# logs of the KVS debug switch unless included, and whatever IMPORT_EXCLUDE
# names. A size is ? when the walk measured nothing apart.
import_remote_show_entries() {
    local report="$1"
    local path mb kind state note size lines

    lines=$(sed -n 's/^entry_[0-9]*=//p' "$report")
    [ -n "$lines" ] || return 0
    echo "  Entries, largest first (IMPORT_EXCLUDE leaves one behind, IMPORT_INCLUDE takes a hidden entry or a mount along):"
    while IFS='|' read -r path mb kind state; do
        [ -n "$path" ] || continue
        size=$(import_mb_text "$mb")
        case "$kind" in
            transient) note="temporary files or compiled templates, KVS rebuilds them" ;;
            hidden) note="hidden, not part of KVS" ;;
            extra) note="not part of KVS" ;;
            network:*) note="on a network filesystem (${kind#network:}), a storage server most likely" ;;
            debuglog) note="query log of the KVS debug switch, the new server starts without it" ;;
            named) note="named by IMPORT_EXCLUDE" ;;
            *) note="" ;;
        esac
        if [ "$state" = excluded ]; then
            echo -e "    $(printf '%-10s %-34s' "$size" "$path") ${YELLOW}left behind${NC}${note:+ ($note)}"
        else
            echo "    $(printf '%-10s %-34s' "$size" "$path") copied${note:+ ($note)}"
        fi
    done < <(printf '%s\n' "$lines" | awk -F'|' '{ mb = ($2 == "" ? 0 : $2); print mb "\t" NR "\t" $0 }' | sort -k1,1nr -k2,2n | cut -f3-)
}

# import_remote_show_servers <report>
# The storage servers of the old site. A local one outside the site
# directory holds content the transfer does not carry and a path the
# import does not rewrite; a remote one stays where it is.
import_remote_show_servers() {
    local report="$1"
    local title path remote placement urls lines

    lines=$(sed -n 's/^server_[0-9]*=//p' "$report")
    [ -n "$lines" ] || return 0
    echo "  Storage servers:"
    while IFS='|' read -r title path remote placement urls; do
        [ -n "$title$path" ] || continue
        if [ "$remote" = 1 ]; then
            echo "    $title: remote (${urls:-no URL}), stays where it is"
        elif [ "$placement" = inside ]; then
            echo "    $title: $path, inside the site, moves with it"
        else
            echo -e "    ${YELLOW}$title: $path, OUTSIDE the site directory: not transferred, and its path is not rewritten${NC}"
        fi
    done <<< "$lines"
}

# import_remote_show_links <report>
# The symbolic links that lead out of the site on the old server, which
# the transfer follows (import_show_external_links).
import_remote_show_links() {
    local reader

    case "${IMPORT_REMOTE_PRIVILEGES:-}" in
        root) reader="as root" ;;
        sudo) reader="as root through sudo" ;;
        *) reader="as ${IMPORT_REMOTE_USER:-the SSH user}" ;;
    esac
    import_show_external_links "$1" "on the old server $reader"
}

# import_remote_load_excludes <report>: the patterns the transfer applies.
import_remote_load_excludes() {
    local pattern

    IMPORT_EXCLUDE_PATTERNS=()
    while IFS= read -r pattern; do
        [ -n "$pattern" ] && IMPORT_EXCLUDE_PATTERNS+=("$pattern")
    done < <(sed -n 's/^exclude_[0-9]*=//p' "$1")
}

# import_remote_free_space_check <report> <destination> [source] [stage]
# The site and its dump must fit under the destination. An exact size that
# does not fit stops the import. A size cut short, skipped or absent from
# the report is checked through its upper bound, the usage of the old
# server's filesystem: when even that fits, fine; otherwise nothing is
# known, so the import goes on with a warning rather than refusing a site
# that may well fit. When an
# earlier pass from the same source wrote under the destination, possibly
# cut short, the dump alone is checked here: what is left of the files is
# only known once the transfer is planned, and import_remote_files checks
# it then.
import_remote_free_space_check() {
    local report="$1"
    local destination="$2"
    local source="${3:-}"
    local stage="${4:-pending}" status size db used marker hint required text field=site_size_mb

    status=$(import_kv "$report" site_size_status)
    size=$(import_kv "$report" site_size_mb)
    required=$(import_kv "$report" site_required_mb)
    if [[ "$required" =~ ^[0-9]+$ ]]; then
        size=$required
        field=site_required_mb
    fi
    db=$(import_remote_database_space_mb "$report" "$stage" "$destination") || return 1
    used=$(import_kv "$report" site_fs_used_mb)
    if ! [[ "$size" =~ ^[0-9]+$ ]]; then
        # A report without a figure does not describe a site of 0 MB, whatever
        # its status says: the size is unknown.
        case "$status" in exact|""|upper_bound) status=absent ;; esac
        size=0
    else
        size=$(import_decimal_mb "$size" "$field") || return 1
    fi
    if [[ "$used" =~ ^[0-9]+$ ]]; then
        used=$(import_decimal_mb "$used" site_fs_used_mb) || return 1
    fi
    if [ "$db" -gt 0 ] && ! import_free_space_mb_ok "$db" "$destination" explain; then
        echo -e "${RED}ERROR: not enough free space for the dumps and loaded database under $destination${NC}"
        return 1
    fi
    marker=${IMPORT_TAKEOVER_MARKER:-$(import_marker_file "$destination")}
    if [ -n "$source" ] && [ -f "$marker" ] && [ "$(cat "$marker")" = "$source" ]; then
        [ "$stage" != before-prefix ] || return 0
        if [ "${IMPORT_FILES_ONLY:-no}" = yes ]; then
            echo "  Free space:      an earlier pass from the same source wrote under ${IMPORT_TAKEOVER_HELD:-$destination}: the room the dump of the next full pass needs is checked now, the files left to copy once the transfer is planned"
        else
            echo "  Free space:      an earlier pass from the same source wrote under ${IMPORT_TAKEOVER_HELD:-$destination}: the dump is checked now, the files left to copy once the transfer is planned"
        fi
        return 0
    fi
    case "$status" in
        upper_bound)
            if ! import_free_space_mb_ok "$((size + db))" "$destination" explain; then
                echo -e "${RED}The unfiltered upper bound and dump do not fit under $destination; free more space or obtain a filtered measurement.${NC}"
                return 1
            fi
            ;;
        exact|"")
            if ! import_free_space_mb_ok "$((size + db))" "$destination" explain; then
                echo -e "${RED}ERROR: not enough free space for the site, dumps and loaded database under $destination${NC}"
                return 1
            fi
            ;;
        *)
            # Without a size, free space that cannot be read still stops the
            # import, as it does for a measured size.
            if [ "$status" = absent ] && ! import_free_space_mb_ok "$db" "$destination" explain; then
                echo -e "${RED}ERROR: not enough free space for the site, dumps and loaded database under $destination${NC}"
                return 1
            fi
            # Report an uncertain site size with the final, combined budget.
            [ "$stage" != before-prefix ] || return 0
            if [[ "$used" =~ ^[0-9]+$ ]] && import_free_space_mb_ok "$((used + db))" "$destination"; then
                return 0
            fi
            # A pass into an earlier one skips the measure whatever the timeout,
            # and no timeout brings back a figure the report left out.
            hint=" IMPORT_SIZE_TIMEOUT=0 measures the whole site."
            text=$(import_remote_size_text "$report")
            case "$status" in
                skipped) hint="" ;;
                absent)
                    hint=""
                    text="the old server reported no size, at most $used MB (the filesystem usage)"
                    [[ "$used" =~ ^[0-9]+$ ]] || text="the old server reported neither a size nor its filesystem usage"
                    ;;
            esac
            echo -e "${YELLOW}The site size is not known exactly ($text), so the free space under $destination is not checked against it.${hint}${NC}"
            ;;
    esac
    return 0
}

# import_remote_earlier_pass <destination>
# True when the destination already holds files of an earlier pass from
# the old server of this run: its site directory, or any of its sites when
# IMPORT_REMOTE_DIR is left to the search (a different one is refused
# later, as from any other source). The size of the site is then of no
# use: the free space counts the dump and what the transfer plan leaves
# to copy (import_remote_free_space_check). Measuring it would cost the
# old server up to IMPORT_SIZE_TIMEOUT seconds of disk time on every pass,
# the last one on the frozen site included.
import_remote_earlier_pass() {
    local destination="$1" marker

    marker=$(cat -- "$(import_marker_file "$destination")" 2>/dev/null) || return 1
    if [ -n "$IMPORT_REMOTE_DIR" ]; then
        [ "$marker" = "ssh://$IMPORT_SSH_TARGET:$IMPORT_REMOTE_PORT$IMPORT_REMOTE_DIR" ] || return 1
    else
        [[ "$marker" == "ssh://$IMPORT_SSH_TARGET:$IMPORT_REMOTE_PORT/"* ]] || return 1
    fi
    [ -d "$destination" ] && find "$destination/" -mindepth 1 -maxdepth 1 -print -quit | grep . >/dev/null
}

# The old server answers through kvs-export.sh, piped over one SSH
# connection: what it holds, whether its database answers, what tools it
# has. Nothing is written or installed there.
import_inspect_remote() {
    local batch=no accept_new=no attempt=1 prefix db_ok encoding nginx_lines nginx_files budget space_stage=before-prefix

    if [[ ! "$IMPORT_TRANSFER_JOBS" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then
        echo "ERROR: IMPORT_TRANSFER_JOBS must be an integer from 1 to 32" >&2
        exit 1
    fi
    if [[ ! "${IMPORT_TRANSFER_CHUNK:-20000}" =~ ^[1-9][0-9]{0,6}$ ]] || [ "${IMPORT_TRANSFER_CHUNK:-20000}" -gt 1000000 ]; then
        echo "ERROR: IMPORT_TRANSFER_CHUNK must be an integer from 1 to 1000000" >&2
        exit 1
    fi
    if [[ ! "${IMPORT_TRANSFER_RETRIES:-8}" =~ ^[0-9]{1,3}$ ]] || [ "${IMPORT_TRANSFER_RETRIES:-8}" -gt 100 ]; then
        echo "ERROR: IMPORT_TRANSFER_RETRIES must be an integer from 0 to 100" >&2
        exit 1
    fi
    if [[ ! "${IMPORT_DISKSTATS_INTERVAL:-30}" =~ ^[0-9]{1,3}$ ]] || [ "${IMPORT_DISKSTATS_INTERVAL:-30}" -gt 300 ]; then
        echo "ERROR: IMPORT_DISKSTATS_INTERVAL must be an integer from 0 to 300" >&2
        exit 1
    fi
    if [ "${IMPORT_TRANSFER_ORDER:-name}" != disk ] && [ "${IMPORT_TRANSFER_ORDER:-name}" != name ]; then
        echo "ERROR: IMPORT_TRANSFER_ORDER must be disk or name" >&2
        exit 1
    fi
    if [ ! -f "$IMPORT_EXPORTER" ]; then
        echo -e "${RED}ERROR: $IMPORT_EXPORTER is missing; run setup.sh from a full checkout of the repository${NC}"
        exit 1
    fi
    # Batch mode refuses every prompt, the password one included.
    if [ "${HEADLESS:-}" = "y" ] && [ -z "$IMPORT_REMOTE_PASSWORD" ]; then
        batch=yes
    fi
    import_ensure_tool ssh || exit 1
    if [[ ! "$IMPORT_SIZE_TIMEOUT" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}ERROR: IMPORT_SIZE_TIMEOUT must be a number of seconds (0 measures the whole site), got '$IMPORT_SIZE_TIMEOUT'${NC}"
        exit 1
    fi
    if ! import_remote_paths_ok "$IMPORT_EXCLUDE $IMPORT_INCLUDE"; then
        echo -e "${RED}ERROR: IMPORT_EXCLUDE and IMPORT_INCLUDE take plain paths relative to the site directory, space separated (contents/videos_sources backup), got '$IMPORT_EXCLUDE' and '$IMPORT_INCLUDE'${NC}"
        exit 1
    fi
    # Its value only, before the detection: no link is known yet.
    import_confirm_external_links /dev/null "" || exit 1
    # The questionnaire can select another port after .env was read.
    if [[ -v IMPORT_SAVED_HOST ]] && [ "$IMPORT_REMOTE_HOST:$IMPORT_REMOTE_PORT" != "$IMPORT_SAVED_HOST:$IMPORT_SAVED_PORT" ]; then
        IMPORT_SSH_ACCEPT_NEW=${IMPORT_RUN_ACCEPT_NEW:-}
        IMPORT_SSH_LEGACY_ALGORITHMS=${IMPORT_RUN_LEGACY:-}
    fi
    case "${IMPORT_SSH_ACCEPT_NEW,,}" in
        y|yes|true) accept_new=yes ;;
        *) accept_new=no ;;
    esac
    import_ssh_setup "$IMPORT_REMOTE_HOST" "$IMPORT_REMOTE_PORT" "$IMPORT_REMOTE_USER" "$IMPORT_SSH_KEY" "$batch" "$accept_new" "$IMPORT_REMOTE_PASSWORD" || exit 1
    trap import_ssh_close EXIT
    echo "  Connecting to $IMPORT_SSH_TARGET (port $IMPORT_REMOTE_PORT)..."
    if ! import_remote_privileges; then
        echo -e "${RED}ERROR: cannot run a command on $IMPORT_SSH_TARGET (see the messages above)${NC}"
        exit 1
    fi
    IMPORT_REMOTE_REPORT="$LOG_DIR/import-remote.txt"
    rm -f "$IMPORT_REMOTE_REPORT"
    # The outer loop runs the detection again when the operator names more
    # to leave behind after seeing the entries and their sizes.
    while :; do
    while :; do
        budget=$IMPORT_SIZE_TIMEOUT
        if import_remote_earlier_pass "/var/www/$DOMAIN"; then
            budget=skip
            echo "  Looking for the site on $IMPORT_SSH_TARGET (its size is not measured: /var/www/$DOMAIN holds an earlier pass from it, and the transfer counts what is left)..."
        elif [ "$IMPORT_SIZE_TIMEOUT" -gt 0 ]; then
            echo "  Looking for the site on $IMPORT_SSH_TARGET (its size is measured for at most $IMPORT_SIZE_TIMEOUT s; IMPORT_SIZE_TIMEOUT=0 measures all of it)..."
        else
            echo "  Looking for the site on $IMPORT_SSH_TARGET (its whole size is measured, IMPORT_SIZE_TIMEOUT bounds that)..."
        fi
        if import_remote_detect "$IMPORT_EXPORTER" "$IMPORT_REMOTE_DIR" "$IMPORT_REMOTE_REPORT" "$budget" "$IMPORT_EXCLUDE" "$IMPORT_INCLUDE"; then
            break
        fi
        if grep -q '^site_candidate_1=' "$IMPORT_REMOTE_REPORT" 2>/dev/null; then
            echo -e "${YELLOW}Several KVS sites were found on the old server:${NC}"
            sed -n 's/^site_candidate_[0-9]*=/    /p' "$IMPORT_REMOTE_REPORT"
            if [ "${HEADLESS:-}" = "y" ] || [ "$attempt" -ge 3 ]; then
                echo -e "${RED}ERROR: set IMPORT_REMOTE_DIR to the one to import${NC}"
                exit 1
            fi
            echo -n "Site directory on the old server: "
            prompt_read IMPORT_REMOTE_DIR
            attempt=$((attempt + 1))
            continue
        fi
        echo -e "${RED}ERROR: the detection on $IMPORT_SSH_TARGET failed (see the messages above)${NC}"
        exit 1
    done
    chmod 600 "$IMPORT_REMOTE_REPORT" 2>/dev/null || true
    if [ "$(import_kv "$IMPORT_REMOTE_REPORT" kvs_export)" != "1" ]; then
        echo -e "${RED}ERROR: unexpected answer from the old server (kvs-export.sh did not run)${NC}"
        exit 1
    fi
    IMPORT_REMOTE_DIR=$(import_kv "$IMPORT_REMOTE_REPORT" site_dir)
    IMPORT_SITE_VERSION=$(import_kv "$IMPORT_REMOTE_REPORT" kvs_version)
    IMPORT_OLD_PATH=$(import_kv "$IMPORT_REMOTE_REPORT" project_path)
    IMPORT_DETECTED_DOMAIN=$(import_kv "$IMPORT_REMOTE_REPORT" domain)
    IMPORT_REMOTE_RSYNC=$(import_kv "$IMPORT_REMOTE_REPORT" rsync)
    IMPORT_REMOTE_RSYNC_VERSION=$(import_kv "$IMPORT_REMOTE_REPORT" rsync_version)
    if [ "$IMPORT_REMOTE_RSYNC" = yes ]; then
        IMPORT_TRANSFER_JOBS=$(import_remote_transfer_jobs "$IMPORT_TRANSFER_JOBS" "$IMPORT_REMOTE_RSYNC_VERSION")
    fi
    IMPORT_REMOTE_COMPRESSOR=$(import_kv "$IMPORT_REMOTE_REPORT" compressor)
    IMPORT_REMOTE_DATABASE_FORMAT=$(import_kv "$IMPORT_REMOTE_REPORT" db_dump_format)
    IMPORT_REMOTE_DATABASE_FORMAT=${IMPORT_REMOTE_DATABASE_FORMAT:-sql}
    case "$IMPORT_REMOTE_DATABASE_FORMAT" in
        sql|directory) ;;
        *) echo "ERROR: the source reported an unsupported database format" >&2; exit 1 ;;
    esac
    prefix=$(import_kv "$IMPORT_REMOTE_REPORT" tables_prefix)
    db_ok=$(import_kv "$IMPORT_REMOTE_REPORT" db_ok)
    echo ""
    echo -e "${GREEN}Installation detected on $IMPORT_REMOTE_HOST${NC}"
    case "$IMPORT_REMOTE_PRIVILEGES" in
        root) echo "  SSH user:        $IMPORT_REMOTE_USER (root)" ;;
        sudo) echo "  SSH user:        $IMPORT_REMOTE_USER (passwordless sudo, used for the dump and the files)" ;;
        *) echo -e "  SSH user:        $IMPORT_REMOTE_USER ${YELLOW}(neither root nor passwordless sudo${IMPORT_REMOTE_SUDO_ERROR:+: $IMPORT_REMOTE_SUDO_ERROR}; files it cannot read stay behind)${NC}" ;;
    esac
    echo "  KVS version:     ${IMPORT_SITE_VERSION:-unknown}"
    echo "  Site directory:  $IMPORT_REMOTE_DIR ($(import_remote_size_text "$IMPORT_REMOTE_REPORT"))"
    import_remote_show_entries "$IMPORT_REMOTE_REPORT"
    import_remote_show_servers "$IMPORT_REMOTE_REPORT"
    import_remote_show_links "$IMPORT_REMOTE_REPORT"
    echo "  Project URL:     $(import_kv "$IMPORT_REMOTE_REPORT" project_url)"
    echo "  Table prefix:    ${prefix:-unknown}"
    echo "  Database:        $(import_kv "$IMPORT_REMOTE_REPORT" db_name) on $(import_kv "$IMPORT_REMOTE_REPORT" db_host), user $(import_kv "$IMPORT_REMOTE_REPORT" db_user), password $(import_kv "$IMPORT_REMOTE_REPORT" db_password_hint)"
    if [ "$db_ok" = yes ]; then
        echo "  Database access: OK ($(import_kv "$IMPORT_REMOTE_REPORT" db_server_version), $(import_kv "$IMPORT_REMOTE_REPORT" db_tables) tables, $(import_kv "$IMPORT_REMOTE_REPORT" db_size_mb) MB)"
        echo "  Database format: $IMPORT_REMOTE_DATABASE_FORMAT"
        if [ "$IMPORT_REMOTE_DATABASE_FORMAT" = sql ] && [ "$IMPORT_DATABASE_FORMAT" = auto ]; then
            echo "  Native import:   $(import_kv "$IMPORT_REMOTE_REPORT" db_directory_reason)"
        fi
    else
        echo -e "  Database access: ${RED}failed${NC} ($(import_kv "$IMPORT_REMOTE_REPORT" db_error))"
    fi
    if [ "$IMPORT_REMOTE_RSYNC" = yes ]; then
        echo "  Transfer:        rsync${IMPORT_REMOTE_RSYNC_VERSION:+ $IMPORT_REMOTE_RSYNC_VERSION}, dump compressed with ${IMPORT_REMOTE_COMPRESSOR:-gzip}"
    else
        echo "  Transfer:        tar over ssh (install rsync on the old server for progress and resumable transfers), dump compressed with ${IMPORT_REMOTE_COMPRESSOR:-gzip}"
    fi
    encoding=$(import_kv "$IMPORT_REMOTE_REPORT" ioncube)
    case "$encoding" in
        yes) echo "  Encoding:        IonCube (the ionCube loader runs)" ;;
        no) echo "  Encoding:        plain PHP (the ionCube loader is disabled)" ;;
    esac
    nginx_lines=$(import_kv "$IMPORT_REMOTE_REPORT" nginx_config_lines)
    nginx_files=$(import_kv "$IMPORT_REMOTE_REPORT" nginx_site_files)
    if [ "${nginx_lines:-0}" -gt 0 ] 2>/dev/null; then
        echo "  Web server:      nginx configuration read ($(import_kv "$IMPORT_REMOTE_REPORT" nginx_config_source), $nginx_lines lines${nginx_files:+; the site is named in ${nginx_files//,/, }})"
    else
        echo "  Web server:      no nginx configuration found on the old server"
    fi
    if [ "$(import_kv "$IMPORT_REMOTE_REPORT" db_non_transactional)" -gt 0 ] 2>/dev/null; then
        echo -e "  ${YELLOW}$(import_kv "$IMPORT_REMOTE_REPORT" db_non_transactional) tables use MyISAM or Aria: the dump locks the tables while it runs, writes on the old site wait.${NC}"
    fi
    if [ "${HEADLESS:-}" = "y" ]; then
        break
    fi
    while :; do
        echo -n "Paths to leave behind, space separated (empty: as listed above): "
        prompt_read more
        [ -n "$more" ] || break 2
        if import_remote_paths_ok "$more"; then
            IMPORT_EXCLUDE="${IMPORT_EXCLUDE:+$IMPORT_EXCLUDE }$more"
            break
        fi
        echo -e "${RED}Plain paths relative to the site directory, space separated (contents/videos_sources backup)${NC}"
    done
    echo "  Detecting again, leaving behind: $IMPORT_EXCLUDE"
    echo ""
    done
    # Before anything is written here or read there beyond the detection.
    import_confirm_external_links "$IMPORT_REMOTE_REPORT" \
        "Leave them behind with IMPORT_EXCLUDE (the paths are relative to the site directory), or remove them on the old server." || {
        [ $? -eq 2 ] && exit 0
        exit 1
    }
    import_remote_load_excludes "$IMPORT_REMOTE_REPORT"
    if [ "$IMPORT_REMOTE_RSYNC" != yes ] && [ "${#IMPORT_EXCLUDE_PATTERNS[@]}" -gt 0 ]; then
        import_remote_tar_exclusions_ok || exit 1
    fi
    IMPORT_SITE_IONCUBE=$(import_kv "$IMPORT_REMOTE_REPORT" ioncube)
    import_save_nginx_config "$IMPORT_REMOTE_REPORT"
    # Reject unsupported source routing before starting the dump or site
    # transfer; a pass of the files alone writes no rules.
    if [ "$IMPORT_NGINX_REWRITES" = source ] && [ "${IMPORT_FILES_ONLY:-no}" != yes ]; then
        import_prepare_source_nginx_rewrites
    fi
    # Paths are validated above; quote each whole list for Bash and Compose.
    if [ -f .env ]; then
        if [ -n "$IMPORT_EXCLUDE" ]; then
            set_env_value IMPORT_EXCLUDE "'$IMPORT_EXCLUDE'" || {
                echo "ERROR: Could not save IMPORT_EXCLUDE to .env; the import was stopped before transfer." >&2
                exit 1
            }
        else
            remove_env_value IMPORT_EXCLUDE || {
                echo "ERROR: Could not remove IMPORT_EXCLUDE from .env; the import was stopped before transfer." >&2
                exit 1
            }
        fi
        if [ -n "$IMPORT_INCLUDE" ]; then
            set_env_value IMPORT_INCLUDE "'$IMPORT_INCLUDE'" || {
                echo "ERROR: Could not save IMPORT_INCLUDE to .env; the import was stopped before transfer." >&2
                exit 1
            }
        else
            remove_env_value IMPORT_INCLUDE || {
                echo "ERROR: Could not remove IMPORT_INCLUDE from .env; the import was stopped before transfer." >&2
                exit 1
            }
        fi
        import_remember_external_links || {
            echo "ERROR: Could not save IMPORT_EXTERNAL_LINKS_ACCEPTED to .env; the import was stopped before transfer." >&2
            exit 1
        }
    fi
    if [ -n "$IMPORT_EXCLUDE$IMPORT_INCLUDE" ]; then
        echo "  Left behind on request: ${IMPORT_EXCLUDE:-nothing}; taken along on request: ${IMPORT_INCLUDE:-nothing} (kept in .env for the next pass)"
    fi
    if [ -z "$IMPORT_SITE_VERSION" ] || [ -z "$IMPORT_OLD_PATH" ]; then
        echo -e "${RED}ERROR: the KVS version or the project path could not be read on the old server${NC}"
        exit 1
    fi
    if [[ ! "$prefix" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
        echo -e "${RED}ERROR: the table prefix read on the old server ('${prefix:-<empty>}') is not a usable identifier${NC}"
        exit 1
    fi
    multi=$(import_kv "$IMPORT_REMOTE_REPORT" tables_prefix_multi)
    if [ -n "$multi" ] && [ "$multi" != "$prefix" ]; then
        echo -e "${RED}ERROR: the site is a clone sharing the database of another site (tables_prefix_multi '$multi' differs from tables_prefix '$prefix'); import the site that owns the database${NC}"
        exit 1
    fi
    IMPORT_TABLES_PREFIX=$prefix
    if [ "$db_ok" != yes ] && [ "${IMPORT_FILES_ONLY:-no}" != yes ]; then
        echo -e "${RED}ERROR: the database of the old server does not answer; fix the access there, or dump it yourself and use IMPORT_SITE_DIR with IMPORT_DB_DUMP${NC}"
        exit 1
    fi
    IMPORT_REMOTE_SPACE_SOURCE="ssh://$IMPORT_SSH_TARGET:$IMPORT_REMOTE_PORT$IMPORT_REMOTE_DIR"
    if [ -n "$IMPORT_REUSE_SITE_DIR" ]; then
        if [ "${IMPORT_FILES_ONLY:-no}" = yes ] && { [ ! -d "/var/www/$DOMAIN" ] ||
            [ -f "$(import_marker_file "/var/www/$DOMAIN").takeover" ] ||
            [ "$(cat -- "$(import_marker_file "/var/www/$DOMAIN")" 2>/dev/null)" != "$IMPORT_REMOTE_SPACE_SOURCE" ]; }; then
            echo -e "${RED}ERROR: IMPORT_FILES_ONLY does not take over $IMPORT_REUSE_SITE_DIR; bring those files up to date under their own domain, the pass without IMPORT_FILES_ONLY takes them over${NC}"
            exit 1
        fi
        import_take_over_site "$IMPORT_REUSE_SITE_DIR" "/var/www/$DOMAIN" "$IMPORT_REMOTE_SPACE_SOURCE" inspect || exit 1
    else
        import_destination_ready "/var/www/$DOMAIN" "$IMPORT_REMOTE_SPACE_SOURCE" || exit 1
    fi
    if [ "${IMPORT_FILES_ONLY:-no}" = yes ]; then space_stage=pending; fi
    import_remote_free_space_check "$IMPORT_REMOTE_REPORT" "/var/www/$DOMAIN" "$IMPORT_REMOTE_SPACE_SOURCE" "$space_stage" || exit 1
    if [ "$IMPORT_REMOTE_RSYNC" = yes ]; then
        import_ensure_tool rsync || exit 1
    fi
    if [ "$IMPORT_REMOTE_COMPRESSOR" = zstd ] && [ "${IMPORT_FILES_ONLY:-no}" != yes ]; then
        import_ensure_tool zstd || exit 1
    fi
    if [ "$IMPORT_OLD_PATH" != "/var/www/kvs" ]; then
        echo "  Server paths:    $IMPORT_OLD_PATH -> /var/www/kvs"
    fi
}

# A KVS archive is optional for an import: the site brings its version,
# its encoding and its nginx rewrites. One in kvs-archive/ must be the
# version of the imported site, it is what the init falls back on for
# the rewrites.
import_check_kvs_archive_version() {
    local archive archive_version

    archive=$(setup_kvs_archive) || return 1
    if [ -z "$archive" ]; then
        echo "  KVS archive:     none in kvs-archive/, none needed (the site brings its version, its encoding and its nginx rewrites)"
        return 0
    fi
    archive_version=$(import_archive_version "$archive")
    if [ "$archive_version" != "$IMPORT_SITE_VERSION" ]; then
        echo -e "${RED}ERROR: $(basename "$archive") is KVS ${archive_version:-of unknown version} while the site is KVS $IMPORT_SITE_VERSION; use the archive of the same version${NC}"
        exit 1
    fi
}

# The KVS license is bound to the domain: a site configured for another
# one runs there only if the license accepts it, which a development
# subdomain of the licensed domain does. The URLs the site keeps on its
# old domain follow the installation.
import_check_domain() {
    local answer

    [ -n "$IMPORT_DETECTED_DOMAIN" ] || return 0
    [ "$IMPORT_DETECTED_DOMAIN" != "$DOMAIN" ] || return 0
    echo ""
    echo -e "${YELLOW}WARNING: the site is configured for $IMPORT_DETECTED_DOMAIN while this installation is for $DOMAIN.${NC}"
    echo "The KVS license is bound to the domain: the site runs on $DOMAIN only if the license accepts it (a development subdomain of the licensed domain does), otherwise request a new archive from KVS."
    if [[ "$IMPORT_DETECTED_DOMAIN" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-]+$ ]]; then
        echo "The project URL and the storage URLs on $IMPORT_DETECTED_DOMAIN become https://$DOMAIN; URLs on other hosts (a CDN) stay."
    else
        echo "The project URL becomes https://$DOMAIN. Storage URLs on $IMPORT_DETECTED_DOMAIN are kept unchanged."
    fi
    if [ "${HEADLESS:-}" != "y" ]; then
        echo -n "Continue anyway? [y/N]: "
        prompt_read answer
        if [[ ! "$answer" =~ ^[Yy]$ ]]; then
            echo "Import cancelled."
            exit 0
        fi
    fi
}

import_confirm() {
    local answer

    echo ""
    echo "The files go to /var/www/$DOMAIN and the database replaces the one of this installation."
    echo "If the DNS still points at the old server, choose the self-signed certificate now and run the setup again after the switch."
    [ "${HEADLESS:-}" != "y" ] || return 0
    echo -n "Continue with this site? [Y/n]: "
    prompt_read answer
    if [[ "$answer" =~ ^[Nn][Oo]?$ ]]; then
        echo "Import cancelled."
        exit 0
    fi
}

# The source is materialized before anything is built: a failed transfer,
# extraction or copy then costs nothing else. A site directory is copied
# here too: the nginx rewrites are looked for right after in
# /var/www/<domain>, where its _INSTALL lands, and rules written there
# before the copy left a directory the copy refused as not empty.
import_fetch_source() {
    [ "$IMPORT_MODE" = true ] || return 0
    case "$IMPORT_SOURCE" in
        archive) import_fetch_archive ;;
        remote) import_fetch_remote ;;
        directory)
            echo "  Placing the imported site files..."
            if ! import_place_site "$IMPORT_SITE_DIR" "/var/www/$DOMAIN"; then
                echo -e "${RED}ERROR: could not place the site files${NC}"
                import_recheck_site_links "/var/www/$DOMAIN"
                exit 1
            fi
            import_recheck_site_links "/var/www/$DOMAIN"
            return 0
            ;;
        *) return 0 ;;
    esac
    echo ""
    import_validate_local_materials
}

# The nginx configuration of the old server, as the exporter's detect or
# the manifest of its archive carried it, lands next to the import marker:
# the operator's custom rules to merge into the stack's vhost template,
# and the KVS rewrite rules when the site kept no _INSTALL directory.
import_save_nginx_config() {
    local report="$1" lines

    IMPORT_NGINX_CONFIG="$IMPORT_STAGING/${DOMAIN}.old-nginx.conf"
    mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" || exit 1
    if lines=$(import_nginx_config_save "$report" "$IMPORT_NGINX_CONFIG"); then
        echo "  Old nginx configuration saved to $IMPORT_NGINX_CONFIG ($lines lines): merge custom rules into conf/nginx/templates/kvs.conf.tpl"
    else
        rm -f "$IMPORT_NGINX_CONFIG"
        IMPORT_NGINX_CONFIG=""
    fi
}

# Prepare source routing during SSH inspection, before any long-running transfer.
import_prepare_source_nginx_rewrites() {
    if [ -z "${IMPORT_NGINX_CONFIG:-}" ] || [ ! -s "$IMPORT_NGINX_CONFIG" ]; then
        echo "ERROR: IMPORT_NGINX_REWRITES=source requires the old server nginx configuration in the import report." >&2
        exit 1
    fi
    if ! IMPORT_NGINX_SOURCE_RULES=$(import_nginx_rewrites_from_config "$IMPORT_NGINX_CONFIG" \
        "${IMPORT_REMOTE_DIR:-$IMPORT_OLD_PATH}" "$IMPORT_OLD_PATH" source \
        "${IMPORT_DETECTED_DOMAIN:-${IMPORT_SOURCE_DOMAIN:-}}") || [ -z "$IMPORT_NGINX_SOURCE_RULES" ]; then
        echo "ERROR: source nginx routing could not be adapted automatically; no rewrite file was replaced." >&2
        echo "Provide IMPORT_NGINX_REWRITES as a complete fragment prepared for Docker." >&2
        exit 1
    fi
}

# import_ensure_nginx_rewrites [site directory]
# The KVS rewrite rules the vhost includes, as _INSTALL/nginx_config.txt
# of the imported site: IMPORT_NGINX_REWRITES first; else the copy kept
# from an earlier pass, under this domain or the one taken over; else the
# file KVS ships, when the site kept it; else the KVS archive (the init
# extracts them); else the unambiguous rules recovered from the old
# server's nginx configuration. Written after every transfer, since
# rsync mirrors the old server and removes a file it does not have. A
# file given or recovered is kept as import/<domain>.nginx_config.txt,
# outside the webroot the init cleans _INSTALL from: the archive of a
# fresh install has no counterpart here, that copy is what a re-run with
# recreated volumes takes the rules from.
import_ensure_nginx_rewrites() {
    local site="${1:-/var/www/$DOMAIN}" target kept previous last from rules count temporary

    unset KVS_NGINX_REWRITES_SHA256
    # The record of a sha256 vouched for by an earlier run: this run
    # writes its own, or none when the init takes the archive's rules. The
    # earlier one stays under another name for a site imported in place.
    last="$IMPORT_STAGING/${DOMAIN}.nginx_config.last"
    if [ -n "$IMPORT_STAGING" ] && [ -f "$IMPORT_STAGING/${DOMAIN}.nginx_config.vouched" ]; then
        mv -f -- "$IMPORT_STAGING/${DOMAIN}.nginx_config.vouched" "$last" || exit 1
    fi
    target="$site/_INSTALL/nginx_config.txt"
    kept="$IMPORT_STAGING/${DOMAIN}.nginx_config.txt"
    if [ "$IMPORT_NGINX_REWRITES" = source ]; then
        if [ "$IMPORT_MODE" != true ]; then
            if [ ! -s "$kept" ]; then
                echo "ERROR: no saved nginx source fragment; run source recovery as part of an import first." >&2
                exit 1
            fi
            import_vouch_nginx_rewrites "$site" "$kept" || exit 1
            echo "  Nginx rewrites:  restored the saved source fragment"
            return 0
        fi
        if [ -z "${IMPORT_NGINX_SOURCE_RULES:-}" ]; then
            import_prepare_source_nginx_rewrites
        fi
        mkdir -p "$IMPORT_STAGING" || exit 1
        temporary=$(mktemp "$IMPORT_STAGING/.nginx-rewrites.XXXXXX") || exit 1
        if ! printf '# Complete nginx routing fragments recovered from source.\n%s\n' "$IMPORT_NGINX_SOURCE_RULES" > "$temporary" ||
            ! import_vouch_nginx_rewrites "$site" "$temporary" || ! mv -f -- "$temporary" "$kept"; then
            rm -f -- "$temporary"
            exit 1
        fi
        echo "  Nginx rewrites:  complete source fragments recovered, PHP backend adapted and rules saved for later runs"
        return 0
    fi
    if [ -n "$IMPORT_NGINX_REWRITES" ]; then
        if [ ! -f "$IMPORT_NGINX_REWRITES" ] || [ ! -r "$IMPORT_NGINX_REWRITES" ] || [ ! -s "$IMPORT_NGINX_REWRITES" ]; then
            echo -e "${RED}ERROR: IMPORT_NGINX_REWRITES is not a readable, non-empty file${NC}"
            exit 1
        fi
        mkdir -p "$IMPORT_STAGING" || exit 1
        # Stage before replacing either copy: the input may be one of them.
        temporary=$(mktemp "$IMPORT_STAGING/.nginx-rewrites.XXXXXX") || exit 1
        if [ "$IMPORT_NGINX_REWRITES" = "$target" ] || [ "$IMPORT_NGINX_REWRITES" -ef "$target" ]; then
            import_vouch_nginx_rewrites "$site" "" || { rm -f -- "$temporary"; exit 1; }
            from="$IMPORT_STAGING/${DOMAIN}.nginx_config.vouched"
        else
            from=$IMPORT_NGINX_REWRITES
        fi
        if ! cp -- "$from" "$temporary" ||
            ! import_vouch_nginx_rewrites "$site" "$temporary" || ! mv -f -- "$temporary" "$kept"; then
            rm -f -- "$temporary"
            exit 1
        fi
        echo "  Nginx rewrites:  from $IMPORT_NGINX_REWRITES (kept in $kept for the next pass)"
        return 0
    fi
    if [ "$IMPORT_MODE" != true ]; then
        # Restore the saved selection even if a transfer or an archive put
        # stock rules back into _INSTALL since the previous setup.
        if [ -f "$site/admin/include/setup.php" ] && [ -s "$kept" ]; then
            import_vouch_nginx_rewrites "$site" "$kept" || exit 1
        fi
        return 0
    fi
    previous=""
    if [ -n "${IMPORT_REUSE_SITE_DIR:-}" ]; then
        previous="$IMPORT_STAGING/$(basename "$IMPORT_REUSE_SITE_DIR").nginx_config.txt"
    fi
    for from in "$kept" "$previous"; do
        { [ -n "$from" ] && [ -s "$from" ]; } || continue
        [ "$from" = "$kept" ] || cp -- "$from" "$kept" || exit 1
        import_vouch_nginx_rewrites "$site" "$kept" || exit 1
        echo "  Nginx rewrites:  from the earlier pass ($from)"
        return 0
    done
    if [ -s "$target" ] || [ -L "$target" ] || [ -L "$site/_INSTALL" ] ||
        { [ -e "$site/_INSTALL" ] && [ ! -d "$site/_INSTALL" ]; } ||
        { [ -e "$target" ] && [ ! -f "$target" ]; }; then
        import_vouch_nginx_rewrites "$site" "" || exit 1
        echo "  Nginx rewrites:  from the site's _INSTALL/nginx_config.txt"
        return 0
    fi
    if ls kvs-archive/KVS_*.zip 1>/dev/null 2>&1; then
        echo "  Nginx rewrites:  from the KVS archive in kvs-archive/"
        return 0
    fi
    # The init deletes _INSTALL once it has the rules: a site imported in
    # place has no other copy of those it shipped.
    if [ "${IMPORT_SOURCE:-}" = directory ] && [ -s "$last" ] && import_same_path "$IMPORT_SITE_DIR" "$site"; then
        import_vouch_nginx_rewrites "$site" "$last" || exit 1
        echo "  Nginx rewrites:  those the site had at the earlier pass"
        return 0
    fi
    if [ -n "$IMPORT_NGINX_CONFIG" ] && [ -s "$IMPORT_NGINX_CONFIG" ]; then
        if ! rules=$(import_nginx_rewrites_from_config "$IMPORT_NGINX_CONFIG" "${IMPORT_REMOTE_DIR:-$IMPORT_OLD_PATH}" "$IMPORT_OLD_PATH" \
            plain "${IMPORT_DETECTED_DOMAIN:-${IMPORT_SOURCE_DOMAIN:-}}"); then
            echo "ERROR: automatic nginx rewrite recovery is unsafe; no rewrite file was written." >&2
            echo "Set IMPORT_NGINX_REWRITES to a complete server-context fragment adapted for Docker, then run the same command again." >&2
            exit 1
        fi
        count=$(printf '%s\n' "$rules" | grep -c '^rewrite' || true)
        if [ "${count:-0}" -gt 0 ]; then
            mkdir -p "$IMPORT_STAGING" || exit 1
            {
                echo "# Rewrite rules recovered by kvs-install from the nginx configuration of the old server"
                echo "# ($IMPORT_NGINX_CONFIG, the server blocks serving the site). The KVS package ships"
                echo "# this file as _INSTALL/nginx_config.txt; replace it with that one to be exact."
                printf '%s\n' "$rules"
            } > "$kept" || exit 1
            import_vouch_nginx_rewrites "$site" "$kept" || exit 1
            echo "  Nginx rewrites:  $count rules recovered from the old server's nginx configuration, written to $target (check them; kept in $kept for the next pass)"
            return 0
        fi
    fi
    echo -e "${RED}ERROR: no nginx rewrite rules for the site: it has no _INSTALL/nginx_config.txt, kvs-archive/ holds no KVS archive and the old server's nginx configuration gave none.${NC}"
    echo "Set IMPORT_NGINX_REWRITES to the nginx_config.txt of KVS ${IMPORT_SITE_VERSION:-<version>} (the _INSTALL directory of its package) or to the rewrite block of the old vhost${IMPORT_NGINX_CONFIG:+ (saved in $IMPORT_NGINX_CONFIG)}, and run the same command again."
    exit 1
}

# The archive is unpacked in a private directory next to the site, then
# the site's entries are renamed into place: nothing the archive holds
# besides the site ever sits in the webroot, and the dump never does.
import_fetch_archive() {
    local destination="/var/www/$DOMAIN" stage settled

    if [ "${IMPORT_CLI_PACKAGE:-false}" = true ]; then
        import_extract_cli_package "$destination" || exit 1
        echo "  Site files in $destination, dump in $IMPORT_DB_DUMP"
        return
    fi
    echo ""
    echo -e "${CYAN}Extracting $IMPORT_ARCHIVE into $destination...${NC}"
    import_destination_ready "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
    import_mark_destination "$destination" "archive:$IMPORT_ARCHIVE" || exit 1
    stage=$(import_stage_dir_for "$destination") || exit 1
    settled=$(
        # A mount-point stage has a unique name; clean it on failure as well
        # as success so a retry does not leave another extracted site behind.
        trap 'rm -rf -- "$stage"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        rm -rf -- "$stage"
        mkdir -m 700 "$stage" || exit 1
        # The archive can restore permissions on its own root entry.
        if ! import_archive_extract "$IMPORT_ARCHIVE" "$IMPORT_ARCHIVE_COMMAND" "$stage/tree" >&2; then
            echo -e "${RED}ERROR: the extraction failed${NC}" >&2
            exit 1
        fi
        mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" || exit 1
        import_archive_settle "$stage" "tree/$IMPORT_ARCHIVE_ROOT" "tree/$IMPORT_ARCHIVE_DUMP" "${IMPORT_ARCHIVE_MANIFEST:+tree/$IMPORT_ARCHIVE_MANIFEST}" "$IMPORT_STAGING" "$destination"
    ) || exit 1
    IMPORT_DB_DUMP=$(import_field "$settled" 1)
    IMPORT_RAW_MANIFEST=$(import_field "$settled" 2)
    IMPORT_RAW_DUMP_ID=$(import_field "$settled" 3)
    IMPORT_RAW_MANIFEST_ID=$(import_field "$settled" 4)
    if [ -s "$IMPORT_RAW_MANIFEST" ]; then
        import_save_nginx_config "$IMPORT_RAW_MANIFEST"
    fi
    IMPORT_RAW_DUMP=$IMPORT_DB_DUMP
    IMPORT_SITE_DIR=$destination
    echo -e "  ${GREEN}✓${NC} Site files in $destination, dump in $IMPORT_DB_DUMP"
}

import_native_target_supported() {
    local version="${MARIADB_VERSION:-12.3}" major minor
    [[ "$version" =~ ^([0-9]+)\.([0-9]+)(\.|$) ]] || return 1
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    ((major > 11 || (major == 11 && minor >= 8)))
}

import_fetch_remote() {
    local destination="/var/www/$DOMAIN" source dump extension pid transfer_status=0 transfer_logs reserve marker resume_report=""

    source="ssh://$IMPORT_SSH_TARGET:${IMPORT_SSH_PORT:-$IMPORT_REMOTE_PORT}$IMPORT_REMOTE_DIR"
    extension=gz
    if [ "$IMPORT_REMOTE_COMPRESSOR" = zstd ]; then
        extension=zst
    fi
    if [ "${IMPORT_FILES_ONLY:-no}" != yes ] && [ "$IMPORT_REMOTE_DATABASE_FORMAT" = directory ] && ! import_native_target_supported; then
        if [ "$IMPORT_DATABASE_FORMAT" = directory ]; then
            echo "ERROR: native directory import requires MariaDB 11.8 or newer on the destination" >&2
            exit 1
        fi
        echo "  Using SQL export: the selected destination MariaDB does not support native directory loading with deferred indexes."
        IMPORT_REMOTE_DATABASE_FORMAT=sql
    fi
    mkdir -p "$IMPORT_STAGING" && chmod 700 "$IMPORT_STAGING" || exit 1
    dump="$IMPORT_STAGING/${DOMAIN}.sql.$extension"
    if [ "$IMPORT_REMOTE_DATABASE_FORMAT" = directory ]; then
        dump="$IMPORT_STAGING/${DOMAIN}.mariadb.tar.$extension"
    fi
    if [ -n "${IMPORT_TAKEOVER_PLAN:-}" ]; then
        import_take_over_site "$IMPORT_REUSE_SITE_DIR" "$destination" "$source" transfer || exit 1
        IMPORT_TAKEOVER_HELD="" IMPORT_TAKEOVER_MARKER=""
    fi
    # The dump first, the files after: whatever the site creates during a
    # long transfer then exists as files the database does not know yet,
    # which is harmless, instead of rows whose files never came. A second
    # pass, once the old site is frozen, carries the changes made since.
    echo ""
    if [ "${IMPORT_FILES_ONLY:-no}" = yes ]; then
        echo "  No dump in a pass of the files alone (IMPORT_FILES_ONLY=yes); a dump an earlier run received stays as it is."
    elif [ "${IMPORT_REUSE_DUMP:-no}" = yes ]; then
        echo -e "${CYAN}Checking the database dump an earlier run received...${NC}"
        IMPORT_RAW_DUMP_ID=$(import_transfer_identity "$dump") || IMPORT_RAW_DUMP_ID=""
        import_reuse_dump "$dump" "$destination" "$source" "$IMPORT_TABLES_PREFIX" || exit 1
        [ -n "$IMPORT_RAW_DUMP_ID" ] || { echo "ERROR: could not identify the reused dump $dump." >&2; exit 1; }
    else
        if [ -s "$dump" ]; then
            echo "  The dump an earlier run received is replaced by a new export (IMPORT_REUSE_DUMP=yes takes it again when only files are left to copy)."
        fi
        echo -e "${CYAN}Receiving the database dump from $IMPORT_SSH_TARGET...${NC}"
        local temporary dump_fd descriptor metadata
        temporary=$(mktemp -- "$IMPORT_STAGING/.received.XXXXXXXX") || exit 1
        # A default ACL can also restrict the owner of a mode-0600 file.
        if ! chmod 600 -- "$temporary" || ! exec {dump_fd}<>"$temporary" ||
            ! mv -fT -- "$temporary" "$dump"; then
            rm -f -- "$temporary"
            exit 1
        fi
        descriptor=/proc/self/fd/$dump_fd
        import_remote_dump "$IMPORT_EXPORTER" "$IMPORT_REMOTE_DIR" "$descriptor" &
        pid=$!
        if [ -t 1 ]; then
            import_watch_file_size "$dump" "$pid" "Received"
        fi
        if ! wait "$pid"; then
            echo -e "${RED}ERROR: the dump of the old database failed (see the messages above)${NC}"
            exit 1
        fi
        metadata=$(TZ=UTC0 LC_ALL=C stat -Lc '%a %d:%i:%s:%z' -- "$descriptor") || exit 1
        if [ "${metadata%% *}" != 600 ] || [ -L "$dump" ] || [ ! "$dump" -ef "$descriptor" ]; then
            echo "WARNING: keeping $dump. The received file changed or its mode is not 0600; check it before retrying." >&2
            exit 1
        fi
        IMPORT_RAW_DUMP_ID=${metadata#* }
        exec {dump_fd}>&-
        echo -e "  ${GREEN}✓${NC} Dump received: $dump ($(du -h -- "$dump" | cut -f1))"
    fi
    echo -e "${CYAN}Transferring the site files from $IMPORT_SSH_TARGET:$IMPORT_REMOTE_DIR${KVS_INSTALL_VERSION:+ (kvs-install $KVS_INSTALL_VERSION)}...${NC}"
    import_destination_ready "$destination" "$source" || exit 1
    marker=$(import_marker_file "$destination")
    if [ -f "$marker" ] && [ "$(cat -- "$marker")" = "$source" ]; then
        resume_report=${IMPORT_REMOTE_REPORT:-}
    fi
    if [ "${IMPORT_FILES_ONLY:-no}" = yes ]; then
        import_mark_destination_files_only "$destination" "$source" "$IMPORT_STAGING/$DOMAIN" || exit 1
    else
        import_mark_destination "$destination" "$source" || exit 1
    fi
    transfer_logs=$(mktemp -d "$LOG_DIR/import-transfer.XXXXXX") || exit 1
    # Recheck other devices and reserve only the copies sharing the site device.
    if [ "${IMPORT_FILES_ONLY:-no}" = yes ]; then
        reserve=$(import_remote_database_space_mb "${IMPORT_REMOTE_REPORT:-}" pending "$destination") || exit 1
    else
        reserve=$(import_remote_database_space_mb "${IMPORT_REMOTE_REPORT:-}" received "$destination") || exit 1
    fi
    IMPORT_RESUME_SPACE_REPORT="$resume_report" IMPORT_TRANSFER_LOG_DIR="$transfer_logs" IMPORT_TRANSFER_RESERVE_MB="$reserve" \
        import_remote_files "$IMPORT_REMOTE_DIR" "$destination" "$IMPORT_REMOTE_RSYNC" "${IMPORT_EXCLUDE_PATTERNS[@]}" || transfer_status=$?
    # The transfer followed the links it met, hours after the detection on
    # a large site: the same search again, compared with the list shown,
    # stops the import before anything else when they changed, and takes
    # what a new link brought back out of the copy. After a failed transfer
    # too, when the old server still answers.
    if [ "$transfer_status" -ne 0 ]; then
        import_remote_recheck_links "${IMPORT_REMOTE_REPORT:-}" "$destination" best-effort || true
        echo -e "${RED}ERROR: the file transfer failed (status $transfer_status); run the same command again to resume it${NC}"
        echo "  Transfer diagnostics: $transfer_logs"
        exit "$transfer_status"
    fi
    import_remote_recheck_links "${IMPORT_REMOTE_REPORT:-}" "$destination" || exit 1
    rm -rf -- "$transfer_logs"
    echo -e "  ${GREEN}✓${NC} Site files in $destination"
    import_ssh_close
    [ "${IMPORT_FILES_ONLY:-no}" != yes ] || return 0
    IMPORT_DB_DUMP=$dump
    IMPORT_RAW_DUMP=$dump
    IMPORT_SITE_DIR=$destination
}

# SITE_PREFIX=kvs is both the legacy prefix (option 2) and the placeholder
# that .env.example ships and a retirement for a new domain puts back. It is a
# saved choice when .env records it (SITE_PREFIX_LEGACY=yes) or when this .env
# has been through a setup already, which generated its MariaDB password; a
# legacy site from before the record exists is in that case. A selection a
# retirement left pending (SITE_PREFIX_RESELECT=yes) wins over both. A saved
# prefix is never chosen again, like any other prefix: renaming it would
# bring the stack up on new, empty volumes and orphan the database.
site_prefix_is_saved() {
    [ "${SITE_PREFIX_RESELECT:-}" != yes ] || return 1
    [ "${SITE_PREFIX_LEGACY:-}" != yes ] || return 0
    [ -n "${MARIADB_PASSWORD:-}" ] && [ "$MARIADB_PASSWORD" != CHANGE_ME_KVS_PASSWORD ]  # pragma: allowlist secret
}

# import_files_only: the pass IMPORT_FILES_ONLY=yes asks for. The old
# server is inspected as for any import and its site files come into
# /var/www/<domain> through the same transfer, then the setup stops: no
# dump is received and one an earlier run left stays, the database volume,
# the images and the containers are not touched, and .env keeps the domain
# and the choices of the last full pass (the paths left behind or taken
# along aside, kept for every pass). A large site copies its files this
# way while it stays live, without the hours of a database export, and a
# catch-up right before its writes are frozen leaves the last pass, the
# one with a fresh dump, little to copy. The site directory must be
# absent, empty or filled from the same old server, as for any import;
# its files become the old server's, configuration files included, which
# the next full pass sets up for this server again.
import_files_only() {
    local destination="/var/www/$DOMAIN" answer completed="" env_domain project
    # A files-only pass never selects a prefix. Use an existing choice for
    # this domain, otherwise budget the future database on the site disk.
    local IMPORT_VOLUME_PROJECT=""
    if [ "$PREVIOUS_DOMAIN" = "$DOMAIN" ] && [ -n "${SITE_PREFIX:-}" ] &&
        [ "${SITE_PREFIX_RESELECT:-}" != yes ] && { [ "$SITE_PREFIX" != kvs ] || site_prefix_is_saved; }; then
        IMPORT_VOLUME_PROJECT=$SITE_PREFIX
    fi

    if ! declare -F import_validate_site >/dev/null; then
        echo -e "${RED}ERROR: the import library $IMPORT_LIB is missing; run setup.sh from a full checkout of the repository${NC}"
        exit 1
    fi
    IMPORT_DATABASE_FORMAT=$IMPORT_DATABASE_FORMAT_REQUEST
    echo ""
    echo -e "${CYAN}Site files from the old server, nothing else (IMPORT_FILES_ONLY=yes): no dump, the database and the containers stay as they are${NC}"
    import_inspect_remote
    env_domain=$PREVIOUS_DOMAIN
    if [ "$env_domain" = "$DOMAIN" ]; then
        completed=${KVS_IMPORT_COMPLETED:-}
    fi
    echo ""
    echo "The site files are copied to $destination. With rsync, files deleted on the old server are removed here."
    echo "With tar, files deleted or renamed on the old server remain here under their old names."
    if [ -n "$completed" ]; then
        echo -e "${YELLOW}An import completed here on $completed: its site files, configuration included, become the old server's until the next pass without IMPORT_FILES_ONLY. Never run this once the site is live here.${NC}"
    fi
    if [ "${HEADLESS:-}" != "y" ]; then
        echo -n "Continue? [Y/n]: "
        prompt_read answer
        if [[ "$answer" =~ ^[Nn][Oo]?$ ]]; then
            echo "Cancelled."
            exit 0
        fi
    fi
    import_fetch_remote
    echo ""
    echo -e "${GREEN}The site files were copied to $destination; no dump was received, the database and the containers were left as they were.${NC}"
    echo "Next: once the writes on the old site are frozen, the same command without IMPORT_FILES_ONLY (with VOLUME_CHOICE=1 after a completed import) exports a fresh dump, copies what changed since this pass and loads the database."
    project=${COMPOSE_PROJECT_NAME:-}
    if [ "$env_domain" = "$DOMAIN" ] && [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] &&
        docker ps -q --filter "label=com.docker.compose.project=$project" 2>/dev/null | grep . >/dev/null; then
        echo -e "${YELLOW}The containers of $project still run on these files, now with the old server's setup.php and setup_db.php: the copy of the site they serve fails until that pass sets the files up for this server again.${NC}"
    fi
}

KVS_ADMIN_PASSWORD_PROVIDED=false
if [ -n "${KVS_ADMIN_PASSWORD:-}" ]; then
    KVS_ADMIN_PASSWORD_PROVIDED=true
    if [ "${#KVS_ADMIN_PASSWORD}" -lt 20 ]; then
        echo "ERROR: KVS_ADMIN_PASSWORD must contain at least 20 characters" >&2
        exit 1
    fi
fi
KVS_ADMIN_PASSWORD_GENERATED=false

# KVS support access opt-out. The request is captured before .env is sourced
# so that a value stored by an earlier run cannot override an explicit one.
DISABLE_KVS_SUPPORT_ACCESS_REQUEST="${DISABLE_KVS_SUPPORT_ACCESS:-}"
case "$DISABLE_KVS_SUPPORT_ACCESS_REQUEST" in
    ''|true|false) ;;
    *)
        echo "ERROR: DISABLE_KVS_SUPPORT_ACCESS must be true or false" >&2
        exit 1
        ;;
esac

# Colors

readonly MAX_SITE_PREFIX_LENGTH=235

#################################################################
# Pre-flight Checks
#################################################################

# Check internet connectivity with multiple fallbacks
check_internet() {
    local endpoints=(
        "https://1.1.1.1"              # Cloudflare DNS (fast, reliable)
        "https://8.8.8.8"              # Google DNS (backup)
        "https://cloudflare.com/cdn-cgi/trace"  # Cloudflare trace (fast)
        "https://www.google.com"       # Google homepage (widely available)
    )

    for endpoint in "${endpoints[@]}"; do
        if curl -sf --connect-timeout 3 --max-time 5 "$endpoint" >/dev/null 2>&1; then
            return 0  # Internet OK
        fi
    done

    return 1  # All endpoints failed
}

# Detect if domain is using Cloudflare CDN (orange cloud proxy)
# NOTE: This detects PROXY (orange cloud), not just DNS nameservers
# Only orange cloud proxy provides CF-IPCountry header for GeoIP
detect_cloudflare() {
    local domain="$1"
    local cf_detected=0

    # Test multiple endpoints to avoid false negatives
    local endpoints=("$domain" "www.$domain")

    for endpoint in "${endpoints[@]}"; do
        # Try HTTPS first, fallback to HTTP
        local response
        response=$(curl -sI --max-time 5 "https://$endpoint" 2>/dev/null) || \
        response=$(curl -sI --max-time 5 "http://$endpoint" 2>/dev/null)

        if [ -z "$response" ]; then
            continue  # Try next endpoint
        fi

        # Check for Cloudflare proxy indicators (orange cloud only)
        # 1. CF-Ray - Most reliable, present on 99%+ of proxied requests
        if echo "$response" | grep -i "^cf-ray:" >/dev/null; then
            cf_detected=1
            break
        fi

        # 2. Server header - Backup check (can be customized but usually present)
        if echo "$response" | grep -i "^server:.*cloudflare" >/dev/null; then
            cf_detected=1
            break
        fi

        # 3. CF-Cache-Status - Present when caching is active
        if echo "$response" | grep -i "^cf-cache-status:" >/dev/null; then
            cf_detected=1
            break
        fi
    done

    if [ "$cf_detected" -eq 1 ]; then
        return 0  # Cloudflare proxy detected (orange cloud)
    fi

    # Check if any endpoint was reachable
    for endpoint in "${endpoints[@]}"; do
        if curl -sf --max-time 5 "https://$endpoint" >/dev/null 2>&1 || \
           curl -sf --max-time 5 "http://$endpoint" >/dev/null 2>&1; then
            return 1  # Reachable but not using Cloudflare proxy
        fi
    done

    return 2  # Cannot reach domain
}

# Print "<free GB> <path>" for the tightest of the paths the installation
# writes to: the site directory under /var/www, the Docker root directory
# (volumes, build cache) and the containerd root (images on Docker 29). Each
# may live on a different filesystem than /, as on hosts with a small system
# disk and a large data disk. CONTAINERD_CONFIG_FILE exists for the tests.
preflight_free_disk_gb() {
    local path docker_root driver_type containerd_root free_gb min_gb="" min_path=""
    local -a paths=()
    for path in "/var/www/${DOMAIN:-}" /var/www /; do
        if [ -d "$path" ]; then
            paths+=("$path")
            break
        fi
    done
    # Without the daemon, which preflight_checks reports, only the site is measured.
    docker_root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) || docker_root=""
    if [ -n "$docker_root" ] && [ -d "$docker_root" ]; then
        paths+=("$docker_root")
    fi
    # Docker 29 stores images through the containerd snapshotter, under the
    # containerd root and not under the Docker root directory. Moving only
    # data-root leaves the image store on the system disk.
    driver_type=$(docker info --format '{{range .DriverStatus}}{{if eq (index . 0) "driver-type"}}{{index . 1}}{{end}}{{end}}' 2>/dev/null) || driver_type=""
    if [[ "$driver_type" == io.containerd.snapshotter.* ]]; then
        containerd_root=$(sed -n 's/^root[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' \
            "${CONTAINERD_CONFIG_FILE:-/etc/containerd/config.toml}" 2>/dev/null | head -n 1)
        containerd_root=${containerd_root:-/var/lib/containerd}
        if [ -d "$containerd_root" ]; then
            paths+=("$containerd_root")
        fi
    fi
    for path in "${paths[@]}"; do
        free_gb=$(df -P "$path" 2>/dev/null | awk 'NR==2 {print int($4/1024/1024)}')
        [ -n "$free_gb" ] || continue
        if [ -z "$min_gb" ] || (( free_gb < min_gb )); then
            min_gb=$free_gb
            min_path=$path
        fi
    done
    echo "${min_gb:-0} ${min_path:-/}"
}

# preflight_kernel_writeback_status <kernel release, as uname -r prints it>
# Prints whether the kernel has the two writeback fixes of 7.2.9 (upstream
# f6988c90671e and 407a5d205179) for the move of the cached inodes of a
# removed cgroup, which can hold the CPUs for a long time after the last
# pass of a large import (lib/import.sh): fixed, vulnerable, unaffected
# before 5.14, which has no such move, or unknown. They came with 7.3-rc5,
# 7.2.9, 6.18.55, 6.12.112 and 6.6.158; nothing is known of the other
# series, nor of a release numbered by its distribution, X.Y.0 followed by
# a build number (Ubuntu, Debian 12), whose sublevel says nothing of the
# stable updates and backports it carries: RHEL 8 has the move in what it
# numbers 4.18.0. A 7.3 release candidate can show its number anywhere in
# the suffix (7.3.0-rc4, 7.3.0-0.rc4.38.fc44, 7.3.0-070300rc4-generic).
preflight_kernel_writeback_status() {
    local release="$1" major minor sublevel rest fixed_sublevel distribution_numbered=no

    if [[ ! "$release" =~ ^([0-9]+)\.([0-9]+)(\.([0-9]+))?(.*)$ ]]; then
        echo unknown
        return 0
    fi
    major=$((10#${BASH_REMATCH[1]}))
    minor=$((10#${BASH_REMATCH[2]}))
    sublevel=$((10#${BASH_REMATCH[4]:-0}))
    rest=${BASH_REMATCH[5]}
    if (( sublevel == 0 )) && [[ "$rest" =~ ^-[0-9] ]]; then
        distribution_numbered=yes
    fi
    if (( major < 5 || (major == 5 && minor < 14) )); then
        if [ "$distribution_numbered" = yes ]; then
            echo unknown
        else
            echo unaffected
        fi
        return 0
    fi
    if (( major > 7 || (major == 7 && minor > 3) )); then
        echo fixed
        return 0
    fi
    if (( major == 7 && minor == 3 )); then
        if (( sublevel == 0 )) && [[ "$rest" =~ (^|[^[:alpha:]])rc([0-9]+) ]] && (( 10#${BASH_REMATCH[2]} < 5 )); then
            echo vulnerable
        else
            echo fixed
        fi
        return 0
    fi
    case "$major.$minor" in
        7.2) fixed_sublevel=9 ;;
        6.18) fixed_sublevel=55 ;;
        6.12) fixed_sublevel=112 ;;
        6.6) fixed_sublevel=158 ;;
        *)
            echo unknown
            return 0
            ;;
    esac
    if [ "$distribution_numbered" = yes ]; then
        echo unknown
    elif (( sublevel >= fixed_sublevel )); then
        echo fixed
    else
        echo vulnerable
    fi
}

# preflight_kernel_writeback_warning <kernel release>: the warning an
# import gets on a kernel without the writeback fixes of 7.2.9, nothing on
# any other. Like the RAM item it asks nothing, so a headless run goes on.
preflight_kernel_writeback_warning() {
    local release="$1"

    [ "$(preflight_kernel_writeback_status "$release")" = vulnerable ] || return 0
    echo -e "${YELLOW}⚠${NC} Kernel: ${release} lacks two writeback fixes of 7.2.9 (also in 6.18.55, 6.12.112 and 6.6.158)"
    echo "  Without them it can hold the CPUs for a long time after the last pass of an import of"
    echo "  millions of files: upgrade it first, see \"After the last pass of a large site\" in README.md"
}

# An installation kvsctl manages, from the moment kvsctl adopts it: kvsctl
# keeps its record in ../kvsctl/state.json, beside this directory, and once
# it has installed a release, docker-compose.release.yml pins the images of
# that release (COMPOSE_FILE loads it; set_compose_file keeps it there).
# kvs-install.sh refuses to update an installation on the same test
# (refuse_kvsctl_managed_install). An adopted stack still builds its images
# here until its first kvsctl upgrade, so nothing that relies on this test
# may assume the release override exists.
kvsctl_manages_stack() {
    [ -e ../kvsctl/state.json ] || [ -e docker-compose.release.yml ]
}

# Pre-flight checks before installation
# docker_is_the_snap: Docker installed from the snap store, which Ubuntu
# Server offers at installation time. Its confinement reaches files under
# /home only: a bind mount of /var/www or of this directory does not reach
# the containers, or reaches them empty without a word, and the site cannot
# run. The snap's command and its data root both tell it apart.
docker_is_the_snap() {
    local root

    case "$(command -v docker 2>/dev/null)" in
        /snap/*) return 0 ;;
    esac
    root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) || root=""
    [[ "$root" == /var/snap/docker/* ]]
}

preflight_checks() {
    echo ""
    echo -e "${CYAN}╔══════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║                     Pre-flight Checks                            ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    local critical_failed=0
    local warnings=0

    # 1. Docker installed
    if command -v docker >/dev/null 2>&1; then
        local docker_version daemon_error
        docker_version=$(docker --version | grep -oP '\d+\.\d+\.\d+' | head -1)
        echo -e "${GREEN}✓${NC} Docker installed: ${docker_version}"
        if docker_is_the_snap; then
            echo -e "${RED}✗${NC} Docker comes from the snap store: its confinement reaches files under /home only, and this stack mounts /var/www and $PWD into the containers"
            echo "  Replace it with Docker Engine: snap remove docker, then curl -fsSL https://get.docker.com | sh, and run the setup again"
            critical_failed=$((critical_failed + 1))
        elif ! daemon_error=$(docker info --format '{{.ServerVersion}}' 2>&1 >/dev/null); then
            echo -e "${RED}✗${NC} The Docker daemon does not answer: ${daemon_error}"
            echo "  Start it (systemctl start docker), then run the setup again"
            critical_failed=$((critical_failed + 1))
        fi
    else
        echo -e "${RED}✗${NC} Docker not installed"
        echo "  Install: curl -fsSL https://get.docker.com | sh"
        critical_failed=$((critical_failed + 1))
    fi

    # 2. Docker Compose installed, 2.10.0 or newer. This script starts the
    # services with "docker compose up --pull missing", which Compose has
    # from 2.8.0 on: an older one would fail there, after the running
    # containers were stopped. And it hands Compose values it has not saved
    # yet through the environment (the MariaDB sizes it checks before it
    # saves them), which 2.8.0 and 2.9.0 let .env override: that check fails
    # on them whenever the sizes change, a first installation included.
    # 2.8.0 also names the volumes of a project <project>-<volume>, which
    # would start a site on new, empty ones. The release override kvsctl
    # lays once it has installed a release stops the build of its pinned
    # services with "build: !reset null", which Compose applies from 2.19.0
    # on (2.18 reads it as a build from a directory named null); an adopted
    # stack has no such file yet. A release asks kvsctl for the same version
    # (COMPOSE_MIN in .github/release.env). Multi-site mode checks its own
    # minimum once the mode is known (require_multi_compose_version), and
    # --resume-import its own (setup_resume_import).
    if docker compose version >/dev/null 2>&1; then
        local compose_version compose_minimum=2.10.0
        local compose_reason="this script starts the services with docker compose up --pull missing (Docker Compose 2.8.0 and newer) and passes values to Compose through the environment, which 2.8.0 and 2.9.0 let .env override"
        if [ -e docker-compose.release.yml ]; then
            compose_minimum=2.19.0
            compose_reason="kvsctl manages this installation, and its release override needs Docker Compose 2.19.0 or newer"
        fi
        if ! compose_version=$(compose_version_at_least "$compose_minimum"); then
            echo -e "${RED}✗${NC} Docker Compose ${compose_version:-unknown} is too old"
            echo "  ${compose_reason}"
            critical_failed=$((critical_failed + 1))
        else
            echo -e "${GREEN}✓${NC} Docker Compose installed: ${compose_version}"
        fi
        # BuildKit, when this stack builds its images. The PHP-FPM and cron
        # images mount the FFmpeg packages of their build stage into the step
        # that installs them (RUN --mount), so the compiler and the package
        # files never become layers, and only BuildKit runs that step.
        # Compose builds with the legacy builder when DOCKER_BUILDKIT is
        # false, and cannot use BuildKit without the buildx plugin: the
        # legacy builder compiles FFmpeg for many minutes and then stops on
        # that step. A stack that runs the images of a kvsctl release
        # (docker-compose.release.yml) builds none.
        if [ ! -e docker-compose.release.yml ]; then
            case "${DOCKER_BUILDKIT:-}" in
                0|f|F|false|FALSE|False)
                    echo -e "${RED}✗${NC} DOCKER_BUILDKIT=${DOCKER_BUILDKIT} selects the legacy builder, which cannot build the PHP-FPM and cron images"
                    echo "  Unset it, BuildKit is the default, and run the setup again"
                    critical_failed=$((critical_failed + 1))
                    ;;
                *)
                    if docker buildx version >/dev/null 2>&1; then
                        echo -e "${GREEN}✓${NC} Docker buildx installed: the images build with BuildKit"
                    else
                        echo -e "${RED}✗${NC} Docker buildx not installed: Docker Compose needs it to build the PHP-FPM and cron images with BuildKit"
                        echo "  Install the buildx plugin (docker-buildx-plugin from Docker's repository, or the distribution's docker-buildx package), then run the setup again"
                        critical_failed=$((critical_failed + 1))
                    fi
                    ;;
            esac
        fi
    else
        echo -e "${RED}✗${NC} Docker Compose not installed"
        echo "  Docker Compose v2 is required (plugin, not standalone)"
        critical_failed=$((critical_failed + 1))
    fi

    # 3. Disk space check (can be bypassed). The site files live under
    # /var/www and the images and volumes under the Docker root directory;
    # either may sit on another filesystem than /, so measure the tightest.
    local free_gb disk_path
    read -r free_gb disk_path < <(preflight_free_disk_gb)
    if (( free_gb >= 20 )); then
        echo -e "${GREEN}✓${NC} Disk space: ${free_gb} GB available on ${disk_path}"
    elif (( free_gb >= 10 )); then
        echo -e "${YELLOW}⚠${NC} Disk space: ${free_gb} GB available on ${disk_path} (minimum 10 GB, recommended 20 GB)"
    else
        echo -e "${RED}✗${NC} Disk space: ${free_gb} GB available on ${disk_path} (need at least 10 GB)"
        warnings=$((warnings + 1))
    fi

    # 4. RAM check (informational only)
    local total_ram_mb free_ram_mb
    total_ram_mb=$(free -m | awk 'NR==2 {print $2}')
    free_ram_mb=$(free -m | awk 'NR==2 {print $7}')

    # Display in GB if >= 1024MB, otherwise in MB
    if (( total_ram_mb >= 1024 )); then
        local total_ram_gb free_ram_gb
        total_ram_gb=$((total_ram_mb / 1024))
        free_ram_gb=$((free_ram_mb / 1024))
        if (( total_ram_mb >= 2048 )); then
            echo -e "${GREEN}✓${NC} RAM: ${total_ram_gb} GB total, ${free_ram_gb} GB available"
        else
            echo -e "${YELLOW}⚠${NC} RAM: ${total_ram_gb} GB total (recommended 2 GB minimum)"
        fi
    else
        echo -e "${YELLOW}⚠${NC} RAM: ${total_ram_mb} MB total (recommended 2 GB minimum)"
    fi

    # Swap (informational only, like the RAM). Without any, a memory peak
    # does not slow the host down: the kernel kills the largest process,
    # MariaDB first, with no clean stop. An import loading a large dump is
    # such a peak, so a small host without swap is told before it starts.
    local swap_mb
    swap_mb=$(free -m | awk 'NR==3 {print $2}')
    [[ "$swap_mb" =~ ^[0-9]+$ ]] || swap_mb=0
    if (( swap_mb > 0 )); then
        echo -e "${GREEN}✓${NC} Swap: ${swap_mb} MB"
    elif (( total_ram_mb < 8192 )); then
        echo -e "${YELLOW}⚠${NC} Swap: none; a memory peak kills the largest process (MariaDB first) instead of slowing the host down. Add a swap file on the system disk before importing a large site."
    else
        echo "  Swap: none"
    fi

    # 5. Kernel writeback fixes (informational only, like the RAM: no
    # question, so a headless run goes on). They matter after the last pass
    # of an import, so only an import gets the warning: here when the
    # environment chose it, in select_import_source when the questionnaire
    # does; any other run gets a plain line.
    local kernel_release
    kernel_release=$(uname -r 2>/dev/null) || kernel_release=""
    case "$(preflight_kernel_writeback_status "$kernel_release")" in
        vulnerable)
            if [ "${IMPORT_MODE:-false}" = true ]; then
                preflight_kernel_writeback_warning "$kernel_release"
            else
                echo "  Kernel: ${kernel_release} (lacks the writeback fixes of 7.2.9, which matter after an import of millions of files)"
            fi
            ;;
        fixed|unaffected)
            echo -e "${GREEN}✓${NC} Kernel: ${kernel_release}"
            ;;
        *)
            echo "  Kernel: ${kernel_release:-unknown} (whether it has the writeback fixes of 7.2.9 is not known)"
            ;;
    esac

    # 6. Internet connectivity (can be bypassed)
    echo -n "  Checking internet connectivity... "
    if check_internet; then
        echo -e "${GREEN}✓${NC} Connected"
    else
        echo -e "${RED}✗${NC} No internet connection"
        echo "  Internet required for downloading Docker images and dependencies"
        warnings=$((warnings + 1))
    fi

    # 7. Required commands, and the packages that install them: ss comes
    # with iproute2, and apt installs awk only by the name of an
    # implementation, mawk on Debian and Ubuntu.
    local required_cmds=("curl" "unzip" "sed" "awk" "grep" "ss")
    local missing_cmds=() missing_packages=()
    for cmd in "${required_cmds[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_cmds+=("$cmd")
            case "$cmd" in
                ss) missing_packages+=(iproute2) ;;
                awk) missing_packages+=(mawk) ;;
                *) missing_packages+=("$cmd") ;;
            esac
        fi
    done

    if [ ${#missing_cmds[@]} -eq 0 ]; then
        echo -e "${GREEN}✓${NC} Required commands: all present"
    else
        echo -e "${RED}✗${NC} Missing commands: ${missing_cmds[*]}"
        echo "  Install: apt update && apt install -y ${missing_packages[*]}"
        critical_failed=$((critical_failed + 1))
    fi

    echo ""

    # Handle critical failures (cannot bypass)
    if (( critical_failed > 0 )); then
        echo -e "${RED}Critical requirements missing. Cannot continue.${NC}"
        echo "Please install the missing requirements above."
        exit 1
    fi

    # Handle warnings (can bypass in dev mode or with confirmation)
    if (( warnings > 0 )); then
        if [ "$DEV_MODE" = true ]; then
            echo -e "${YELLOW}⚠ Warnings detected, but DEV_MODE enabled - continuing anyway${NC}"
            echo ""
        else
            echo -e "${YELLOW}⚠ Some checks have warnings.${NC}"
            echo ""
            echo "Note: KVS needs disk space for thumbnails, screenshots, and user uploads"
            echo "that cannot be delegated to external storage. Low disk space is acceptable"
            echo "for development/testing or sites with minimal content, but may become"
            echo "problematic for production sites with many videos and high traffic."
            echo ""
            # PREFLIGHT_BYPASS answers the question beforehand. A headless run
            # without it cannot be asked: it stops with the reason instead of
            # waiting on a terminal, or exiting with no message at the end of
            # its input as a plain read under set -e did.
            if [[ -z "$PREFLIGHT_BYPASS" ]]; then
                if [ "${HEADLESS:-}" = "y" ]; then
                    echo -e "${RED}ERROR: the pre-flight checks above have warnings, and a headless run cannot ask whether to continue. Fix them, or set PREFLIGHT_BYPASS=y to continue anyway.${NC}" >&2
                    exit 1
                fi
                echo -n "Continue anyway? [y/N]: "
                prompt_read PREFLIGHT_BYPASS
            fi

            if [[ "$PREFLIGHT_BYPASS" =~ ^[Yy]$ ]]; then
                echo -e "${YELLOW}Continuing with warnings...${NC}"
                echo ""
            else
                echo -e "${RED}Installation cancelled.${NC}"
                exit 1
            fi
        fi
    else
        echo -e "${GREEN}✓ All pre-flight checks passed${NC}"
        echo ""
    fi
}

# gum only draws the progress (spinners and boxes); without it the steps
# print plain text. Its release is pinned with the sha256 of each tarball
# (checksums.txt of the release). The "latest" tarball used to be piped from
# curl straight into tar in /usr/local/bin, unverified: an interrupted
# download left a truncated gum there, every later run found it with
# command -v and kept it, and the first step it drew crashed the setup.
GUM_VERSION=2.0.2
GUM_SHA256_X86_64=d842e06d93dbed90af48cb8dd10698db6f22e331fc40346bb37bbc753109edc2
GUM_SHA256_ARM64=8ebf8b54ec1e8c81f2bb58b59ff9b70998186a4d11375f0cf357b80e0ccfa1d5

# install_gum [directory]: install gum when no working one is on the PATH,
# into /usr/local/bin; only the tests name another directory. The tarball
# is downloaded into a temporary directory and checked against its pinned
# sha256; its gum is copied next to its final place, must run there, and is
# then renamed into place. Nothing runs from TMPDIR, which may be mounted
# noexec. The download gives up after a bounded time instead of stalling
# the setup in silence. A gum that does not run in the install directory,
# the truncated one an older release left, is replaced; one installed
# elsewhere is not this script's to touch, and GUM_BIN stays empty then, so
# the helpers print plain text instead of calling it.
install_gum() {
    local install_dir=${1:-/usr/local/bin}
    local existing arch sha256 work

    GUM_BIN=
    if existing=$(command -v gum 2>/dev/null); then
        if "$existing" --version >/dev/null 2>&1; then
            GUM_BIN=$existing
            return 0
        fi
        [ "$existing" = "$install_dir/gum" ] || return 1
        rm -f -- "$existing" || return 1
    fi

    case $(uname -m) in
        x86_64|amd64) arch=x86_64 sha256=$GUM_SHA256_X86_64 ;;
        aarch64|arm64) arch=arm64 sha256=$GUM_SHA256_ARM64 ;;
        *) return 1 ;;
    esac

    work=$(mktemp -d) || return 1
    if curl -fsSL --connect-timeout 10 --max-time 60 --retry 2 --retry-max-time 60 -o "$work/gum.tar.gz" \
        "https://github.com/charmbracelet/gum/releases/download/v${GUM_VERSION}/gum_${GUM_VERSION}_Linux_${arch}.tar.gz" &&
        printf '%s  %s\n' "$sha256" "$work/gum.tar.gz" | sha256sum -c --status - &&
        tar -xzf "$work/gum.tar.gz" -C "$work" --strip-components=1 --wildcards '*/gum' &&
        install -D -m 0755 "$work/gum" "$install_dir/.gum.partial" &&
        "$install_dir/.gum.partial" --version >/dev/null 2>&1 &&
        mv -f -- "$install_dir/.gum.partial" "$install_dir/gum"; then
        rm -rf -- "$work"
        GUM_BIN=$install_dir/gum
        return 0
    fi
    rm -rf -- "$work"
    rm -f -- "$install_dir/.gum.partial"
    return 1
}

# Log a command's output without showing it to the user
# Usage: log_command <command> [args...]

# Run a command with spinner, showing title and result
# A failed step used to show its first ten lines, which for a Docker build
# is the BuildKit preamble while the cause sits at the end. Show the end,
# point at the debug log and name a full filesystem, the usual build killer.


#################################################################
# Progress Tracking
#################################################################
PROGRESS_TOTAL=12
PROGRESS_CURRENT=0





# Calculate and configure dynamic disk space limit for KVS
# Formula: MIN_FREE = MAX(2048, MIN(32768, TOTAL_DISK_MB × 5%))

# Gum only improves the interactive output. Network or archive extraction
# failures must not prevent the plain-text fallback from running.
install_gum >/dev/null 2>&1 || true

# Run pre-flight checks
preflight_checks

echo -e "${CYAN}=== KVS Docker Setup${KVS_INSTALL_VERSION:+ (kvs-install $KVS_INSTALL_VERSION)} ===${NC}"
echo ""

# Detect only resources owned by the final Compose project. The project name
# is not reliable until .env and the site prefix have been configured.
warn_if_existing_project_resources() {
    local project_name="$1"
    local container_ids=""
    local volume_names=""
    local container_count=0
    local volume_count=0

    if [[ ! "$project_name" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        return
    fi

    if container_ids=$(docker ps -aq \
        --filter "label=com.docker.compose.project=${project_name}" \
        2>/dev/null); then
        container_count=$(printf '%s\n' "$container_ids" |
            awk 'NF { count++ } END { print count + 0 }')
    fi
    if volume_names=$(docker volume ls -q \
        --filter "label=com.docker.compose.project=${project_name}" \
        2>/dev/null); then
        volume_count=$(printf '%s\n' "$volume_names" |
            awk 'NF { count++ } END { print count + 0 }')
    fi

    if [ "$container_count" -gt 0 ] || [ "$volume_count" -gt 0 ]; then
        echo -e "${YELLOW}WARNING: Re-running on existing installation (${container_count} container(s), ${volume_count} volume(s))${NC}"
        echo -e "${YELLOW}Persisted data from a previous run may cause issues if it was misconfigured.${NC}"
        echo ""
    fi
}

# Preserve explicit environment overrides before loading .env. Docker Compose
# gives shell variables precedence over .env, so the setup script must do the
# same in headless mode.
KVS_DOMAIN_OVERRIDE="${DOMAIN:-}"
IMPORT_RUN_HOST=${IMPORT_REMOTE_HOST:-}
IMPORT_RUN_PORT=${IMPORT_REMOTE_PORT:-}
IMPORT_RUN_ACCEPT_NEW=${IMPORT_SSH_ACCEPT_NEW-}
IMPORT_RUN_ACCEPT_NEW_SET=${IMPORT_SSH_ACCEPT_NEW+x}
IMPORT_RUN_LEGACY=${IMPORT_SSH_LEGACY_ALGORITHMS-}
IMPORT_RUN_LEGACY_SET=${IMPORT_SSH_LEGACY_ALGORITHMS+x}
KVS_EMAIL_OVERRIDE_SET=false
KVS_EMAIL_OVERRIDE=""
if [[ -v EMAIL ]]; then
    KVS_EMAIL_OVERRIDE_SET=true
    KVS_EMAIL_OVERRIDE="$EMAIL"
fi
declare -A KVS_PORT_OVERRIDES=()
for KVS_PORT_VARIABLE in \
    HTTP_PORT HTTPS_PORT PROJECT_HTTPS_PORT MARIADB_HOST_PORT CACHE_HOST_PORT \
    MANTICORE_MYSQL_HOST_PORT MANTICORE_HTTP_HOST_PORT; do
    if [[ -v "$KVS_PORT_VARIABLE" ]]; then
        KVS_PORT_OVERRIDES["$KVS_PORT_VARIABLE"]="${!KVS_PORT_VARIABLE}"
    fi
done

# Check if .env exists
if [ ! -f .env ]; then
    if [ -f .env.example ]; then
        cp .env.example .env
        echo -e "${GREEN}Created .env from .env.example${NC}"
    else
        echo -e "${RED}ERROR: .env.example not found${NC}"
        exit 1
    fi
fi
chmod 600 .env

# Load environment
unset CLOUDFLARE_ENABLED COMPOSE_PROFILES COMPOSE_FILE COMPOSE_PROJECT_NAME KVS_IMPORT_COMPLETED KVS_IMPORT_PENDING_RETIREMENT MANTICORE_REBUILD_PENDING
unset SITE_PREFIX_LEGACY SITE_PREFIX_RESELECT HTTPS_PORT PROJECT_HTTPS_PORT PROJECT_HTTPS_PORT_PINNED TABLES_PREFIX
unset IMPORT_REMOTE_HOST IMPORT_REMOTE_PORT IMPORT_SSH_ACCEPT_NEW IMPORT_SSH_LEGACY_ALGORITHMS
source .env
IMPORT_SAVED_HOST=${IMPORT_REMOTE_HOST:-}
IMPORT_SAVED_PORT=${IMPORT_REMOTE_PORT:-22}
IMPORT_REMOTE_HOST=${IMPORT_RUN_HOST:-$IMPORT_SAVED_HOST}
if [ "$IMPORT_REMOTE_HOST" = "$IMPORT_SAVED_HOST" ]; then
    IMPORT_REMOTE_PORT=${IMPORT_RUN_PORT:-$IMPORT_SAVED_PORT}
else
    IMPORT_REMOTE_PORT=${IMPORT_RUN_PORT:-22}
fi
IMPORT_SSH_ACCEPT_NEW=${IMPORT_SSH_ACCEPT_NEW:-}
if [ -z "$IMPORT_SAVED_HOST" ] || [ "$IMPORT_REMOTE_HOST:$IMPORT_REMOTE_PORT" != "$IMPORT_SAVED_HOST:$IMPORT_SAVED_PORT" ]; then
    IMPORT_SSH_ACCEPT_NEW=""
    IMPORT_SSH_LEGACY_ALGORITHMS=""
fi
if [ "${IMPORT_RUN_ACCEPT_NEW_SET:-}" = x ]; then IMPORT_SSH_ACCEPT_NEW=$IMPORT_RUN_ACCEPT_NEW; fi
if [ "${IMPORT_RUN_LEGACY_SET:-}" = x ]; then IMPORT_SSH_LEGACY_ALGORITHMS=$IMPORT_RUN_LEGACY; fi
check_mariadb_stop_grace_period || exit 1
check_cloudflare_configuration || exit 1
# Capture the parsed saved domain before explicit overrides change it.
lowercase_domain
PREVIOUS_DOMAIN=$DOMAIN

# Domain validation

validate_site_prefix() {
    local LC_ALL=C
    local prefix="$1"

    [ -n "$prefix" ] && [ "${#prefix}" -le "$MAX_SITE_PREFIX_LENGTH" ] &&
        [[ "$prefix" =~ ^[a-z0-9][a-z0-9_-]*$ ]]
}

# Email validation
validate_email() {
    local email="$1" provider=${2:-${SSL_PROVIDER:-}}
    # The development mailbox is usable with internal TLS only.
    [[ $provider == selfsigned || ${email,,} != *.local ]] || return 1
    valid_contact_address "$email"
}




add_compose_profile() {
    local profile="$1"
    local profiles

    profiles="${COMPOSE_PROFILES:-}"
    case ",${profiles}," in
        *",${profile},"*) ;;
        ",,") profiles="$profile" ;;
        *) profiles="${profiles},${profile}" ;;
    esac
    set_env_value COMPOSE_PROFILES "$profiles" || return 1
    COMPOSE_PROFILES="$profiles"
    export COMPOSE_PROFILES
}

remove_compose_profile() {
    local profile="$1"
    local profiles
    local filtered=""
    local item
    local -a profile_items

    profiles="${COMPOSE_PROFILES:-}"
    IFS=',' read -r -a profile_items <<< "$profiles"
    for item in "${profile_items[@]}"; do
        [ -n "$item" ] || continue
        [ "$item" = "$profile" ] && continue
        if [ -n "$filtered" ]; then
            filtered="${filtered},${item}"
        else
            filtered="$item"
        fi
    done
    set_env_value COMPOSE_PROFILES "$filtered" || return 1
    COMPOSE_PROFILES="$filtered"
    export COMPOSE_PROFILES
}

version_at_least() {
    local current="$1"
    local minimum="$2"

    [ "$(printf '%s\n' "$minimum" "$current" | sort -V | head -n 1)" = "$minimum" ]
}


publish_endpoint_is_listening() {
    local endpoint="$1"
    local protocol="${2:-tcp}"
    local local_address
    local listener_address listeners publish_key listener_key listener_v6only listener_device
    local -a ss_args=(-H -ltn)

    parse_publish_endpoint "$endpoint" || return 2
    if [ "$protocol" = "udp" ]; then
        ss_args=(-H -lun)
    fi

    if ! listeners=$(ss "${ss_args[@]}" "sport = :$PUBLISH_PORT"); then
        echo "ERROR: Could not inspect $endpoint/$protocol with ss." >&2
        return 2
    fi
    publish_key=$(publish_address_key "$PUBLISH_HOST") || return 2
    while read -r _ _ _ local_address _; do
        [ -n "$local_address" ] || continue
        listener_address=${local_address%:*}
        # ss adds "%device" to the address of a socket bound to a device,
        # the wildcards included. Docker binds none, so such a socket is
        # never one the stop releases.
        listener_device=false
        if [[ $listener_address == *%* ]]; then
            listener_device=true
            listener_address=${listener_address%%\%*}
        fi
        # ss prints "*" for an IPv6 wildcard socket that also accepts IPv4
        # and "[::]" only when it knows the socket is IPv6-only; an older ss
        # prints a bare "::" for both, which stays a conflict for IPv4. The
        # distinction needs an iproute2 that prints both forms (from about
        # 4.15); an older ss is handled as before.
        listener_v6only=false
        if [ "$listener_address" = '[::]' ]; then listener_v6only=true; fi
        listener_address=${listener_address#[}
        listener_address=${listener_address%]}

        # During preflight, ignore only this exact socket if Docker publishes it
        # for a container the approved stop or pending retirement will release.
        if [ "$listener_device" = false ]; then
            case "$listener_address" in
                '*') [[ "${3:-}" == *$'\n'"0.0.0.0:$PUBLISH_PORT/$protocol"$'\n'* ||
                        "${3:-}" == *$'\n'"[::]:$PUBLISH_PORT/$protocol"$'\n'* ]] && continue ;;
                *:*) [[ "${3:-}" == *$'\n'"[$listener_address]:$PUBLISH_PORT/$protocol"$'\n'* ]] && continue ;;
                *) [[ "${3:-}" == *$'\n'"$listener_address:$PUBLISH_PORT/$protocol"$'\n'* ]] && continue ;;
            esac
        fi
        if [[ $publish_key = any || $publish_key = *:any || $listener_address = '*' ]]; then
            return 0
        fi
        listener_key=$(publish_address_key "$listener_address") || return 2
        # Docker binds a numeric address in its own family, so a wildcard
        # listener of the other family does not hold it. A wildcard request
        # stays a conflict with every listener (above): which families the
        # daemon binds for it depends on its version and port driver.
        case "$listener_key" in
            "$publish_key") return 0 ;;
            4:any) if [[ $publish_key = 4:* ]]; then return 0; fi ;;
            6:any) if [[ $listener_v6only = false || $publish_key = 6:* ]]; then return 0; fi ;;
        esac
    done <<< "$listeners"

    return 1
}

container_publishes_host_port() {
    local container="$1"
    local container_port="$2"
    local protocol="$3"
    local expected_host_port="$4"
    local mapping
    local mapped_port

    while IFS= read -r mapping; do
        [ -n "$mapping" ] || continue
        mapped_port=${mapping##*:}
        if [ "$mapped_port" = "$expected_host_port" ]; then
            return 0
        fi
    done < <(docker port "$container" "${container_port}/${protocol}" 2>/dev/null || true)
    return 1
}

caddy_publishes_required_multi_site_ports() {
    docker ps --filter "name=^/kvs-caddy$" --format '{{.Names}}' 2>/dev/null |
        grep -Fx kvs-caddy >/dev/null || return 1
    container_publishes_host_port kvs-caddy 80 tcp 80 &&
        container_publishes_host_port kvs-caddy 443 tcp 443 &&
        container_publishes_host_port kvs-caddy 443 udp 443
}


# The ports the stack publishes: the public ones, and the services it
# publishes on the loopback for the tools of the host (each with the
# variable that moves it). A MariaDB, Memcached or Manticore already
# listening on the host, an earlier native install for instance, made
# "docker compose up" fail with "Bind for 127.0.0.1:3306 failed: port is
# already allocated" once the images were built and the site imported.
public_port_conflicts_exist() {
    local service name variable port description socket
    local -a endpoints=("$PUBLIC_HTTP_ENDPOINT/tcp" "$PUBLIC_HTTPS_ENDPOINT/tcp")
    PUBLIC_PORT_CONFLICTS=()

    if [ "$MODE" = multi ]; then endpoints+=("443/udp"); fi
    for service in \
        "MariaDB:MARIADB_HOST_PORT:3306" \
        "the cache:CACHE_HOST_PORT:11211" \
        "Manticore:MANTICORE_MYSQL_HOST_PORT:9306" \
        "Manticore HTTP:MANTICORE_HTTP_HOST_PORT:9308"; do
        name=${service%%:*}
        variable=${service#*:}
        variable=${variable%%:*}
        port=${service##*:}
        case "$variable" in
            MANTICORE_*) [ "${ENABLE_MANTICORE:-false}" = true ] || continue ;;
        esac
        port=${!variable:-$port}
        endpoints+=("127.0.0.1:${port}/tcp (${name}; ${variable}=<port> publishes it elsewhere)")
    done
    for description in "${endpoints[@]}"; do
        socket=${description%% *}
        if publish_endpoint_is_listening "${socket%/*}" "${socket##*/}" "${1:-}"; then
            PUBLIC_PORT_CONFLICTS+=("$description")
        elif [ "$?" -ne 1 ]; then
            return 2
        fi
    done

    [ "${#PUBLIC_PORT_CONFLICTS[@]}" -gt 0 ]
}

# Persist explicit port overrides before later `source .env` calls. This keeps
# setup behavior consistent with Docker Compose environment precedence. Every
# override is checked before any is written, so a refused run leaves .env as
# it was. An empty one stands for the default, as Compose reads ${HTTP_PORT:-80}.
case ${PROJECT_HTTPS_PORT_PINNED:-} in
    ''|true|false) ;;
    *) echo "ERROR: PROJECT_HTTPS_PORT_PINNED must be empty, true or false." >&2; exit 1 ;;
esac
for KVS_PORT_VARIABLE in "${!KVS_PORT_OVERRIDES[@]}"; do
    [ -n "${KVS_PORT_OVERRIDES[$KVS_PORT_VARIABLE]}" ] || continue
    if ! validate_port_override "$KVS_PORT_VARIABLE" "${KVS_PORT_OVERRIDES[$KVS_PORT_VARIABLE]}"; then
        echo -e "${RED}ERROR: ${KVS_PORT_VARIABLE} is not a valid port.${NC}" >&2
        echo "  value: ${KVS_PORT_OVERRIDES[$KVS_PORT_VARIABLE]}" >&2
        echo "  use a number from 1 to 65535 (HTTP_PORT and HTTPS_PORT also accept host:port)." >&2
        exit 1
    fi
done
# Old environments have no pin marker. A saved URL port equal to the old
# binding followed it; a different value belonged to a proxy.
if [[ -v KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT] ]]; then
    if [ -n "${KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT]}" ]; then
        KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT_PINNED]=true
    else
        KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT_PINNED]=false
    fi
elif [[ -v KVS_PORT_OVERRIDES[HTTPS_PORT] && ${PROJECT_HTTPS_PORT_PINNED:-} != true ]]; then
    if [ "${PROJECT_HTTPS_PORT_PINNED:-}" = false ] || {
        validate_port_override PROJECT_HTTPS_PORT "${PROJECT_HTTPS_PORT:-}" &&
        parse_publish_endpoint "${HTTPS_PORT:-443}" && (( 10#$PROJECT_HTTPS_PORT == PUBLISH_PORT ))
    }; then
        parse_publish_endpoint "${KVS_PORT_OVERRIDES[HTTPS_PORT]:-443}" || exit 1
        KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT]=$PUBLISH_PORT
        KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT_PINNED]=false
    elif validate_port_override PROJECT_HTTPS_PORT "${PROJECT_HTTPS_PORT:-}"; then
        KVS_PORT_OVERRIDES[PROJECT_HTTPS_PORT_PINNED]=true
    fi
fi
port_settings=()
for KVS_PORT_VARIABLE in "${!KVS_PORT_OVERRIDES[@]}"; do
    printf -v "$KVS_PORT_VARIABLE" '%s' "${KVS_PORT_OVERRIDES[$KVS_PORT_VARIABLE]}"
    export "${KVS_PORT_VARIABLE?}"
    port_settings+=("$KVS_PORT_VARIABLE" "${!KVS_PORT_VARIABLE}")
done
if (( ${#port_settings[@]} )); then
    set_env_value "${port_settings[@]}" || exit 1
fi

# The loopback ports saved in .env: Compose also takes 0 and a range there,
# which the port checks further down cannot follow.
for KVS_PORT_VARIABLE in MARIADB_HOST_PORT CACHE_HOST_PORT MANTICORE_MYSQL_HOST_PORT MANTICORE_HTTP_HOST_PORT; do
    [ -n "${!KVS_PORT_VARIABLE:-}" ] || continue
    if ! validate_port_override "$KVS_PORT_VARIABLE" "${!KVS_PORT_VARIABLE}"; then
        echo -e "${RED}ERROR: ${KVS_PORT_VARIABLE} is not a valid port.${NC}" >&2
        echo "  value: ${!KVS_PORT_VARIABLE} (in .env)" >&2
        echo "  use a number from 1 to 65535." >&2
        exit 1
    fi
done

if [ -n "$KVS_DOMAIN_OVERRIDE" ]; then
    DOMAIN="$KVS_DOMAIN_OVERRIDE"
fi

# DNS names are case-insensitive. Keep a single canonical form so the setup
# and the multi-site manager generate identical paths, aliases, and routes.
lowercase_domain

if [ "$KVS_EMAIL_OVERRIDE_SET" = true ]; then
    EMAIL="$KVS_EMAIL_OVERRIDE"
fi

# --dev: a development address where none was given or saved: no EMAIL, no
# legacy KVS_EMAIL (which the ACME check below falls back to), and nothing in
# .env but an empty value or the .env.example placeholder ACME providers
# refuse. It is kept as an override so the later reads of .env do not bring
# the placeholder back.
if [ "$DEV_MODE" = true ] && [ -z "${KVS_EMAIL:-}" ] &&
    { [ -z "${EMAIL:-}" ] || [ "$EMAIL" = "admin@example.com" ]; }; then
    EMAIL="dev@localhost.local"
    KVS_EMAIL_OVERRIDE_SET=true
    KVS_EMAIL_OVERRIDE="$EMAIL"
fi

# Prompt for domain
if [ "$DOMAIN" = "example.com" ]; then
    if [ "${HEADLESS:-}" = "y" ]; then
        echo -e "${RED}ERROR: Set DOMAIN to a real domain in headless mode${NC}"
        if [ "$DEV_MODE" = true ]; then
            echo "  --dev keeps the domain saved in .env; a first run needs one:"
            echo "    DOMAIN=mysite.test ./setup.sh --dev"
        fi
        exit 1
    fi

    while true; do
        echo -n "Enter your domain (e.g., mysite.com): "
        prompt_read DOMAIN
        lowercase_domain
        if validate_domain "$DOMAIN"; then
            break
        else
            echo -e "${RED}Invalid domain format. Please try again.${NC}"
        fi
    done
elif ! validate_domain "$DOMAIN"; then
    echo -e "${RED}ERROR: Invalid domain format: $DOMAIN. Set DOMAIN in .env to the ASCII hostname (punycode for an international domain).${NC}"
    exit 1
fi

# site-manager.sh refuses to add a site on the domain of the primary one. The
# reverse stops here, before any file is copied and before .env records the
# domain: both would share /var/www/<domain>, each with a database of its own.
if [ -d "multi-site/sites/$DOMAIN" ]; then
    echo -e "${RED}ERROR: $DOMAIN is a site added with multi-site/site-manager.sh, in $PWD/multi-site/sites/$DOMAIN${NC}" >&2
    echo "The primary site needs another domain, or remove that site first: ./multi-site/site-manager.sh remove $DOMAIN" >&2
    exit 1
fi

# A pass of the site files alone ends here, before anything below writes
# the domain to .env, picks images, stops containers or deletes a volume.
if [ "$IMPORT_FILES_ONLY" = yes ]; then
    import_files_only
    exit 0
fi

retirement_load initial || exit 1
retirement_mask_completion
require_single_kvs_archive || exit 1
export DOMAIN EMAIL

IMPORT_DATABASE_FORMAT=$IMPORT_DATABASE_FORMAT_REQUEST
select_import_source
import_check_leftover_dump
# The KVS version of the site is known from here (the site in place, the
# archive, or the site of an import): one this stack cannot build PHP for
# stops before anything is stopped, built or deleted.
refuse_unbuildable_kvs_php || exit 1

# The compose files and the .env must parse before anything of a running
# stack is stopped or deleted. Compose reads them anew for each command, and
# the stop of the containers falls back to docker stop by project label when
# a down cannot read them: a Compose too old for these files, or a broken
# docker-compose.override.yml, would stop the site and then fail to build or
# start it again. Without an argument the refusal says that nothing was
# stopped; a check that runs once this run may have removed a container
# passes what is true there instead.
require_compose_config() {
    local output compose_version

    if output=$(docker compose config --quiet 2>&1); then
        return 0
    fi
    compose_version=$(docker compose version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | head -n 1)
    echo -e "${RED}ERROR: Docker Compose ${compose_version:-of an unknown version} cannot read the compose files of this installation:${NC}"
    printf '%s\n' "$output" | sed 's/^/  /'
    echo "${1:-Nothing was stopped: the running containers keep serving.}"
    echo "Fix what the error names, or upgrade Docker Compose, then run setup.sh again."
    return 1
}

# The compose files of a mode, in the order set_compose_file records them
# in COMPOSE_FILE. kvsctl pins the images of the installed release in
# docker-compose.release.yml and records that file in COMPOSE_FILE, so the
# list keeps it while COMPOSE_FILE names it: without it Compose rebuilds
# every service from the Dockerfiles while kvsctl still reports the release
# as installed. In multi mode docker-compose.multi.yml stays last so nothing
# can publish Nginx on Caddy's ports again. The override and the release
# pins count only while their file exists, so one deleted by hand since the
# last run drops out of the list instead of failing every Compose command.
compose_files_for() {
    local mode="$1"
    local compose_files="docker-compose.yml"
    local current

    if [ -f docker-compose.override.yml ]; then
        compose_files="${compose_files}:docker-compose.override.yml"
    fi
    if [ -f docker-compose.release.yml ]; then
        current="${COMPOSE_FILE:-}"
        case ":${current}:" in
            *":docker-compose.release.yml:"*) compose_files="${compose_files}:docker-compose.release.yml" ;;
        esac
    fi
    if [ "$mode" = "multi" ]; then
        compose_files="${compose_files}:docker-compose.multi.yml"
    fi
    printf '%s\n' "$compose_files"
}

# An import under a new domain gets its own stack:
# Save its earlier resource identities before selecting the new prefix. The
# containers keep running until the mode and resulting Compose files are valid.
retirement_prepare_identity || exit 1

# Site prefix for container naming (multi-site support)
select_site_prefix() {
    local generated_prefix
    echo ""
    echo -e "${CYAN}Container Prefix (for multi-site support)${NC}"

    # Generate default from domain (remove TLD)
    # e.g., example.com -> example, shop.example.org -> shop-example
    DEFAULT_PREFIX="${DOMAIN%.*}"
    # Sanitize: lowercase, replace dots/underscores with hyphens
    DEFAULT_PREFIX=$(echo "$DEFAULT_PREFIX" | tr '[:upper:]' '[:lower:]' | tr '._' '-')
    generated_prefix="kvs-${DEFAULT_PREFIX}"

    echo "Container names will be: {prefix}-php, {prefix}-mariadb, etc."
    echo "  Default: ${generated_prefix} (e.g., ${generated_prefix}-php)"

    # Skip prompt if already set; headless mode takes the default
    if [[ -z "$PREFIX_CHOICE" && "$HEADLESS" == "y" ]]; then
        PREFIX_CHOICE=1
    elif [[ -z "$PREFIX_CHOICE" ]]; then
        echo ""
        echo "Options:"
        echo "  1) Use default: kvs-${DEFAULT_PREFIX}"
        echo "  2) Use legacy: kvs (single-site, containers: kvs-php, kvs-mariadb)"
        echo "  3) Custom prefix"
        echo -n "Select [1-3] (default: 1): "
        prompt_read PREFIX_CHOICE
    fi

    case $PREFIX_CHOICE in
        2)
            SITE_PREFIX="kvs"
            echo -e "${GREEN}Using legacy prefix: kvs${NC}"
            ;;
        3)
            while true; do
                echo -n "Enter custom prefix (e.g., kvs-mysite): "
                prompt_read SITE_PREFIX
                # Validate: lowercase, alphanumeric and hyphens only
                if validate_site_prefix "$SITE_PREFIX"; then
                    break
                else
                    echo -e "${RED}Invalid prefix. Use up to ${MAX_SITE_PREFIX_LENGTH} lowercase letters, numbers, hyphens, or underscores.${NC}"
                fi
            done
            echo -e "${GREEN}Using custom prefix: ${SITE_PREFIX}${NC}"
            ;;
        *)
            SITE_PREFIX="$generated_prefix"
            echo -e "${GREEN}Using prefix: ${SITE_PREFIX}${NC}"
            ;;
    esac

    set_env_value SITE_PREFIX "$SITE_PREFIX" || exit 1
    # Set COMPOSE_PROJECT_NAME to match SITE_PREFIX for consistent volume naming
    set_env_value COMPOSE_PROJECT_NAME "$SITE_PREFIX" || exit 1
    # A kvs chosen here is the legacy prefix, not the placeholder: record it
    # now, before the MariaDB passwords exist, so a later run keeps it.
    if [ "$SITE_PREFIX" = kvs ]; then
        set_env_value SITE_PREFIX_LEGACY yes || exit 1
    else
        remove_env_value SITE_PREFIX_LEGACY || exit 1
    fi
    remove_env_value SITE_PREFIX_RESELECT || exit 1
}

# Only ask about prefix if using default
source .env
if [ "$KVS_EMAIL_OVERRIDE_SET" = true ]; then
    EMAIL="$KVS_EMAIL_OVERRIDE"
fi
if [ "$SITE_PREFIX" = "kvs" ]; then
    if site_prefix_is_saved; then
        echo ""
        echo -e "${GREEN}Keeping the saved legacy prefix: kvs${NC}"
        if [ -n "${PREFIX_CHOICE:-}" ] && [ "$PREFIX_CHOICE" != 2 ]; then
            echo -e "${YELLOW}PREFIX_CHOICE=${PREFIX_CHOICE} is ignored: the prefix of an installed site is not changed.${NC}"
        fi
        [ "${SITE_PREFIX_LEGACY:-}" = yes ] || set_env_value SITE_PREFIX_LEGACY yes || exit 1
    else
        select_site_prefix
    fi
fi

if ! validate_site_prefix "$SITE_PREFIX"; then
    echo -e "${RED}ERROR: Invalid site prefix in .env: $SITE_PREFIX. Restore SITE_PREFIX to the existing Compose project name using ASCII lowercase letters, digits, hyphens or underscores.${NC}"
    exit 1
fi

# Ensure COMPOSE_PROJECT_NAME matches SITE_PREFIX (for existing .env files)
if [ "$COMPOSE_PROJECT_NAME" != "$SITE_PREFIX" ] 2>/dev/null; then
    # The database volume is named after the project: a prefix edited by hand
    # on an installed site would start it on a new, empty one.
    if [ -n "${COMPOSE_PROJECT_NAME:-}" ] && site_prefix_is_saved &&
        docker volume inspect "${COMPOSE_PROJECT_NAME}_mariadb-data" >/dev/null 2>&1; then
        echo -e "${RED}ERROR: SITE_PREFIX=${SITE_PREFIX} does not match COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME} in .env, and the database of the site is in the volume ${COMPOSE_PROJECT_NAME}_mariadb-data.${NC}" >&2
        echo "Set SITE_PREFIX=${COMPOSE_PROJECT_NAME} to keep the site, or COMPOSE_PROJECT_NAME=${SITE_PREFIX} to start a new stack with an empty database." >&2
        exit 1
    fi
    set_env_value COMPOSE_PROJECT_NAME "$SITE_PREFIX" || exit 1
fi
COMPOSE_PROJECT_NAME="$SITE_PREFIX"
export COMPOSE_PROJECT_NAME

if [ "${IMPORT_SOURCE:-}" = remote ]; then
    # The placeholder in .env may name a different database volume.
    # shellcheck disable=SC2034  # Read by the space checks in lib/import.sh.
    IMPORT_VOLUME_PROJECT=$COMPOSE_PROJECT_NAME
    import_remote_free_space_check "$IMPORT_REMOTE_REPORT" "/var/www/$DOMAIN" "$IMPORT_REMOTE_SPACE_SOURCE" || exit 1
fi

warn_if_existing_project_resources "$COMPOSE_PROJECT_NAME"

# SSL provider selection FIRST (before email)
echo ""
echo -e "${CYAN}SSL Certificate Provider${NC}"
# Skip prompt if already set (headless mode)
if [[ -z "$SSL_CHOICE" ]]; then
    if [[ "$HEADLESS" == "y" ]]; then
        # No explicit choice: keep the provider already in .env, so a headless
        # re-run does not switch it (and reissue a certificate with --force).
        case "${SSL_PROVIDER:-letsencrypt}" in
            zerossl) SSL_CHOICE=2 ;;
            selfsigned) SSL_CHOICE=3 ;;
            letsencrypt) SSL_CHOICE=1 ;;
            *)
                echo -e "${RED}ERROR: SSL_PROVIDER=${SSL_PROVIDER} in .env is not letsencrypt, zerossl or selfsigned${NC}" >&2
                exit 1
                ;;
        esac
    else
        echo "  1) Let's Encrypt (recommended, default)"
        echo "  2) ZeroSSL"
        echo "  3) Self-signed (dev/testing or behind reverse proxy)"
        echo -n "Select SSL provider [1-3] (default: 1): "
        prompt_read SSL_CHOICE
    fi
fi

case $SSL_CHOICE in
    2)
        # Known already, unless the mode question below chooses multi-site.
        # --dev settles the provider itself, once the images are built.
        if [[ "${MODE_CHOICE:-${MODE:-}}" =~ ^(2|multi)$ ]] && [ "${DEV_SSL_INTELLIGENT:-false}" != true ]; then
            echo -e "${RED}ERROR: Multi-site mode does not support selecting ZeroSSL explicitly${NC}"
            echo "Use Let's Encrypt, or self-signed certificates for local testing."
            exit 1
        fi
        SSL_PROVIDER="zerossl"
        set_env_value SSL_PROVIDER "zerossl" || exit 1
        echo -e "${GREEN}Selected ZeroSSL${NC}"
        ;;
    3)
        SSL_PROVIDER="selfsigned"
        set_env_value SSL_PROVIDER "selfsigned" || exit 1
        echo -e "${YELLOW}Selected self-signed certificate${NC}"
        echo -e "${YELLOW}  → Use for: local development, or with a reverse proxy (Cloudflare, HAProxy, nginx, etc.)${NC}"
        echo -e "${YELLOW}  → Direct NGINX certificates are trusted automatically by PHP and cron${NC}"
        ;;
    *)
        SSL_PROVIDER="letsencrypt"
        set_env_value SSL_PROVIDER "letsencrypt" || exit 1
        echo -e "${GREEN}Selected Let's Encrypt${NC}"
        ;;
esac

# Email is optional for self-signed certificates. ACME providers require a
# valid address after all environment and legacy overrides have been applied.
if [ "$SSL_PROVIDER" = "selfsigned" ]; then
    if [ -n "${EMAIL:-}" ] && ! validate_email "$EMAIL"; then
        echo -e "${RED}ERROR: Invalid email format: $EMAIL${NC}"
        exit 1
    fi
    set_env_value EMAIL "${EMAIL:-}"
else
    # The .env.example placeholder is well-formed but ACME providers reject
    # it, so treat it as unset.
    if [ "${EMAIL:-}" = "admin@example.com" ]; then
        EMAIL=""
    fi
    if [ -z "${EMAIL:-}" ] && [[ -n "${KVS_EMAIL:-}" ]]; then
        EMAIL="$KVS_EMAIL"
    fi

    # --dev probes the installed certificate later and validates EMAIL again
    # if that probe selects a public provider.
    email_provider=$SSL_PROVIDER
    [ "${DEV_SSL_INTELLIGENT:-false}" != true ] || email_provider=selfsigned
    if ! validate_email "${EMAIL:-}" "$email_provider"; then
        if [ "${HEADLESS:-}" = "y" ]; then
            if [ -z "${EMAIL:-}" ]; then
                echo -e "${RED}ERROR: Set EMAIL to a valid address in headless mode${NC}"
            else
                echo -e "${RED}ERROR: EMAIL is not a usable contact address for ${SSL_PROVIDER} certificates: $EMAIL${NC}"
            fi
            exit 1
        fi

        while true; do
            echo -n "Enter your email (required for $SSL_PROVIDER): "
            prompt_read EMAIL
            if validate_email "$EMAIL" "$email_provider"; then
                break
            fi
            echo -e "${RED}This address is not usable for ${SSL_PROVIDER} certificates. Please try again.${NC}"
        done
    fi
    set_env_value EMAIL "$EMAIL"
fi
export EMAIL

# A DB_CHOICE names a series of MARIADB_LTS_VERSIONS by its place in the
# list, from 1. Three digits at most: bash arithmetic wraps a longer number
# without a word (18446744073709551617 reads as 1).
mariadb_choice_is_valid() {
    [[ "$1" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le "${#MARIADB_LTS_VERSIONS[@]}" ]
}

# Read the flat release objects returned by the lifecycle API. Consume each
# field as a token so whitespace or field names inside strings stay literal.
mariadb_series_statuses() {
    local data=$1 ws='[[:space:]]*' string='"([^"\\]|\\.)*"' member
    local key value separator series field day today status
    local -A row=() statuses=()
    local start="^$ws\\[$ws\\{" next="^$ws,$ws\\{" end="^$ws\\]$ws$"
    [[ $data =~ $start ]] || return 0
    data=${data:${#BASH_REMATCH[0]}}
    member="^$ws\"([^\"\\\\]*)\"$ws:$ws($string|true|false|null|-?[0-9]+([.][0-9]+)?)$ws([,}])"
    today=$(date +%F) || return 0
    while [[ $data =~ $member ]]; do
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]} separator=${BASH_REMATCH[5]}
        data=${data:${#BASH_REMATCH[0]}}
        case $key in cycle|eol|support) row[$key]=$value ;; esac
        [ "$separator" = '}' ] || continue

        for series in "${MARIADB_LTS_VERSIONS[@]}"; do
            [ "${row[cycle]:-}" = "\"$series\"" ] || continue
            if [[ ${statuses[$series]+present} ]]; then statuses[$series]=''; continue; fi
            statuses[$series]=''
            status=active
            for field in support eol; do
                value=${row[$field]:-}
                if [ "$field" = support ] && [ -z "$value" ]; then continue; fi
                case $value in
                    false) continue ;;
                    true) ;;
                    *)
                        [[ $value =~ ^\"([0-9]{4}-[0-9]{2}-[0-9]{2})\"$ ]] || continue 2
                        day=${BASH_REMATCH[1]}
                        [ "$(date -d "$day" +%F 2>/dev/null)" = "$day" ] || continue 2
                        [[ $day < $today ]] || continue
                        ;;
                esac
                if [ "$field" = eol ]; then status=eol; else status=security; fi
            done
            statuses[$series]=$status
        done
        if [[ $data =~ $end ]]; then
            for series in "${!statuses[@]}"; do
                [ -z "${statuses[$series]}" ] || echo "$series ${statuses[$series]}"
            done
            return 0
        fi
        [[ $data =~ $next ]] || return 0
        data=${data:${#BASH_REMATCH[0]}}
        row=()
    done
    return 0
}

# MariaDB version selection with endoflife.date API
select_mariadb_version() {
    # The series offered are MARIADB_LTS_VERSIONS: endoflife.date only adds
    # their support status, so DB_CHOICE applies whether it answers or not.
    local given=${DB_CHOICE:+yes} count=${#MARIADB_LTS_VERSIONS[@]}

    echo ""
    echo -e "${CYAN}Fetching MariaDB LTS versions from endoflife.date...${NC}"

    # Fetch data from API. A lookup that times out must not end the setup
    # (set -e would exit on the failed assignment): the list is shown
    # without the support status.
    local response MARIADB_DATA=''
    response=$(curl -fsS --connect-timeout 5 --write-out '\n%{http_code}' "https://endoflife.date/api/mariadb.json" 2>/dev/null) || response=''
    if [[ $response = *$'\n'2[0-9][0-9] ]]; then MARIADB_DATA=${response%$'\n'*}; fi

    if [ -z "$MARIADB_DATA" ]; then
        echo -e "${YELLOW}Could not fetch version data; the support status of each series is not shown.${NC}"
    fi

    echo ""
    echo "Available MariaDB LTS versions:"
    echo ""

    local -A statuses=()
    local version status
    while read -r version status; do
        statuses[$version]=$status
    done < <(mariadb_series_statuses "$MARIADB_DATA")

    i=1
    declare -a VERSIONS
    for version in "${MARIADB_LTS_VERSIONS[@]}"; do
        case ${statuses[$version]:-} in
            eol) STATUS=" ${RED}[EOL]${NC}" ;;
            security) STATUS=" ${YELLOW}[Security Only]${NC}" ;;
            active) STATUS=" ${GREEN}[Active]${NC}" ;;
            *) STATUS="" ;;
        esac

        echo -e "  $i) MariaDB ${version}${STATUS}"
        VERSIONS+=("$version")
        i=$((i + 1))
    done

    # A DB_CHOICE given in the environment (always set in headless mode) is
    # used as it is, and stops the setup when it names no offered series. An
    # answer typed at the prompt is asked again.
    while :; do
        if [ -z "$given" ]; then
            echo ""
            echo -n "Select MariaDB version [1-${count}] (default: 1): "
            prompt_read DB_CHOICE
            DB_CHOICE=${DB_CHOICE:-1}
        fi
        mariadb_choice_is_valid "$DB_CHOICE" && break
        if [ -n "$given" ]; then
            echo -e "${RED}ERROR: DB_CHOICE=${DB_CHOICE} is not a choice from 1 to ${count}${NC}" >&2
            return 1
        fi
        echo -e "${RED}${DB_CHOICE} is not a choice from 1 to ${count}${NC}"
    done

    SELECTED_VERSION="${VERSIONS[$((10#$DB_CHOICE - 1))]}"
    set_env_value MARIADB_VERSION "$SELECTED_VERSION" || return $?
    echo -e "${GREEN}Selected MariaDB $SELECTED_VERSION${NC}"
}

# Auto-detect IonCube encoding in KVS archive
detect_ioncube() {
    local site="${1:-/var/www/${DOMAIN:-}}"

    echo ""
    echo -e "${CYAN}Detecting IonCube encoding...${NC}"

    # An imported site is what runs: its own files decide, the archive
    # only when they could not say.
    case "${IMPORT_SITE_IONCUBE:-}" in
        yes)
            echo -e "${GREEN}✓ IonCube encoded files detected in the imported site${NC}"
            set_env_value IONCUBE "YES" || return $?
            IONCUBE=YES
            return
            ;;
        no)
            echo -e "${GREEN}✓ Plain PHP files detected in the imported site (no IonCube)${NC}"
            set_env_value IONCUBE "NO" || return $?
            IONCUBE=NO
            return
            ;;
    esac

    # A site in place (imported without the archive, or installed from
    # one since removed) is what runs: its own files decide before the
    # archive.
    if [ -f "$site/admin/include/functions_base.php" ] && declare -F import_site_ioncube > /dev/null; then
        case "$(import_site_ioncube "$site")" in
            yes)
                echo -e "${GREEN}✓ IonCube encoded files detected in the site under $site${NC}"
                set_env_value IONCUBE "YES" || return $?
                IONCUBE=YES
                return
                ;;
            no)
                echo -e "${GREEN}✓ Plain PHP files detected in the site under $site (no IonCube)${NC}"
                set_env_value IONCUBE "NO" || return $?
                IONCUBE=NO
                return
                ;;
        esac
    fi

    # Find KVS archive
    local KVS_FILE
    KVS_FILE=$(setup_kvs_archive) || return 1
    if [ -z "$KVS_FILE" ]; then
        echo -e "${YELLOW}KVS archive not found. Keeping IONCUBE=${IONCUBE:-YES}${NC}"
        return
    fi

    # Create temp directory for extraction, private to this run (a name
    # made from the PID could be created beforehand by another user)
    local TEMP_DIR
    local detected_ioncube=""
    TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/kvs-detect.XXXXXX") || return $?

    # Extract a key PHP file for inspection (functions_base.php loads early)
    if unzip -q -j "$KVS_FILE" "admin/include/functions_base.php" -d "$TEMP_DIR" 2>/dev/null; then
        local TEST_FILE="$TEMP_DIR/functions_base.php"

        # Check for IonCube signatures (100% reliable)
        # 1. extension_loaded('ionCube Loader') - present in ALL IonCube files
        # 2. _il_exec - IonCube Loader execution function
        # 3. <?php //[hex] - IonCube file header pattern
        if grep -q "extension_loaded('ionCube Loader')" "$TEST_FILE" 2>/dev/null || \
           grep -q "_il_exec" "$TEST_FILE" 2>/dev/null || \
           head -n 1 "$TEST_FILE" | grep -E '^\s*<\?php\s+//[0-9a-f]{5,6}' >/dev/null; then
            echo -e "${GREEN}✓ IonCube encoded files detected${NC}"
            detected_ioncube=YES
        else
            echo -e "${GREEN}✓ Plain PHP files detected (no IonCube)${NC}"
            detected_ioncube=NO
        fi
    else
        # Fallback: try admin/index.php
        if unzip -q -j "$KVS_FILE" "admin/index.php" -d "$TEMP_DIR" 2>/dev/null; then
            local TEST_FILE="$TEMP_DIR/index.php"

            if grep -q "extension_loaded('ionCube Loader')" "$TEST_FILE" 2>/dev/null || \
               grep -q "_il_exec" "$TEST_FILE" 2>/dev/null || \
               head -n 1 "$TEST_FILE" | grep -E '^\s*<\?php\s+//[0-9a-f]{5,6}' >/dev/null; then
                echo -e "${GREEN}✓ IonCube encoded files detected${NC}"
                detected_ioncube=YES
            else
                echo -e "${GREEN}✓ Plain PHP files detected (no IonCube)${NC}"
                detected_ioncube=NO
            fi
        else
            echo -e "${YELLOW}Could not extract PHP files for inspection. Keeping the existing IonCube configuration.${NC}"
        fi
    fi

    local detection_write_status=0
    if [ -n "$detected_ioncube" ]; then
        set_env_value IONCUBE "$detected_ioncube" || detection_write_status=$?
    fi

    # Remove extracted files even when the detected setting could not be saved.
    rm -rf "$TEMP_DIR" || return $?
    [ "$detection_write_status" -eq 0 ] || return "$detection_write_status"

    # Reload .env to get detected value
    source .env
}

# Apply the PHP version to build the PHP-FPM and cron images with.
#
# Use the recommended runtime for encoded archives. IonCube encoding can
# support several PHP versions; an explicit override is honored with a
# compatibility warning. Unencoded archives also offer a version prompt.
# On a re-run, the series the site in place runs (saved_php_version) is kept
# unless KVS_PHP_VERSION or the prompt names another one: as the default of
# an unencoded site, and for an encoded one while the documented series is
# not newer. A newer documented series wins for encoded files, whose
# encoding an older PHP may not run (Issue #33).
select_php_version() {
    local marker
    local kvs_version
    local documented
    local requested
    local choice
    local saved
    local default

    # KVS_PHP_VERSION is the operator override. It carries the KVS_ prefix
    # every environment input uses, which also keeps `source .env` from
    # overwriting it with the stored PHP_VERSION.
    requested="${KVS_PHP_VERSION:-}"

    echo ""
    echo -e "${CYAN}Checking KVS version for PHP compatibility...${NC}"

    if marker=$(kvs_documented_php_version); then
        IFS=$'\t' read -r kvs_version documented _ <<< "$marker"
        echo "Detected KVS version: $kvs_version"
    else
        kvs_version=""
        documented="8.1"
        echo -e "${YELLOW}Could not read the KVS version. Using PHP $documented${NC}"
    fi

    # An unsupported KVS_PHP_VERSION, or a KVS that needs PHP 7.4 without
    # one, stops here; past this point the documented version is one this
    # stack builds, or KVS_PHP_VERSION or the saved series names one.
    refuse_unbuildable_kvs_php || exit 1
    saved=$(saved_php_version) || saved=""

    if [ "${IONCUBE:-YES}" = "YES" ]; then
        if [ -n "$requested" ] &&
            [ "$requested" != "$documented" ]; then
            echo -e "${YELLOW}WARNING: the archive is IonCube encoded.${NC}"
            echo -e "${YELLOW}PHP $documented is recommended. PHP $requested must be compatible${NC}"
            echo -e "${YELLOW}with the archive's encoding and its ionCube Loader.${NC}"
            echo -e "${YELLOW}Proceeding because KVS_PHP_VERSION was set explicitly.${NC}"
            set_env_value PHP_VERSION "$requested"
            PHP_VERSION=$requested
            echo "Set PHP version to $requested"
            return
        fi

        if [ -z "$requested" ] && [ -n "$saved" ] && [ "$saved" != "$documented" ]; then
            if version_at_least "$saved" "$documented"; then
                echo -e "${YELLOW}The site runs PHP $saved (PHP_VERSION in .env), which stays.${NC}"
                echo -e "${YELLOW}PHP $documented is recommended for KVS ${kvs_version:-this release}. PHP $saved must be compatible${NC}"
                echo -e "${YELLOW}with the encoding of its files and their ionCube Loader. KVS_PHP_VERSION=$documented selects it.${NC}"
                set_env_value PHP_VERSION "$saved"
                PHP_VERSION=$saved
                echo "Kept PHP version $saved"
                return
            fi
            echo "The site ran PHP $saved: KVS ${kvs_version:-this release} needs PHP $documented for its encoded files."
        fi

        echo "KVS ${kvs_version:-archive}: selecting recommended PHP $documented"
        set_env_value PHP_VERSION "$documented"
        PHP_VERSION=$documented
        echo -e "${GREEN}Set PHP $documented${NC}"
        return
    fi

    # Unencoded archive: no encoder constraint on the operator's choice.
    echo ""
    echo -e "${CYAN}PHP Version${NC}"
    echo "The archive is not IonCube encoded, so you can choose another supported PHP release."
    default=$documented
    if [ -n "$saved" ]; then
        default=$saved
        echo "KVS ${kvs_version:-archive} documents PHP $documented. The site runs PHP $saved (PHP_VERSION in .env), the default."
    else
        echo "The default for KVS ${kvs_version:-archive} is PHP $documented."
    fi

    choice="$requested"
    if [ -z "$choice" ] && [ "${HEADLESS:-}" != "y" ]; then
        echo -n "PHP version to build [$SUPPORTED_PHP_VERSIONS] (default: $default): "
        prompt_read choice
    fi
    choice=${choice:-$default}

    if ! php_version_is_supported "$choice"; then
        echo -e "${RED}ERROR: Unsupported PHP version: $choice${NC}"
        echo "Supported versions: $SUPPORTED_PHP_VERSIONS"
        exit 1
    fi

    set_env_value PHP_VERSION "$choice"
    PHP_VERSION=$choice
    echo -e "${GREEN}Set PHP $choice${NC}"
}

# The build bases of the chosen PHP series, pinned by digest in images.lock,
# so the images setup.sh builds are the bytes the release CI builds from.
set_php_bases() {
    local series fpm cli resolver
    resolver="$SETUP_SCRIPT_DIR/bin/resolve-bases.sh"
    series=${PHP_VERSION:-}
    if ! fpm=$("$resolver" --get php-fpm "$series") ||
        ! cli=$("$resolver" --get php-cli "$series"); then
        echo -e "${RED}ERROR: PHP $series has no pinned base in docker/images.lock${NC}"
        exit 1
    fi
    set_env_value PHP_FPM_BASE "$fpm" || exit 1
    set_env_value PHP_CLI_BASE "$cli" || exit 1
}

# On an installation kvsctl manages, the PHP series is kvsctl's to change,
# like the MariaDB series: kvsctl upgrade installs the PHP-FPM and cron
# images of the series PHP_VERSION names, and takes the previous ones back
# when they do not come up. So the PHP_VERSION the installation had before
# select_php_version stays. An adopted stack still builds those images here
# until its first kvsctl upgrade, and building the series picked above
# would move it outside kvsctl. Said here and again at the end.
kvsctl_note_php_change() {
    local before="$1"
    local after

    kvsctl_manages_stack || return 0
    after=${PHP_VERSION:-}
    if [ -z "$before" ] || [ "$after" = "$before" ]; then
        return 0
    fi
    if ! set_env_value PHP_VERSION "$before"; then
        echo -e "${RED}ERROR: could not write PHP_VERSION=${before} back to .env${NC}" >&2
        return 1
    fi
    PHP_VERSION=$before
    KVSCTL_PHP_CHANGE="kvsctl manages this installation, so PHP stays on ${before} instead of the ${after} selected above. To move the site to PHP ${after}, set PHP_VERSION=${after} in .env and run 'kvsctl upgrade', which installs the images of that series."
    echo -e "${YELLOW}${KVSCTL_PHP_CHANGE}${NC}"
}

# IonCube selection
select_ioncube() {
    echo ""
    echo -e "${CYAN}IonCube Loader${NC}"
    echo "KVS requires IonCube for encoded files."
    # Skip prompt if already set (headless mode)
    if [[ -z "$IONCUBE_CHOICE" ]]; then
        echo "  1) Yes - Run the IonCube loader (required for KVS) (default)"
        echo "  2) No - Disable it (only if you have unencoded KVS)"
        echo -n "Run the IonCube loader? [1-2] (default: 1): "
        prompt_read IONCUBE_CHOICE
    fi

    case $IONCUBE_CHOICE in
        2)
            set_env_value IONCUBE "NO" || return $?
            echo -e "${YELLOW}IonCube disabled${NC}"
            ;;
        *)
            set_env_value IONCUBE "YES" || return $?
            echo -e "${GREEN}IonCube enabled${NC}"
            ;;
    esac
}

# On an installation kvsctl manages, MariaDB stays on the series it runs.
# The data files of a newer series cannot be opened by an older one, so a
# series change is a step of its own, kvsctl upgrade --mariadb-series, which
# backs up the database first: that backup is the way back. The release
# override runs the image kvsctl writes to KVS_MARIADB_IMAGE, whose tag names
# that series, and MARIADB_VERSION is made to name it too: once kvsctl has
# moved the series forward, the check of the data volume further down would
# otherwise take the newer volume for a downgrade and offer to delete it.
# Without such an image, MARIADB_VERSION is left as it is.
kvsctl_keep_mariadb_series() {
    local tag_series=':([0-9]+\.[0-9]+)(\.[0-9]+)*(@|$)' running="" recorded=""

    if [[ "${KVS_MARIADB_IMAGE:-}" =~ $tag_series ]]; then
        running=${BASH_REMATCH[1]}
    fi
    if [[ "${MARIADB_VERSION:-}" =~ ^([0-9]+\.[0-9]+) ]]; then
        recorded=${BASH_REMATCH[1]}
    fi
    echo ""
    echo -e "${CYAN}MariaDB${NC}"
    if [ -n "$running" ] && [ "$running" != "$recorded" ]; then
        if ! set_env_value MARIADB_VERSION "$running"; then
            echo -e "${RED}ERROR: could not write MARIADB_VERSION=${running} to .env${NC}" >&2
            return 1
        fi
        echo "MARIADB_VERSION read ${MARIADB_VERSION:-nothing}; it now reads ${running}, the series of the image"
        echo "kvsctl runs (KVS_MARIADB_IMAGE)."
        MARIADB_VERSION=$running
    fi
    echo "kvsctl manages this installation, so MariaDB stays on ${MARIADB_VERSION:-the series it runs}."
    echo "kvsctl upgrade --mariadb-series <series> changes the series: it backs up the"
    echo "database first, and that backup is the way back to ${MARIADB_VERSION:-this series}."
}

# Run version selections
# Always ask for MariaDB version in interactive mode (allow changing from previous install)
choose_mariadb_version() {
    # A DB_CHOICE from the environment (headless mode always has one) that
    # names no offered series stops the setup here, whichever way the series
    # is then settled: kept from .env, kept by kvsctl or selected. It stops
    # before MARIADB_VERSION changes in .env; the domain, email, site prefix
    # and SSL provider asked earlier are already saved there.
    if [ -n "${DB_CHOICE:-}" ] && ! mariadb_choice_is_valid "$DB_CHOICE"; then
        echo -e "${RED}ERROR: DB_CHOICE=${DB_CHOICE} is not a choice from 1 to ${#MARIADB_LTS_VERSIONS[@]}${NC}" >&2
        return 1
    fi
    if kvsctl_manages_stack; then
        kvsctl_keep_mariadb_series || return 1
        return 0
    fi
    # Compose runs the default series for an empty value.
    MARIADB_VERSION=${MARIADB_VERSION:-$MARIADB_DEFAULT_VERSION}
    if [[ -z "$MARIADB_VERSION_CONFIRMED" ]]; then
        if [ "$MARIADB_VERSION" != "$MARIADB_DEFAULT_VERSION" ]; then
            # Skip prompt if KEEP_VERSION already set (headless mode)
            if [[ -z "$KEEP_VERSION" ]]; then
                echo ""
                echo "Current MariaDB version in .env: ${MARIADB_VERSION}"
                echo -n "Keep this version? [Y/n]: "
                prompt_read KEEP_VERSION
            fi
            if [[ "$KEEP_VERSION" =~ ^[Nn][Oo]?$ ]]; then
                select_mariadb_version
            elif [[ ! "$MARIADB_VERSION" =~ ^[0-9]+\.[0-9]+ ]]; then
                echo -e "${RED}ERROR: MARIADB_VERSION=${MARIADB_VERSION} in .env does not name a MariaDB series, such as ${MARIADB_DEFAULT_VERSION}. Set it to the series of the database.${NC}" >&2
                return 1
            else
                echo "Keeping MariaDB ${MARIADB_VERSION}"
            fi
        else
            select_mariadb_version
        fi
    fi
}
choose_mariadb_version
# A native SSH export in auto mode falls back to SQL on older targets.
if [ "$IMPORT_SOURCE" = remote ] && [ "$IMPORT_REMOTE_DATABASE_FORMAT" = directory ] &&
    [ "$IMPORT_DATABASE_FORMAT" = auto ] && ! import_native_target_supported; then
    import_require_perl || exit 1
fi

# Check for KVS archive first (needed for PHP version detection)
echo ""
echo "Checking for KVS archive..."
mkdir -p kvs-archive

if ls kvs-archive/KVS_*.zip 1>/dev/null 2>&1; then
    echo -e "${GREEN}KVS archive found${NC}"
elif [ "$IMPORT_MODE" = true ]; then
    # An imported site brings its version, its encoding and its nginx
    # rewrites; the archive is a fallback for the rewrites only.
    echo "No KVS archive in ./kvs-archive/, none needed for an import"
elif [ -f "/var/www/$DOMAIN/admin/include/setup.php" ]; then
    # The site is in place (imported, or installed from an archive since
    # removed): a re-run reads the site itself, and the init keeps the
    # nginx rewrites it has or takes them from the copy an import kept.
    echo "No KVS archive in ./kvs-archive/, none needed: the site is in place under /var/www/$DOMAIN"
else
    echo -e "${RED}No KVS archive found in ./kvs-archive/${NC}"
    echo "Please copy your KVS_X.X.X_[domain.tld].zip file to ./kvs-archive/"
    # Skip prompt in headless mode
    if [[ -z "$SKIP_PRESS_ENTER" ]]; then
        echo -n "Press Enter when ready..."
        prompt_read
    fi

    if ! ls kvs-archive/KVS_*.zip 1>/dev/null 2>&1; then
        echo -e "${RED}ERROR: Still no KVS archive found. Exiting.${NC}"
        exit 1
    fi
    echo -e "${GREEN}KVS archive found${NC}"
fi
require_single_kvs_archive || exit 1

# The table prefix reaches .env once the archive it may come from is here.
TABLES_PREFIX=$(kvs_tables_prefix) || exit 1
set_env_value TABLES_PREFIX "$TABLES_PREFIX" || exit 1

# Auto-detect IonCube encoding
detect_ioncube

# IonCube version selection (only if IonCube detected)
if [ "$IONCUBE" = "YES" ]; then
    select_ioncube
fi

# Reload .env to get user's IonCube choice and saved PHP series.
# A shell PHP_VERSION is not the operator override (KVS_PHP_VERSION).
PHP_VERSION=
source .env

# Select PHP last: the IonCube decision above constrains which versions run.
# On an installation kvsctl manages, the series it had stays, so the bases
# are those of the series this run builds.
PHP_VERSION_BEFORE_SETUP=${PHP_VERSION:-}
select_php_version
kvsctl_note_php_change "$PHP_VERSION_BEFORE_SETUP" || exit 1
set_php_bases

# Earlier versions of this script appended an opcache JIT block to
# php/php.ini when IONCUBE was NO, which left that tracked file modified. The
# PHP-FPM entrypoint now turns JIT on whenever the IonCube loader is off, so
# the block is removed when it still ends php.ini, byte for byte as it was
# appended. Cutting those bytes off restores the file the append found, in
# place, the way the append wrote it: php.ini keeps its owner, its mode and
# the inode the php-fpm container mounts.
remove_appended_jit_block() {
    local ini="php/php.ini"
    local block=$'\n; JIT Configuration (PHP 8.0+ without IonCube)\n; Note: JIT is incompatible with IonCube Loader\nopcache.jit_buffer_size = 256M\nopcache.jit = 1255\n'
    local size=${#block}

    [ -f "$ini" ] || return 0
    # The x keeps the final newline, which the command substitution drops.
    [ "$(tail -c "$size" "$ini"; echo x)" = "${block}x" ] || return 0
    # Left in place, the block keeps the JIT settings the stack ran with
    # until now, so a file that cannot be changed is no reason to stop.
    if ! truncate -s "-${size}" "$ini"; then
        echo -e "${YELLOW}WARNING: could not remove the opcache JIT block from php/php.ini${NC}"
        return 0
    fi
    echo -e "${GREEN}✓ Removed the opcache JIT block from php/php.ini: the PHP-FPM entrypoint now enables JIT whenever the IonCube loader is off${NC}"
}

remove_appended_jit_block

# Dragonfly and memcached take CACHE_MEMORY as a hard ceiling. The value in
# .env.example suits hosts with 2 GB of RAM or more; below that, keep the
# cache at a quarter of the RAM so PHP-FPM and MariaDB keep theirs, and run
# Dragonfly on one thread: it refuses to start with less than 256 MB per
# proactor thread, so the ceiling never goes under that floor either.
# Prints "<memory MB> <threads>".
cache_settings_for_host() {
    local total_ram_mb="$1"
    local memory="$2"
    local threads="$3"
    local backend="$4"
    local cap floor

    [[ "$memory" =~ ^[0-9]+$ ]] || memory=512
    [[ "$threads" =~ ^[1-9][0-9]*$ ]] || threads=2
    if (( total_ram_mb < 2048 )); then
        cap=$(( total_ram_mb / 4 ))
        if (( cap < 64 )); then
            cap=64
        fi
        if (( memory > cap )); then
            memory=$cap
        fi
        [ "$backend" = dragonfly ] && threads=1
    fi
    if [ "$backend" = dragonfly ]; then
        floor=$(( threads * 256 ))
        if (( memory < floor )); then
            memory=$floor
        fi
    fi
    echo "$memory $threads"
}

# Cache selection (dragonfly/memcached)
select_cache() {
    echo ""
    echo -e "${CYAN}Cache Server${NC}"
    # Skip prompt if already set (headless mode)
    if [[ -z "$CACHE_CHOICE" ]]; then
        if [[ "$HEADLESS" == "y" ]]; then
            # No explicit choice: keep the cache already selected in .env.
            # COMPOSE_PROFILES was sourced from it (a plain or an exported
            # line) and add/remove_compose_profile keep it in step since.
            case ",${COMPOSE_PROFILES:-}," in
                *,memcached,*) CACHE_CHOICE=2 ;;
                *) CACHE_CHOICE=1 ;;
            esac
        else
            echo "  1) Dragonfly (faster, modern) (default)"
            echo "  2) Memcached (legacy, same as standalone)"
            echo -n "Select cache [1-2] (default: 1): "
            prompt_read CACHE_CHOICE
        fi
    fi

    case $CACHE_CHOICE in
        2)
            remove_compose_profile dragonfly
            add_compose_profile memcached
            echo -e "${GREEN}Selected Memcached${NC}"
            unused_cache=dragonfly
            ;;
        *)
            remove_compose_profile memcached
            add_compose_profile dragonfly
            echo -e "${GREEN}Selected Dragonfly${NC}"
            unused_cache=memcached
            ;;
    esac

    local total_ram_mb backend cache_memory cache_threads
    total_ram_mb=$(free -m | awk 'NR==2 {print $2}')
    backend=dragonfly
    [ "$CACHE_CHOICE" = 2 ] && backend=memcached
    read -r cache_memory cache_threads < <(cache_settings_for_host "$total_ram_mb" "${CACHE_MEMORY:-512}" "${CACHE_THREADS:-2}" "$backend")
    if [ "$cache_memory" != "${CACHE_MEMORY:-512}" ] || [ "$cache_threads" != "${CACHE_THREADS:-2}" ]; then
        set_env_value CACHE_MEMORY "$cache_memory" || return $?
        set_env_value CACHE_THREADS "$cache_threads" || return $?
        CACHE_MEMORY=$cache_memory
        CACHE_THREADS=$cache_threads
        echo -e "${YELLOW}Cache sized for ${total_ram_mb} MB of RAM: ${cache_memory} MB, ${cache_threads} thread(s) (CACHE_MEMORY and CACHE_THREADS in .env)${NC}"
    fi
}

# Check the installed configuration first, with the PHP bases set above:
# those configure_mode records for the mode of the last run, not the
# COMPOSE_FILE that run left in .env, which may still name an override
# deleted by hand since. The check before the volume question reads them
# again once the mode and the profiles are settled.
COMPOSE_FILE=$(compose_files_for "$MODE") require_compose_config || exit 1

# Mode selection (single/multi)
require_multi_compose_version() {
    if ! compose_version_at_least 2.24.4 >/dev/null; then
        echo -e "${RED}ERROR: Multi-site mode requires Docker Compose 2.24.4 or newer${NC}"
        return 1
    fi
}

# COMPOSE_FILE is rebuilt from scratch every time the mode is configured,
# from compose_files_for. A single site without release pins records none:
# Compose finds docker-compose.yml and its override by itself.
set_compose_file() {
    local mode="$1"
    local compose_files
    local release_pins=no

    compose_files=$(compose_files_for "$mode")
    case ":${compose_files}:" in
        *":docker-compose.release.yml:"*) release_pins=yes ;;
    esac
    if [ "$mode" != "multi" ] && [ "$release_pins" = no ]; then
        remove_env_value COMPOSE_FILE || return 1
        unset COMPOSE_FILE
        return 0
    fi
    set_env_value COMPOSE_FILE "$compose_files" || return 1
    COMPOSE_FILE="$compose_files"
    export COMPOSE_FILE
    if [ "$release_pins" = yes ]; then
        echo -e "${GREEN}Kept the kvsctl release image pins (docker-compose.release.yml) in COMPOSE_FILE${NC}"
    fi
}

select_project_https_port() {
    resolve_public_port_configuration || return 1
    if [ "$MODE" = "single" ] && [ "$SSL_PROVIDER" != "selfsigned" ] &&
        [ "$PUBLIC_HTTP_PORT" -ne 80 ]; then
        echo -e "${RED}ERROR: Direct ACME HTTP-01 validation requires host TCP port 80${NC}"
        echo "Use HTTP_PORT with numeric port 80, or select self-signed/Caddy mode."
        return 1
    fi
    if [ "$MODE" = single ] && [ "$SSL_PROVIDER" = selfsigned ]; then
        if [ "${PROJECT_HTTPS_PORT_PINNED:-}" = false ]; then
            PROJECT_HTTPS_PORT=$PUBLIC_HTTPS_PORT
        fi
        if [ -z "${PROJECT_HTTPS_PORT:-}" ] && [ "${HEADLESS:-}" != y ]; then
            echo -n "External HTTPS port used in site URLs (default: $PUBLIC_HTTPS_PORT): "
            prompt_read PROJECT_HTTPS_PORT || return 1
            if [ -n "$PROJECT_HTTPS_PORT" ]; then PROJECT_HTTPS_PORT_PINNED=true; fi
        fi
        if [ -z "${PROJECT_HTTPS_PORT:-}" ]; then PROJECT_HTTPS_PORT_PINNED=false; fi
        PROJECT_HTTPS_PORT=${PROJECT_HTTPS_PORT:-$PUBLIC_HTTPS_PORT}
        if ! validate_port_override PROJECT_HTTPS_PORT "$PROJECT_HTTPS_PORT"; then
            echo "ERROR: PROJECT_HTTPS_PORT must be a number from 1 to 65535." >&2
            return 1
        fi
        PROJECT_HTTPS_PORT=$((10#$PROJECT_HTTPS_PORT))
        if [ -z "${PROJECT_HTTPS_PORT_PINNED:-}" ]; then
            if [ "$PROJECT_HTTPS_PORT" = "$PUBLIC_HTTPS_PORT" ]; then
                PROJECT_HTTPS_PORT_PINNED=false
            else
                PROJECT_HTTPS_PORT_PINNED=true
            fi
        fi
    else
        PROJECT_HTTPS_PORT=$PUBLIC_HTTPS_PORT
        PROJECT_HTTPS_PORT_PINNED=false
    fi
    set_env_value PROJECT_HTTPS_PORT "$PROJECT_HTTPS_PORT" PROJECT_HTTPS_PORT_PINNED "$PROJECT_HTTPS_PORT_PINNED" SSL_PROVIDER "$SSL_PROVIDER" || return 1
    export PROJECT_HTTPS_PORT
}

select_mode() {
    case ${MODE_CHOICE:-1} in
        2)
            if [ "${CLOUDFLARE_ENABLED:-false}" = true ]; then
                echo "ERROR: CLOUDFLARE_ENABLED=true supports single-site mode only; Caddy multi-site is not supported" >&2
                return 1
            fi
            require_multi_compose_version || return $?

            echo -e "${YELLOW}Multi-site mode uses Caddy reverse proxy${NC}"
            MODE="multi"
            set_env_value MODE "$MODE" || return 1
            set_compose_file multi || return 1
            export MODE
            echo -e "${GREEN}Multi-site mode configured for the primary site${NC}"
            ;;
        1|'')
            if [ "$MODE" = "multi" ] && \
               docker ps --filter "name=^/kvs-caddy$" --format '{{.Names}}' \
                   2>/dev/null | grep -Fx 'kvs-caddy' >/dev/null; then
                echo -e "${RED}ERROR: Stop the shared Caddy proxy before switching to single-site mode${NC}"
                echo "Run: ./multi-site/site-manager.sh caddy-stop"
                return 1
            fi

            if [ "$MODE" = "multi" ]; then
                if ! KVS_SITE_LOCKS_INHERITED=1 ./multi-site/site-manager.sh primary-remove \
                    "$DOMAIN" "$SITE_PREFIX"; then
                    echo -e "${RED}ERROR: Failed to remove the primary Caddy route${NC}"
                    return 1
                fi
            fi

            MODE="single"
            set_env_value MODE "$MODE" || return 1
            set_compose_file single || return 1
            export MODE
            echo -e "${GREEN}Single site mode (direct nginx)${NC}"
            ;;
        *)
            echo -e "${RED}ERROR: Invalid installation mode choice: ${MODE_CHOICE}${NC}"
            return 1
            ;;
    esac
}

# A single site moving from Let's Encrypt or ZeroSSL to a self-signed
# certificate keeps, in the acme-certs volume, the pair acme.sh installed:
# Nginx keeps any valid pair, and once the ACME container is gone nothing
# renews it. That pair is removed before the container goes, so Nginx
# generates its self-signed one when it is started again. It is told from
# a pair from anywhere else by comparing both files to the cached issue.
# A site switched by an older setup may already have lost its ACME container.
setup_drop_acme_installed_pair() {
    local acme_container_names container image dropped model project expected volume source mount target options
    local -a mounts=() parts

    [ "$MODE" = single ] && [ "$SSL_PROVIDER" = selfsigned ] || return 0
    if ! acme_container_names=$(docker ps -a --format '{{.Names}}' 2>/dev/null); then
        echo -e "${RED}ERROR: Could not inspect ACME containers${NC}"
        return 1
    fi
    if grep -Fxq "${SITE_PREFIX}-acme" <<< "$acme_container_names"; then
        container=${SITE_PREFIX}-acme
        mounts=(--volumes-from "$container")
        if ! image=$(docker inspect --format '{{.Image}}' "$container"); then
            echo -e "${RED}ERROR: Could not inspect ${container}${NC}"
            return 1
        fi
    else
        # Read the two effective mounts from normalized Compose output.
        if ! model=$(docker compose --profile direct-tls config acme nginx); then
            echo "Keeping the TLS files for $DOMAIN: could not read the Compose mounts."
            return 0
        fi
        mapfile -t parts < <(awk '
            function record() {
                if ((svc == "nginx" && dest == "/etc/nginx/ssl") ||
                    (svc == "acme" && dest == "/acme.sh")) {
                    if (subpath) path[svc] = "unsupported:subpath " subpath " on " dest
                    else if (ro && svc == "nginx") path[svc] = "unsupported:read-only mount on " dest
                    else path[svc] = type ":" src
                }
                dest = src = type = subpath = ro = ""
            }
            /^[^ ]/ { record(); section = $0; svc = ""; mounts = 0 }
            section == "volumes:" && /^  [^ ]/ { logical = substr($0, 3, length($0)-3) }
            section == "volumes:" && /^    name: / { names["volume:" logical] = substr($0, 11) }
            /^name: / { project = substr($0, 7) }
            section == "services:" && /^  [^ ]/ {
                record(); svc = substr($0, 3, length($0)-3); mounts = 0
            }
            /^    [^ ]/ { record(); mounts = ($0 == "    volumes:") }
            svc == "nginx" && /^    image: / { image = substr($0, 12) }
            mounts && /^      - / { record(); type = $3 }
            mounts && /^        source: / { src = substr($0, 17) }
            mounts && /^        target: / { dest = substr($0, 17) }
            mounts && /^        read_only: true$/ { ro = 1 }
            mounts && /^          subpath: / { subpath = $2 }
            END {
                record(); print project; print path["acme"]; print path["nginx"]
                print (image ? image : project "-nginx"); print names[path["acme"]]; print names[path["nginx"]]
            }' <<< "$model")
        project=${parts[0]}
        for target in /acme.sh /etc/nginx/ssl; do
            options=''
            if [ "$target" = /acme.sh ]; then source=${parts[1]}; options=',readonly'; expected=${parts[4]};
            else source=${parts[2]}; expected=${parts[5]}; fi
            case "$source" in
                bind:*)
                    mount=${source#bind:}
                    [ -d "$mount" ] || return 0
                    ;;
                volume:*)
                    if ! volume=$(docker volume ls -q --filter "label=com.docker.compose.project=$project" \
                        --filter "label=com.docker.compose.volume=${source#volume:}"); then
                        echo "Keeping the TLS files for $DOMAIN: could not list the volumes for $target."
                        return 0
                    fi
                    [ -n "$volume" ] || return 0
                    if [ "$volume" != "$expected" ]; then
                        echo "Keeping the TLS files for $DOMAIN: the labelled volumes for $target disagree with Compose ($expected)."
                        return 0
                    fi
                    # Binding the inspected directory cannot create a volume
                    # even if someone removes it between inspection and use.
                    mount=$(docker volume inspect --format '{{if and (eq .Driver "local") (not .Options)}}{{.Mountpoint}}{{end}}' "$volume" 2>/dev/null) || mount=''
                    ;;
                unsupported:*) echo "Keeping the TLS files for $DOMAIN: ${source#unsupported:}."; return 0 ;;
                *) echo "Keeping the TLS files for $DOMAIN: unsupported mount for $target."; return 0 ;;
            esac
            if [[ "$mount" != /* || "$mount" == *[,$'\n'\"]* ]]; then
                echo "Keeping the TLS files for $DOMAIN: no supported existing directory for $target."
                return 0
            fi
            mounts+=(--mount "type=bind,source=$mount,target=$target$options")
        done
        if ! image=$(docker image inspect --format '{{.Id}}' "${parts[3]}" 2>/dev/null); then
            echo "Keeping the TLS files for $DOMAIN: the project's Nginx image is unavailable locally."
            return 0
        fi
    fi
    # shellcheck disable=SC2016  # Expanded inside the container.
    if ! dropped=$(docker run --rm --pull never --network none "${mounts[@]}" \
        --entrypoint sh "$image" -c '
            set -eu
            live=$1
            domain=$2
            cache=$3
            if [ ! -e "$live/key.pem" ] && [ ! -L "$live/key.pem" ] &&
                [ ! -e "$live/cert.pem" ] && [ ! -L "$live/cert.pem" ]; then exit 0; fi
            if [ ! -L "$live" ] && [ -f "$live/key.pem" ] && [ -s "$live/key.pem" ] && [ -f "$live/cert.pem" ] && [ -s "$live/cert.pem" ]; then
                kept=false
                for issued in "$cache/${domain}_ecc" "$cache/$domain"; do
                    if [ -f "$issued/$domain.key" ] && cmp -s "$live/key.pem" "$issued/$domain.key"; then
                        kept=true
                        [ -f "$issued/fullchain.cer" ] && cmp -s "$live/cert.pem" "$issued/fullchain.cer" || continue
                        rm -f "$live/cert.pem" "$live/key.pem"
                        echo removed
                        exit 0
                    fi
                done
                [ "$kept" = true ] || exit 0
            fi
            echo kept
        ' sh "/etc/nginx/ssl/${DOMAIN}" "$DOMAIN" /acme.sh </dev/null); then
        echo -e "${RED}ERROR: Could not check the certificate installed for ${DOMAIN}${NC}"
        return 1
    fi
    case "$dropped" in
        removed) echo "The certificate acme.sh installed for ${DOMAIN} was removed. Nginx generates a self-signed one when it starts." ;;
        kept) echo "Keeping the TLS files for $DOMAIN: both files could not be matched to one cached ACME issue." ;;
    esac
}

configure_direct_tls_profile() {
    local acme_container_names

    case "${MODE}:${SSL_PROVIDER}" in
        single:letsencrypt|single:zerossl) add_compose_profile direct-tls ;;
        *)
            remove_compose_profile direct-tls || return 1
            [ "${1:-}" != settings ] || return 0
            if ! acme_container_names=$(docker ps -a --format '{{.Names}}' 2>/dev/null); then
                echo -e "${RED}ERROR: Could not inspect ACME containers${NC}"
                return 1
            fi
            if grep -Fxq "${SITE_PREFIX}-acme" <<< "$acme_container_names"; then
                if ! docker stop "${SITE_PREFIX}-acme" >/dev/null; then
                    echo -e "${RED}ERROR: Could not stop ${SITE_PREFIX}-acme${NC}"
                    return 1
                fi
                if ! docker rm "${SITE_PREFIX}-acme" >/dev/null; then
                    echo -e "${RED}ERROR: Could not remove ${SITE_PREFIX}-acme${NC}"
                    return 1
                fi
            fi
            if ! acme_container_names=$(docker ps -a --format '{{.Names}}' 2>/dev/null); then
                echo -e "${RED}ERROR: Could not verify ACME container removal${NC}"
                return 1
            fi
            if grep -Fxq "${SITE_PREFIX}-acme" <<< "$acme_container_names"; then
                echo -e "${RED}ERROR: ${SITE_PREFIX}-acme is still present${NC}"
                return 1
            fi
            ;;
    esac
}

configure_mode() {
    if [[ ${MODE_CHOICE:-$MODE} = 2 || ${MODE_CHOICE:-$MODE} = multi ]] && [ "$SSL_PROVIDER" = "zerossl" ]; then
        echo -e "${RED}ERROR: Multi-site mode does not support selecting ZeroSSL explicitly${NC}"
        echo "Use Let's Encrypt, or self-signed certificates for local testing."
        return 1
    fi
    if [ -n "${MODE_CHOICE:-}" ] || [ "$MODE" = "single" ]; then
        select_mode || return $?
    elif [ "$MODE" = "multi" ]; then
        require_multi_compose_version || return $?
        set_compose_file multi || return 1
        export MODE
    else
        echo -e "${RED}ERROR: Invalid installation mode in .env: $MODE${NC}"
        return 1
    fi

    setup_drop_acme_installed_pair || return $?
    configure_direct_tls_profile || return $?

    if [ "$MODE" = "multi" ]; then
        PROGRESS_TOTAL=13
    else
        PROGRESS_TOTAL=12
    fi
}

# Read the requested mode before applying it: switching away from Caddy can
# remove a route, and the TLS and volume choices below can stop the stack.
if [ -n "${MODE_CHOICE:-}" ] || [ "$MODE" = single ]; then
    echo ""
    echo -e "${CYAN}Installation Mode${NC}"
    # Skip prompt if already set (headless mode)
    if [[ -z "$MODE_CHOICE" ]]; then
        if [ "${HEADLESS:-}" = "y" ]; then
            MODE_CHOICE=1
        else
            echo "  1) Single site (default) - direct nginx, best performance"
            echo "  2) Multi site - Caddy proxy (see multi-site/site-manager.sh)"
            echo -n "Select mode [1-2] (default: 1): "
            prompt_read MODE_CHOICE || exit 1
        fi
    fi
fi
PREVIOUS_MODE=$MODE
case ${MODE_CHOICE:-$MODE} in
    1|single) MODE=single ;;
    2|multi) MODE=multi ;;
    *) echo "ERROR: Invalid installation mode: ${MODE_CHOICE:-$MODE}" >&2; exit 1 ;;
esac
COMPOSE_FILE=$(compose_files_for "$MODE")
export MODE COMPOSE_FILE
# configure_mode refuses both of these too, but only once an import is
# transferred and the images are built.
if [ "$MODE" = multi ] && [ "$SSL_PROVIDER" = zerossl ] && [ "${DEV_SSL_INTELLIGENT:-false}" != true ]; then
    echo -e "${RED}ERROR: Multi-site mode does not support selecting ZeroSSL explicitly${NC}"
    echo "Use Let's Encrypt, or self-signed certificates for local testing."
    exit 1
fi
if [ "$PREVIOUS_MODE" = multi ] && [ "$MODE" = single ] &&
    docker ps --filter "name=^/kvs-caddy$" --format '{{.Names}}' 2>/dev/null | grep -Fx kvs-caddy >/dev/null; then
    echo -e "${RED}ERROR: Stop the shared Caddy proxy before switching to single-site mode${NC}"
    echo "Run: ./multi-site/site-manager.sh caddy-stop"
    exit 1
fi
check_cloudflare_configuration || exit 1
if [ "$MODE" = multi ]; then
    require_multi_compose_version || exit 1
    PROGRESS_TOTAL=13
fi
if [ "${DEV_SSL_INTELLIGENT:-false}" != true ]; then
    select_project_https_port || exit 1
    configure_direct_tls_profile settings || exit 1
fi
select_cache

prepare_multi_site_proxy() {
    local tls_mode="public"

    if [ "$SSL_PROVIDER" = "selfsigned" ]; then
        tls_mode="internal"
    fi

    KVS_SITE_LOCKS_INHERITED=1 ./multi-site/site-manager.sh primary-config \
        "$DOMAIN" "$SITE_PREFIX" "$tls_mode" "$USE_WWW" || return 1
    KVS_SITE_LOCKS_INHERITED=1 ./multi-site/site-manager.sh proxy-network
}

# GeoIP database selection
# PHP reads the database as www-data, through the read-only mount of this
# directory: a file or directory created under a stricter umask (027 on a
# hardened host, 750 and 640) is unreadable there and GeoIP silently stays
# off, whatever the setting says.
geoip_readable_by_php() {
    [ -d geoip ] || return 0
    chmod 755 geoip 2>/dev/null || true
    find geoip -maxdepth 1 -type f -name '*.mmdb' -exec chmod 644 {} + 2>/dev/null || true
}

# A MaxMind database ends with its metadata, which starts with this marker;
# the readers look for it in the last 128 KiB and refuse a file without it.
# A download cut short has a first part of the file and no metadata.
geoip_database_is_complete() {
    [ -f "$1" ] || return 1
    LC_ALL=C grep -aqF -- $'\xab\xcd\xefMaxMind.com' < <(tail -c 131072 -- "$1")
}

select_geoip() {
    echo ""
    echo -e "${CYAN}GeoIP Database${NC}"

    # Check if file already exists. A City database is only ever placed by
    # hand; the Country one is what this step downloads, and an older run
    # cut short could leave it incomplete.
    if [ -f geoip/GeoLite2-City.mmdb ] || geoip_database_is_complete geoip/GeoLite2-Country.mmdb; then
        geoip_readable_by_php
        echo -e "${GREEN}✓ GeoIP database already configured${NC}"
        echo -e "${YELLOW}Note: Admin → Settings → System → GEOIP info may show ❌ on first page load.${NC}"
        echo -e "${YELLOW}      Refresh (F5) to see ✔️ IP, Country.${NC}"
        return 0
    fi
    if [ -e geoip/GeoLite2-Country.mmdb ]; then
        echo -e "${YELLOW}⚠ $PWD/geoip/GeoLite2-Country.mmdb is incomplete (an interrupted download): KVS cannot read it.${NC}"
        echo "  A new download replaces it."
        echo ""
    fi

    echo "Enables visitor geolocation (country/state detection) in KVS admin."
    echo ""

    # Auto-detect Cloudflare CDN
    local cf_detected=0
    if [ -n "$DOMAIN" ]; then
        echo -n "Checking if domain uses Cloudflare CDN... "
        if detect_cloudflare "$DOMAIN"; then
            echo -e "${GREEN}✓ Cloudflare detected${NC}"
            cf_detected=1
            echo ""
            echo -e "${CYAN}╔══════════════════════════════════════════════════════════════════╗${NC}"
            echo -e "${CYAN}║              Cloudflare CDN Detected (Orange Cloud)              ║${NC}"
            echo -e "${CYAN}╚══════════════════════════════════════════════════════════════════╝${NC}"
            echo ""
            echo -e "${YELLOW}Your domain is using Cloudflare's proxy (orange cloud).${NC}"
            echo ""
            echo "Cloudflare provides GeoIP data automatically via CF-IPCountry header,"
            echo "so downloading MaxMind GeoLite2 database is NOT necessary."
            echo ""
            echo -e "${GREEN}Recommendation: Skip GeoIP download${NC}"
            echo ""
        elif [ $? -eq 2 ]; then
            echo -e "${YELLOW}Cannot reach domain (may not be configured yet)${NC}"
            echo ""
        else
            echo -e "Not using Cloudflare CDN"
            echo ""
        fi
    fi

    # Different prompts based on Cloudflare detection
    if [ "$cf_detected" -eq 1 ]; then
        echo -e "${YELLOW}Note: If using Cloudflare CDN (orange cloud), skip this.${NC}"
        echo -e "${YELLOW}Cloudflare provides GeoIP automatically via CF-IPCountry header.${NC}"
        echo ""
        # Skip prompt if already set (headless mode)
        if [[ -z "$GEOIP_CHOICE" ]]; then
            echo "Do you still want to download MaxMind GeoLite2 database?"
            echo "  1) No - Skip (recommended, Cloudflare handles GeoIP)"
            echo "  2) Yes - Download anyway (redundant but harmless)"
            echo ""
            echo -n "Choice [1]: "
            prompt_read CF_GEOIP_OVERRIDE
            CF_GEOIP_OVERRIDE=${CF_GEOIP_OVERRIDE:-1}
            if [ "$CF_GEOIP_OVERRIDE" = "1" ]; then
                GEOIP_CHOICE=2  # Skip
            else
                GEOIP_CHOICE=1  # Download
            fi
        fi
    else
        # Standard prompt (no Cloudflare)
        echo -e "${YELLOW}Note: If using Cloudflare CDN (orange cloud), you can skip this.${NC}"
        echo ""
        # Skip prompt if already set (headless mode)
        if [[ -z "$GEOIP_CHOICE" ]]; then
            echo "Options:"
            echo "  1) Download GeoLite2-Country database (default)"
            echo "  2) Skip (not needed if using Cloudflare, or add manually later)"
            echo ""
            echo -n "Choice [1]: "
            prompt_read GEOIP_CHOICE
            GEOIP_CHOICE=${GEOIP_CHOICE:-1}
        fi
    fi

    if [ "$GEOIP_CHOICE" = "1" ]; then
        echo -e "${GREEN}Downloading GeoLite2-Country.mmdb...${NC}"
        mkdir -p geoip
        GEOIP_URL="https://github.com/P3TERX/GeoLite.mmdb/releases/latest/download/GeoLite2-Country.mmdb"

        # Downloaded next to its final name and moved there only once it is
        # complete, so an interrupted transfer never leaves a partial
        # database that a later run would take as configured.
        local geoip_download=""
        if geoip_download=$(mktemp geoip/.GeoLite2-Country.download.XXXXXX) &&
            curl -fsSL "$GEOIP_URL" -o "$geoip_download" &&
            geoip_database_is_complete "$geoip_download" &&
            mv -fT -- "$geoip_download" geoip/GeoLite2-Country.mmdb; then
            geoip_readable_by_php
            echo -e "${GREEN}✓ GeoIP database downloaded${NC}"
            echo ""
            echo -e "${YELLOW}Note: After installation, Admin → Settings → System → GEOIP info may show ❌ on first load.${NC}"
            echo -e "${YELLOW}      This is cosmetic - refresh the page (F5) and it will show ✔️ IP, Country.${NC}"
        else
            [ -z "$geoip_download" ] || rm -f -- "$geoip_download"
            echo -e "${YELLOW}⚠ Download failed or incomplete - continuing without GeoIP${NC}"
            echo "  You can manually add it later to: $PWD/geoip/"
        fi
    else
        echo -e "${YELLOW}Skipped GeoIP download${NC}"
    fi
}

select_geoip

# Manticore Search selection
select_manticore() {
    echo ""
    echo -e "${CYAN}Manticore Search${NC}"
    echo "Enables full-text search and better related videos performance in KVS."
    echo "Manticore is a modern fork of Sphinx Search with improved performance."
    echo ""
    echo -e "${YELLOW}⚠ EXPERIMENTAL FEATURE${NC}"
    echo "  • Automatically configured but may need PHP adjustments for your use case"
    echo "  • Tested primarily with English-language video content"
    echo "  • Should work correctly for videos, albums, and searches"
    echo "  • Advanced users: review/modify PHP scripts in /var/www/\${DOMAIN}/ if needed"
    echo ""

    # Skip prompt if already set (headless mode). A headless run takes the
    # interactive default: read would block on a terminal and end the setup
    # without one.
    if [[ -z "$MANTICORE_CHOICE" ]]; then
        if [ "${ENABLE_MANTICORE:-false}" = true ]; then
            MANTICORE_CHOICE=1
        elif [ "${HEADLESS:-}" = "y" ]; then
            MANTICORE_CHOICE=2
        else
            echo "Options:"
            echo "  1) Enable Manticore Search (recommended for large video libraries)"
            echo "  2) Skip (use default KVS search)"
            echo ""
            echo -n "Choice [2]: "
            prompt_read MANTICORE_CHOICE
            MANTICORE_CHOICE=${MANTICORE_CHOICE:-2}
        fi
    fi

    if [ "$MANTICORE_CHOICE" = "1" ]; then
        remove_env_value ENABLE_MANTICORE
        set_env_value ENABLE_MANTICORE true
        ENABLE_MANTICORE=true
        export ENABLE_MANTICORE
        add_compose_profile manticore
        echo -e "${GREEN}✓ Manticore Search enabled${NC}"
        echo "  External Search plugin will be auto-configured during installation"
    else
        remove_env_value ENABLE_MANTICORE
        set_env_value ENABLE_MANTICORE false
        ENABLE_MANTICORE=false
        export ENABLE_MANTICORE
        remove_compose_profile manticore
        echo -e "${YELLOW}Manticore Search disabled${NC}"
    fi
}

# Search switched on finds in the manticore-data volume the indexes of the
# last time it was on, if any: the start of Manticore must build them from
# the database instead. That need goes to .env before .env says search is
# on, so a run that stops before Manticore starts leaves it to the next run,
# and stays there until setup_request_manticore_rebuild has asked for the
# build. Search left off needs none: switching it on later asks again.
setup_select_manticore() {
    if [ "${ENABLE_MANTICORE:-false}" != true ]; then
        set_env_value MANTICORE_REBUILD_PENDING true || exit 1
    fi
    select_manticore
    if [ "$ENABLE_MANTICORE" != true ]; then
        remove_env_value MANTICORE_REBUILD_PENDING || exit 1
    fi
}

setup_select_manticore

# Check for existing MariaDB volume and ask what to do
delete_database_volume() {
    local volume_name="$1"

    if docker volume inspect "$volume_name" >/dev/null 2>&1; then
        if ! docker volume rm "$volume_name" >/dev/null; then
            echo -e "${RED}ERROR: Could not delete database volume ${volume_name}${NC}"
            return 1
        fi
    fi
    if docker volume inspect "$volume_name" >/dev/null 2>&1; then
        echo -e "${RED}ERROR: Database volume still exists after deletion${NC}"
        return 1
    fi
}

# The MariaDB data volume of this Compose project, from the compose
# configuration, or computed from the directory name like Compose does.
compose_mariadb_volume_name() {
    local volume_name project_name

    volume_name=$(docker compose config 2>/dev/null | grep -A1 'mariadb-data:' | grep 'name:' | awk '{print $2}')
    if [ -z "$volume_name" ]; then
        project_name=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]//g')
        volume_name="${project_name}_mariadb-data"
    fi
    printf '%s\n' "$volume_name"
}

# An import replays the dump when MariaDB initializes an empty volume, so a
# volume left by an earlier installation must go, and only on request. The
# consent is taken here; the deletion waits until the source is verified
# and MariaDB is about to start.
import_require_empty_volume() {
    local volume_name answer

    [ "$IMPORT_MODE" = true ] || return 0
    volume_name=$(compose_mariadb_volume_name)
    docker volume ls -q | grep "^${volume_name}$" >/dev/null || return 0
    if [ "${VOLUME_CHOICE:-}" != "1" ] && [ "${HEADLESS:-}" != "y" ]; then
        echo ""
        echo -e "${YELLOW}The database volume ${volume_name} exists; an import needs an empty one.${NC}"
        echo -n "Delete it before the import? [y/N]: "
        prompt_read answer
        if [[ "$answer" =~ ^[Yy]$ ]]; then
            VOLUME_CHOICE=1
        fi
    fi
    if [ "${VOLUME_CHOICE:-}" != "1" ]; then
        echo ""
        echo -e "${RED}ERROR: the database volume ${volume_name} already exists and an import needs an empty one.${NC}"
        echo "Back it up if it matters, then run again with VOLUME_CHOICE=1 to delete it, or remove it yourself."
        exit 1
    fi
    IMPORT_VOLUME_TO_DELETE=$volume_name
    echo ""
    echo -e "${YELLOW}The database volume ${volume_name} will be deleted right before MariaDB starts (VOLUME_CHOICE=1).${NC}"
}

# mariadb_next_series <series>: the series MARIADB_LTS_VERSIONS offers
# right after it, the one a database of that series may be upgraded to in
# place. Prints nothing when the series is the newest offered or not offered.
mariadb_next_series() {
    local index

    for index in "${!MARIADB_LTS_VERSIONS[@]}"; do
        [ "${MARIADB_LTS_VERSIONS[$index]}" = "$1" ] || continue
        if [ "$index" -gt 0 ]; then
            printf '%s\n' "${MARIADB_LTS_VERSIONS[$((index - 1))]}"
        fi
        return 0
    done
    return 0
}

# mariadb_series_choice <series>: the DB_CHOICE that selects an offered
# series.
mariadb_series_choice() {
    local index

    for index in "${!MARIADB_LTS_VERSIONS[@]}"; do
        if [ "${MARIADB_LTS_VERSIONS[$index]}" = "$1" ]; then
            printf '%s\n' "$((index + 1))"
            return 0
        fi
    done
    return 1
}

ask_existing_volume() {
    local probe_image next_series

    echo ""
    echo -e "${CYAN}Checking for existing database...${NC}"

    # Get the volume name from docker compose config
    VOLUME_NAME=$(docker compose config 2>/dev/null | grep -A1 'mariadb-data:' | grep 'name:' | awk '{print $2}')

    # Fallback: compute from directory name
    if [ -z "$VOLUME_NAME" ]; then
        PROJECT_NAME=$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]//g')
        VOLUME_NAME="${PROJECT_NAME}_mariadb-data"
    fi

    # Check if volume exists
    if docker volume ls -q | grep "^${VOLUME_NAME}$" >/dev/null; then
        # Detect MariaDB version in volume by reading upgrade info file
        # MariaDB 11.0+ uses mariadb_upgrade_info, 10.x uses mysql_upgrade_info.
        # It is read with the Alpine images.lock pins, the one phpmyadmin-init
        # runs, never whatever alpine:latest is on the day it pulls: without
        # that entry, the version stays unknown.
        VOLUME_VERSION=""
        if probe_image=$("$SETUP_SCRIPT_DIR/bin/resolve-bases.sh" --get alpine); then
            VOLUME_VERSION=$(docker run --rm -v "$VOLUME_NAME:/data:ro" "$probe_image" sh -c 'cat /data/mariadb_upgrade_info 2>/dev/null || cat /data/mysql_upgrade_info 2>/dev/null' || echo "")
        fi
        VOLUME_MAJOR_MINOR=""
        if [ -n "$VOLUME_VERSION" ]; then
            # Extract major.minor (e.g., "10.6.24-MariaDB" → "10.6")
            VOLUME_MAJOR_MINOR=$(echo "$VOLUME_VERSION" | grep -oP '^\d+\.\d+')
        fi

        # Compare versions (major.minor only)
        SELECTED_MAJOR_MINOR=$(echo "$MARIADB_VERSION" | grep -oP '^\d+\.\d+')
        VERSION_MISMATCH=false
        IS_DOWNGRADE=false

        if [ -n "$VOLUME_MAJOR_MINOR" ] && [ "$VOLUME_MAJOR_MINOR" != "$SELECTED_MAJOR_MINOR" ]; then
            VERSION_MISMATCH=true
            # Check if it's a downgrade (can't use bc, use version comparison)
            if printf '%s\n' "$VOLUME_MAJOR_MINOR" "$SELECTED_MAJOR_MINOR" | sort -V | head -1 | grep "^${SELECTED_MAJOR_MINOR}$" >/dev/null; then
                IS_DOWNGRADE=true
            fi
        fi

        echo ""
        echo -e "${YELLOW}╔══════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${YELLOW}║          Existing MariaDB Database Detected                      ║${NC}"
        echo -e "${YELLOW}╚══════════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        echo "A previous KVS database was found:"
        echo "  Volume: ${VOLUME_NAME}"
        if [ -n "$VOLUME_MAJOR_MINOR" ]; then
            echo "  MariaDB version in volume: ${VOLUME_MAJOR_MINOR}"
            echo "  Selected MariaDB version: ${SELECTED_MAJOR_MINOR}"
        fi
        echo ""

        # Keep Compose on the installed series until a replacement succeeds.
        if [ "$VERSION_MISMATCH" = true ]; then
            if ! set_env_value MARIADB_VERSION "$VOLUME_MAJOR_MINOR"; then
                echo -e "${RED}ERROR: could not write MARIADB_VERSION=${VOLUME_MAJOR_MINOR}, the series of the database, back to .env. The site was not stopped.${NC}" >&2
                exit 1
            fi
            echo "Until the database is upgraded or deleted below, .env names its series again"
            echo "(MARIADB_VERSION=${VOLUME_MAJOR_MINOR}): a docker compose up -d keeps it on MariaDB ${VOLUME_MAJOR_MINOR}."
        fi

        # Downgrade detection
        if [ "$IS_DOWNGRADE" = true ]; then
            echo -e "${RED}╔══════════════════════════════════════════════════════════════════╗${NC}"
            echo -e "${RED}║                  ⚠ VERSION DOWNGRADE DETECTED ⚠                  ║${NC}"
            echo -e "${RED}╚══════════════════════════════════════════════════════════════════╝${NC}"
            echo ""
            echo -e "${RED}ERROR: Cannot downgrade MariaDB ${VOLUME_MAJOR_MINOR} → ${SELECTED_MAJOR_MINOR}${NC}"
            echo ""
            echo "MariaDB does not support downgrading between major versions."
            echo "The redo log format is incompatible and will cause startup failures."
            echo ""
            echo -e "${YELLOW}You MUST delete the existing database to use an older version.${NC}"
            echo ""
            echo "Your options:"
            echo ""
            echo "  1) Delete existing database and install fresh (data loss)"
            echo -e "     ${RED}⚠ All data will be lost${NC} (videos metadata, users, etc.)"
            echo ""
            echo "  2) Exit and keep MariaDB ${VOLUME_MAJOR_MINOR} (cancel downgrade)"
            echo "     Re-run setup and select MariaDB ${VOLUME_MAJOR_MINOR} or newer"
            echo ""
            echo "  3) Exit and backup database first"
            echo "     Then re-run setup with option 1 to delete and reinstall"
            echo ""

            if [[ -z "$VOLUME_CHOICE" ]]; then
                echo -n "Select [1-3] (default: 3): "
                prompt_read VOLUME_CHOICE
                VOLUME_CHOICE=${VOLUME_CHOICE:-3}
            fi

            case $VOLUME_CHOICE in
                1)
                    echo ""
                    SETUP_VOLUME_TO_DELETE=$VOLUME_NAME
                    echo "The existing database will be deleted before MariaDB starts."
                    KEEP_EXISTING_DB=false
                    ;;
                2)
                    echo ""
                    echo "Exiting. Re-run setup and select MariaDB ${VOLUME_MAJOR_MINOR} or newer."
                    exit 0
                    ;;
                *)
                    echo ""
                    echo "Exiting. Please backup your database before downgrading."
                    echo ""
                    echo "Start the existing MariaDB ${VOLUME_MAJOR_MINOR} server and make a verified backup"
                    echo "from that running server before selecting database deletion."
                    exit 0
                    ;;
            esac
        elif [ "$VERSION_MISMATCH" = true ]; then
            # An upgrade. As kvsctl upgrade --mariadb-series does, it goes one
            # offered series at a time, and a series this setup does not
            # offer (10.x) moves as a dump. It needs the operator's own
            # answer: the headless default keeps a database on its series
            # only, and MARIADB_AUTO_UPGRADE backs up the system tables alone.
            # The selection already saved the new series in .env, where any
            # later docker compose up -d would read it and upgrade the
            # database in place: .env names the series of the database again
            # until it is upgraded or deleted below, whichever way the run
            # stops before.
            next_series=$(mariadb_next_series "$VOLUME_MAJOR_MINOR")
            echo -e "${YELLOW}You selected 'Restart installation' but a database already exists.${NC}"
            echo -e "${YELLOW}Note: MariaDB version will change from ${VOLUME_MAJOR_MINOR} → ${SELECTED_MAJOR_MINOR}${NC}"
            echo ""
            if [ "$next_series" != "$SELECTED_MAJOR_MINOR" ]; then
                echo -e "${RED}MariaDB ${SELECTED_MAJOR_MINOR} cannot upgrade this database in place.${NC}"
                if [ -n "$next_series" ]; then
                    echo "An upgrade in place goes one series at a time: after ${VOLUME_MAJOR_MINOR} comes ${next_series}."
                    echo "Back the database up, run setup with MariaDB ${next_series} first (headless:"
                    echo "KEEP_VERSION=n DB_CHOICE=$(mariadb_series_choice "$next_series") VOLUME_CHOICE=2), then again with ${SELECTED_MAJOR_MINOR}."
                else
                    echo "MariaDB ${VOLUME_MAJOR_MINOR} is not one of the series this setup offers (${MARIADB_LTS_VERSIONS[*]}):"
                    echo "move the database as a dump replayed into a new server, for instance by importing"
                    echo "the site with its dump (README, Importing an existing site)."
                fi
                echo "Run setup again as it is to keep the database on MariaDB ${VOLUME_MAJOR_MINOR}."
                echo ""
            fi
            echo "What do you want to do with the existing database?"
            echo ""
            echo "  1) Fresh start - Delete old database (recommended for reinstall)"
            echo -e "     ${RED}⚠ All data will be lost${NC} (videos metadata, users, etc.)"
            echo ""
            if [ "$next_series" = "$SELECTED_MAJOR_MINOR" ]; then
                echo "  2) Keep existing database and upgrade MariaDB"
                echo "     Use this if you want to keep your data"
                echo -e "     ${YELLOW}⚠ MariaDB will upgrade the database format in place; it backs up${NC}"
                echo -e "     ${YELLOW}  only its system tables, not the KVS database: back it up first${NC}"
                echo ""
            fi
            echo "  3) Exit - Backup database first"
            echo "     Backup command: docker run --rm -v ${VOLUME_NAME}:/backup ..."
            echo ""

            if [[ -z "$VOLUME_CHOICE" ]]; then
                if [ "$next_series" = "$SELECTED_MAJOR_MINOR" ]; then
                    echo -n "Select [1-3] (default: 3): "
                else
                    echo -n "Select [1 or 3] (default: 3): "
                fi
                prompt_read VOLUME_CHOICE
                VOLUME_CHOICE=${VOLUME_CHOICE:-3}
            elif [ "$VOLUME_CHOICE" = 2 ] && [ "${VOLUME_CHOICE_DEFAULT:-false}" = true ] &&
                [ "$next_series" = "$SELECTED_MAJOR_MINOR" ]; then
                echo -e "${RED}ERROR: a headless run keeps a database on its own MariaDB series unless VOLUME_CHOICE=2 is given.${NC}"
                echo "Back the database up, then run again with KEEP_VERSION=n DB_CHOICE=$(mariadb_series_choice "$SELECTED_MAJOR_MINOR") VOLUME_CHOICE=2"
                echo "to upgrade it from ${VOLUME_MAJOR_MINOR} to ${SELECTED_MAJOR_MINOR}; run again as it is to keep it on ${VOLUME_MAJOR_MINOR}. The site was not stopped."
                exit 1
            fi

            case $VOLUME_CHOICE in
                1)
                    echo ""
                    SETUP_VOLUME_TO_DELETE=$VOLUME_NAME
                    echo "The existing database will be deleted before MariaDB starts."
                    KEEP_EXISTING_DB=false
                    ;;
                2)
                    if [ "$next_series" != "$SELECTED_MAJOR_MINOR" ]; then
                        echo ""
                        echo -e "${RED}ERROR: MariaDB ${SELECTED_MAJOR_MINOR} cannot upgrade the MariaDB ${VOLUME_MAJOR_MINOR} database in place (VOLUME_CHOICE=2). The site was not stopped.${NC}"
                        exit 1
                    fi
                    if ! set_env_value MARIADB_VERSION "$MARIADB_VERSION"; then
                        echo -e "${RED}ERROR: could not write MARIADB_VERSION=${MARIADB_VERSION} back to .env. The site was not stopped.${NC}" >&2
                        exit 1
                    fi
                    echo ""
                    echo -e "${YELLOW}Keeping existing database for upgrade...${NC}"
                    echo "MariaDB will auto-upgrade from ${VOLUME_MAJOR_MINOR} to ${SELECTED_MAJOR_MINOR}"
                    KEEP_EXISTING_DB=true
                    ;;
                *)
                    echo ""
                    echo "Exiting. Please backup your database before making version changes."
                    echo ""
                    echo "Start the existing MariaDB ${VOLUME_MAJOR_MINOR} server and make a verified backup"
                    echo "from that running server before proceeding."
                    exit 0
                    ;;
            esac
        elif [ -z "$VOLUME_MAJOR_MINOR" ]; then
            # Unknown version - upgrade info file missing or unreadable
            echo -e "${RED}╔══════════════════════════════════════════════════════════════════╗${NC}"
            echo -e "${RED}║              ⚠ VOLUME VERSION UNKNOWN ⚠                          ║${NC}"
            echo -e "${RED}╚══════════════════════════════════════════════════════════════════╝${NC}"
            echo ""
            echo -e "${YELLOW}Could not determine MariaDB version of the existing volume.${NC}"
            echo "Neither mariadb_upgrade_info nor mysql_upgrade_info could be read."
            echo ""
            echo "This may indicate a corrupted volume, a very old MariaDB, or a pull/run failure."
            echo "Keeping the volume without knowing its version could hide a downgrade and"
            echo "cause MariaDB ${SELECTED_MAJOR_MINOR} to fail on startup (data risk)."
            echo ""
            echo "Your options:"
            echo ""
            echo "  1) Delete existing database and install fresh (data loss, but safe)"
            echo -e "     ${RED}⚠ All data will be lost${NC} (videos metadata, users, etc.)"
            echo ""
            echo "  2) Keep existing database (at your own risk)"
            echo -e "     ${RED}⚠ MariaDB may fail to start if a downgrade is hidden${NC}"
            echo ""
            echo "  3) Exit - Investigate the volume or backup first"
            echo ""

            if [[ -z "$VOLUME_CHOICE" ]]; then
                echo -n "Select [1-3] (default: 3): "
                prompt_read VOLUME_CHOICE
                VOLUME_CHOICE=${VOLUME_CHOICE:-3}
            fi

            case $VOLUME_CHOICE in
                1)
                    echo ""
                    SETUP_VOLUME_TO_DELETE=$VOLUME_NAME
                    echo "The existing database will be deleted before MariaDB starts."
                    KEEP_EXISTING_DB=false
                    ;;
                2)
                    echo ""
                    echo -e "${YELLOW}Keeping existing database (version unknown)...${NC}"
                    echo "Will verify connection after MariaDB starts."
                    KEEP_EXISTING_DB=true
                    ;;
                *)
                    echo ""
                    echo "Exiting. Investigate the volume contents before proceeding."
                    exit 0
                    ;;
            esac
        else
            # Same version - standard flow
            echo -e "${YELLOW}You selected 'Restart installation' but a database already exists.${NC}"
            echo ""
            echo "What do you want to do with the existing database?"
            echo ""
            echo "  1) Fresh start - Delete old database (recommended for reinstall)"
            echo -e "     ${RED}⚠ All data will be lost${NC} (videos metadata, users, etc.)"
            echo ""
            echo "  2) Keep existing database (for Docker setup updates only)"
            echo "     Use this if you're just updating Docker config/versions"
            echo ""
            echo "  3) Exit - Backup database first"
            echo "     Backup command: docker run --rm -v ${VOLUME_NAME}:/backup ..."
            echo ""

            if [[ -z "$VOLUME_CHOICE" ]]; then
                echo -n "Select [1-3] (default: 3): "
                prompt_read VOLUME_CHOICE
                VOLUME_CHOICE=${VOLUME_CHOICE:-3}
            fi

            case $VOLUME_CHOICE in
                1)
                    echo ""
                    SETUP_VOLUME_TO_DELETE=$VOLUME_NAME
                    echo "The existing database will be deleted before MariaDB starts."
                    KEEP_EXISTING_DB=false
                    ;;
                2)
                    echo ""
                    echo -e "${YELLOW}Keeping existing database...${NC}"
                    echo "Will verify connection after MariaDB starts."
                    KEEP_EXISTING_DB=true
                    ;;
                *)
                    echo ""
                    echo "Exiting. Please backup your database before reinstalling."
                    echo ""
                    echo "Start the existing MariaDB ${VOLUME_MAJOR_MINOR} server and make a verified backup"
                    echo "from that running server before proceeding."
                    exit 0
                    ;;
            esac
        fi
    else
        echo "No existing database found - will create fresh installation."
        KEEP_EXISTING_DB=false
    fi
}

replace_setup_database_volume() {
    [ -n "$SETUP_VOLUME_TO_DELETE" ] || return 0
    delete_database_volume "$SETUP_VOLUME_TO_DELETE" || return 1
    if [ "${VERSION_MISMATCH:-false}" = true ] && ! set_env_value MARIADB_VERSION "$MARIADB_VERSION"; then
        echo "ERROR: the database was deleted, but MARIADB_VERSION=${MARIADB_VERSION} could not be written back to .env." >&2
        return 1
    fi
    echo "Deleted the old database volume. MariaDB will initialize a fresh database."
}

# Check the target Compose configuration before asking about existing data.
require_compose_config || exit 1
SETUP_VOLUME_TO_DELETE=""
import_require_empty_volume
if [ "$IMPORT_MODE" = true ]; then
    KEEP_EXISTING_DB=false
else
    ask_existing_volume
fi

# Record the rebuild before replacing a database that the indexes describe.
setup_note_manticore_rebuild() {
    [ "${ENABLE_MANTICORE:-false}" = true ] && [ "${KEEP_EXISTING_DB:-false}" != true ] || return 0
    set_env_value MANTICORE_REBUILD_PENDING true || exit 1
}

setup_note_manticore_rebuild

# A fresh database gets a one-time admin password. An imported database
# brings its own admin credentials: only the KVS default is rotated, by the
# check that runs once the database is up.
if [ "$KVS_ADMIN_PASSWORD_PROVIDED" != true ] &&
    [ "${KEEP_EXISTING_DB:-false}" != true ] &&
    [ "$IMPORT_MODE" != true ]; then
    KVS_ADMIN_PASSWORD=$(openssl rand -base64 30 | tr -d '/+=' | cut -c 1-32)
    KVS_ADMIN_PASSWORD_GENERATED=true
fi
export KVS_ADMIN_PASSWORD

# The saved mode and database series still describe the live site until its
# route and volume are retired. Reload other choices, including pending search
# rebuilds and PHP build bases, without reverting those three staged settings.
reload_setup_environment() {
    # shellcheck disable=SC2034  # Shield the selected values from assignments in .env.
    local MODE=$MODE COMPOSE_FILE=$COMPOSE_FILE MARIADB_VERSION=$MARIADB_VERSION
    # shellcheck source=/dev/null
    source .env
}
reload_setup_environment

# Generate passwords if still defaults
if [ "$MARIADB_ROOT_PASSWORD" = "CHANGE_ME_ROOT_PASSWORD" ]; then  # pragma: allowlist secret
    MARIADB_ROOT_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=')
    set_env_value MARIADB_ROOT_PASSWORD "$MARIADB_ROOT_PASSWORD"
    echo -e "${GREEN}Generated MariaDB root password${NC}"
fi

if [ "$MARIADB_PASSWORD" = "CHANGE_ME_KVS_PASSWORD" ]; then  # pragma: allowlist secret
    MARIADB_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=')
    set_env_value MARIADB_PASSWORD "$MARIADB_PASSWORD"
    echo -e "${GREEN}Generated MariaDB KVS password${NC}"
fi

# The KVS support access opt-out kvs-init applies; it acts on true only, and
# false (the default) leaves KVS untouched. An explicit request wins and is
# saved, so later runs and the compose files see the same value. Without one
# the value is the one the shell got from sourcing .env: the last line wins,
# and an export prefix, quotes or a trailing comment are accepted, as Compose
# accepts them. Compose reads a few lines differently: a CRLF line, which
# fails the check below, spaces around the = sign, which the shell does not
# assign, and two assignments on one line. A second reader of .env that took
# the first plain line made setup export false while Compose alone read
# true, and turned a request for true into false once .env held an export
# line.
resolve_support_access_setting() {
    if [ -n "$DISABLE_KVS_SUPPORT_ACCESS_REQUEST" ]; then
        set_env_value DISABLE_KVS_SUPPORT_ACCESS "$DISABLE_KVS_SUPPORT_ACCESS_REQUEST" || return 1
        DISABLE_KVS_SUPPORT_ACCESS=$DISABLE_KVS_SUPPORT_ACCESS_REQUEST
    fi
    DISABLE_KVS_SUPPORT_ACCESS=${DISABLE_KVS_SUPPORT_ACCESS:-false}
    case "$DISABLE_KVS_SUPPORT_ACCESS" in
        true|false) ;;
        *)
            echo -e "${RED}ERROR: DISABLE_KVS_SUPPORT_ACCESS in .env must be true or false${NC}"
            return 1
            ;;
    esac
    export DISABLE_KVS_SUPPORT_ACCESS
}
resolve_support_access_setting || exit 1


# Validate and persist both sizes before replacing any database volume.
database_configure_resources || exit 1
if [ "$IMPORT_MODE" = true ]; then
    IMPORT_DATABASE_JOBS=$(database_import_jobs "$IMPORT_DATABASE_JOBS_REQUEST") || exit 1
    echo "  Native database import connections: $IMPORT_DATABASE_JOBS (file transfers use IMPORT_TRANSFER_JOBS separately)."
fi

# The conflicts this run has to resolve. In multi mode Caddy publishes
# 80/tcp, 443/tcp and 443/udp for every site, so those are expected once it
# does; every other one, the services this stack publishes on the loopback
# included, counts as in single mode: a MariaDB already on 127.0.0.1:3306
# made "docker compose up mariadb" fail once the images were built.
port_conflicts_to_resolve() {
    local conflict
    local -a kept=()

    public_port_conflicts_exist "${1:-}" || return $?
    [ "${CADDY_PUBLISHES_PUBLIC_PORTS:-false}" = true ] || return 0
    for conflict in "${PUBLIC_PORT_CONFLICTS[@]}"; do
        case "$conflict" in
            "${PUBLIC_HTTP_ENDPOINT}/tcp" | "${PUBLIC_HTTPS_ENDPOINT}/tcp" | 443/udp) continue ;;
        esac
        kept+=("$conflict")
    done
    PUBLIC_PORT_CONFLICTS=("${kept[@]}")
    [ "${#PUBLIC_PORT_CONFLICTS[@]}" -gt 0 ]
}

# Collect consent while every container and route is still in place. A native
# service can occupy one port while this project legitimately occupies others.
check_configured_ports() {
    local container mappings expected=$'\n' retired="" protocol endpoint
    STOP_PROJECT_FOR_PORTS=false
    CADDY_PUBLISHES_PUBLIC_PORTS=false
    if [ "$MODE" = "multi" ] && caddy_publishes_required_multi_site_ports; then
        CADDY_PUBLISHES_PUBLIC_PORTS=true
        echo -e "${GREEN}Caddy already publishes the required multi-site ports${NC}"
    fi
    port_conflicts_to_resolve || {
        case $? in 1) return 0 ;; *) return 1 ;; esac
    }

    # Only manage containers from this Compose project. Name-prefix filters
    # can accidentally stop the central proxy or another KVS site.
    KVS_CONTAINERS=$(docker ps \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format '{{.Names}}') || return 1
    if [ -n "${KVS_IMPORT_PENDING_RETIREMENT:-}" ]; then
        retired=$(docker ps --filter "label=com.docker.compose.project=$RETIRE_PROJECT" --format '{{.Names}}') || return 1
    fi
    while IFS= read -r container; do
        [ -n "$container" ] || continue
        mappings=$(docker port "$container") || return 1
        while read -r protocol _ endpoint; do
            [ -n "$endpoint" ] || continue
            expected+="$endpoint/${protocol##*/}"$'\n'
        done <<< "$mappings"
    done <<< "$KVS_CONTAINERS"$'\n'"$retired"
    if port_conflicts_to_resolve "$expected"; then
        echo -e "${RED}ERROR: Configured ports are in use by another process:${NC}"
        printf '  - %s\n' "${PUBLIC_PORT_CONFLICTS[@]}"
        return 1
    elif [ "$?" -ne 1 ]; then
        return 1
    fi
    [ -n "$KVS_CONTAINERS" ] || return 0
    echo -e "${YELLOW}Existing KVS containers detected${NC}"
    docker ps \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
        --format "table {{.Names}}\t{{.Status}}" 2>/dev/null
    echo ""
    # Skip prompt if already set (headless mode)
    if [[ -z "$STOP_EXISTING" && -z "${SETUP_VOLUME_TO_DELETE:-}" ]]; then
        echo -n "Stop existing KVS containers? [Y/n]: "
        prompt_read STOP_EXISTING || return 1
    fi
    if [[ "$STOP_EXISTING" =~ ^[Nn][Oo]?$ ]]; then
        echo -e "${RED}ERROR: Cannot continue while the configured ports remain in use${NC}"
        return 1
    fi
    STOP_PROJECT_FOR_PORTS=true
}

# The primary route has been written. Check all effective contacts before
# taking down services, including when setup keeps the existing database.
# A resumed import keeps its running proxy.
check_setup_caddy_contacts() {
    local volume="${SETUP_VOLUME_TO_DELETE:-}${IMPORT_VOLUME_TO_DELETE:-}" output

    if [ "$MODE" != multi ] || [ "${RESUME_IMPORT:-false}" = true ]; then
        return 0
    fi
    # The route manager ends its refusal with the caddy-start command, which
    # is not what this run needs: its error line is shown without that hint.
    if output=$(env ACME_EMAIL="${EMAIL:-}" ./multi-site/site-manager.sh caddy-acme-check 2>&1); then
        [ -z "$output" ] || printf '%s\n' "$output"
        return 0
    fi
    printf '%s\n' "$output" | grep -vF 'site-manager.sh caddy-start' >&2 || true
    if [ -n "$volume" ]; then
        echo -e "${RED}ERROR: The setup stopped before deleting the database volume ${volume}, which was kept.${NC}" >&2
    else
        echo -e "${RED}ERROR: Setup stopped before changing the running stack.${NC}" >&2
    fi
    echo "Set EMAIL to a valid address in $PWD/.env (or pass EMAIL=<address>), or correct the site-level tls contact, then run the setup again." >&2
    return 1
}

stop_for_configured_ports() {
    local stopped=false
    local -a timeout_args=()
    if [ -n "${SETUP_VOLUME_TO_DELETE:-}${IMPORT_VOLUME_TO_DELETE:-}" ]; then
        # A volume replacement always needs a shutdown, even if the old
        # stack published different ports. Its discarded DB gets 10 seconds.
        timeout_args=(--timeout 10)
    fi
    if [ "${#timeout_args[@]}" -gt 0 ] || [ "${STOP_PROJECT_FOR_PORTS:-false}" = true ]; then
        echo "Stopping existing containers..."
        if ! docker compose down "${timeout_args[@]}"; then
            echo -e "${RED}ERROR: Could not stop this Compose project${NC}" >&2
            return 1
        fi
        stopped=true
    fi
    if [ "${STOP_PROJECT_FOR_PORTS:-false}" = true ]; then
        docker ps -q \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" 2>/dev/null | \
            xargs -r docker stop 2>/dev/null || true
        echo -e "${GREEN}Existing containers stopped${NC}"
    fi

    if port_conflicts_to_resolve; then
        if [ "$stopped" = true ]; then
            echo -e "${RED}ERROR: Configured ports are still in use after stopping this project:${NC}"
        else
            echo -e "${RED}ERROR: Configured ports are in use:${NC}"
        fi
        printf '  - %s\n' "${PUBLIC_PORT_CONFLICTS[@]}"
        if [ "$stopped" = true ]; then
            echo "The containers of ${COMPOSE_PROJECT_NAME} stay stopped: free the ports listed, then run the setup again."
        fi
        return 1
    elif [ "$?" -ne 1 ]; then
        return 1
    fi
}

# The public IPv4 address of this server, from the first lookup service
# that answers with one. Empty when none does (no internet, every service
# down or slow): the DNS check then says so instead of calling every record
# a mismatch against nothing, which exited headless runs (DNS_CHOICE=3).
public_ipv4() {
    local service
    local ip

    for service in https://api.ipify.org https://1.1.1.1/cdn-cgi/trace https://icanhazip.com; do
        ip=$(curl -fsS --connect-timeout 5 --max-time 10 "$service" 2>/dev/null |
            sed -n -E 's/^(ip=)?(([0-9]{1,3}\.){3}[0-9]{1,3})[[:space:]]*$/\2/p' | head -n 1)
        if [ -n "$ip" ]; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 1
}

# Query only a configured, non-loopback nameserver. A local stub may answer
# from the hosts file even when NSS is explicitly asked to use DNS.
dns_nameservers() {
    awk -v upstream=/run/systemd/resolve/resolv.conf '
        function nameserver(    addr) {
            if ($1 != "nameserver" || $2 !~ /^[0-9a-fA-F:.]+(%[[:alnum:]_.-]+)?$/) return
            addr = tolower($2)
            sub(/%.*/, "", addr)
            if (addr == "127.0.0.53" || addr == "127.0.0.54") stub = 1
            if (addr ~ /^127\./ || addr == "0.0.0.0" || addr ~ /^[0:]*:0*1?$/ ||
                addr ~ /^(0*:)*ffff:(127\.|7f[[:xdigit:]][[:xdigit:]]:)/) return
            if ((addr ~ /:/ || addr ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) && !seen[$2]++) {
                print $2
                direct = 1
            }
        }
        { nameserver() }
        END {
            if (stub && !direct) {
                while ((getline < upstream) > 0) nameserver()
                close(upstream)
            }
        }
    ' /etc/resolv.conf 2>/dev/null
}

dns_records() {
    local name=$1 type=$2 resolver=$3 reply
    if command -v dig >/dev/null; then
        reply=$(LC_ALL=C dig +time=2 +tries=1 +noall +comments +answer +authority "@$resolver" "$name." "$type" 2>/dev/null) || return 1
    elif command -v host >/dev/null; then
        if ! reply=$(LC_ALL=C host -v -W 2 -t "$type" "$name." "$resolver" 2>/dev/null); then
            [[ "$reply" == *'3(NXDOMAIN)'* ]]
            return
        fi
    else
        return 1
    fi

    [[ "$reply" == *'status: NXDOMAIN,'* ]] && return 0
    [[ "$reply" == *'status: NOERROR,'* ]] || return 1
    # Read only answer records. A referral can carry an address for its
    # nameserver in the additional section. A recursive negative answer
    # carries an SOA; an authoritative server may omit it for NODATA.
    awk -v type="$type" '
        /^;; flags:/ { authoritative = ($0 ~ /[ ;]aa[ ;]/) }
        /^;; .*SECTION:/ { section = $2; next }
        section == "ANSWER" && $3 == "IN" {
            if ($4 == "CNAME") alias = 1
            if ($4 == type && !seen[$5]++) { print $5; found = 1 }
        }
        section == "AUTHORITY" && $3 == "IN" {
            if ($4 == "SOA") negative = 1
            if ($4 == "NS") referral = 1
        }
        END { exit !(found || negative || (authoritative && !referral && !alias)) }
    ' <<< "$reply"
}

# Compare every upstream AAAA with all interface addresses, including
# secondary addresses. An inconclusive IPv6 check is advisory.
warn_foreign_aaaa() {
    local name=$1 resolver=$2 records addr assigned
    if ! records=$(dns_records "$name" AAAA "$resolver"); then
        echo -e "  ${YELLOW}WARNING: Cannot verify public AAAA records for $name (no conclusive answer from $resolver).${NC}"
        return 0
    fi
    while IFS= read -r addr; do
        [ -n "$addr" ] || continue
        if [[ "${addr,,}" =~ ^[0:]*:0*1?$ || "${addr,,}" =~ ^fe[89ab][0-9a-f]: ]]; then
            echo -e "  ${YELLOW}WARNING: Cannot verify public DNS for $name (local AAAA answer: $addr).${NC}"
            continue
        fi
        if ! assigned=$(ip -6 -o address show to "$addr/128" 2>/dev/null); then
            echo -e "  ${YELLOW}WARNING: AAAA for $name points to $addr; could not check local IPv6 addresses.${NC}"
        elif [ -z "$assigned" ]; then
            echo -e "  ${YELLOW}WARNING: AAAA for $name points to $addr, which is not assigned to this server. Certificate validation may fail.${NC}"
        fi
    done <<< "$records"
}

# DNS Check Function: 0 when every A record points here, 1 on an A mismatch,
# 2 when the public address or the DNS answer cannot be verified.
check_dns() {
    local name records resolver candidate status=0
    local -a nameservers
    mapfile -t nameservers < <(dns_nameservers)
    local -a names=("$DOMAIN")
    if include_www_for_domain; then names+=("www.$DOMAIN"); fi

    echo ""
    echo -e "${CYAN}Checking DNS configuration...${NC}"
    SERVER_IP=$(public_ipv4) || SERVER_IP=""
    if [ -z "$SERVER_IP" ]; then
        echo -e "  ${YELLOW}Could not determine the public IP of this server (no lookup service answered), the A records are not compared${NC}"
        status=2
    else
        echo "Server IP: $SERVER_IP"
    fi
    for name in "${names[@]}"; do
        resolver=""
        for candidate in "${nameservers[@]}"; do
            if records=$(dns_records "$name" A "$candidate"); then
                resolver=$candidate
                break
            fi
        done
        if [ -z "$resolver" ]; then
            echo -e "  ${YELLOW}WARNING: Cannot verify public DNS for $name (no conclusive answer from a non-loopback nameserver using dig or host).${NC}"
            [ "$status" -ne 0 ] || status=2
            continue
        fi
        warn_foreign_aaaa "$name" "$resolver"
        # A synthesized local address cannot establish a public mismatch.
        if [[ "$records" =~ (^|$'\n')(127\.|169\.254\.|0\.0\.0\.0($|$'\n')) ]]; then
            echo -e "  ${YELLOW}WARNING: Cannot verify public DNS for $name (local A answer: ${records//$'\n'/, }).${NC}"
            [ "$status" -ne 0 ] || status=2
            continue
        fi
        records=${records//$'\n'/, }
        if [ -z "$records" ]; then
            echo -e "  $name: ${RED}MISMATCH${NC} -> no A record"
            status=1
        elif [ -z "$SERVER_IP" ]; then
            echo "  $name -> $records"
        elif [ "$records" = "$SERVER_IP" ]; then
            echo -e "  $name: ${GREEN}OK${NC} -> $records"
        else
            echo -e "  $name: ${RED}MISMATCH${NC} -> $records (expected: $SERVER_IP)"
            status=1
        fi
    done
    return "$status"
}

# DNS Check with retry loop. The check answers with its status, so it
# runs as a condition: a plain call under set -e ended the setup on the
# first mismatch, before the choice to continue (a first pass always runs
# while the DNS still points at the old server).
#
# DNS_CHOICE given beforehand (headless runs, or exported) answers every
# mismatch: 2 goes on, 3 exits, and 1 checks again DNS_RETRY_ATTEMPTS times
# (10), DNS_RETRY_DELAY seconds apart (30), then stops the setup. Any other
# value is refused by validate_dns_settings, which also sets both counts:
# at the start, before anything changes, and once more here, since .env has
# been sourced several times since then and a line added to it by hand
# would override the checked values. A retry used to run again at once and
# for ever, with an unknown value as with 1: thousands of lookups a minute,
# and no end.
validate_dns_settings || exit 1
dns_retries_left=$DNS_RETRY_ATTEMPTS
dns_retry_delay=$DNS_RETRY_DELAY
while true; do
    if check_dns; then
        dns_status=0
    else
        dns_status=$?
    fi
    if [ "$dns_status" -eq 0 ]; then
        echo -e "${GREEN}DNS configuration OK (A records)${NC}"
        break
    elif [ "$dns_status" -eq 2 ]; then
        echo -e "${YELLOW}DNS check skipped: the certificate step will show whether the records point here${NC}"
        break
    else
        echo ""
        echo -e "${RED}DNS not configured correctly!${NC}"
        echo "Please configure your DNS records:"
        echo "  - A record for $DOMAIN -> ${SERVER_IP:-your public IPv4 address}"
        if include_www_for_domain; then
            echo "  - A record for www.$DOMAIN -> ${SERVER_IP:-your public IPv4 address}"
        fi
        echo ""
        echo "Options:"
        echo "  1) Retry DNS check"
        echo "  2) Continue anyway (SSL will fail)"
        echo "  3) Exit"
        # DNS_CHOICE set beforehand (headless mode) answers every time. The
        # question is asked again after a retry that still mismatches and
        # after an answer it does not know: it once kept the first answer
        # and looped on it without asking.
        dns_answer=$DNS_CHOICE
        if [[ -z "$dns_answer" ]]; then
            echo -n "Select [1-3]: "
            prompt_read dns_answer
        fi
        case $dns_answer in
            1)
                # Someone at the terminal retries when they choose to; a
                # DNS_CHOICE given beforehand waits between bounded retries.
                if [[ -n "$DNS_CHOICE" ]]; then
                    if (( dns_retries_left == 0 )); then
                        echo -e "${RED}ERROR: the DNS records still do not point to this server after the retries of DNS_CHOICE=1. Run the setup again once they do, or set DNS_CHOICE=2 to continue anyway.${NC}" >&2
                        exit 1
                    fi
                    dns_retries_left=$((dns_retries_left - 1))
                    echo "Checking the DNS again in ${dns_retry_delay}s (DNS_CHOICE=1, ${dns_retries_left} retries left after this one)..."
                    sleep "$dns_retry_delay"
                fi
                continue
                ;;
            2) echo "Continuing without valid DNS..."; break ;;
            3) exit 1 ;;
            *) continue ;;
        esac
    fi
done

IMPORT_DATABASE_FORMAT=$IMPORT_DATABASE_FORMAT_REQUEST
import_fetch_source
import_ensure_nginx_rewrites

# Show progress header
progress_header "KVS Docker Setup" "Building and deploying containers"

# Generate dhparam only when a complete, valid one is not already there.
# An interrupted run (Ctrl-C, an OOM kill, a failed step) could leave a 0-byte
# or truncated file, depending on when the openssl in use creates its output,
# and the old "[ ! -f ]" guard kept it; nginx then refused to start
# ("PEM_read_bio_DHparams ... no start line"). Require a regular, non-empty
# file that passes openssl's own check, and generate through a temporary file
# that is moved into place only once it is complete, so a failure never
# leaves a partial file behind.
progress_bar "Generating DH parameters"
if [ -f nginx/dhparam.pem ] && [ -s nginx/dhparam.pem ] &&
    openssl dhparam -check -noout -in nginx/dhparam.pem >/dev/null 2>&1; then
    echo -e "  ${GREEN}✓${NC} DH parameters already exist"
else
    # Docker bind-mounts this path as a file; started while it was missing,
    # it leaves an empty directory there. Remove that one; anything else that
    # is a directory stops the run instead of receiving the file.
    if [ -d nginx/dhparam.pem ] && [ ! -L nginx/dhparam.pem ] &&
        ! rmdir nginx/dhparam.pem 2>/dev/null; then
        echo -e "${RED}ERROR: nginx/dhparam.pem is a directory that is not empty. Move it away and run the setup again.${NC}"
        exit 1
    fi
    rm -f nginx/dhparam.pem.tmp
    # The $1/$2 are the inner sh -c positional parameters, expanded there and
    # not by this shell, so the single quotes are intentional. mv -T never
    # moves the file into a directory that took the name since.
    # shellcheck disable=SC2016
    run_step "Generating DH parameters (this may take a while)" \
        sh -c 'openssl dhparam -out "$1.tmp" "$2" && mv -fT "$1.tmp" "$1"' sh nginx/dhparam.pem 2048
fi

# Create SSL directory structure (certificates will be generated later)
mkdir -p "nginx/ssl/${DOMAIN}"

# The services Compose builds on this stack among the named ones and those
# they depend on, one a line. On a stack kvsctl installed a release on,
# docker-compose.release.yml pins the image of each service the release
# builds and clears its build section ("build: !reset null"): Compose
# builds none of them, and asking it to only warns that there is nothing
# to build. A configuration Compose cannot read keeps all the named ones:
# the build then says why.
compose_services_to_build() {
    local config

    if ! config=$(docker compose config "$@" 2>/dev/null); then
        printf '%s\n' "$@"
        return 0
    fi
    awk '
        /^[^ ]/ { services = ($0 == "services:"); service = ""; next }
        services && /^  [^ #]/ { service = substr($0, 3); sub(/:$/, "", service); next }
        service != "" && /^    build:/ { print service }
    ' <<< "$config"
}

# Step 1: Build images, those Compose builds here: all of them on a
# checkout, none on a stack that runs the images of a release, which says
# so instead.
# shellcheck disable=SC2086  # Intentional word splitting for optional --no-cache flag
setup_build_images() {
    local -a targets built rest=()
    local service

    targets=(php-fpm cron nginx kvs-init)
    if [ "${ENABLE_MANTICORE:-false}" = "true" ]; then
        targets+=(manticore)
    fi
    mapfile -t built < <(compose_services_to_build "${targets[@]}")

    progress_bar "Building PHP-FPM container"
    if [[ " ${built[*]} " != *" php-fpm "* ]]; then
        echo -e "  ${GREEN}✓${NC} PHP-FPM container: its image is pinned, nothing to build"
    elif ! run_step "Building PHP-FPM container" docker compose build $DOCKER_BUILD_FLAGS php-fpm; then
        echo -e "${RED}Docker build failed${NC}"
        echo -e "${YELLOW}If error mentions 'parent snapshot does not exist', run:${NC}"
        echo "  docker builder prune -af"
        echo "Then re-run this script."
        exit 1
    fi

    progress_bar "Building Cron container"
    if [[ " ${built[*]} " != *" cron "* ]]; then
        echo -e "  ${GREEN}✓${NC} Cron container: its image is pinned, nothing to build"
    else
        run_step "Building Cron container" docker compose build $DOCKER_BUILD_FLAGS cron
    fi

    progress_bar "Building Nginx and initialization containers"
    for service in "${targets[@]:2}"; do
        if [[ " ${built[*]} " == *" ${service} "* ]]; then
            rest+=("$service")
        fi
    done
    if [ "${#rest[@]}" -eq 0 ]; then
        echo -e "  ${GREEN}✓${NC} Nginx and initialization containers: their images are pinned, nothing to build"
    else
        run_step "Building Nginx and initialization containers" \
            docker compose build $DOCKER_BUILD_FLAGS "${rest[@]}"
    fi
}
setup_build_images

if [ "${DEV_SSL_INTELLIGENT:-false}" = true ]; then
    echo ""
    echo "🔍 Dev mode: Checking for existing SSL certificate..."

    # The certificate volume is shared with the single-site model. Its probe
    # can run before a new multi-site installation creates the Caddy network.
    if COMPOSE_FILE=$(compose_files_for single) nginx_has_public_certificate public volume; then
        SSL_PROVIDER="letsencrypt"
        echo -e "  ${GREEN}✓${NC} Found a valid non-self-signed certificate - reusing it"
    else
        case $? in
            42) echo -e "  ${YELLOW}✓${NC} No valid public certificate - using self-signed TLS" ;;
            43) echo "  No certificate pair yet - using self-signed TLS" ;;
            *) echo "ERROR: Could not inspect the Nginx certificate volume." >&2; exit 1 ;;
        esac
        SSL_PROVIDER="selfsigned"
    fi
    export SSL_PROVIDER
    if [ "$SSL_PROVIDER" != selfsigned ]; then
        case ${EMAIL:-} in ''|admin@example.com) EMAIL=${KVS_EMAIL:-} ;; esac
        if ! validate_email "$EMAIL" || [ "$EMAIL" = admin@example.com ]; then
            echo "ERROR: A valid EMAIL is required for public certificates." >&2
            exit 1
        fi
        set_env_value EMAIL "$EMAIL" || exit 1
    fi
    select_project_https_port || exit 1
    configure_direct_tls_profile settings || exit 1
fi
require_compose_config || exit 1

# Create bind mount directory
mkdir -p /var/www/"$DOMAIN"
chown 1000:1000 /var/www/"$DOMAIN"

# Step 2: Start infrastructure services
# The MariaDB image replays the *.sql, *.sql.gz, *.sql.xz and *.sql.zst
# files of mariadb/init when it initializes an empty volume, inside the
# database named in .env: an imported dump goes there, prepared for the
# container and readable by the database user of the image.
import_stage_dump() {
    local target inspection="" directory_mode=750 file_mode=640

    [ "$IMPORT_MODE" = true ] || return 0
    if import_is_native_dump "$IMPORT_DB_DUMP" && ! import_native_target_supported; then
        echo "ERROR: native directory import requires MariaDB 11.8 or newer on the destination" >&2
        exit 1
    fi
    mkdir -p mariadb/init || exit 1
    # The staged dump is the whole source database, including admin password
    # hashes and user emails, and it stays here until the import finishes (so
    # indefinitely when it fails or waits for --resume-import). Keep it out of
    # reach of other local users while the MariaDB image, which drops to its
    # mysql user, uid 999, before replaying it, can still read it. Root keeps
    # the files and group 999 may only read them: the host account that has
    # uid 999 must not be able to rewrite the SQL replayed as the database
    # root, or add a script the entrypoint sources. Where the group cannot be
    # set, everything stays readable, since a directory the image cannot list
    # stops MariaDB at start.
    if ! chown 0:999 mariadb/init 2>/dev/null; then
        directory_mode=755 file_mode=644
        echo -e "  ${YELLOW}WARNING: mariadb/init could not be given to group 999, the database user of the MariaDB image; the staged dump stays readable by other local users${NC}"
    fi
    chmod "$directory_mode" mariadb/init || exit 1
    rm -rf -- mariadb/init/10-kvs-import-native
    find mariadb/init -maxdepth 1 -type f -name '*kvs-import*' -delete
    IMPORT_TOKEN="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    if import_is_native_dump "$IMPORT_DB_DUMP"; then
        IMPORT_NATIVE_STAGE=mariadb/init/10-kvs-import-native
        echo "  Preparing native MariaDB data files ($IMPORT_DATABASE_JOBS import connections)..."
        if ! native_import_prepare "$IMPORT_DB_DUMP" "$IMPORT_TABLES_PREFIX" "$IMPORT_SITE_VERSION" \
            "$IMPORT_OLD_PATH" /var/www/kvs "$IMPORT_NATIVE_STAGE" "$IMPORT_TOKEN" "$DOMAIN" "$IMPORT_DATABASE_JOBS"; then
            echo "ERROR: could not prepare the native database import" >&2
            exit 1
        fi
        IMPORT_STAGED_DUMP="${IMPORT_NATIVE_STAGE}.sh"
        return 0
    fi
    if command -v zstd >/dev/null 2>&1; then
        target=mariadb/init/10-kvs-import.sql.zst
    else
        target=mariadb/init/10-kvs-import.sql
    fi
    echo "  Preparing the database dump for MariaDB..."
    if [ -n "$IMPORT_DUMP_IDENTITY" ] && [ "$(import_dump_identity "$IMPORT_DB_DUMP")" = "$IMPORT_DUMP_IDENTITY" ]; then
        inspection=$IMPORT_DUMP_INFO
    fi
    if ! import_prepare_dump "$IMPORT_DB_DUMP" "$IMPORT_TABLES_PREFIX" "$IMPORT_SITE_VERSION" "$IMPORT_OLD_PATH" /var/www/kvs "$target" "$IMPORT_TOKEN" "$inspection" >/dev/null; then
        echo -e "${RED}ERROR: could not prepare $IMPORT_DB_DUMP${NC}"
        exit 1
    fi
    if [ "$file_mode" = 640 ]; then
        chown 0:999 "$target" || exit 1
    fi
    chmod "$file_mode" "$target" || exit 1
    IMPORT_STAGED_DUMP=$target
    echo -e "  ${GREEN}✓${NC} Dump staged in $target"
}

# Replace an explicitly selected old volume only after the full input has
# been prepared and validated, including native payload checksums and schema.
import_replace_database_volume() {
    [ "$IMPORT_MODE" = true ] || return 0
    remove_env_value KVS_IMPORT_COMPLETED || exit 1
    unset KVS_IMPORT_COMPLETED
    if [ -n "$IMPORT_VOLUME_TO_DELETE" ]; then
        echo -e "  ${YELLOW}Deleting the database volume $IMPORT_VOLUME_TO_DELETE...${NC}"
        delete_database_volume "$IMPORT_VOLUME_TO_DELETE" || exit 1
        IMPORT_VOLUME_TO_DELETE=""
    fi
}

# The imported site in the bind-mounted directory, while MariaDB replays
# the dump; a site directory was copied before the build. Not a run_step:
# with gum, run_step executes its command in a separate shell where
# functions do not exist.
import_place_site_files() {
    [ "$IMPORT_MODE" = true ] && [ "$IMPORT_SOURCE" != directory ] || return 0
    echo "  Placing the imported site files..."
    if ! import_place_site "$IMPORT_SITE_DIR" "/var/www/$DOMAIN"; then
        echo -e "${RED}ERROR: could not place the site files${NC}"
        exit 1
    fi
}

# The dump ends with a marker row; without it MariaDB initialized from a
# dump that failed part way (the image restarts and serves what it has).
import_verify_database() {
    local marker

    [ "$IMPORT_MODE" = true ] || return 0
    marker=$(run_root_mariadb -u root "$DOMAIN" -N -e \
        "SELECT value FROM ${IMPORT_TABLES_PREFIX}options WHERE variable='KVS_INSTALL_IMPORT';" 2>/dev/null | tr -d '\r')
    if [ "$marker" != "$IMPORT_TOKEN" ]; then
        echo -e "${RED}ERROR: the database import did not complete (completion marker ${marker:-missing}).${NC}"
        echo "Check: docker compose logs mariadb"
        echo "Then run the import again with VOLUME_CHOICE=1 so the partial volume is replaced."
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Database imported ($IMPORT_DUMP_TABLES tables in the dump)"
}

import_stage_dump
import_record_transfers || exit 1

# Resolve conflicts and collect consent while the old route, containers and
# volumes are intact. Recheck live sockets once their owners have stopped.
retirement_validate_ready || exit 1
check_configured_ports || exit 1
MODE=$PREVIOUS_MODE
configure_mode || exit $?
if [ "$MODE" = multi ]; then prepare_multi_site_proxy || exit 1; fi
check_setup_caddy_contacts || exit 1
docker stop "${SITE_PREFIX}-$unused_cache" >/dev/null 2>&1 || true
docker rm "${SITE_PREFIX}-$unused_cache" >/dev/null 2>&1 || true
if [ "$ENABLE_MANTICORE" != true ]; then
    docker stop "${SITE_PREFIX}-manticore" >/dev/null 2>&1 || true
    docker rm "${SITE_PREFIX}-manticore" >/dev/null 2>&1 || true
fi
retirement_finish || exit 1
stop_for_configured_ports || exit 1
# Open firewall ports if ufw is active
if command -v ufw >/dev/null 2>&1 && ufw status | grep "Status: active" >/dev/null; then
    echo -e "${CYAN}Opening configured public firewall ports...${NC}"
    ufw allow "${PUBLIC_HTTP_PORT}/tcp" >/dev/null 2>&1
    if [ "$PUBLIC_HTTPS_PORT" != "$PUBLIC_HTTP_PORT" ]; then
        ufw allow "${PUBLIC_HTTPS_PORT}/tcp" >/dev/null 2>&1
    fi
    if [ "$MODE" = "multi" ]; then
        ufw allow 443/udp >/dev/null 2>&1
    fi
    echo -e "${GREEN}Firewall ports opened${NC}"
fi

progress_bar "Starting MariaDB"
replace_setup_database_volume || exit 1
import_replace_database_volume
# kvs-init clears KVS's cron locks and its cron registration
# (40-configure-database.sh), and MariaDB restarts under whatever is
# running: a cron.php in progress must see neither. Keeping the database
# stops nothing, and setup stops this project for a port conflict only when it
# sees one of its published ports listening: with Docker's userland proxy
# off, for instance, it sees none.
# setup_start_cron starts cron again at the end; a run that fails before
# says that cron is stopped (setup_cron_stopped_notice).
run_step "Stopping cron" docker compose stop cron
SETUP_CRON_STOPPED=true
setup_add_exit_trap setup_cron_stopped_notice
run_step "Starting MariaDB" docker compose up -d --force-recreate mariadb
import_place_site_files

# The temporary socket-only server loads the dump before TCP is ready.
# Report real activity while keeping the completion-marker verification.
if [ "$IMPORT_MODE" = true ]; then
    MARIADB_WAIT_SECONDS=${MARIADB_WAIT_SECONDS:-0}
else
    MARIADB_WAIT_SECONDS=${MARIADB_WAIT_SECONDS:-180}
fi
database_wait_ready "$MARIADB_WAIT_SECONDS" || exit 1
database_verify_running_resources || exit 1

import_verify_database
else
    setup_resume_import
    PROGRESS_TOTAL=7
    if [ "$MODE" = multi ]; then
        PROGRESS_TOTAL=8
    fi
fi

# Both a completed replay and a verified resume reach this point.
import_report_events() {
    local events
    [ "$IMPORT_MODE" = true ] || return 0
    # The events of the old database came along, but the MariaDB of the
    # stack keeps the server's default event scheduler, off: they exist and
    # do not run until it is turned on.
    events=$(run_root_mariadb -u root "$DOMAIN" -N -e \
        "SELECT COUNT(*) FROM information_schema.events WHERE event_schema = DATABASE() AND status = 'ENABLED' AND @@event_scheduler <> 'ON';" 2>/dev/null | tr -d '\r') || events=""
    if [[ "$events" =~ ^[1-9][0-9]*$ ]]; then
        echo -e "  ${YELLOW}The database holds $events enabled events, which do not run while the event scheduler of MariaDB is off, its default here; the README says how to turn it on${NC}"
    fi
}
import_report_events

# Prints the login of the primary KVS admin account when it will hold the
# archive default password at kvs-init, nothing when it will not. The account
# is user_id 1 whatever its login, the one 35-harden-admin-users.sh refuses to
# leave on the default: a site whose owner renamed it but kept the archive
# password needs a new one as well. A database without any table yet (a first
# run stopped before kvs-init) is the one 30-import-database.sh seeds, with
# the archive's admin account and default password, so it needs one too.
# Fails when MariaDB cannot answer, or when the database has tables but no
# admin table under this prefix: kvs-init would stop on it anyway, and a
# password planned for a table read under the wrong prefix would replace a
# hardened one.
setup_default_admin_login() {
    local table_count

    table_count=$(run_root_mariadb -u root -N -e \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DOMAIN}';") ||
        return 1
    table_count=${table_count//[[:space:]]/}
    case "$table_count" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$table_count" -eq 0 ]; then
        printf '%s\n' admin
        return 0
    fi
    run_root_mariadb -u root "$DOMAIN" -N -e \
        "SELECT login FROM ${TABLES_PREFIX:-ktvs_}admin_users WHERE user_id=1 AND pass=MD5(CONCAT('pass:',MD5('123')));"
}

# Older installations may still contain the archive's default admin account.
# Rotate it during this run without changing an already-hardened credential,
# and remember the login the one-time password belongs to.
setup_plan_admin_password() {
    local login

    [ -z "${KVS_ADMIN_PASSWORD:-}" ] || return 0
    if ! login=$(setup_default_admin_login); then
        echo -e "${RED}ERROR: could not check whether the primary KVS admin account (user_id 1) still has the archive default password${NC}"
        echo "    Debug: tail -50 $DEBUG_LOG"
        return 1
    fi
    [ -n "$login" ] || return 0
    KVS_ADMIN_LOGIN=$login
    KVS_ADMIN_PASSWORD=$(openssl rand -base64 30 | tr -d '/+=' | cut -c 1-32)
    KVS_ADMIN_PASSWORD_GENERATED=true
    export KVS_ADMIN_PASSWORD
}

KVS_ADMIN_LOGIN="admin"
setup_plan_admin_password || exit 1

# The MariaDB image creates the database and user named in .env only when it
# initializes an empty volume. A volume initialized for another domain keeps
# that domain's schema and user, and kvs-init later fails with an opaque
# connection error. Explain the mismatch here, while the fix is still cheap.
verify_existing_database_domain() {
    local schema_count
    local user_count

    if ! schema_count=$(run_root_mariadb -u root -N -e \
            "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${DOMAIN}';" \
            2>/dev/null) ||
        ! user_count=$(run_root_mariadb -u root -N -e \
            "SELECT COUNT(*) FROM mysql.user WHERE user='${DOMAIN}';" \
            2>/dev/null); then
        echo -e "${YELLOW}Could not verify that the existing database belongs to ${DOMAIN}${NC}"
        return 0
    fi
    schema_count=${schema_count//[[:space:]]/}
    user_count=${user_count//[[:space:]]/}
    if [ "$schema_count" = "1" ] && [ "$user_count" = "1" ]; then
        echo -e "${GREEN}✓ Database and user for ${DOMAIN} are present${NC}"
        return 0
    fi

    echo -e "${RED}✗ The existing database volume was initialized for another domain${NC}"
    echo ""
    echo "MariaDB creates the ${DOMAIN} database and user only when it initializes"
    echo "an empty volume. This volume already belongs to a different site, so the"
    echo "KVS initialization would fail with a connection error."
    echo ""
    echo "Please either:"
    echo "  1. Restore the original DOMAIN in .env"
    echo "  2. Re-run setup and choose 'Delete old database' to start ${DOMAIN} from scratch"
    echo "  3. Create the ${DOMAIN} database and user in MariaDB before re-running setup"
    return 1
}

# Verify credentials if keeping existing database
if [ "${KEEP_EXISTING_DB:-false}" = "true" ]; then
    echo ""
    echo -e "${CYAN}Verifying existing database connection...${NC}"
    if run_root_mariadb -u root -e "SELECT 1" > /dev/null 2>&1; then
        echo -e "${GREEN}✓ Connection successful - using existing database${NC}"
    else
        echo -e "${RED}✗ Cannot connect with saved credentials${NC}"
        echo ""
        echo "The database exists but your .env credentials don't work."
        echo "This can happen if:"
        echo "  • Passwords were changed manually"
        echo "  • .env was reset but volume kept"
        echo "  • Database is corrupted"
        echo ""
        echo "Please either:"
        echo "  1. Restore correct passwords to .env"
        echo "  2. Re-run setup and choose 'Delete old database'"
        echo "  3. Manually reset password in MariaDB container"
        exit 1
    fi
    verify_existing_database_domain || exit $?
fi

if [ "$RESUME_IMPORT" = true ]; then
    setup_resume_require_init_image || exit 1
fi

# Step 3: Initialize phpMyAdmin and KVS
progress_bar "Initializing phpMyAdmin"
run_step "Initializing phpMyAdmin" \
    docker compose --profile setup run --rm --no-deps "${SETUP_RUN_FLAGS[@]}" phpmyadmin-init

if [ "${KEEP_EXISTING_DB:-false}" = "true" ]; then
    echo -e "${YELLOW}Note: Keeping existing database - KVS settings will be updated but data preserved${NC}"
fi

import_count_rows() (
    local heartbeat_pid=''
    trap 'if [ -n "$heartbeat_pid" ]; then kill "$heartbeat_pid" 2>/dev/null || true; wait "$heartbeat_pid" 2>/dev/null || true; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    database_progress_heartbeat "$SECONDS" "import row counts are still running" &
    heartbeat_pid=$!
    run_root_mariadb -u root -N "$DOMAIN" -e "$1"
)

# Record the import in .env, drop the staged dump and write the row counts
# of every table so they can be compared with the old server.
import_finish() {
    local report table_list table_name query rows completed_at receipt_line

    [ "$IMPORT_MODE" = true ] || return 0
    import_protect_supplied_dump "${IMPORT_OPERATOR_DUMP:-}" || exit 1
    import_remove_transfers validate || exit 1
    report="$LOG_DIR/import-rows.txt"
    echo "  MariaDB: listing imported tables for row-count verification..."
    if ! table_list=$(run_root_mariadb -u root -N -e \
        "SELECT table_name FROM information_schema.tables WHERE table_schema='$DOMAIN' ORDER BY table_name;"); then
        echo -e "${RED}ERROR: could not list the imported tables${NC}"
        exit 1
    fi
    table_list=${table_list//$'\r'/}
    query=""
    while IFS= read -r table_name; do
        [ -n "$table_name" ] || continue
        query="${query:+$query UNION ALL }SELECT '${table_name}', COUNT(*) FROM \`${table_name}\`"
    done <<< "$table_list"
    echo "  MariaDB: Counting imported rows in every table. Large databases can take several minutes; status is reported every 5 seconds."
    if ! rows=$(import_count_rows "${query};"); then
        echo -e "${RED}ERROR: could not count the imported rows; the completion marker and staged dump are preserved.${NC}"
        exit 1
    fi
    {
        echo "# Rows per table after the import of $IMPORT_SITE_DIR with $IMPORT_DB_DUMP, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "# Run the same SELECT COUNT(*) per table on the old server to compare."
        printf '%s\n' "$rows" | tr -d '\r'
    } > "$report" || {
        echo -e "${RED}ERROR: could not count the imported rows${NC}"
        exit 1
    }
    completed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    echo "  Saving the import report and completion receipt..."
    set_env_value KVS_IMPORT_COMPLETED "$completed_at" || exit 1
    # The writer appends the assignment and preserves an explicit export.
    if ! receipt_line=$(tail -n 1 .env) ||
        [ "${receipt_line#export }" != "KVS_IMPORT_COMPLETED=$completed_at" ]; then
        echo "ERROR: the import completion receipt was not persisted; the marker and staged dump are preserved." >&2
        exit 1
    fi
    KVS_IMPORT_COMPLETED=$completed_at
    if ! run_root_mariadb -u root "$DOMAIN" -e "DELETE FROM ${IMPORT_TABLES_PREFIX}options WHERE variable='KVS_INSTALL_IMPORT';"; then
        echo "ERROR: the import receipt was saved. Restore database access and rerun setup without an import source to finish cleanup." >&2
        exit 1
    fi
    echo "  Removing temporary import files..."
    if [ -n "$IMPORT_STAGED_DUMP" ]; then rm -f -- "$IMPORT_STAGED_DUMP" || exit 1; fi
    if [ -n "$IMPORT_NATIVE_STAGE" ]; then rm -rf -- "$IMPORT_NATIVE_STAGE" || exit 1; fi
    import_remove_transfers || exit 1
    echo -e "  ${GREEN}✓${NC} Import complete: $(grep -c -v '^#' "$report") tables, row counts in $report"
}

# The removed cgroups the kernel has not freed yet, before the init walks
# every file of an imported site in a container removed when it ends: the
# check at the end of the setup compares with it (lib/import.sh).
IMPORT_WRITEBACK_DYING=""
if [ "$IMPORT_MODE" = true ] && declare -F import_writeback_dying >/dev/null; then
    IMPORT_WRITEBACK_DYING=$(import_writeback_dying) || IMPORT_WRITEBACK_DYING=""
fi

# announce_generated_admin_password shows the one-time admin password of a
# fresh install. It prints nothing for a supplied or a kept password. The
# setup keeps no copy, but kvs-install.sh logs everything it prints and
# passes that log in KVS_INSTALL_LOG. The installer makes its log readable
# by root only when the log is a regular file; a path that is a symbolic
# link, or no regular file, keeps the mode the operator gave what it points
# at. The log is called private only when it is a regular file, not a link,
# with no permission for the group or others.
announce_generated_admin_password() {
    local log=${KVS_INSTALL_LOG:-} mode=""

    if [ "${KVS_ADMIN_PASSWORD_GENERATED:-false}" != true ]; then
        return 0
    fi
    echo -e "  ${CYAN}Admin login:${NC} ${KVS_ADMIN_LOGIN:-admin}"
    echo -e "  ${CYAN}One-time admin password:${NC} $KVS_ADMIN_PASSWORD"
    if [ -n "$log" ] && [ -f "$log" ] && [ ! -L "$log" ] && mode=$(stat -c %a -- "$log" 2>/dev/null) &&
        [[ $mode =~ ^[0-7]+$ ]] && (( (8#$mode & 8#077) == 0 )); then
        echo -e "  ${YELLOW}Save it now. It is set during initialization and is not written to .env; the installer log ${log}, readable by root only, keeps it.${NC}"
    elif [ -n "$log" ]; then
        echo -e "  ${YELLOW}Save it now. It is set during initialization and is not written to .env; the installer writes what is shown here to ${log}.${NC}"
    else
        echo -e "  ${YELLOW}Save it now. It is set during initialization and is not written to .env or the setup log.${NC}"
    fi
}

# Show the one-time password before kvs-init runs. 35-harden sets it early,
# but a later init script that fails (80-manticore when its sources are
# unreachable, for instance) ends the setup under set -e before any line
# after the run_step, and a password shown only on success would be lost
# with no way to recover it. A supplied password is not at risk, so it
# stays a confirmation after a successful run.
announce_generated_admin_password

progress_bar "Initializing KVS"
run_step "Initializing KVS" \
    docker compose --profile setup run --rm --no-deps "${SETUP_RUN_FLAGS[@]}" kvs-init
if [ "$KVS_ADMIN_PASSWORD_PROVIDED" = true ]; then
    echo -e "  ${GREEN}The password supplied through KVS_ADMIN_PASSWORD was applied.${NC}"
fi
unset KVS_ADMIN_PASSWORD

# Step 4: Configure KVS disk space limit
progress_bar "Configuring disk space limit"
configure_disk_space_limit

# Step 5: Start nginx and get certificate
progress_bar "Starting Nginx"
if [ "$RESUME_IMPORT" = true ]; then
    run_step "Starting PHP-FPM" docker compose up -d --no-deps --no-recreate --no-build --pull missing php-fpm
    run_step "Starting Nginx" docker compose up -d --no-deps --no-recreate --no-build --pull missing nginx
else
    run_step "Starting Nginx" docker compose up -d --force-recreate nginx
fi

# Routes can change after the pre-shutdown check. If a new public route
# has no usable contact, finish bringing the stack back and report how to
# restart Caddy. A resumed import keeps its running proxy.
SETUP_CADDY_EMAIL_MISSING=false
if [ "$MODE" = "multi" ]; then
    progress_bar "Starting Caddy"
    if [ "$RESUME_IMPORT" = true ]; then
        (cd multi-site && env ACME_EMAIL="${EMAIL:-}" \
            docker compose -p multi-site -f docker-compose.caddy.yml up -d --no-deps --no-recreate --no-build --pull missing caddy)
    elif ! env ACME_EMAIL="${EMAIL:-}" ./multi-site/site-manager.sh caddy-acme-check; then
        SETUP_CADDY_EMAIL_MISSING=true
        echo -e "${YELLOW}WARNING: Caddy was not started or recreated: a public route has no usable ACME contact. The setup goes on and ends with an error.${NC}"
    else
        run_step "Starting Caddy reverse proxy" \
            env KVS_SITE_LOCKS_INHERITED=1 ACME_EMAIL="${EMAIL:-}" \
            ./multi-site/site-manager.sh caddy-start
    fi
fi

# SSL Certificate based on SSL_PROVIDER
SSL_PROVIDER="${SSL_PROVIDER:-letsencrypt}"

get_configured_acme_api() {
    docker compose exec -T acme sh -c '
        domain=$1
        config_file="/acme.sh/${domain}_ecc/${domain}.conf"
        if [ ! -e "$config_file" ]; then
            printf "%s\n" __KVS_ABSENT__
            exit 0
        fi
        [ -f "$config_file" ] && [ -r "$config_file" ] || exit 1
        api=$(sed -n "s/^Le_API=//p" "$config_file" | tail -n 1)
        [ -n "$api" ] || {
            printf "%s\n" __KVS_UNKNOWN__
            exit 0
        }
        single_quote=$(printf "\047")
        api=${api#"$single_quote"}
        api=${api%"$single_quote"}
        api=${api#\"}
        api=${api%\"}
        printf "%s\n" "$api"
    ' sh "$DOMAIN"
}

acme_api_matches_provider() {
    local api="$1"

    case "$SSL_PROVIDER:$api" in
        letsencrypt:*letsencrypt*) return 0 ;;
        zerossl:*zerossl*) return 0 ;;
        *) return 1 ;;
    esac
}

# acme.sh --install-cert writes the new pair over the one Nginx serves,
# key first. Saving that pair first lets a rejected or half-written
# install be undone, so Nginx keeps (and reloads) the certificate it had.
# The copy stays inside the acme container, never in the volume or on the
# host, and is removed once the new certificate is in place.
setup_certificate_pair() {
    # shellcheck disable=SC2016  # Expanded inside the container.
    docker compose exec -T acme sh -c '
        set -eu
        umask 077
        action=$1 live=$2 saved=$3
        case "$action" in
            save)
                rm -rf "$saved"
                mkdir -p "$saved"
                for name in cert.pem key.pem; do
                    if [ -e "$live/$name" ]; then cp -p "$live/$name" "$saved/$name"; fi
                done
                : > "$saved/.complete"
                ;;
            restore)
                [ -e "$saved/.complete" ] || exit 1
                for name in key.pem cert.pem; do
                    if [ -e "$saved/$name" ]; then
                        cp -p "$saved/$name" "$live/.$name.previous"
                        mv -f "$live/.$name.previous" "$live/$name"
                    else
                        rm -f "$live/$name"
                    fi
                done
                rm -rf "$saved"
                ;;
            discard) rm -rf "$saved" ;;
            *) exit 2 ;;
        esac
    ' sh "$1" "/etc/nginx/ssl/${DOMAIN}" /tmp/kvs-setup-previous-certificate </dev/null
}

# Puts back the pair saved before --install-cert after the new one was
# rejected; SETUP_ACME_PAIR_LOST says whether that failed.
setup_restore_certificate_pair() {
    if setup_certificate_pair restore; then
        echo "  The certificate Nginx had is back in /etc/nginx/ssl/${DOMAIN}"
    else
        SETUP_ACME_PAIR_LOST=true
        echo -e "${RED}Could not put back the certificate Nginx had in /etc/nginx/ssl/${DOMAIN}${NC}"
    fi
}

configure_direct_acme_certificate() {
    local acme_output
    local acme_status=0
    local configured_acme_api
    local certificate_status=0
    local force_issuance=false
    local -a acme_args

    if [ "$RESUME_IMPORT" = true ]; then
        run_step "Starting ACME" docker compose up -d --no-deps --no-recreate --no-build --pull missing acme || return $?
    else
        run_step "Starting ACME" docker compose up -d --force-recreate acme || return $?
    fi
    sleep 3
    echo "Issuing SSL certificate for $DOMAIN..."

    # The compose file names no acme.sh version, and 3.1.8 and later refuse
    # ec-256 without --force: a rerun on a valid certificate would fail. Every
    # version takes ec-384 and still skips a certificate that is not due.
    acme_args=(
        acme.sh --issue
        -d "$DOMAIN"
        --webroot /var/www/_letsencrypt
        --keylength ec-384
        --accountemail "$EMAIL"
    )
    if include_www_for_domain; then
        acme_args+=( -d "www.${DOMAIN}" )
    fi
    if [ "$SSL_PROVIDER" = "letsencrypt" ]; then
        acme_args+=( --server letsencrypt )
    else
        acme_args+=( --server zerossl )
    fi
    if ! configured_acme_api=$(get_configured_acme_api); then
        echo -e "${RED}Could not inspect the configured ACME provider${NC}"
        return 1
    fi
    if [ "$configured_acme_api" != __KVS_ABSENT__ ] &&
        ! acme_api_matches_provider "$configured_acme_api"; then
        force_issuance=true
    fi
    # 42 says that the certificate was examined and does not suit. A check that
    # could not run, as while Nginx keeps restarting, forces nothing: every
    # rerun would use up the limits of the authority.
    nginx_has_public_certificate "$SSL_PROVIDER" || certificate_status=$?
    if [ "$certificate_status" -eq 42 ]; then
        force_issuance=true
    fi
    if [ "$force_issuance" = true ]; then
        acme_args+=( --force )
    fi

    SETUP_ACME_STAGE=issue
    if acme_output=$(docker compose exec -T acme "${acme_args[@]}" 2>&1); then
        acme_status=0
    else
        acme_status=$?
    fi
    if [ "$acme_status" -ne 0 ] &&
        ! { [ "$acme_status" -eq 2 ] &&
            grep -Fq 'Domains not changed.' <<< "$acme_output" &&
            grep -Eq 'Skipping|Skip' <<< "$acme_output"; }; then
        echo -e "${RED}SSL certificate issue failed${NC}"
        printf '%s\n' "$acme_output"
        return 1
    fi
    SETUP_ACME_STAGE=install
    if ! configured_acme_api=$(get_configured_acme_api) ||
        ! acme_api_matches_provider "$configured_acme_api"; then
        echo -e "${RED}ACME did not persist the requested certificate provider${NC}"
        return 1
    fi
    if ! setup_certificate_pair save; then
        echo -e "${RED}Could not save the certificate Nginx serves before installing the new one${NC}"
        return 1
    fi
    if ! docker compose exec -T acme acme.sh --install-cert \
        -d "$DOMAIN" \
        --ecc \
        --key-file "/etc/nginx/ssl/${DOMAIN}/key.pem" \
        --fullchain-file "/etc/nginx/ssl/${DOMAIN}/cert.pem" \
        --reloadcmd true; then
        echo -e "${RED}SSL certificate installation failed${NC}"
        setup_restore_certificate_pair
        return 1
    fi
    if ! nginx_has_public_certificate "$SSL_PROVIDER"; then
        echo -e "${RED}Installed SSL certificate was not issued by the requested provider${NC}"
        setup_restore_certificate_pair
        return 1
    fi
    if ! run_step "Reloading Nginx after certificate installation" \
        docker compose exec -T nginx nginx -s reload; then
        setup_restore_certificate_pair
        return 1
    fi
    docker compose exec -T nginx sh /usr/local/lib/kvs-tls/internal-trust.sh publish ||
        echo "WARNING: internal TLS trust could not be refreshed after issuance; the Nginx certificate monitor will retry." >&2
    setup_certificate_pair discard || true
    echo -e "${GREEN}SSL certificate installed and validated${NC}"
}


# A refused issuance (DNS still on the old server during a migration, a CA
# outage, a rate limit) leaves Nginx on the certificate it already had,
# self-signed on a new site. Stopping here left the cache, Manticore and cron
# down and an import unfinished; the run finishes the start instead, and
# ends with an error and the command that issues the certificate later.
# A certificate issued but then rejected (wrong provider, Nginx refusing
# it, a half-written install) is undone the same way.
SETUP_ACME_FAILED=false
# How far the certificate step got: start (ACME container and its saved
# provider), issue (the CA was asked), install (the CA issued it).
SETUP_ACME_STAGE=start
SETUP_ACME_PAIR_LOST=false
if [ "$MODE" = "multi" ]; then
    echo -e "  ${GREEN}✓${NC} Caddy manages TLS for the multi-site stack"
elif [ "$SSL_PROVIDER" = "selfsigned" ]; then
    echo -e "  ${GREEN}✓${NC} Using self-signed certificate"
elif ! configure_direct_acme_certificate; then
    SETUP_ACME_FAILED=true
    if [ "$SETUP_ACME_PAIR_LOST" = true ]; then
        echo -e "${YELLOW}WARNING: the ${SSL_PROVIDER} certificate for ${DOMAIN} was rejected and the certificate Nginx had could not be put back; the setup goes on and ends with an error.${NC}"
    else
        echo -e "${YELLOW}WARNING: the ${SSL_PROVIDER} certificate for ${DOMAIN} was not installed. Nginx keeps the certificate it had (self-signed on a new site); the setup goes on and ends with an error.${NC}"
    fi
fi

# The indexes the manticore-data volume kept were built from another
# database when this run, or an earlier one that stopped before this point,
# imported one or started a fresh one, and from an older state of this one
# when search was switched on again: .env says so (setup_select_manticore,
# setup_note_manticore_rebuild), and an import always does. The start below
# then builds them from this database before Manticore answers, instead of
# serving them (lib/manticore.sh), and the note goes once the request is in
# the volume. A kept database that kept search on keeps its indexes. A
# resumed import builds no image, as Compose run would for a missing one:
# the image of the interrupted run must still be there.
setup_request_manticore_rebuild() {
    local images image
    [ "${ENABLE_MANTICORE:-false}" = true ] || return 0
    [ "$IMPORT_MODE" = true ] ||
        [ "${MANTICORE_REBUILD_PENDING:-}" = true ] || return 0
    if [ "${RESUME_IMPORT:-false}" = true ]; then
        # The images of the service and of those it depends on, one per line.
        images=$(setup_resume_docker_query "Checking the saved Manticore image..." \
            compose --profile manticore config --images manticore) || return 1
        if [ -z "$images" ]; then
            echo "ERROR: the saved Manticore image could not be resolved; recovery stopped. MariaDB and the imported database are preserved." >&2
            return 1
        fi
        while IFS= read -r image; do
            [ -n "$image" ] || continue
            if ! setup_resume_docker_query "Checking cached Manticore images..." \
                image inspect --format '{{.Id}}' "$image" > /dev/null; then
                echo "ERROR: an image built before the import is unavailable ($image); recovery will not rebuild it. MariaDB and the imported database are preserved." >&2
                return 1
            fi
        done <<< "$images"
    fi
    echo "  Manticore builds its indexes from this database before it answers; KVS uses its own search until then."
    # shellcheck source=lib/manticore.sh
    source "$SETUP_SCRIPT_DIR/lib/manticore.sh" || return 1
    log_command manticore_request_rebuild || return 1
    remove_env_value MANTICORE_REBUILD_PENDING || return $?
    unset MANTICORE_REBUILD_PENDING
}

# Step 6: Start runtime services without restarting MariaDB or starting cron.
progress_bar "Starting runtime services"
if ! setup_request_manticore_rebuild; then
    echo -e "${RED}ERROR: Manticore could not be asked to build its indexes from this database${NC}"
    echo "    Debug: tail -50 $DEBUG_LOG"
    exit 1
fi
# Don't use gum spin for docker compose up - it can timeout on slow operations
echo "  Starting runtime services..."
if [ "$RESUME_IMPORT" != true ]; then
    log_command docker compose pull --quiet || true
fi
if setup_start_runtime_services; then
    echo -e " ${GREEN}✓${NC}"
else
    echo -e " ${RED}✗${NC}"
    echo "    Check: docker compose logs"
    echo "    Debug: tail -50 $DEBUG_LOG"
    exit 1
fi

progress_bar "Reloading Nginx"
# When a rejected certificate could not be undone, the pair on disk can be
# one Nginx refuses (a half-written install whose restore failed too). The
# reload then fails as well, and the run still finishes the import and cron
# and ends with the error and the retry command it announced. Whenever the
# pair on disk is the one Nginx had (no certificate failure, a refused
# issuance, a pair put back), a refused reload is a real Nginx error and
# stops the setup as before.
SETUP_NGINX_RELOAD_FAILED=false
if [ "$SETUP_ACME_PAIR_LOST" != true ]; then
    run_step "Reloading Nginx" docker compose exec -T nginx nginx -s reload </dev/null
elif ! run_step "Reloading Nginx" docker compose exec -T nginx nginx -s reload </dev/null; then
    SETUP_NGINX_RELOAD_FAILED=true
    echo -e "${YELLOW}WARNING: Nginx could not be reloaded; the setup goes on and ends with an error.${NC}"
fi

if [ "$RESUME_IMPORT" = true ]; then
    setup_resume_assert_database
fi
progress_bar "Finalizing setup"
import_finish
setup_start_cron
echo "  Waiting for the runtime services to be up..."
if ! setup_verify_runtime_services; then
    echo -e "${RED}ERROR: the setup did not complete: a service it started is not up.${NC}"
    echo "    Check: docker compose ps -a"
    echo "    Logs:  docker compose logs --tail 50"
    echo "    Debug: tail -50 $DEBUG_LOG"
    exit 1
fi

# Done
if [ "$SETUP_ACME_FAILED" = true ]; then
    echo ""
    echo -e "${YELLOW}KVS Docker Setup finished without the ${SSL_PROVIDER} certificate: see the end of this output.${NC}"
elif [ "$SETUP_CADDY_EMAIL_MISSING" = true ]; then
    echo ""
    echo -e "${YELLOW}KVS Docker Setup finished without starting Caddy: see the end of this output.${NC}"
else
    progress_success "KVS Docker Setup Complete!"
fi
echo ""
PUBLIC_HTTPS_PORT_SUFFIX=""
url_port=${PROJECT_HTTPS_PORT:-$PUBLIC_HTTPS_PORT}
if [ "$url_port" != "443" ]; then
    PUBLIC_HTTPS_PORT_SUFFIX=":${url_port}"
fi
if [ "$USE_WWW" = "true" ]; then
    PUBLIC_PROJECT_URL="https://www.${DOMAIN}${PUBLIC_HTTPS_PORT_SUFFIX}"
else
    PUBLIC_PROJECT_URL="https://${DOMAIN}${PUBLIC_HTTPS_PORT_SUFFIX}"
fi
echo -e "${CYAN}Website:${NC}     ${PUBLIC_PROJECT_URL}"
echo -e "${CYAN}phpMyAdmin:${NC}  Web access disabled by default"
echo -e "${CYAN}Database:${NC}    $DOMAIN"
echo -e "${CYAN}DB User:${NC}     $DOMAIN"
echo -e "${CYAN}Database credentials:${NC} saved in the mode-0600 .env file"
echo ""
echo -e "${CYAN}KVS Files:${NC}   /var/www/$DOMAIN"
echo -e "${CYAN}kvs-cli:${NC}     kvs-cli --path=/var/www/$DOMAIN"
echo ""
echo "To view logs: docker compose logs -f"
echo "To stop: docker compose down"
echo "To restart: docker compose up -d"
if [ "$MODE" = "multi" ]; then
    echo "Caddy logs: docker logs kvs-caddy"
    echo "Stop Caddy: ./multi-site/site-manager.sh caddy-stop"
    echo "Add a site: ./multi-site/site-manager.sh add <domain>"
fi
echo ""
if [ "$IMPORT_MODE" = true ]; then
    case "$IMPORT_SOURCE" in
        archive) echo -e "${CYAN}Imported site:${NC} $IMPORT_ARCHIVE (KVS $IMPORT_SITE_VERSION)" ;;
        remote) echo -e "${CYAN}Imported site:${NC} $IMPORT_SSH_TARGET:$IMPORT_REMOTE_DIR (KVS $IMPORT_SITE_VERSION)" ;;
        *) echo -e "${CYAN}Imported site:${NC} $IMPORT_SITE_DIR (KVS $IMPORT_SITE_VERSION), database from $IMPORT_DB_DUMP" ;;
    esac
    echo "  Row counts: $LOG_DIR/import-rows.txt"
    echo ""
fi
if [ -n "${KVSCTL_PHP_CHANGE:-}" ]; then
    echo -e "${YELLOW}${KVSCTL_PHP_CHANGE}${NC}"
    echo ""
fi
echo -e "${CYAN}Debug logs:${NC}"
echo "  Setup:  $DEBUG_LOG"
echo ""
echo -e "${CYAN}Admin account:${NC}"
if [ "$KVS_ADMIN_PASSWORD_GENERATED" = true ] ||
    [ "$KVS_ADMIN_PASSWORD_PROVIDED" = true ]; then
    echo "  Non-default password applied and reported before initialization."
else
    echo "  Existing database kept; this run did not change the admin password."
fi
if [ "$DISABLE_KVS_SUPPORT_ACCESS" = "true" ]; then
    echo "  KVS support access disabled (ENABLE_KVS_SUPPORT_ACCESS=0); the admin dashboard can re-enable it."
else
    echo "  KVS support access left as configured in KVS (enabled by default). Set DISABLE_KVS_SUPPORT_ACCESS=true to turn it off."
fi
unset PUBLIC_PROJECT_URL

# The kernel can keep moving the inodes of removed cgroups long after the
# last pass of a site of millions of files (lib/import.sh): say so while
# the operator is still there, after everything else, so it stays on
# screen. The site already runs: the look delays nothing.
if [ "$IMPORT_MODE" = true ] && declare -F import_writeback_check >/dev/null; then
    echo ""
    echo "Looking at the kernel after the import (5 s)..."
    if IMPORT_WRITEBACK_REPORT=$(import_writeback_check "$IMPORT_WRITEBACK_DYING" 5 "$PWD"); then
        printf '%s\n' "$IMPORT_WRITEBACK_REPORT"
    else
        printf '%b%s%b\n' "$YELLOW" "$IMPORT_WRITEBACK_REPORT" "$NC"
    fi
    printf '%s\n' "$IMPORT_WRITEBACK_REPORT" >> "$DEBUG_LOG" 2>/dev/null || true
fi

# Mark end of installation in logs
{
    echo "========================================"
    if [ "$SETUP_ACME_FAILED" = true ]; then
        echo "KVS Docker Setup Completed without the ${SSL_PROVIDER} certificate - $(date '+%Y-%m-%d %H:%M:%S')"
    elif [ "$SETUP_CADDY_EMAIL_MISSING" = true ]; then
        echo "KVS Docker Setup Completed without starting Caddy - $(date '+%Y-%m-%d %H:%M:%S')"
    else
        echo "KVS Docker Setup Completed - $(date '+%Y-%m-%d %H:%M:%S')"
    fi
    echo "========================================"
} >> "$DEBUG_LOG" 2>/dev/null || true

if [ "$SETUP_ACME_FAILED" = true ]; then
    echo ""
    if [ "$SETUP_ACME_PAIR_LOST" = true ]; then
        echo -e "${RED}ERROR: no ${SSL_PROVIDER} certificate was installed for ${DOMAIN}, and the pair in /etc/nginx/ssl/${DOMAIN} (acme-certs volume) may be the rejected one.${NC}"
        echo "./reconfigure.sh recreates Nginx, which replaces a missing or mismatched pair with a self-signed one, then issues the certificate again."
    else
        echo -e "${RED}ERROR: no ${SSL_PROVIDER} certificate was installed for ${DOMAIN}; the site answers with the certificate Nginx already had (self-signed on a new site).${NC}"
    fi
    if [ "$SETUP_NGINX_RELOAD_FAILED" = true ]; then
        echo -e "${RED}Nginx could not be reloaded at the end of the setup either: docker compose logs nginx${NC}"
    fi
    case "$SETUP_ACME_STAGE" in
        install)
            echo "The certificate authority issued it, but setup could not put it in place (see the error above). Once that is fixed, install it with:"
            ;;
        issue)
            echo "Once ${DOMAIN} points to this server, or the certificate authority answers again, issue it with:"
            ;;
        *)
            echo "The ACME container could not be started or read (see the error above). Once that is fixed, issue it with:"
            ;;
    esac
    printf '  cd %q && ./reconfigure.sh\n' "$PWD"
    exit 1
fi
if [ "$SETUP_CADDY_EMAIL_MISSING" = true ]; then
    echo ""
    echo -e "${RED}ERROR: Caddy was not started or recreated: a public route in multi-site/caddy/sites has no usable ACME contact. A Caddy that was running keeps its configuration.${NC}"
    echo "Correct the site-level tls contact or set EMAIL to a valid address in $PWD/.env, then start Caddy with:"
    printf '  cd %q && ./multi-site/site-manager.sh caddy-start\n' "$PWD"
    exit 1
fi
