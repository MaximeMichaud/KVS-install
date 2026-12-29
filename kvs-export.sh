#!/bin/bash
# Export an existing KVS installation for kvs-install.
#
# Run this on the OLD server, as a user that can read the site files and
# reach its database (root in practice: admin/include/setup_db.php is mode
# 600). The default run writes one tar archive holding the site directory, a
# compressed database dump and a manifest; copy that archive to the new
# server and let the kvs-install setup import it.
#
#   ./kvs-export.sh                        find the site, write ./<domain>-kvs-export-<date>.tar
#   ./kvs-export.sh /var/www/example.com   name the site directory
#   ./kvs-export.sh --dump-only            write only the database dump
#
# The Docker setup of kvs-install also pipes this file to the old server over
# SSH, as "ssh host bash -s -- detect [dir]" to show what it found before it
# transfers anything (the site, its database, its encoding and the nginx
# configuration it runs under), then as "dump [dir]" to stream the database. bash then
# reads this script itself from stdin, which is why every command here that
# could read stdin is given < /dev/null, why the file is only function
# definitions followed by a single main line, and why detect and dump keep
# stdout for their payload and write every message on stderr.
#
# No software is installed or configuration changed on the old server. Native
# format uses private temporary files that are removed on exit. The database
# password is never printed, written to a file or passed on a command line:
# it reaches the client through MYSQL_PWD and is shown masked.
#
# KVS-install Copyright (c) 2020-2025 Maxime Michaud
# Licensed under GNU General Public License v3.0
#################################################################
# A path as a find -path, tar or rsync wildcard pattern matching it alone.
kvs_glob_escape() {
    local rest="$1" char out=""

    while [ -n "$rest" ]; do
        char=${rest:0:1}
        rest=${rest:1}
        case $char in
            '*' | '?' | '[' | ']' | "\\") out="$out\\$char" ;;
            *) out="$out$char" ;;
        esac
    done
    printf '%s' "$out"
}

# Share the options that select which files and links rsync copies.
# A wildcard-free rsync pattern treats backslashes literally.
kvs_rsync_options() {
    local pattern path
    rsync_args=(-a -H --no-devices --no-specials --partial-dir=.rsync-partial --copy-unsafe-links)
    for pattern in "$@"; do
        path=${pattern%/\*}
        if [ "$path" != "$pattern" ]; then
            rsync_args+=("--exclude=$(kvs_glob_escape "$path")/*")
        elif [[ $path == *[\*\?\[]* ]]; then
            rsync_args+=("--exclude=$(kvs_glob_escape "$path")")
        else
            rsync_args+=("--exclude=$path")
        fi
    done
}

# The importer sources just the functions above. The exporter still runs
# from a single file when piped to bash on the source server.
if [ "${1:-}" = --rsync-options-library ] && [ -n "${BASH_SOURCE[0]:-}" ] && [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

set -u
set -o pipefail
# Old servers run bash 4.2 (CentOS 7) or 4.3 (Ubuntu 16.04, Debian 8), where
# "${array[@]}" of an empty array is an unbound variable under set -u. Every
# array expansion here is written ${array[@]+"${array[@]}"}, which expands
# to nothing in that case; tests/test_kvs_export.sh refuses the bare form.

# Roots walked when the caller names no site directory. Overridable with
# KVS_EXPORT_SEARCH_ROOTS, colon separated, so an install outside the usual
# places can still be found without editing this file.
KVS_DEFAULT_SEARCH_ROOTS="/var/www:/home:/srv:/usr/share/nginx:/usr/local/www:/www/wwwroot"

# A non-interactive login or sudo secure_path may omit local installs.
KVS_EXPORT_EXTRA_PATH=${KVS_EXPORT_EXTRA_PATH-/usr/local/sbin:/usr/local/bin:/usr/local/mysql/bin}
PATH="${PATH}${KVS_EXPORT_EXTRA_PATH:+:$KVS_EXPORT_EXTRA_PATH}"

# Names the importer looks for inside the archive; changing them breaks it.
KVS_MANIFEST_NAME="kvs-export.manifest"
KVS_ARCHIVE_SITE_DIR="www"

# Command line
OPT_COMMAND="archive"
OPT_SITE_DIR=""
OPT_OUTPUT=""
OPT_DUMP_ONLY="no"
OPT_FORCE_GZIP="no"
OPT_DATABASE_FORMAT="auto"
OPT_ASSUME_YES="no"
OPT_FOLLOW_EXTERNAL_LINKS="no"
OPT_EXCLUDE_PATTERNS=()
OPT_SIZE_TIMEOUT="${KVS_EXPORT_SIZE_TIMEOUT:-0}"
OPT_MEASURE_SIZE="yes"
OPT_JSON="no"
OPT_COMPRESSION=3
OPT_COMPRESSION_SET="no"
JSON_EXIT=0
JSON_LAST_ERROR=""
JSON_WARNINGS=()
JSON_ERROR_COMPONENTS=()
JSON_ERROR_CODES=()
JSON_ERROR_MESSAGES=()
CATALOGUE_NAMES=(videos albums users categories tags models dvds comments)
CATALOGUE_STATUS=()
CATALOGUE_TOTAL=()
CATALOGUE_ACTIVE=()
CATALOGUE_DISABLED=()
CATALOGUE_ERRORS=()
CATALOGUE_MESSAGES=()
OPT_EXCLUDES=()
OPT_INCLUDES=()

# Detection results, all filled by kvs_collect
SITE_DIR=""
KVS_VERSION=""
PROJECT_URL=""
DOMAIN=""
PROJECT_PATH=""
TABLES_PREFIX=""
TABLES_PREFIX_MULTI=""
DB_HOST_RAW=""
DB_NAME=""
DB_USER=""
DB_PASSWORD=""
DB_PASSWORD_HINT=""
# Why setup_db.php does not tell the database the site connects to.
DB_CONFIG_ERROR=""
DB_CLIENT=""
DB_DUMP_TOOL=""
DB_OK="no"
DB_ERROR=""
DB_SERVER_VERSION=""
DB_TABLES="0"
DB_SIZE_MB="0"
DB_NON_TRANSACTIONAL="0"
DB_SYSTEM_VERSIONED="0"
DB_ROUTINES="0"
DB_ROUTINES_UNREADABLE="0"
DB_ROUTINES_ERROR=""
DB_EVENTS="0"
DB_EVENTS_ERROR=""
DB_UTF8MB4="yes"
DB_DUMP_FORMAT="sql"
DB_DIRECTORY_REASON="not checked"
DB_DIRECTORY_TABLES=()
DB_DIRECTORY_CONN_ARGS=()
DB_DIRECTORY_PASSWORD=""
DB_DIRECTORY_AUTH="site"
DB_DIRECTORY_ROOT_REASON=""
SITE_SIZE_MB="0"
SITE_REQUIRED_MB=""
# The tar implementation used for exclusions and archive status.
TAR_KIND=""
TAR_CMD=tar
TAR_VERSION=""
SITE_SIZE_STATUS="skipped"
SITE_SIZE_SECONDS="0"
SITE_SIZE_ENTRIES="0"
SITE_SIZE_ENTRIES_TOTAL="0"
SITE_FS_USED_MB=""
# Everything the walk counted; SITE_SIZE_MB is what travels.
SITE_TOTAL_MB="0"
# The report of the directories, parallel arrays, and what stays behind as
# rsync patterns anchored at the site directory.
ENTRY_PATHS=()
ANCESTOR_LINKS=()
ENTRY_MB=()
ENTRY_KIND=()
ENTRY_STATE=()
EXCLUDE_PATTERNS=()
SERVER_LINES=()
COMPRESSOR=""
HAS_RSYNC="no"
RSYNC_VERSION=""
RSYNC_PATH=""
HOST_NAME=""
# The encoding of the site and the web server configuration it runs under:
# what the new server needs when the KVS archive is not at hand.
SITE_IONCUBE="unknown"
NGINX_CONFIG_SOURCE="none"
NGINX_CONFIG_LINES=0
NGINX_CONFIG=""
NGINX_SITE_FILES=""
SITE_CANDIDATES=()
DB_CONN_ARGS=()
DUMP_ARGS=()
# The second, unlocked pass that dumps the views when the tables are locked.
VIEW_DUMP_ARGS=()
DB_VIEWS=()
COMPRESS_CMD=()
TAR_EXCLUDES=()
# The symlinks inside the site, found once by kvs_site_links.
SITE_LINKS=()
SITE_LINKS_READ="no"
# The links the transfer follows out of the site, kvs_collect_external_links.
EXTERNAL_LINKS=()
EXTERNAL_ENTRIES=()
KVS_FIELD=""
KVS_LISTED=""
KVS_RESOLVED=""
KVS_LINK_TEXT=""
EXTERNAL_LINKS_COUNT=0
EXTERNAL_LINKS_REVIEW=0
EXTERNAL_LINKS_SPECIAL=0
EXTERNAL_LINKS_DIGEST=""
EXTERNAL_LINKS_COMPLETE="no"
EXTERNAL_LINKS_MAX=20
DANGLING_LINKS=()
DANGLING_LINKS_COUNT=0
# The same inside the directories out of the site that the archive follows.
FOLLOWED_DANGLING=()
FOLLOWED_DANGLING_COUNT=0
# Every symbolic link of the site itself, wherever it points.
LINKS_IN_SITE=0
# The directories searched for links and what each search left out.
WALKED_ROOT=()
WALKED_PRUNE=()
WALKED_PRUNE_WALK=()
KVS_PRUNE=()

# Removed by the exit trap
STAGING_DIR=""
NATIVE_STAGING_DIR=""
NATIVE_DUMP_READY="no"
TEMP_ERR_FILE=""
# What the last kvs_probe_query printed, and its error.
PROBE_OUT=""
PROBE_ERR=""
MEASURE_DIR=""
LINKS_FILE=""
# The size walk in progress: its lines arrive on descriptor 3.
MEASURE_PID=""
MEASURE_KB=0
MEASURE_COUNT=0
# Kilobytes by directory, one to three levels down, from the walk.
declare -A MEASURE_ENTRY_KB=()
MEASURE_PER_ENTRY="no"

kvs_usage() {
    cat <<'EOF'
Usage: kvs-export.sh [options] [command] [site-dir]

Runs on the server that holds the KVS site to move away.

Commands
  archive   Write an archive with the site files, the database dump and a
            manifest (default)
  detect    Print what was found as key=value lines on stdout (or --json)
  dump      Write the compressed database dump on stdout
  links     Print the symbolic links of the site that lead out of it or
            nowhere, as key=value lines on stdout

Options
  -o, --output PATH   Archive path, or - for stdout. Default:
                      ./<domain>-kvs-export-<YYYYMMDD-HHMM>.tar
                      An existing regular file is replaced only when the
                      export succeeds and must be readable to preserve its
                      ownership and permissions. Other file types are refused.
      --json          Structured detect report, with catalogue counts and estimates
      --compression LEVEL
                      zstd database dump level 1-19 (default 3); requires zstd
                      when explicit. The outer site archive remains tar.
      --dump-only     Write only the database dump. An --output name ending in
                      .gz gets gzip, and .sql.gz or .sql.zst gets SQL: the
                      import reads what a dump is from its name.
      --gzip          Compress the dump with gzip (default: zstd when
                      installed, else pigz, else gzip)
      --database-format FORMAT
                      auto (default), sql, or directory. The native MariaDB
                      directory format needs a local database, FILE access,
                      compatible tables and a recent mariadb-dump client.
      --size-timeout SECONDS
                      Stop measuring the site size after that long and go
                      on with what was counted as a lower bound (0, the
                      default: measure it all)
      --no-size       Do not measure the site size
      --exclude PATH  Leave a directory behind, relative to the site
                      directory (contents/videos_sources, backup); repeatable.
                      Temporary files, compiled templates, hidden entries
                      and network mounts stay behind on their own
      --include PATH  Take a hidden entry or a network mount along after all
      --exclude-pattern PATTERN
                      links only: leave out of the search what the import
                      transfer leaves out, a pattern as an exclude_N line of
                      detect gives it (/PATH or /PATH/*); repeatable
      --follow-external-links
                      Archive what the symbolic links leading out of the
                      site point to, after checking the list the archive
                      stops with. Without it, only contents, or an entry
                      right under it, linked to a directory on another
                      disk owned by the site's owner or by the owner of its
                      real contents, admin/data or tmp directory (not root),
                      with no further link out of it, is followed; a link to
                      a device, a FIFO or a socket always stops the archive
  -y, --yes           Do not ask for confirmation
  -h, --help          Show this help

Environment
  KVS_SITE_DIR              Site directory, same as the argument
  KVS_EXPORT_SEARCH_ROOTS   Colon separated roots to search for the site
  KVS_EXPORT_EXTRA_PATH     Colon separated local tool directories appended to PATH
  KVS_EXPORT_SIZE_TIMEOUT   Same as --size-timeout
  KVS_EXPORT_SIZE_JOBS      Maximum concurrent listing jobs (up to two).
                            One du counts blocks across the whole list.
  TMPDIR                    Where stdout archives stage their dump. Named
                            outputs are staged beside the destination.
                            Native export uses secure_file_priv
                            when set, otherwise the database data directory,
                            and needs space for the uncompressed data.

Exit codes
  0 success, 1 error, 2 no site found or several found,
  3 database access or detailed JSON SQL inspection failed
EOF
}

#################################################################
# Messages. Everything that is not the payload goes to stderr.
#################################################################

kvs_say() {
    printf '%s\n' "$*" >&2
}

kvs_error() {
    local message="$*"

    if [ "$OPT_JSON" = yes ]; then
        message=$(kvs_redact_error "$message")
        JSON_LAST_ERROR=$message
    fi
    printf 'ERROR: %s\n' "$message" >&2
}

kvs_warn() {
    local message="$*"

    if [ "$OPT_JSON" = yes ]; then
        message=$(kvs_redact_error "$message")
        JSON_WARNINGS+=("$message")
    fi
    printf 'WARNING: %s\n' "$message" >&2
}

# Stop descendants before removing files they may still be using. Freeze each
# parent while walking its children so the shell cannot start another command
# or exit and orphan its active dump during cleanup.
# shellcheck disable=SC2329  # Called by the EXIT trap's cleanup function.
kvs_stop_descendants() {
    local parent="$1" child children="" file line

    if [ -r "/proc/$parent/task/$parent/children" ]; then
        for file in /proc/"$parent"/task/*/children; do
            line=""
            # Linux writes space-separated PIDs without a trailing newline.
            { IFS= read -r line < "$file"; } 2>/dev/null || true
            children+=" $line"
        done
    elif command -v pgrep >/dev/null 2>&1; then
        children=$(exec pgrep -P "$parent") || true
    else
        # Older kernels have no task child lists. After the last parenthesis
        # in stat come the process state and the parent PID. A process name
        # can itself contain spaces, parentheses or newlines.
        for file in /proc/[0-9]*/stat; do
            line=""
            { IFS= read -r -d '' line < "$file"; } 2>/dev/null || true
            line=${line##*) ? }
            [ "${line%% *}" = "$parent" ] || continue
            child=${file%/stat}
            children+=" ${child##*/}"
        done
    fi
    for child in $children; do
        if kill -STOP "$child" 2> /dev/null; then
            kvs_stop_descendants "$child"
            kill -KILL "$child" 2> /dev/null || continue
            # KILL can return before a dying worker releases its files.
            # Its stopped parent cannot reap it until we finish here. A task
            # in uninterruptible I/O takes its signal when the kernel wakes it.
            while { line=$(< "/proc/$child/stat"); } 2>/dev/null; do
                case ${line##*) } in
                    [ZXD]" $parent "*) break ;;
                    ?" $parent "*) sleep 0.01 ;;
                    *) break ;;
                esac
            done
        fi
    done
}

# shellcheck disable=SC2329  # Runs from the EXIT trap set at the bottom.
kvs_cleanup() {
    kvs_stop_measure
    kvs_stop_descendants "$BASHPID"
    # Waiting for one pipeline member can wait for the other members too.
    # Stop all descendants first, then reap our direct children together.
    wait 2> /dev/null || true
    if [ -n "$MEASURE_DIR" ]; then
        rm -rf -- "$MEASURE_DIR"
    fi
    if [ -n "$LINKS_FILE" ]; then
        rm -f -- "$LINKS_FILE"
    fi
    if [ -n "$TEMP_ERR_FILE" ]; then
        rm -f -- "$TEMP_ERR_FILE"
    fi
    if [ -n "$STAGING_DIR" ]; then
        rm -rf -- "$STAGING_DIR"
    fi
    if [ -n "$NATIVE_STAGING_DIR" ]; then
        rm -rf -- "$NATIVE_STAGING_DIR"
    fi
}

#################################################################
# Small helpers
#################################################################

kvs_is_number() {
    case ${1:-} in
        '' | *[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Size of a file in bytes. stat spells this differently on every system,
# while wc -c reads the size from the descriptor everywhere.
kvs_file_size() {
    local size

    size=$(wc -c < "$1" 2> /dev/null) || return 1
    size=${size//[[:space:]]/}
    kvs_is_number "$size" || return 1
    printf '%s' "$size"
}

kvs_human_mb() {
    local mb="${1:-}"

    if ! kvs_is_number "$mb"; then
        printf 'unknown size'
        return 0
    fi
    if [ "$mb" -lt 1024 ]; then
        printf '%s MB' "$mb"
    elif [ "$mb" -lt 1048576 ]; then
        printf '%s.%s GB' "$((mb / 1024))" "$(((mb * 10 / 1024) % 10))"
    else
        printf '%s.%s TB' "$((mb / 1048576))" "$(((mb * 10 / 1048576) % 10))"
    fi
}

kvs_elapsed() {
    local seconds="${1:-0}"

    kvs_is_number "$seconds" || seconds=0
    seconds=$((10#$seconds))
    if [ "$seconds" -ge 3600 ]; then
        printf '%sh%02dm' "$((seconds / 3600))" "$(((seconds % 3600) / 60))"
    elif [ "$seconds" -ge 60 ]; then
        printf '%sm%02ds' "$((seconds / 60))" "$((seconds % 60))"
    else
        printf '%ss' "$seconds"
    fi
}

# Keep a path in a diagnostic readable on a single report line.
kvs_diagnostic_path() {
    local path=$1
    path=${path//$'\r'/\\r}
    printf '%s' "${path//$'\n'/\\n}"
}

# Collapse a tool's error output into one line: the detect output is parsed
# line by line, so a value may never carry a newline.
kvs_one_line() {
    local text="${1:-}"

    text=${text//$'\r'/ }
    text=${text//$'\n'/ }
    text=${text//$'\t'/ }
    text=${text#"${text%%[![:space:]]*}"}
    text=${text%"${text##*[![:space:]]}"}
    if [ ${#text} -gt 200 ]; then
        text="${text:0:197}..."
    fi
    printf '%s' "$text"
}

kvs_hostname() {
    local name="${HOSTNAME:-}"

    if [ -z "$name" ]; then
        # shellcheck disable=SC2217  # stdin is the script itself under bash -s.
        name=$(uname -n < /dev/null 2> /dev/null) || name=""
    fi
    printf '%s' "$name"
}

#################################################################
# Reading the KVS configuration files
#################################################################

# The value of $config['<key>'] in a KVS config file, as PHP ends up with
# it: comments do not count and the last assignment wins, leaving out those
# that depend on a condition while another does not. Only a plain string is
# a value here; one that PHP computes prints nothing. The file is read byte
# by byte, since a comment may be in another encoding, and mawk 1.3.3 of old
# Debian servers knows no [[:space:]].
kvs_config_value() {
    local file="$1"
    local key="$2"

    [ -f "$file" ] || return 1
    LC_ALL=C awk -v key="$key" '
        # The string literal that starts rest, decoded in value: 1 when it is
        # the whole of the expression.
        function literal(rest,    quote, i, c, d) {
            value = ""
            quote = substr(rest, 1, 1)
            if (quote != "\047" && quote != "\"") return 0
            for (i = 2; i <= length(rest); i++) {
                c = substr(rest, i, 1)
                d = substr(rest, i + 1, 1)
                if (c == quote) return substr(rest, i + 1) ~ /^[ \t\r\n]*(;|[?]>|$)/
                if (c == "\n") return 0
                if (c == "\\" && (d == "\\" || d == quote || (d == "$" && quote == "\""))) {
                    c = d
                    i++
                } else if (quote == "\"" && ((c == "\\" && d ~ /[nrtvefux0-7]/) || (c == "$" && (d ~ /[A-Za-z_{]/ || d > "\177")))) {
                    return 0
                }
                value = value c
            }
            return 0
        }
        { source = source $0 "\n" }
        END {
            size = length(source)
            depth = 0 # an unset one is no 0 once stored, for the awk of BusyBox
            for (i = 1; i <= size; i++) {
                c = substr(source, i, 1)
                if (quote != "") {
                    if (c == "\\") c = c substr(source, ++i, 1)
                    else if (c == quote) quote = ""
                } else if (c == "\047" || c == "\"") {
                    quote = c
                } else if (c == "#" || (c == "/" && substr(source, i + 1, 1) == "/")) {
                    while (i < size && substr(source, i + 1, 1) !~ /[\r\n]/) i++
                    continue
                } else if (c == "/" && substr(source, i + 1, 1) == "*") {
                    length_left = index(substr(source, i + 2), "*/")
                    i = length_left ? i + length_left + 2 : size
                    continue
                } else if (c == "{") {
                    depth++
                } else if (c == "}") {
                    depth--
                }
                code = code c
                if (c == "$" && quote == "") level[length(code)] = depth
            }
            name = "[$]config[ \t\r\n]*\\[[ \t\r\n]*[\047\"]" key "[\047\"][ \t\r\n]*\\][ \t\r\n]*=[ \t\r\n]*"
            at = 0
            while (match(substr(code, at + 1), name)) {
                start = at + RSTART
                at = start + RLENGTH - 1
                if (!(start in level) || substr(code, at + 1, 1) ~ /=/) continue
                before = substr(code, 1, start - 1)
                sub(/[ \t\r\n]+$/, "", before)
                sure = level[start] == 0 && before !~ /([)]|else)$/
                if (found && !sure) continue
                found = 1
                result = literal(substr(code, at + 1)) ? value : ""
            }
            sub(/[\r\n].*/, "", result)
            printf "%s", result
        }
    ' "$file" 2> /dev/null
}

# Emit the PHP source in $1 with its // , # and /* */ comments removed and its
# single and double quoted strings kept intact, so a value that itself holds a
# #, a // or a /* is never mistaken for a comment.
kvs_php_strip_comments() {
    local src="$1"
    local n=${#src}
    local out="" i=0 c d
    local state="code"

    while [ "$i" -lt "$n" ]; do
        c=${src:i:1}
        d=${src:i+1:1}
        case $state in
            code)
                if { [ "$c" = "/" ] && [ "$d" = "/" ]; } || [ "$c" = "#" ]; then
                    while [ "$i" -lt "$n" ] && [ "${src:i:1}" != $'\n' ]; do
                        i=$((i + 1))
                    done
                elif [ "$c" = "/" ] && [ "$d" = "*" ]; then
                    state="block"
                    i=$((i + 2))
                elif [ "$c" = "'" ] || [ "$c" = '"' ]; then
                    state="string:$c"
                    out=$out$c
                    i=$((i + 1))
                else
                    out=$out$c
                    i=$((i + 1))
                fi
                ;;
            block)
                if [ "$c" = "*" ] && [ "$d" = "/" ]; then
                    state="code"
                    i=$((i + 2))
                else
                    i=$((i + 1))
                fi
                ;;
            *)
                # Inside a string: copy verbatim, honour the backslash escape,
                # end on the matching quote (state is "string:'" or 'string:"').
                out=$out$c
                if [ "$c" = "\\" ]; then
                    out=$out$d
                    i=$((i + 2))
                else
                    if [ "$c" = "${state#string:}" ]; then
                        state="code"
                    fi
                    i=$((i + 1))
                fi
                ;;
        esac
    done
    printf '%s' "$out"
}

# Undo the escaping of a PHP single quoted string. Only \' and \\ are
# escapes there: \n stays a backslash followed by an n, so a blind
# "drop every backslash" would corrupt the password.
kvs_php_unescape() {
    local value="${1:-}"
    local out=""
    local head
    local backslash=$'\\'
    local escaped_backslash="${backslash}${backslash}"
    local escaped_quote="${backslash}'"

    while [ -n "$value" ]; do
        head=${value:0:2}
        if [ "$head" = "$escaped_backslash" ]; then
            out=$out$backslash
            value=${value:2}
        elif [ "$head" = "$escaped_quote" ]; then
            out=$out"'"
            value=${value:2}
        else
            out=$out${value:0:1}
            value=${value:1}
        fi
    done
    printf '%s' "$out"
}

# Undo the escaping of a PHP double quoted string for the three sequences
# that stand for one character: \" \\ and \$. A backslash or a dollar sign
# PHP leaves alone there ("5\%", "pa$", "a$1") stays as it is. Anything PHP
# would expand (\t, \x41, an octal or unicode escape, a $name or {$...})
# returns 1 with nothing printed: the caller refuses the value rather than
# hand a guess to the database client. The ranges below are those of ASCII.
kvs_php_unescape_double() {
    local LC_ALL=C
    local value="${1:-}"
    local out=""
    local c

    while [ -n "$value" ]; do
        c=${value:0:1}
        case $c in
            "\\")
                case ${value:1:1} in
                    '"' | "\\" | '$')
                        c=${value:1:1}
                        value=${value:1}
                        ;;
                    [nrtvefxu0-7] | '') return 1 ;;
                esac
                ;;
            '$')
                case ${value:1:1} in
                    '' | [\ -@] | '[' | "\\" | ']' | '^' | '`' | '|' | '}' | '~') ;;
                    *) return 1 ;;
                esac
                ;;
            '{') [ "${value:1:1}" != '$' ] || return 1 ;;
        esac
        out=$out$c
        value=${value:1}
    done
    printf '%s' "$out"
}

# The value of the first define('<name>',...) of setup_db.php, with PHP's
# comment and quoting rules for the forms a credential takes: comments are
# ignored, define may be any case with spaces or line breaks around the
# paren, several defines may share a line, the name and the value may each
# be single or double quoted, and the first definition wins (a later one
# only warns). The value is returned already unescaped. A double quoted
# value PHP would expand (an escape such as \t or \x41, or a variable)
# and an unterminated one are refused: status 1 with the reason on stderr.
# The third argument names the variable that gets the value: in a command
# substitution the reason would never reach the JSON report.
# A value PHP computes (getenv(), a joined string), takes from another file
# or picks by a condition cannot be known here. It stays empty and
# DB_CONFIG_ERROR says so: with a part of it, or the default in its place,
# the client would answer from another database than the one of the site.
kvs_define_value() {
    local file="$1"
    local name="$2"
    local code rest q value c re before
    local computed
    computed="PHP computes $2 in $(kvs_diagnostic_path "$1") or takes it from another file, so the database of the site is not known; write its value there in one define('$2', '...')"

    printf -v "$3" '%s' ""
    [ -f "$file" ] || return 1
    code=$(kvs_php_strip_comments "$(cat "$file")")

    # The first definition of NAME in the clean code: define in any case,
    # spaces allowed around the paren, NAME single or double quoted. PHP uses
    # the first definition, and the leftmost match is that one even when
    # several defines share a line. No grep: this script carries only sed
    # and the shell builtins.
    re="[Dd][Ee][Ff][Ii][Nn][Ee][[:space:]]*\([[:space:]]*['\"]${name}['\"][[:space:]]*,"
    if ! [[ $code =~ $re ]]; then
        DB_CONFIG_ERROR=$computed
        return 0
    fi

    # The value argument starts right after the match. Left-trim, then the
    # value opens with its quote.
    before=${code%%"${BASH_REMATCH[0]}"*}
    rest=${code#*"${BASH_REMATCH[0]}"}
    # Two definitions behind a condition: one for a test host, say.
    if [[ $rest =~ $re ]] && [[ $before =~ (^|[^A-Za-z0-9_$])(if|else|elseif|switch)[^A-Za-z0-9_] ]]; then
        DB_CONFIG_ERROR=$computed
        return 0
    fi
    rest=${rest#"${rest%%[^[:space:]]*}"}
    q=${rest:0:1}
    case $q in
        "'" | '"') ;;
        *)
            if [[ $rest =~ ^(0|[1-9][0-9]{0,17})[[:space:]]*[,\)] ]]; then
                printf -v "$3" '%s' "${BASH_REMATCH[1]}"
            else
                DB_CONFIG_ERROR=$computed
            fi
            return 0
            ;;
    esac
    rest=${rest:1}

    value=""
    while :; do
        if [ -z "$rest" ]; then
            kvs_error "$file: the value of $name has no closing quote"
            return 1
        fi
        c=${rest:0:1}
        if [ "$c" = "\\" ]; then
            value=$value${rest:0:2}
            rest=${rest:2}
        elif [ "$c" = "$q" ]; then
            break
        else
            value=$value$c
            rest=${rest:1}
        fi
    done
    if ! [[ ${rest:1} =~ ^[[:space:]]*[,\)] ]]; then
        DB_CONFIG_ERROR=$computed
        return 0
    fi

    if [ "$q" = "'" ]; then
        value=$(kvs_php_unescape "$value")
    elif ! value=$(kvs_php_unescape_double "$value"); then
        kvs_error "$file: the double quoted value of $name holds an escape sequence or a \$ that PHP would expand; write it in single quotes"
        return 1
    fi
    printf -v "$3" '%s' "$value"
}

# What the summary and the detect output show instead of the password.
kvs_mask_password() {
    local value="${1:-}"

    [ -n "$value" ] || return 0
    # Under five characters the first two would give most of it away, and a
    # variable width would leak the length, so short ones are all asterisks.
    if [ ${#value} -lt 5 ]; then
        printf '********'
    else
        printf '%s********' "${value:0:2}"
    fi
}

# Host of a project_url, without the scheme, the port, the path and the
# leading www.: what the new server will be installed under.
kvs_url_domain() {
    local url="${1:-}"
    local host

    host=${url#*://}
    host=${host%%/*}
    host=${host%%\?*}
    host=${host##*@}
    host=${host%%:*}
    host=${host#www.}
    printf '%s' "$host"
}

#################################################################
# Finding the site
#################################################################

kvs_search_roots() {
    printf '%s' "${KVS_EXPORT_SEARCH_ROOTS:-$KVS_DEFAULT_SEARCH_ROOTS}"
}

# kvs_resolve <path>: KVS_RESOLVED is the path with every symbolic link
# resolved, as readlink -f gives it, whole. A command substitution drops
# the line breaks its output ends with, so a link to "dir<line break>"
# would resolve to "dir": another path, or none. Status 1 when readlink
# fails or gives nothing.
kvs_resolve() {
    local out nl=$'\n'

    KVS_RESOLVED=""
    out=$( { readlink -f -- "$1" 2> /dev/null && printf x; } < /dev/null) || return 1
    out=${out%x}
    out=${out%"$nl"}
    [ -n "$out" ] || return 1
    KVS_RESOLVED=$out
    return 0
}

# kvs_link_text <link>: KVS_LINK_TEXT is what the link holds (readlink),
# whole, as kvs_resolve keeps a resolved path; empty when unreadable.
kvs_link_text() {
    local out nl=$'\n'

    KVS_LINK_TEXT=""
    out=$( { readlink -- "$1" 2> /dev/null && printf x; } < /dev/null) || return 1
    out=${out%x}
    KVS_LINK_TEXT=${out%"$nl"}
    return 0
}

# kvs_has_control_char <text>: a line break or another control character,
# which a key=value line of the report cannot carry as it is.
kvs_has_control_char() {
    case $1 in
        *[[:cntrl:]]*) return 0 ;;
    esac
    return 1
}

kvs_candidate_known() {
    local wanted="$1"
    local count=${#SITE_CANDIDATES[@]}
    local i=0

    while [ "$i" -lt "$count" ]; do
        if [ "${SITE_CANDIDATES[$i]}" = "$wanted" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# Fill SITE_CANDIDATES with the directories holding admin/include/setup.php.
# contents/ is pruned: it holds the media files, and walking a few terabytes
# of them to find a config file would take minutes for nothing.
kvs_find_sites() {
    local rest
    local root
    local setup
    local candidate

    SITE_CANDIDATES=()
    rest=$(kvs_search_roots)
    while [ -n "$rest" ]; do
        case $rest in
            *:*)
                root=${rest%%:*}
                rest=${rest#*:}
                ;;
            *)
                root=$rest
                rest=""
                ;;
        esac
        if [ -z "$root" ] || [ ! -d "$root" ]; then
            continue
        fi
        while IFS= read -r -d '' setup; do
            [ -n "$setup" ] || continue
            candidate=${setup%/admin/include/setup.php}
            if kvs_resolve "$candidate"; then
                candidate=$KVS_RESOLVED
            fi
            # Printed as one line of the report, and named by the setup.
            if kvs_has_control_char "$candidate"; then
                kvs_warn "skipped $(kvs_printable "$candidate"): its path holds a line break or another control character"
                continue
            fi
            if kvs_candidate_known "$candidate"; then
                continue
            fi
            SITE_CANDIDATES+=("$candidate")
        # Depth 7 reaches the control panel layouts: ISPConfig
        # (clients/client1/web1/web), DirectAdmin (user/domains/domain/
        # public_html) and Hestia (user/web/domain/public_html) put
        # admin/include/setup.php seven levels under /var/www or /home. A
        # root is followed when it is itself a link to another disk (-H).
        done < <(find -H "$root" -mindepth 1 -maxdepth 7 -name contents -prune -o -path '*/admin/include/setup.php' -print0 2> /dev/null < /dev/null)
    done
}

kvs_resolve_site_dir() {
    local dir
    local resolved
    local count
    local i

    dir=${OPT_SITE_DIR:-${KVS_SITE_DIR:-}}
    if [ -n "$dir" ]; then
        if [ ! -d "$dir" ]; then
            kvs_error "not a directory: $dir"
            return 1
        fi
        if [ ! -f "$dir/admin/include/setup.php" ]; then
            kvs_error "$dir holds no KVS site (admin/include/setup.php is missing)"
            return 1
        fi
        resolved=$dir
        if kvs_resolve "$dir"; then
            resolved=$KVS_RESOLVED
        fi
        # The report names it on one line, and the setup copies the
        # directory it names: a path the line cannot carry would make the
        # copy read another directory than the one searched.
        if kvs_has_control_char "$resolved"; then
            kvs_error "$(kvs_printable "$resolved"): the site directory resolves to a path holding a line break or another control character; give it a plain name"
            return 1
        fi
        SITE_DIR=$resolved
        return 0
    fi
    kvs_say "Looking for a KVS site under $(kvs_search_roots) ..."
    kvs_find_sites
    count=${#SITE_CANDIDATES[@]}
    if [ "$count" -eq 1 ]; then
        SITE_DIR=${SITE_CANDIDATES[0]}
        kvs_say "Found $SITE_DIR"
        return 0
    fi
    if [ "$count" -eq 0 ]; then
        if [ "$OPT_COMMAND" = "detect" ]; then
            # detect is what the kvs-install setup runs over SSH.
            kvs_error "no KVS site found under $(kvs_search_roots); set IMPORT_REMOTE_DIR to its directory on this server"
        else
            kvs_error "no KVS site found under $(kvs_search_roots); name its directory as an argument, or set KVS_SITE_DIR or KVS_EXPORT_SEARCH_ROOTS"
        fi
        return 2
    fi
    if [ "$OPT_COMMAND" = "detect" ]; then
        kvs_error "several KVS sites found, listed as site_candidate_N on stdout"
    else
        kvs_error "several KVS sites found; name the one to export as an argument:"
        i=0
        while [ "$i" -lt "$count" ]; do
            kvs_say "  ${SITE_CANDIDATES[$i]}"
            i=$((i + 1))
        done
    fi
    return 2
}

#################################################################
# Database
#################################################################

# Escape the fixed part of a LIKE pattern: the table prefix ends with an
# underscore, which is a single character wildcard.
kvs_sql_like_escape() {
    local value="${1:-}"

    value=${value//\\/\\\\}
    value=${value//\'/\\\'}
    value=${value//%/\\%}
    value=${value//_/\\_}
    printf '%s' "$value"
}

kvs_detect_tools() {
    DB_CLIENT=""
    DB_DUMP_TOOL=""
    if command -v mariadb > /dev/null 2>&1; then
        DB_CLIENT="mariadb"
    elif command -v mysql > /dev/null 2>&1; then
        DB_CLIENT="mysql"
    fi
    if command -v mariadb-dump > /dev/null 2>&1; then
        DB_DUMP_TOOL="mariadb-dump"
    elif command -v mysqldump > /dev/null 2>&1; then
        DB_DUMP_TOOL="mysqldump"
    fi
    if RSYNC_PATH=$(type -P rsync); then
        case "$RSYNC_PATH" in
            /*) ;;
            *) RSYNC_PATH="$PWD/$RSYNC_PATH" ;;
        esac
        HAS_RSYNC="yes"
        # The setup reads it: rsync before 3.1.0 refuses an option its
        # parallel workers pass.
        RSYNC_VERSION=$("$RSYNC_PATH" --version 2> /dev/null < /dev/null | sed -n '1s/^rsync[[:space:]]*version[[:space:]]*\([0-9][0-9.]*\).*/\1/p')
    else
        HAS_RSYNC="no"
    fi
    kvs_choose_compressor
}

# DB_HOST is whatever the site was configured with: a bare host uses TCP,
# localhost uses the socket the client defaults to, host:port forces a port
# and host:/path names a socket, exactly like the PHP drivers read it. An
# IPv6 address takes its port in brackets, [::1]:3307, and comes alone
# bare or in brackets, ::1 or [::1]: a bare address holds several colons
# and no port, and the clients want it without the brackets. The
# arguments are shared by the client and the dump tool, so only what both
# accept goes here: the dump tool refuses the client's connect timeout.
# A port forces TCP: the clients take the host name localhost as the
# socket and would ignore the port, where PHP connects to it.
kvs_build_connection_args() {
    local port
    local host

    DB_CONN_ARGS=()
    case $DB_HOST_RAW in
        '' | localhost) ;;
        \[*\]:*)
            host=${DB_HOST_RAW%%]:*}
            port=${DB_HOST_RAW#*]:}
            if kvs_is_number "$port"; then
                DB_CONN_ARGS+=(--protocol=tcp -h "${host#\[}" -P "$port")
            else
                DB_CONN_ARGS+=(-h "$DB_HOST_RAW")
            fi
            ;;
        \[*\])
            host=${DB_HOST_RAW#\[}
            DB_CONN_ARGS+=(-h "${host%\]}")
            ;;
        *:/*)
            DB_CONN_ARGS+=(-S "${DB_HOST_RAW#*:}")
            ;;
        *:*:*)
            DB_CONN_ARGS+=(-h "$DB_HOST_RAW")
            ;;
        *:*)
            port=${DB_HOST_RAW##*:}
            if kvs_is_number "$port"; then
                DB_CONN_ARGS+=(--protocol=tcp -h "${DB_HOST_RAW%:*}" -P "$port")
            else
                DB_CONN_ARGS+=(-h "$DB_HOST_RAW")
            fi
            ;;
        *)
            DB_CONN_ARGS+=(-h "$DB_HOST_RAW")
            ;;
    esac
    if [ -n "$DB_USER" ]; then
        DB_CONN_ARGS+=(-u "$DB_USER")
    fi
}

# A [client] password in ~/.my.cnf or in $MYSQL_HOME/my.cnf beats MYSQL_PWD
# (option files win over the environment), so a root box with its own
# .my.cnf would log in as the site's user with the wrong password. Point the
# clients at no home; the system option files, and their socket path, still
# apply. Called inside the subshell that exports the password.
kvs_ignore_user_option_files() {
    export HOME=/nonexistent
    unset MYSQL_HOME
}

# One query for the numbers the summary shows: server version, tables of
# the prefix, size, and the tables on a non-transactional engine (MyISAM,
# Aria), which decide how the dump keeps the data consistent. A failure is
# not fatal: detect reports db_ok=no and the caller decides what to do.
# Once the database answers, kvs_probe_schema_objects counts the stored
# routines and events.
kvs_probe_database() {
    local like
    local query
    local out
    local err
    local status
    local line
    local utf8mb4_count
    local without_tabs

    DB_OK="no"
    DB_ERROR=""
    DB_SERVER_VERSION=""
    DB_TABLES="0"
    DB_SIZE_MB="0"
    DB_NON_TRANSACTIONAL="0"
    DB_SYSTEM_VERSIONED="0"
    DB_ROUTINES="0"
    DB_ROUTINES_UNREADABLE="0"
    DB_ROUTINES_ERROR=""
    DB_EVENTS="0"
    DB_EVENTS_ERROR=""
    DB_UTF8MB4="yes"
    if [ -z "$DB_CLIENT" ]; then
        DB_ERROR="no mariadb or mysql client in PATH=$(kvs_diagnostic_path "$PATH")"
        return 0
    fi
    if [ -z "$DB_NAME" ]; then
        DB_ERROR="no DB_DEVICE in $(kvs_diagnostic_path "$SITE_DIR")/admin/include/setup_db.php"
        return 0
    fi
    if [ -n "$DB_CONFIG_ERROR" ]; then
        DB_ERROR=$DB_CONFIG_ERROR
        return 0
    fi
    like=$(kvs_sql_like_escape "$TABLES_PREFIX")
    query="SELECT VERSION(), (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name LIKE '${like}%'), (SELECT ROUND(COALESCE(SUM(data_length + index_length), 0) / 1048576) FROM information_schema.tables WHERE table_schema = DATABASE()), (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' AND engine IS NOT NULL AND engine NOT IN ('InnoDB')), (SELECT COUNT(*) FROM information_schema.character_sets WHERE character_set_name = 'utf8mb4'), (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'SYSTEM VERSIONED')"
    TEMP_ERR_FILE=$(mktemp 2> /dev/null) || TEMP_ERR_FILE=""
    if [ -z "$TEMP_ERR_FILE" ]; then
        DB_ERROR="cannot create a temporary file"
        return 0
    fi
    # The password goes through the environment of the client and nowhere
    # else: an argument would show up in ps for every user on the box.
    out=$(
        # shellcheck disable=SC2030  # The subshell scope is the point: the
        # password must not stay in the environment of this script.
        export MYSQL_PWD="$DB_PASSWORD"
        kvs_ignore_user_option_files
        "$DB_CLIENT" --connect-timeout=10 ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} -N -B -e "$query" "$DB_NAME" 2> "$TEMP_ERR_FILE" < /dev/null
    )
    status=$?
    err=$(< "$TEMP_ERR_FILE")
    rm -f -- "$TEMP_ERR_FILE"
    TEMP_ERR_FILE=""
    if [ "$status" -ne 0 ]; then
        DB_ERROR=$(kvs_one_line "$err")
        if [ -z "$DB_ERROR" ]; then
            DB_ERROR="$DB_CLIENT exited with status $status"
        fi
        return 0
    fi
    line=${out%%$'\n'*}
    IFS=$'\t' read -r DB_SERVER_VERSION DB_TABLES DB_SIZE_MB DB_NON_TRANSACTIONAL utf8mb4_count DB_SYSTEM_VERSIONED <<< "$line"
    if [ -z "$DB_SERVER_VERSION" ]; then
        DB_ERROR="the probe query returned nothing"
        return 0
    fi
    without_tabs=${out//$'\t'/}
    if [ "$((${#out} - ${#without_tabs}))" -ne 5 ] ||
        ! kvs_is_uint "$DB_TABLES" || ! kvs_is_uint "$DB_SIZE_MB" ||
        ! kvs_is_uint "$DB_NON_TRANSACTIONAL" || ! kvs_is_uint "$DB_SYSTEM_VERSIONED" || [[ "$out" == *$'\n'* ]] ||
        { [ "${utf8mb4_count:-}" != 0 ] && [ "${utf8mb4_count:-}" != 1 ]; }; then
        DB_ERROR="invalid numeric database probe response"
        DB_TABLES=0 DB_SIZE_MB=0 DB_NON_TRANSACTIONAL=0 DB_SYSTEM_VERSIONED=0
        return 0
    fi
    # utf8mb4 exists from MySQL 5.5.3 and MariaDB 5.5; the stock MySQL 5.1
    # of CentOS 6 has none, and its mysqldump refuses the name.
    if [ "${utf8mb4_count:-}" = "0" ]; then
        DB_UTF8MB4="no"
    fi
    DB_OK="yes"
    kvs_probe_schema_objects
    return 0
}

# kvs_probe_query <query>: one query as the site's account, in its
# database. PROBE_OUT gets what it printed, PROBE_ERR the server's error
# line (or what the client wrote) when it fails; returns the client's
# status. The password goes through the environment of the client and
# nowhere else: an argument would show up in ps for every user on the box.
kvs_probe_query() {
    local status
    local err
    local error_line

    PROBE_OUT=""
    PROBE_ERR=""
    TEMP_ERR_FILE=$(mktemp 2> /dev/null) || TEMP_ERR_FILE=""
    if [ -z "$TEMP_ERR_FILE" ]; then
        PROBE_ERR="cannot create a temporary file"
        return 1
    fi
    PROBE_OUT=$(
        # shellcheck disable=SC2030,SC2031  # Same deliberate subshell as the probe.
        export MYSQL_PWD="$DB_PASSWORD"
        kvs_ignore_user_option_files
        "$DB_CLIENT" --connect-timeout=10 ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} -N -B -e "$1" "$DB_NAME" 2> "$TEMP_ERR_FILE" < /dev/null
    )
    status=$?
    err=$(< "$TEMP_ERR_FILE")
    rm -f -- "$TEMP_ERR_FILE"
    TEMP_ERR_FILE=""
    if [ "$status" -ne 0 ]; then
        # Newer clients write notes such as the TLS one before the error.
        error_line=$(printf '%s\n' "$err" | sed -n '/^ERROR /{p;q;}')
        PROBE_ERR=$(kvs_one_line "${error_line:-$err}")
        if [ -z "$PROBE_ERR" ]; then
            PROBE_ERR="$DB_CLIENT exited with status $status"
        fi
    fi
    return "$status"
}

# The stored routines and the events the dump must carry, each kind in a
# query of its own after the main probe: a server may fail to list one kind
# while the database answers, and the dump then goes on without it, with
# the warning kvs_require_dump_tool prints, as it did before the dump
# carried them. information_schema.routines fails with error 1805 when
# mysql.proc is older than the server (an upgrade without mysql_upgrade).
# routine_definition stays NULL to an account that neither defined the
# routine nor may read its body, and the dump tool then stops on it. The
# events are counted with SHOW EVENTS, the statement the dump tool runs
# for --events: it fails with error 1044 for an account without the EVENT
# privilege on the database, to which information_schema.events shows
# none, and with error 1577 on a server started with
# event_scheduler=DISABLED or whose mysql.event is older than the server.
kvs_probe_schema_objects() {
    local line
    local count

    DB_ROUTINES="0"
    DB_ROUTINES_UNREADABLE="0"
    DB_ROUTINES_ERROR=""
    DB_EVENTS="0"
    DB_EVENTS_ERROR=""
    if kvs_probe_query "SELECT COUNT(*), COALESCE(SUM(routine_definition IS NULL), 0) FROM information_schema.routines WHERE routine_schema = DATABASE()"; then
        IFS=$'\t' read -r DB_ROUTINES DB_ROUTINES_UNREADABLE <<< "${PROBE_OUT%%$'\n'*}"
        if ! kvs_is_number "$DB_ROUTINES" || ! kvs_is_number "$DB_ROUTINES_UNREADABLE"; then
            DB_ROUTINES="0"
            DB_ROUTINES_UNREADABLE="0"
            DB_ROUTINES_ERROR="the routine count came back unreadable"
        fi
    else
        DB_ROUTINES_ERROR=$PROBE_ERR
    fi
    if kvs_probe_query "SHOW EVENTS"; then
        count=0
        while IFS= read -r line; do
            [ -z "$line" ] || count=$((count + 1))
        done <<< "$PROBE_OUT"
        DB_EVENTS=$count
    else
        DB_EVENTS_ERROR=$PROBE_ERR
    fi
}

#################################################################
# Sizes and free space
#################################################################

# Megabytes used on the filesystems holding the site: the one under the
# site directory, plus the one under contents when that is a link or a
# mount to another disk. df answers at once and the site cannot be bigger
# than that, so it is the figure shown before the walk starts and the one
# left when the walk is cut short.
kvs_site_filesystem_used() {
    local path
    local line
    local device
    local used
    local mount
    local seen=""
    local total=0

    SITE_FS_USED_MB=""
    for path in "$SITE_DIR" "$SITE_DIR/contents"; do
        [ -d "$path" ] || continue
        # shellcheck disable=SC2217  # stdin is the script itself under bash -s.
        line=$(df -Pm -- "$path" 2> /dev/null < /dev/null | sed -n '2p') || line=""
        [ -n "$line" ] || continue
        read -r device _ used _ _ mount <<< "$line"
        kvs_is_number "$used" || continue
        case $seen in
            *"|$device $mount|"*) continue ;;
        esac
        seen="$seen|$device $mount|"
        total=$((total + used))
    done
    if [ -n "$seen" ]; then
        SITE_FS_USED_MB=$total
    fi
}

# The shallow and deep listings can run together when the job limit allows.
kvs_measure_jobs() {
    local jobs="${KVS_EXPORT_SIZE_JOBS:-}"

    if kvs_is_number "$jobs" && [ "$jobs" -ge 1 ]; then
        printf '%s' "$((10#$jobs))"
        return 0
    fi
    jobs=$(nproc 2> /dev/null < /dev/null) || jobs=""
    if ! kvs_is_number "$jobs"; then
        jobs=$(getconf _NPROCESSORS_ONLN 2> /dev/null) || jobs=""
    fi
    kvs_is_number "$jobs" || jobs=1
    [ "$jobs" -ge 1 ] || jobs=1
    [ "$jobs" -le 2 ] || jobs=2
    printf '%s' "$jobs"
}

# Read NUL-delimited starting paths. find -L diagnoses an ancestor loop
# before evaluating -prune. Open the parents of known loops one level at
# a time without following links, then batch unaffected siblings into the
# usual following walk. Depths remain relative to the site; filters holds
# the caller's find pruning expression (empty for the source inventory).
kvs_measure_find() {
    local min=$1 max=$2 path link split
    local -a roots=() depth=(-mindepth "$min")
    shift 2
    [ "$max" -lt 0 ] || depth+=(-maxdepth "$max")
    while IFS= read -r -d '' path; do
        split=no
        for link in ${ANCESTOR_LINKS[@]+"${ANCESTOR_LINKS[@]}"}; do
            [ "$path" != "$link" ] || continue 2
            [[ $link != "$path/"* ]] || split=yes
        done
        if [ "$split" = yes ]; then
            if [ "$min" -eq 0 ]; then
                find -H "$path" -maxdepth 0 ${filters[@]+"${filters[@]}"} "$@" || return 1
            fi
            if [ "$max" -ne 0 ]; then
                find -H "$path" -maxdepth 1 ${filters[@]+"${filters[@]}"} \
                    ! -path "$(kvs_glob_escape "$path")" -print0 |
                    kvs_measure_find "$((min > 0 ? min - 1 : 0))" "$((max > 0 ? max - 1 : max))" "$@" || return 1
            fi
        else
            roots+=("$path")
            if [ "${#roots[@]}" -ge 64 ]; then
                find -L ${roots[@]+"${roots[@]}"} ${depth[@]+"${depth[@]}"} ${filters[@]+"${filters[@]}"} "$@" || return 1
                roots=()
            fi
        fi
    done
    [ "${#roots[@]}" -eq 0 ] || find -L ${roots[@]+"${roots[@]}"} ${depth[@]+"${depth[@]}"} ${filters[@]+"${filters[@]}"} "$@"
}

# The entries the walk measures: everything three levels down
# (the id buckets of contents/, admin/*/*, static/*/*) and the files above
# that level. Together they hold the whole site but the directory inodes
# above them, a few kilobytes.
kvs_list_measure_units() {
    local dir="$1" jobs="$2" shallow_pid="" status=0
    local -a filters=()
    if (( jobs > 1 )); then
        kvs_measure_find 1 2 ! -type d -print0 < <(printf '%s\0' "$SITE_DIR") > "$dir/units" &
        shallow_pid=$!
    else
        kvs_measure_find 1 2 ! -type d -print0 < <(printf '%s\0' "$SITE_DIR") > "$dir/units" || return 1
    fi
    kvs_measure_find 3 3 -print0 < <(printf '%s\0' "$SITE_DIR") > "$dir/deep" || status=1
    [ -z "$shallow_pid" ] || wait "$shallow_pid" || status=1
    [ "$status" = 0 ] && cat "$dir/deep" >> "$dir/units"
}

# du describes the source entries. Measure the payload independently: removing
# an excluded bucket after counting each inode once loses its included aliases.
kvs_transfer_bytes() {
    local dir="$1" transport="$2" pattern path hard=no followed=no
    shift 2
    local -a filters=()
    # The inventory and capability probes disappear before the transfer.
    case $dir in "$SITE_DIR"/*) set -- "$@" "/${dir#"$SITE_DIR"/}" ;; esac
    if [ "$transport" = rsync ]; then
        local -a rsync_args=()
        kvs_rsync_options "$@"
        # A fresh destination emits one file record per payload, including
        # followed links. Hard-link records start with h and cost no data.
        LC_ALL=C rsync --dry-run --out-format='%i %l' ${rsync_args[@]+"${rsync_args[@]}"} -- "$SITE_DIR/" "$dir/empty/" |
            awk '$1 ~ /^cd/ { blocks++ }
                 $1 ~ /^(<|>)f/ { bytes += $2; blocks += int(($2 + 4095) / 4096) }
                 END { printf "%.0f %.0f\n", bytes, blocks * 4096 }'
    else
        for pattern in "$@"; do
            path=$(kvs_glob_escape "$SITE_DIR${pattern%/\*}")
            # A contents-only exclusion keeps the directory itself.
            [ "$pattern" = "${pattern%/\*}" ] || path="$path/*"
            filters+=( -path "$path" -prune -o )
        done
        # GNU and BusyBox tar differ on repeated names for a followed
        # symlink. Inspect the records made by this tar, including builds
        # without hard-link support, using empty files in the private stage.
        mkdir "$dir/probe" "$dir/unpack" &&
            : > "$dir/probe/a" && ln "$dir/probe/a" "$dir/probe/b" &&
            : > "$dir/probe/target" && ln -s target "$dir/probe/c" &&
            ln -s target "$dir/probe/d" || return 1
        "$TAR_CMD" -C "$dir/probe" -chf - a b c d | "$TAR_CMD" -C "$dir/unpack" -xf - || return 1
        [ ! "$dir/unpack/a" -ef "$dir/unpack/b" ] || hard=yes
        [ ! "$dir/unpack/c" -ef "$dir/unpack/d" ] || followed=yes
        kvs_measure_find 0 -1 -type d -exec stat -L -c d -- {} + -o \
            -type f -exec stat -L -c '%d %i %h %s' -- {} + < <(printf '%s\0' "$SITE_DIR") |
            LC_ALL=C awk -v hard="$hard" -v followed="$followed" '
                $1 == "d" { blocks++; next }
                ($3 > 1 ? hard : followed) == "yes" && seen[$1 ":" $2]++ { next }
                { bytes += $4; blocks += int(($4 + 4095) / 4096) }
                END { printf "%.0f %.0f\n", bytes, blocks * 4096 }
            '
    fi
}

# Count each followed name in both walks. BusyBox truncates apparent
# bytes when -b and -k are combined, and sparse files need their length.
# du -a ends with the total -s prints and has one line for each name. The
# apparent bytes and that count follow the path: the bound of the
# destination allocation is built on them. Only the line of the root is a
# total: a du killed on the way ends on the size of one file, and a site
# path can hold a line break.
kvs_root_size_kb() {
    local allocated apparent bytes="" names status=0
    allocated=$(du -aLlk "$1" 2>/dev/null | KVS_DU_ROOT=$1 LC_ALL=C awk '
        BEGIN { n = split(ENVIRON["KVS_DU_ROOT"], want, "\n"); if (n < 1) n = 1 }
        { last[NR % n] = $0 }
        END {
            kb = ""
            if (NR >= n) {
                line = last[(NR - n + 1) % n]
                i = index(line, "\t")
                if (i > 1 && substr(line, 1, i - 1) !~ /[^0-9]/ && substr(line, i + 1) == (want[1] "")) {
                    kb = substr(line, 1, i - 1)
                    for (j = 2; j <= n; j++) if ((last[(NR - n + j) % n] "") != (want[j] "")) kb = ""
                }
            }
            printf "%s\t%d\n", kb, NR
        }') || status=$?
    names=${allocated##*$'\t'}
    allocated=${allocated%%$'\t'*}
    if [[ ! $allocated =~ ^[0-9]+$ ]]; then
        [ "$status" != 0 ] || status=1
        return "$status"
    fi
    if [ "$status" = 0 ]; then
        apparent=$(du -sLlb "$1" 2>/dev/null) || status=$?
        apparent=${apparent%%$'\t'*}
        if [[ $apparent =~ ^[0-9]+$ ]]; then
            bytes=$apparent
            apparent=$(((apparent + 1023) / 1024))
            if (( apparent > allocated )); then allocated=$apparent; fi
        elif [ "$status" = 0 ]; then
            status=1
        fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$allocated" "$1" "$bytes" "$names"
    return "$status"
}

# The first record announces the name count. Subsequent NUL-terminated
# size records come from one du, which can omit hard-linked operands.
kvs_measure_worker() {
    local SITE_DIR="$1" dir="$2" jobs="$3" transport="$4" total=0 size bytes apparent names status=0
    shift 4
    if [ -n "$dir" ]; then
        if kvs_list_measure_units "$dir" "$jobs" 2>/dev/null; then
            while IFS= read -r -d '' _; do
                total=$((total + 1))
            done < "$dir/units"
        else
            printf 'WARNING: the list of entries could not be written or enumerated; measuring the site in one pass\n' >&2
        fi
    fi
    printf 'names %d\0' "$((total > 0 ? total : 1))"
    if [ "$total" -gt 0 ] && du -sLk -0 --files0-from=/dev/null >/dev/null 2>&1; then
        printf 'per-entry\0'
        du -sLk -0 --files0-from="$dir/units" 2>/dev/null || return
    elif [ "${#ANCESTOR_LINKS[@]}" -gt 0 ]; then
        [ "$total" -gt 0 ] || return 1
        printf 'per-entry\0'
        local unit
        while IFS= read -r -d '' unit; do
            size=$(du -sLk "$unit") || return 1
            printf '%s\t%s\0' "${size%%$'\t'*}" "$unit"
        done < "$dir/units"
        size=""
    else
        # Apparent size includes sparse extents; -l charges every name. The
        # unfiltered root can bound the payload but cannot prove its size.
        size=$(kvs_root_size_kb "$SITE_DIR") || status=$?
        # Even a failed traversal can emit a valid subtotal for its root.
        if [[ $size != *$'\t'* || ! ${size%%$'\t'*} =~ ^[0-9]+$ ]]; then
            [ "$status" != 0 ] || status=1
            return "$status"
        fi
        printf '%s\t%s\0' "${size%%$'\t'*}" "$SITE_DIR"
        [ "$status" = 0 ] || return "$status"
        names=${size##*$'\t'}
        apparent=${size%$'\t'*}
        apparent=${apparent##*$'\t'}
        size=${size%%$'\t'*}
    fi
    if [ "$total" -gt 0 ] && bytes=$(kvs_transfer_bytes "$dir" "$transport" "$@"); then
        printf 'payload %s\0' "$bytes"
    elif [ -z "${size:-}" ]; then
        # Per-entry du may count a followed name once for several entries. Only the
        # successful root pass above supplies a usable unfiltered bound.
        return 1
    else
        # The copy rounds every file up to whole 4 KiB blocks and spends one
        # on each directory, which neither total above shows for sparse,
        # inlined or compressed files. One block for each name on top of the
        # apparent bytes covers that. A name holding a line break counts
        # twice, which keeps the bound one.
        apparent=$(((apparent + names * 4096 + 1023) / 1024))
        (( apparent > size )) || apparent=$size
        printf 'upper-bound %s\0' "$apparent"
    fi
}

# Save the group ID before releasing the worker. Job control gives the
# coprocess its own group on hosts without setsid, including noninteractive
# bash -s. Its children must inherit that group, even after reparenting.
kvs_start_measure() {
    local monitor=no session=no
    [[ $- != *m* ]] || monitor=yes
    if command -v setsid >/dev/null; then
        session=yes
        set +m
    else
        set -m
    fi
    coproc KVS_WALK {
        set +m
        IFS= read -r _ || exit 1
        if [ "$session" = yes ]; then
            export TAR_CMD
            # shellcheck disable=SC2016  # The session shell unpacks its own arguments.
            exec setsid "$BASH" -o pipefail -c "$(declare -f kvs_measure_find kvs_list_measure_units kvs_measure_worker kvs_transfer_bytes kvs_root_size_kb kvs_rsync_options kvs_glob_escape)"'
                count=$1
                shift
                ANCESTOR_LINKS=("${@:1:count}")
                shift "$count"
                kvs_measure_worker "$@"
            ' _ "${#ANCESTOR_LINKS[@]}" ${ANCESTOR_LINKS[@]+"${ANCESTOR_LINKS[@]}"} "$SITE_DIR" "$MEASURE_DIR" "$@"
        fi
        kvs_measure_worker "$SITE_DIR" "$MEASURE_DIR" "$@"
    }
    MEASURE_PID=$!
    exec 3<&"${KVS_WALK[0]}"
    if [ "$monitor" = yes ]; then set -m; else set +m; fi
    printf '\n' >&"${KVS_WALK[1]}"
}

kvs_stop_measure() {
    [ -n "$MEASURE_PID" ] || return 0
    kill -KILL -- "-$MEASURE_PID" 2>/dev/null || true
    # setsid might not yet have run if the exporter itself was interrupted.
    kill -KILL "$MEASURE_PID" 2>/dev/null || true
    wait "$MEASURE_PID" 2>/dev/null || true
    MEASURE_PID=""
}

# One line of du -sk: kilobytes, a tab, the path. The kilobytes also go
# to the buckets of the directories above the entry, up to three levels
# down, which is what the report of the entries reads.
kvs_add_measure_line() {
    local size="${1%%$'\t'*}"
    local path="${1#*$'\t'}"
    local rel
    local key

    kvs_is_number "$size" || return 1
    MEASURE_KB=$((MEASURE_KB + size))
    MEASURE_COUNT=$((MEASURE_COUNT + 1))
    rel=${path#"$SITE_DIR/"}
    [ "$rel" != "$path" ] || return 0
    key=${rel%%/*}
    MEASURE_ENTRY_KB[$key]=$((${MEASURE_ENTRY_KB[$key]:-0} + size))
    [ "$key" != "$rel" ] || return 0
    rel=${rel#*/}
    key="$key/${rel%%/*}"
    MEASURE_ENTRY_KB[$key]=$((${MEASURE_ENTRY_KB[$key]:-0} + size))
    [ "${rel%%/*}" != "$rel" ] || return 0
    rel=${rel#*/}
    key="$key/${rel%%/*}"
    MEASURE_ENTRY_KB[$key]=$((${MEASURE_ENTRY_KB[$key]:-0} + size))
    return 0
}

# Linux uptime is monotonic and includes hundredths, even on Bash 4.2.
# SECONDS alone can tick just after a short measurement starts.
kvs_measure_ticks() {
    local uptime
    if { read -r uptime _ < /proc/uptime; } 2>/dev/null && [[ $uptime =~ ^[0-9]+\.[0-9][0-9]$ ]]; then
        now=$((10#${uptime/./}))
    else
        now=$((SECONDS * 100))
    fi
}

# Report source inventory progress while du visits the directory buckets.
# Measure the filtered payload separately. If the walk is interrupted the
# received subtotal describes the source entries reached so far.
kvs_measure_site() {
    local jobs
    local total=0
    local line
    local status
    local start
    local last
    local elapsed=0
    local timed_out="no"
    local worker_status=0 pending="" invalid=no
    local now=0 deadline=0 remaining read_timeout=1
    local payload="" allocation="" bound=no bound_kb="" transport=tar

    SITE_SIZE_MB="0"
    SITE_SIZE_STATUS="skipped"
    SITE_SIZE_SECONDS="0"
    SITE_SIZE_ENTRIES="0"
    SITE_SIZE_ENTRIES_TOTAL="0"
    MEASURE_KB=0
    MEASURE_COUNT=0
    MEASURE_ENTRY_KB=()
    MEASURE_PER_ENTRY="no"
    kvs_site_filesystem_used
    if [ "$OPT_MEASURE_SIZE" != "yes" ]; then
        kvs_say "Site size: not measured (--no-size); the filesystem holding the site uses $(kvs_human_mb "$SITE_FS_USED_MB")"
        return 0
    fi
    start=$SECONDS
    if [ "$OPT_SIZE_TIMEOUT" -gt 0 ]; then
        kvs_measure_ticks
        deadline=$((now + 10#$OPT_SIZE_TIMEOUT * 100))
    fi
    jobs=$(kvs_measure_jobs)
    MEASURE_DIR=$(mktemp -d 2> /dev/null) || MEASURE_DIR=""
    if [ -n "$SITE_FS_USED_MB" ]; then
        kvs_say "The filesystem holding the site uses $(kvs_human_mb "$SITE_FS_USED_MB")."
    fi
    if [ "$OPT_SIZE_TIMEOUT" -gt 0 ]; then
        kvs_say "Measuring the site size for at most $(kvs_elapsed "$OPT_SIZE_TIMEOUT")..."
    else
        kvs_say "Measuring the site size, this can take a while on a large installation (--size-timeout bounds it, --no-size skips it)..."
    fi
    if [ "$OPT_COMMAND" = detect ] && [ "$HAS_RSYNC" = yes ]; then transport=rsync; fi
    kvs_start_measure "$jobs" "$transport" ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}
    last=$start
    while :; do
        line=""
        status=0
        IFS= read -r -t "$read_timeout" -d '' line <&3 || status=$?
        elapsed=$((SECONDS - start))
        if [ "$deadline" -gt 0 ] && [ "$((elapsed + 1))" -ge "$OPT_SIZE_TIMEOUT" ]; then
            kvs_measure_ticks
            remaining=$((deadline - now))
            if [ "$remaining" -le 0 ]; then
                timed_out=yes
                kvs_stop_measure
                break
            fi
            if [ "$remaining" -lt 100 ]; then
                printf -v read_timeout '0.%02d' "$remaining"
            fi
        fi
        pending+=$line
        if [ "$status" = 0 ]; then
            case $pending in
                'names '*) total=${pending#names } ;;
                'payload '*)
                    read -r payload allocation <<< "${pending#payload }"
                    kvs_is_number "$payload" && kvs_is_number "$allocation" || invalid=yes
                    ;;
                'upper-bound '*)
                    bound=yes
                    bound_kb=${pending#upper-bound }
                    kvs_is_number "$bound_kb" || invalid=yes
                    ;;
                per-entry) MEASURE_PER_ENTRY=yes ;;
                *) kvs_add_measure_line "$pending" || invalid=yes ;;
            esac
            pending=""
        elif [ "$status" -le 128 ]; then
            wait "$MEASURE_PID" || worker_status=$?
            # A wrapper can leave a helper with its output redirected.
            kill -KILL -- "-$MEASURE_PID" 2>/dev/null || true
            MEASURE_PID=""
            break
        fi
        if [ $((SECONDS - last)) -ge 10 ]; then
            kvs_say "  $MEASURE_COUNT of $total entries, $(kvs_human_mb "$((MEASURE_KB / 1024))") so far, $(kvs_elapsed "$elapsed")"
            last=$SECONDS
        fi
    done
    exec 3<&-
    rm -rf -- "$MEASURE_DIR"
    MEASURE_DIR=""
    SITE_SIZE_SECONDS=$((SECONDS - start))
    SITE_TOTAL_MB=$((MEASURE_KB / 1024))
    SITE_SIZE_MB=$SITE_TOTAL_MB
    SITE_SIZE_ENTRIES=$MEASURE_COUNT
    SITE_SIZE_ENTRIES_TOTAL=$total
    if [ "$timed_out" = "yes" ]; then
        SITE_SIZE_STATUS="incomplete"
        kvs_warn "site size measurement cut short after $(kvs_elapsed "$SITE_SIZE_SECONDS"): $(kvs_human_mb "$SITE_SIZE_MB") measured on source in $MEASURE_COUNT of $total entries; --size-timeout 0 measures it all"
        return 0
    fi
    if [ "$OPT_JSON" = yes ] && { [ "$worker_status" != 0 ] || [ "$invalid" = yes ] ||
        [ -n "$pending" ] || [ "$MEASURE_COUNT" -eq 0 ] || [ "$total" -le 0 ] ||
        { [ "$bound" = no ] && [ -z "$payload" ]; }; }; then
        SITE_SIZE_STATUS=failed
        kvs_add_json_error storage measurement_failed "site measurement failed (exit $worker_status, $MEASURE_COUNT of $total entries measured)" 1
        return 1
    fi
    if [ "$MEASURE_COUNT" -eq 0 ]; then
        SITE_SIZE_STATUS="failed"
        kvs_warn "could not measure the size of $SITE_DIR"
        return 0
    fi
    if [ "$worker_status" != 0 ] || [ "$invalid" = yes ] || [ -n "$pending" ] || [ "$total" -le 0 ] ||
        { [ "$bound" = no ] && [ -z "$payload" ]; }; then
        SITE_SIZE_STATUS="incomplete"
        kvs_warn "site size measurement incomplete: measured $MEASURE_COUNT of $total entries"
        return 0
    fi
    # Successful du accounted for every listed name, including aliases.
    SITE_SIZE_ENTRIES=$total
    if [ "$bound" = yes ]; then
        SITE_SIZE_STATUS=upper_bound
        SITE_SIZE_MB=$(((MEASURE_KB + 1023) / 1024))
        SITE_REQUIRED_MB=$(((bound_kb + 1023) / 1024))
        kvs_say "Site size: at most $(kvs_human_mb "$SITE_SIZE_MB") (unfiltered root)"
        return 0
    fi
    SITE_SIZE_STATUS=exact
    SITE_REQUIRED_MB=$(((allocation + 1048575) / 1048576))
    SITE_SIZE_MB=$((payload / 1048576))
    kvs_say "Site size: $(kvs_human_mb "$SITE_SIZE_MB") ($total entries, $(kvs_elapsed "$SITE_SIZE_SECONDS"))"
}

#################################################################
# What the site holds, and what leaves with it
#################################################################

# The directories a stock KVS site has at its root. Anything else there is
# not KVS (an old backup, another site, a tool's scratch space): it is
# reported with its size and travels unless excluded, except hidden
# entries, which stay behind unless included.
KVS_ROOT_DIRS=" _INSTALL admin blocks contents langs player static template tmp "
# Directories KVS fills by itself, temporary files and compiled templates:
# their content never travels, the directories do, empty.
KVS_TRANSIENT_DIRS=" tmp admin/data/tmp admin/smarty/cache admin/smarty/template-c admin/smarty/template-c-site "
# The query logs of the KVS debug switch ($config['sql_debug'] in setup.php,
# a line KVS support adds by hand): every query of every request, gigabytes
# on a busy site, of no use to the new server, which starts with the switch
# off. They stay behind unless included.
KVS_DEBUG_LOGS=" admin/logs/debug_sql.txt admin/logs/debug_sql_get.txt admin/logs/debug_sql_post.txt "
# Directories worth a line of their own in the report when present.
KVS_REPORTED_DIRS="admin/logs admin/data/backup"
# Filesystem types that mean the data lives on another machine: a storage
# server mounted here, most likely, which the new server has no use for.
KVS_NETWORK_FS=" nfs nfs4 cifs smb2 smb3 smbfs glusterfs ceph fuse.ceph fuse.sshfs fuse.rclone fuse.s3fs fuse.gcsfuse fuse.glusterfs fuse.curlftpfs fuse.davfs2 davfs 9p lustre afs "

kvs_in_word_list() {
    case " $2 " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# kvs_path_listed <relative path> <paths...>: the path, or a parent of it,
# is among the arguments. KVS_LISTED is the closest of them.
kvs_path_listed() {
    local rel="$1"
    local item

    shift
    KVS_LISTED=""
    for item in "$@"; do
        case $rel/ in
            "$item"/*) [ "${#item}" -lt "${#KVS_LISTED}" ] || KVS_LISTED=$item ;;
        esac
    done
    [ -n "$KVS_LISTED" ]
}

kvs_path_under() {
    case $1 in
        "$2" | "$2"/*) return 0 ;;
    esac
    return 1
}

# The filesystem type holding a path, through the symbolic links: findmnt
# where util-linux is, the stat of the filesystem otherwise.
kvs_fs_type() {
    local path="$1"
    local type=""

    type=$(findmnt -T "$path" -n -o FSTYPE 2> /dev/null < /dev/null) || type=""
    type=${type%%$'\n'*}
    if [ -z "$type" ]; then
        type=$(stat -f -c %T "$path" 2> /dev/null < /dev/null) || type=""
    fi
    printf '%s' "$type"
}

# kvs_file_mb <path>: the size of one file in MB, empty when unknown.
kvs_file_mb() {
    local bytes

    bytes=$(stat -L -c %s -- "$1" 2> /dev/null < /dev/null) ||
        bytes=$(stat -L -f %z -- "$1" 2> /dev/null < /dev/null) || bytes=""
    if kvs_is_number "$bytes"; then
        printf '%s' "$((bytes / 1048576))"
    fi
}

# Dereferencing a directory link back to its parent tree would copy that
# tree again. Compare resolved paths, including when contents is a link.
kvs_link_to_ancestor() {
    local target
    [ -L "$1" ] && kvs_resolve "$1" || return 1
    target=$KVS_RESOLVED
    [[ "$SITE_DIR/" != "${target%/}/"* ]] || return 0
    kvs_resolve "${1%/*}" || return 1
    [[ "$KVS_RESOLVED/" = "${target%/}/"* ]]
}

# kvs_entry_kind <relative path>: debuglog, transient, network:<fs>,
# ancestor-link, hidden, extra or kvs.
kvs_entry_kind() {
    local rel="$1"
    local name="${rel##*/}"
    local fs

    if kvs_link_to_ancestor "$SITE_DIR/$rel"; then
        printf 'ancestor-link'
        return 0
    fi
    if kvs_in_word_list "$rel" "$KVS_DEBUG_LOGS"; then
        printf 'debuglog'
        return 0
    fi
    if kvs_in_word_list "$rel" "$KVS_TRANSIENT_DIRS"; then
        printf 'transient'
        return 0
    fi
    fs=$(kvs_fs_type "$SITE_DIR/$rel")
    if [ -n "$fs" ] && kvs_in_word_list "$fs" "$KVS_NETWORK_FS"; then
        printf 'network:%s' "$fs"
        return 0
    fi
    case $rel in
        */*)
            printf 'kvs'
            return 0
            ;;
    esac
    case $name in
        .*)
            printf 'hidden'
            return 0
            ;;
    esac
    if kvs_in_word_list "$rel" "$KVS_ROOT_DIRS"; then
        printf 'kvs'
    else
        printf 'extra'
    fi
}

# Validate directory names while they are still NUL-delimited. Only then
# may sort and the report treat a line as a complete relative path.
kvs_candidate_directories() {
    local path rel
    {
        find -H "$1" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) -print0 || {
            kvs_error "cannot scan candidate directories in $(printf '%q' "$1")"
            return 1
        }
    } |
        while IFS= read -r -d '' path; do
            [ -d "$path" ] || continue
            rel=${path#"$SITE_DIR/"}
            if [ "$OPT_JSON" = yes ]; then
                printf '%s\0' "$rel"
                continue
            fi
            if kvs_has_control_char "$rel" || [[ "$rel" = *'|'* ]]; then
                kvs_error "cannot represent directory $(printf '%q' "$rel") in the export plan; rename it before retrying"
                return 1
            fi
            printf '%s\n' "$rel"
        done | if [ "$OPT_JSON" = yes ]; then cat; else LC_ALL=C sort; fi
}

# The entries the report lists: the directories at the root, the ones
# under contents/, the few under admin/ that grow on their own, and the
# query logs of the debug switch when present.
kvs_list_entry_candidates() (
    local rel
    set -o pipefail
    {
        kvs_candidate_directories "$SITE_DIR" || exit 1
        if [ -d "$SITE_DIR/contents" ] && ! kvs_link_to_ancestor "$SITE_DIR/contents"; then
            kvs_candidate_directories "$SITE_DIR/contents" || exit 1
        fi
        for rel in $KVS_REPORTED_DIRS $KVS_TRANSIENT_DIRS; do
            if [ -d "$SITE_DIR/$rel" ]; then
                if [ "$OPT_JSON" = yes ]; then printf '%s\0' "$rel"; else printf '%s\n' "$rel"; fi
            fi
        done
        for rel in $KVS_DEBUG_LOGS; do
            if [ -f "$SITE_DIR/$rel" ]; then
                if [ "$OPT_JSON" = yes ]; then printf '%s\0' "$rel"; else printf '%s\n' "$rel"; fi
            fi
        done
    } < /dev/null | if [ "$OPT_JSON" = yes ]; then
        LC_ALL=C sort -zu
    else
        awk '!seen[$0]++'
    fi
)

# kvs_entry_index <relative path>: its position in the entry arrays.
kvs_entry_index() {
    local rel="$1"
    local i=0

    while [ "$i" -lt "${#ENTRY_PATHS[@]}" ]; do
        if [ "${ENTRY_PATHS[$i]}" = "$rel" ]; then
            printf '%s' "$i"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# kvs_entry_has_excluded_parent <index>: an excluded entry above it, so it
# leaves with that one and counts once.
kvs_entry_has_excluded_parent() {
    local i="$1"
    local j=0

    while [ "$j" -lt "${#ENTRY_PATHS[@]}" ]; do
        if [ "$j" -ne "$i" ] && [ "${ENTRY_STATE[$j]}" = "excluded" ]; then
            case ${ENTRY_PATHS[$i]} in
                "${ENTRY_PATHS[$j]}"/*) return 0 ;;
            esac
        fi
        j=$((j + 1))
    done
    return 1
}

# A path named with --exclude or --include that is not under the site
# directory (an absolute path typed for it, a typo) leaves nothing behind
# and takes nothing along. It was listed "excluded (named with --exclude)"
# while the directory the operator meant was archived in full, so it is
# reported here and dropped from the entries and the patterns. Not an
# error: the import replays IMPORT_EXCLUDE on every pass, and a path gone
# since the first one must not stop the next. A dangling symlink is under
# the site: tar meets it, so it can be named.
kvs_drop_missing_path_options() {
    local rel
    local -a kept=()

    for rel in ${OPT_EXCLUDES[@]+"${OPT_EXCLUDES[@]}"}; do
        if [ -e "$SITE_DIR/$rel" ] || [ -L "$SITE_DIR/$rel" ]; then
            kept+=("$rel")
        else
            kvs_warn "--exclude $rel: no such path under $SITE_DIR (paths are relative to the site directory), nothing is left behind for it"
        fi
    done
    OPT_EXCLUDES=(${kept[@]+"${kept[@]}"})
    kept=()
    for rel in ${OPT_INCLUDES[@]+"${OPT_INCLUDES[@]}"}; do
        if [ -e "$SITE_DIR/$rel" ] || [ -L "$SITE_DIR/$rel" ]; then
            kept+=("$rel")
        else
            kvs_warn "--include $rel: no such path under $SITE_DIR (paths are relative to the site directory), nothing is taken along for it"
        fi
    done
    OPT_INCLUDES=(${kept[@]+"${kept[@]}"})
}

# kvs_warn_outside_backups: say that the archives of the KVS backup plugin
# stay behind when its folder is out of the site, as in the Docker stack of
# kvs-install, which keeps them in a volume this server only sees from its
# containers. The settings are a serialized PHP array, lengths in bytes.
kvs_warn_outside_backups() {
    local file="$SITE_DIR/admin/data/plugins/backup/data.dat"
    local folder where=""

    [ "$OPT_DUMP_ONLY" != yes ] || return 0
    [ -f "$file" ] && [ -r "$file" ] || return 0
    folder=$(
        LC_ALL=C
        { data=$(cat "$file"); } 2> /dev/null
        re='s:13:"backup_folder";s:([0-9]{1,4}):"'
        [[ $data =~ $re ]] || exit 0
        data=${data#*"${BASH_REMATCH[0]}"}
        size=$((10#${BASH_REMATCH[1]}))
        [ "${data:size:1}" = '"' ] || exit 0
        printf '%s' "${data:0:size}"
    )
    while [[ "$folder" == ?*/ ]]; do folder=${folder%/}; done
    case $folder in
        /PATH/admin/data/backup) return 0 ;;
        /*) ;;
        *) return 0 ;;
    esac
    if kvs_path_under "$folder" "$SITE_DIR"; then return 0; fi
    if [ -n "$PROJECT_PATH" ] && kvs_path_under "$folder" "${PROJECT_PATH%/}"; then return 0; fi
    if [ -d "$folder" ] && [ -r "$folder" ] && [ -z "$(find -H "$folder" -mindepth 1 -maxdepth 1 ! -name .htaccess 2> /dev/null < /dev/null)" ]; then
        return 0
    fi
    case $folder in
        /var/lib/kvs-backups/*) where=" (the kvs-backups volume of its Docker stack)" ;;
    esac
    kvs_warn "the backup plugin of KVS keeps its archives in $(kvs_printable "$folder")$where, out of the site directory: they do not travel with the site, copy them yourself to keep them"
}

# Decide what travels before measuring the payload.
kvs_collect_entries() {
    local candidates rel listing
    local kind
    local state
    local i
    local named

    kvs_drop_missing_path_options
    ENTRY_PATHS=()
    ANCESTOR_LINKS=()
    ENTRY_MB=()
    ENTRY_KIND=()
    ENTRY_STATE=()
    EXCLUDE_PATTERNS=()
    local -a paths=()
    if [ "$OPT_JSON" = yes ]; then
        # JSON can represent names with line breaks. Keep the list NUL-delimited
        # and check the producer's exit status before trusting any entries.
        TEMP_ERR_FILE=$(mktemp) || return 1
        if ! kvs_list_entry_candidates > "$TEMP_ERR_FILE"; then
            rm -f -- "$TEMP_ERR_FILE"
            TEMP_ERR_FILE=""
            SITE_SIZE_STATUS=failed
            kvs_error "cannot list site directories"
            return 1
        fi
        while IFS= read -r -d '' rel; do paths+=("$rel"); done < "$TEMP_ERR_FILE"
        rm -f -- "$TEMP_ERR_FILE"
        TEMP_ERR_FILE=""
    else
        candidates=$(kvs_list_entry_candidates) || return 1
        while IFS= read -r rel; do paths+=("$rel"); done <<< "$candidates"
    fi
    for rel in ${paths[@]+"${paths[@]}"}; do
        [ -n "$rel" ] || continue
        kind=$(kvs_entry_kind "$rel")
        state="copied"
        case $kind in
            transient | hidden | network:* | debuglog) state="excluded" ;;
        esac
        # Of an excluded and an included path, the closest one decides:
        # --include contents --exclude contents/videos_sources leaves the
        # sources behind.
        named=""
        if kvs_path_listed "$rel" ${OPT_EXCLUDES[@]+"${OPT_EXCLUDES[@]}"}; then
            state="excluded"
            named=$KVS_LISTED
        fi
        if [ "$kind" != "transient" ] && kvs_path_listed "$rel" ${OPT_INCLUDES[@]+"${OPT_INCLUDES[@]}"} &&
            [ "${#KVS_LISTED}" -ge "${#named}" ]; then
            state="copied"
        fi
        if [ "$kind" = ancestor-link ]; then
            ANCESTOR_LINKS+=("$SITE_DIR/$rel")
            if [ "$state" = copied ] && [ "$OPT_COMMAND" = detect ] && [ "$HAS_RSYNC" = yes ]; then
                # Ask this rsync about the link using the transfer root.
                # --dirs lists the operand without recursing if it follows it.
                listing=$(LC_ALL=C rsync --list-only --dirs --links --copy-unsafe-links --relative --no-implied-dirs \
                    -- "$SITE_DIR/./$rel" < /dev/null) || { kvs_error "cannot inspect ancestor link $(printf '%q' "$rel") with rsync"; return 1; }
                case $listing in
                    l*) ;;
                    d*) state=excluded ;;
                    *) kvs_error "unexpected rsync listing for ancestor link $(printf '%q' "$rel")"; return 1 ;;
                esac
            else
                state=excluded
            fi
        fi
        if [ "$OPT_JSON" = yes ] && [ "$state" = copied ] && [ -d "$SITE_DIR/$rel" ] &&
            { [ ! -r "$SITE_DIR/$rel" ] || [ ! -x "$SITE_DIR/$rel" ]; }; then
            SITE_SIZE_STATUS=failed
            kvs_add_json_error storage unreadable_entry "site entry cannot be read: $rel" 1
        fi
        ENTRY_PATHS+=("$rel")
        ENTRY_MB+=("")
        ENTRY_KIND+=("$kind")
        ENTRY_STATE+=("$state")
    done
    # An excluded path that is no listed entry (one bucket of contents/, a
    # directory deeper down) still leaves, with its size when the walk
    # counted it apart.
    for rel in ${OPT_EXCLUDES[@]+"${OPT_EXCLUDES[@]}"}; do
        if kvs_entry_index "$rel" > /dev/null; then
            continue
        fi
        ENTRY_PATHS+=("$rel")
        ENTRY_MB+=("")
        ENTRY_KIND+=("named")
        ENTRY_STATE+=("excluded")
    done
    # A path stays behind with the directory above it, included or not.
    for i in ${ENTRY_PATHS[@]+"${!ENTRY_PATHS[@]}"}; do
        [ "${ENTRY_STATE[$i]}" = excluded ] || continue
        for rel in ${OPT_INCLUDES[@]+"${OPT_INCLUDES[@]}"}; do
            case $rel in
                "${ENTRY_PATHS[$i]}"/*) ;;
                *) continue ;;
            esac
            if [ "${ENTRY_KIND[$i]}" = transient ]; then
                kvs_warn "--include $rel: the content of ${ENTRY_PATHS[$i]} never travels, KVS rebuilds it"
            else
                kvs_warn "--include $rel: ${ENTRY_PATHS[$i]} stays behind, and this path with it; use --include ${ENTRY_PATHS[$i]}, with --exclude for what must not travel"
            fi
        done
    done
    i=0
    while [ "$i" -lt "${#ENTRY_PATHS[@]}" ]; do
        if [ "${ENTRY_STATE[$i]}" = copied ] && kvs_entry_has_excluded_parent "$i"; then ENTRY_STATE[i]=excluded; fi
        if [ "${ENTRY_KIND[$i]}" = ancestor-link ]; then
            if kvs_entry_has_excluded_parent "$i"; then ENTRY_STATE[i]=excluded; fi
            if [ "${ENTRY_STATE[$i]}" = excluded ] && [ "$OPT_DUMP_ONLY" != yes ]; then
                rel=${ENTRY_PATHS[$i]}
                kvs_link_text "$SITE_DIR/$rel" || { kvs_error "cannot read ancestor link $(printf '%q' "$rel")"; return 1; }
                printf 'NOTE: ancestor link %q -> %q is excluded. Recreate it in the site directory on the new server with ln -s -- %q %q\n' \
                    "$rel" "$KVS_LINK_TEXT" "$KVS_LINK_TEXT" "$rel" >&2
            fi
        fi
        if [ "${ENTRY_STATE[$i]}" = "excluded" ] && ! kvs_entry_has_excluded_parent "$i"; then
            if [ "${ENTRY_KIND[$i]}" = "transient" ]; then
                EXCLUDE_PATTERNS+=("/${ENTRY_PATHS[$i]}/*")
            else
                EXCLUDE_PATTERNS+=("/${ENTRY_PATHS[$i]}")
            fi
        fi
        i=$((i + 1))
    done
    kvs_warn_outside_backups
}

kvs_fill_entry_sizes() {
    local i rel size_kb
    for i in "${!ENTRY_PATHS[@]}"; do
        rel=${ENTRY_PATHS[i]}
        if [ "$MEASURE_PER_ENTRY" = yes ] && [ -n "${MEASURE_ENTRY_KB[$rel]+set}" ]; then
            # Bash 4.2 parses a subscript in arithmetic a second time.
            # Keep arbitrary path characters out of that expression.
            size_kb=${MEASURE_ENTRY_KB[$rel]}
            ENTRY_MB[i]=$((size_kb / 1024))
        elif [ "${ENTRY_KIND[i]}" = debuglog ]; then
            ENTRY_MB[i]=$(kvs_file_mb "$SITE_DIR/$rel")
        elif [ "$MEASURE_PER_ENTRY" = yes ] && [ "${ENTRY_KIND[i]}" != named ]; then
            ENTRY_MB[i]=0
        fi
    done
}

# The storage servers of the site, from its database: title, path, whether
# KVS reaches it remotely, where the path falls, first URL. A local storage
# server outside the site directory holds content this export does not
# carry and a path the import does not rewrite; a remote one stays where it
# is and keeps serving. Older schemas without these columns answer nothing.
kvs_probe_servers() {
    local query
    local out
    local line
    local title
    local path
    local remote
    local urls
    local placement
    local project="$PROJECT_PATH"
    local err_file=/dev/null err status

    SERVER_LINES=()
    [ "$DB_OK" = "yes" ] || return 0
    query="SELECT title, path, is_remote, SUBSTRING_INDEX(urls, '\\n', 1) FROM ${TABLES_PREFIX}admin_servers ORDER BY server_id"
    if [ "$OPT_JSON" = yes ]; then
        TEMP_ERR_FILE=$(mktemp 2> /dev/null) || TEMP_ERR_FILE=""
        if [ -z "$TEMP_ERR_FILE" ]; then
            kvs_add_json_error storage_servers inspection_failed 'cannot create a temporary diagnostic file' 1
            return 0
        fi
        err_file=$TEMP_ERR_FILE
    fi
    out=$(
        # shellcheck disable=SC2030,SC2031  # Same deliberate subshell as the probe.
        export MYSQL_PWD="$DB_PASSWORD"
        kvs_ignore_user_option_files
        "$DB_CLIENT" --connect-timeout=10 ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} -N -B -e "$query" "$DB_NAME" 2> "$err_file" < /dev/null
    )
    status=$?
    if [ "$OPT_JSON" = yes ]; then
        err=$(< "$err_file")
        rm -f -- "$err_file"
        TEMP_ERR_FILE=""
        if [ "$status" -ne 0 ]; then
            [ -n "$err" ] || err="$DB_CLIENT exited with status $status"
            if [[ "$err" =~ (^|[^0-9])(1146|1054)([^0-9]|$) ]]; then
                kvs_warn "optional legacy storage-server metadata is unavailable: $err"
            else
                kvs_add_json_error storage_servers storage_query_failed "$err" 3
            fi
        fi
    fi
    [ "$status" -eq 0 ] || return 0
    while [[ "$project" == ?*/ ]]; do project=${project%/}; done
    # Split each row on its tabs by hand: tab is IFS whitespace, so read
    # would merge the two tabs around an empty path, which KVS stores for
    # an FTP or S3 server, and shift the remote flag into the path. The
    # batch output escapes a tab inside a value.
    while IFS= read -r line; do
        [[ "$line" == *$'\t'*$'\t'*$'\t'* ]] || continue
        title=${line%%$'\t'*}
        line=${line#*$'\t'}
        path=${line%%$'\t'*}
        line=${line#*$'\t'}
        remote=${line%%$'\t'*}
        urls=${line#*$'\t'}
        [ -n "$title$path" ] || continue
        placement="outside"
        if [ -n "$project" ] && kvs_path_under "$path" "$project"; then
            placement="inside"
        elif kvs_path_under "$path" "$SITE_DIR"; then
            placement="inside"
        fi
        # A | in the title or the path would shift the fields of the line
        # for both of its readers; the URL is the last field and keeps it.
        title=$(kvs_one_line "$title")
        path=$(kvs_one_line "$path")
        SERVER_LINES+=("${title//|//}|${path//|//}|${remote:-0}|$placement|$(kvs_one_line "$urls")")
    done <<< "$out"
    return 0
}

# kvs_entry_line <index>: one line of the report.
kvs_entry_line() {
    local i="$1"
    local size
    local note=""

    if kvs_is_number "${ENTRY_MB[$i]}"; then
        size=$(kvs_human_mb "${ENTRY_MB[$i]}")
    else
        size="?"
    fi
    case ${ENTRY_KIND[$i]} in
        transient) note="temporary files or compiled templates, KVS rebuilds them" ;;
        debuglog) note="query log of the KVS debug switch, the new server starts without it" ;;
        hidden) note="hidden, not part of KVS" ;;
        extra) note="not part of KVS" ;;
        network:*) note="on a network filesystem (${ENTRY_KIND[$i]#network:}), a storage server most likely" ;;
        named) note="named with --exclude" ;;
    esac
    printf '%-10s %-34s %s%s' "$size" "${ENTRY_PATHS[$i]}" "${ENTRY_STATE[$i]}" "${note:+ ($note)}"
}

kvs_print_entries() {
    local i=0
    local order=""

    [ "${#ENTRY_PATHS[@]}" -gt 0 ] || return 0
    kvs_say "  Entries, largest first (--exclude PATH leaves one behind, --include PATH takes one along):"
    while [ "$i" -lt "${#ENTRY_PATHS[@]}" ]; do
        order="$order${ENTRY_MB[$i]:-0} $i"$'\n'
        i=$((i + 1))
    done
    while read -r _ i; do
        [ -n "$i" ] || continue
        kvs_say "    $(kvs_entry_line "$i")"
    done < <(printf '%s' "$order" | sort -k1,1nr -k2,2n)
}

kvs_print_servers() {
    local line
    local title
    local path
    local remote
    local placement
    local urls

    [ "${#SERVER_LINES[@]}" -gt 0 ] || return 0
    kvs_say "  Storage servers:"
    for line in ${SERVER_LINES[@]+"${SERVER_LINES[@]}"}; do
        IFS='|' read -r title path remote placement urls <<< "$line"
        if [ "$remote" = "1" ]; then
            kvs_say "    $title: remote (${urls:-no URL}), stays where it is"
        elif [ "$placement" = "inside" ]; then
            kvs_say "    $title: $path, inside the site, moves with it"
        else
            kvs_say "    $title: $path, OUTSIDE the site directory: not transferred, and its path is not rewritten"
        fi
    done
}

# What the summary shows for the site size.
kvs_site_size_text() {
    case $SITE_SIZE_STATUS in
        exact)
            if [ "${#EXCLUDE_PATTERNS[@]}" -gt 0 ]; then
                printf '%s to transfer (%s measured on source)' "$(kvs_human_mb "$SITE_SIZE_MB")" "$(kvs_human_mb "$SITE_TOTAL_MB")"
            else
                kvs_human_mb "$SITE_SIZE_MB"
            fi
            ;;
        upper_bound) printf 'at most %s to transfer (unfiltered root)' "$(kvs_human_mb "$SITE_SIZE_MB")" ;;
        incomplete)
            printf '%s measured on source, filesystem usage %s, measurement incomplete' "$(kvs_human_mb "$SITE_SIZE_MB")" "$(kvs_human_mb "$SITE_FS_USED_MB")"
            ;;
        *)
            printf 'not measured, at most %s' "$(kvs_human_mb "$SITE_FS_USED_MB")"
            ;;
    esac
}

# Free megabytes on the filesystem holding the path, or its nearest existing
# parent when the path is the file about to be created.
kvs_available_mb() {
    local path="$1"
    local probe
    local out
    local line
    local avail
    local rest

    probe=$path
    while [ -n "$probe" ] && [ ! -d "$probe" ] && [ "$probe" != "/" ]; do
        if [ "${probe%/*}" = "$probe" ]; then
            probe="."
        else
            probe=${probe%/*}
            [ -n "$probe" ] || probe="/"
        fi
    done
    out=$(df -Pm -- "$probe" 2> /dev/null < /dev/null || true)
    line=${out#*$'\n'}
    line=${line%%$'\n'*}
    [ -n "$line" ] || return 1
    read -r _ _ _ avail _ <<< "$line"
    kvs_is_number "$avail" || return 1
    printf '%s' "$avail"
}

# Write the exact parent to the caller's variable. Command substitution
# would strip trailing newlines from a directory name.
kvs_dirname() {
    local path=$1
    case $path in
        */*) path=${path%/*}; printf -v "$2" '%s' "${path:-/}" ;;
        *) printf -v "$2" '.' ;;
    esac
}

# kvs_path_inside_site <path>: the output would land inside the tree tar
# archives. tar follows symlinks (-h), so a destination named through a
# symlink the site holds, or sitting under the target such a symlink
# resolves to, ends up inside tar's own input: the archive grows without end
# and fills the disk, and a dump written there is served by the web server.
# The name is compared unresolved (a path under the site) and resolved (the
# real directory under the site, or under the target of a symlink the site
# holds and tar dereferences). Ways back in that no path shows (a symlink
# inside a followed target, a bind mount) are left to tar, which skips the
# staging directory by name (kvs_archive_excludes).
kvs_path_inside_site() {
    local raw resolved link target

    [ -n "$SITE_DIR" ] || return 1
    kvs_dirname "$1" raw

    # A name under the site, even one that resolves elsewhere through a
    # symlink the site holds (for example contents -> /data). A ".." segment
    # can lead back out, so such a name is judged resolved only.
    case "/$raw/" in
        */../*) ;;
        *)
            case "$raw/" in
                "$SITE_DIR"/*) return 0 ;;
            esac
            ;;
    esac

    kvs_resolve "$raw" || return 1
    resolved=$KVS_RESOLVED

    # The real directory under the site.
    case "$resolved/" in
        "$SITE_DIR"/*) return 0 ;;
    esac

    # Under the target of a symlink inside the site, which tar dereferences:
    # the output would sit inside the tree tar walks. A target of / holds
    # every path.
    kvs_site_links
    for link in ${SITE_LINKS[@]+"${SITE_LINKS[@]}"}; do
        kvs_resolve "$link" || continue
        target=$KVS_RESOLVED
        [ "$target" != / ] || return 0
        case "$resolved/" in
            "$target"/*) return 0 ;;
        esac
    done

    return 1
}

# Fill SITE_LINKS with the symlinks inside the site, once. Null separated,
# so a name holding a line break stays one name.
kvs_site_links() {
    local link

    [ "$SITE_LINKS_READ" = "yes" ] && return 0
    SITE_LINKS=()
    while IFS= read -r -d '' link; do
        SITE_LINKS+=("$link")
    done < <(find "$SITE_DIR" -type l -print0 2> /dev/null < /dev/null)
    SITE_LINKS_READ="yes"
}

kvs_check_free_space() {
    local needed="$1"
    local path="$2"
    local available

    available=$(kvs_available_mb "$path") || {
        kvs_warn "could not read the free space of $path, writing anyway"
        return 0
    }
    needed=$((needed + needed / 10))
    if [ "$available" -lt "$needed" ]; then
        kvs_error "not enough free space for $path: $(kvs_human_mb "$needed") needed, $(kvs_human_mb "$available") available"
        return 1
    fi
    return 0
}

#################################################################
# Dump
#################################################################

kvs_choose_compressor() {
    if [ "$OPT_COMPRESSION_SET" = yes ]; then
        COMPRESSOR=zstd
        if ! command -v zstd > /dev/null 2>&1; then
            kvs_error "--compression requires zstd; no output was produced"
            return 1
        fi
        return 0
    fi
    if [ "$OPT_FORCE_GZIP" = "yes" ]; then
        COMPRESSOR="gzip"
    elif command -v zstd > /dev/null 2>&1; then
        COMPRESSOR="zstd"
    elif command -v pigz > /dev/null 2>&1; then
        COMPRESSOR="pigz"
    else
        COMPRESSOR="gzip"
    fi
}

kvs_dump_extension() {
    if [ "$DB_DUMP_FORMAT" = directory ]; then
        case $COMPRESSOR in
            zstd) printf 'mariadb.tar.zst' ;;
            *) printf 'mariadb.tar.gz' ;;
        esac
        return 0
    fi
    case $COMPRESSOR in
        zstd) printf 'sql.zst' ;;
        *) printf 'sql.gz' ;;
    esac
}

# zstd 1.1.2 (Debian 9) has no -T option: it prints its usage, exits 1 and
# the dump pipeline leaves a truncated file. Probe it on empty input and
# compress on one thread there; the archive is the same format.
kvs_zstd_accepts_threads() {
    printf '' | zstd -T0 -q -c > /dev/null 2>&1
}

kvs_compressor_args() {
    case $COMPRESSOR in
        zstd)
            if kvs_zstd_accepts_threads; then
                COMPRESS_CMD=(zstd -T0 "-$OPT_COMPRESSION" -q -c)
            else
                COMPRESS_CMD=(zstd "-$OPT_COMPRESSION" -q -c)
            fi
            ;;
        pigz) COMPRESS_CMD=(pigz -6 -c) ;;
        *) COMPRESS_CMD=(gzip -6 -c) ;;
    esac
}

kvs_tool_advertises() {
    local tool="$1"
    local needle="$2"
    local help

    help=$("$tool" --help < /dev/null 2>&1 || true)
    case $help in
        *"$needle"*) return 0 ;;
        *) return 1 ;;
    esac
}

# The views of the database. Their names travel in hex, which the batch
# output leaves alone where it would escape a tab, a newline or a
# backslash in them.
kvs_list_views() {
    local out
    local hex

    DB_VIEWS=()
    out=$(
        # shellcheck disable=SC2030,SC2031  # Same deliberate subshell as the probe.
        export MYSQL_PWD="$DB_PASSWORD"
        kvs_ignore_user_option_files
        "$DB_CLIENT" --connect-timeout=10 ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} -N -B \
            -e "SELECT HEX(table_name) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'VIEW' ORDER BY table_name" \
            "$DB_NAME" < /dev/null
    ) || return 1
    while IFS= read -r hex; do
        [ -n "$hex" ] || continue
        [[ "$hex" != *[!A-Fa-f0-9]* && $((${#hex} % 2)) = 0 ]] || return 1
        DB_VIEWS+=("$(printf '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')")")
    done <<< "$out"
    return 0
}

kvs_build_dump_args() {
    local charset
    local view

    # A single transaction gives a consistent dump of InnoDB tables without
    # blocking the site. It does nothing for MyISAM or Aria tables: those
    # are only consistent under a table lock, which holds the writes of the
    # site while the dump runs.
    if [ "$DB_NON_TRANSACTIONAL" -gt 0 ]; then
        DUMP_ARGS=(--lock-tables)
        kvs_warn "$DB_NON_TRANSACTIONAL tables use MyISAM or Aria: the dump locks the tables while it runs, writes on the site wait"
    else
        DUMP_ARGS=(--single-transaction)
    fi
    # System option files still supply connection settings. Override their
    # export layout explicitly so skip-opt/skip-extended-insert or a tiny
    # net buffer cannot silently turn the restore into small INSERTs.
    # Do not use --opt here: it also changes the table-locking choice above.
    # A server without utf8mb4 (MySQL 5.1) is dumped as utf8, which holds
    # everything its tables can store; its mysqldump stops on the other name
    # ("not a compiled character set").
    charset=utf8mb4
    if [ "$DB_UTF8MB4" = no ]; then
        charset=utf8
        kvs_warn "the database server has no utf8mb4 character set: the dump uses utf8"
    fi
    DUMP_ARGS+=(
        --quick
        --no-autocommit
        --extended-insert
        --disable-keys
        --net-buffer-length=1048576
        --hex-blob
        --triggers
        --default-character-set="$charset"
        --no-tablespaces
        --max-allowed-packet=512M
    )
    # The same goes for what the restored tables are. skip-opt alone drops
    # AUTO_INCREMENT, the engines and the character sets of the tables, and
    # SET NAMES, from a dump that still ends as a complete one; skip-comments
    # drops the "Dump completed" line the importer asks for.
    DUMP_ARGS+=(
        --create-options
        --set-charset
        --quote-names
        --add-drop-table
        --comments
        --tz-utc
        --skip-no-data
        --skip-no-create-info
    )
    # An inherited single-transaction turns --lock-tables off without a word.
    if [ "$DB_NON_TRANSACTIONAL" -gt 0 ]; then
        DUMP_ARGS+=(--skip-single-transaction)
    fi
    # MySQL 8 writes column statistics a MariaDB server cannot read back, and
    # the option does not exist in the MariaDB tools, so it is passed only to
    # a tool that advertises it. The same tool records the GTID state of a
    # replication source as SET @@GLOBAL.GTID_PURGED, which MariaDB refuses.
    if kvs_tool_advertises "$DB_DUMP_TOOL" "column-statistics"; then
        DUMP_ARGS+=(--column-statistics=0)
    fi
    if kvs_tool_advertises "$DB_DUMP_TOOL" "set-gtid-purged"; then
        DUMP_ARGS+=(--set-gtid-purged=OFF)
    fi
    # The table lock takes in the views too, and locking a view whose
    # DEFINER no longer exists fails ("Access denied ... when using LOCK
    # TABLES", or error 1449 for root): the whole export stopped on what
    # looked like a wrong password. Views hold no rows, so the locked pass
    # leaves them out and a second pass, without a lock but with the same
    # layout options (all but the lock option at the head of DUMP_ARGS),
    # writes them after the tables and routines they read.
    VIEW_DUMP_ARGS=()
    if [ "$DB_NON_TRANSACTIONAL" -gt 0 ]; then
        if ! kvs_list_views; then
            kvs_error "the views of $DB_NAME could not be listed"
            return 1
        fi
        if [ "${#DB_VIEWS[@]}" -gt 0 ]; then
            VIEW_DUMP_ARGS=(--skip-lock-tables ${DUMP_ARGS[@]+"${DUMP_ARGS[@]:1}"}
                ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} "$DB_NAME" ${DB_VIEWS[@]+"${DB_VIEWS[@]}"})
            for view in ${DB_VIEWS[@]+"${DB_VIEWS[@]}"}; do
                DUMP_ARGS+=("--ignore-table=$DB_NAME.$view")
            done
        fi
    fi
    # Stock KVS defines no stored routine or event, but a customised site
    # can, and a view or trigger using a routine left behind breaks on the
    # new server. Each option is passed only when the database holds such
    # objects: the dump tool needs the EVENT privilege even to find none.
    if [ "$DB_ROUTINES" -gt 0 ]; then
        DUMP_ARGS+=(--routines)
    fi
    if [ "$DB_EVENTS" -gt 0 ]; then
        DUMP_ARGS+=(--events)
    fi
    # No --databases: the importer drops CREATE DATABASE and USE anyway.
    DUMP_ARGS+=(${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} "$DB_NAME")
}

# Write the compressed dump on stdout. pipefail carries a failure of the
# dump tool through the compressor, so a truncated dump is an error.
kvs_stream_dump() {
    if [ "$DB_DUMP_FORMAT" = directory ]; then
        kvs_prepare_directory_dump || return 1
        kvs_stream_directory_bundle | ${COMPRESS_CMD[@]+"${COMPRESS_CMD[@]}"}
        return $?
    fi
    (
        # shellcheck disable=SC2030,SC2031  # Same deliberate subshell as the probe.
        export MYSQL_PWD="$DB_PASSWORD"
        kvs_ignore_user_option_files
        "$DB_DUMP_TOOL" ${DUMP_ARGS[@]+"${DUMP_ARGS[@]}"} < /dev/null || exit $?
        if [ "${#VIEW_DUMP_ARGS[@]}" -gt 0 ]; then
            "$DB_DUMP_TOOL" ${VIEW_DUMP_ARGS[@]+"${VIEW_DUMP_ARGS[@]}"} < /dev/null
        fi
    ) | ${COMPRESS_CMD[@]+"${COMPRESS_CMD[@]}"}
}

# Native exports contain files written by the server itself. A private
# round-trip probe verifies FILE access and that both processes see the
# same directory before auto mode selects this format.
kvs_directory_query() {
    (
        # shellcheck disable=SC2030,SC2031  # Keep the password in this client subprocess only.
        if [ "$DB_DIRECTORY_AUTH" = root-socket ]; then
            unset MYSQL_PWD
        else
            export MYSQL_PWD="$DB_DIRECTORY_PASSWORD"
        fi
        kvs_ignore_user_option_files
        local defaults=()
        if [ "$DB_DIRECTORY_AUTH" = root-socket ]; then defaults=(--no-defaults); fi
        "$DB_CLIENT" ${defaults[@]+"${defaults[@]}"} --connect-timeout=10 ${DB_DIRECTORY_CONN_ARGS[@]+"${DB_DIRECTORY_CONN_ARGS[@]}"} \
            --batch --skip-column-names --raw "$DB_NAME" -e "$1" < /dev/null
    )
}

# Keep diagnostic errors useful without leaking a password echoed by a client.
kvs_directory_error() {
    local message=$1
    if [ -n "$DB_PASSWORD" ]; then message=${message//"$DB_PASSWORD"/<redacted>}; fi
    message=$(kvs_one_line "$message")
    printf '%s' "${message:0:900}"
}

kvs_directory_decode_path() {
    local encoded=$1 decoded
    [[ -n "$encoded" && "$encoded" != *[!A-Fa-f0-9]* && $((${#encoded} % 2)) = 0 ]] || return 1
    decoded=$(printf '%b' "$(printf '%s' "$encoded" | sed 's/../\\x&/g')")
    [[ "$decoded" == /* && "$decoded" != *[$'\n\r\t']* ]] || return 1
    printf '%s' "$decoded"
}

# Root over SSH is not the site's SQL account. Use an existing local socket
# login only when it sees exactly the same server and complete schema metadata.
# Never grant FILE to the site account or read root passwords from option files.
kvs_directory_try_root() {
    local query=$1 expected=$2 socket_path=$3 actual
    local saved_args=(${DB_DIRECTORY_CONN_ARGS[@]+"${DB_DIRECTORY_CONN_ARGS[@]}"})

    DB_DIRECTORY_ROOT_REASON=""
    if [ "$(id -u)" != 0 ] || [ -z "$socket_path" ]; then
        DB_DIRECTORY_ROOT_REASON="local root socket access requires the root OS user and a valid source socket"
        return 1
    fi
    DB_DIRECTORY_CONN_ARGS=(--protocol=socket --socket="$socket_path" -u root --skip-password)
    DB_DIRECTORY_PASSWORD=""
    DB_DIRECTORY_AUTH="root-socket"
    if ! actual=$(kvs_directory_query "$query" 2>&1); then
        DB_DIRECTORY_ROOT_REASON="local root socket login failed: $(kvs_directory_error "$actual")"
    elif [ "$actual" != "$expected" ]; then
        DB_DIRECTORY_ROOT_REASON="local root socket metadata differs from the inspected server or schema; refusing to change database connections"
    else
        kvs_say "Native export uses the existing local root socket login; source server and schema verified."
        return 0
    fi
    DB_DIRECTORY_CONN_ARGS=(${saved_args[@]+"${saved_args[@]}"})
    DB_DIRECTORY_PASSWORD=$DB_PASSWORD
    DB_DIRECTORY_AUTH=site
    return 1
}

kvs_directory_refuse() {
    DB_DIRECTORY_REASON=$(kvs_diagnostic_path "$1")
    DB_DUMP_FORMAT=sql
    if [ -n "$NATIVE_STAGING_DIR" ]; then
        rm -rf -- "$NATIVE_STAGING_DIR"
        NATIVE_STAGING_DIR=""
    fi
    if [ "$OPT_DATABASE_FORMAT" = directory ]; then
        kvs_error "native directory export is unavailable: $DB_DIRECTORY_REASON"
        return 1
    fi
    return 0
}

kvs_select_database_format() {
    local identifier_chars=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_
    local help metadata metadata_query kind value extra directory_hex="unread" directory="" unsupported="" table_count=""
    local unsupported_details=""
    local mysql_uid mysql_gid owner_uid escaped_path sentinel socket_hex="" socket_path="" datadir_hex=""
    local probe_query probe_error root_probe_error

    DB_DUMP_FORMAT=sql
    DB_DIRECTORY_TABLES=()
    DB_DIRECTORY_CONN_ARGS=(${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"})
    DB_DIRECTORY_PASSWORD=$DB_PASSWORD
    DB_DIRECTORY_AUTH=site
    DB_DIRECTORY_ROOT_REASON=""
    NATIVE_DUMP_READY=no
    if [ "$OPT_DATABASE_FORMAT" = sql ]; then
        DB_DIRECTORY_REASON="SQL format requested"
        return 0
    fi
    if [ "$DB_OK" != yes ] || [ -z "$DB_DUMP_TOOL" ]; then
        kvs_directory_refuse "the database or dump client is unavailable"
        return $?
    fi
    help=$("$DB_DUMP_TOOL" --help < /dev/null 2>&1 || true)
    if [[ "$help" != *--dir* || "$help" != *--parallel* ]]; then
        kvs_directory_refuse "the dump client does not support --dir and --parallel"
        return $?
    fi
    case $DB_HOST_RAW in
        '' | localhost | localhost:* | 127.0.0.1 | 127.0.0.1:*) ;;
        *) kvs_directory_refuse "the database is not local to the export process"; return $? ;;
    esac
    if [[ ! "$DB_NAME" =~ ^[$identifier_chars][$identifier_chars.-]{0,63}$ || ! "$TABLES_PREFIX" =~ ^[$identifier_chars]+$ ]]; then
        kvs_directory_refuse "the database name or table prefix is not supported by the native bundle"
        return $?
    fi
    if [[ ! "$KVS_VERSION" =~ ^[0-9]+([.][0-9]+)+([._+-][A-Za-z0-9]+)*$ ]]; then
        kvs_directory_refuse "the KVS version cannot be recorded reliably in a native bundle"
        return $?
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        kvs_directory_refuse "sha256sum is required to verify native bundles"
        return $?
    fi
    # The bundle is checksummed while it streams: GNU tar hands every member
    # to a command, and GNU head drops the end of the first archive. One
    # command -v for several tools succeeds when any of them exists.
    if ! kvs_tool_advertises "$TAR_CMD" --to-command || ! command -v mkfifo >/dev/null 2>&1 ||
        ! command -v tee >/dev/null 2>&1 || ! command -v cut >/dev/null 2>&1 ||
        [ "$(printf 'kvs' | head -c -1 2>/dev/null)" != kv ]; then
        kvs_directory_refuse "GNU tar and the GNU tools mkfifo, tee, head and cut are required to stream native bundles"
        return $?
    fi
    mysql_uid=$(id -u mysql 2>/dev/null) || mysql_uid=""
    mysql_gid=$(id -g mysql 2>/dev/null) || mysql_gid=""
    owner_uid=$(id -u)
    if [ -z "$mysql_uid" ] || { [ "$owner_uid" != 0 ] && [ "$owner_uid" != "$mysql_uid" ]; }; then
        kvs_directory_refuse "run the exporter as root or the local mysql OS user to create private server-writable files"
        return $?
    fi
    metadata_query="
SELECT 'unsupported', SUM(total),
 COALESCE(GROUP_CONCAT(IF(total>0, CONCAT(kind, '=', total), NULL) ORDER BY kind SEPARATOR ', '), '')
FROM (
 SELECT 'nonstandard_tables' AS kind, COUNT(*) AS total FROM information_schema.tables WHERE table_schema=DATABASE() AND (table_type<>'BASE TABLE' OR engine NOT IN ('InnoDB','MyISAM','Aria') OR create_options LIKE '%SYSTEM VERSIONING%')
 UNION ALL SELECT 'triggers', COUNT(*) FROM information_schema.triggers WHERE trigger_schema=DATABASE()
 UNION ALL SELECT 'routines', COUNT(*) FROM information_schema.routines WHERE routine_schema=DATABASE()
 UNION ALL SELECT 'events', COUNT(*) FROM information_schema.events WHERE event_schema=DATABASE()
 UNION ALL SELECT 'external_foreign_keys', COUNT(DISTINCT table_name, constraint_name) FROM information_schema.key_column_usage WHERE table_schema=DATABASE() AND referenced_table_schema<>DATABASE()
 UNION ALL SELECT 'invisible_columns', COUNT(*) FROM information_schema.columns WHERE table_schema=DATABASE() AND extra LIKE '%INVISIBLE%'
 UNION ALL SELECT 'unsupported_identifiers',
  (SELECT COUNT(*) FROM information_schema.columns c
   WHERE c.table_schema=DATABASE() AND BINARY c.column_name NOT REGEXP '^[A-Za-z0-9_]{1,64}$'
   AND EXISTS (SELECT 1 FROM information_schema.columns g
    WHERE g.table_schema=c.table_schema AND g.table_name=c.table_name AND (
     g.extra LIKE '%GENERATED%' OR (g.extra LIKE '%auto_increment%' AND NOT EXISTS (
      SELECT 1 FROM information_schema.statistics p
      WHERE p.table_schema=g.table_schema AND p.table_name=g.table_name
       AND p.index_name='PRIMARY' AND p.seq_in_index=1 AND p.column_name=g.column_name
     ))
    ))) +
  (SELECT COUNT(DISTINCT k.table_name, k.constraint_name) FROM information_schema.key_column_usage k
   WHERE k.table_schema=DATABASE() AND k.referenced_table_name IS NOT NULL
   AND (BINARY k.constraint_name NOT REGEXP '^[A-Za-z0-9_]{1,64}$'
    OR BINARY k.column_name NOT REGEXP '^[A-Za-z0-9_]{1,64}$'
    OR BINARY k.referenced_column_name NOT REGEXP '^[A-Za-z0-9_]{1,64}$'))
) AS blockers;
SELECT 'count', COUNT(*) FROM information_schema.tables WHERE table_schema=DATABASE();
SELECT 'table', table_name FROM information_schema.tables WHERE table_schema=DATABASE() ORDER BY table_name;
SELECT 'directory', COALESCE(HEX(@@secure_file_priv),'');
SELECT 'socket', HEX(@@socket);
SELECT 'datadir', HEX(@@datadir);
SELECT 'instance', CONCAT_WS(':', HEX(@@hostname), @@port, @@server_id, HEX(@@socket), HEX(@@datadir), HEX(VERSION()));"
    if ! metadata=$(kvs_directory_query "$metadata_query" 2>/dev/null); then
        kvs_directory_refuse "the source metadata or secure_file_priv could not be inspected"
        return $?
    fi
    while IFS=$'\t' read -r kind value extra; do
        case $kind in
            unsupported) unsupported=$value; unsupported_details=$extra ;;
            count) table_count=$value ;;
            table)
                if [[ ! "$value" =~ ^[$identifier_chars]+$ || -n "$extra" ]]; then
                    kvs_directory_refuse "a table name is not supported by the native bundle"
                    return $?
                fi
                DB_DIRECTORY_TABLES+=("$value")
                ;;
            directory) directory_hex=$value ;;
            socket) socket_hex=$value ;;
            datadir) datadir_hex=$value ;;
        esac
    done <<< "$metadata"
    if [[ ! "$unsupported" =~ ^[0-9]+$ ]]; then
        kvs_directory_refuse "the source schema compatibility counts could not be verified"
        return $?
    fi
    if [ "$unsupported" != 0 ]; then
        kvs_directory_refuse "SQL format required by source schema: ${unsupported_details:-$unsupported unsupported objects}"
        return $?
    fi
    if [[ ! "$table_count" =~ ^[1-9][0-9]*$ ]] || [ "$table_count" -ne "${#DB_DIRECTORY_TABLES[@]}" ]; then
        kvs_directory_refuse "the complete table list could not be verified"
        return $?
    fi
    # Preserve the successful connection without importing unrelated dump
    # options from my.cnf. A bare localhost used the configured socket; TCP
    # and explicitly named sockets already have complete connection args.
    socket_path=$(kvs_directory_decode_path "$socket_hex") || socket_path=""
    case $DB_HOST_RAW in
        '' | localhost)
            if [ -z "$socket_path" ]; then
                kvs_directory_refuse "the local database socket could not be determined"
                return $?
            fi
            DB_DIRECTORY_CONN_ARGS+=(--socket="$socket_path")
            ;;
    esac
    if [[ "$directory_hex" == *[!A-Fa-f0-9]* ]]; then
        kvs_directory_refuse "secure_file_priv does not allow a usable export directory"
        return $?
    fi
    if [ -n "$directory_hex" ]; then
        directory=$(kvs_directory_decode_path "$directory_hex") || directory=""
    else
        # systemd PrivateTmp commonly gives MariaDB a different /tmp. The
        # server's own data filesystem also avoids staging large data in RAM.
        directory=$(kvs_directory_decode_path "$datadir_hex") || directory=""
    fi
    if [[ "$directory" != /* || "$directory" == *[$'\n\r\t']* ]] || [ ! -d "$directory" ]; then
        kvs_directory_refuse "the allowed export directory is not available locally"
        return $?
    fi
    NATIVE_STAGING_DIR=$(mktemp -d "${directory%/}/.kvs-native-export.XXXXXX" 2>/dev/null) || NATIVE_STAGING_DIR=""
    if [ -z "$NATIVE_STAGING_DIR" ] || ! chmod 700 "$NATIVE_STAGING_DIR" ||
        { [ "$owner_uid" = 0 ] && ! chown "$mysql_uid:$mysql_gid" "$NATIVE_STAGING_DIR"; }; then
        kvs_directory_refuse "a private mysql-owned export directory could not be created"
        return $?
    fi
    escaped_path="$NATIVE_STAGING_DIR/access-probe"
    escaped_path=${escaped_path//\\/\\\\}
    escaped_path=${escaped_path//\'/\\\'}
    probe_query="SELECT 'kvs-native-export-probe' INTO OUTFILE '$escaped_path';"
    if ! probe_error=$(kvs_directory_query "$probe_query" 2>&1 >/dev/null); then
        if kvs_directory_try_root "$metadata_query" "$metadata" "$socket_path"; then
            if ! root_probe_error=$(kvs_directory_query "$probe_query" 2>&1 >/dev/null); then
                kvs_directory_refuse "native FILE/write probe failed in $directory: $(kvs_directory_error "$probe_error"); local root probe failed: $(kvs_directory_error "$root_probe_error")"
                return $?
            fi
        else
            kvs_directory_refuse "native FILE/write probe failed in $directory: $(kvs_directory_error "$probe_error"); $DB_DIRECTORY_ROOT_REASON"
            return $?
        fi
    fi
    if [ ! -f "$NATIVE_STAGING_DIR/access-probe" ] ||
        ! read -r sentinel < "$NATIVE_STAGING_DIR/access-probe" || [ "$sentinel" != kvs-native-export-probe ]; then
        kvs_directory_refuse "MariaDB wrote the probe but the exporter cannot read it in $directory; check the server filesystem namespace and directory permissions"
        return $?
    fi
    rm -f -- "$NATIVE_STAGING_DIR/access-probe"
    if ! kvs_check_free_space "$((DB_SIZE_MB * 2 + 64))" "$NATIVE_STAGING_DIR" >/dev/null 2>&1; then
        kvs_directory_refuse "the source filesystem has insufficient space for a staged native export"
        return $?
    fi
    # MariaDB's parallel dump connections do not share one coordinated
    # snapshot; table locks can also end before workers finish. Keep source
    # reads on one connection. Native restoration remains parallel.
    DB_DUMP_FORMAT=directory
    DB_DIRECTORY_REASON="native export prerequisites verified"
    return 0
}

kvs_prepare_directory_dump() {
    local table file owner_uid mysql_uid mysql_gid expected actual database_directory=''
    local native_args=()

    [ "$NATIVE_DUMP_READY" != yes ] || return 0
    [ -n "$NATIVE_STAGING_DIR" ] || return 1
    mkdir -m 700 "$NATIVE_STAGING_DIR/native" "$NATIVE_STAGING_DIR/bundle" || return 1
    owner_uid=$(id -u)
    if [ "$owner_uid" = 0 ]; then
        mysql_uid=$(id -u mysql) || return 1
        mysql_gid=$(id -g mysql) || return 1
        chown "$mysql_uid:$mysql_gid" "$NATIVE_STAGING_DIR/native" || return 1
    fi
    if [ "$DB_NON_TRANSACTIONAL" -gt 0 ]; then
        native_args=(--skip-single-transaction --lock-tables)
        kvs_warn "$DB_NON_TRANSACTIONAL tables use MyISAM or Aria: native export keeps table locks until it finishes"
    else
        native_args=(--single-transaction --skip-lock-tables)
    fi
    native_args+=(--dir="$NATIVE_STAGING_DIR/native" --parallel=0
        --default-character-set=binary --no-tablespaces --quick --create-options
        --quote-names --add-drop-table --comments --dump-date --tz-utc
        --skip-no-data --skip-no-create-info --skip-triggers --skip-routines --skip-events
        $'--fields-terminated-by=\t' $'--lines-terminated-by=\n' "--fields-escaped-by=\\")
    kvs_say "Exporting $DB_NAME in native MariaDB format (one consistent source connection; parallel restoration)..."
    if ! (
        # shellcheck disable=SC2030,SC2031  # Keep the password in this client subprocess only.
        if [ "$DB_DIRECTORY_AUTH" = root-socket ]; then
            unset MYSQL_PWD
        else
            export MYSQL_PWD="$DB_DIRECTORY_PASSWORD"
        fi
        kvs_ignore_user_option_files
        "$DB_DUMP_TOOL" --no-defaults ${native_args[@]+"${native_args[@]}"} ${DB_DIRECTORY_CONN_ARGS[@]+"${DB_DIRECTORY_CONN_ARGS[@]}"} "$DB_NAME" < /dev/null
    ) >&2; then
        kvs_error "native export failed before any bundle was streamed"
        return 1
    fi
    # MariaDB encodes filesystem names (for example a dot as @002e). This
    # private directory contains exactly one exported database; do not assume
    # that its filesystem spelling matches the SQL identifier.
    for file in "$NATIVE_STAGING_DIR/native/"*; do
        if [ ! -d "$file" ] || [ -L "$file" ] || [ -n "$database_directory" ]; then
            kvs_error "native export did not create exactly one database directory"
            return 1
        fi
        database_directory=$file
    done
    if [ -z "$database_directory" ]; then
        kvs_error "native export did not create a database directory"
        return 1
    fi
    mv -- "$database_directory" "$NATIVE_STAGING_DIR/bundle/data" || return 1
    expected=$((${#DB_DIRECTORY_TABLES[@]} * 2))
    actual=0
    for file in "$NATIVE_STAGING_DIR/bundle/data/"*; do
        [ -f "$file" ] && [ ! -L "$file" ] || {
            kvs_error "native export contains an unexpected file type"
            return 1
        }
        actual=$((actual + 1))
    done
    if [ "$actual" -ne "$expected" ]; then
        kvs_error "native export file count differs from the source table list"
        return 1
    fi
    for table in ${DB_DIRECTORY_TABLES[@]+"${DB_DIRECTORY_TABLES[@]}"}; do
        if [ ! -s "$NATIVE_STAGING_DIR/bundle/data/$table.sql" ] || [ ! -f "$NATIVE_STAGING_DIR/bundle/data/$table.txt" ]; then
            kvs_error "native export is incomplete for table $table"
            return 1
        fi
    done
    {
        # Version 2 requires generated-column mappings and internal foreign-key
        # restoration support; older importers must refuse this payload.
        printf 'format=2\ncomplete=yes\nsource_database=%s\ntables_prefix=%s\nkvs_version=%s\ntables=%s\n' \
            "$DB_NAME" "$TABLES_PREFIX" "$KVS_VERSION" "${#DB_DIRECTORY_TABLES[@]}"
    } > "$NATIVE_STAGING_DIR/bundle/kvs-native-export.manifest" || return 1
    # SHA256SUMS is written while the bundle streams (kvs_stream_directory_bundle).
    NATIVE_DUMP_READY=yes
    return 0
}

# Write the native bundle on stdout as one tar archive, reading each staged
# file once. On a source whose database does not fit in memory, every pass
# over the staged export is a full read of the disks the live database sits
# on; a checksum pass and a verification pass before the archive tripled
# that read. A second tar reads the archive as it is written and hashes
# every member it holds, and SHA256SUMS, complete once the data went
# through, ends the archive: the importer extracts everything before it
# verifies, so the order of the members is free. With 512-byte records the
# first archive ends with exactly two zero blocks, which head drops so that
# the checksums can follow.
kvs_stream_directory_bundle() {
    local bundle="$NATIVE_STAGING_DIR/bundle" work="$NATIVE_STAGING_DIR/stream"
    local hasher expected count status=0

    rm -rf -- "$work" "$bundle/SHA256SUMS"
    mkdir -m 700 "$work" "$work/members" && mkfifo -m 600 "$work/archive" || return 1
    # The hasher prints "<sha256>  <member>" for every regular file, like
    # sha256sum run in the bundle directory; the directory entry lands in
    # the private members directory.
    # shellcheck disable=SC2016  # Expanded by the shell tar starts for each member.
    (cd "$work/members" && exec "$TAR_CMD" -xf - --to-command='printf "%s  %s\n" "$(sha256sum | cut -c 1-64)" "$TAR_FILENAME"') \
        < "$work/archive" > "$work/sums" &
    hasher=$!
    "$TAR_CMD" --format=gnu -b 1 -cf - -C "$bundle" kvs-native-export.manifest data < /dev/null |
        tee -- "$work/archive" | head -c -1024 || status=1
    wait "$hasher" || status=1
    expected=$((${#DB_DIRECTORY_TABLES[@]} * 2 + 1))
    # Only well-formed records count: a member sha256sum could not read
    # leaves an empty digest, and its line would pass for a checksum.
    count=$(awk 'NF == 2 && length($1) == 64 && $1 !~ /[^0-9a-f]/ && substr($0, 65, 2) == "  " &&
            ($2 == "kvs-native-export.manifest" || $2 ~ /^data\/[A-Za-z0-9_]+[.](sql|txt)$/) { valid++ }
        END { print (valid == NR ? NR : 0) }' "$work/sums") || count=0
    if [ "$status" -ne 0 ] || [ "$count" != "$expected" ]; then
        kvs_error "the native bundle could not be checksummed while it was written ($count of $expected files)"
        return 1
    fi
    mv -- "$work/sums" "$bundle/SHA256SUMS" || return 1
    "$TAR_CMD" --format=gnu -b 1 -cf - -C "$bundle" SHA256SUMS < /dev/null
}

kvs_require_dump_tool() {
    local remedy

    if [ "$DB_OK" != "yes" ]; then
        kvs_error "the database is not reachable: $DB_ERROR"
        return 3
    fi
    if [ -z "$DB_DUMP_TOOL" ]; then
        kvs_error "no mariadb-dump or mysqldump on this server, the database cannot be exported"
        return 3
    fi
    # A normal logical dump omits history. --dump-history is unavailable
    # on older clients, refuses transaction-precise history, and encodes
    # current rows differently before/after MariaDB 11.5. The migration
    # importer cannot safely translate those periods to an unknown target.
    if [ "$DB_SYSTEM_VERSIONED" -gt 0 ]; then
        kvs_error "the database contains $DB_SYSTEM_VERSIONED system-versioned tables: this exporter cannot preserve their history across MariaDB versions; use a history-aware backup with a compatible restore target or a physical backup"
        return 3
    fi
    # A kind the server could not list stays behind, as it did before the
    # dump carried routines and events: the dump tool would stop on it
    # (its --events runs the SHOW EVENTS that failed), and the site may
    # well have none. Say so, and what would carry them.
    if [ -n "$DB_ROUTINES_ERROR" ]; then
        case $DB_ROUTINES_ERROR in
            "ERROR 1805 "*) remedy="run mysql_upgrade (mariadb-upgrade on MariaDB 10.4 and later) on this server, whose mysql.proc is older than the server" ;;
            *) remedy="make them readable to ${DB_USER:-this user}" ;;
        esac
        kvs_warn "the stored routines of $DB_NAME could not be listed ($DB_ROUTINES_ERROR), so the dump carries none, and a view or trigger using one would fail on the new server; if the site has stored routines, $remedy, then run the export again"
    fi
    if [ -n "$DB_EVENTS_ERROR" ]; then
        case $DB_EVENTS_ERROR in
            "ERROR 1577 "*) remedy="start this server with event_scheduler=OFF or ON instead of DISABLED; if its error log says the Event Scheduler could not initialize its system tables, run mysql_upgrade (mariadb-upgrade on MariaDB 10.4 and later) first" ;;
            "ERROR 1044 "* | "ERROR 1142 "* | "ERROR 1227 "*) remedy="give ${DB_USER:-this user} the EVENT privilege on $DB_NAME, without which it sees none" ;;
            *) remedy="make them readable to ${DB_USER:-this user}" ;;
        esac
        kvs_warn "the events of $DB_NAME could not be listed ($DB_EVENTS_ERROR), so the dump carries none; if the site has events, $remedy, then run the export again"
    fi
    # The dump tool stops on a routine whose body it may not read, and
    # leaving the routines out would break the views and triggers that
    # call them on the new server.
    if [ "$DB_ROUTINES_UNREADABLE" -gt 0 ]; then
        kvs_error "$DB_ROUTINES_UNREADABLE of the $DB_ROUTINES stored routines of $DB_NAME were defined by another account and ${DB_USER:-this user} may not read their bodies, so the dump cannot carry them; give ${DB_USER:-this user} read access to routine definitions (SELECT on mysql.proc, SHOW CREATE ROUTINE on MariaDB 11.3 and later, SHOW_ROUTINE on MySQL 8.0) or drop the routines the site does not use, then run the export again"
        return 3
    fi
    return 0
}

#################################################################
# Output
#################################################################

# JSON text is UTF-8, while a file name is any bytes: a directory named in
# Latin-1 made the whole report unreadable. Each byte outside a valid
# sequence becomes U+FFFD, as decoders show it. Runs in a subshell, which
# keeps the byte locale to itself.
kvs_valid_utf8() {
    local LC_ALL=C
    local rest="$1" plain length
    local tail=$'[\x80-\xbf]'
    local two=$'^[\xc2-\xdf]'"$tail"
    local three=$'^(\xe0[\xa0-\xbf]|[\xe1-\xec\xee\xef]'"$tail"$'|\xed[\x80-\x9f])'"$tail"
    local four=$'^(\xf0[\x90-\xbf]|[\xf1-\xf3]'"$tail"$'|\xf4[\x80-\x8f])'"$tail$tail"

    while [ -n "$rest" ]; do
        plain=${rest%%[$'\x80'-$'\xff']*}
        printf '%s' "$plain"
        rest=${rest:${#plain}}
        [ -n "$rest" ] || break
        length=0
        if [[ $rest =~ $two ]]; then length=2
        elif [[ $rest =~ $three ]]; then length=3
        elif [[ $rest =~ $four ]]; then length=4
        fi
        if [ "$length" -gt 0 ]; then
            printf '%s' "${rest:0:length}"
            rest=${rest:length}
        else
            printf '\357\277\275'
            rest=${rest:1}
        fi
    done
}

# JSON is optional and uses Bash builtins, so this standalone exporter can
# still run on old servers without Python, PHP or jq.
kvs_json_string() {
    local value="${1-}" character escaped i=1

    # The dot keeps the line breaks a command substitution would strip.
    value=$(kvs_valid_utf8 "$value"; printf .)
    value=${value%.}
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    while [ "$i" -lt 32 ]; do
        printf -v character '%b' "\\$(printf '%03o' "$i")"
        printf -v escaped '\\u%04x' "$i"
        value=${value//"$character"/"$escaped"}
        i=$((i + 1))
    done
    printf '"%s"' "$value"
}

# SQL counts and sizes must be canonical non-negative integers that fit
# Bash's signed arithmetic. A malformed response is unavailable, not zero.
kvs_is_uint() {
    local value="${1-}"

    case $value in '' | *[!0-9]*) return 1 ;; esac
    case $value in 0) return 0 ;; 0*) return 1 ;; esac
    [ "${#value}" -lt 19 ] && return 0
    # Compare equal-length decimal strings before any arithmetic can overflow.
    # shellcheck disable=SC2071
    [ "${#value}" -eq 19 ] && [[ "$value" < 9223372036854775808 ]]
}

kvs_json_number() {
    if kvs_is_uint "${1-}"; then printf '%s' "$1"; else printf null; fi
}

kvs_redact_error() {
    local value="${1-}"

    if [ -n "$DB_PASSWORD" ]; then value=${value//"$DB_PASSWORD"/'[redacted]'}; fi
    printf '%s' "$value"
}

kvs_add_json_error() {
    JSON_ERROR_COMPONENTS+=("$1")
    JSON_ERROR_CODES+=("$2")
    JSON_ERROR_MESSAGES+=("$(kvs_redact_error "$3")")
    [ "$JSON_EXIT" -ne 0 ] || JSON_EXIT=$4
}

kvs_reset_catalogue() {
    local i=0

    while [ "$i" -lt "${#CATALOGUE_NAMES[@]}" ]; do
        CATALOGUE_STATUS[i]=unavailable
        CATALOGUE_TOTAL[i]=''
        CATALOGUE_ACTIVE[i]=''
        CATALOGUE_DISABLED[i]=''
        CATALOGUE_ERRORS[i]=''
        CATALOGUE_MESSAGES[i]=''
        i=$((i + 1))
    done
}

kvs_probe_catalogue() {
    local i=0 name identifier query out err status expected field remaining invalid
    local total active disabled errors extra without_tabs

    [ "$DB_OK" = yes ] || return 0
    while [ "$i" -lt "${#CATALOGUE_NAMES[@]}" ]; do
        name=${CATALOGUE_NAMES[$i]}
        identifier="${TABLES_PREFIX}${name}"
        identifier=${identifier//\`/\`\`}
        query="SELECT /* kvs-export:catalogue:$name */ COUNT(*)"
        # These are KVS's native status values: videos/albums 1 active,
        # 0 disabled, videos 2 error; users 2 and above are active.
        case $name in
            videos) query+=", COALESCE(SUM(status_id = 1), 0), COALESCE(SUM(status_id = 0), 0), COALESCE(SUM(status_id = 2), 0)"; expected=4 ;;
            albums) query+=", COALESCE(SUM(status_id = 1), 0), COALESCE(SUM(status_id = 0), 0)"; expected=3 ;;
            users) query+=", COALESCE(SUM(status_id >= 2), 0)"; expected=2 ;;
            *) expected=1 ;;
        esac
        query+=" FROM \`$identifier\`"
        TEMP_ERR_FILE=$(mktemp 2> /dev/null) || TEMP_ERR_FILE=""
        out="" err="" status=1
        if [ -n "$TEMP_ERR_FILE" ]; then
            out=$(
                # shellcheck disable=SC2030,SC2031  # Deliberately scoped to this client.
                export MYSQL_PWD="$DB_PASSWORD"
                kvs_ignore_user_option_files
                "$DB_CLIENT" --connect-timeout=10 ${DB_CONN_ARGS[@]+"${DB_CONN_ARGS[@]}"} -N -B -e "$query" "$DB_NAME" 2> "$TEMP_ERR_FILE" < /dev/null
            )
            status=$?
            err=$(< "$TEMP_ERR_FILE")
            rm -f -- "$TEMP_ERR_FILE"
            TEMP_ERR_FILE=""
        else
            err="cannot create a temporary diagnostic file"
        fi
        if [ "$status" -ne 0 ]; then
            err=$(kvs_redact_error "$(kvs_one_line "$err")")
            [ -n "$err" ] || err="$DB_CLIENT exited with status $status"
            CATALOGUE_STATUS[i]=error
            CATALOGUE_MESSAGES[i]=$err
            if [[ "$err" =~ (^|[^0-9])1146([^0-9]|$) ]]; then
                CATALOGUE_STATUS[i]=missing
                if [ "$i" -ge 3 ]; then
                    kvs_warn "optional catalogue table $name is missing: $err"
                    i=$((i + 1))
                    continue
                fi
            fi
            kvs_add_json_error "catalogue.$name" catalogue_query_failed "$err" 3
            i=$((i + 1))
            continue
        fi
        total='' active='' disabled='' errors='' extra=''
        case $expected in
            4) IFS=$'\t' read -r total active disabled errors extra <<< "$out" ;;
            3) IFS=$'\t' read -r total active disabled extra <<< "$out" ;;
            2) IFS=$'\t' read -r total active extra <<< "$out" ;;
            *) total=$out ;;
        esac
        invalid=no
        without_tabs=${out//$'\t'/}
        [ "$((${#out} - ${#without_tabs}))" -eq "$((expected - 1))" ] &&
            [[ "$out" != *$'\n'* ]] && [ -z "$extra" ] && kvs_is_uint "$total" || invalid=yes
        remaining=$total
        if [ "$invalid" = no ]; then
            for field in "$active" "$disabled" "$errors"; do
                [ -n "$field" ] || continue
                if ! kvs_is_uint "$field" || [ "$field" -gt "$remaining" ]; then
                    invalid=yes
                    break
                fi
                remaining=$((remaining - field))
            done
            if { [ "$expected" -ge 2 ] && [ -z "$active" ]; } ||
                { [ "$expected" -ge 3 ] && [ -z "$disabled" ]; } ||
                { [ "$expected" -ge 4 ] && [ -z "$errors" ]; }; then invalid=yes; fi
        fi
        if [ "$invalid" = yes ]; then
            CATALOGUE_STATUS[i]=error
            CATALOGUE_MESSAGES[i]="invalid numeric catalogue response"
            kvs_add_json_error "catalogue.$name" invalid_numeric_data "invalid numeric catalogue response" 3
        else
            CATALOGUE_STATUS[i]=ok
            CATALOGUE_TOTAL[i]=$total
            CATALOGUE_ACTIVE[i]=$active
            CATALOGUE_DISABLED[i]=$disabled
            CATALOGUE_ERRORS[i]=$errors
        fi
        i=$((i + 1))
    done
}

kvs_print_detect_json() {
    local state=complete ready=true i key value db_available=false
    local dump_estimate='' archive_estimate='' estimate_state=unavailable

    if [ "$DB_OK" = yes ]; then
        db_available=true
        dump_estimate=$(((DB_SIZE_MB / 10) * 3 + ((DB_SIZE_MB % 10) * 3 + 9) / 10))
    fi
    if [ "$SITE_SIZE_STATUS" = exact ] && [ "$db_available" = true ] &&
        [ "$SITE_SIZE_MB" -le "$((9223372036854775807 - dump_estimate))" ]; then
        estimate_state=heuristic
        archive_estimate=$((SITE_SIZE_MB + dump_estimate))
    elif [ "$SITE_SIZE_STATUS" = incomplete ]; then
        estimate_state=incomplete
    fi
    if [ "${#JSON_WARNINGS[@]}" -gt 0 ] || [ "$SITE_SIZE_STATUS" != exact ]; then state=partial; fi
    if [ "$SITE_SIZE_STATUS" != exact ]; then ready=false; fi
    if [ "$JSON_EXIT" -ne 0 ]; then state=error; ready=false; fi
    printf '{"kvs_export":1,"status":"%s","ready":%s,"exit_code":%s,' "$state" "$ready" "$JSON_EXIT"
    printf '"site":{'
    i=0
    for key in directory version project_url domain project_path table_prefix table_prefix_multi hostname ioncube; do
        case $key in
            directory) value=$SITE_DIR ;; version) value=$KVS_VERSION ;; project_url) value=$PROJECT_URL ;;
            domain) value=$DOMAIN ;; project_path) value=$PROJECT_PATH ;; table_prefix) value=$TABLES_PREFIX ;;
            table_prefix_multi) value=$TABLES_PREFIX_MULTI ;; hostname) value=$HOST_NAME ;; *) value=$SITE_IONCUBE ;;
        esac
        [ "$i" -eq 0 ] || printf ','
        kvs_json_string "$key"; printf ':'; kvs_json_string "$value"
        i=$((i + 1))
    done
    printf '},"database":{"ok":%s' "$db_available"
    for key in host name user client dump_tool format format_reason server_version; do
        case $key in
            host) value=$DB_HOST_RAW ;; name) value=$DB_NAME ;; user) value=$DB_USER ;; client) value=$DB_CLIENT ;;
            dump_tool) value=$DB_DUMP_TOOL ;; format) value=$DB_DUMP_FORMAT ;; format_reason) value=$DB_DIRECTORY_REASON ;;
            *) value=$DB_SERVER_VERSION ;;
        esac
        printf ','; kvs_json_string "$key"; printf ':'; kvs_json_string "$value"
    done
    for key in tables size_mb non_transactional; do
        case $key in tables) value=$DB_TABLES ;; size_mb) value=$DB_SIZE_MB ;; *) value=$DB_NON_TRANSACTIONAL ;; esac
        printf ',"%s":' "$key"
        if [ "$db_available" = true ]; then kvs_json_number "$value"; else printf null; fi
    done
    printf ',"utf8mb4":'
    if [ "$db_available" != true ]; then printf null; elif [ "$DB_UTF8MB4" = yes ]; then printf true; else printf false; fi
    printf ',"error_message":'
    if [ -n "$DB_ERROR" ]; then kvs_json_string "$(kvs_redact_error "$DB_ERROR")"; else printf null; fi
    printf '},"catalogue":{'
    i=0
    while [ "$i" -lt "${#CATALOGUE_NAMES[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','
        key=${CATALOGUE_NAMES[$i]}; kvs_json_string "$key"
        printf ':{"status":'; kvs_json_string "${CATALOGUE_STATUS[$i]}"
        printf ',"total":'; kvs_json_number "${CATALOGUE_TOTAL[$i]}"
        case $key in
            videos | albums | users) printf ',"active":'; kvs_json_number "${CATALOGUE_ACTIVE[$i]}" ;;
        esac
        case $key in
            videos | albums) printf ',"disabled":'; kvs_json_number "${CATALOGUE_DISABLED[$i]}" ;;
        esac
        if [ "$key" = videos ]; then printf ',"error":'; kvs_json_number "${CATALOGUE_ERRORS[$i]}"; fi
        printf ',"error_message":'
        if [ -n "${CATALOGUE_MESSAGES[$i]}" ]; then kvs_json_string "${CATALOGUE_MESSAGES[$i]}"; else printf null; fi
        printf '}'
        i=$((i + 1))
    done
    printf '},"storage":{"state":'; kvs_json_string "$SITE_SIZE_STATUS"
    for key in size_mb total_mb filesystem_used_mb; do
        case $key in size_mb) value=$SITE_SIZE_MB ;; total_mb) value=$SITE_TOTAL_MB ;; *) value=$SITE_FS_USED_MB ;; esac
        printf ',"%s":' "$key"
        if [ "$key" != filesystem_used_mb ] && { [ "$SITE_SIZE_STATUS" = skipped ] || [ "$SITE_SIZE_STATUS" = failed ]; }; then
            printf null
        else kvs_json_number "$value"; fi
    done
    printf ',"measured_entries":'; kvs_json_number "$SITE_SIZE_ENTRIES"
    printf ',"total_entries":'; kvs_json_number "$SITE_SIZE_ENTRIES_TOTAL"
    printf ',"seconds":'; kvs_json_number "$SITE_SIZE_SECONDS"
    printf ',"entries":['
    i=0
    while [ "$i" -lt "${#ENTRY_PATHS[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','
        printf '{"path":'; kvs_json_string "${ENTRY_PATHS[$i]}"
        printf ',"size_mb":'; kvs_json_number "${ENTRY_MB[$i]}"
        printf ',"kind":'; kvs_json_string "${ENTRY_KIND[$i]}"
        printf ',"state":'; kvs_json_string "${ENTRY_STATE[$i]}"
        printf '}'
        i=$((i + 1))
    done
    printf '],"excluded_patterns":['
    i=0
    while [ "$i" -lt "${#EXCLUDE_PATTERNS[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','; kvs_json_string "${EXCLUDE_PATTERNS[$i]}"; i=$((i + 1))
    done
    printf ']},"compression":{"algorithm":'
    if [ -n "$COMPRESSOR" ]; then kvs_json_string "$COMPRESSOR"; else printf null; fi
    printf ',"level":'
    case $COMPRESSOR in
        zstd) printf '%s' "$OPT_COMPRESSION" ;;
        gzip | pigz) printf 6 ;;
        *) printf null ;;
    esac
    printf '},"estimate":{"state":"%s","database_dump_mb":' "$estimate_state"
    kvs_json_number "$dump_estimate"
    printf ',"archive_mb":'; kvs_json_number "$archive_estimate"
    printf ',"method":"site-transfer-plus-database-times-0.30"},"warnings":['
    i=0
    while [ "$i" -lt "${#JSON_WARNINGS[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','; kvs_json_string "${JSON_WARNINGS[$i]}"; i=$((i + 1))
    done
    printf '],"errors":['
    i=0
    while [ "$i" -lt "${#JSON_ERROR_MESSAGES[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','
        printf '{"component":'; kvs_json_string "${JSON_ERROR_COMPONENTS[$i]}"
        printf ',"code":'; kvs_json_string "${JSON_ERROR_CODES[$i]}"
        printf ',"message":'; kvs_json_string "${JSON_ERROR_MESSAGES[$i]}"; printf '}'
        i=$((i + 1))
    done
    printf '],"site_candidates":['
    i=0
    while [ "$i" -lt "${#SITE_CANDIDATES[@]}" ]; do
        [ "$i" -eq 0 ] || printf ','; kvs_json_string "${SITE_CANDIDATES[$i]}"; i=$((i + 1))
    done
    printf ']}\n'
}

kvs_command_detect_json() {
    local status

    kvs_reset_catalogue
    kvs_resolve_site_dir
    status=$?
    if [ "$status" -ne 0 ]; then
        kvs_add_json_error installation site_not_resolved "$JSON_LAST_ERROR" "$status"
    elif ! kvs_collect yes; then
        kvs_add_json_error configuration inspection_failed "$JSON_LAST_ERROR" 1
    else
        if [ "$DB_OK" != yes ]; then
            kvs_add_json_error database database_probe_failed "$DB_ERROR" 3
        fi
        kvs_probe_catalogue
        if ! kvs_select_database_format; then
            kvs_add_json_error database format_unavailable "$JSON_LAST_ERROR" 1
        fi
        if [ "$SITE_SIZE_STATUS" = skipped ]; then kvs_warn 'site size was explicitly skipped; archive estimate is unavailable'; fi
        if [ "$SITE_SIZE_STATUS" = failed ] && [ "$JSON_EXIT" -eq 0 ]; then
            kvs_add_json_error storage measurement_failed 'site storage could not be measured' 1
        fi
    fi
    kvs_print_detect_json
    return "$JSON_EXIT"
}

kvs_print_detect() {
    printf 'kvs_export=1\n'
    printf 'site_dir=%s\n' "$SITE_DIR"
    printf 'kvs_version=%s\n' "$KVS_VERSION"
    printf 'project_url=%s\n' "$PROJECT_URL"
    printf 'domain=%s\n' "$DOMAIN"
    printf 'project_path=%s\n' "$PROJECT_PATH"
    printf 'tables_prefix=%s\n' "$TABLES_PREFIX"
    printf 'tables_prefix_multi=%s\n' "$TABLES_PREFIX_MULTI"
    printf 'db_host=%s\n' "$DB_HOST_RAW"
    printf 'db_name=%s\n' "$DB_NAME"
    printf 'db_user=%s\n' "$DB_USER"
    printf 'db_password_hint=%s\n' "$DB_PASSWORD_HINT"
    printf 'db_client=%s\n' "$DB_CLIENT"
    printf 'db_dump_tool=%s\n' "$DB_DUMP_TOOL"
    printf 'db_dump_format=%s\n' "$DB_DUMP_FORMAT"
    printf 'db_directory_reason=%s\n' "$DB_DIRECTORY_REASON"
    printf 'db_ok=%s\n' "$DB_OK"
    if [ "$DB_OK" != "yes" ]; then
        printf 'db_error=%s\n' "$DB_ERROR"
    fi
    printf 'db_server_version=%s\n' "$DB_SERVER_VERSION"
    printf 'db_tables=%s\n' "$DB_TABLES"
    printf 'db_size_mb=%s\n' "$DB_SIZE_MB"
    printf 'db_non_transactional=%s\n' "$DB_NON_TRANSACTIONAL"
    printf 'db_system_versioned=%s\n' "$DB_SYSTEM_VERSIONED"
    printf 'db_utf8mb4=%s\n' "$DB_UTF8MB4"
    printf 'site_size_mb=%s\n' "$SITE_SIZE_MB"
    printf 'site_required_mb=%s\n' "${SITE_REQUIRED_MB:-$SITE_SIZE_MB}"
    printf 'site_size_status=%s\n' "$SITE_SIZE_STATUS"
    printf 'site_size_seconds=%s\n' "$SITE_SIZE_SECONDS"
    printf 'site_size_entries=%s\n' "$SITE_SIZE_ENTRIES"
    printf 'site_size_entries_total=%s\n' "$SITE_SIZE_ENTRIES_TOTAL"
    printf 'site_fs_used_mb=%s\n' "$SITE_FS_USED_MB"
    printf 'site_total_mb=%s\n' "$SITE_TOTAL_MB"
    printf 'compressor=%s\n' "$COMPRESSOR"
    printf 'rsync=%s\n' "$HAS_RSYNC"
    # A multiline executable name cannot be represented in the report.
    if [[ $RSYNC_PATH != *$'\n'* && $RSYNC_PATH != *$'\r'* ]]; then
        printf 'rsync_path=%s\n' "$RSYNC_PATH"
    fi
    printf 'rsync_version=%s\n' "$RSYNC_VERSION"
    printf 'hostname=%s\n' "$HOST_NAME"
    printf 'ioncube=%s\n' "$SITE_IONCUBE"
    printf 'nginx_config_source=%s\n' "$NGINX_CONFIG_SOURCE"
    printf 'nginx_config_lines=%s\n' "$NGINX_CONFIG_LINES"
    printf 'nginx_site_files=%s\n' "$NGINX_SITE_FILES"
    kvs_print_external_links
    kvs_print_entry_lines
    kvs_print_nginx_config_lines
}

# The web server configuration, one nginx_config_N=<line> per line at the
# end of the report, so the head of it stays readable.
kvs_print_nginx_config_lines() {
    local line i=0

    [ -n "$NGINX_CONFIG" ] || return 0
    while IFS= read -r line; do
        i=$((i + 1))
        printf 'nginx_config_%s=%s\n' "$i" "$line"
    done <<< "$NGINX_CONFIG"
}

# The entries, the patterns of what stays behind and the storage servers,
# numbered: entry_N=path|megabytes|kind|copied or excluded (the megabytes
# empty when the walk counted nothing apart), exclude_N=pattern,
# server_N=title|path|remote|inside or outside|url.
kvs_print_entry_lines() {
    local i=0

    while [ "$i" -lt "${#ENTRY_PATHS[@]}" ]; do
        printf 'entry_%s=%s|%s|%s|%s\n' "$((i + 1))" "${ENTRY_PATHS[$i]}" "${ENTRY_MB[$i]}" "${ENTRY_KIND[$i]}" "${ENTRY_STATE[$i]}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#EXCLUDE_PATTERNS[@]}" ]; do
        printf 'exclude_%s=%s\n' "$((i + 1))" "${EXCLUDE_PATTERNS[$i]}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#SERVER_LINES[@]}" ]; do
        printf 'server_%s=%s\n' "$((i + 1))" "${SERVER_LINES[$i]}"
        i=$((i + 1))
    done
}

kvs_print_candidates() {
    local count=${#SITE_CANDIDATES[@]}
    local i=0

    while [ "$i" -lt "$count" ]; do
        printf 'site_candidate_%s=%s\n' "$((i + 1))" "${SITE_CANDIDATES[$i]}"
        i=$((i + 1))
    done
}

kvs_print_summary() {
    kvs_say ""
    kvs_say "Installation detected on ${HOST_NAME:-this server}"
    kvs_say "  KVS version:     ${KVS_VERSION:-unknown}"
    kvs_say "  Site directory:  $SITE_DIR ($(kvs_site_size_text))"
    kvs_print_entries
    kvs_print_servers
    kvs_say "  Project URL:     ${PROJECT_URL:-unknown}"
    kvs_say "  Table prefix:    ${TABLES_PREFIX:-unknown}"
    kvs_say "  Database:        ${DB_NAME:-unknown} on ${DB_HOST_RAW:-localhost}, user ${DB_USER:-unknown}, password ${DB_PASSWORD_HINT:-<empty>}"
    if [ "$DB_OK" = "yes" ]; then
        kvs_say "  Database access: OK ($DB_SERVER_VERSION, $DB_TABLES tables, $(kvs_human_mb "$DB_SIZE_MB"))"
        if [ "$DB_NON_TRANSACTIONAL" -gt 0 ]; then
            kvs_say "  Table engines:   $DB_NON_TRANSACTIONAL tables use MyISAM or Aria, the dump locks the tables while it runs"
        fi
    else
        kvs_say "  Database access: FAILED ($DB_ERROR)"
    fi
    kvs_say "  Dump:            ${DB_DUMP_TOOL:-no dump tool found}, $DB_DUMP_FORMAT format, compressed with $COMPRESSOR"
    if [ "$DB_DUMP_FORMAT" = sql ] && [ "$OPT_DATABASE_FORMAT" = auto ]; then
        kvs_say "  Format choice:   $DB_DIRECTORY_REASON"
    fi
    kvs_say ""
}

# The archive default name, and the dump default name with --dump-only.
kvs_output_base() {
    local base

    base=$DOMAIN
    if [ -z "$base" ]; then
        base=${SITE_DIR##*/}
    fi
    if [ -z "$base" ]; then
        base="kvs"
    fi
    printf './%s' "$base"
}

# In archive mode stdout can be the archive itself, so the question is asked
# through /dev/tty and a terminal on stdin or stderr is what makes the run
# interactive. No terminal at all means an unattended run: go ahead.
kvs_confirm() {
    local prompt="$1"
    local answer

    if [ "$OPT_ASSUME_YES" = "yes" ]; then
        return 0
    fi
    if [ ! -t 0 ] && [ ! -t 2 ]; then
        return 0
    fi
    if ! (: < /dev/tty) 2> /dev/null; then
        return 0
    fi
    printf '%s ' "$prompt" > /dev/tty
    read -r answer < /dev/tty || return 0
    case $answer in
        '' | y | Y | yes | YES | Yes) return 0 ;;
        *) return 1 ;;
    esac
}

kvs_write_manifest() {
    local path="$1"
    local dump_name="$2"
    local bytes="$3"

    {
        printf 'format=1\n'
        kvs_print_detect
        printf 'site=%s\n' "$KVS_ARCHIVE_SITE_DIR"
        printf 'dump=%s\n' "$dump_name"
        printf 'created=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'dump_bytes=%s\n' "$bytes"
    } > "$path"
}

kvs_report_archive() {
    local path="$1"
    local bytes
    local mb

    bytes=$(kvs_file_size "$path") || bytes=0
    mb=$((bytes / 1048576))
    kvs_say ""
    kvs_say "Archive written: $path ($(kvs_human_mb "$mb"))"
    kvs_say ""
    kvs_say "Next steps:"
    kvs_say "  1. Copy the archive to the new server, for example:"
    kvs_say "       scp $path root@NEW-SERVER:/root/"
    kvs_say "  2. Run the kvs-install setup there and answer the import question"
    kvs_say "     with \"Yes, from an archive on this server\", or headless:"
    kvs_say "       IMPORT_ARCHIVE=/root/${path##*/} ./setup.sh"
}

#################################################################
# Commands
#################################################################

# The encoding of the site: ionCube leaves its signatures at the top of
# admin/include/functions_base.php, which every request loads first (the
# "<?php //0xxxxx" header, the loader check). The new server builds its
# PHP image with or without the loader from this. Only the head of the
# file is read: an encoded one is large.
kvs_probe_encoding() {
    local file="$SITE_DIR/admin/include/functions_base.php"
    local head="" first=""

    SITE_IONCUBE="unknown"
    [ -r "$file" ] || return 0
    IFS= read -r -N 4096 head < "$file" || true
    first=${head%%$'\n'*}
    if [[ "$first" =~ ^[[:space:]]*\<\?php[[:space:]]+//[0-9a-f]{5,6} ]] ||
        [[ "$head" == *"extension_loaded('ionCube Loader')"* ]] ||
        [[ "$head" == *_il_exec* ]]; then
        SITE_IONCUBE="yes"
    else
        SITE_IONCUBE="no"
    fi
}

# The web server configuration the site runs under, for the new server to
# keep its custom rules and, when the site has no _INSTALL/nginx_config.txt,
# to recover the KVS rewrite rules from it. nginx -T prints every file the
# running configuration includes (nginx.conf, sites-enabled, conf.d,
# snippets), each behind a "# configuration file <path>:" line; without a
# usable nginx binary the files under the configuration directory are read
# the same way. The report carries the configuration one line per key at
# its end, and apart the files that name the site directory or the
# project path: the vhost among them, whatever its place under /etc/nginx.
kvs_probe_web_server_config() {
    local nginx="" file="" line="" current="" root="${KVS_EXPORT_NGINX_ROOT:-/etc/nginx}"
    local -a candidates=(nginx /usr/sbin/nginx /usr/local/sbin/nginx /usr/local/nginx/sbin/nginx)

    NGINX_CONFIG_SOURCE="none"
    NGINX_CONFIG_LINES=0
    NGINX_CONFIG=""
    NGINX_SITE_FILES=""
    # KVS_EXPORT_NGINX_BIN names the binary to use instead of looking for
    # one; KVS_EXPORT_NGINX_ROOT the configuration directory read when the
    # binary cannot print the configuration. Both are for the tests.
    if [ -n "${KVS_EXPORT_NGINX_BIN:-}" ]; then
        candidates=("$KVS_EXPORT_NGINX_BIN")
    fi
    for nginx in ${candidates[@]+"${candidates[@]}"}; do
        command -v "$nginx" > /dev/null 2>&1 || continue
        if NGINX_CONFIG=$("$nginx" -T 2> /dev/null < /dev/null) && [ -n "$NGINX_CONFIG" ]; then
            NGINX_CONFIG_SOURCE="nginx -T"
            break
        fi
        NGINX_CONFIG=""
    done
    if [ -z "$NGINX_CONFIG" ] && [ -d "$root" ]; then
        while IFS= read -r file; do
            [ -r "$file" ] || continue
            NGINX_CONFIG="${NGINX_CONFIG}# configuration file ${file}:"$'\n'"$(< "$file")"$'\n'
        done < <(find -L "$root" -maxdepth 3 -type f \( -name '*.conf' -o -path '*/sites-enabled/*' \) 2> /dev/null | sort)
        NGINX_CONFIG=${NGINX_CONFIG%$'\n'}
        [ -z "$NGINX_CONFIG" ] || NGINX_CONFIG_SOURCE="files"
    fi
    [ -n "$NGINX_CONFIG" ] || return 0
    NGINX_CONFIG_LINES=$(printf '%s\n' "$NGINX_CONFIG" | wc -l)
    NGINX_CONFIG_LINES=${NGINX_CONFIG_LINES//[!0-9]/}
    while IFS= read -r line; do
        case "$line" in
            "# configuration file "*)
                current=${line#"# configuration file "}
                current=${current%:}
                continue
                ;;
        esac
        [ -n "$current" ] || continue
        if [[ "$line" == *"$SITE_DIR"* ]] || { [ -n "$PROJECT_PATH" ] && [[ "$line" == *"$PROJECT_PATH"* ]]; }; then
            case ",$NGINX_SITE_FILES," in
                *",$current,"*) ;;
                *) NGINX_SITE_FILES="${NGINX_SITE_FILES:+$NGINX_SITE_FILES,}$current" ;;
            esac
        fi
    done <<< "$NGINX_CONFIG"
}

kvs_collect() {
    local measure_site="${1:-yes}"
    local setup="$SITE_DIR/admin/include/setup.php"
    local setup_db="$SITE_DIR/admin/include/setup_db.php"
    local version_file="$SITE_DIR/admin/include/version.php"
    local required_file

    if [ "$OPT_JSON" = yes ]; then
        for required_file in "$setup" "$version_file"; do
            if [ -f "$required_file" ] && [ ! -r "$required_file" ]; then
                kvs_error "$required_file is not readable by $(id -un)"
                return 1
            fi
        done
    fi

    kvs_detect_tar
    PROJECT_PATH=$(kvs_config_value "$setup" project_path)
    PROJECT_URL=$(kvs_config_value "$setup" project_url)
    TABLES_PREFIX=$(kvs_config_value "$setup" tables_prefix)
    TABLES_PREFIX_MULTI=$(kvs_config_value "$setup" tables_prefix_multi)
    DOMAIN=$(kvs_url_domain "$PROJECT_URL")
    if [ -z "$TABLES_PREFIX" ]; then
        kvs_warn "no tables_prefix in $setup"
    fi
    if [ ! -f "$version_file" ]; then
        kvs_error "$version_file is missing, $SITE_DIR does not hold a complete KVS installation"
        return 1
    fi
    KVS_VERSION=$(kvs_config_value "$version_file" project_version)
    if [ -z "$KVS_VERSION" ]; then
        kvs_warn "no project_version in $version_file"
    fi
    if [ ! -f "$setup_db" ]; then
        kvs_error "$setup_db is missing, the database credentials live there"
        return 1
    fi
    if [ ! -r "$setup_db" ]; then
        kvs_error "$setup_db is not readable by $(id -un), run this as root or give this user passwordless sudo"
        return 1
    fi
    kvs_define_value "$setup_db" DB_HOST DB_HOST_RAW || return 1
    kvs_define_value "$setup_db" DB_LOGIN DB_USER || return 1
    kvs_define_value "$setup_db" DB_DEVICE DB_NAME || return 1
    kvs_define_value "$setup_db" DB_PASS DB_PASSWORD || return 1
    DB_PASSWORD_HINT=$(kvs_mask_password "$DB_PASSWORD")
    HOST_NAME=$(kvs_hostname)
    kvs_detect_tools || return 1
    kvs_build_connection_args
    kvs_probe_database
    kvs_probe_servers
    if [ "$measure_site" = "yes" ]; then
        kvs_probe_encoding
        kvs_probe_web_server_config
        kvs_collect_entries || return 1
        kvs_measure_site
        kvs_fill_entry_sizes
    fi
    return 0
}

kvs_command_detect() {
    local status

    if [ "$OPT_JSON" = yes ]; then
        kvs_command_detect_json
        return $?
    fi

    kvs_resolve_site_dir
    status=$?
    if [ "$status" -ne 0 ]; then
        printf 'kvs_export=1\n'
        kvs_print_candidates
        return "$status"
    fi
    if ! kvs_collect yes; then
        printf 'kvs_export=1\n'
        return 1
    fi
    kvs_select_database_format || return 1
    kvs_collect_external_links
    kvs_print_detect
    return 0
}

kvs_command_dump() {
    kvs_resolve_site_dir || return $?
    kvs_collect no || return 1
    kvs_require_dump_tool || return $?
    kvs_select_database_format || return 1
    if [ "$DB_DUMP_FORMAT" = sql ]; then
        kvs_build_dump_args || return 1
    fi
    kvs_compressor_args
    kvs_say "Dumping ${DB_NAME} with ${DB_DUMP_TOOL}, compressed with ${COMPRESSOR}"
    if ! kvs_stream_dump; then
        kvs_error "the dump failed, the output is incomplete"
        return 1
    fi
    return 0
}

# The tar options that leave the excluded entries out of the archive. The
# members start with the site directory name, so the patterns are anchored
# there (GNU tar; a pattern would otherwise match anywhere down the tree).
# A tar that is not GNU tar, the one of BusyBox, stops on these matching
# options: it gets every name escaped, since it reads an exclude as a
# wildcard pattern, and nothing else. It also matches a pattern below any
# directory: kvs_refuse_unanchored_excludes has looked for a path it would
# wrongly leave behind.
kvs_archive_excludes() {
    local pattern

    TAR_EXCLUDES=()
    kvs_detect_tar
    if [ "${#EXCLUDE_PATTERNS[@]}" -gt 0 ] && [ "$TAR_KIND" = gnu ]; then
        TAR_EXCLUDES=(--anchored)
        # A name matches as it is written; only the "/*" that leaves what
        # a directory holds behind is a wildcard, with the name escaped.
        for pattern in ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}; do
            case $pattern in
                */\*) TAR_EXCLUDES+=(--wildcards "--exclude=${KVS_ARCHIVE_SITE_DIR}$(kvs_glob_escape "${pattern%/\*}")/*") ;;
                *) TAR_EXCLUDES+=(--no-wildcards "--exclude=${KVS_ARCHIVE_SITE_DIR}${pattern}") ;;
            esac
        done
    elif [ "${#EXCLUDE_PATTERNS[@]}" -gt 0 ]; then
        for pattern in ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}; do
            case $pattern in
                */\*) TAR_EXCLUDES+=("--exclude=${KVS_ARCHIVE_SITE_DIR}$(kvs_glob_escape "${pattern%/\*}")/*") ;;
                *) TAR_EXCLUDES+=("--exclude=${KVS_ARCHIVE_SITE_DIR}$(kvs_glob_escape "$pattern")") ;;
            esac
        done
    fi
    # The staging directory, by its unique name at any depth: tar may meet
    # it again inside the site through a symlink in a followed target or a
    # bind mount, which no path check sees, and would then archive the
    # staging www link, and the site behind it, again and again until the
    # disk is full.
    if [ -n "$STAGING_DIR" ]; then
        if [ "$TAR_KIND" = gnu ]; then
            TAR_EXCLUDES+=(--no-anchored "--exclude=${STAGING_DIR##*/}")
        else
            TAR_EXCLUDES+=("--exclude=${STAGING_DIR##*/}")
        fi
    fi
}

# Identify GNU tar or BusyBox once. The
# archive options, the reading of its exit status and the check below all
# depend on it.
kvs_detect_tar() {
    local alternate
    [ -z "$TAR_KIND" ] || return 0
    TAR_VERSION=$(tar --version 2>&1 < /dev/null) || :
    case $TAR_VERSION in
        *'GNU tar'*) TAR_KIND=gnu ;;
        *BusyBox*|*busybox*) TAR_KIND=busybox ;;
        *)
            TAR_KIND=other
            if command -v gtar >/dev/null 2>&1 && alternate=$(gtar --version 2>/dev/null < /dev/null) &&
                [[ $alternate = *'GNU tar'* ]]; then
                TAR_CMD=gtar
                TAR_KIND=gnu
            fi
            ;;
    esac
}

# Without --anchored, the pattern of www/backup also matches below a
# directory of the site that is itself named www: www/lib/www/backup would
# stay behind with it, unseen. For a tar that is not GNU tar, look for such
# a path among those that travel, and refuse the archive when there is one.
# First verify that the selected tar keeps a directory shell and a nested
# namesake while omitting the excluded child. Do this before the dump.
kvs_refuse_unanchored_excludes() {
    local pattern rel tail site found probe status=0
    local -a kept=() clash=()

    kvs_detect_tar
    [ "${#EXCLUDE_PATTERNS[@]}" -gt 0 ] || return 0
    local -a match_options=()
    case $TAR_KIND in
        gnu) match_options=(--anchored --wildcards) ;;
        busybox) ;;
        *) kvs_error "tar reports: ${TAR_VERSION%%$'\n'*}. Transient directories (tmp and compiled templates) are always left out. Put GNU tar or BusyBox tar first on PATH, or install GNU tar as gtar."; return 1 ;;
    esac
    probe=$(mktemp -d 2> /dev/null) || { kvs_error "cannot create a temporary directory for the tar probe"; return 1; }
    if ! {
        mkdir -p "$probe/tree/tmp" "$probe/tree/other/tmp" "$probe/out" &&
        : > "$probe/tree/tmp/member" && : > "$probe/tree/other/tmp/member" &&
        "$TAR_CMD" -cf "$probe/archive" ${match_options[@]+"${match_options[@]}"} '--exclude=tree/tmp/*' -C "$probe" tree &&
        "$TAR_CMD" -xf "$probe/archive" -C "$probe/out" &&
        [ -d "$probe/out/tree/tmp" ] && [ ! -e "$probe/out/tree/tmp/member" ] && [ -f "$probe/out/tree/other/tmp/member" ]
    } 2>/dev/null </dev/null; then
        status=1
    fi
    rm -rf -- "$probe"
    if [ "$status" != 0 ]; then
        kvs_error "the tar of this server cannot leave the excluded paths out while retaining the requested directories (--exclude)"
        kvs_say "Install GNU tar and run the export again."
        return 1
    fi
    [ "$TAR_KIND" != gnu ] || return 0
    site=$(kvs_glob_escape "$SITE_DIR")
    for pattern in ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}; do
        rel=$(kvs_glob_escape "${pattern%/\*}")
        tail=""
        [ "$pattern" = "${pattern%/\*}" ] || tail="/*"
        kept+=(-o -path "$site$rel")
        clash+=(-o -path "$site/$KVS_ARCHIVE_SITE_DIR$rel$tail" -o -path "$site/*/$KVS_ARCHIVE_SITE_DIR$rel$tail")
    done
    # A directory find cannot read is one tar cannot read either.
    found=$(find -L "$SITE_DIR" \( "${kept[@]:1}" \) -prune -o \( "${clash[@]:1}" \) -prune -print 2> /dev/null < /dev/null) || true
    [ -n "$found" ] || return 0
    kvs_error "the tar of this server is not GNU tar and would leave these paths out of the archive with the excluded ones:"
    while IFS= read -r pattern; do
        kvs_say "  $pattern"
    done <<< "$found"
    kvs_say "Install GNU tar, or move them out of a directory named $KVS_ARCHIVE_SITE_DIR."
    return 1
}

# Copy permissions without reading old archive data into the new export.
kvs_copy_export_permissions() {
    local output="$1" staged="$2" old_acl staged_acl attributes staged_attributes

    if cp --attributes-only --version > /dev/null 2>&1; then
        cp --attributes-only --preserve=mode,ownership -- "$output" "$staged"
        return $?
    fi
    # Old coreutils has no --attributes-only. Restore ownership first:
    # chown can clear the special mode bits. Keep a real access ACL when
    # the ACL tools are installed, including its numeric users and groups.
    [ -r "$output" ] && attributes=$(stat -c '%u:%g %a' -- "$output") || return 1
    chown -- "${attributes% *}" "$staged" || return 1
    command -v getfacl >/dev/null || { kvs_error "getfacl is required to check access ACLs"; return 1; }
    old_acl=$(getfacl -csn -- "$output") && staged_acl=$(getfacl -csn -- "$staged") || return 1
    # An empty --skip-base listing has only mode bits. A default ACL on
    # the staging directory can give the new file additional named entries.
    if [ -n "$old_acl$staged_acl" ]; then
        command -v setfacl >/dev/null || { kvs_error "setfacl is required to preserve the access ACL"; return 1; }
        getfacl -cpn -- "$output" | setfacl --set-file=- -- "$staged" || return 1
    fi
    chmod -- "${attributes##* }" "$staged" || return 1
    staged_attributes=$(stat -c '%u:%g %a' -- "$staged") && [ "$staged_attributes" = "$attributes" ] || return 1
    staged_acl=$(getfacl -csn -- "$staged") && [ "$staged_acl" = "$old_acl" ]
}

# Publish only a complete export. A private sibling stage keeps a previous
# export intact through dump, compression and tar failures, on the same disk.
kvs_publish_export() {
    local staged="$1" output="$2"
    local sync_error
    local -a directory_args=()

    if [ -L "$output" ] || { [ -e "$output" ] && [ ! -f "$output" ]; }; then
        kvs_error "$output is not a regular output file"
        return 1
    fi
    if [ -f "$output" ] && [ -O "$output" ]; then
        # A previous output of ours keeps its mode, which includes the access
        # ACL; mode bits alone cannot restore it. Copy attributes only, leaving
        # the completed export data intact.
        if ! kvs_copy_export_permissions "$output" "$staged"; then
            kvs_error "could not preserve the permissions of $output; choose another path with -o or explicitly remove the old file before retrying"
            return 1
        fi
        # Swapped for someone else's file after the check: its owner would
        # have been copied onto the export.
        if [ ! -O "$staged" ]; then
            kvs_error "$output changed owner during the export; the previous output was not replaced"
            return 1
        fi
    elif ! chmod 600 -- "$staged"; then
        # No previous output of ours to inherit a mode from: the staged file
        # was created with the caller's umask (0644 under 022) and holds the
        # database dump and setup_db.php, so restrict it before it leaves the
        # 0700 stage for a possibly world-readable destination. An output
        # another user created first (a shared /tmp, a predictable name) is
        # replaced by this private file, never lent its owner or mode.
        kvs_error "could not restrict the permissions of the staged export"
        return 1
    fi
    # Older coreutils can only flush the whole system. Detect file operand
    # support up front so an actual write error never selects the fallback.
    if [[ $(LC_ALL=C sync --help 2>/dev/null) == *--file-system* ]]; then
        if ! sync -- "$staged"; then
            kvs_error "could not sync the staged export; the previous output was not replaced"
            return 1
        fi
        directory_args=(-- "$3")
    fi
    # -T refuses a directory created at the destination during the export.
    if ! mv -fT -- "$staged" "$output"; then
        kvs_error "could not publish $output; the previous output was not replaced"
        return 1
    fi
    if ! sync_error=$(LC_ALL=C sync ${directory_args[@]+"${directory_args[@]}"} 2>&1); then
        case "$sync_error" in
            *": Invalid argument"|*": Operation not supported"|*": Not supported")
                if [ -n "${directory_args[0]:-}" ] && sync; then return 0; fi ;;
        esac
        kvs_error "$output is in place but its durability is not confirmed. $sync_error"
        return 1
    fi
}

# GNU tar exits 1 when a file under a live site changes, is removed, or shrinks
# while it reads it (the site is not frozen: uploads, admin/logs), so status 1
# is a warning, not a failure; only status 2 or more is a real error. Status 1
# is no promise of a complete archive, though: a file removed before tar read
# it is missing, and one that shrank is padded with zeros. tar's lines name
# them, and the archive is called complete only when every line is a plain
# change. $1 is tar's exit status and $2 a file holding its standard error.
# A tar that is not GNU tar gets no such tolerance: the one of BusyBox exits
# 1 on every error, a full disk and a file it cannot open included, so any
# status but 0 fails the archive. Its lines are still shown.
# A bad sector looks like a file that shrank when the read that met it
# returned the bytes before it. Each of these files is read again, under the
# directory of the error file, where the members are named from: one that
# cannot be read to its end fails the archive. Another run would pad it too.
kvs_archive_tar_ok() {
    local status="$1" errfile="$2" line member
    local removed="" shrank="" unread="" other="no"

    if [ -s "$errfile" ]; then
        while IFS= read -r line; do
            kvs_say "  $line"
            case $line in
                *": file changed as we read it") ;;
                *": File removed before we read it")
                    member=${line%": File removed before we read it"}
                    kvs_tar_member "${member#*: }"
                    removed="$removed $(kvs_printable "$KVS_FIELD")"
                    ;;
                *": File shrank by "*)
                    member=${line%%": File shrank by "*}
                    kvs_tar_member "${member#*: }"
                    shrank="$shrank $(kvs_printable "$KVS_FIELD")"
                    if [ -e "${errfile%/*}/$KVS_FIELD" ] && ! cat -- "${errfile%/*}/$KVS_FIELD" > /dev/null; then
                        unread="$unread $(kvs_printable "$KVS_FIELD")"
                    fi
                    ;;
                *) other="yes" ;;
            esac
        done < "$errfile"
    fi
    [ "$status" -eq 0 ] && return 0
    kvs_detect_tar
    [ "$status" -eq 1 ] && [ "$TAR_KIND" = gnu ] || return 1
    if [ -n "$unread" ]; then
        kvs_error "this server cannot read these files to their end (a failing disk?), and tar completed them with zeros:$unread; repair them or leave them behind with --exclude <path>"
        return 1
    fi
    kvs_warn "files changed, were removed, or shrank under the site while the archive was read"
    [ -z "$removed" ] || kvs_warn "missing from the archive, removed before tar read them:$removed"
    [ -z "$shrank" ] || kvs_warn "padded with zeros in the archive, they shrank while tar read them:$shrank"
    if [ -n "$removed$shrank" ]; then
        kvs_warn "the archive is not complete; a re-run captures these files"
    elif [ ! -s "$errfile" ]; then
        kvs_warn "tar named nothing; check the archive before trusting it"
    elif [ "$other" = "yes" ]; then
        kvs_warn "tar's lines above say what is missing or changed; check them before trusting the archive"
    else
        kvs_warn "the archive holds every file, a changed one as tar read it; a re-run captures their current state"
    fi
    return 0
}

# kvs_tar_member <name>: KVS_FIELD is the name of a member as it is, from a
# message of GNU tar, which escapes the colon, the backslash and every byte
# that is no printable ASCII (LC_ALL=C).
kvs_tar_member() {
    printf -v KVS_FIELD '%b' "${1//\\:/:}"
}

# kvs_path_excluded <relative path>: the path is left out of the archive by
# one of the exclusion patterns ("/X" leaves X behind, "/X/*" its contents).
kvs_path_excluded() {
    local rel="$1" pattern base

    for pattern in ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}; do
        base=${pattern#/}
        case $base in
            */\*)
                base=${base%/\*}
                case $rel in
                    "$base"/*) return 0 ;;
                esac
                ;;
            *)
                case $rel in
                    "$base" | "$base"/*) return 0 ;;
                esac
                ;;
        esac
    done
    return 1
}

# A symlink of the site whose target is missing (a storage disk that is not
# mounted, a deleted directory) is dropped by tar -h with status 1, exactly
# like a file deleted during the run: the archive would leave that part of
# the site behind, contents and all, under a mere warning. Refuse before the
# dump instead, naming each one, unless it is left behind anyway.
kvs_refuse_dangling_links() {
    local link rel count=0
    local -a found=()

    kvs_site_links
    for link in ${SITE_LINKS[@]+"${SITE_LINKS[@]}"}; do
        [ -e "$link" ] && continue
        rel=${link#"$SITE_DIR"/}
        kvs_path_excluded "$rel" && continue
        count=$((count + 1))
        [ "$count" -gt 10 ] || found+=("  $rel -> $(readlink -- "$link" 2> /dev/null)")
    done
    [ "$count" -gt 0 ] || return 0
    kvs_dangling_error "$count" ${found[@]+"${found[@]}"}
    return 1
}

# kvs_dangling_error <count> <line...>: the refusal, with the first links.
kvs_dangling_error() {
    local count="$1" link

    shift
    kvs_error "the site holds $count symlink(s) to nothing (a disk that is not mounted?): tar would leave them, and what they should hold, out of the archive. Mount their target, or leave them behind with --exclude <path>:"
    for link in "$@"; do
        kvs_say "$link"
    done
    [ "$count" -le 10 ] || kvs_say "  and $((count - 10)) more"
}

# kvs_has_glob_char <text>: it holds a character a wildcard pattern reads
# as one (* ? [ or a backslash).
kvs_has_glob_char() {
    case $1 in
        *[\*\?\[\\]*) return 0 ;;
    esac
    return 1
}

# kvs_prune_paths <root> <root relative to the site, empty for the site>
# KVS_PRUNE: the paths under root that a search reaching it through that
# path leaves out, the excluded ones. A name holding a wildcard character
# is kept in, so a pattern read otherwise can only make the list longer.
kvs_prune_paths() {
    local root="$1" shown="$2" pattern path

    KVS_PRUNE=()
    for pattern in ${EXCLUDE_PATTERNS[@]+"${EXCLUDE_PATTERNS[@]}"}; do
        path=${pattern#/}
        path=${path%/\*}
        kvs_has_glob_char "$path" && continue
        if [ -n "$shown" ]; then
            case $path in
                "$shown"/*) path=${path#"$shown"/} ;;
                *) continue ;;
            esac
        fi
        KVS_PRUNE+=("$root/$path")
    done
}

# kvs_walk_links <root> <output file>
# The symbolic links under root, null separated in the output file, none
# followed, without entering the paths of KVS_PRUNE (a network mount can
# hold millions of files). There is no time limit: find reads the
# directories, and needs no stat of every file where the filesystem
# reports the type of its entries.
kvs_walk_links() {
    local root="$1" output="$2" path
    local -a prune=()

    : > "$output" || return 1
    for path in ${KVS_PRUNE[@]+"${KVS_PRUNE[@]}"}; do
        prune+=(-o -path "$(kvs_glob_escape "$path")")
    done
    if [ "${#prune[@]}" -gt 0 ]; then
        prune=(\( "${prune[@]:1}" \) -prune -o)
    fi
    # A directory it cannot read is one the transfer, running as the same
    # user, cannot read either: find's status is not the walk's.
    find -H "$root" ${prune[@]+"${prune[@]}"} -type l -print0 > "$output" 2> /dev/null < /dev/null || true
    return 0
}

# kvs_links_searched <directory> <its path relative to the site>
# An earlier search already met every link the transfer finds under that
# directory reached through that path: it walked a directory holding it
# and left out nothing under it that this path keeps in (KVS_PRUNE, as
# kvs_prune_paths sets it for that path). The walks are those of
# kvs_collect_external_links, in WALKED_ROOT and WALKED_PRUNE.
kvs_links_searched() {
    local dir="$1" shown="$2" k=0 m pruned kept wanted
    local -a walks=()

    kvs_prune_paths "$dir" "$shown"
    while [ "$k" -lt "${#WALKED_ROOT[@]}" ]; do
        case "$dir/" in
            "${WALKED_ROOT[$k]}"/*) walks+=("$k") ;;
        esac
        k=$((k + 1))
    done
    for k in ${walks[@]+"${walks[@]}"}; do
        kept=yes
        m=0
        while [ "$m" -lt "${#WALKED_PRUNE[@]}" ]; do
            if [ "${WALKED_PRUNE_WALK[$m]}" = "$k" ]; then
                pruned=${WALKED_PRUNE[$m]}
                # That walk never entered the directory.
                case "$dir/" in
                    "$pruned"/*)
                        kept=no
                        break
                        ;;
                esac
                # It left out a part this path keeps in.
                case "$pruned/" in
                    "$dir"/*)
                        kept=no
                        for wanted in ${KVS_PRUNE[@]+"${KVS_PRUNE[@]}"}; do
                            [ "$wanted" != "$pruned" ] || kept=yes
                        done
                        [ "$kept" = yes ] || break
                        ;;
                esac
            fi
            m=$((m + 1))
        done
        [ "$kept" = no ] || return 0
    done
    return 1
}

# A name as one printable line: a control character becomes "?".
kvs_printable() {
    printf '%s' "${1//[[:cntrl:]]/?}"
}

# kvs_entry_field <text>: KVS_FIELD is the text as a field of an
# external_entry_N line, exact and on one line: "%", "|" and every control
# character are written %XX (hexadecimal), anything else as it is.
kvs_entry_field() {
    local rest="$1" char code

    case $rest in
        *[[:cntrl:]%\|]*) ;;
        *)
            KVS_FIELD=$rest
            return 0
            ;;
    esac
    KVS_FIELD=""
    while [ -n "$rest" ]; do
        char=${rest:0:1}
        rest=${rest:1}
        case $char in
            [[:cntrl:]] | % | \|)
                printf -v code '%%%02X' "'$char"
                KVS_FIELD="$KVS_FIELD$code"
                ;;
            *) KVS_FIELD="$KVS_FIELD$char" ;;
        esac
    done
    return 0
}

# kvs_system_dir <resolved directory> <resolved site directory>
# A directory no link is accepted to without asking, and that the search
# does not enter: one holding the site (/ at worst), a system directory
# or anything under /etc, /root, /boot, /proc, /sys, /dev and /run.
kvs_system_dir() {
    local dir="${1%/}" site="$2"

    case "$site/" in
        "$dir"/*) return 0 ;;
    esac
    case $dir in
        '' | /home | /usr | /var | /etc | /etc/* | /root | /root/* | /boot | /boot/* | /proc | /proc/* | /sys | /sys/* | /dev | /dev/* | /run | /run/*) return 0 ;;
    esac
    return 1
}

# The numeric owner of a path, through the links.
kvs_owner_uid() {
    stat -L -c %u -- "$1" 2> /dev/null < /dev/null
}

# The symbolic links that lead out of the site, as the import transfer and
# the archive meet them: rsync (--copy-unsafe-links) and tar (-h) follow
# them and copy what they point to, read with the rights of the user they
# run as, root most often, into files the PHP user owns on the new server.
# The links inside a directory such a link leads to are followed too, and
# so on, as are the links within the site or such a directory that lead
# into a part an exclusion kept out of the search (an absolute one brings
# that part back under its own path). A directory is searched again only
# when an earlier search left out a part the new path keeps in
# (kvs_links_searched); one holding the site or a system directory is not
# entered at all (EXTERNAL_LINKS_COMPLETE is then "no"). A link met
# through two paths may be listed under either. A link leads somewhere
# when test -e follows it, as rsync and tar do; one that does to what
# readlink -f cannot give is kind "unknown", to check, and the search is
# then not complete either. Resolved paths are kept whole (kvs_resolve):
# one ending with a line break is not taken for another one.
#
# A link is "allowed", copied without asking, when it is the layout of a
# contents directory on another disk: contents itself or an entry right
# under contents/, to a directory that is no system directory, whose owner
# is the owner of the site or of its own contents, admin/data or tmp
# directory (each where it is, not a link), root excluded, from which no
# further link leads out, and whose path and target hold no control
# character. A link to a device, a FIFO or a socket is "refused": the
# import never copies those. Any other is "review": the setup asks first,
# the archive needs --follow-external-links.
#
# EXTERNAL_LINKS holds the first EXTERNAL_LINKS_MAX as "state|kind|path ->
# link text", refused first, then review; EXTERNAL_LINKS_COUNT counts them
# all, EXTERNAL_LINKS_REVIEW the refused and review ones, of which
# EXTERNAL_LINKS_SPECIAL are refused. EXTERNAL_LINKS_DIGEST is the sha256
# of what those point to (kind and resolved target, each once), the same
# whatever path the search met them through, which a later pass compares
# with the set accepted before. EXTERNAL_ENTRIES holds every one as
# "state|kind|path|resolved target", both written by kvs_entry_field. A
# link to nothing copies nothing and is left out, as are those under an
# excluded path; DANGLING_LINKS lists those of the site itself, and
# FOLLOWED_DANGLING those of the directories the search went on to.
kvs_collect_external_links() {
    local site link rel target kind root owner state found line entry i=0 j k
    local -a roots=() shown=() origin=() owners=()
    local -a found_rel=() found_text=() found_kind=() found_target=() found_origin=() found_level=() found_state=()
    local -a lines_refused=() lines_review=() lines_allowed=() digest_input=()

    EXTERNAL_LINKS=()
    EXTERNAL_ENTRIES=()
    EXTERNAL_LINKS_COUNT=0
    EXTERNAL_LINKS_REVIEW=0
    EXTERNAL_LINKS_SPECIAL=0
    EXTERNAL_LINKS_DIGEST=""
    EXTERNAL_LINKS_COMPLETE="no"
    DANGLING_LINKS=()
    DANGLING_LINKS_COUNT=0
    FOLLOWED_DANGLING=()
    FOLLOWED_DANGLING_COUNT=0
    LINKS_IN_SITE=0
    site=$SITE_DIR
    if kvs_resolve "$SITE_DIR"; then
        site=$KVS_RESOLVED
    fi
    LINKS_FILE=$(mktemp "${TMPDIR:-/tmp}/kvs-export-links.XXXXXX" 2> /dev/null) || {
        LINKS_FILE=""
        kvs_warn "could not create a file in ${TMPDIR:-/tmp} (full?) to look for the links leading out of the site"
        return 0
    }
    EXTERNAL_LINKS_COMPLETE="yes"
    owner=$(kvs_owner_uid "$site")
    [ -z "$owner" ] || [ "$owner" = 0 ] || owners+=("$owner")
    # The user PHP writes as owns admin/data and tmp, also where root owns
    # the rest of the site. Only where they are themselves, not a link that
    # whoever writes in the site could point at another user's directory.
    for root in "$site/contents" "$site/admin/data" "$site/tmp"; do
        [ -d "$root" ] || continue
        kvs_resolve "$root" && [ "$KVS_RESOLVED" = "$root" ] || continue
        owner=$(kvs_owner_uid "$root")
        [ -z "$owner" ] || [ "$owner" = 0 ] || owners+=("$owner")
    done
    roots=("$site")
    shown=("")
    origin=(-1)
    WALKED_ROOT=()
    WALKED_PRUNE=()
    WALKED_PRUNE_WALK=()
    while [ "$i" -lt "${#roots[@]}" ]; do
        # Two links met in one search may lead to the same directory.
        if [ "$i" -gt 0 ] && kvs_links_searched "${roots[$i]}" "${shown[$i]}"; then
            i=$((i + 1))
            continue
        fi
        kvs_prune_paths "${roots[$i]}" "${shown[$i]}"
        kvs_walk_links "${roots[$i]}" "$LINKS_FILE" || {
            EXTERNAL_LINKS_COMPLETE="no"
            i=$((i + 1))
            continue
        }
        for root in ${KVS_PRUNE[@]+"${KVS_PRUNE[@]}"}; do
            WALKED_PRUNE+=("$root")
            WALKED_PRUNE_WALK+=("${#WALKED_ROOT[@]}")
        done
        WALKED_ROOT+=("${roots[$i]}")
        while IFS= read -r -d '' link; do
            [ "$i" -ne 0 ] || LINKS_IN_SITE=$((LINKS_IN_SITE + 1))
            rel=${link#"${roots[$i]}"/}
            [ -z "${shown[$i]}" ] || rel="${shown[$i]}/$rel"
            # Whether it leads somewhere, as rsync and tar follow it.
            if [ ! -e "$link" ]; then
                if [ "$i" -eq 0 ]; then
                    DANGLING_LINKS_COUNT=$((DANGLING_LINKS_COUNT + 1))
                    if [ "${#DANGLING_LINKS[@]}" -lt "$EXTERNAL_LINKS_MAX" ]; then
                        kvs_link_text "$link"
                        DANGLING_LINKS+=("$(kvs_printable "$rel") -> $(kvs_printable "$KVS_LINK_TEXT")")
                    fi
                elif ! kvs_path_excluded "$rel"; then
                    FOLLOWED_DANGLING_COUNT=$((FOLLOWED_DANGLING_COUNT + 1))
                    if [ "$FOLLOWED_DANGLING_COUNT" -le 10 ]; then
                        kvs_link_text "$link"
                        FOLLOWED_DANGLING+=("  $(kvs_printable "$rel") -> $(kvs_printable "$KVS_LINK_TEXT")")
                    fi
                fi
                continue
            fi
            # It does, to what readlink cannot tell: one to check, and the
            # search is not complete, since it cannot go on from there.
            if ! kvs_resolve "$link"; then
                EXTERNAL_LINKS_COMPLETE="no"
                kvs_link_text "$link"
                found_rel+=("$rel")
                found_text+=("$KVS_LINK_TEXT")
                found_kind+=("unknown")
                found_target+=("$link")
                found_level+=("$i")
                if [ "$i" -eq 0 ]; then
                    found_origin+=("$((${#found_rel[@]} - 1))")
                else
                    found_origin+=("${origin[$i]}")
                fi
                continue
            fi
            target=$KVS_RESOLVED
            # A link within the site, or within the directory searched,
            # brings nothing new, unless it leads into a part this search
            # left out: rsync copies an absolute one as what it points to.
            found=no
            case "$target/" in
                "$site"/*) found=yes ;;
            esac
            if [ "$i" -gt 0 ]; then
                case "$target/" in
                    "${roots[$i]}"/*) found=yes ;;
                esac
            fi
            if [ "$found" = yes ]; then
                [ -d "$target" ] || continue
                kvs_links_searched "$target" "$rel" && continue
                roots+=("$target")
                shown+=("$rel")
                origin+=("${origin[$i]}")
                continue
            fi
            if [ -d "$target" ]; then
                kind="directory"
            elif [ -f "$target" ]; then
                kind="file"
            else
                kind="special"
            fi
            j=${#found_rel[@]}
            kvs_link_text "$link"
            found_rel+=("$rel")
            found_text+=("$KVS_LINK_TEXT")
            found_kind+=("$kind")
            found_target+=("$target")
            found_level+=("$i")
            if [ "$i" -eq 0 ]; then
                found_origin+=("$j")
            else
                found_origin+=("${origin[$i]}")
            fi
            [ "$kind" = directory ] || continue
            if kvs_system_dir "$target" "$site"; then
                EXTERNAL_LINKS_COMPLETE="no"
                continue
            fi
            kvs_links_searched "$target" "$rel" && continue
            roots+=("$target")
            shown+=("$rel")
            origin+=("${found_origin[$j]}")
        done < "$LINKS_FILE"
        i=$((i + 1))
    done
    rm -f -- "$LINKS_FILE"
    LINKS_FILE=""

    j=0
    while [ "$j" -lt "${#found_rel[@]}" ]; do
        state="review"
        if [ "${found_kind[$j]}" = special ]; then
            state="refused"
        elif [ "${found_level[$j]}" -eq 0 ] && [ "${found_kind[$j]}" = directory ] &&
            kvs_allowed_layout "${found_rel[$j]}" "${found_target[$j]}" "$site" ${owners[@]+"${owners[@]}"}; then
            state="allowed"
            k=0
            while [ "$k" -lt "${#found_rel[@]}" ]; do
                if [ "$k" -ne "$j" ] && [ "${found_origin[$k]}" -eq "$j" ]; then
                    state="review"
                    break
                fi
                k=$((k + 1))
            done
        fi
        found_state+=("$state")
        line="$state|${found_kind[$j]}|$(kvs_printable "${found_rel[$j]}") -> $(kvs_printable "${found_text[$j]}")"
        kvs_entry_field "${found_rel[$j]}"
        entry="$state|${found_kind[$j]}|$KVS_FIELD"
        kvs_entry_field "${found_target[$j]}"
        EXTERNAL_ENTRIES+=("$entry|$KVS_FIELD")
        EXTERNAL_LINKS_COUNT=$((EXTERNAL_LINKS_COUNT + 1))
        if [ "$state" = allowed ]; then
            lines_allowed+=("$line")
        else
            if [ "$state" = refused ]; then
                lines_refused+=("$line")
            else
                lines_review+=("$line")
            fi
            EXTERNAL_LINKS_REVIEW=$((EXTERNAL_LINKS_REVIEW + 1))
            [ "$state" != refused ] || EXTERNAL_LINKS_SPECIAL=$((EXTERNAL_LINKS_SPECIAL + 1))
            digest_input+=("${found_kind[$j]}|${found_target[$j]}")
        fi
        j=$((j + 1))
    done
    for line in ${lines_refused[@]+"${lines_refused[@]}"} ${lines_review[@]+"${lines_review[@]}"} ${lines_allowed[@]+"${lines_allowed[@]}"}; do
        [ "${#EXTERNAL_LINKS[@]}" -lt "$EXTERNAL_LINKS_MAX" ] || break
        EXTERNAL_LINKS+=("$line")
    done
    if [ "${#digest_input[@]}" -gt 0 ] && command -v sha256sum > /dev/null 2>&1; then
        EXTERNAL_LINKS_DIGEST=$(printf '%s\0' ${digest_input[@]+"${digest_input[@]}"} | LC_ALL=C sort -zu | sha256sum)
        EXTERNAL_LINKS_DIGEST=${EXTERNAL_LINKS_DIGEST%% *}
    fi
    return 0
}

# kvs_allowed_layout <path> <resolved target> <resolved site> [owner uid...]
# The link is the layout of a contents directory on another disk.
kvs_allowed_layout() {
    local rel="$1" target="$2" site="$3" owner uid

    shift 3
    case $rel in
        contents) ;;
        contents/*/* | contents/) return 1 ;;
        contents/*) ;;
        *) return 1 ;;
    esac
    # Shown with "?" in the list: never taken without a question.
    kvs_has_control_char "$rel$target" && return 1
    kvs_system_dir "$target" "$site" && return 1
    owner=$(kvs_owner_uid "$target")
    [ -n "$owner" ] || return 1
    for uid in "$@"; do
        [ "$uid" != "$owner" ] || return 0
    done
    return 1
}

# The lines of the links leading out of the site and of the links to
# nothing, numbered, for detect and links.
kvs_print_external_links() {
    local i=0

    printf 'external_links=%s\n' "$EXTERNAL_LINKS_COUNT"
    printf 'external_links_review=%s\n' "$EXTERNAL_LINKS_REVIEW"
    printf 'external_links_special=%s\n' "$EXTERNAL_LINKS_SPECIAL"
    printf 'external_links_digest=%s\n' "$EXTERNAL_LINKS_DIGEST"
    printf 'external_links_complete=%s\n' "$EXTERNAL_LINKS_COMPLETE"
    while [ "$i" -lt "${#EXTERNAL_LINKS[@]}" ]; do
        printf 'external_link_%s=%s\n' "$((i + 1))" "${EXTERNAL_LINKS[$i]}"
        i=$((i + 1))
    done
    # Every one of them, exact, for the setup to compare the links found
    # again after the copy with the ones it showed (kvs_entry_field).
    i=0
    while [ "$i" -lt "${#EXTERNAL_ENTRIES[@]}" ]; do
        printf 'external_entry_%s=%s\n' "$((i + 1))" "${EXTERNAL_ENTRIES[$i]}"
        i=$((i + 1))
    done
}

# links: the symbolic links of a site directory as the setup copies it,
# whole: those leading out of it and those to nothing. --exclude-pattern
# leaves out what the transfer from the old server leaves out, as the
# exclude_N lines of detect name it, for the search the setup runs again
# once the files are in.
kvs_command_links() {
    local i=0

    kvs_resolve_site_dir || return $?
    EXCLUDE_PATTERNS=(${OPT_EXCLUDE_PATTERNS[@]+"${OPT_EXCLUDE_PATTERNS[@]}"})
    kvs_collect_external_links
    printf 'kvs_export=1\n'
    printf 'site_dir=%s\n' "$SITE_DIR"
    printf 'links=%s\n' "$LINKS_IN_SITE"
    kvs_print_external_links
    printf 'dangling_links=%s\n' "$DANGLING_LINKS_COUNT"
    while [ "$i" -lt "${#DANGLING_LINKS[@]}" ]; do
        printf 'dangling_link_%s=%s\n' "$((i + 1))" "${DANGLING_LINKS[$i]}"
        i=$((i + 1))
    done
    return 0
}

# Before tar follows them: the links leading out of the site that are not
# the layout of a contents directory on another disk stop the archive,
# unless --follow-external-links says they were checked; a link to a
# device, a FIFO or a socket stops it in any case. So does a link to nothing
# inside a directory they lead to, which kvs_refuse_dangling_links does not
# enter: contents on another disk, one of its directories on a third one
# that is not mounted.
kvs_refuse_external_links() {
    local line state kind

    kvs_collect_external_links
    if [ "$FOLLOWED_DANGLING_COUNT" -gt 0 ]; then
        kvs_dangling_error "$FOLLOWED_DANGLING_COUNT" ${FOLLOWED_DANGLING[@]+"${FOLLOWED_DANGLING[@]}"}
        return 1
    fi
    if [ "$EXTERNAL_LINKS_REVIEW" -eq 0 ] && [ "$EXTERNAL_LINKS_COMPLETE" = yes ]; then
        [ "$EXTERNAL_LINKS_COUNT" -eq 0 ] || kvs_say "Following $EXTERNAL_LINKS_COUNT link(s) of a contents directory on another disk"
        return 0
    fi
    # Not one listed, and the search did not finish: it could not run.
    if [ "$EXTERNAL_LINKS_REVIEW" -eq 0 ]; then
        if [ "$OPT_FOLLOW_EXTERNAL_LINKS" = yes ]; then
            kvs_warn "the search for symbolic links leading out of the site could not run (see above); --follow-external-links: tar follows whatever they point to"
            return 0
        fi
        kvs_error "the search for symbolic links leading out of the site could not run (see above), so what tar would follow is not known; pass --follow-external-links to archive it anyway"
        return 1
    fi
    if [ "$EXTERNAL_LINKS_SPECIAL" -gt 0 ]; then
        kvs_error "the site holds $EXTERNAL_LINKS_SPECIAL symbolic link(s) leading out of it to a device, a FIFO or a socket; remove them or leave them behind with --exclude <path>:"
    elif [ "$OPT_FOLLOW_EXTERNAL_LINKS" = yes ]; then
        kvs_warn "following $EXTERNAL_LINKS_REVIEW symbolic link(s) leading out of the site (--follow-external-links): tar archives what they point to, read as $(id -un 2> /dev/null || echo this user):"
    else
        kvs_error "the site holds $EXTERNAL_LINKS_REVIEW symbolic link(s) leading out of it, outside the layout of a contents directory on another disk: tar would archive what they point to, read as $(id -un 2> /dev/null || echo this user). Leave them behind with --exclude <path>, or pass --follow-external-links once you have checked them:"
    fi
    for line in ${EXTERNAL_LINKS[@]+"${EXTERNAL_LINKS[@]}"}; do
        state=${line%%|*}
        line=${line#*|}
        kind=${line%%|*}
        [ "$state" != allowed ] || continue
        [ "$EXTERNAL_LINKS_SPECIAL" -eq 0 ] || [ "$state" = refused ] || continue
        kvs_say "  $kind: ${line#*|}"
    done
    [ "$EXTERNAL_LINKS_REVIEW" -le "$EXTERNAL_LINKS_MAX" ] || kvs_say "  and more ($EXTERNAL_LINKS_REVIEW in all)"
    [ "$EXTERNAL_LINKS_COMPLETE" = yes ] || kvs_say "  The search did not enter a directory holding the site or a system directory: tar may follow more."
    [ "$EXTERNAL_LINKS_SPECIAL" -eq 0 ] || return 1
    [ "$OPT_FOLLOW_EXTERNAL_LINKS" = yes ]
}

# The importer tells how a dump is packed from its name alone. A name given
# with --output settles what was left to choose, so that site.sql.gz is not
# a zstd stream or a native bundle the new server calls corrupt or empty.
kvs_follow_dump_name() {
    if [ "$OPT_DATABASE_FORMAT" = auto ]; then
        case $OPT_OUTPUT in
            *.mariadb.tar.gz | *.mariadb.tar.zst) ;;
            *.gz | *.zst | *.sql) OPT_DATABASE_FORMAT=sql ;;
        esac
    fi
    if [ "$OPT_COMPRESSION_SET" != yes ] && [[ $OPT_OUTPUT == *.gz ]]; then
        OPT_FORCE_GZIP=yes
    fi
}

# What an option or a missing tool decided against the name is only said:
# the dump is good once renamed.
kvs_warn_dump_name() {
    local output="$1" extension
    extension=$(kvs_dump_extension)

    case $output in
        *."$extension") return 0 ;;
        *.mariadb.tar.*) ;;
        *."${extension##*.}") [ "$DB_DUMP_FORMAT" != sql ] || return 0 ;;
    esac
    kvs_warn "the name of $output does not say what the dump is; the import reads it from the name, so rename the file to end in .$extension before importing it"
}

kvs_command_archive() {
    local output_dir stamp
    local output
    local needed
    local dump_name
    local dump_path
    local bytes
    local mb

    if [ "$OPT_DUMP_ONLY" = yes ]; then kvs_follow_dump_name; fi
    kvs_resolve_site_dir || return $?
    kvs_collect yes || return 1
    kvs_require_dump_tool || return $?
    kvs_select_database_format || return 1
    kvs_print_summary

    stamp=$(date +%Y%m%d-%H%M)
    output=$OPT_OUTPUT
    if [ -z "$output" ]; then
        if [ "$OPT_DUMP_ONLY" = "yes" ]; then
            output="$(kvs_output_base)-kvs-export-${stamp}.$(kvs_dump_extension)"
        else
            output="$(kvs_output_base)-kvs-export-${stamp}.tar"
        fi
    fi
    if [ "$output" != "-" ]; then
        if kvs_path_inside_site "$output"; then
            kvs_error "$output is inside the site, where its web server would serve the export; write it elsewhere with --output"
            return 1
        fi
        if [ -L "$output" ] || { [ -e "$output" ] && [ ! -f "$output" ]; }; then
            kvs_error "$output is not a regular output file"
            return 1
        fi
        kvs_say "Output: $output"
        if [ "$OPT_DUMP_ONLY" = yes ]; then kvs_warn_dump_name "$output"; fi
    fi
    if [ "$OPT_DUMP_ONLY" != "yes" ]; then
        kvs_refuse_dangling_links || return 1
        kvs_refuse_external_links || return 1
        kvs_refuse_unanchored_excludes || return 1
    fi
    if ! kvs_confirm "Continue? [Y/n]"; then
        kvs_say "Aborted, nothing was written."
        return 1
    fi
    if [ "$output" != "-" ]; then
        if [ "$OPT_DUMP_ONLY" = "yes" ]; then
            needed=$DB_SIZE_MB
        else
            # The dump is staged next to the archive and copied into it, so
            # both exist at once; its compressed size is below DB_SIZE_MB.
            needed=$((${SITE_REQUIRED_MB:-$SITE_SIZE_MB} + 2 * DB_SIZE_MB))
            case $SITE_SIZE_STATUS in
                exact|upper_bound) ;;
                incomplete) kvs_warn "site measurement incomplete; the free space check uses the source subtotal" ;;
                *) kvs_warn "the site size is unknown, the free space is only checked for the dump" ;;
            esac
        fi
        kvs_check_free_space "$needed" "$output" || return 1
    fi
    if [ "$DB_DUMP_FORMAT" = sql ]; then
        kvs_build_dump_args || return 1
    fi
    kvs_compressor_args

    if [ "$output" != "-" ]; then
        # Use the destination filesystem, not a potentially small TMPDIR.
        kvs_dirname "$output" output_dir
        STAGING_DIR=$(mktemp -d "$output_dir/.kvs-export.XXXXXX" 2> /dev/null) || STAGING_DIR=""
        if [ -z "$STAGING_DIR" ]; then
            kvs_error "cannot create a staging directory next to $output"
            return 1
        fi
    fi
    if [ "$OPT_DUMP_ONLY" = "yes" ]; then
        if [ "$output" = "-" ]; then
            if ! kvs_stream_dump; then
                kvs_error "the dump failed, the output is incomplete"
                return 1
            fi
            return 0
        fi
        kvs_say "Dumping ${DB_NAME} into $output"
        if ! kvs_stream_dump > "$STAGING_DIR/export"; then
            kvs_error "the dump failed"
            return 1
        fi
        kvs_publish_export "$STAGING_DIR/export" "$output" "$output_dir" || return 1
        bytes=$(kvs_file_size "$output") || bytes=0
        mb=$((bytes / 1048576))
        kvs_say "Dump written: $output ($(kvs_human_mb "$mb"))"
        return 0
    fi

    if [ "$output" = "-" ]; then
        STAGING_DIR=$(mktemp -d 2> /dev/null) || STAGING_DIR=""
        if [ -z "$STAGING_DIR" ]; then
            kvs_error "cannot create a temporary directory, set TMPDIR to a writable filesystem"
            return 1
        fi
        kvs_check_free_space "$DB_SIZE_MB" "$STAGING_DIR" || return 1
    fi
    dump_name="database.$(kvs_dump_extension)"
    dump_path="$STAGING_DIR/$dump_name"
    kvs_say "Dumping ${DB_NAME} into $STAGING_DIR"
    if ! kvs_stream_dump > "$dump_path"; then
        kvs_error "the dump failed, the archive was not written"
        return 1
    fi
    bytes=$(kvs_file_size "$dump_path") || bytes=0
    # The site travels as a symlink the tar dereferences, so a contents
    # directory that lives on another disk is archived with the rest.
    ln -s -- "$SITE_DIR" "$STAGING_DIR/$KVS_ARCHIVE_SITE_DIR" || return 1
    kvs_write_manifest "$STAGING_DIR/$KVS_MANIFEST_NAME" "$dump_name" "$bytes" || return 1
    kvs_say "Writing the archive, this takes as long as reading the site files..."
    kvs_archive_excludes
    # Created first: when the redirection below cannot create it, bash never
    # runs tar and reports status 1, which would pass for files changing.
    if ! : > "$STAGING_DIR/tar-stderr"; then
        kvs_error "cannot create a file in $STAGING_DIR, the archive was not written"
        return 1
    fi
    if [ "$output" = "-" ]; then
        LC_ALL=C "$TAR_CMD" -chf - ${TAR_EXCLUDES[@]+"${TAR_EXCLUDES[@]}"} -C "$STAGING_DIR" "$KVS_ARCHIVE_SITE_DIR" "$dump_name" "$KVS_MANIFEST_NAME" < /dev/null 2> "$STAGING_DIR/tar-stderr"
        if ! kvs_archive_tar_ok "$?" "$STAGING_DIR/tar-stderr"; then
            kvs_error "tar failed, the archive on stdout is incomplete"
            return 1
        fi
        return 0
    fi
    LC_ALL=C "$TAR_CMD" -chf "$STAGING_DIR/export" ${TAR_EXCLUDES[@]+"${TAR_EXCLUDES[@]}"} -C "$STAGING_DIR" "$KVS_ARCHIVE_SITE_DIR" "$dump_name" "$KVS_MANIFEST_NAME" < /dev/null 2> "$STAGING_DIR/tar-stderr"
    if ! kvs_archive_tar_ok "$?" "$STAGING_DIR/tar-stderr"; then
        kvs_error "tar failed"
        return 1
    fi
    kvs_publish_export "$STAGING_DIR/export" "$output" "$output_dir" || return 1
    kvs_report_archive "$output"
    return 0
}

#################################################################
# Entry point
#################################################################

# A path for --exclude or --include: relative to the site directory, plain
# (no .., no wildcard, no space or |, which the report and the transfer
# could not carry).
kvs_add_path_option() {
    local option="$1"
    local path="$2"
    local slash=/

    # Normalise the path so the same directory typed in different ways (a
    # leading, trailing or doubled slash, or a "." segment) yields one
    # anchored tar pattern. Stored verbatim, "./a", "a//b" or "a/." was
    # reported excluded yet never matched by tar, so it stayed in the archive.
    # ".." is rejected below, not normalised away. The slash is quoted
    # through a variable: bash 4.2 keeps the backslash of an escaped one in
    # a double quoted replacement.
    while [[ $path == *"$slash$slash"* ]]; do
        path=${path//"$slash$slash"/"$slash"}
    done
    path=${path#"$slash"}
    path=${path%"$slash"}
    while :; do
        case $path in
            ./*) path=${path#./} ;;
            */.) path=${path%/.} ;;
            */./*) path=${path//"$slash.$slash"/"$slash"} ;;
            .) path="" ;;
            *) break ;;
        esac
    done
    if [ -z "$path" ] || [ "$path" = "." ]; then
        kvs_error "$option: the whole site cannot be named"
        return 1
    fi
    local forbidden='[]|*?[[:space:]]'
    if [[ "$path" =~ $forbidden ]] || [[ "$path" == ".." || "$path" == ../* || "$path" == */.. || "$path" == */../* ]]; then
        kvs_error "$option: '$path' must be a plain path relative to the site directory (no .., wildcard, space or |)"
        return 1
    fi
    if [ "$option" = "--exclude" ]; then
        OPT_EXCLUDES+=("$path")
    else
        OPT_INCLUDES+=("$path")
    fi
    return 0
}

kvs_parse_arguments() {
    local first=""
    local second=""
    local count=0

    while [ $# -gt 0 ]; do
        case $1 in
            -o | --output)
                if [ $# -lt 2 ]; then
                    kvs_error "$1 needs a path"
                    return 1
                fi
                OPT_OUTPUT=$2
                shift 2
                ;;
            --output=*)
                OPT_OUTPUT=${1#--output=}
                shift
                ;;
            --json) OPT_JSON=yes; shift ;;
            --compression)
                if [ $# -lt 2 ]; then kvs_error "--compression needs a level 1-19"; return 1; fi
                OPT_COMPRESSION=$2; OPT_COMPRESSION_SET=yes; shift 2
                ;;
            --compression=*) OPT_COMPRESSION=${1#*=}; OPT_COMPRESSION_SET=yes; shift ;;
            --dump-only)
                OPT_DUMP_ONLY="yes"
                shift
                ;;
            --gzip)
                OPT_FORCE_GZIP="yes"
                shift
                ;;
            --database-format)
                if [ $# -lt 2 ]; then
                    kvs_error "$1 needs a value"
                    return 1
                fi
                OPT_DATABASE_FORMAT=$2
                shift 2
                ;;
            --database-format=*) OPT_DATABASE_FORMAT=${1#*=}; shift ;;
            --size-timeout)
                if [ $# -lt 2 ]; then
                    kvs_error "$1 needs a number of seconds"
                    return 1
                fi
                OPT_SIZE_TIMEOUT=$2
                shift 2
                ;;
            --size-timeout=*)
                OPT_SIZE_TIMEOUT=${1#--size-timeout=}
                shift
                ;;
            --no-size)
                OPT_MEASURE_SIZE="no"
                shift
                ;;
            --exclude | --include)
                if [ $# -lt 2 ]; then
                    kvs_error "$1 needs a path relative to the site directory"
                    return 1
                fi
                kvs_add_path_option "$1" "$2" || return 1
                shift 2
                ;;
            --exclude=*)
                kvs_add_path_option --exclude "${1#--exclude=}" || return 1
                shift
                ;;
            --include=*)
                kvs_add_path_option --include "${1#--include=}" || return 1
                shift
                ;;
            -y | --yes)
                OPT_ASSUME_YES="yes"
                shift
                ;;
            --follow-external-links)
                OPT_FOLLOW_EXTERNAL_LINKS="yes"
                shift
                ;;
            --exclude-pattern)
                if [ $# -lt 2 ]; then
                    kvs_error "$1 needs a pattern as an exclude_N line of detect gives it"
                    return 1
                fi
                case "$2/" in
                    */../* | */./* | *//*) ;;
                    /?*)
                        OPT_EXCLUDE_PATTERNS+=("$2")
                        shift 2
                        continue
                        ;;
                esac
                kvs_error "--exclude-pattern takes /PATH or /PATH/* under the site directory, got '$(kvs_printable "$2")'"
                return 1
                ;;
            -h | --help)
                kvs_usage
                exit 0
                ;;
            --)
                shift
                while [ $# -gt 0 ]; do
                    count=$((count + 1))
                    case $count in
                        1) first=$1 ;;
                        2) second=$1 ;;
                        *)
                            kvs_error "unexpected argument: $1"
                            return 1
                            ;;
                    esac
                    shift
                done
                ;;
            -*)
                kvs_error "unknown option: $1"
                kvs_usage >&2
                return 1
                ;;
            *)
                count=$((count + 1))
                case $count in
                    1) first=$1 ;;
                    2) second=$1 ;;
                    *)
                        kvs_error "unexpected argument: $1"
                        return 1
                        ;;
                esac
                shift
                ;;
        esac
    done
    if ! kvs_is_number "$OPT_SIZE_TIMEOUT"; then
        kvs_error "--size-timeout needs a number of seconds, got '$OPT_SIZE_TIMEOUT'"
        return 1
    fi
    case $OPT_COMPRESSION in
        [1-9] | 1[0-9]) ;;
        *) kvs_error "--compression must be an integer from 1 to 19"; return 1 ;;
    esac
    if [ "$OPT_COMPRESSION_SET" = yes ] && [ "$OPT_FORCE_GZIP" = yes ]; then
        kvs_error "--compression selects zstd and cannot be combined with --gzip"
        return 1
    fi
    case $OPT_DATABASE_FORMAT in
        auto | sql | directory) ;;
        *) kvs_error "--database-format must be auto, sql or directory"; return 1 ;;
    esac
    if [ "${#OPT_EXCLUDE_PATTERNS[@]}" -gt 0 ] && [ "$first" != links ]; then
        kvs_error "--exclude-pattern goes with the links command"
        return 1
    fi
    case $first in
        archive | detect | dump | links)
            OPT_COMMAND=$first
            OPT_SITE_DIR=$second
            ;;
        '')
            if [ -n "$second" ]; then
                kvs_error "unexpected argument: $second"
                return 1
            fi
            ;;
        *)
            if [ -n "$second" ]; then
                kvs_error "unexpected argument: $second"
                return 1
            fi
            OPT_SITE_DIR=$first
            ;;
    esac
    if [ "$OPT_JSON" = yes ] && [ "$OPT_COMMAND" != detect ]; then
        kvs_error "--json is only supported with detect"
        return 1
    fi
    # Only an archive run writes a file: the other commands would leave the
    # named one missing, or an older one in place, and still succeed.
    if [ "$OPT_COMMAND" != archive ] && [ -n "$OPT_OUTPUT" ] && [ "$OPT_OUTPUT" != - ]; then
        kvs_error "$OPT_COMMAND writes on stdout and takes no --output file; use --dump-only --output PATH for a dump, or redirect stdout"
        return 1
    fi
    return 0
}

main() {
    kvs_parse_arguments "$@" || return 1
    case $OPT_COMMAND in
        detect) kvs_command_detect ;;
        dump) kvs_command_dump ;;
        links) kvs_command_links ;;
        archive) kvs_command_archive ;;
        *)
            kvs_error "unknown command: $OPT_COMMAND"
            return 1
            ;;
    esac
}

trap kvs_cleanup EXIT
main "$@"; exit $?
