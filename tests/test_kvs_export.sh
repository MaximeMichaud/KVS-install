#!/bin/bash
# kvs-export.sh, the exporter that runs on the old server, against fixtures
# and stub database tools. Nothing here reaches a real database: the stubs
# record how they were called and answer with canned output, which is also
# how the password handling is verified.
# shellcheck disable=SC2016  # Fixture content holds literal dollar signs.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EXPORT_SCRIPT="$REPO_ROOT/kvs-export.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/kvs-export-test.XXXXXX")
TESTS_RUN=0

STUB_BIN="$TMP_ROOT/bin-stub"
MIN_BIN="$TMP_ROOT/bin-minimal"
EXTRA_BIN="$TMP_ROOT/bin-extra"
TAR_BIN="$TMP_ROOT/bin-tar"
STUB_LOG="$TMP_ROOT/stub.log"
export STUB_LOG
# Isolate tool discovery from the workstation's local installations.
export KVS_EXPORT_EXTRA_PATH=
# Keep the staging directory of the archive inside the fixtures.
export TMPDIR="$TMP_ROOT"
export STUB_NATIVE_DATADIR_HEX
STUB_NATIVE_DATADIR_HEX=$(printf '%s' "$TMP_ROOT" | od -An -tx1 | tr -d ' \n')
# The nginx probe looks for a binary and reads /etc/nginx otherwise; the
# tests point it at nothing unless they test it.
export KVS_EXPORT_NGINX_BIN="$TMP_ROOT/no-nginx"
export KVS_EXPORT_NGINX_ROOT="$TMP_ROOT/no-etc-nginx"

# The password as PHP writes it in setup_db.php, and the string it stands
# for: a quote and a backslash are the two characters PHP escapes there.
PHP_PASSWORD_LITERAL="it\\'s\\\\ok"
REAL_PASSWORD="it's\\ok"

cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

fail() {
    echo "not ok - $1" >&2
    exit 1
}

pass() {
    TESTS_RUN=$((TESTS_RUN + 1))
    echo "ok $TESTS_RUN - $1"
}

# Read to EOF even after a match so gzip can finish and verify the trailer.
dump_contains() {
    gzip -dc < "$1" | grep -F -- "$2" > /dev/null
}

# archive_lists <archive> <grep options and pattern>: grep over the whole
# listing of the archive. Piped straight from tar, a grep -q that leaves at
# its first match closes the pipe tar still writes to, and under pipefail
# the status 141 of tar fails a check for a name that is there and passes
# a check for a name that must not be.
archive_lists() {
    local archive="$1" listing

    shift
    listing=$(tar -tf "$archive") || fail "the archive $archive cannot be listed"
    grep "$@" <<< "$listing"
}

#################################################################
# Fixtures
#################################################################

make_setup_db() {
    local file="$1"
    local host="$2"
    local password="$3"

    {
        echo '<?php'
        printf "define('DB_HOST','%s');\n" "$host"
        printf "define('DB_LOGIN','kvs');\n"
        printf "define('DB_PASS','%s');\n" "$password"
        printf "define('DB_DEVICE','oldsite');\n"
    } > "$file"
}

make_site() {
    local dir="$1"
    local url="${2:-https://www.example.com/}"
    local host="${3:-localhost}"
    local password="${4-$PHP_PASSWORD_LITERAL}"

    mkdir -p "$dir/admin/include" "$dir/contents/videos"
    cat > "$dir/admin/include/setup.php" <<EOF
<?php
\$config['project_path']="$dir";
\$config['project_url']="$url";
\$config['ffmpeg_path']="/usr/bin/ffmpeg";
\$config['tables_prefix']="ktvs_";
EOF
    printf '<?php\n/* Developed by Kernel Team. */\n$config['"'"'project_version'"'"'] = "7.0.2";\n' \
        > "$dir/admin/include/version.php"
    make_setup_db "$dir/admin/include/setup_db.php" "$host" "$password"
    echo "video" > "$dir/contents/videos/1.mp4"
}

# The stub client and dump tool: they log their argv and the password they
# were handed, so a test can prove the password travelled in the
# environment and never on the command line.
make_stubs() {
    mkdir -p "$STUB_BIN"
    cat > "$STUB_BIN/mariadb" <<'EOF'
#!/bin/bash
{
    printf 'mariadb argv:%s\n' "$(printf ' [%s]' "$@")"
    printf 'mariadb env: MYSQL_PWD=[%s]\n' "${MYSQL_PWD-}"
    printf 'mariadb env: HOME=[%s] MYSQL_HOME=[%s]\n' "${HOME-}" "${MYSQL_HOME-}"
} >> "${STUB_LOG:-/dev/null}"
if [ "${STUB_DB_FAIL:-no}" = yes ]; then
    echo "ERROR 2002 (HY000): Can't connect to local server through socket '/run/mysqld/mysqld.sock' (2)" >&2
    exit 1
fi
native_root=no
previous=''
for arg in "$@"; do
    if [ "$previous" = -u ] && [ "$arg" = root ]; then native_root=yes; fi
    previous=$arg
done
if [ "$native_root" = yes ]; then
    [[ "$1" = --no-defaults && " $* " == *' --protocol=socket '* && " $* " == *' --skip-password '* ]] || exit 95
    [ -z "${MYSQL_PWD:-}" ] || exit 96
    if [ "${STUB_NATIVE_ROOT_ACCESS:-no}" != yes ]; then
        printf '%s\n' 'ERROR 1045 (28000): Access denied for user root (using password: NO)' >&2
        exit 1
    fi
fi
for arg in "$@"; do
    case "$arg" in
        *"SELECT 'unsupported'"*)
            # Interpret the compatibility predicates against fixture metadata.
            # In particular, an old blanket GENERATED or FOREIGN KEY check
            # must report the positive fixture counts instead of canned zero.
            query=${arg,,}
            query=${query//[$' \t\r\n']/}
            for predicate in \
                "table_type<>'basetable'" \
                "enginenotin('innodb','myisam','aria')" \
                "create_optionslike'%systemversioning%'" \
                'frominformation_schema.triggerswheretrigger_schema=database()' \
                'frominformation_schema.routineswhereroutine_schema=database()' \
                'frominformation_schema.eventswhereevent_schema=database()' \
                "select'datadir',hex(@@datadir)" \
                "select'instance',concat_ws(':',hex(@@hostname),@@port,@@server_id,hex(@@socket),hex(@@datadir),hex(version()))" \
                "c.table_schema=database()andbinaryc.column_namenotregexp'^[a-za-z0-9_]{1,64}$'" \
                "g.table_schema=c.table_schemaandg.table_name=c.table_nameand(g.extralike'%generated%'" \
                "g.extralike'%auto_increment%'andnotexists(" \
                "p.index_name='primary'andp.seq_in_index=1andp.column_name=g.column_name" \
                'k.table_schema=database()andk.referenced_table_nameisnotnull' \
                "binaryk.constraint_namenotregexp'^[a-za-z0-9_]{1,64}$'" \
                "binaryk.column_namenotregexp'^[a-za-z0-9_]{1,64}$'" \
                "binaryk.referenced_column_namenotregexp'^[a-za-z0-9_]{1,64}$'"; do
                [[ "$query" == *"$predicate"* ]] || exit 91
            done
            unsupported=0
            details=''
            add_blocker() {
                [ "$2" -gt 0 ] || return 0
                unsupported=$((unsupported + $2))
                details+="${details:+, }$1=$2"
            }
            add_blocker events "${STUB_NATIVE_EVENTS:-0}"
            if [[ "$query" == *'frominformation_schema.key_column_usagewheretable_schema=database()andreferenced_table_schema<>database()'* ]]; then
                [[ "$query" == *'count(distincttable_name,constraint_name)'* ]] || exit 94
                add_blocker external_foreign_keys "${STUB_NATIVE_EXTERNAL_FKS:-0}"
            elif [[ "$query" == *"constraint_type='foreignkey'"* ]]; then
                add_blocker foreign_keys "$((${STUB_NATIVE_LOCAL_FKS:-0} + ${STUB_NATIVE_EXTERNAL_FKS:-0}))"
            else
                exit 92
            fi
            if [[ "$query" == *"extraregexp'generated|invisible'"* ]]; then
                add_blocker generated_or_invisible_columns "$((${STUB_NATIVE_GENERATED:-0} + ${STUB_NATIVE_INVISIBLE:-0}))"
            elif [[ "$query" == *"frominformation_schema.columnswheretable_schema=database()andextralike'%invisible%'"* ]]; then
                add_blocker invisible_columns "${STUB_NATIVE_INVISIBLE:-0}"
            else
                exit 93
            fi
            add_blocker nonstandard_tables "${STUB_NATIVE_NONSTANDARD:-0}"
            add_blocker routines "${STUB_NATIVE_ROUTINES:-0}"
            add_blocker triggers "${STUB_NATIVE_TRIGGERS:-0}"
            invalid_identifiers=0
            for identifier in "${STUB_NATIVE_GENERATED_TABLE_COLUMN:-value}" \
                "${STUB_NATIVE_SECONDARY_AI_COLUMN:-value}" \
                "${STUB_NATIVE_FK_CONSTRAINT:-fk_fixture}" \
                "${STUB_NATIVE_FK_COLUMN:-parent_id}" \
                "${STUB_NATIVE_FK_REF_COLUMN:-id}"; do
                [[ "$identifier" =~ ^[A-Za-z0-9_]{1,64}$ ]] || invalid_identifiers=$((invalid_identifiers + 1))
            done
            add_blocker unsupported_identifiers "$invalid_identifiers"
            if [ "$native_root" = yes ]; then
                add_blocker triggers "${STUB_NATIVE_ROOT_HIDDEN_TRIGGERS:-0}"
            fi
            printf 'unsupported\t%s\t%s\ncount\t1\ntable\tktvs_options\ndirectory\t%s\nsocket\t2F746D702F666978747572652E736F636B\ndatadir\t%s\n' \
                "${STUB_NATIVE_UNSUPPORTED:-$unsupported}" "$details" "${STUB_NATIVE_DIRECTORY_HEX:-}" "$STUB_NATIVE_DATADIR_HEX"
            instance=fixture
            if [ "$native_root" = yes ]; then instance=${STUB_NATIVE_ROOT_INSTANCE:-fixture}; fi
            printf 'instance\t%s\n' "$instance"
            exit 0
            ;;
        *'INTO OUTFILE'*)
            path=${arg#*INTO OUTFILE \'}
            path=${path%%\'*}
            if [ "${STUB_NATIVE_PARTIAL_PROBE:-no}" = yes ]; then
                if [ "$native_root" = yes ]; then
                    printf '%s\n' 'ERROR 1086 (HY000): File already exists' >&2
                else
                    : > "$path"
                    printf '%s\n' 'ERROR 1 (HY000): No space left on device' >&2
                fi
                exit 1
            fi
            file_access=${STUB_NATIVE_FILE_ACCESS:-yes}
            if [ "$native_root" = yes ]; then file_access=${STUB_NATIVE_ROOT_FILE_ACCESS:-yes}; fi
            if [ "$file_access" != yes ]; then
                printf '%s\n' 'ERROR 1045 (28000): FILE access denied for the fixture account' >&2
                exit 1
            fi
            if [ -n "${STUB_NATIVE_PROBE_ERROR:-}" ]; then
                printf '%s\n' "$STUB_NATIVE_PROBE_ERROR" >&2
                exit 1
            fi
            [ "${STUB_NATIVE_PROBE_INVISIBLE:-no}" != yes ] || exit 0
            printf 'kvs-native-export-probe\n' > "$path"
            exit 0
            ;;
        *information_schema.routines*)
            # The routines of the site's own database and those whose body
            # the account may not read, for the exact query only.
            [ "$arg" = "SELECT COUNT(*), COALESCE(SUM(routine_definition IS NULL), 0) FROM information_schema.routines WHERE routine_schema = DATABASE()" ] || exit 97
            if [ -n "${STUB_ROUTINES_ERROR:-}" ]; then
                printf '%s\n' "$STUB_ROUTINES_ERROR" >&2
                exit 1
            fi
            printf '%s\t%s\n' "${STUB_ROUTINES:-0}" "${STUB_ROUTINES_UNREADABLE:-0}"
            exit 0
            ;;
        'SHOW EVENTS')
            # One row per event, as the batch mode prints them; the error
            # the server gives without the EVENT privilege or with the
            # scheduler DISABLED.
            if [ -n "${STUB_EVENTS_ERROR:-}" ]; then
                printf '%s\n' "$STUB_EVENTS_ERROR" >&2
                exit 1
            fi
            for ((i = 1; i <= ${STUB_EVENTS:-0}; i++)); do
                printf 'oldsite\tevent_%s\tkvs@%%\tSYSTEM\tRECURRING\tNULL\t1\tDAY\t2026-01-01 00:00:00\tNULL\tENABLED\t1\tutf8mb4\tutf8mb4_general_ci\tutf8mb4_general_ci\n' "$i"
            done
            exit 0
            ;;
        *"table_type = 'VIEW'"*)
            # The views, one per line in hex, for the exact listing query.
            [ "$arg" = "SELECT HEX(table_name) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'VIEW' ORDER BY table_name" ] || exit 98
            if [ "${STUB_VIEWS_FAIL:-no}" = yes ]; then
                echo "ERROR 1142 (42000): SELECT command denied to user 'kvs'" >&2
                exit 1
            fi
            LC_ALL=C
            while IFS= read -r view; do
                [ -n "$view" ] || continue
                for ((i = 0; i < ${#view}; i++)); do printf '%02X' "'${view:i:1}"; done
                printf '\n'
            done <<< "${STUB_VIEWS:-}"
            exit 0
            ;;
        *'kvs-export:catalogue:'*)
            table=${arg#*kvs-export:catalogue:}
            table=${table%% *}
            case " ${STUB_CATALOGUE_MISSING:-} " in *" $table "*) echo "ERROR 1146 (42S02): table fixture.$table does not exist" >&2; exit 1 ;; esac
            case " ${STUB_CATALOGUE_DENIED:-} " in *" $table "*) echo "ERROR 1142 (42000): SELECT command denied on $table" >&2; exit 1 ;; esac
            if [ "${STUB_CATALOGUE_RAW_TABLE:-}" = "$table" ]; then
                printf '%b' "${STUB_CATALOGUE_RAW:-}"
                exit 0
            fi
            case $table in
                videos) rows=${STUB_VIDEO_STATUSES-'0 1 1 2 3 4'} ;;
                albums) rows='0 1 1 2 4' ;;
                users) rows='0 1 2 2 3 4' ;;
                categories) echo 3; exit 0 ;;
                tags) echo 4; exit 0 ;;
                models) echo 5; exit 0 ;;
                dvds) echo 2; exit 0 ;;
                comments) echo 7; exit 0 ;;
                *) exit 89 ;;
            esac
            total=0
            for row in $rows; do total=$((total + 1)); done
            printf '%s' "$total"
            rest=$arg
            while [[ $rest =~ SUM\(status_id[[:space:]]*(\>=|=)[[:space:]]*([0-9]+)\) ]]; do
                predicate=${BASH_REMATCH[0]}
                operator=${BASH_REMATCH[1]}
                boundary=${BASH_REMATCH[2]}
                count=0
                for row in $rows; do
                    if { [ "$operator" = = ] && [ "$row" -eq "$boundary" ]; } ||
                        { [ "$operator" = '>=' ] && [ "$row" -ge "$boundary" ]; }; then
                        count=$((count + 1))
                    fi
                done
                printf '\t%s' "$count"
                rest=${rest#*"$predicate"}
            done
            printf '\n'
            exit 0
            ;;
        *admin_servers*)
            if [ -n "${STUB_SERVERS_ERROR:-}" ]; then
                printf '%s\n' "$STUB_SERVERS_ERROR" >&2
                exit 1
            fi
            # The storage server rows, tab separated, as the batch mode prints them.
            printf '%b' "${STUB_SERVERS:-}"
            exit 0
            ;;
    esac
done
if [ -n "${STUB_PROBE_RESULT+x}" ]; then
    printf '%b' "$STUB_PROBE_RESULT"
else
    printf '11.8.2-MariaDB\t127\t45\t%s\t%s' "${STUB_NON_TRANSACTIONAL:-0}" "${STUB_UTF8MB4:-1}"
    case "$*" in
        *"table_type = 'SYSTEM VERSIONED'"*) printf '\t%s' "${STUB_VERSIONED:-0}" ;;
    esac
    printf '\n'
fi
EOF
    cat > "$STUB_BIN/mariadb-dump" <<'EOF'
#!/bin/bash
{
    printf 'mariadb-dump argv:%s\n' "$(printf ' [%s]' "$@")"
    printf 'mariadb-dump env: MYSQL_PWD=[%s]\n' "${MYSQL_PWD-}"
    printf 'mariadb-dump env: HOME=[%s] MYSQL_HOME=[%s]\n' "${HOME-}" "${MYSQL_HOME-}"
} >> "${STUB_LOG:-/dev/null}"
for arg in "$@"; do
    case "$arg" in
        --connect-timeout*)
            # The real tool refuses the client's option (seen on MariaDB 11.8).
            echo "mariadb-dump: unknown variable '${arg#--}'" >&2
            exit 7
            ;;
    esac
    if [ "$arg" = "--help" ]; then
        printf 'Usage: mariadb-dump [OPTIONS] database [tables]\n'
        printf '  --single-transaction\n'
        if [ "${STUB_DUMP_COLUMN_STATISTICS:-no}" = yes ]; then
            printf '  --column-statistics=0\n'
        fi
        if [ "${STUB_DUMP_GTID:-no}" = yes ]; then
            printf '  --set-gtid-purged=name\n'
        fi
        if [ "${STUB_NATIVE_CAPABLE:-no}" = yes ]; then
            printf '  --dir=name\n  --parallel=count\n'
        fi
        exit 0
    fi
done
for arg in "$@"; do
    case $arg in
        --dir=*)
            [ "${STUB_NATIVE_DUMP_FAIL:-no}" != yes ] || exit 42
            directory=${arg#*=}/${STUB_NATIVE_DATABASE_DIRECTORY:-oldsite}
            mkdir -p "$directory"
            printf 'CREATE TABLE `ktvs_options` (`variable` varchar(255) PRIMARY KEY, `value` text);\n' > "$directory/ktvs_options.sql"
            printf 'INITIAL_VERSION\t7.0.2\n' > "$directory/ktvs_options.txt"
            exit 0
            ;;
    esac
done
if [ "${STUB_DB_FAIL:-no}" = yes ]; then
    echo "mariadb-dump: Got error: 2002: Can't connect to local server" >&2
    exit 2
fi
if [ "${STUB_DUMP_FAIL:-no}" = yes ]; then
    printf -- '-- partial dump\n'
    echo 'mariadb-dump: interrupted after partial output' >&2
    exit 42
fi
if [ "${STUB_VIEW_DUMP_FAIL:-no}" = yes ] && [[ " $* " == *' --skip-lock-tables '* ]]; then
    printf -- '-- partial view dump\n'
    echo 'mariadb-dump: interrupted in the view pass' >&2
    exit 43
fi
printf -- '-- MariaDB dump 10.19\n'
printf 'CREATE TABLE `ktvs_options` (`variable` varchar(255) NOT NULL, `value` text NOT NULL, PRIMARY KEY (`variable`));\n'
printf "INSERT INTO \`ktvs_options\` VALUES ('INITIAL_VERSION','7.0.2');\n"
printf -- '-- Dump completed\n'
EOF
    # df answers a full filesystem on demand, and defers to the real one
    # otherwise so the free space check is exercised for real everywhere else.
    cat > "$STUB_BIN/df" <<EOF
#!/bin/bash
if [ "\${STUB_DF_FULL:-no}" = yes ]; then
    echo "Filesystem 1M-blocks Used Available Capacity Mounted on"
    echo "/dev/stub 1000 999 1 100% /"
    exit 0
fi
exec "$(command -v df)" "\$@"
EOF
    # du logs how each entry is measured and answers a fixed size for it;
    # STUB_DU_SLEEP makes every call slow, for the time budget test.
    cat > "$STUB_BIN/du" <<'EOF'
#!/bin/bash
case "$*" in *--files0-from=/dev/null*) exit 0 ;; esac
printf 'du argv:%s\n' "$(printf ' [%s]' "$@")" >> "${STUB_LOG:-/dev/null}"
if [ -n "${STUB_DU_SLEEP:-}" ]; then
    # Die on TERM at once, as the real du does, without leaving a sleep
    # behind that would keep the pipe open.
    sleep "$STUB_DU_SLEEP" &
    sleeper=$!
    printf 'du workers: %s %s\n' "$$" "$sleeper" >> "${STUB_LOG:-/dev/null}"
    trap 'kill "$sleeper" 2> /dev/null; exit 143' TERM
    wait "$sleeper"
fi
[ "${STUB_DU_FAIL:-no}" != yes ] || exit 1
case ${*: -1} in
    --files0-from=*)
        list=${!#}
        while IFS= read -r -d '' path; do
            printf 'du entry: %s\n' "$path" >> "${STUB_LOG:-/dev/null}"
            printf '%s\t%s\0' "${STUB_DU_KB:-1024}" "$path"
        done < "${list#*=}" ;;
    *) printf '%s\t%s\n' "${STUB_DU_KB:-1024}" "${*: -1}" ;;
esac
printf 'du done: %s\n' "${*: -1}" >> "${STUB_LOG:-/dev/null}"
EOF
    # findmnt answers nfs for the path named in STUB_NFS_PATH, ext4 otherwise.
    cat > "$STUB_BIN/findmnt" <<'EOF'
#!/bin/bash
path=""
while [ $# -gt 0 ]; do
    case "$1" in
        -T) path=$2; shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "${STUB_NFS_PATH:-}" ] && [ "$path" = "$STUB_NFS_PATH" ]; then
    echo nfs4
else
    echo ext4
fi
EOF
    chmod +x "$STUB_BIN/mariadb" "$STUB_BIN/mariadb-dump" "$STUB_BIN/df" "$STUB_BIN/du" "$STUB_BIN/findmnt"
}

# A site with what a real webroot accumulates: temporary uploads, compiled
# templates, logs (a 2 MB query log of the debug switch among them) and KVS
# backups, a hidden ACME directory, an old backup and a custom library at
# the root, sources next to the converted videos.
make_site_with_extras() {
    local dir="$1"

    make_site "$dir"
    mkdir -p "$dir/tmp" "$dir/admin/data/tmp" "$dir/admin/smarty/template-c" "$dir/admin/logs" "$dir/admin/data/backup" \
        "$dir/contents/videos_sources/0/1" "$dir/.well-known/acme" "$dir/backup" "$dir/lib"
    echo "part" > "$dir/tmp/upload.part"
    echo "tmp" > "$dir/admin/data/tmp/t"
    echo "compiled" > "$dir/admin/smarty/template-c/x.php"
    echo "log" > "$dir/admin/logs/cron.txt"
    head -c 2097152 /dev/zero > "$dir/admin/logs/debug_sql_post.txt"
    echo "backup" > "$dir/admin/data/backup/b.tar.gz"
    echo "source" > "$dir/contents/videos_sources/0/1/s.mp4"
    echo "token" > "$dir/.well-known/acme/t"
    echo "old" > "$dir/backup/old.sql"
    echo "lib" > "$dir/lib/a.php"
}

# A PATH without zstd and without pigz cannot be built by pruning the real
# one, so it is built from symlinks to the tools the exporter may use.
make_min_bin() {
    local tool path

    mkdir -p "$MIN_BIN"
    for tool in sed find readlink du df date mktemp rm mkdir ln tar wc uname gzip cat xargs nproc sleep awk sort stat id chmod chown ls cp mv sync sha256sum getconf mkfifo tee head cut; do
        path=$(command -v "$tool" 2> /dev/null) || continue
        ln -sf "$path" "$MIN_BIN/$tool"
    done
    [ -x "$MIN_BIN/gzip" ] || fail "the test needs gzip"
}

# zstd and rsync stubs: the compressor choice must not depend on what the
# machine running the tests happens to have installed.
make_extra_bin() {
    mkdir -p "$EXTRA_BIN"
    cat > "$EXTRA_BIN/zstd" <<'EOF'
#!/bin/bash
# The file this compressor writes tells where the dump was staged.
zstd_target=$(readlink "/proc/$$/fd/1" 2> /dev/null || true)
{
    printf 'zstd argv:%s\n' "$(printf ' [%s]' "$@")"
    printf 'zstd stdout: [%s]\n' "$zstd_target"
} >> "${STUB_LOG:-/dev/null}"
exec cat
EOF
    cat > "$EXTRA_BIN/rsync" <<'EOF'
#!/bin/bash
[ "${1:-}" != --version ] || echo "rsync  version 3.0.9  protocol version 30"
exit 0
EOF
    chmod +x "$EXTRA_BIN/zstd" "$EXTRA_BIN/rsync"
}

# A tar that writes the real archive, then reports a chosen exit status and
# message. GNU tar exits 1 with a complete archive when a file changes under
# it, and 2 or more on a genuine failure; this reproduces both without having
# to race a real file change during the test.
make_tar_stub() {
    local real_tar
    real_tar=$(command -v tar) || fail "the test needs tar"
    mkdir -p "$TAR_BIN"
    cat > "$TAR_BIN/tar" <<EOF
#!/bin/bash
"$real_tar" "\$@" || exit
case " \$* " in *" -chf "*) ;; *) exit 0 ;; esac
printf '%s\n' "\${STUB_TAR_MESSAGE:-tar: a file changed as we read it}" >&2
exit "\${STUB_TAR_EXIT:-0}"
EOF
    chmod +x "$TAR_BIN/tar"
}

#################################################################
# Running the exporter
#################################################################

# run_export <PATH> <stdout file> <stderr file> [arguments...]
run_export() {
    local path_value="$1"
    local out="$2"
    local err="$3"
    local status=0

    shift 3
    : > "$STUB_LOG"
    PATH="$path_value" "$BASH" "$EXPORT_SCRIPT" "$@" > "$out" 2> "$err" < /dev/null || status=$?
    return "$status"
}

detect_value() {
    local file="$1"
    local key="$2"
    local line

    while IFS= read -r line; do
        case $line in
            "$key="*)
                printf '%s' "${line#*=}"
                return 0
                ;;
        esac
    done < "$file"
    return 1
}

assert_key() {
    local file="$1"
    local key="$2"
    local expected="$3"
    local got

    got=$(detect_value "$file" "$key") || fail "$key is missing from the detect output"
    [ "$got" = "$expected" ] || fail "$key must be '$expected', got '$got'"
}

argv_lines() {
    grep -- ' argv:' "$STUB_LOG" || true
}

#################################################################
# Tests
#################################################################

test_detect_reports_the_installation_as_key_value_lines() {
    local site="$TMP_ROOT/detect-site"
    local out="$TMP_ROOT/detect.out"
    local err="$TMP_ROOT/detect.err"
    local line

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must succeed on a KVS site"

    while IFS= read -r line; do
        [[ $line =~ ^[a-z_0-9]+= ]] || fail "detect may only print key=value lines, got '$line'"
    done < "$out"

    assert_key "$out" kvs_export 1
    assert_key "$out" site_dir "$site"
    assert_key "$out" kvs_version 7.0.2
    assert_key "$out" project_url "https://www.example.com/"
    assert_key "$out" domain example.com
    assert_key "$out" project_path "$site"
    assert_key "$out" tables_prefix ktvs_
    assert_key "$out" db_host localhost
    assert_key "$out" db_name oldsite
    assert_key "$out" db_user kvs
    assert_key "$out" db_client mariadb
    assert_key "$out" db_dump_tool mariadb-dump
    assert_key "$out" db_ok yes
    assert_key "$out" db_server_version 11.8.2-MariaDB
    assert_key "$out" db_tables 127
    assert_key "$out" db_size_mb 45
    assert_key "$out" compressor gzip
    assert_key "$out" rsync no
    detect_value "$out" db_error > /dev/null && fail "a reachable database must print no db_error"
    [ -n "$(detect_value "$out" hostname)" ] || fail "the hostname must be reported"
    # Four entries three levels down (the three config files and the video),
    # 1 MB each from the stub.
    assert_key "$out" site_total_mb 4
    assert_key "$out" site_size_mb 0
    assert_key "$out" site_size_status exact
    assert_key "$out" site_size_entries 4
    assert_key "$out" site_size_entries_total 4
    [[ "$(detect_value "$out" site_fs_used_mb)" =~ ^[0-9]+$ ]] || fail "the usage of the filesystem holding the site must be reported"
    [[ "$(detect_value "$out" site_size_seconds)" =~ ^[0-9]+$ ]] || fail "the measurement time must be reported"
    grep -q '^du argv: \[-sLk\] \[-0\] \[--files0-from=' "$STUB_LOG" || fail "du must follow links and share its inode table"
    grep -q "^du entry: .*/admin/include/setup_db.php$" "$STUB_LOG" || fail "the list must include files three levels down"
    grep -q "Measuring the site size" "$err" || fail "the size measurement must be announced on stderr"
    grep -q "^Site size: 0 MB (4 entries, " "$err" || fail "the measured size must be reported with the time it took: $(cat "$err")"
    grep -q "The filesystem holding the site uses" "$err" || fail "the filesystem usage must be shown before the walk: $(cat "$err")"
    pass "detect reports the installation as key=value lines"
}

# nginx_config_lines <detect output> <file>: the web server configuration
# the report carries, written back as text.
nginx_config_lines() {
    sed -n 's/^nginx_config_[0-9][0-9]*=//p' "$1" > "$2"
}

test_detect_reports_the_encoding_and_the_web_server_configuration() {
    local site="$TMP_ROOT/nginx-site"
    local out="$TMP_ROOT/nginx.out"
    local err="$TMP_ROOT/nginx.err"
    local bin="$TMP_ROOT/bin-nginx"
    local root="$TMP_ROOT/etc-nginx"
    local text="$TMP_ROOT/nginx.text"

    make_site "$site"
    # A plain functions_base.php: the site is not encoded.
    printf '<?php\nfunction sql() {}\n' > "$site/admin/include/functions_base.php"
    mkdir -p "$bin" "$root/conf.d" "$root/sites-available" "$root/sites-enabled"
    # The stub nginx prints its configuration as nginx -T does, every file
    # behind a header line, or fails like a binary whose test fails.
    cat > "$bin/nginx" <<EOF
#!/bin/bash
[ "\${1:-}" = -T ] || exit 1
[ "\${STUB_NGINX_FAIL:-no}" = yes ] && exit 1
printf '# configuration file /etc/nginx/nginx.conf:\\nhttp {\\n    include /etc/nginx/conf.d/*.conf;\\n}\\n'
printf '# configuration file /etc/nginx/conf.d/site.conf:\\nserver {\\n    root $site;\\n    rewrite ^/videos/\$ /videos.php last;\\n}\\n'
EOF
    chmod +x "$bin/nginx"

    KVS_EXPORT_NGINX_BIN="$bin/nginx" run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must succeed with an nginx: $(cat "$err")"
    assert_key "$out" ioncube no
    assert_key "$out" nginx_config_source "nginx -T"
    assert_key "$out" nginx_config_lines 9
    assert_key "$out" nginx_site_files /etc/nginx/conf.d/site.conf
    nginx_config_lines "$out" "$text"
    [ "$(wc -l < "$text")" -eq 9 ] || fail "the configuration travels line by line, got $(wc -l < "$text") lines"
    grep -q "^    root $site;$" "$text" || fail "the vhost must be in the configuration carried: $(cat "$text")"
    grep -q '^    rewrite ^/videos/$ /videos.php last;$' "$text" || fail "the rewrite rules travel untouched"
    # The configuration comes last so the head of the report stays readable.
    [ "$(grep -n '^nginx_config_1=' "$out" | cut -d: -f1)" -gt "$(grep -n '^entry_1=' "$out" | cut -d: -f1)" ] ||
        fail "the configuration lines must follow the entries"

    # An encoded site, and an nginx that cannot print its configuration:
    # the files under the configuration directory are read instead, the
    # ones in conf.d and the links in sites-enabled among them.
    printf "<?php //004fb\nif(!extension_loaded('ionCube Loader')){die();}\n" > "$site/admin/include/functions_base.php"
    printf 'user www-data;\ninclude /etc/nginx/sites-enabled/*;\n' > "$root/nginx.conf"
    printf 'server {\n    root %s;\n}\n' "$site" > "$root/sites-available/site"
    ln -s "$root/sites-available/site" "$root/sites-enabled/site"
    printf 'gzip on;\n' > "$root/conf.d/gzip.conf"
    STUB_NGINX_FAIL=yes KVS_EXPORT_NGINX_BIN="$bin/nginx" KVS_EXPORT_NGINX_ROOT="$root" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must succeed when nginx cannot print its configuration: $(cat "$err")"
    assert_key "$out" ioncube yes
    assert_key "$out" nginx_config_source files
    assert_key "$out" nginx_site_files "$root/sites-enabled/site"
    nginx_config_lines "$out" "$text"
    grep -q "^# configuration file $root/conf.d/gzip.conf:$" "$text" || fail "the conf.d files must travel"
    grep -q "^# configuration file $root/nginx.conf:$" "$text" || fail "nginx.conf must travel"
    grep -q "^# configuration file $root/sites-enabled/site:$" "$text" || fail "the enabled sites must travel through their links"
    grep -q "^# configuration file $root/sites-available/site:$" "$text" && fail "an available site that is not enabled stays behind"
    [ "$(grep -c "^# configuration file " "$text")" -eq 3 ] || fail "three files, got $(grep -c '^# configuration file ' "$text")"

    # No nginx at all: reported as none, detect goes on.
    KVS_EXPORT_NGINX_BIN="$TMP_ROOT/no-nginx" KVS_EXPORT_NGINX_ROOT="$TMP_ROOT/no-such-dir" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must succeed without nginx"
    assert_key "$out" nginx_config_source none
    assert_key "$out" nginx_config_lines 0
    assert_key "$out" nginx_site_files ""
    grep -q '^nginx_config_1=' "$out" && fail "no configuration lines without a configuration"
    pass "detect reports the encoding and the web server configuration"
}

test_tools_outside_the_secure_path_are_reported() {
    local site="$TMP_ROOT/tool-site" out="$TMP_ROOT/tools.out" err="$TMP_ROOT/tools.err"
    local bin="$TMP_ROOT/local-tools"
    make_site "$site"
    mkdir -p "$bin"
    ln -s "$STUB_BIN/mariadb" "$bin/mysql"
    ln -s "$STUB_BIN/mariadb-dump" "$bin/mysqldump"
    KVS_EXPORT_EXTRA_PATH="$bin:$EXTRA_BIN" run_export "$MIN_BIN" "$out" "$err" --no-size detect "$site" ||
        fail "detect with tools in local directories failed"
    assert_key "$out" db_ok yes
    assert_key "$out" db_client mysql
    assert_key "$out" db_dump_tool mysqldump
    assert_key "$out" compressor zstd
    assert_key "$out" rsync yes
    assert_key "$out" rsync_path "$EXTRA_BIN/rsync"
    run_export "$MIN_BIN" "$out" "$err" --no-size detect "$site" || fail "detect without clients failed"
    [[ $(detect_value "$out" db_error) == *"$MIN_BIN"* ]] || fail "missing-client error must identify the search path"
    # Record the search path that detect actually gives rsync --version.
    cat > "$bin/rsync" <<'EOF'
#!/bin/sh
printf '%s\n' "$PATH" >> "$STUB_LOG"
echo 'rsync version 3.2.7'
EOF
    chmod +x "$bin/rsync"
    (
        unset KVS_EXPORT_EXTRA_PATH
        run_export "$bin:$MIN_BIN" "$out" "$err" --no-size detect "$site"
    ) || fail "detect with the default local directories failed"
    assert_key "$out" rsync_path "$bin/rsync"
    grep -Fxq "$bin:$MIN_BIN:/usr/local/sbin:/usr/local/bin:/usr/local/mysql/bin" "$STUB_LOG" ||
        fail "default local tool directories are missing"
    local multiline="$TMP_ROOT/"$'first\rmiddle\nlast'
    mkdir "$multiline"
    ln -s "$bin/rsync" "$multiline/rsync"
    run_export "$multiline:$MIN_BIN" "$out" "$err" --no-size detect "$site"
    if detect_value "$out" rsync_path >/dev/null; then fail "a multiline path escaped into the report"; fi
    assert_key "$out" db_error "no mariadb or mysql client in PATH=$TMP_ROOT/first\rmiddle\nlast:$MIN_BIN"
    if grep -q '^last:' "$out" || grep -q $'\r' "$out"; then fail "a diagnostic split the report"; fi
    (
        source /dev/stdin < <(sed '/^trap kvs_cleanup EXIT/,$d' "$EXPORT_SCRIPT")
        SITE_DIR=$multiline DB_CLIENT=mysql DB_NAME="" kvs_probe_database
        [ "$DB_ERROR" = "no DB_DEVICE in $TMP_ROOT/first\rmiddle\nlast/admin/include/setup_db.php" ] ||
            fail "the missing database name diagnostic split the site path"
        kvs_directory_refuse "cannot read $multiline"
        [ "$DB_DIRECTORY_REASON" = "cannot read $TMP_ROOT/first\rmiddle\nlast" ] ||
            fail "the native format diagnostic split the path"
    )
    pass "tools outside the secure path are reported"
}

test_flat_directories_are_measured_in_batches() {
    local site="$TMP_ROOT/flat site" out="$TMP_ROOT/flat.out" err="$TMP_ROOT/flat.err"
    local bin="$TMP_ROOT/real-du" calls i jobs
    make_site "$site"
    mkdir -p "$site/tmp/inner" "$bin"
    for ((i = 0; i < 260; i++)); do
        : > "$site/tmp/file $i"
        : > "$site/tmp/inner/file $i"
    done
    (
        source /dev/stdin < <(sed '/^trap kvs_cleanup EXIT/,$d' "$EXPORT_SCRIPT")
        [ "$(KVS_EXPORT_SIZE_JOBS=08 kvs_measure_jobs)" = 8 ]
    ) || fail "a zero-padded job count must be decimal"
    for jobs in 1 08; do
        KVS_EXPORT_SIZE_JOBS=$jobs run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
            fail "flat site detection failed: $(cat "$err")"
        assert_key "$out" site_size_entries 524
        assert_key "$out" site_total_mb 524
        calls=$(grep -c '^du argv:' "$STUB_LOG")
        [ "$calls" = 1 ] || fail "measuring 524 entries took $calls du walks"
    done
    # Aliases span shallow names and deep directory operands. Only the
    # directory entries multiply, including when du cannot read a list.
    mkdir -p "$site/backup/dir/a" "$site/backup/dir/b"
    head -c 4194304 /dev/zero > "$site/backup/original"
    ln "$site/backup/original" "$site/backup/dir/a/hard"
    ln "$site/backup/original" "$site/backup/dir/b/hard"
    ln -s original "$site/backup/soft"
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$*" in *--files0-from=*) [ "$OLD_DU" = no ] || exit 1 ;; esac
exec "$REAL_DU" "$@"
EOF
    chmod +x "$bin/du"
    for jobs in yes no; do
        OLD_DU=$jobs REAL_DU="$MIN_BIN/du" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site" ||
            fail "detect with real du failed"
        assert_key "$out" site_size_status exact
        assert_key "$out" site_size_entries 528
        assert_key "$out" site_size_entries_total 528
        assert_key "$out" site_size_mb 4
        if [ "$jobs" = no ]; then
            [ "$(entry_value "$out" backup)" = "4|extra|copied" ] || fail "backup must count the shared inode once"
        fi
    done
    pass "flat sites use one du walk and count names independently of blocks"
}

test_the_size_matches_the_selected_transport() (
    local site="$TMP_ROOT/transport-site" bin="$TMP_ROOT/transport-tools" out="$TMP_ROOT/transport.out"
    local err="$TMP_ROOT/transport.err" dest="$TMP_ROOT/transport-dest" tool fixture_free_mb=64 bytes blocks dirs i
    mkdir -p "$bin" "$dest"
    make_site "$site"
    mkdir -p "$site/tmp" "$site/contents/videos/nested/skip"
    head -c 4194304 /dev/zero > "$site/tmp/excluded"
    ln "$site/tmp/excluded" "$site/contents/videos/kept"
    ln "$site/tmp/excluded" "$site/contents/videos/nested/also-kept"
    head -c 4194304 /dev/zero > "$site/contents/videos/nested/skip/private"
    head -c 4194304 /dev/zero > "$TMP_ROOT/link-target"
    ln -s "$TMP_ROOT/link-target" "$site/first"
    ln -s "$TMP_ROOT/link-target" "$site/contents/videos/nested/second"
    ln -s first "$site/relative"

    mkdir -p "$site/contents/.rsync-partial" "$site/contents/dirs/"{1..260} "$site/contents/tiny"
    head -c 4194304 /dev/zero > "$site/contents/.rsync-partial/interrupted"
    for ((i = 0; i < 4096; i++)); do printf x > "$site/contents/tiny/$i"; done

    # Use the same selected names for the report and the actual receiver.
    # All comparisons are independent of which name is visited first.
    # shellcheck source=/dev/null
    source "$REPO_ROOT/docker/lib/import.sh"
    eval "$(sed -n '/^import_remote_free_space_check() {/,/^}/p' "$REPO_ROOT/docker/setup.sh")"
    # shellcheck disable=SC2034  # Read by the extracted preflight.
    RED="" NC=""
    # shellcheck disable=SC2329  # Called by the extracted import preflight.
    df() { printf 'Filesystem Blocks Used Available Use%% Mounted\nfixture %d 0 %d 0%% /\n' "$fixture_free_mb" "$fixture_free_mb"; }
    for tool in tar rsync; do
        if [ "$tool" = rsync ]; then
            local real_rsync
            real_rsync=$(command -v rsync) || continue
            # The old source can send files but cannot set receiver ownership.
            cat > "$bin/rsync" <<'EOF'
#!/bin/sh
for arg do
    case "$arg" in --chown=*) exit 1 ;; esac
done
exec "$REAL_RSYNC" "$@"
EOF
            chmod +x "$bin/rsync"
            export REAL_RSYNC="$real_rsync"
            # rsync's remote shell gets the host followed by the sender command.
            cat > "$TMP_ROOT/local-rsh" <<'EOF'
#!/bin/sh
shift
PATH="$SOURCE_BIN:$PATH" exec "$@"
EOF
            chmod +x "$TMP_ROOT/local-rsh"
            # shellcheck disable=SC2329  # Called by import_remote_files.
            import_ssh_rsh() { echo local-rsh; }
            SOURCE_BIN="$bin" PATH="$TMP_ROOT:$PATH" IMPORT_SSH_TARGET=source.example IMPORT_TRANSFER_RETRIES=0 \
                import_remote_files "$site" "$dest" yes '/tmp/*' '/contents/videos/nested/skip' >/dev/null
            [ ! -e "$dest/contents/.rsync-partial" ] || fail "rsync copied its partial directory"
        else
            tar --version 2>/dev/null | grep 'GNU tar' >/dev/null || continue
            # Exercise the importer's tar command, including its wildcard flags.
            # shellcheck disable=SC2329  # Called by import_remote_files.
            import_ssh() { sh -s; }
            # shellcheck disable=SC2034  # Read by the sourced import library.
            IMPORT_REMOTE_PREFIX=(env)
            IMPORT_SSH_TARGET=source.example import_remote_files "$site" "$dest" no '/tmp/*' '/contents/videos/nested/skip' >/dev/null
        fi
        run_export "$bin:$MIN_BIN" "$out" "$err" --exclude contents/videos/nested/skip detect "$site" || fail "$tool detection"
        read -r bytes blocks <<< "$(find "$dest" -type f -exec stat -c '%d:%i %s' {} + |
            awk '!seen[$1]++ { n += $2; b += int(($2 + 4095) / 4096) } END { printf "%.0f %.0f", n, b }')"
        dirs=$(find "$dest" -type d -printf . | wc -c)
        assert_key "$out" site_size_status exact
        assert_key "$out" site_size_mb "$((bytes / 1048576))"
        assert_key "$out" site_required_mb "$(((blocks + dirs + 255) / 256))"
        fixture_free_mb=$((bytes / 1048576))
        fixture_free_mb=$((fixture_free_mb + fixture_free_mb / 10))
        import_remote_free_space_check "$out" "$dest" >/dev/null && fail "$tool rounded the preflight down"
        fixture_free_mb=6
        import_remote_free_space_check "$out" "$dest" >/dev/null && fail "$tool accepted too little space"
        fixture_free_mb=64
        import_remote_free_space_check "$out" "$dest" >/dev/null || fail "$tool rejected sufficient space"
        rm -rf "$dest"
        mkdir "$dest"
    done

    rm -rf "$site/contents/tiny" "$site/contents/dirs" "$site/contents/.rsync-partial"

    # The old du supplies only a source total. A complete filtered listing
    # still permits an exact decision for an excluded-only file.
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$*" in *--files0-from=*) exit 1 ;; esac
exec "$REAL_DU" "$@"
EOF
    chmod +x "$bin/du"
    REAL_DU="$MIN_BIN/du" run_export "$bin:$MIN_BIN" "$out" "$err" --exclude contents --exclude first --exclude relative detect "$site"
    assert_key "$out" site_size_status exact
    assert_key "$out" site_size_mb 0
    fixture_free_mb=2
    import_remote_free_space_check "$out" "$dest" >/dev/null || fail "excluded bytes blocked the old-du import"
    # A host with no filtered listing facility retains the successful
    # root bound. Its allocation may be shared or excluded at transfer.
    printf '#!/bin/sh\nexit 1\n' > "$bin/tar"
    chmod +x "$bin/tar"
    rm -f "$bin/rsync"
    REAL_DU="$MIN_BIN/du" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site"
    assert_key "$out" site_size_status upper_bound
    [ "$(detect_value "$out" site_size_mb)" -ge 28 ] || fail "an unavailable listing lost the root bound"
    rm -f "$bin/tar"
    rm -f "$bin/du"

    # Force just the root pass. A followed single-link file is charged for
    # every name; excluded data may inflate the upper bound.
    cat > "$bin/find" <<'EOF'
#!/bin/sh
case " $* " in *' -mindepth 3 -maxdepth 3 '*) exit 1 ;; esac
exec "$REAL_FIND" "$@"
EOF
    chmod +x "$bin/find"
    REAL_FIND="$MIN_BIN/find" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site" || fail "root fallback"
    assert_key "$out" site_size_status upper_bound
    [ "$(detect_value "$out" site_size_mb)" -ge 28 ] || fail "the unfiltered bound lost aliases"
    fixture_free_mb=6
    import_remote_free_space_check "$out" "$dest" >/dev/null && fail "preflight ignored the upper bound"
    fixture_free_mb=64
    import_remote_free_space_check "$out" "$dest" >/dev/null || fail "preflight rejected a fitting bound"

    # Force the old du path, including its mixed -b/-k truncation. Sparse
    # bytes and allocated blocks must each be able to set the larger bound.
    local busybox
    busybox=$(command -v busybox || true)
    [ -x "$busybox" ] || busybox=/usr/lib/initcpio/busybox
    if [ -x "$busybox" ]; then
        ln -s "$busybox" "$bin/du"
    else
        cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$1" in
    -sLlbk) "$REAL_DU" -sLlb "$2" | awk '{print int($1 / 1024) "\t" $2}' ;;
    *) exec "$REAL_DU" "$@" ;;
esac
EOF
        chmod +x "$bin/du"
    fi
    local small="$TMP_ROOT/bound-site"
    make_site "$small"
    truncate -s 1048577 "$small/sparse"
    REAL_DU="$MIN_BIN/du" REAL_FIND="$MIN_BIN/find" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$small"
    assert_key "$out" site_size_status upper_bound
    assert_key "$out" site_required_mb 2
    fixture_free_mb=1
    import_remote_free_space_check "$out" "$dest" >/dev/null && fail "preflight rounded the apparent bound down"
    # 8 KiB under 1 MiB of sparse data: the blocks of the other names
    # carry the copy over 1 MiB.
    truncate -s 1040384 "$small/sparse"
    REAL_DU="$MIN_BIN/du" REAL_FIND="$MIN_BIN/find" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$small"
    assert_key "$out" site_size_status upper_bound
    assert_key "$out" site_required_mb 2
    rm "$small/sparse"
    # The root totals hide what the copy rounds up: 4096 one-byte files
    # occupy 16 MiB at the destination, as sparse files (nothing allocated
    # at the source) and as written ones. The bound covers the blocks of a
    # fresh copy and stays within 1 MiB of them, for both.
    local kind required model
    for kind in sparse written; do
        if [ "$kind" = sparse ]; then
            (cd "$small/contents" && truncate -s 1 {0..4095})
        else
            for ((i = 0; i < 4096; i++)); do printf x > "$small/contents/$i"; done
        fi
        REAL_DU="$MIN_BIN/du" REAL_FIND="$MIN_BIN/find" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$small"
        assert_key "$out" site_size_status upper_bound
        model=$(find "$small" -type d -printf 'd\n' -o -type f -printf '%s\n' |
            awk '$1 == "d" { b++; next } { b += int(($1 + 4095) / 4096) } END { print int((b + 255) / 256) }')
        [ "$model" = 17 ] || fail "the fixture must need 17 MiB, got $model"
        required=$(detect_value "$out" site_required_mb)
        [ "$required" -ge "$model" ] && [ "$required" -le $((model + 1)) ] ||
            fail "the root bound of $kind one-byte files is $required MiB for a copy of $model MiB"
        [ "$(detect_value "$out" site_size_mb)" -le "$required" ] || fail "the $kind bound fell below the transfer size"
        fixture_free_mb=2
        if import_remote_free_space_check "$out" "$dest" >/dev/null; then fail "4096 $kind files fit in 2 MiB under the root bound"; fi
        fixture_free_mb=64
        import_remote_free_space_check "$out" "$dest" >/dev/null || fail "the $kind root bound refused 64 MiB"
        rm -f "$small/contents/"{0..4095}
    done
    for ((i = 0; i < 4096; i++)); do printf x > "$small/contents/$i"; done
    # Allocation above the rounded apparent bytes stays the bound.
    mv "$bin/du" "$bin/du.saved"
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$1" in
    -aLlk) "$REAL_DU" "$@" | sed '$s/^[0-9]*/40960/' ;;
    -sLlb) exec "$REAL_DU" "$@" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$bin/du"
    REAL_DU="$MIN_BIN/du" REAL_FIND="$MIN_BIN/find" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$small"
    assert_key "$out" site_size_status upper_bound
    assert_key "$out" site_size_mb 40
    assert_key "$out" site_required_mb 40
    rm -f "$bin/du"
    mv "$bin/du.saved" "$bin/du"
    rm -f "$bin/find"
    REAL_DU="$MIN_BIN/du" run_export "$bin:$MIN_BIN" "$out" "$err" detect "$small"
    assert_key "$out" site_size_status exact
    assert_key "$out" site_size_mb 0
    assert_key "$out" site_required_mb 17
    fixture_free_mb=2
    if import_remote_free_space_check "$out" "$dest" >/dev/null; then fail "4096 tiny files fit in 2 MiB"; fi
)

assert_walk_workers_stopped() {
    local du_pid sleeper pid state line
    grep -q 'du workers:' "$STUB_LOG" || fail "the walk must start a worker"
    while read -r _ _ du_pid sleeper; do
        for pid in "$du_pid" "$sleeper"; do
            [ -r "/proc/$pid/stat" ] || continue
            line=$(< "/proc/$pid/stat") || continue
            state=${line##*) }
            [[ "$state" == Z* ]] || fail "walk process $pid survived the timeout"
        done
    done < <(grep '^du workers:' "$STUB_LOG")
    grep -Eq '(pkill|pgrep): (command )?not found' "$1" && fail "cleanup must work without procps"
    return 0
}

test_the_legacy_size_subtotal_survives_a_read_error() {
    local site="$TMP_ROOT/subtotal-site" bin="$TMP_ROOT/subtotal-bin" out="$TMP_ROOT/subtotal.out" err="$TMP_ROOT/subtotal.err"
    make_site "$site"
    mkdir "$bin"
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$*" in
    *--files0-from=/dev/null*) [ "${FORMAT:-root}" = list ]; exit $? ;;
    *--files0-from=*) [ "$PARTIAL" = no ] || printf '4112\t%s\0' "$SITE/contents" ;;
    *) [ "$PARTIAL" = no ] || printf '4112\t%s\n' "$2" ;;
esac
exit 7
EOF
    chmod +x "$bin/du"
    PARTIAL=yes run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site"
    assert_key "$out" site_size_status incomplete
    assert_key "$out" site_size_mb 4
    assert_key "$out" site_size_entries 1
    PARTIAL=no run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site"
    assert_key "$out" site_size_status failed
    assert_key "$out" site_size_entries 0
    (
        source /dev/stdin < <(sed '/^trap kvs_cleanup EXIT/,$d' "$EXPORT_SCRIPT")
        local status format size
        for format in root list; do
            status=0
            SITE="$site" PATH="$bin:$MIN_BIN" PARTIAL=yes FORMAT=$format kvs_measure_worker "$site" "$bin" 1 tar > "$out" || status=$?
            [ "$status" = 7 ] || fail "$format walk returned $status for du status 7"
            tr '\0' '\n' < "$out" | grep "^4112$(printf '\t')" >/dev/null || fail "$format walk lost the subtotal"
        done
        # A du killed during the root pass has listed names, not the root:
        # the size of the last one is no subtotal.
        cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$1" in -a*) printf '4\t%s/contents/a\n8\t%s/contents/b\n' "$2" "$2" ;; esac
kill -KILL $$
EOF
        status=0
        PATH="$bin:$MIN_BIN" kvs_root_size_kb "$site" > "$out" || status=$?
        [ "$status" = 137 ] || fail "a killed du returned $status"
        [ ! -s "$out" ] || fail "a killed du left a subtotal: $(cat "$out")"
        status=0
        PATH="$bin:$MIN_BIN" kvs_measure_worker "$site" "" 1 tar > "$out" || status=$?
        [ "$status" = 137 ] || fail "the walk returned $status for a killed du"
        [ "$(tr '\0' '\n' < "$out")" = "names 1" ] || fail "the walk sent a record for a killed du: $(tr '\0' '\n' < "$out")"
        # The total is the line of the root, whatever its path holds.
        local odd="$TMP_ROOT/subtotal-odd"$'\n'"77777"$'\t'"z"
        mkdir -p "$odd"
        printf x > "$odd/f"
        size=$(PATH="$MIN_BIN" kvs_root_size_kb "$odd") || fail "the root with a line break was not measured"
        [ "${size%%$'\t'*}" -lt 1024 ] || fail "a line of the root path was read as the total: ${size%%$'\t'*}"
        cat > "$bin/du" <<'EOF'
#!/bin/sh
printf '9\t%s\nanother name\n' "${2%%
*}"
EOF
        status=0
        size=$(PATH="$bin:$MIN_BIN" kvs_root_size_kb "$odd") || status=$?
        [ "$status" = 1 ] && [ -z "$size" ] || fail "a line that only starts like the root was read as the total: $status $size"
    )
    rm -f "$bin/du"
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$1" in -a*) printf '4\t%s/contents/a\n8\t%s/contents/b\n' "$2" "$2" ;; esac
kill -KILL $$
EOF
    chmod +x "$bin/du"
    run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site"
    assert_key "$out" site_size_status failed
    assert_key "$out" site_size_entries 0
    grep -q "could not measure the size" "$err" || fail "a killed du must be reported as no measurement: $(cat "$err")"
    pass "both du formats report the subtotal and preserve the original error status"
}

test_the_size_walk_stops_at_its_time_budget() {
    local site="$TMP_ROOT/budget-site"
    local out="$TMP_ROOT/budget.out"
    local err="$TMP_ROOT/budget.err"
    local started bin="$TMP_ROOT/measure-bin" mode

    make_site "$site"
    started=$SECONDS
    STUB_DU_SLEEP=20 run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --size-timeout 1 detect "$site" ||
        fail "a walk cut short is not a failure: $(cat "$err")"
    [ $((SECONDS - started)) -lt 10 ] || fail "the walk must be killed at the budget, the run took $((SECONDS - started)) s"
    # A deadline before the first size record is an incomplete measurement.
    assert_key "$out" site_size_status incomplete
    assert_key "$out" site_size_mb 0
    assert_key "$out" site_size_entries 0
    assert_key "$out" site_size_entries_total 4
    assert_key "$out" db_ok yes
    grep -q "cut short after" "$err" || fail "the report must say the measurement was cut short: $(cat "$err")"
    grep -q "^du argv:" "$STUB_LOG" || fail "the walk must have started"
    grep -q "^du done:" "$STUB_LOG" && fail "the du at work must be killed with the walk"
    grep -q "Measuring the site size for at most 1s" "$err" || fail "the budget must be announced: $(cat "$err")"

    assert_walk_workers_stopped "$err"

    # The same budget on a kernel without per-task child lists. Hide just
    # that procfs feature; the parent PIDs in stat are still real.
    cat > "$TMP_ROOT/old-procfs" <<'EOF'
function [ {
    if [[ $1 == -r && ${2:-} == /proc/*/children ]]; then return 1; fi
    builtin [ "$@"
}
EOF
    started=$SECONDS
    BASH_ENV="$TMP_ROOT/old-procfs" KVS_EXPORT_SIZE_TIMEOUT=1 STUB_DU_SLEEP=20 run_export \
        "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "the budget from the environment must work: $(cat "$err")"
    [ $((SECONDS - started)) -lt 15 ] || fail "the walk over the old procfs exceeded the budget"
    assert_key "$out" site_size_status incomplete
    assert_walk_workers_stopped "$err"

    # The clock can cross the deadline while a record is being consumed.
    # Other complete records already buffered in the pipe must stay unread.
    cat > "$TMP_ROOT/slow-reader" <<'EOF'
read() {
    builtin read "$@" || return $?
    if [[ ${2:-} == -t && ${line:-} == [0-9]*$'\t'* && ${slow_read_done:-no} == no ]]; then
        slow_read_done=yes
        sleep 2
    fi
}
EOF
    BASH_ENV="$TMP_ROOT/slow-reader" KVS_EXPORT_SIZE_JOBS=1 run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" \
        --size-timeout 1 detect "$site" || fail "the buffered walk failed: $(cat "$err")"
    assert_key "$out" site_size_status incomplete
    assert_key "$out" site_size_entries 0

    mkdir "$bin"
    cat > "$bin/du" <<'EOF'
#!/bin/bash
case "$*" in *--files0-from=/dev/null*) exit 0 ;; esac
case $WALK_CASE in
    orphan)
        sleep 20 &
        printf 'du workers: %s %s\n' "$$" "$!" >> "$STUB_LOG"
        exec "$FIXTURE_DU" "$@" ;;
    partial)
        printf '1024\t%s\0' "$WALK_SITE/admin/include/setup.php"
        exit 1 ;;
    full-error)
        "$FIXTURE_DU" "$@"
        exit 1 ;;
esac
EOF
    chmod +x "$bin/du"
    for mode in job-control setsid; do
        if [ "$mode" = setsid ]; then
            command -v setsid >/dev/null || continue
            ln -s "$(command -v setsid)" "$bin/setsid"
        fi
        started=$SECONDS
        WALK_CASE=orphan FIXTURE_DU="$STUB_BIN/du" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
            --size-timeout 1 detect "$site" || fail "orphaned helper under $mode: $(cat "$err")"
        [ $((SECONDS - started)) -lt 10 ] || fail "$mode waited for a reparented helper"
        assert_key "$out" site_size_status incomplete
        assert_walk_workers_stopped "$err"
    done
    for mode in partial full-error; do
        WALK_CASE=$mode WALK_SITE=$site FIXTURE_DU="$STUB_BIN/du" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
            detect "$site" || fail "detect failed after a measurement error"
        assert_key "$out" site_size_status incomplete
        assert_key "$out" site_size_entries_total 4
        if [ "$mode" = partial ]; then
            assert_key "$out" site_size_entries 1
        else
            assert_key "$out" site_size_entries 4
        fi
    done
    rm -f "$bin/du"
    cat > "$TMP_ROOT/late-eof" <<'EOF'
read() {
    local rc=0
    builtin read "$@" || rc=$?
    if [[ $rc == 1 && ${2:-} == -t ]]; then sleep 1.1; fi
    return "$rc"
}
EOF
    BASH_ENV="$TMP_ROOT/late-eof" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
        --size-timeout 1 detect "$site" || fail "late end of stream failed"
    assert_key "$out" site_size_status incomplete

    cat > "$bin/find" <<'EOF'
#!/bin/sh
case " $* " in *' -maxdepth 2 '*|*' -mindepth 3 '*) sleep 6 ;; esac
exec "$FIXTURE_FIND" "$@"
EOF
    chmod +x "$bin/find"
    started=$SECONDS
    FIXTURE_FIND="$MIN_BIN/find" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
        --size-timeout 1 detect "$site" || fail "slow enumeration failed"
    [ $((SECONDS - started)) -lt 5 ] || fail "enumeration exceeded the measurement deadline"
    assert_key "$out" site_size_status incomplete
    assert_key "$out" site_size_entries 0
    [ "$(detect_value "$out" site_size_seconds)" -ge 1 ] || fail "enumeration time was omitted"
    rm -f "$bin/find"
    cat > "$TMP_ROOT/slow-count" <<'EOF'
read() {
    if [[ ${2:-} == -d && ${FUNCNAME[1]} == kvs_measure_worker ]]; then sleep 6; fi
    builtin read "$@"
}
EOF
    started=$SECONDS
    BASH_ENV="$TMP_ROOT/slow-count" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
        --size-timeout 1 detect "$site" || fail "slow entry count failed"
    [ $((SECONDS - started)) -lt 5 ] || fail "counting names exceeded the measurement deadline"
    assert_key "$out" site_size_status incomplete
    assert_key "$out" site_size_entries_total 0
    pass "the size walk stops at its time budget"
}

# The size walk lists the entries it measures in a temporary file. In a
# full temporary directory that list is cut short, and the walk measured
# part of the site and reported it as the whole of it, exact. It now
# measures the site in one pass instead, and says why.
test_a_full_temporary_directory_does_not_shrink_the_site_size() {
    local site="$TMP_ROOT/full-tmp-site"
    local out="$TMP_ROOT/full-tmp.out"
    local err="$TMP_ROOT/full-tmp.err"
    local i total

    make_site "$site"
    mkdir -p "$site/contents/videos_screenshots"
    for ((i = 1; i <= 300; i++)); do
        : > "$site/contents/videos_screenshots/screenshot-of-a-video-with-a-rather-long-file-name-$i.jpg"
    done
    # 8 kB at most for any file the exporter writes: its report fits, the
    # 40 kB list of the entries to measure does not.
    (
        ulimit -c 0
        ulimit -f 8
        STUB_LOG=/dev/null run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site"
    ) || fail "detect must go on when the temporary directory is full: $(cat "$err")"
    assert_key "$out" site_size_status upper_bound
    total=$(detect_value "$out" site_size_entries_total)
    [ "$total" = 1 ] ||
        fail "the unfiltered root pass must report one result, got $total: $(grep '^Site size' "$err")"
    grep -q "could not be written" "$err" || fail "the one-pass measurement must be explained: $(cat "$err")"
    pass "a full temporary directory does not shrink the site size"
}

# entry_value <detect output> <path> prints "mb|kind|state" of an entry.
entry_value() {
    sed -n "s/^entry_[0-9]*=$(printf '%s' "$2" | sed 's/[.[\/*^$]/\\&/g')|//p" "$1" | head -n 1
}

# has_pattern <detect output> <pattern>: the pattern is among the exclude_N lines.
has_pattern() {
    sed -n 's/^exclude_[0-9]*=//p' "$1" | grep -Fx -- "$2" >/dev/null
}

test_detect_reports_the_entries_and_what_stays_behind() {
    local site="$TMP_ROOT/entries-site"
    local out="$TMP_ROOT/entries.out"
    local err="$TMP_ROOT/entries.err"

    make_site_with_extras "$site"
    export STUB_SERVERS="Local Videos\t$site/contents/videos\t0\thttps://www.example.com/contents/videos\nDisk 2\t/mnt/disk2/videos\t0\thttps://www.example.com/videos2\nCDN\t/var/storage\t1\thttps://cdn.example.com/\n"
    export STUB_NFS_PATH="$site/contents/videos_sources"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    unset STUB_SERVERS STUB_NFS_PATH

    # Thirteen entries three levels down, 1 MB each from the stub; the
    # temporary files, the compiled templates, the hidden directory and the
    # query log stay behind on their own, the source videos sit on NFS. The
    # du stub answers 1 MB per measured entry whatever it holds, the query
    # log among them.
    assert_key "$out" site_total_mb 14
    assert_key "$out" site_size_mb 0
    [ "$(entry_value "$out" contents/videos)" = "1|kvs|copied" ] || fail "contents/videos: $(entry_value "$out" contents/videos)"
    [ "$(entry_value "$out" contents/videos_sources)" = "1|network:nfs4|excluded" ] || fail "a network mount stays behind: $(entry_value "$out" contents/videos_sources)"
    [ "$(entry_value "$out" tmp)" = "1|transient|excluded" ] || fail "tmp: $(entry_value "$out" tmp)"
    [ "$(entry_value "$out" admin/data/tmp)" = "1|transient|excluded" ] || fail "admin/data/tmp: $(entry_value "$out" admin/data/tmp)"
    [ "$(entry_value "$out" admin/smarty/template-c)" = "1|transient|excluded" ] || fail "compiled templates: $(entry_value "$out" admin/smarty/template-c)"
    [ "$(entry_value "$out" .well-known)" = "1|hidden|excluded" ] || fail "a hidden entry stays behind: $(entry_value "$out" .well-known)"
    [ "$(entry_value "$out" backup)" = "1|extra|copied" ] || fail "an unknown directory is reported and copied: $(entry_value "$out" backup)"
    [ "$(entry_value "$out" lib)" = "1|extra|copied" ] || fail "lib: $(entry_value "$out" lib)"
    [ "$(entry_value "$out" admin/logs)" = "2|kvs|copied" ] || fail "admin/logs holds its two entries: $(entry_value "$out" admin/logs)"
    [ "$(entry_value "$out" admin/logs/debug_sql_post.txt)" = "1|debuglog|excluded" ] || fail "the query log stays behind: $(entry_value "$out" admin/logs/debug_sql_post.txt)"
    [ "$(entry_value "$out" admin/data/backup)" = "1|kvs|copied" ] || fail "admin/data/backup: $(entry_value "$out" admin/data/backup)"
    [ "$(entry_value "$out" admin)" = "8|kvs|copied" ] || fail "admin holds its eight entries: $(entry_value "$out" admin)"
    [ "$(entry_value "$out" contents)" = "2|kvs|copied" ] || fail "contents holds two: $(entry_value "$out" contents)"
    has_pattern "$out" '/tmp/*' || fail "the temporary files leave as a pattern on their content: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/.well-known' || fail "the hidden entry leaves whole: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/contents/videos_sources' || fail "the mount leaves whole: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/admin/data/tmp/*' || fail "admin/data/tmp pattern: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/admin/smarty/template-c/*' || fail "compiled templates pattern: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/admin/logs/debug_sql_post.txt' || fail "the query log leaves as a file pattern: $(grep '^exclude_' "$out")"
    [ "$(grep -c '^exclude_' "$out")" -eq 6 ] || fail "six patterns, got $(grep -c '^exclude_' "$out")"
    grep -q '^entry_1=\.well-known|' "$out" || fail "the entries come in C order, hidden first: $(grep '^entry_1=' "$out")"
    grep -Fxq "server_1=Local Videos|$site/contents/videos|0|inside|https://www.example.com/contents/videos" "$out" || fail "a local server inside the site: $(grep '^server_' "$out")"
    grep -Fxq "server_2=Disk 2|/mnt/disk2/videos|0|outside|https://www.example.com/videos2" "$out" || fail "a local server outside the site: $(grep '^server_' "$out")"
    grep -Fxq "server_3=CDN|/var/storage|1|outside|https://cdn.example.com/" "$out" || fail "a remote server: $(grep '^server_' "$out")"
    grep -q 'MYSQL_PWD=\[' "$STUB_LOG" || fail "the server query goes through the same password handling"
    pass "detect reports the entries, what stays behind and the storage servers"
}

test_storage_servers_keep_their_columns() {
    local site="$TMP_ROOT/servers-site"
    local out="$TMP_ROOT/servers.out"
    local err="$TMP_ROOT/servers.err"
    local archive="$TMP_ROOT/servers.sql.gz"
    local lib="$TMP_ROOT/servers-functions.sh"
    local shown

    make_site "$site"
    # KVS stores an empty path for an FTP or S3 server, the URL can be empty
    # too, and a title is free text. A row without its four columns is no
    # server.
    export STUB_SERVERS="FTP | EU\t\t1\thttps://cdn.example.com/a|b\nLocal Videos\t$site/contents/videos\t0\thttps://www.example.com/contents/videos\nS3 bucket\t\t1\t\nOdd disk\t/mnt/a|b\t0\thttps://www.example.com/odd\nTruncated\t/mnt/t\n"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    grep -Fxq 'server_1=FTP / EU||1|outside|https://cdn.example.com/a|b' "$out" ||
        fail "an empty path must stay empty and a | must leave the title: $(grep '^server_' "$out")"
    grep -Fxq "server_2=Local Videos|$site/contents/videos|0|inside|https://www.example.com/contents/videos" "$out" ||
        fail "a local server inside the site: $(grep '^server_' "$out")"
    grep -Fxq 'server_3=S3 bucket||1|outside|' "$out" || fail "a remote server without path or URL: $(grep '^server_' "$out")"
    grep -Fxq 'server_4=Odd disk|/mnt/a/b|0|outside|https://www.example.com/odd' "$out" ||
        fail "a | must leave the path: $(grep '^server_' "$out")"
    [ "$(grep -c '^server_' "$out")" = 4 ] || fail "a row without its columns is no server: $(grep '^server_' "$out")"

    # Both readers of these lines, the summary of the exporter and the one
    # the setup shows from the report, call the remote servers remote.
    run_export "$STUB_BIN:$MIN_BIN" "$TMP_ROOT/servers.dump" "$err" archive "$site" --yes --no-size --dump-only --gzip --output "$archive" ||
        fail "the dump must succeed: $(cat "$err")"
    grep -Fq 'FTP / EU: remote (https://cdn.example.com/a|b), stays where it is' "$err" || fail "the exporter summary: $(cat "$err")"
    grep -Fq 'S3 bucket: remote (no URL), stays where it is' "$err" || fail "the exporter summary: $(cat "$err")"
    grep -Eq '(FTP|S3 bucket|1|https).*OUTSIDE' "$err" && fail "no remote server is outside the site: $(cat "$err")"
    awk '/^import_remote_show_servers\(\) \{/,/^\}/' "$REPO_ROOT/docker/setup.sh" > "$lib"
    shown=$(
        # shellcheck disable=SC2034  # Read by the sourced function.
        YELLOW="" NC=""
        # shellcheck source=/dev/null
        source "$lib"
        import_remote_show_servers "$out"
    ) || fail "the setup must show the servers"
    printf '%s\n' "$shown" | grep -Fx '    FTP / EU: remote (https://cdn.example.com/a|b), stays where it is' >/dev/null || fail "the setup summary: $shown"
    printf '%s\n' "$shown" | grep -Fx '    S3 bucket: remote (no URL), stays where it is' >/dev/null || fail "the setup summary: $shown"
    printf '%s\n' "$shown" | grep -Fx '    Odd disk: /mnt/a/b, OUTSIDE the site directory: not transferred, and its path is not rewritten' >/dev/null ||
        fail "the setup summary: $shown"
    printf '%s\n' "$shown" | grep -E '(FTP|S3 bucket|1|https).*OUTSIDE' >/dev/null && fail "the setup calls no remote server outside: $shown"
    unset STUB_SERVERS
    rm -f "$archive"
    pass "storage servers keep their columns"
}

test_excluded_and_included_paths_change_what_travels() {
    local site="$TMP_ROOT/choice-site"
    local out="$TMP_ROOT/choice.out"
    local err="$TMP_ROOT/choice.err"
    local archive="$TMP_ROOT/choice.tar"

    make_site_with_extras "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude contents/videos_sources --exclude=backup/ --include .well-known \
        --include admin/logs/debug_sql_post.txt detect "$site" ||
        fail "detect with choices must succeed: $(cat "$err")"
    assert_key "$out" site_total_mb 14
    assert_key "$out" site_size_mb 2
    [ "$(entry_value "$out" contents/videos_sources)" = "1|kvs|excluded" ] || fail "an excluded bucket: $(entry_value "$out" contents/videos_sources)"
    [ "$(entry_value "$out" backup)" = "1|extra|excluded" ] || fail "an excluded extra: $(entry_value "$out" backup)"
    [ "$(entry_value "$out" .well-known)" = "1|hidden|copied" ] || fail "an included hidden entry: $(entry_value "$out" .well-known)"
    [ "$(entry_value "$out" admin/logs/debug_sql_post.txt)" = "1|debuglog|copied" ] || fail "an included query log: $(entry_value "$out" admin/logs/debug_sql_post.txt)"
    has_pattern "$out" '/tmp/*' || fail "patterns: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/backup' || fail "patterns: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/contents/videos_sources' || fail "patterns: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/.well-known' && fail "an included entry has no pattern"
    has_pattern "$out" '/admin/logs/debug_sql_post.txt' && fail "an included query log has no pattern"
    [ "$(grep -c '^exclude_' "$out")" -eq 5 ] || fail "five patterns, got $(grep '^exclude_' "$out")"

    # A path that is no listed entry still leaves; a parent excluded with
    # its child counts once.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude contents/videos/1.mp4 --exclude contents --exclude contents/videos detect "$site" ||
        fail "nested exclusions must succeed: $(cat "$err")"
    assert_key "$out" site_size_mb 0
    [ "$(entry_value "$out" contents/videos/1.mp4)" = "1|named|excluded" ] || fail "a named path: $(entry_value "$out" contents/videos/1.mp4)"
    has_pattern "$out" '/contents' || fail "the parent leaves as one pattern: $(grep '^exclude_' "$out")"
    has_pattern "$out" '/contents/videos' && fail "a child of an excluded parent needs no pattern"
    has_pattern "$out" '/contents/videos/1.mp4' && fail "a named child of an excluded parent needs no pattern"

    # The archive leaves the same things behind, the transient directories
    # themselves travel empty.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" --exclude backup archive "$site" ||
        fail "the archive with exclusions must be written: $(cat "$err")"
    archive_lists "$archive" -Fxq "www/tmp/" || fail "tmp travels as an empty directory: $(tar -tf "$archive")"
    archive_lists "$archive" -Fq "www/tmp/upload.part" && fail "temporary files must not travel"
    archive_lists "$archive" -Fq "www/admin/smarty/template-c/x.php" && fail "compiled templates must not travel"
    archive_lists "$archive" -Fq "www/admin/logs/debug_sql_post.txt" && fail "the query log must not travel"
    archive_lists "$archive" -Fxq "www/admin/logs/cron.txt" || fail "the other logs travel"
    archive_lists "$archive" -Fq "www/backup" && fail "an excluded directory must not travel"
    archive_lists "$archive" -Fq "www/.well-known" && fail "a hidden directory must not travel"
    archive_lists "$archive" -Fxq "www/contents/videos_sources/0/1/s.mp4" || fail "the sources travel when not excluded"
    archive_lists "$archive" -Fxq "www/lib/a.php" || fail "an unknown directory travels"
    grep -q "backup .*excluded" "$err" || fail "the summary lists what stays behind: $(cat "$err")"
    grep -q "Entries, largest first" "$err" || fail "the summary has the entry table"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude "../etc" detect "$site" && fail "a path leaving the site must be refused"
    grep -q "must be a plain path" "$err" || fail "the refusal must explain: $(cat "$err")"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude "a b" detect "$site" && fail "a path with a space must be refused"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude / detect "$site" && fail "the whole site cannot be excluded"
    pass "excluded and included paths change what travels"
}

test_entry_plan_refuses_unrepresentable_directories() {
    local site="$TMP_ROOT/plan-site" archive="$TMP_ROOT/plan.tar" dir
    make_site "$site"
    for dir in $'.private\nbackup' $'contents/public\nmedia' $'tab\tname' 'field|separator'; do
        mkdir -p "$site/$dir"
        echo sentinel > "$site/$dir/sample"
        if run_export "$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" archive "$site"; then
            fail "archived a directory whose name cannot travel in the plan"
        fi
        grep -Fq -- "$(printf '%q' "$dir")" "$site.err" || fail "the refusal did not identify the directory"
        [ ! -e "$archive" ] || fail "published the refused archive"
        grep 'mariadb-dump argv:' "$STUB_LOG" | grep -Fv '[--help]' >/dev/null && fail "started the dump before checking the plan"
        rm -r -- "${site:?}/${dir:?}"
    done
    local bin="$TMP_ROOT/plan-bin"
    mkdir "$bin"
    cat > "$bin/find" <<'STUB'
#!/bin/sh
case " $* " in
    *' -mindepth 1 -maxdepth 1 '*'-print0 '*) exit 9 ;;
esac
exec "$REAL_FIND" "$@"
STUB
    chmod +x "$bin/find"
    if REAL_FIND="$MIN_BIN/find" run_export "$bin:$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" archive "$site"; then
        fail "a failed directory scan produced an archive"
    fi
    [ ! -e "$archive" ] || fail "published an archive after the scan failed"
    grep -Fq "cannot scan candidate directories in $site" "$site.err" || fail "missing scan error"
    if [ "$(id -u)" != 0 ]; then
        chmod 000 "$site/contents"
        if run_export "$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" detect "$site"; then
            chmod 700 "$site/contents"
            fail "accepted an unreadable contents directory"
        fi
        chmod 700 "$site/contents"
        grep -Fq "cannot scan candidate directories in $site/contents" "$site.err" || fail "unreadable scan not identified"
    fi
    mkdir "$site/-media"
    touch "$site/-media/kept"
    run_export "$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" archive "$site" || fail "ancestor link stopped archive"
    archive_lists "$archive" -Fxq www/-media/kept || fail "leading dash directory omitted"
    pass "the entry plan refuses unrepresentable names and incomplete scans"
}

test_ancestor_links_follow_the_selected_transport() {
    local site="$TMP_ROOT/ancestor-site" bin="$TMP_ROOT/ancestor-bin" out="$TMP_ROOT/ancestor.out" err="$TMP_ROOT/ancestor.err"
    local archive="$TMP_ROOT/ancestor.tar" mode path target state dest has_rsync real_rsync i note
    local -a paths=(current contents/all absolute) targets=(. .. "$site")
    make_site "$site"
    mkdir "$bin"
    ln -s . "$site/current"
    ln -s .. "$site/contents/all"
    ln -s "$site" "$site/absolute"
    # Exercise the worker that runs in a separate shell when available.
    if command -v setsid >/dev/null; then ln -s "$(command -v setsid)" "$bin/setsid"; fi
    printf '#!/bin/sh\nshift\nexec "$@"\n' > "$bin/local-rsh"
    chmod +x "$bin/local-rsh"
    real_rsync=$(command -v rsync) || real_rsync=""
    for mode in archive tar rsync; do
        has_rsync=no
        if [ "$mode" = rsync ]; then
            [ -n "$real_rsync" ] || continue
            ln -s "$real_rsync" "$bin/rsync"
            has_rsync=yes
        fi
        if [ "$mode" = archive ]; then
            timeout 20 env PATH="$bin:$STUB_BIN:$MIN_BIN" "$BASH" "$EXPORT_SCRIPT" --yes --include current \
                -o "$archive" archive "$site" >"$out" 2>"$err" || fail "ancestor archive: $(cat "$err")"
            archive_lists "$archive" -Fxq www/contents/videos/1.mp4 || fail "archive lost the site"
            if archive_lists "$archive" -Eq '^www/(current|absolute|contents/all)(/|$)'; then fail "archive followed an ancestor"; fi
        else
            timeout 20 env PATH="$bin:$STUB_BIN:$MIN_BIN" "$BASH" "$EXPORT_SCRIPT" --include current detect "$site" \
                >"$out" 2>"$err" || fail "$mode ancestor detection: $(cat "$err")"
            assert_key "$out" site_size_status exact
            [[ $(entry_value "$out" contents/videos) =~ ^[0-9]+\| ]] || fail "$mode lost the directory sizes"
            [ "$(entry_value "$out" absolute)" = "0|ancestor-link|excluded" ] || fail "$mode would follow an absolute ancestor"
            dest="$TMP_ROOT/ancestor-$mode"
            mkdir "$dest"
            # Use the exclusions read by setup and the actual SSH transfer.
            # Only the remote shell is replaced by a local process.
            PATH="$bin:$PATH" timeout 20 "$BASH" -eu -c '
                source "$1/docker/lib/import.sh"
                eval "$(sed -n "/^import_remote_load_excludes() {/,/^}/p" "$1/docker/setup.sh")"
                import_remote_load_excludes "$2"
                import_ssh_rsh() { echo local-rsh; }
                import_ssh() { sh -s; }
                IMPORT_REMOTE_PREFIX=(env)
                IMPORT_TRANSFER_JOBS=1 IMPORT_TRANSFER_RETRIES=0 IMPORT_SSH_TARGET=source.example \
                    import_remote_files "$3" "$4" "$5" ${IMPORT_EXCLUDE_PATTERNS[@]+"${IMPORT_EXCLUDE_PATTERNS[@]}"}
            ' _ "$REPO_ROOT" "$out" "$site" "$dest" "$has_rsync" >"$out.copy" 2>&1 || fail "$mode copy: $(cat "$out.copy")"
            [ -f "$dest/contents/videos/1.mp4" ] || fail "$mode lost the site"
        fi
        if grep -Eq 'could not be written or enumerated|unfiltered root|measurement incomplete' "$err"; then
            fail "$mode fell back when measuring an ancestor link"
        fi
        for i in "${!paths[@]}"; do
            path=${paths[i]}
            target=${targets[i]}
            state=excluded
            if [ "$mode" = rsync ] && [ "$path" != absolute ]; then
                state=copied
                [ "$(readlink "$dest/$path")" = "$target" ] || fail "rsync lost the $path link"
                if grep -Fq "NOTE: ancestor link $path ->" "$err"; then fail "unneeded note for $path"; fi
            else
                note="NOTE: ancestor link $path -> $target is excluded. Recreate it in the site directory on the new server with ln -s -- $target $path"
                [ "$(grep -Fc "$note" "$err")" = 1 ] || fail "$mode must name $path and its target once"
                if [ "$mode" != archive ] && { [ -e "$dest/$path" ] || [ -L "$dest/$path" ]; }; then fail "$mode copied $path"; fi
            fi
            if [ "$mode" != archive ]; then
                [ "$(entry_value "$out" "$path")" = "0|ancestor-link|$state" ] || fail "$mode plan for $path"
            fi
        done
    done
    # Old du has no NUL file-list input. It must still measure the safe
    # units and keep the per-directory report without a root walk.
    cat > "$bin/du" <<'EOF'
#!/bin/sh
case "$*" in *--files0-from=*) exit 1 ;; esac
exec "$REAL_DU" "$@"
EOF
    chmod +x "$bin/du"
    REAL_DU="$MIN_BIN/du" timeout 20 env PATH="$bin:$MIN_BIN" "$BASH" "$EXPORT_SCRIPT" detect "$site" \
        >"$out" 2>"$err" || fail "ancestor detection with old du: $(cat "$err")"
    assert_key "$out" site_size_status exact
    [[ $(entry_value "$out" contents/videos) =~ ^[0-9]+\| ]] || fail "old du lost the directory sizes"
    pass "rsync preserves safe ancestor links and dereferencing transfers explain each exclusion"
}

test_an_unknown_tar_cannot_archive_with_exclusions() {
    local site="$TMP_ROOT/bsd-site" bin="$TMP_ROOT/bsd-bin" archive="$TMP_ROOT/bsd.tar"
    make_site_with_extras "$site"
    mkdir "$bin"
    cat > "$bin/tar" <<'STUB'
#!/bin/sh
if [ "$1" = --version ]; then printf '%s\n' 'bsdtar - libarchive' second-banner-line; exit 0; fi
exit 9
STUB
    chmod +x "$bin/tar"
    if REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" archive "$site"; then
        fail "bsdtar accepted a site exclusion"
    fi
    grep -q 'bsdtar - libarchive.*tmp and compiled templates.*GNU tar or BusyBox tar.*gtar' "$site.err" || fail "missing tar implementation diagnostic"
    if grep -q second-banner-line "$site.err"; then fail "printed the whole version banner"; fi
    [ ! -e "$archive" ] || fail "published an archive with unsupported exclusions"
    grep 'mariadb-dump argv:' "$STUB_LOG" | grep -Fv '[--help]' >/dev/null && fail "started the dump before checking tar"
    ln -s "$MIN_BIN/tar" "$bin/gtar"
    run_export "$bin:$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" archive "$site" ||
        fail "GNU gtar did not replace bsdtar"
    archive_lists "$archive" -Fxq www/tmp/ || fail "gtar omitted the tmp directory"
    rm "$bin/gtar"
    cat > "$bin/tar" <<'STUB'
#!/bin/bash
args=()
for arg do
    if [[ "$arg" = --exclude=* ]]; then arg="--exclude=$TEST_PATTERN"; fi
    args+=("$arg")
done
exec "$REAL_TAR" ${args[@]+"${args[@]}"}
STUB
    local pattern
    for pattern in 'tree/missing/*' 'tree/tmp' '*/tmp/*'; do
        if REAL_TAR="$MIN_BIN/tar" TEST_PATTERN="$pattern" run_export "$bin:$STUB_BIN:$MIN_BIN" "$site.out" "$site.err" -y -o "$archive" --exclude backup archive "$site"; then
            fail "accepted incorrect exclusion behavior for $pattern"
        fi
        grep -q 'cannot leave the excluded paths out' "$site.err" || fail "missing matching diagnostic"
        grep 'mariadb-dump argv:' "$STUB_LOG" | grep -Fv '[--help]' >/dev/null && fail "checked matching after the dump"
    done
    pass "tar with unknown exclusion matching is refused before the dump"
}

# The tar of BusyBox stops on --anchored, --wildcards and --no-wildcards.
# The stub refuses them as it does and is GNU tar otherwise, which reads a
# bare exclude the same way: a wildcard pattern matched below any directory.
test_exclusions_reach_a_tar_that_is_not_gnu_tar() {
    local site="$TMP_ROOT/plain-tar-site" out="$TMP_ROOT/plain-tar.out" err="$TMP_ROOT/plain-tar.err"
    local archive="$TMP_ROOT/plain-tar.tar" bin kind busybox logged expected

    make_site_with_extras "$site"
    # A hidden entry stays behind under its own name, brackets included.
    mkdir -p "$site/.c[1]" "$site/.c1" "$site/b\\q" "$site/bq" "$site/backup/www/backup"
    echo x > "$site/.c[1]/x"
    echo x > "$site/.c1/keep"
    echo x > "$site/b\\q/x"
    echo x > "$site/bq/keep"
    echo x > "$site/backup/www/backup/old"
    busybox=$(command -v busybox || true)
    [ -x "$busybox" ] || busybox=/usr/lib/initcpio/busybox
    mkdir -p "$TMP_ROOT/plain-tar-probe"
    for kind in refusing no-exclude busybox; do
        bin="$TMP_ROOT/plain-tar-$kind"
        mkdir -p "$bin"
        if [ "$kind" = busybox ]; then
            [ -x "$busybox" ] || continue
            ln -s "$busybox" "$bin/tar"
        else
            cat > "$bin/tar" <<'EOF'
#!/bin/sh
for arg do
    case $arg in
        --version) echo "BusyBox tar" >&2; exit 1 ;;
        --anchored | --no-anchored | --wildcards | --no-wildcards)
            echo "tar: unrecognized option '$arg'" >&2
            exit 1 ;;
        --exclude=*)
            # BusyBox is built without --exclude on some systems.
            case $0 in */plain-tar-no-exclude/tar)
                echo "tar: unrecognized option '$arg'" >&2
                exit 1 ;;
            esac ;;
    esac
done
[ -z "${TAR_ARGV_LOG:-}" ] || printf 'tar argv:%s\n' "$(printf ' [%s]' "$@")" >> "$TAR_ARGV_LOG"
"$REAL_TAR" "$@" || exit
# The error of the archive itself, not of a probe.
case " $* " in *' www '*) [ -z "${PLAIN_TAR_ERROR:-}" ] || { echo "tar: $PLAIN_TAR_ERROR" >&2; exit 1; } ;; esac
EOF
            chmod +x "$bin/tar"
        fi
        if [ "$kind" = refusing ]; then
            # The staging directory stays out by its name, without an option.
            rm -f "$archive" "$TMP_ROOT/plain-tar.argv"
            TAR_ARGV_LOG="$TMP_ROOT/plain-tar.argv" REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
                -y -o "$archive" archive "$site" || fail "$kind tar: the archive failed: $(cat "$err")"
            grep -F ' [www] ' "$TMP_ROOT/plain-tar.argv" | grep -E '\] \[--exclude=\.kvs-export\.[^]]*\] \[-C\] ' >/dev/null ||
                fail "$kind tar lost the staging exclusion: $(cat "$TMP_ROOT/plain-tar.argv")"
            # Status 1 of such a tar is any error, never "files changed".
            rm -f "$archive"
            PLAIN_TAR_ERROR="can't open 'www/admin/include/setup.php': Permission denied" REAL_TAR="$MIN_BIN/tar" \
                run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" &&
                fail "$kind tar: status 1 must fail the export"
            grep -q "^ERROR: tar failed" "$err" || fail "$kind tar: the failure must be reported: $(cat "$err")"
            grep -Fq "Permission denied" "$err" || fail "$kind tar: its own error must be shown: $(cat "$err")"
            grep -q "Archive written\|files changed" "$err" && fail "$kind tar: a failed archive was announced: $(cat "$err")"
            [ ! -e "$archive" ] || fail "$kind tar: a failed archive was published"
            PLAIN_TAR_ERROR="write error: No space left on device" REAL_TAR="$MIN_BIN/tar" \
                run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o - archive "$site" &&
                fail "$kind tar: status 1 must fail the archive on stdout"
            grep -q "^ERROR: tar failed, the archive on stdout is incomplete" "$err" ||
                fail "$kind tar: the stdout failure must be reported: $(cat "$err")"
        fi
        # A tar without --exclude cannot write this archive: it is refused
        # before the dump. The BusyBox of the host can be such a build.
        if ! REAL_TAR="$MIN_BIN/tar" "$bin/tar" -cf /dev/null --exclude=none -C "$TMP_ROOT" plain-tar-probe 2> /dev/null; then
            [ "$kind" != refusing ] || fail "the refusing tar must know --exclude"
            rm -f "$archive"
            REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" \
                --exclude backup --exclude 'b\q' --include .c1 archive "$site" && fail "$kind tar: a tar without --exclude must stop the export"
            grep -q "^ERROR: the tar of this server cannot leave the excluded paths out" "$err" ||
                fail "$kind tar: the refusal must explain: $(cat "$err")"
            grep -q "unrecognized option\|tar failed" "$err" && fail "$kind tar: the archive was attempted: $(cat "$err")"
            grep 'mariadb-dump argv:' "$STUB_LOG" | grep -Fv '[--help]' >/dev/null && fail "$kind tar: the refusal came after the dump was started"
            [ ! -e "$archive" ] || fail "$kind tar: the refused archive was written"
            continue
        fi
        [ "$kind" != no-exclude ] || fail "the tar without --exclude accepted it"
        rm -f "$archive"
        REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" \
            --exclude backup --exclude 'b\q' --include .c1 archive "$site" || fail "$kind tar: the archive with exclusions failed: $(cat "$err")"
        grep -q "unrecognized option" "$err" && fail "$kind tar was given an option it does not know: $(cat "$err")"
        archive_lists "$archive" -Fxq "kvs-export.manifest" || fail "$kind tar: the archive must be complete"
        archive_lists "$archive" -Fxq "www/tmp/" || fail "$kind tar: tmp travels as an empty directory"
        archive_lists "$archive" -Fq "www/tmp/upload.part" && fail "$kind tar: temporary files must not travel"
        archive_lists "$archive" -Fq "www/admin/logs/debug_sql_post.txt" && fail "$kind tar: the query log must not travel"
        archive_lists "$archive" -Fxq "www/admin/logs/cron.txt" || fail "$kind tar: the other logs travel"
        archive_lists "$archive" -Fq "www/backup" && fail "$kind tar: an excluded directory must not travel"
        archive_lists "$archive" -Fq 'www/.c[1]' && fail "$kind tar: a name with brackets must not travel"
        archive_lists "$archive" -Fxq "www/.c1/keep" || fail "$kind tar: the brackets of an excluded name matched another one"
        archive_lists "$archive" -Fq 'www/b\q' && fail "$kind tar: a name with a backslash must not travel"
        archive_lists "$archive" -Fxq "www/bq/keep" || fail "$kind tar: the backslash of an excluded name matched another one"
        archive_lists "$archive" -Fxq "www/lib/a.php" || fail "$kind tar: an unknown directory travels"

        # This tar would also leave www/lib/www/backup behind: no archive.
        mkdir -p "$site/lib/www/backup"
        echo x > "$site/lib/www/backup/wanted"
        rm -f "$archive"
        REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" \
            --exclude backup --exclude 'b\q' --include .c1 archive "$site" && fail "$kind tar: a path the patterns also match must stop the archive"
        grep 'mariadb-dump argv:' "$STUB_LOG" | grep -Fv '[--help]' >/dev/null && fail "$kind tar: the refusal came after the dump was started"
        grep -q "is not GNU tar" "$err" || fail "$kind tar: the refusal must explain: $(cat "$err")"
        grep -Fxq "  $site/lib/www/backup" "$err" || fail "$kind tar: the refusal must name the path: $(cat "$err")"
        grep -Fq "$site/backup/www/backup" "$err" && fail "$kind tar: a path that stays behind anyway was named"
        [ ! -e "$archive" ] || fail "$kind tar: the refused archive was written"
        rm -rf "$site/lib/www"
        # The same below a directory whose contents alone stay behind.
        mkdir -p "$site/www/tmp"
        echo x > "$site/www/tmp/wanted"
        REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" \
            --exclude backup --exclude 'b\q' --include .c1 archive "$site" && fail "$kind tar: contents the patterns also match must stop the archive"
        grep -Fxq "  $site/www/tmp/wanted" "$err" || fail "$kind tar: the refusal must name the file: $(cat "$err")"
        rm -rf "$site/www"
        # tar follows a link named www, and so does the search.
        mkdir -p "$site/kept/backup" "$site/x"
        echo x > "$site/kept/backup/wanted"
        ln -s ../kept "$site/x/www"
        REAL_TAR="$MIN_BIN/tar" run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" \
            --exclude backup --exclude 'b\q' --include .c1 archive "$site" && fail "$kind tar: a path reached through a link must stop the archive"
        grep -Fxq "  $site/x/www/backup" "$err" || fail "$kind tar: the refusal must name the linked path: $(cat "$err")"
        rm -rf "$site/x" "$site/kept"
    done

    # GNU tar keeps the command line it had, and archives those paths.
    mkdir -p "$site/lib/www/backup" "$TMP_ROOT/plain-tar-gnu"
    echo x > "$site/lib/www/backup/wanted"
    cat > "$TMP_ROOT/plain-tar-gnu/tar" <<'EOF'
#!/bin/bash
case " $* " in *' -chf '*) printf 'tar argv:%s\n' "$(printf ' [%s]' "$@")" >> "$TAR_ARGV_LOG" ;; esac
exec "$REAL_TAR" "$@"
EOF
    chmod +x "$TMP_ROOT/plain-tar-gnu/tar"
    rm -f "$archive" "$TMP_ROOT/plain-tar.argv"
    TAR_ARGV_LOG="$TMP_ROOT/plain-tar.argv" REAL_TAR="$MIN_BIN/tar" run_export "$TMP_ROOT/plain-tar-gnu:$STUB_BIN:$MIN_BIN" "$out" "$err" \
        -y -o "$archive" --exclude backup --exclude 'b\q' --include .c1 archive "$site" || fail "GNU tar: the archive failed: $(cat "$err")"
    archive_lists "$archive" -Fxq "www/lib/www/backup/wanted" || fail "GNU tar must keep the anchored patterns"
    archive_lists "$archive" -Fq 'www/.c[1]' && fail "GNU tar: a name with brackets must not travel"
    logged=$(sed -e 's/ \[--no-anchored\] \[--exclude=\.kvs-export\.[^]]*\].*//' -e 's/^.*\[-chf\] \[[^]]*\]//' <(grep -F ' [www] ' "$TMP_ROOT/plain-tar.argv"))
    # Every exclude follows the option that says how GNU tar reads it.
    [[ $logged == ' [--anchored] '* ]] || fail "GNU tar lost --anchored: $logged"
    for expected in '[--wildcards] [--exclude=www/tmp/*]' '[--wildcards] [--exclude=www/admin/data/tmp/*]' \
        '[--wildcards] [--exclude=www/admin/smarty/template-c/*]' '[--no-wildcards] [--exclude=www/admin/logs/debug_sql_post.txt]' \
        '[--no-wildcards] [--exclude=www/.well-known]' '[--no-wildcards] [--exclude=www/backup]' \
        '[--no-wildcards] [--exclude=www/.c[1]]' '[--no-wildcards] [--exclude=www/b\q]'; do
        [[ $logged == *" $expected"* ]] || fail "GNU tar lost $expected: $logged"
        logged=${logged/" $expected"/}
    done
    [ "$logged" = ' [--anchored]' ] || fail "the options of GNU tar changed: $logged"
    grep -F ' [www] ' "$TMP_ROOT/plain-tar.argv" | grep -E ' \[--no-anchored\] \[--exclude=\.kvs-export\.[^]]*\] \[-C\] ' >/dev/null ||
        fail "GNU tar lost the staging exclusion: $(cat "$TMP_ROOT/plain-tar.argv")"
    pass "exclusions reach a tar that is not GNU tar"
}

test_named_paths_are_normalised_and_a_missing_one_is_reported() {
    local site="$TMP_ROOT/noncanon-site"
    local out="$TMP_ROOT/noncanon.out"
    local err="$TMP_ROOT/noncanon.err"
    local archive="$TMP_ROOT/noncanon.tar"
    local form value

    make_site_with_extras "$site"

    # A leading "./", a doubled "//" or a trailing "/." names the same
    # directory as its canonical form. Each must normalise to the one
    # anchored pattern, be reported excluded, and actually leave the archive.
    # Before the fix the path was stored verbatim, so the anchored tar pattern
    # (www/./contents/videos_sources and friends) never matched the real
    # member and the directory was archived though the summary called it
    # excluded.
    for form in \
        "./contents/videos_sources" \
        "contents//videos_sources" \
        "contents/videos_sources//"; do
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude "$form" detect "$site" ||
            fail "detect with '$form' must succeed: $(cat "$err")"
        has_pattern "$out" '/contents/videos_sources' ||
            fail "'$form' must yield the canonical pattern, got: $(grep '^exclude_' "$out")"
        value=$(entry_value "$out" contents/videos_sources)
        [ "${value##*|}" = "excluded" ] ||
            fail "'$form' must report the directory excluded, got: $value"

        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" --exclude "$form" archive "$site" ||
            fail "the archive with '$form' must be written: $(cat "$err")"
        archive_lists "$archive" -Fq "www/contents/videos_sources/" &&
            fail "'$form' must leave the directory out of the archive, found: $(tar -tf "$archive" | grep videos_sources)"
        rm -f "$archive"
    done

    # --include goes through the same normalisation: a hidden entry named in
    # any of these forms is taken along.
    for form in \
        "./.well-known" \
        ".well-known//" \
        "/.well-known/."; do
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --include "$form" detect "$site" ||
            fail "detect with --include '$form' must succeed: $(cat "$err")"
        value=$(entry_value "$out" .well-known)
        [ "${value#*|}" = "hidden|copied" ] ||
            fail "--include '$form' must take the hidden entry along, got: $value"
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" --include "$form" archive "$site" ||
            fail "the archive with --include '$form' must be written: $(cat "$err")"
        archive_lists "$archive" -Fxq "www/.well-known/acme/t" ||
            fail "--include '$form' must put the hidden entry in the archive: $(tar -tf "$archive")"
        rm -f "$archive"
    done

    # A named path that is not under the site leaves nothing behind and takes
    # nothing along; an absolute path typed for the site directory is the
    # usual case. It used to be listed "excluded (named with --exclude)"
    # while the directory the operator meant was archived in full. It is now
    # reported and left out of the entries and patterns, and the run goes on:
    # the import replays IMPORT_EXCLUDE on later passes, where a path gone
    # since the first one must not stop it.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude "$site/contents/videos_sources" \
        --include no/such/entry detect "$site" ||
        fail "detect must go on past a named path that is not under the site: $(cat "$err")"
    grep -Fq "WARNING: --exclude ${site#/}/contents/videos_sources: no such path under $site" "$err" ||
        fail "a missing excluded path must be reported: $(cat "$err")"
    grep -Fq "WARNING: --include no/such/entry: no such path under $site" "$err" ||
        fail "a missing included path must be reported: $(cat "$err")"
    [ -z "$(entry_value "$out" "${site#/}/contents/videos_sources")" ] ||
        fail "a missing path must not be listed as excluded: $(grep '^entry_' "$out")"
    has_pattern "$out" "/${site#/}/contents/videos_sources" && fail "a missing path must not yield a pattern"
    value=$(entry_value "$out" contents/videos_sources)
    [ "${value##*|}" = "copied" ] || fail "the real directory is still copied, and reported so: $value"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" --exclude "$site/contents/videos_sources" archive "$site" ||
        fail "the archive must go on past a missing named path: $(cat "$err")"
    grep -Fq "named with --exclude" "$err" && fail "the summary must not call a missing path excluded: $(cat "$err")"
    grep -Fq "WARNING: --exclude ${site#/}/contents/videos_sources: no such path under $site" "$err" ||
        fail "the archive must report the missing path: $(cat "$err")"
    rm -f "$archive"

    # A dangling symlink is a path under the site (tar would meet it), so it
    # can still be named, without a warning.
    ln -s "$TMP_ROOT/storage-not-mounted" "$site/storage-link"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude storage-link detect "$site" ||
        fail "detect with a dangling symlink excluded must succeed: $(cat "$err")"
    grep -Fq "WARNING: --exclude storage-link" "$err" && fail "a dangling symlink is under the site: $(cat "$err")"
    has_pattern "$out" '/storage-link' || fail "a dangling symlink can be excluded: $(grep '^exclude_' "$out")"
    rm -f "$site/storage-link"
    pass "named paths are normalised and a missing one is reported"
}

# The import transfer follows the links leading out of the site and copies
# what they point to, read as root on the old server, into files PHP owns
# on the new one. detect lists them, so the setup can ask first: the links
# of the site, those inside a directory such a link leads to, never one
# that stays inside, leads nowhere or sits under an excluded path.
# Lines of the links in a report, without their numbers.
external_lines() {
    sed -n 's/^external_link_[0-9]*=//p' "$1"
}

has_external_line() {
    external_lines "$1" | grep -Fx -- "$2" >/dev/null
}

# Fixture directories owned by root cannot stand for a site: give them a
# plain owner when the tests run as root.
plain_owner() {
    [ "$(id -u)" -ne 0 ] || chown -R 4242 "$@"
}

test_detect_lists_the_links_leading_out_of_the_site() {
    local site="$TMP_ROOT/links-site" outside="$TMP_ROOT/links-outside" disk="$TMP_ROOT/links-disk"
    local out="$TMP_ROOT/links.out" err="$TMP_ROOT/links.err" listed expected line digest

    make_site "$site"
    mkdir -p "$outside" "$disk/contents/sub" "$site/backup" "$site/admin/smarty/template-c" "$TMP_ROOT/links-tmp" "$TMP_ROOT/links-disk3/x"
    echo "root only" > "$outside/secret"
    chmod 600 "$outside/secret"
    echo "on the disk" > "$disk/contents/sub/file"
    ln -s "$outside/secret" "$site/contents/videos/innocent.txt"
    ln -s ../links-outside/secret "$site/up"
    ln -s "$disk/contents" "$site/store"
    ln -s "$outside/secret" "$disk/contents/nested.txt"
    ln -s sub/file "$disk/contents/inner"
    ln -s "$site/contents/videos/1.mp4" "$disk/contents/back"
    ln -s "$outside/secret" "$disk/contents/sub/left-behind"
    ln -s videos "$site/contents/inside"
    ln -s /nowhere/at/all "$site/contents/gone"
    ln -s "$outside/missing" "$site/contents/gone-too"
    ln -s "$outside/secret" "$site/backup/leak"
    ln -s "$outside/secret" "$site/admin/smarty/template-c/leak"
    ln -s "$TMP_ROOT/links-tmp" "$site/tmp"
    ln -s "$outside/secret" "$TMP_ROOT/links-tmp/leak"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub detect "$site" ||
        fail "detect must succeed on a site with links leading out: $(cat "$err")"
    assert_key "$out" external_links 4
    assert_key "$out" external_links_review 4
    assert_key "$out" external_links_special 0
    assert_key "$out" external_links_complete yes
    listed=$(external_lines "$out" | LC_ALL=C sort)
    expected=$(printf '%s\n' "review|directory|store -> $disk/contents" "review|file|contents/videos/innocent.txt -> $outside/secret" \
        "review|file|store/nested.txt -> $outside/secret" "review|file|up -> ../links-outside/secret" | LC_ALL=C sort)
    [ "$listed" = "$expected" ] || fail "the links leading out, and only those, must be listed: $listed"
    digest=$(detect_value "$out" external_links_digest)
    [[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "the links to check must have a fingerprint, got '$digest'"

    # The chain goes on through every directory a link leads to: a link
    # two and three links away is listed.
    ln -s "$TMP_ROOT/links-disk3/x" "$disk/contents/a"
    ln -s "$outside/secret" "$TMP_ROOT/links-disk3/x/evil"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub detect "$site" ||
        fail "detect must succeed with a chain of links: $(cat "$err")"
    [ "$(detect_value "$out" external_links)" = 6 ] || fail "the chain must list six links: $(external_lines "$out")"
    assert_key "$out" external_links_complete yes
    has_external_line "$out" "review|directory|store/a -> $TMP_ROOT/links-disk3/x" || fail "the link two links away must be listed: $(external_lines "$out")"
    has_external_line "$out" "review|file|store/a/evil -> $outside/secret" || fail "the link three links away must be listed: $(external_lines "$out")"
    [ "$(detect_value "$out" external_links_digest)" != "$digest" ] || fail "new links must change the fingerprint"
    rm -f "$disk/contents/a"

    # An absolute link back into a directory searched brings back what an
    # exclusion left out of that search, under its own path, as rsync
    # copies it: the part is searched again through that path.
    ln -s "$disk/contents" "$disk/contents/again"
    ln -s "$site/backup" "$site/contents/b"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub detect "$site" ||
        fail "detect must succeed with links back into excluded parts: $(cat "$err")"
    has_external_line "$out" "review|file|store/again/sub/left-behind -> $outside/secret" ||
        fail "an excluded part brought back by a link must be searched: $(external_lines "$out")"
    has_external_line "$out" "review|file|contents/b/leak -> $outside/secret" ||
        fail "an excluded part of the site brought back by a link must be searched: $(external_lines "$out")"
    external_lines "$out" | grep -E '\|(store/sub|backup)/' >/dev/null && fail "the excluded paths themselves stay out: $(external_lines "$out")"
    assert_key "$out" external_links_complete yes
    rm -f "$disk/contents/again" "$site/contents/b"
    # So does one into a directory deep inside such a part.
    mkdir -p "$site/backup/deeper"
    ln -s "$outside/secret" "$site/backup/deeper/leak"
    ln -s "$site/backup/deeper" "$site/contents/c"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub detect "$site" ||
        fail "detect must succeed with a link deep into an excluded part: $(cat "$err")"
    has_external_line "$out" "review|file|contents/c/leak -> $outside/secret" ||
        fail "a directory inside an excluded part brought back by a link must be searched: $(external_lines "$out")"
    rm -f "$site/contents/c"
    rm -rf "$site/backup/deeper"

    # Two links to one directory, met in one search: it is searched once.
    ln -s "$disk/contents" "$site/contents/store-again"
    mkdir -p "$TMP_ROOT/links-find-bin"
    printf '#!/bin/bash\ncase " $* " in *" -type l "*) echo "$*" >> %q ;; esac\nexec %q "$@"\n' "$TMP_ROOT/links-find.log" "$(command -v find)" > "$TMP_ROOT/links-find-bin/find"
    chmod +x "$TMP_ROOT/links-find-bin/find"
    : > "$TMP_ROOT/links-find.log"
    run_export "$TMP_ROOT/links-find-bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed with two links to one directory: $(cat "$err")"
    [ "$(grep -c " $disk/contents " "$TMP_ROOT/links-find.log")" -eq 1 ] || fail "a directory two links lead to must be searched once: $(cat "$TMP_ROOT/links-find.log")"
    rm -f "$site/contents/store-again"

    # --no-size skips the size, not the search for links.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub --no-size detect "$site" ||
        fail "detect without the size must succeed: $(cat "$err")"
    assert_key "$out" external_links 4
    assert_key "$out" external_links_complete yes
    assert_key "$out" external_links_digest "$digest"

    # A site transfer excludes its parent. A full local copy still needs
    # the link reported for review, without walking that parent.
    make_site "$TMP_ROOT/links-holder/site"
    ln -s "$outside/secret" "$TMP_ROOT/links-holder/beside"
    ln -s .. "$TMP_ROOT/links-holder/site/up-there"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/links-holder/site" ||
        fail "detect must succeed with a link to a directory holding the site: $(cat "$err")"
    assert_key "$out" external_links 0
    assert_key "$out" external_links_complete yes
    grep -Eq '^exclude_[0-9]+=/up-there$' "$out" || fail "detect must exclude the parent directory link"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$TMP_ROOT/links-holder/site" ||
        fail "links must report a parent reached by an unfiltered copy: $(cat "$err")"
    assert_key "$out" external_links 1
    assert_key "$out" external_link_1 "review|directory|up-there -> .."
    assert_key "$out" external_links_complete no

    # A path holding a wildcard character is never taken for a pattern:
    # the hidden .c[1] stays behind as a literal name, and the search does
    # not skip it, so the link inside is listed.
    mkdir -p "$site/.c[1]"
    ln -s "$outside/secret" "$site/.c[1]/evil"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub detect "$site" ||
        fail "detect must succeed on a name holding brackets: $(cat "$err")"
    grep -Fxq 'exclude_1=/.c[1]' "$out" || fail "the hidden directory must stay behind: $(grep '^exclude_' "$out")"
    has_external_line "$out" "review|file|.c[1]/evil -> $outside/secret" || fail "a link under a name holding brackets must be listed: $(external_lines "$out")"
    rm -rf "$site/.c[1]"

    # A control character in a name cannot break the report into new keys.
    ln -s "$outside/secret" "$site/bad"$'\n'"external_links=0"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude backup --exclude store/sub --no-size detect "$site" ||
        fail "detect must succeed on a name holding a line break: $(cat "$err")"
    while IFS= read -r line; do
        [[ $line =~ ^[a-z_0-9]+= ]] || fail "detect may only print key=value lines, got '$line'"
    done < "$out"
    assert_key "$out" external_links 5
    [ "$(sed -n '/^external_links=/p' "$out" | wc -l)" -eq 1 ] || fail "a name must not add a key: $(cat "$out")"
    rm -f "$site/bad"$'\n'"external_links=0"
    pass "detect lists the links leading out of the site"
}

test_a_contents_directory_on_another_disk_needs_no_question() {
    local site="$TMP_ROOT/allow-site" whole="$TMP_ROOT/allow-whole" disk="$TMP_ROOT/allow-disk"
    local out="$TMP_ROOT/allow.out" err="$TMP_ROOT/allow.err" owner="$TMP_ROOT/allow-bin" real_stat digest plain_uid
    local root_owned="$TMP_ROOT/allow-root-owned" other_owned="$TMP_ROOT/allow-other-owned" root_site="$TMP_ROOT/allow-root-site"

    make_site "$site"
    make_site "$whole"
    mkdir -p "$disk/sources/0" "$disk/whole/videos" "$disk/other" "$disk/other2" "$site/contents/a" "$root_owned" "$other_owned"
    echo source > "$disk/sources/0/s.mp4"
    rm -rf "$whole/contents"
    ln -s "$disk/whole" "$whole/contents"
    ln -s "$disk/sources" "$site/contents/videos_sources"
    plain_owner "$site" "$whole" "$disk" "$root_owned" "$other_owned"

    # contents/videos_sources on another disk, the standard layout.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links 1
    assert_key "$out" external_links_review 0
    assert_key "$out" external_links_digest ""
    assert_key "$out" external_links_complete yes
    assert_key "$out" external_link_1 "allowed|directory|contents/videos_sources -> $disk/sources"

    # contents itself on another disk.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$whole" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links_review 0
    assert_key "$out" external_link_1 "allowed|directory|contents -> $disk/whole"

    # A further link leading out of it makes both links ones to check.
    ln -s "$disk/sources" "$disk/whole/videos_sources"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$whole" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links 2
    assert_key "$out" external_links_review 2
    has_external_line "$out" "review|directory|contents -> $disk/whole" || fail "contents leading further must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/videos_sources -> $disk/sources" || fail "the further link must be checked: $(external_lines "$out")"
    rm -f "$disk/whole/videos_sources"

    # Each condition, alone: deeper than one level, a file, outside
    # contents, a system directory (not walked), root, another user.
    real_stat=$(command -v stat)
    plain_uid=$(id -u)
    [ "$plain_uid" -ne 0 ] || plain_uid=4242
    mkdir -p "$owner"
    cat > "$owner/stat" <<STAT
#!/bin/bash
case " \$* " in
    *" %u "*)
        for arg; do
            case \$arg in
                "$root_owned" | "$root_site") echo 0; exit 0 ;;
                "$other_owned") echo 4343; exit 0 ;;
                /dev/shm) echo "$plain_uid"; exit 0 ;;
            esac
        done
        ;;
esac
exec "$real_stat" "\$@"
STAT
    chmod +x "$owner/stat"
    ln -s "$disk/other" "$site/contents/a/deep"
    ln -s "$disk/sources/0/s.mp4" "$site/contents/one-file"
    ln -s "$disk/other" "$site/top"
    ln -s /etc "$site/contents/etc"
    ln -s "$root_owned" "$site/contents/root-owned"
    ln -s "$other_owned" "$site/contents/other-owned"
    # A system directory the site's owner owns is no layout either: the
    # search does not enter it, so nothing tells what lies further.
    ln -s /dev/shm "$site/contents/shm"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links 8
    assert_key "$out" external_links_review 7
    assert_key "$out" external_links_special 0
    assert_key "$out" external_links_complete no
    has_external_line "$out" "allowed|directory|contents/videos_sources -> $disk/sources" || fail "the layout must stay accepted: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/a/deep -> $disk/other" || fail "a deeper link must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|file|contents/one-file -> $disk/sources/0/s.mp4" || fail "a link to a file must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|top -> $disk/other" || fail "a link outside contents must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/etc -> /etc" || fail "a system directory must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/root-owned -> $root_owned" || fail "a directory root owns must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/other-owned -> $other_owned" || fail "a directory of another user must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/shm -> /dev/shm" || fail "a system directory of the owner must be checked: $(external_lines "$out")"
    external_lines "$out" | head -n 7 | grep '^allowed|' >/dev/null && fail "the links to check come first: $(external_lines "$out")"

    # The fingerprint covers the links to check: the same set gives the
    # same one, a changed target or a new link another, an accepted link
    # changes nothing.
    digest=$(detect_value "$out" external_links_digest)
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links_digest "$digest"
    ln -s "$disk/other2" "$site/contents/also-sources"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links_review 7
    assert_key "$out" external_links_digest "$digest"
    # The same target through another path is the same set.
    mv "$site/top" "$site/top-renamed"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links_digest "$digest"
    rm -f "$site/top-renamed"
    ln -s "$disk/other2" "$site/top"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    [ "$(detect_value "$out" external_links_digest)" != "$digest" ] || fail "a changed target must change the fingerprint"

    # Nor does a site root owns make one of a directory root owns.
    make_site "$root_site"
    ln -s "$root_owned" "$root_site/contents/videos_sources"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$root_site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_link_1 "review|directory|contents/videos_sources -> $root_owned"

    # A link to a FIFO is refused, whatever its place.
    mkfifo "$disk/fifo"
    ln -s "$disk/fifo" "$site/contents/fifo"
    run_export "$owner:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links_special 1
    assert_key "$out" external_link_1 "refused|special|contents/fifo -> $disk/fifo"
    pass "a contents directory on another disk needs no question, any other link does"
}

test_the_link_search_has_no_deadline() {
    local site="$TMP_ROOT/deadline-site" disk="$TMP_ROOT/deadline-disk" bare="$TMP_ROOT/deadline-bare"
    local out="$TMP_ROOT/deadline.out" err="$TMP_ROOT/deadline.err" slow="$TMP_ROOT/deadline-bin" start

    make_site "$site"
    make_site "$bare"
    mkdir -p "$disk/data" "$slow"
    echo "root only" > "$disk/secret"
    chmod 600 "$disk/secret"
    ln -s "$disk/data" "$site/store"
    ln -s "$disk/secret" "$disk/data/nested.txt"
    # A size walk that never ends, a link search slower than the budget.
    printf '#!/bin/bash\nexec sleep 60\n' > "$slow/du"
    printf '#!/bin/bash\ncase " $* " in *" -type l "*) sleep 3 ;; esac\nexec %q "$@"\n' "$(command -v find)" > "$slow/find"
    chmod +x "$slow/du" "$slow/find"
    start=$SECONDS
    run_export "$slow:$STUB_BIN:$MIN_BIN" "$out" "$err" --size-timeout 1 detect "$site" ||
        fail "detect must succeed when the size runs out of time: $(cat "$err")"
    [ $((SECONDS - start)) -lt 40 ] || fail "the size walk must still stop at its budget"
    assert_key "$out" external_links 2
    assert_key "$out" external_links_complete yes
    has_external_line "$out" "review|file|store/nested.txt -> $disk/secret" || fail "the search must reach the link behind the first: $(external_lines "$out")"
    grep -q "cut short" "$err" && grep -qi "link" <<< "$(grep "cut short" "$err")" && fail "the link search must not be cut: $(cat "$err")"

    # A site without links: nothing listed and nothing left unknown, so a
    # headless import goes on whatever the size walk took.
    run_export "$slow:$STUB_BIN:$MIN_BIN" "$out" "$err" --size-timeout 1 detect "$bare" ||
        fail "detect must succeed on a site without links: $(cat "$err")"
    assert_key "$out" external_links 0
    assert_key "$out" external_links_complete yes
    pass "the link search keeps out of the size budget and has no deadline"
}

test_links_reports_every_link_of_a_site_directory() {
    local site="$TMP_ROOT/linkscmd/real/site" outside="$TMP_ROOT/linkscmd/outside" alias="$TMP_ROOT/linkscmd/site-link"
    local out="$TMP_ROOT/linkscmd.out" err="$TMP_ROOT/linkscmd.err"

    make_site "$site"
    mkdir -p "$outside" "$site/tmp"
    echo "root only" > "$outside/secret"
    chmod 600 "$outside/secret"
    ln -s "$outside/secret" "$site/contents/videos/innocent.txt"
    ln -s "$outside/secret" "$site/tmp/leak"
    ln -s videos "$site/contents/inside"
    ln -s /nowhere/at/all "$site/contents/gone"
    ln -s "$site" "$alias"
    # Named through a link to it, the site is searched where it is, and
    # whole: the copy of a site directory leaves nothing behind.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$alias" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" kvs_export 1
    assert_key "$out" site_dir "$site"
    assert_key "$out" links 4
    assert_key "$out" external_links 2
    assert_key "$out" external_links_complete yes
    has_external_line "$out" "review|file|contents/videos/innocent.txt -> $outside/secret" || fail "the link of the site must be listed: $(external_lines "$out")"
    has_external_line "$out" "review|file|tmp/leak -> $outside/secret" || fail "nothing is left behind: $(external_lines "$out")"
    assert_key "$out" dangling_links 1
    assert_key "$out" dangling_link_1 "contents/gone -> /nowhere/at/all"

    rm -f "$site/contents/videos/innocent.txt" "$site/tmp/leak" "$site/contents/inside" "$site/contents/gone"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$alias" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" links 0
    assert_key "$out" external_links 0
    assert_key "$out" external_links_complete yes
    assert_key "$out" dangling_links 0
    pass "links reports every link of a site directory"
}

# readlink -f prints a path that may end with a line break, and a command
# substitution drops it: a link to the directory "dir<line break>" was
# resolved to "dir", which does not exist, and taken for a link to nothing,
# neither listed nor searched, while rsync and tar follow it. detect (what
# the setup runs over SSH), links (a site directory) and archive see it
# now, and the entry of the report names it exactly.
test_a_name_ending_with_a_line_break_is_followed_as_the_copy_follows_it() {
    local base="$TMP_ROOT/nl" dir site disk out="$TMP_ROOT/nl.out" err="$TMP_ROOT/nl.err" archive="$TMP_ROOT/nl.tar"
    local stub="$TMP_ROOT/nl-bin" real_readlink status pattern

    dir="$base/dir"$'\n'
    mkdir -p "$dir" "$base/outside" "$base/disk/contents/videos"
    echo data > "$dir/data.txt"
    echo "root only" > "$base/outside/secret"
    chmod 600 "$base/outside/secret"

    # At the site level.
    site="$base/site-a"
    make_site "$site"
    ln -s "$dir" "$site/contents/videos/x"
    plain_owner "$site" "$base/disk"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --no-size detect "$site" || fail "detect must succeed: $(cat "$err")"
    assert_key "$out" external_links 1
    assert_key "$out" external_links_review 1
    assert_key "$out" external_links_complete yes
    assert_key "$out" external_link_1 "review|directory|contents/videos/x -> $base/dir?"
    assert_key "$out" external_entry_1 "review|directory|contents/videos/x|$base/dir%0A"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links 1
    assert_key "$out" dangling_links 0
    assert_key "$out" external_link_1 "review|directory|contents/videos/x -> $base/dir?"

    # Searched like any directory a link leads to.
    ln -s "$base/outside/secret" "$dir/inner"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links 2
    has_external_line "$out" "review|file|contents/videos/x/inner -> $base/outside/secret" ||
        fail "the directory such a link leads to must be searched: $(external_lines "$out")"
    rm -f "$dir/inner"

    # One level below a contents directory on another disk, which the
    # setup of a site directory takes without a question otherwise.
    site="$base/site-b"
    make_site "$site"
    rm -rf "$site/contents"
    ln -s "$base/disk/contents" "$site/contents"
    ln -s "$dir" "$base/disk/contents/videos/x"
    plain_owner "$site" "$base/disk"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links 2
    assert_key "$out" external_links_review 2
    has_external_line "$out" "review|directory|contents -> $base/disk/contents" || fail "contents leading further must be checked: $(external_lines "$out")"
    has_external_line "$out" "review|directory|contents/videos/x -> $base/dir?" || fail "the link below it must be listed: $(external_lines "$out")"

    # Never the layout of a contents directory on another disk without a
    # question: the list shows "?" for the line break. The entry writes
    # "%", "|" and the line break %XX, and nothing else.
    site="$base/site-e"
    make_site "$site"
    mkdir -p "$base/src"$'\n'
    ln -s "$base/src"$'\n' "$site/contents/videos_sources"
    plain_owner "$site" "$base/src"$'\n'
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links_review 1
    assert_key "$out" external_link_1 "review|directory|contents/videos_sources -> $base/src?"
    ln -s "$base/outside/secret" "$site/contents/videos/a|b%c"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    grep -Fxq "external_entry_2=review|file|contents/videos/a%7Cb%25c|$base/outside/secret" "$out" ||
        grep -Fxq "external_entry_1=review|file|contents/videos/a%7Cb%25c|$base/outside/secret" "$out" ||
        fail "the entry must write % and | escaped: $(grep '^external_entry' "$out")"

    # --exclude-pattern leaves out of links what the transfer leaves out,
    # as detect names it; nothing but a path under the site, and links only.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude-pattern /contents/videos links "$base/site-a" ||
        fail "links must take --exclude-pattern: $(cat "$err")"
    assert_key "$out" external_links 0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude-pattern '/contents/videos/*' links "$base/site-a" ||
        fail "links must take a /PATH/* pattern: $(cat "$err")"
    assert_key "$out" external_links 0
    for pattern in ../contents / //contents /contents/../.. contents; do
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude-pattern "$pattern" links "$base/site-a" &&
            fail "--exclude-pattern $pattern must be refused"
        grep -q 'takes /PATH or /PATH/\*' "$err" || fail "the refusal must say what it takes: $(cat "$err")"
    done
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --exclude-pattern /contents --no-size detect "$base/site-a" &&
        fail "--exclude-pattern goes with links only"
    grep -q 'goes with the links command' "$err" || fail "the refusal must say why: $(cat "$err")"

    # The archive stops on it.
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o "$archive" archive "$base/site-a" || status=$?
    [ "$status" -eq 1 ] || fail "the archive must stop on a link to such a name, got $status: $(cat "$err")"
    grep -Fq "directory: contents/videos/x -> $base/dir?" "$err" || fail "the refusal must name the link: $(cat "$err")"
    [ ! -e "$archive" ] || fail "no archive may be written"

    # A link that leads somewhere readlink -f cannot tell is one to check,
    # and the search is not complete: it cannot go on from there.
    real_readlink=$(command -v readlink)
    mkdir -p "$stub"
    cat > "$stub/readlink" <<STUB
#!/bin/bash
case " \$* " in
    *" -f "*) case \${@: -1} in */contents/videos/x) exit 1 ;; esac ;;
esac
exec "$real_readlink" "\$@"
STUB
    chmod +x "$stub/readlink"
    run_export "$stub:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$base/site-a" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links 1
    assert_key "$out" external_links_review 1
    assert_key "$out" dangling_links 0
    assert_key "$out" external_links_complete no
    assert_key "$out" external_link_1 "review|unknown|contents/videos/x -> $base/dir?"

    # The search for the site skips a directory whose path holds one.
    make_site "$base/roots/good"
    make_site "$base/roots/bad"$'\n'
    KVS_EXPORT_SEARCH_ROOTS="$base/roots" run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --no-size detect ||
        fail "the search must find the one site it can name: $(cat "$err") $(cat "$out")"
    assert_key "$out" site_dir "$base/roots/good"
    grep -q 'skipped .*control character' "$err" || fail "the skipped directory must be said: $(cat "$err")"

    # A site directory that resolves to such a name is refused: the report
    # names it on one line, and the copy would read another directory.
    make_site "$base/site-c"$'\n'
    ln -s "$base/site-c"$'\n' "$base/site-c-link"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" links "$base/site-c-link" || status=$?
    [ "$status" -ne 0 ] || fail "a site directory resolving to a name with a line break must be refused: $(cat "$out")"
    grep -q 'control character' "$err" || fail "the refusal must say why: $(cat "$err")"

    # The archive's output next to the directory a link of the site leads
    # to, under the same name without the line break, is not inside the
    # site; under that directory itself, it is.
    site="$base/site-d"
    make_site "$site"
    mkdir -p "$base/out"$'\n' "$base/out"
    ln -s "$base/out"$'\n' "$site/contents/store"
    plain_owner "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$base/out/a.tar" archive "$site" ||
        fail "an output beside the target of a link of the site must be accepted: $(cat "$err")"
    [ -s "$base/out/a.tar" ] || fail "the archive must be written"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$base/out"$'\n'"/a.tar" archive "$site" || status=$?
    [ "$status" -ne 0 ] || fail "an output under the target of a link of the site must be refused"
    grep -q 'is inside the site' "$err" || fail "the refusal must say why: $(cat "$err")"
    pass "a link to a name ending with a line break is listed and followed as the copy follows it"
}

# A site root owns, PHP writing in its own admin/data or tmp, and contents
# linked to a disk of that user: the standard layout of a contents
# directory on another disk. The owner of admin/data or tmp counts as the
# site's when the directory is where it seems, not reached through a link
# whoever writes in the site could point at another user's directory.
test_the_owner_of_admin_data_or_tmp_stands_for_the_site() {
    local site="$TMP_ROOT/rootsite" disk="$TMP_ROOT/rootsite-disk" other="$TMP_ROOT/rootsite-other" moved="$TMP_ROOT/rootsite-moved"
    local bin="$TMP_ROOT/rootsite-bin" out="$TMP_ROOT/rootsite.out" err="$TMP_ROOT/rootsite.err" real_stat

    make_site "$site"
    mkdir -p "$site/admin/data" "$site/tmp" "$disk/contents/videos" "$other" "$moved" "$bin"
    rm -rf "$site/contents"
    ln -s "$disk/contents" "$site/contents"
    real_stat=$(command -v stat)
    cat > "$bin/stat" <<STAT
#!/bin/bash
case " \$* " in
    *" %u "*)
        for arg; do
            case \$arg in
                "$site/admin/data") echo "\${FIXTURE_DATA_UID:-0}"; exit 0 ;;
                "$site/tmp") echo "\${FIXTURE_TMP_UID:-0}"; exit 0 ;;
                "$disk/contents" | "$other" | "$moved"/*) echo 4343; exit 0 ;;
                "$site" | "$site"/*) echo 0; exit 0 ;;
            esac
        done
        ;;
esac
exec "$real_stat" "\$@"
STAT
    chmod +x "$bin/stat"

    # Root everywhere in the site: nothing stands for its owner.
    run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_link_1 "review|directory|contents -> $disk/contents"
    # admin/data, or tmp, of the user who owns the disk.
    FIXTURE_DATA_UID=4343 run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_links_review 0
    assert_key "$out" external_link_1 "allowed|directory|contents -> $disk/contents"
    FIXTURE_TMP_UID=4343 run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    assert_key "$out" external_link_1 "allowed|directory|contents -> $disk/contents"
    # Not when admin/data is a link to that user's directory.
    rmdir "$site/admin/data"
    ln -s "$other" "$site/admin/data"
    FIXTURE_DATA_UID=4343 run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    has_external_line "$out" "review|directory|contents -> $disk/contents" || fail "admin/data as a link must not count: $(external_lines "$out")"
    # Nor when admin itself leads elsewhere.
    rm -f "$site/admin/data"
    mv "$site/admin" "$moved/admin"
    mkdir -p "$moved/admin/data"
    ln -s "$moved/admin" "$site/admin"
    FIXTURE_DATA_UID=4343 run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" links "$site" || fail "links must succeed: $(cat "$err")"
    has_external_line "$out" "review|directory|contents -> $disk/contents" || fail "admin/data through a link must not count: $(external_lines "$out")"
    pass "the owner of admin/data or tmp stands for the site's, where they are themselves"
}

test_the_archive_follows_links_out_only_when_told() {
    local site="$TMP_ROOT/archlinks-site" disk="$TMP_ROOT/archlinks-disk" outside="$TMP_ROOT/archlinks-outside"
    local archive="$TMP_ROOT/archlinks.tar" out="$TMP_ROOT/archlinks.out" err="$TMP_ROOT/archlinks.err" status

    make_site "$site"
    mkdir -p "$disk/sources/0" "$outside"
    echo source > "$disk/sources/0/s.mp4"
    echo "root only" > "$outside/secret"
    chmod 600 "$outside/secret"
    ln -s "$disk/sources" "$site/contents/videos_sources"
    plain_owner "$site" "$disk"

    # The standard layout needs no option.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o "$archive" archive "$site" ||
        fail "the archive of a contents directory on another disk must be written: $(cat "$err")"
    archive_lists "$archive" -Fxq "www/contents/videos_sources/0/s.mp4" || fail "the sources must travel: $(tar -tf "$archive")"
    grep -q "Following 1 link(s) of a contents directory on another disk" "$err" || fail "the followed link must be said: $(cat "$err")"
    rm -f "$archive"

    # Any other link stops it, before the dump, with the list.
    ln -s "$outside/secret" "$site/contents/videos/leak.txt"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o "$archive" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a link leading out must stop the archive, got $status"
    grep -Fq "file: contents/videos/leak.txt -> $outside/secret" "$err" || fail "the refusal must name the link: $(cat "$err")"
    grep -Fq -- "--follow-external-links" "$err" || fail "the refusal must give the way on: $(cat "$err")"
    grep -Fq "directory: contents/videos_sources" "$err" && fail "the accepted link is not one to check: $(cat "$err")"
    [ ! -e "$archive" ] || fail "no archive may be written"
    grep -q "Dumping" "$err" && fail "the refusal must come before the dump: $(cat "$err")"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o - archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a link leading out must stop the archive on stdout, got $status"
    [ ! -s "$out" ] || fail "nothing may reach stdout"

    # Left behind, or followed once checked.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --exclude contents/videos/leak.txt -o "$archive" archive "$site" ||
        fail "an excluded link must not stop the archive: $(cat "$err")"
    archive_lists "$archive" -Fq "www/contents/videos/leak.txt" && fail "the excluded link must stay behind"
    rm -f "$archive"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$archive" archive "$site" ||
        fail "--follow-external-links must let the archive go on: $(cat "$err")"
    grep -q "^WARNING: following 1 symbolic link(s) leading out of the site" "$err" || fail "following them must be said: $(cat "$err")"
    archive_lists "$archive" -Fxq "www/contents/videos/leak.txt" || fail "the followed link must travel: $(tar -tf "$archive")"
    rm -f "$archive"

    # A search that could not run (no room for its list) stops it too,
    # unless the option says to follow whatever is there.
    mkdir -p "$TMP_ROOT/archlinks-bin"
    printf '#!/bin/bash\ncase "$*" in *kvs-export-links.*) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v mktemp)" > "$TMP_ROOT/archlinks-bin/mktemp"
    chmod +x "$TMP_ROOT/archlinks-bin/mktemp"
    status=0
    run_export "$TMP_ROOT/archlinks-bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o "$archive" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a search that could not run must stop the archive, got $status: $(cat "$err")"
    grep -q "search for symbolic links leading out of the site could not run" "$err" || fail "the refusal must say the search did not run: $(cat "$err")"
    [ ! -e "$archive" ] || fail "no archive may be written"
    run_export "$TMP_ROOT/archlinks-bin:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$archive" archive "$site" ||
        fail "--follow-external-links must let an archive without a search go on: $(cat "$err")"
    rm -f "$archive"

    # A link to a FIFO stops it, the option or not.
    mkfifo "$outside/fifo"
    ln -s "$outside/fifo" "$site/contents/fifo"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$archive" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a link to a FIFO must stop the archive, got $status"
    grep -Fq "special: contents/fifo -> $outside/fifo" "$err" || fail "the refusal must name the FIFO link: $(cat "$err")"
    grep -Fq "leak.txt" "$err" && fail "only the refused link is listed: $(cat "$err")"
    [ ! -e "$archive" ] || fail "no archive may be written"
    rm -f "$site/contents/fifo" "$site/contents/videos/leak.txt"
    pass "the archive follows links leading out only when told"
}

test_the_size_walk_can_be_skipped() {
    local site="$TMP_ROOT/nosize-site"
    local out="$TMP_ROOT/nosize.out"
    local err="$TMP_ROOT/nosize.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --no-size detect "$site" ||
        fail "detect without the size must succeed: $(cat "$err")"
    assert_key "$out" site_size_status skipped
    assert_key "$out" site_size_mb 0
    [[ "$(detect_value "$out" site_fs_used_mb)" =~ ^[0-9]+$ ]] || fail "the filesystem usage stands in for the size"
    grep -q "^du argv:" "$STUB_LOG" && fail "no du may run with --no-size"
    grep -q "not measured" "$err" || fail "skipping the size must be said: $(cat "$err")"

    # Beyond the walk, the query log is still sized, on its own, and
    # leaves nothing from a size that was not measured.
    make_site_with_extras "$TMP_ROOT/nosize-extras"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --no-size detect "$TMP_ROOT/nosize-extras" ||
        fail "detect without the size must succeed on a site with extras: $(cat "$err")"
    assert_key "$out" site_size_mb 0
    [ "$(entry_value "$out" admin/logs/debug_sql_post.txt)" = "2|debuglog|excluded" ] || fail "the query log is sized on its own: $(entry_value "$out" admin/logs/debug_sql_post.txt)"
    [ "$(entry_value "$out" tmp)" = "|transient|excluded" ] || fail "a directory beyond the walk has no size: $(entry_value "$out" tmp)"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --size-timeout abc detect "$site" && fail "a budget that is not a number must be refused"
    grep -q "size-timeout needs a number" "$err" || fail "the refusal must name the option: $(cat "$err")"
    pass "the size walk can be skipped"
}

test_the_password_reaches_the_client_only_through_the_environment() {
    local site="$TMP_ROOT/password-site"
    local out="$TMP_ROOT/password.out"
    local err="$TMP_ROOT/password.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"

    grep -Fq "env: MYSQL_PWD=[$REAL_PASSWORD]" "$STUB_LOG" ||
        fail "the unescaped password must reach the client through MYSQL_PWD: $(cat "$STUB_LOG")"
    argv_lines | grep -F "$REAL_PASSWORD" >/dev/null && fail "the password must never appear in the argv"
    argv_lines | grep -F "$PHP_PASSWORD_LITERAL" >/dev/null && fail "the escaped password must never appear in the argv either"
    assert_key "$out" db_password_hint "it********"

    make_site "$TMP_ROOT/password-short" "https://short.example.com" localhost "abc"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/password-short" || fail "detect must succeed"
    assert_key "$out" db_password_hint "********"
    grep -Fq "env: MYSQL_PWD=[abc]" "$STUB_LOG" || fail "a short password must still be handed over"

    make_site "$TMP_ROOT/password-empty" "https://empty.example.com" localhost ""
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/password-empty" || fail "detect must succeed"
    assert_key "$out" db_password_hint ""
    pass "the password reaches the client only through the environment"
}

test_the_connection_follows_the_host_written_in_setup_db() {
    local out="$TMP_ROOT/host.out"
    local err="$TMP_ROOT/host.err"
    local host expected i=0

    make_site "$TMP_ROOT/host-local" "https://a.example.com" "localhost"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-local" || fail "detect must succeed"
    argv_lines | grep -F -- '[-h]' >/dev/null && fail "localhost must use the socket the client defaults to"
    argv_lines | grep -F -- '[--connect-timeout=10]' >/dev/null || fail "the client must be given a connect timeout"
    argv_lines | grep -F -- '[-u] [kvs]' >/dev/null || fail "the database user must be passed"

    make_site "$TMP_ROOT/host-port" "https://b.example.com" "db.example.com:3307"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-port" || fail "detect must succeed"
    argv_lines | grep -F -- '[-h] [db.example.com] [-P] [3307]' >/dev/null ||
        fail "host:port must split into -h and -P: $(argv_lines)"
    assert_key "$out" db_host "db.example.com:3307"

    # PHP reaches localhost:3307 over TCP, while the clients take the
    # host name localhost as the socket and ignore the port unless TCP is
    # requested: the dump would come from the default instance.
    make_site "$TMP_ROOT/host-local-port" "https://e.example.com" "localhost:3307"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-local-port" || fail "detect must succeed"
    argv_lines | grep -F -- '[--protocol=tcp] [-h] [localhost] [-P] [3307]' >/dev/null ||
        fail "localhost:port must force TCP on the port: $(argv_lines)"

    make_site "$TMP_ROOT/host-socket" "https://c.example.com" "localhost:/run/mysqld/mysqld.sock"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-socket" || fail "detect must succeed"
    argv_lines | grep -F -- '[-S] [/run/mysqld/mysqld.sock]' >/dev/null ||
        fail "host:/path must become a socket: $(argv_lines)"

    make_site "$TMP_ROOT/host-remote" "https://d.example.com" "db.example.com"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-remote" || fail "detect must succeed"
    argv_lines | grep -F -- '[-h] [db.example.com]' >/dev/null || fail "a bare host must be passed with -h"

    # IPv6: a bare address holds several colons and no port, a port comes
    # after the address in brackets, and the clients take no brackets.
    for host in '::1|[-h] [::1] [-u]' '[::1]|[-h] [::1] [-u]' \
        '[::1]:3307|[--protocol=tcp] [-h] [::1] [-P] [3307] [-u]' '[::1]:x|[-h] [[::1]:x] [-u]' \
        '2001:db8::5|[-h] [2001:db8::5] [-u]' '[2001:db8::5]:3308|[--protocol=tcp] [-h] [2001:db8::5] [-P] [3308] [-u]' \
        'db.example.com:3307|[--protocol=tcp] [-h] [db.example.com] [-P] [3307] [-u]' \
        'db.example.com|[-h] [db.example.com] [-u]'; do
        i=$((i + 1))
        expected=${host#*|}
        host=${host%%|*}
        make_site "$TMP_ROOT/host-ipv6-$i" "https://f$i.example.com" "$host"
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/host-ipv6-$i" || fail "detect must succeed for $host"
        argv_lines | grep -F -- "[--connect-timeout=10] $expected" | grep -F -- '[-N] [-B]' >/dev/null ||
            fail "DB_HOST $host must connect with $expected: $(argv_lines | head -n 1)"
        argv_lines | grep -F -- '[-P]' >/dev/null && [[ "$expected" != *'[-P]'* ]] && fail "DB_HOST $host has no port: $(argv_lines | head -n 1)"
        assert_key "$out" db_host "$host"
    done
    pass "the connection follows the host written in setup_db.php"
}

test_setup_db_parsing_ignores_comments_and_accepts_php_forms() {
    local site="$TMP_ROOT/parse-site"
    local out="$TMP_ROOT/parse.out"
    local err="$TMP_ROOT/parse.err"

    # A define commented out above the real one must be ignored (otherwise the
    # wrong database is dumped). define may be any case, with a space before
    # the paren, and its value single or double quoted; a value may hold a #
    # or a // that is not a comment, and a double quoted value may escape its
    # quote.
    make_site "$site"
    cat > "$site/admin/include/setup_db.php" <<'EOF'
<?php
//define('DB_DEVICE','wrong_db');
# define('DB_HOST','wrong_host');
/* define('DB_LOGIN','wrong_user'); */
DEFINE ('DB_HOST', "db.example.com");
define('DB_LOGIN','realuser');
define("DB_PASS","pa#ss//w\"d");
define('DB_DEVICE','right_db');
EOF
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must read a varied setup_db.php: $(cat "$err")"
    assert_key "$out" db_host "db.example.com"
    assert_key "$out" db_name "right_db"
    assert_key "$out" db_user "realuser"
    grep -Fq 'env: MYSQL_PWD=[pa#ss//w"d]' "$STUB_LOG" ||
        fail "a password with # // and an escaped quote must survive: $(cat "$STUB_LOG")"

    # A define hidden inside a multi-line block comment must not be read.
    make_site "$TMP_ROOT/parse-block"
    cat > "$TMP_ROOT/parse-block/admin/include/setup_db.php" <<'EOF'
<?php
define('DB_HOST','localhost');
define('DB_LOGIN','kvs');
define('DB_PASS','p');
/*
define('DB_DEVICE','hidden_db');
*/
define('DB_DEVICE','visible_db');
EOF
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/parse-block" ||
        fail "detect must skip a block comment: $(cat "$err")"
    assert_key "$out" db_name "visible_db"

    # The first of several uncommented definitions wins, as PHP itself uses it.
    make_site "$TMP_ROOT/parse-first"
    cat > "$TMP_ROOT/parse-first/admin/include/setup_db.php" <<'EOF'
<?php
define('DB_HOST','localhost');
define('DB_LOGIN','kvs');
define('DB_PASS','p');
define('DB_DEVICE','first_db');
define('DB_DEVICE','second_db');
EOF
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/parse-first" ||
        fail "detect must succeed with repeated defines: $(cat "$err")"
    assert_key "$out" db_name "first_db"

    # Several defines on one line, a block comment that runs over a line
    # break between two of them, and a define split over several lines:
    # each name keeps its own value.
    make_site "$TMP_ROOT/parse-oneline"
    cat > "$TMP_ROOT/parse-oneline/admin/include/setup_db.php" <<'EOF'
<?php
define('DB_HOST','localhost'); /* the user
follows */ define('DB_LOGIN','joined_user'); define('DB_PASS','p'); define(
    'DB_DEVICE',
    'split_db'
);
EOF
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/parse-oneline" ||
        fail "detect must read defines that share a line: $(cat "$err")"
    assert_key "$out" db_host "localhost"
    assert_key "$out" db_user "joined_user"
    assert_key "$out" db_name "split_db"
    grep -Fq 'env: MYSQL_PWD=[p]' "$STUB_LOG" ||
        fail "the password on a shared line must be its own: $(cat "$STUB_LOG")"

    # A double quoted value: \$ is a literal dollar sign, as PHP reads it.
    make_site "$TMP_ROOT/parse-dollar"
    cat > "$TMP_ROOT/parse-dollar/admin/include/setup_db.php" <<'EOF'
<?php
define('DB_HOST','localhost');
define('DB_LOGIN','kvs');
define("DB_PASS","pa\$wo\\rd");
define('DB_DEVICE','oldsite');
EOF
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/parse-dollar" ||
        fail "detect must decode an escaped dollar sign: $(cat "$err")"
    grep -Fq 'env: MYSQL_PWD=[pa$wo\rd]' "$STUB_LOG" ||
        fail "a double quoted password with \\\$ and \\\\ must reach the client decoded: $(cat "$STUB_LOG")"

    # What PHP would expand differently (another escape, a variable) is
    # refused with a reason, never handed over as a guess.
    local refused
    for refused in '"Qz9Kq\tQz9Kq"' '"Qz9Kq$word"' '"Qz9Kq\x41Qz9Kq"'; do
        make_site "$TMP_ROOT/parse-refused"
        printf "<?php\ndefine('DB_HOST','localhost');\ndefine('DB_LOGIN','kvs');\ndefine('DB_PASS',%s);\ndefine('DB_DEVICE','oldsite');\n" \
            "$refused" > "$TMP_ROOT/parse-refused/admin/include/setup_db.php"
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/parse-refused" &&
            fail "a double quoted password PHP would expand must be refused: $refused"
        grep -q "DB_PASS .*single quotes" "$err" || fail "the refusal must name the define and the remedy: $(cat "$err")"
        grep -Fq "Qz9Kq" "$err" && fail "the refusal must not show the password: $(cat "$err")"
        grep -q "MYSQL_PWD" "$STUB_LOG" && fail "no client may run with a refused password: $(cat "$STUB_LOG")"
        rm -rf "$TMP_ROOT/parse-refused"
    done

    pass "setup_db.php parsing ignores comments and accepts PHP define forms"
}

test_an_unreachable_database_is_reported_without_stopping_detect() {
    local site="$TMP_ROOT/unreachable-site"
    local out="$TMP_ROOT/unreachable.out"
    local err="$TMP_ROOT/unreachable.err"
    local status=0
    local message

    make_site "$site"
    export STUB_DB_FAIL=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || status=$?
    [ "$status" -eq 0 ] || fail "detect must still exit 0 when the database is unreachable, got $status"
    assert_key "$out" db_ok no
    message=$(detect_value "$out" db_error) || fail "db_error must be printed"
    case $message in
        *2002*) ;;
        *) fail "db_error must carry the client message, got '$message'" ;;
    esac
    case $message in
        *$'\n'*) fail "db_error must stay on one line" ;;
    esac

    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || status=$?
    [ "$status" -eq 3 ] || fail "dump must exit 3 when the database is unreachable, got $status"
    [ ! -s "$out" ] || fail "a failed dump must print nothing on stdout"
    unset STUB_DB_FAIL
    pass "an unreachable database is reported without stopping detect"
}

test_the_dump_uses_the_compressor_that_is_installed() {
    local site="$TMP_ROOT/compressor-site"
    local out="$TMP_ROOT/compressor.out"
    local err="$TMP_ROOT/compressor.err"
    local plain

    make_site "$site"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    [ -s "$out" ] || fail "the dump must land on stdout"
    plain=$(gzip -dc < "$out") || fail "without zstd the dump must be gzip compressed"
    grep -Fq 'CREATE TABLE `ktvs_options`' <<< "$plain" || fail "the dump must carry the tables"
    grep -Fq -- '-- Dump completed' <<< "$plain" || fail "the dump must carry the completion line"
    argv_lines | grep -F -- '[--single-transaction]' >/dev/null || fail "the dump needs --single-transaction"
    argv_lines | grep -F -- '[--no-autocommit]' >/dev/null || fail "the dump must batch INSERT statements during replay"
    argv_lines | grep -F -- '[--extended-insert]' >/dev/null || fail "system options must not disable grouped INSERT statements"
    argv_lines | grep -F -- '[--disable-keys]' >/dev/null || fail "the dump must defer non-unique MyISAM index maintenance"
    argv_lines | grep -F -- '[--net-buffer-length=1048576]' >/dev/null || fail "system options must not shrink the INSERT statement buffer"
    argv_lines | grep -F -- '[--opt]' >/dev/null && fail "the grouped options must not override the selected locking mode"
    argv_lines | grep -F -- '[--quick]' >/dev/null || fail "the dump needs --quick"
    argv_lines | grep -F -- '[--hex-blob]' >/dev/null || fail "the dump needs --hex-blob"
    argv_lines | grep -F -- '[--triggers]' >/dev/null || fail "the dump needs --triggers"
    argv_lines | grep -F -- '[--default-character-set=utf8mb4]' >/dev/null || fail "the dump needs the utf8mb4 charset"
    argv_lines | grep -F -- '[--no-tablespaces]' >/dev/null || fail "the dump needs --no-tablespaces"
    argv_lines | grep -F -- '[--max-allowed-packet=512M]' >/dev/null || fail "the dump needs a large packet size"
    argv_lines | grep -F -- '[oldsite]' >/dev/null || fail "the database name must be the last argument"
    argv_lines | grep -F -- '[--routines]' >/dev/null && fail "--routines must not be used"
    argv_lines | grep -F -- '[--databases]' >/dev/null && fail "--databases must not be used"
    grep -Fq "env: MYSQL_PWD=[$REAL_PASSWORD]" "$STUB_LOG" || fail "the dump tool must get the password from the environment"
    # A password in root's .my.cnf beats MYSQL_PWD, so the clients must not
    # see the caller's home nor MYSQL_HOME (case 1045 on a box with .my.cnf).
    grep -Fq "mariadb-dump env: HOME=[/nonexistent] MYSQL_HOME=[]" "$STUB_LOG" ||
        fail "the dump tool must run without the user option files (HOME, MYSQL_HOME)"
    grep -Fq "mariadb env: HOME=[/nonexistent] MYSQL_HOME=[]" "$STUB_LOG" ||
        fail "the probe must run without the user option files (HOME, MYSQL_HOME)"
    argv_lines | grep -F "$REAL_PASSWORD" >/dev/null && fail "the password must never appear in the dump argv"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" compressor gzip

    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" compressor zstd
    assert_key "$out" rsync yes
    assert_key "$out" rsync_version 3.0.9

    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- 'zstd argv: [-T0] [-3] [-q] [-c]' >/dev/null ||
        fail "zstd must be called with the streaming options: $(argv_lines)"
    grep -Fq -- '-- Dump completed' "$out" || fail "the stub compressor passes the dump through unchanged"

    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --gzip detect "$site" || fail "detect must succeed"
    assert_key "$out" compressor gzip

    # zstd 1.1.2 (Debian 9) has no -T option: it prints its usage, exits 1
    # and the dump pipeline leaves a truncated file.
    mkdir -p "$TMP_ROOT/bin-old-zstd"
    cat > "$TMP_ROOT/bin-old-zstd/zstd" <<'EOF'
#!/bin/bash
{
    printf 'zstd argv:%s\n' "$(printf ' [%s]' "$@")"
} >> "${STUB_LOG:-/dev/null}"
for arg in "$@"; do
    if [ "$arg" = -T0 ]; then
        echo "Usage: zstd [args] [FILE(s)] [-o file]" >&2
        exit 1
    fi
done
exec cat
EOF
    chmod +x "$TMP_ROOT/bin-old-zstd/zstd"
    run_export "$TMP_ROOT/bin-old-zstd:$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" ||
        fail "the dump must succeed with a zstd that has no -T option: $(cat "$err")"
    argv_lines | grep -F -- 'zstd argv: [-3] [-q] [-c]' >/dev/null ||
        fail "a zstd without -T must compress on one thread: $(argv_lines)"
    grep -Fq -- '-- Dump completed' "$out" || fail "the dump must pass through the one-thread zstd"
    pass "the dump uses the compressor that is installed"
}

test_a_server_without_utf8mb4_is_dumped_as_utf8() {
    local site="$TMP_ROOT/utf8-site"
    local out="$TMP_ROOT/utf8.out"
    local err="$TMP_ROOT/utf8.err"

    make_site "$site"
    # The stock MySQL 5.1 of CentOS 6 has no utf8mb4, and its mysqldump stops
    # on the name: "Character set 'utf8mb4' is not a compiled character set".
    STUB_UTF8MB4=0 run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" ||
        fail "the dump must succeed on a server without utf8mb4: $(cat "$err")"
    argv_lines | grep -F -- '[--default-character-set=utf8]' >/dev/null ||
        fail "a server without utf8mb4 must be dumped as utf8: $(argv_lines)"
    grep -q "no utf8mb4" "$err" || fail "the utf8 fallback must be announced: $(cat "$err")"
    STUB_UTF8MB4=0 run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" db_utf8mb4 no

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" db_utf8mb4 yes
    pass "a server without utf8mb4 is dumped as utf8"
}

test_native_format_selection_and_bundle_integrity() {
    local site="$TMP_ROOT/native-site" out="$TMP_ROOT/native.out" err="$TMP_ROOT/native.err"
    local native_bin="$TMP_ROOT/native-bin" extracted="$TMP_ROOT/native-extracted"
    local test_uid test_gid category

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "auto detection must succeed with an older dump tool"
    assert_key "$out" db_dump_format sql
    grep -q 'does not support --dir' "$out" || fail "SQL fallback must name the missing capability"
    if run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format directory dump "$site"; then
        fail "forced native export must refuse an older dump client"
    fi
    [ ! -s "$out" ] || fail "a refused native export must not emit a partial stream"

    # The fixture process represents the mysql OS user, without changing
    # accounts or filesystem ownership on the machine running this test.
    mkdir "$native_bin" "$extracted"
    test_uid=$(id -u)
    test_gid=$(id -g)
    cat > "$native_bin/id" <<EOF
#!/bin/bash
case \$1 in
    -u)
        if [ "\${2:-}" = mysql ]; then printf '%s\\n' '$test_uid'
        else printf '%s\\n' "\${STUB_NATIVE_OWNER_UID:-$test_uid}"; fi
        ;;
    -g) printf '%s\\n' '$test_gid' ;;
    *) exit 1 ;;
esac
EOF
    cat > "$native_bin/chown" <<'EOF'
#!/bin/bash
printf 'chown argv:%s\n' "$*" >> "$STUB_LOG"
EOF
    # Every read of the staged files by a checksum pass shows in the log.
    cat > "$native_bin/sha256sum" <<EOF
#!/bin/bash
printf 'sha256sum argv:%s\n' "\$(printf ' [%s]' "\$@")" >> "\$STUB_LOG"
exec "$(command -v sha256sum)" "\$@"
EOF
    chmod +x "$native_bin/id" "$native_bin/chown" "$native_bin/sha256sum"
    export STUB_NATIVE_CAPABLE=yes
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "native prerequisites must be checked: $(cat "$err")"
    assert_key "$out" db_dump_format directory
    # A tar that cannot hand members to a command cannot checksum the bundle
    # while it streams: auto keeps the SQL format and says why.
    mkdir "$TMP_ROOT/plain-tar-bin"
    cat > "$TMP_ROOT/plain-tar-bin/tar" <<EOF
#!/bin/bash
[ "\${1:-}" != --help ] || { echo 'Usage: tar [options]'; exit 0; }
exec "$(command -v tar)" "\$@"
EOF
    chmod +x "$TMP_ROOT/plain-tar-bin/tar"
    run_export "$TMP_ROOT/plain-tar-bin:$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "detect must succeed without GNU tar: $(cat "$err")"
    assert_key "$out" db_dump_format sql
    grep -q 'GNU tar' "$out" || fail "the fallback must name the tools the native stream needs"
    # Each of those tools is required, not just one of them.
    cp -a "$MIN_BIN" "$TMP_ROOT/no-mkfifo-bin"
    rm "$TMP_ROOT/no-mkfifo-bin/mkfifo"
    run_export "$native_bin:$STUB_BIN:$TMP_ROOT/no-mkfifo-bin" "$out" "$err" detect "$site" ||
        fail "detect must succeed without mkfifo: $(cat "$err")"
    assert_key "$out" db_dump_format sql
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip dump "$site" ||
        fail "native export must produce a bundle: $(cat "$err")"
    tar -xzf "$out" -C "$extracted"
    (cd "$extracted" && sha256sum -c SHA256SUMS >/dev/null) || fail "native checksums must verify after extraction"
    # The staged export is read once, by the archive: the checksums come from
    # the stream (one sha256sum on stdin per member) and close the archive.
    [ "$(argv_lines | grep -c '^sha256sum argv:')" -eq 3 ] || fail "each bundle member must be hashed once: $(argv_lines | grep sha256sum)"
    argv_lines | grep '^sha256sum argv:' | grep -vFx 'sha256sum argv: []' >/dev/null &&
        fail "the staged files must not be read by a separate checksum pass: $(argv_lines | grep sha256sum)"
    [ "$(tar -tzf "$out" | tail -n 1)" = SHA256SUMS ] || fail "SHA256SUMS must close the streamed bundle: $(tar -tzf "$out")"
    assert_key "$extracted/kvs-native-export.manifest" format 2
    assert_key "$extracted/kvs-native-export.manifest" complete yes
    assert_key "$extracted/kvs-native-export.manifest" source_database oldsite
    assert_key "$extracted/kvs-native-export.manifest" tables 1
    [ -f "$extracted/data/ktvs_options.sql" ] && [ -f "$extracted/data/ktvs_options.txt" ] || fail "native data must use the flat bundle layout"
    argv_lines | grep -F '[--parallel=0]' >/dev/null || fail "native source reads must share one consistent connection"
    argv_lines | grep -F 'mariadb-dump argv: [--no-defaults]' >/dev/null || fail "native exports must not inherit filtering or formatting options"
    grep -Fq '[--socket=/tmp/fixture.sock]' "$STUB_LOG" || fail "native exports must preserve the resolved local socket"
    argv_lines | grep -F '[--default-character-set=binary]' >/dev/null || fail "native data must preserve original character bytes"
    # A member the stream could not hash would leave an empty digest: the
    # export fails instead of shipping checksums the import rejects.
    mkdir "$TMP_ROOT/broken-hash-bin"
    cat > "$TMP_ROOT/broken-hash-bin/sha256sum" <<EOF
#!/bin/bash
[ "\$#" -eq 0 ] || exec "$(command -v sha256sum)" "\$@"
cat > /dev/null
exit 1
EOF
    chmod +x "$TMP_ROOT/broken-hash-bin/sha256sum"
    if run_export "$TMP_ROOT/broken-hash-bin:$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip dump "$site"; then
        fail "a member that could not be hashed must stop the native export"
    fi
    grep -q 'could not be checksummed' "$err" || fail "the failed hash must be reported: $(cat "$err")"

    make_site "$TMP_ROOT/native-domain-site" https://source.example localhost
    sed -i 's/oldsite/source-site.example/' "$TMP_ROOT/native-domain-site/admin/include/setup_db.php"
    export STUB_NATIVE_DATABASE_DIRECTORY=source@002dsite@002eexample
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip dump "$TMP_ROOT/native-domain-site" ||
        fail "native export must accept MariaDB-encoded database directory names: $(cat "$err")"
    tar -xOf "$out" kvs-native-export.manifest > "$extracted/domain.manifest"
    assert_key "$extracted/domain.manifest" source_database source-site.example
    unset STUB_NATIVE_DATABASE_DIRECTORY

    export STUB_NATIVE_SECONDARY_AI_COLUMN='unsupported column'
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail 'native compatibility inspection failed'
    assert_key "$out" db_dump_format sql
    grep -Fq 'unsupported_identifiers=1' "$out" || fail 'secondary AUTO_INCREMENT mappings must be checked before export'
    unset STUB_NATIVE_SECONDARY_AI_COLUMN

    export STUB_NATIVE_GENERATED=5 STUB_NATIVE_LOCAL_FKS=17
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" ||
        fail "generated columns and internal foreign keys must retain native export: $(cat "$err")"
    assert_key "$out" db_dump_format directory
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip dump "$site" ||
        fail "supported extended schema metadata must allow native export: $(cat "$err")"
    tar -xOf "$out" kvs-native-export.manifest > "$extracted/extended.manifest"
    assert_key "$extracted/extended.manifest" format 2
    argv_lines | grep -F '[--single-transaction]' >/dev/null || fail "extended native schemas must keep one source transaction"
    argv_lines | grep -F '[--parallel=0]' >/dev/null || fail "extended native schemas must not split source snapshots"
    unset STUB_NATIVE_GENERATED STUB_NATIVE_LOCAL_FKS

    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip -y \
        -o "$TMP_ROOT/native-archive.tar" archive "$site" || fail "native data must also work inside a full archive: $(cat "$err")"
    tar -xOf "$TMP_ROOT/native-archive.tar" kvs-export.manifest > "$extracted/outer.manifest"
    assert_key "$extracted/outer.manifest" dump database.mariadb.tar.gz
    assert_key "$extracted/outer.manifest" db_dump_format directory
    tar -xOf "$TMP_ROOT/native-archive.tar" database.mariadb.tar.gz | tar -tzf - >/dev/null || fail "the archived native payload must be readable"

    make_site "$TMP_ROOT/native-tcp-site" https://tcp.example.com localhost:3307
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$TMP_ROOT/native-tcp-site" ||
        fail "an explicit local TCP connection must be preserved: $(cat "$err")"
    grep -Fq '[--protocol=tcp] [-h] [localhost] [-P] [3307]' "$STUB_LOG" || fail "native export must preserve the configured TCP endpoint"
    grep -Fq '[--socket=' "$STUB_LOG" && fail "native export must not replace a TCP endpoint with a socket"

    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=sql detect "$site" || fail "explicit SQL format must stay available"
    assert_key "$out" db_dump_format sql
    argv_lines | grep -F 'INTO OUTFILE' >/dev/null && fail "explicit SQL format must not probe native filesystem access"

    export STUB_NATIVE_FILE_ACCESS=no
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "auto must fall back without FILE access"
    assert_key "$out" db_dump_format sql
    grep -q 'FILE access' "$out" || fail "the fallback must explain unavailable FILE access"
    export STUB_NATIVE_OWNER_UID=0 STUB_NATIVE_ROOT_ACCESS=yes
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory --gzip dump "$site" ||
        fail "root socket access must support native export without granting FILE to the site: $(cat "$err")"
    grep -Fq '[--protocol=socket] [--socket=/tmp/fixture.sock] [-u] [root] [--skip-password] [oldsite]' "$STUB_LOG" ||
        fail "the dump must use the verified native root socket connection"
    grep -Fq 'mariadb-dump env: MYSQL_PWD=[]' "$STUB_LOG" || fail "root dumps must not inherit the site password"
    argv_lines | grep -E 'GRANT |ALTER USER' >/dev/null && fail "native exports must not change grants or authentication"

    export STUB_NATIVE_ROOT_INSTANCE=another-instance
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "root socket access must refuse a different instance"
    fi
    grep -Fq 'metadata differs' "$err" || fail "instance mismatch must be diagnosed"
    [ ! -s "$out" ] || fail "an instance mismatch must not stream data"
    unset STUB_NATIVE_ROOT_INSTANCE
    export STUB_NATIVE_ROOT_HIDDEN_TRIGGERS=1
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "root must not export objects missing from site metadata"
    fi
    grep -Fq 'metadata differs' "$err" || fail "root schema visibility mismatch must be diagnosed"
    unset STUB_NATIVE_ROOT_HIDDEN_TRIGGERS

    export STUB_NATIVE_PARTIAL_PROBE=yes
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "a failed partial probe must stop native export"
    fi
    grep -Fq 'No space left on device' "$err" || fail "a root retry must not mask the original failure"
    grep -Fq 'File already exists' "$err" || fail "a failed root retry must retain its own diagnostic"
    unset STUB_NATIVE_PARTIAL_PROBE

    export STUB_NATIVE_ROOT_ACCESS=no
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "forced native export must fail when neither account can export"
    fi
    grep -Fq 'ERROR 1045' "$err" || fail "native failures must retain the database error"
    grep -Fq 'local root socket login failed' "$err" || fail "unavailable root authentication must be explicit"
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --gzip dump "$site" || fail "auto must preserve SQL fallback with the site account"
    argv_lines | grep -F 'mariadb-dump argv:' | grep -F '[-u] [kvs]' >/dev/null || fail "SQL fallback must retain the original site account"
    grep -Fq "mariadb-dump env: MYSQL_PWD=[$REAL_PASSWORD]" "$STUB_LOG" || fail "SQL fallback must retain the original site password"
    unset STUB_NATIVE_OWNER_UID STUB_NATIVE_ROOT_ACCESS
    unset STUB_NATIVE_FILE_ACCESS

    mkdir "$TMP_ROOT/native-datadir" "$TMP_ROOT/native-allowed"
    STUB_NATIVE_DATADIR_HEX=$(printf '%s' "$TMP_ROOT/native-datadir" | od -An -tx1 | tr -d ' \n')
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory detect "$site" || fail "native export must use the actual datadir"
    argv_lines | grep -F "$TMP_ROOT/native-datadir/.kvs-native-export." >/dev/null || fail "the native probe must avoid the general TMPDIR"
    export STUB_NATIVE_DIRECTORY_HEX
    STUB_NATIVE_DIRECTORY_HEX=$(printf '%s' "$TMP_ROOT/native-allowed" | od -An -tx1 | tr -d ' \n')
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory detect "$site" || fail "secure_file_priv must remain supported"
    argv_lines | grep -F "$TMP_ROOT/native-allowed/.kvs-native-export." >/dev/null || fail "secure_file_priv must take precedence over datadir"
    unset STUB_NATIVE_DIRECTORY_HEX

    export STUB_NATIVE_PROBE_ERROR="ERROR 1 (HY000): Can't create/write to file (Errcode: 13 Permission denied); $REAL_PASSWORD"
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "native export must refuse a server filesystem write failure"
    fi
    grep -Fq 'Permission denied' "$err" || fail "filesystem failures must retain the precise cause"
    grep -Fq "$REAL_PASSWORD" "$err" && fail "native diagnostics must redact credentials"
    unset STUB_NATIVE_PROBE_ERROR
    export STUB_NATIVE_PROBE_INVISIBLE=yes
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "server-only files must not pass the shared-directory check"
    fi
    grep -Fq 'exporter cannot read' "$err" || fail "namespace mismatch must be distinct from FILE denial"
    unset STUB_NATIVE_PROBE_INVISIBLE
    STUB_NATIVE_DATADIR_HEX=$(printf '%s' "$TMP_ROOT" | od -An -tx1 | tr -d ' \n')
    export STUB_NATIVE_TRIGGERS=1
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "auto must preserve unsupported schema with SQL format"
    assert_key "$out" db_dump_format sql
    assert_key "$out" db_directory_reason 'SQL format required by source schema: triggers=1'
    argv_lines | grep -F 'INTO OUTFILE' >/dev/null && fail "unsupported schemas must not start native filesystem probes"
    unset STUB_NATIVE_TRIGGERS
    export STUB_NATIVE_EXTERNAL_FKS=2 STUB_NATIVE_ROUTINES=1
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "multiple unsupported schema kinds must retain SQL fallback"
    assert_key "$out" db_directory_reason 'SQL format required by source schema: external_foreign_keys=2, routines=1'
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
        fail "explicit native export must not bypass unsupported schema checks"
    fi
    [ ! -s "$out" ] || fail "a schema refusal must not emit an incomplete dump"
    unset STUB_NATIVE_EXTERNAL_FKS STUB_NATIVE_ROUTINES

    export STUB_NATIVE_INVISIBLE=1 STUB_NATIVE_GENERATED=5 STUB_NATIVE_LOCAL_FKS=17
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "invisible columns must retain SQL fallback"
    assert_key "$out" db_dump_format sql
    assert_key "$out" db_directory_reason 'SQL format required by source schema: invisible_columns=1'
    unset STUB_NATIVE_INVISIBLE STUB_NATIVE_GENERATED STUB_NATIVE_LOCAL_FKS

    export STUB_NATIVE_GENERATED=5 STUB_NATIVE_LOCAL_FKS=17
    for category in GENERATED_TABLE_COLUMN FK_CONSTRAINT FK_COLUMN FK_REF_COLUMN; do
        export "STUB_NATIVE_$category=not-supported"
        run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "unsupported $category metadata must fall back before dumping"
        assert_key "$out" db_dump_format sql
        assert_key "$out" db_directory_reason 'SQL format required by source schema: unsupported_identifiers=1'
        argv_lines | grep -F 'INTO OUTFILE' >/dev/null && fail "unsupported identifiers must be rejected before filesystem probes"
        if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format=directory dump "$site"; then
            fail "explicit native export must refuse unsupported $category identifiers"
        fi
        [ ! -s "$out" ] || fail "unsupported identifiers must not emit an incomplete dump"
        unset "STUB_NATIVE_$category"
    done
    unset STUB_NATIVE_GENERATED STUB_NATIVE_LOCAL_FKS

    export STUB_NATIVE_NONSTANDARD=1 STUB_NATIVE_EVENTS=1
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "unsupported table kinds and events must retain SQL fallback"
    assert_key "$out" db_dump_format sql
    assert_key "$out" db_directory_reason 'SQL format required by source schema: events=1, nonstandard_tables=1'
    unset STUB_NATIVE_NONSTANDARD STUB_NATIVE_EVENTS

    export STUB_NATIVE_UNSUPPORTED=invalid
    run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "an invalid schema count must fall back safely"
    assert_key "$out" db_dump_format sql
    assert_key "$out" db_directory_reason 'the source schema compatibility counts could not be verified'
    unset STUB_NATIVE_UNSUPPORTED

    export STUB_NATIVE_DUMP_FAIL=yes
    if run_export "$native_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format directory dump "$site"; then
        fail "a failed native dump must not appear successful"
    fi
    [ ! -s "$out" ] || fail "the native dump must finish before streaming starts"
    unset STUB_NATIVE_DUMP_FAIL STUB_NATIVE_CAPABLE
    [ -z "$(find "$TMP_ROOT" -name '.kvs-native-export.*' -print -quit)" ] || fail "private native staging must be removed after success and failure"
    pass "native selection validates prerequisites and streams only a complete checksummed bundle"
}

test_column_statistics_is_passed_only_to_a_tool_that_knows_it() {
    local site="$TMP_ROOT/column-site"
    local out="$TMP_ROOT/column.out"
    local err="$TMP_ROOT/column.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--column-statistics=0]' >/dev/null &&
        fail "a tool without column statistics must not be given the option"

    export STUB_DUMP_COLUMN_STATISTICS=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--column-statistics=0]' >/dev/null ||
        fail "a tool that advertises column statistics must be told to skip them"
    unset STUB_DUMP_COLUMN_STATISTICS
    pass "column statistics is passed only to a tool that knows it"
}

test_gtid_state_is_left_out_by_a_tool_that_records_it() {
    local site="$TMP_ROOT/gtid-site"
    local out="$TMP_ROOT/gtid.out"
    local err="$TMP_ROOT/gtid.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--set-gtid-purged=OFF]' >/dev/null &&
        fail "a tool without the GTID option must not be given it"

    export STUB_DUMP_GTID=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--set-gtid-purged=OFF]' >/dev/null ||
        fail "a tool that records the GTID state must be told not to"
    unset STUB_DUMP_GTID
    pass "GTID state is left out by a tool that records it"
}

test_non_transactional_tables_switch_the_dump_to_table_locks() {
    local site="$TMP_ROOT/engine-site"
    local out="$TMP_ROOT/engine.out"
    local err="$TMP_ROOT/engine.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" db_non_transactional 0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--single-transaction]' >/dev/null || fail "InnoDB tables are dumped in one transaction"
    argv_lines | grep -F -- '[--lock-tables]' >/dev/null && fail "no table lock when every table is transactional"

    export STUB_NON_TRANSACTIONAL=3
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must succeed"
    assert_key "$out" db_non_transactional 3
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed"
    argv_lines | grep -F -- '[--lock-tables]' >/dev/null || fail "MyISAM or Aria tables need a table lock"
    argv_lines | grep -F -- '[--single-transaction]' >/dev/null && fail "the transaction option is useless with a table lock"
    grep -q '3 tables use MyISAM or Aria' "$err" || fail "the lock must be announced"
    unset STUB_NON_TRANSACTIONAL
    pass "non transactional tables switch the dump to table locks"
}

test_inherited_dump_options_do_not_change_what_is_restored() {
    local site="$TMP_ROOT/inherited-site"
    local out="$TMP_ROOT/inherited.out"
    local err="$TMP_ROOT/inherited.err"
    local option pass count

    make_site "$site"
    # A [mysqldump] section of the old server is read before the command
    # line: skip-opt there drops AUTO_INCREMENT and the engines, no-data the
    # rows, skip-comments the completion line. Every pass answers them all.
    export STUB_NON_TRANSACTIONAL=1 STUB_VIEWS=ktvs_stats_view
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed: $(cat "$err")"
    count=0
    while IFS= read -r pass; do
        count=$((count + 1))
        for option in create-options set-charset quote-names add-drop-table comments tz-utc skip-no-data skip-no-create-info; do
            [[ "$pass" == *"[--$option]"* ]] || fail "an inherited dump option is not overridden by --$option: $pass"
        done
    done < <(dump_argv)
    [ "$count" = 2 ] || fail "the tables and the views are two passes, got $count"
    unset STUB_NON_TRANSACTIONAL STUB_VIEWS
    pass "inherited dump options do not change what is restored"
}

test_an_inherited_transaction_does_not_turn_the_table_lock_off() {
    local site="$TMP_ROOT/inherited-lock-site"
    local out="$TMP_ROOT/inherited-lock.out"
    local err="$TMP_ROOT/inherited-lock.err"

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed: $(cat "$err")"
    dump_argv | grep -F -- '[--skip-single-transaction]' > /dev/null && fail "InnoDB tables keep their transaction"
    # The dump tools drop --lock-tables when single-transaction is on, and
    # a [mysqldump] section often turns it on.
    export STUB_NON_TRANSACTIONAL=1
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must succeed: $(cat "$err")"
    dump_argv | grep -F -- '[--lock-tables]' | grep -F -- '[--skip-single-transaction]' > /dev/null ||
        fail "an inherited single-transaction must not turn the table lock off: $(dump_argv)"
    unset STUB_NON_TRANSACTIONAL
    pass "an inherited single-transaction does not turn the table lock off"
}

dump_argv() {
    grep -- '^mariadb-dump argv:' "$STUB_LOG" | grep -Fv -- '[--help]' || true
}

test_stored_routines_and_events_travel_with_the_dump() {
    local site="$TMP_ROOT/routines-site"
    local out="$TMP_ROOT/routines.out"
    local err="$TMP_ROOT/routines.err"
    local archive="$TMP_ROOT/routines.tar"
    local format status

    make_site "$site"
    # None: neither option, since the dump tool needs the EVENT privilege
    # even to find no event.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "a database without routines must dump"
    [ -n "$(dump_argv)" ] || fail "the dump tool must run"
    dump_argv | grep -F -- '[--routines]' >/dev/null && fail "no --routines without stored routines: $(dump_argv)"
    dump_argv | grep -F -- '[--events]' >/dev/null && fail "no --events without events: $(dump_argv)"

    export STUB_ROUTINES=2 STUB_EVENTS=1
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "routines the account can read must dump: $(cat "$err")"
    dump_argv | grep -F -- '[--routines]' >/dev/null || fail "stored routines must travel with the dump: $(dump_argv)"
    dump_argv | grep -F -- '[--events]' >/dev/null || fail "events must travel with the dump: $(dump_argv)"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --dump-only --output "$archive" ||
        fail "the archive command must dump routines too: $(cat "$err")"
    dump_argv | grep -F -- '[--routines] [--events]' >/dev/null || fail "the archive dump must carry routines and events: $(dump_argv)"
    rm -f "$archive"

    export STUB_ROUTINES=0 STUB_EVENTS=1
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "events alone must dump"
    dump_argv | grep -F -- '[--events]' >/dev/null || fail "events alone must travel: $(dump_argv)"
    dump_argv | grep -F -- '[--routines]' >/dev/null && fail "no --routines for events alone: $(dump_argv)"

    # A routine another account defined, whose body this one may not read:
    # the dump tool would stop on it, and leaving it out would break what
    # calls it on the new server.
    export STUB_ROUTINES=3 STUB_ROUTINES_UNREADABLE=1 STUB_EVENTS=0
    for format in auto sql; do
        status=0
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" --database-format "$format" || status=$?
        [ "$status" = 3 ] || fail "an unreadable routine must stop the dump with status 3, got $status"
        [ ! -s "$out" ] || fail "the refusal must not stream a partial dump"
        [ -z "$(dump_argv)" ] || fail "the dump tool must not run: $(dump_argv)"
        grep -Fq '1 of the 3 stored routines of oldsite' "$err" || fail "the refusal must count the routines: $(cat "$err")"
        grep -Fq 'mysql.proc' "$err" || fail "the refusal must say how to give access: $(cat "$err")"
        status=0
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --output "$archive" --database-format "$format" || status=$?
        [ "$status" = 3 ] || fail "an unreadable routine must stop the archive with status 3, got $status"
        [ ! -e "$archive" ] || fail "the refusal must not create an archive"
    done
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must still report the site"
    assert_key "$out" db_ok yes

    unset STUB_ROUTINES STUB_ROUTINES_UNREADABLE STUB_EVENTS
    pass "stored routines and events travel with the dump"
}

# A server that cannot list one kind of object still exports, without
# that kind and with a warning naming the server's error and the remedy,
# as it did before the dump carried routines and events.
test_routines_or_events_the_server_cannot_list_stay_behind_with_a_warning() {
    local site="$TMP_ROOT/unlisted-site"
    local out="$TMP_ROOT/unlisted.out"
    local err="$TMP_ROOT/unlisted.err"
    local archive="$TMP_ROOT/unlisted.tar"
    local command

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "a database without routines must dump"
    grep -Fq 'could not be listed' "$err" && fail "nothing to warn about when both kinds are listed: $(cat "$err")"

    # mysql.proc older than the server: error 1805. The events still travel.
    export STUB_ROUTINES_ERROR='ERROR 1805 (HY000) at line 1: Column count of mysql.proc is wrong. Expected 21, found 20. The table is probably corrupted' STUB_EVENTS=1
    for command in dump archive; do
        rm -f "$archive"
        if [ "$command" = dump ]; then
            run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "an unlistable routine kind must not stop the dump: $(cat "$err")"
        else
            run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --dump-only --output "$archive" ||
                fail "an unlistable routine kind must not stop the archive: $(cat "$err")"
        fi
        dump_argv | grep -F -- '[--routines]' >/dev/null && fail "$command: no --routines when they cannot be listed: $(dump_argv)"
        dump_argv | grep -F -- '[--events]' >/dev/null || fail "$command: the events must still travel: $(dump_argv)"
        grep -Fq 'WARNING: the stored routines of oldsite could not be listed (ERROR 1805 (HY000) at line 1: Column count of mysql.proc is wrong' "$err" ||
            fail "$command: the warning must name the routines and the server error: $(cat "$err")"
        grep -Fq 'run mysql_upgrade (mariadb-upgrade on MariaDB 10.4 and later)' "$err" || fail "$command: the warning must give the remedy: $(cat "$err")"
    done
    rm -f "$archive"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must still report the site"
    assert_key "$out" db_ok yes

    # The event scheduler started DISABLED (or turned off at start by an
    # old mysql.event): error 1577 even to list events. The note a newer
    # client writes first is not taken for the error.
    unset STUB_ROUTINES_ERROR
    export STUB_ROUTINES=2 STUB_EVENTS=0 STUB_EVENTS_ERROR=$'WARNING: option --ssl-verify-server-cert is disabled, because of an insecure passwordless login.\nERROR 1577 (HY000) at line 1: Cannot proceed, because event scheduler is disabled'
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "an unlistable event kind must not stop the dump: $(cat "$err")"
    dump_argv | grep -F -- '[--events]' >/dev/null && fail "no --events when they cannot be listed: $(dump_argv)"
    dump_argv | grep -F -- '[--routines]' >/dev/null || fail "the routines must still travel: $(dump_argv)"
    grep -Fq 'WARNING: the events of oldsite could not be listed (ERROR 1577 (HY000) at line 1: Cannot proceed, because event scheduler is disabled), so the dump carries none' "$err" ||
        fail "the warning must name the events and the server error: $(cat "$err")"
    grep -Fq 'start this server with event_scheduler=OFF or ON instead of DISABLED' "$err" || fail "the warning must give the remedy: $(cat "$err")"

    # An account without the EVENT privilege sees no event at all: SHOW
    # EVENTS, which the dump tool runs too, refuses it.
    export STUB_EVENTS_ERROR="ERROR 1044 (42000) at line 1: Access denied for user 'kvs'@'localhost' to database 'oldsite'"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "an account without EVENT must still dump: $(cat "$err")"
    dump_argv | grep -F -- '[--events]' >/dev/null && fail "no --events without the EVENT privilege: $(dump_argv)"
    dump_argv | grep -F -- '[--routines]' >/dev/null || fail "the routines must still travel without the EVENT privilege: $(dump_argv)"
    grep -Fq 'give kvs the EVENT privilege on oldsite' "$err" || fail "the warning must name the missing privilege: $(cat "$err")"

    # A routine count that does not read as numbers is not taken as none.
    unset STUB_EVENTS_ERROR
    export STUB_ROUTINES=two STUB_EVENTS=1
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "an unreadable count must not stop the dump: $(cat "$err")"
    dump_argv | grep -F -- '[--routines]' >/dev/null && fail "no --routines from an unreadable count: $(dump_argv)"
    dump_argv | grep -F -- '[--events]' >/dev/null || fail "the events must still travel with an unreadable routine count: $(dump_argv)"
    grep -Fq 'the stored routines of oldsite could not be listed (the routine count came back unreadable)' "$err" ||
        fail "an unreadable count must be reported: $(cat "$err")"
    unset STUB_ROUTINES STUB_EVENTS
    pass "routines or events the server cannot list stay behind with a warning"
}

test_views_are_dumped_apart_when_the_tables_are_locked() {
    local site="$TMP_ROOT/views-site"
    local out="$TMP_ROOT/views.out"
    local err="$TMP_ROOT/views.err"
    local archive="$TMP_ROOT/views.sql.gz"
    local odd=$'ktvs_odd name \xc3\xa9'
    local passes first second

    make_site "$site"
    export STUB_VIEWS="$odd"$'\nktvs_stats_view'
    # InnoDB alone: the transaction covers the views, nothing changes.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "an InnoDB dump with views must succeed"
    [ "$(dump_argv | wc -l)" = 1 ] || fail "InnoDB tables need one pass: $(dump_argv)"
    dump_argv | grep -F -- '[--ignore-table=' >/dev/null && fail "no view is left out of a transaction: $(dump_argv)"
    grep -Fq "table_type = 'VIEW'" "$STUB_LOG" && fail "the views need no listing without a table lock"

    # MyISAM: the locked pass leaves the views out, the second writes them
    # unlocked with the same layout and nothing else.
    export STUB_NON_TRANSACTIONAL=1 STUB_ROUTINES=1 STUB_EVENTS=1
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "a locked dump with views must succeed: $(cat "$err")"
    passes=$(dump_argv)
    [ "$(printf '%s\n' "$passes" | wc -l)" = 2 ] || fail "views under a table lock need a second pass: $passes"
    first=$(printf '%s\n' "$passes" | sed -n 1p)
    second=$(printf '%s\n' "$passes" | sed -n 2p)
    [[ "$first" == *'[--lock-tables]'* ]] || fail "the tables stay locked: $first"
    [[ "$first" == *"[--ignore-table=oldsite.$odd] [--ignore-table=oldsite.ktvs_stats_view]"* ]] ||
        fail "the locked pass must leave every view out, by its exact name: $first"
    [[ "$first" == *'[--routines] [--events] [-u] [kvs] [oldsite]' ]] || fail "routines and events stay in the locked pass: $first"
    [[ "$second" == *'[--skip-lock-tables] [--quick]'* && "$second" != *'[--lock-tables]'* ]] ||
        fail "the view pass must take no lock: $second"
    [[ "$second" == *'[--hex-blob]'* && "$second" == *'[--max-allowed-packet=512M]'* ]] ||
        fail "the view pass keeps the layout options: $second"
    [[ "$second" != *'[--routines]'* && "$second" != *'[--events]'* && "$second" != *'[--ignore-table='* ]] ||
        fail "the view pass writes the views alone: $second"
    [[ "$second" == *"[-u] [kvs] [oldsite] [$odd] [ktvs_stats_view]" ]] || fail "the view pass must name every view: $second"
    [ "$(gzip -dc < "$out" | grep -c -- '-- Dump completed')" = 2 ] || fail "both passes must reach the dump"

    # MyISAM without views: one locked pass, as before.
    export STUB_VIEWS=''
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" || fail "a locked dump without views must succeed"
    [ "$(dump_argv | wc -l)" = 1 ] || fail "no view, no second pass: $(dump_argv)"
    dump_argv | grep -F -- '[--lock-tables]' >/dev/null || fail "the tables stay locked: $(dump_argv)"

    # The views cannot be listed: nothing is dumped.
    export STUB_VIEWS=ktvs_stats_view STUB_VIEWS_FAIL=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" && fail "an unlisted view must stop the dump"
    [ -z "$(dump_argv)" ] || fail "the dump tool must not run when the views are unknown: $(dump_argv)"
    grep -Fq 'the views of oldsite could not be listed' "$err" || fail "the failure must be explained: $(cat "$err")"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --dump-only --gzip --output "$archive" &&
        fail "an unlisted view must stop the archive"
    [ -z "$(dump_argv)" ] || fail "the archive must not dump when the views are unknown: $(dump_argv)"
    [ ! -e "$archive" ] || fail "an unlisted view must not publish a dump"
    unset STUB_VIEWS_FAIL

    # Either pass fails: so does the export, the view pass never runs after
    # a failed table pass, and no output is published.
    export STUB_DUMP_FAIL=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" && fail "a failed table pass must fail the dump"
    [ "$(dump_argv | wc -l)" = 1 ] || fail "the view pass must not run after a failed table pass: $(dump_argv)"
    unset STUB_DUMP_FAIL
    export STUB_VIEW_DUMP_FAIL=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" && fail "a failed view pass must fail the dump"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --dump-only --gzip --output "$archive" &&
        fail "a failed view pass must fail the archive"
    [ ! -e "$archive" ] || fail "a failed view pass must not publish a dump"
    unset STUB_VIEWS STUB_VIEW_DUMP_FAIL STUB_NON_TRANSACTIONAL STUB_ROUTINES STUB_EVENTS
    pass "views are dumped apart when the tables are locked"
}

test_versioned_tables_are_refused_before_any_export_is_written() {
    local site="$TMP_ROOT/history-site"
    local out="$TMP_ROOT/history.out"
    local err="$TMP_ROOT/history.err"
    local archive="$TMP_ROOT/history.tar"

    make_site "$site"
    export STUB_VERSIONED=1
    for format in auto sql directory; do
        if run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" --database-format "$format"; then
            fail "a dump must not silently lose versioned history"
        fi
        [ ! -s "$out" ] || fail "refusing history must not stream a partial dump"
        grep -Fq 'system-versioned tables' "$err" || fail "the refusal must identify unsupported history"
        if run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive "$site" --yes --output "$archive" --database-format "$format"; then
            fail "an archive must not silently lose versioned history"
        fi
        [ ! -e "$archive" ] || fail "refusing history must not create an archive"
    done
    unset STUB_VERSIONED
    pass "versioned tables are refused before any export is written"
}

test_the_mysql_tools_are_used_when_the_mariadb_ones_are_absent() {
    local site="$TMP_ROOT/mysql-site"
    local bin="$TMP_ROOT/bin-mysql"
    local out="$TMP_ROOT/mysql.out"
    local err="$TMP_ROOT/mysql.err"

    make_site "$site"
    mkdir -p "$bin"
    cp "$STUB_BIN/mariadb" "$bin/mysql"
    cp "$STUB_BIN/mariadb-dump" "$bin/mysqldump"
    cp "$STUB_BIN/df" "$bin/df"

    run_export "$bin:$MIN_BIN" "$out" "$err" detect "$site" || fail "detect must work with the mysql tools"
    assert_key "$out" db_client mysql
    assert_key "$out" db_dump_tool mysqldump
    assert_key "$out" db_ok yes

    run_export "$bin:$MIN_BIN" "$out" "$err" dump "$site" || fail "the dump must work with mysqldump"
    dump_contains "$out" '-- Dump completed' || fail "mysqldump must produce the dump"
    pass "the mysql tools are used when the mariadb ones are absent"
}

test_the_archive_holds_the_site_the_dump_and_the_manifest() {
    local site="$TMP_ROOT/archive-site"
    local archive="$TMP_ROOT/export.tar"
    local out="$TMP_ROOT/archive.out"
    local err="$TMP_ROOT/archive.err"
    local manifest="$TMP_ROOT/manifest.read"
    local listing

    make_site "$site"
    # A contents directory that lives on another disk must travel with the
    # site, which is what the dereferencing tar is for.
    rm -rf "$site/contents"
    mkdir -p "$TMP_ROOT/other-disk/videos"
    echo "elsewhere" > "$TMP_ROOT/other-disk/videos/2.mp4"
    ln -s "$TMP_ROOT/other-disk" "$site/contents"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" ||
        fail "the archive must be written: $(cat "$err")"
    [ -s "$archive" ] || fail "the archive must not be empty"
    [ ! -s "$out" ] || fail "an archive written to a path must print nothing on stdout"

    listing=$(tar -tf "$archive")
    grep -Fxq "www/admin/include/setup.php" <<< "$listing" || fail "the site files must be under www/: $listing"
    grep -Fxq "www/contents/videos/2.mp4" <<< "$listing" || fail "a symlinked contents directory must be archived"
    grep -Fxq "database.sql.gz" <<< "$listing" || fail "the dump must be in the archive: $listing"
    grep -Fxq "kvs-export.manifest" <<< "$listing" || fail "the manifest must be in the archive: $listing"
    tar -tvf "$archive" | grep -E '^d.* www/$' > /dev/null ||
        fail "www must be archived as a directory, not as a symlink"

    tar -xOf "$archive" kvs-export.manifest > "$manifest"
    assert_key "$manifest" format 1
    assert_key "$manifest" site www
    assert_key "$manifest" dump database.sql.gz
    assert_key "$manifest" kvs_export 1
    assert_key "$manifest" kvs_version 7.0.2
    assert_key "$manifest" domain example.com
    assert_key "$manifest" db_name oldsite
    [ "$(detect_value "$manifest" dump_bytes)" -gt 0 ] || fail "the manifest must record the dump size"
    [[ $(detect_value "$manifest" created) =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
        fail "the manifest must record a UTC creation time"

    tar -xOf "$archive" database.sql.gz | gzip -dc | grep -F 'CREATE TABLE `ktvs_options`' > /dev/null ||
        fail "the archived dump must hold the tables"
    grep -q "Archive written: $archive" "$err" || fail "the archive path must be reported: $(cat "$err")"
    grep -q "IMPORT_ARCHIVE=" "$err" || fail "the next step must be explained"
    pass "the archive holds the site, the dump and the manifest"
}

test_dump_checks_read_the_whole_stream() {
    local dump="$TMP_ROOT/long.sql.gz"

    awk 'BEGIN { print "first row"; for (i = 0; i < 65536; i++) print "another row" }' | gzip > "$dump"
    dump_contains "$dump" 'first row' || fail "missing first row of a long dump"
    if dump_contains "$dump" 'absent row'; then fail "found a row absent from the dump"; fi
    truncate -s -1 "$dump"
    if dump_contains "$dump" 'first row' 2>/dev/null; then fail "accepted a truncated dump"; fi
    pass "dump checks read to the end and reject incomplete streams"
}

# A listing longer than a pipe holds, with the name looked for at its
# start: the case where tar is still writing when grep -q has its answer.
test_archive_listing_checks_read_the_whole_listing() {
    local dir="$TMP_ROOT/listing" archive="$TMP_ROOT/listing.tar" name

    printf -v name '%0100d' 0
    mkdir -p "$dir/www"
    (cd "$dir/www" && touch first "$name"{1..3000})
    tar -cf "$archive" -C "$dir" www/first www
    [ "$(tar -tf "$archive" | wc -c)" -gt 262144 ] || fail "the listing must exceed what a pipe holds"
    archive_lists "$archive" -Fxq "www/first" || fail "a name at the start of a long listing must be found"
    archive_lists "$archive" -Fq "www/first" || fail "a name that must not travel was not seen at the start of a long listing"
    archive_lists "$archive" -q "^www/first" || fail "a pattern must be matched at the start of a long listing"
    archive_lists "$archive" -Fxq "www/absent" && fail "a name the archive does not hold was found"
    # An archive tar cannot list stops the test, whichever way it is asked.
    local said
    said=$( (archive_lists "$TMP_ROOT/listing-missing.tar" -Fxq "www/first" || echo went-on) 2>&1) || true
    [[ $said == *"not ok - the archive $TMP_ROOT/listing-missing.tar cannot be listed" ]] ||
        fail "a missing archive must stop the test: $said"
    pass "archive listing checks read the whole listing"
}

test_the_archive_can_be_written_on_stdout() {
    local site="$TMP_ROOT/stdout-site"
    local out="$TMP_ROOT/stdout.tar"
    local err="$TMP_ROOT/stdout.err"
    local listing

    make_site "$site"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o - archive "$site" ||
        fail "the archive must be written on stdout: $(cat "$err")"
    listing=$(tar -tf "$out")
    grep -Fxq "www/admin/include/setup.php" <<< "$listing" || fail "the site must be in the archive on stdout"
    grep -Fxq "kvs-export.manifest" <<< "$listing" || fail "the manifest must be in the archive on stdout"
    pass "the archive can be written on stdout"
}

test_a_file_changing_under_the_site_is_a_warning_not_a_failure() {
    local site="$TMP_ROOT/tarwarn-site"
    local archive="$TMP_ROOT/tarwarn.tar"
    local out="$TMP_ROOT/tarwarn.out"
    local err="$TMP_ROOT/tarwarn.err"

    make_site "$site"
    # tar exits 1 after writing a complete archive: a file changed, was
    # removed, or shrank under the live site while it was read.
    STUB_TAR_EXIT=1 STUB_TAR_MESSAGE='tar: www/contents/videos/1.mp4: file changed as we read it' \
        run_export "$TAR_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" ||
        fail "a file changing under the site must not fail the export: $(cat "$err")"
    [ -s "$archive" ] || fail "the archive must still be published"
    archive_lists "$archive" -Fxq "www/admin/include/setup.php" ||
        fail "the published archive must hold the site"
    grep -q "^WARNING: files changed, were removed, or shrank" "$err" ||
        fail "the change must be reported as a warning: $(cat "$err")"
    grep -Fq "file changed as we read it" "$err" ||
        fail "tar's own message must be shown: $(cat "$err")"
    grep -q "Archive written: $archive" "$err" ||
        fail "the archive path must still be reported: $(cat "$err")"
    grep -q "holds every file" "$err" || fail "a change alone leaves every file in the archive: $(cat "$err")"

    # A file removed before tar read it is missing from the archive, and one
    # that shrank is padded with zeros: still published, but never called
    # complete, and each one named.
    rm -f "$archive"
    STUB_TAR_EXIT=1 STUB_TAR_MESSAGE=$'tar: www/contents/videos/1.mp4: File removed before we read it\ntar: www/admin/include/version.php: File shrank by 10 bytes; padding with zeros\ntar: www/admin/include/setup.php: file changed as we read it' \
        run_export "$TAR_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" ||
        fail "removed and shrunk files must not fail the export: $(cat "$err")"
    [ -s "$archive" ] || fail "the archive must still be published"
    grep -q "^WARNING: missing from the archive.*: www/contents/videos/1.mp4$" "$err" ||
        fail "a removed file must be named as missing: $(cat "$err")"
    grep -q "^WARNING: padded with zeros.*: www/admin/include/version.php$" "$err" ||
        fail "a shrunk file must be named as padded: $(cat "$err")"
    grep -q "not complete" "$err" || fail "the archive must not be called complete: $(cat "$err")"
    grep -q "holds every file" "$err" && fail "the archive must not be called complete: $(cat "$err")"

    # A line it does not know (another reason, another language) is no proof
    # of a complete archive either.
    STUB_TAR_EXIT=1 STUB_TAR_MESSAGE='tar: www/contents/videos/1.mp4: Datei gelöscht, bevor sie gelesen wurde' \
        run_export "$TAR_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" ||
        fail "an unknown tar warning must not fail the export: $(cat "$err")"
    grep -q "holds every file" "$err" && fail "an unknown tar line must not be read as a complete archive: $(cat "$err")"
    grep -q "check them" "$err" || fail "an unknown tar line must be pointed at: $(cat "$err")"
    pass "a file that changes while the archive is read is a warning, not a failure"
}

test_a_symlink_to_nothing_stops_the_archive() {
    local site="$TMP_ROOT/dangling-site" archive="$TMP_ROOT/dangling.tar"
    local out="$TMP_ROOT/dangling.out" err="$TMP_ROOT/dangling.err"
    local status small got

    # contents on a storage disk that is not mounted: tar -h drops the link
    # with "File removed before we read it" and status 1, the same as a file
    # deleted during the run, and the archive would leave the whole media
    # tree behind. The exporter refuses before the dump and names the link.
    make_site "$site"
    rm -rf "$site/contents"
    mkdir -p "$TMP_ROOT/dangling-mnt"
    ln -s "$TMP_ROOT/dangling-mnt/contents" "$site/contents"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o "$archive" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a symlink to nothing must stop the archive, got $status"
    grep -q "symlink(s) to nothing" "$err" || fail "the refusal must explain: $(cat "$err")"
    grep -Fq "contents -> $TMP_ROOT/dangling-mnt/contents" "$err" || fail "the refusal must name the link: $(cat "$err")"
    grep -Fq -- "--exclude" "$err" || fail "the refusal must give the way out: $(cat "$err")"
    [ ! -e "$archive" ] || fail "no archive may be written"
    grep -q "Dumping" "$err" && fail "the refusal must come before the dump: $(cat "$err")"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size -o - archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a symlink to nothing must stop the archive on stdout, got $status"
    [ ! -s "$out" ] || fail "nothing may reach stdout"

    # Left behind on purpose, or with no site files at all, it is no reason
    # to stop.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --exclude contents -o "$archive" archive "$site" ||
        fail "an excluded symlink to nothing must not stop the archive: $(cat "$err")"
    archive_lists "$archive" -q "^www/contents" && fail "the excluded link must stay behind"
    rm -f "$archive"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --dump-only -o "$TMP_ROOT/dangling.sql.gz" "$site" ||
        fail "a dump alone must not look at the site files: $(cat "$err")"

    # tar's standard error goes to a file in the staging directory; when that
    # file cannot be created, bash never runs tar and reports status 1, which
    # must not pass for "files changed" over an empty stream. A tmpfs with
    # five inodes fills up just before that file (stage, dump, site link,
    # manifest); a user and mount namespace stands in for root.
    if ! unshare --map-root-user --mount true 2> /dev/null; then
        pass "a symlink to nothing stops the archive (tar stderr case skipped: no user namespace)"
        return 0
    fi
    rm -f "$site/contents"
    mkdir -p "$site/contents/videos" "$TMP_ROOT/dangling-small"
    echo video > "$site/contents/videos/1.mp4"
    small="$TMP_ROOT/dangling-small"
    got=$(EXPORT_PATH="$STUB_BIN:$MIN_BIN" unshare --map-root-user --mount "$BASH" -c '
        mount -t tmpfs -o size=100m,nr_inodes=5 tmpfs "$1" || exit 90
        status=0
        TMPDIR=$1 PATH=$EXPORT_PATH "$BASH" "$0" -y --no-size -o - archive "$2" > "$3" 2> "$4" < /dev/null || status=$?
        echo "$status"
    ' "$EXPORT_SCRIPT" "$small" "$site" "$out" "$err")
    [ "$got" != 90 ] || fail "the small tmpfs could not be mounted"
    [ "$got" -ne 0 ] || fail "an archive whose tar never ran must fail, got 0 with $(wc -c < "$out") bytes: $(cat "$err")"
    grep -q "files changed" "$err" && fail "a tar that never ran is not a file change: $(cat "$err")"
    grep -Fq "tar-stderr" "$err" || fail "the failure must be the file tar writes its errors to: $(tail -n 3 "$err")"
    pass "a symlink to nothing stops the archive"
}

test_a_fatal_tar_error_fails_the_archive() {
    local site="$TMP_ROOT/tarfail-site"
    local archive="$TMP_ROOT/tarfail.tar"
    local out="$TMP_ROOT/tarfail.out"
    local err="$TMP_ROOT/tarfail.err"
    local status=0

    make_site "$site"
    # tar exits 2 on a real failure; the archive it leaves is not trustworthy.
    STUB_TAR_EXIT=2 STUB_TAR_MESSAGE='tar: /dev/st0: Cannot write: No space left on device' \
        run_export "$TAR_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$archive" archive "$site" || status=$?
    [ "$status" -ne 0 ] || fail "a fatal tar error must fail the export"
    [ ! -e "$archive" ] || fail "no archive must be published when tar fails"
    grep -q "^ERROR: tar failed" "$err" ||
        fail "the failure must be reported: $(cat "$err")"
    grep -Fq "No space left on device" "$err" ||
        fail "tar's own error must be shown: $(cat "$err")"
    pass "a fatal tar error fails the archive and publishes nothing"
}

test_dump_only_writes_a_dump_next_to_the_archive() {
    local site="$TMP_ROOT/dumponly-site"
    local work="$TMP_ROOT/dumponly-work"
    local out="$TMP_ROOT/dumponly.out"
    local err="$TMP_ROOT/dumponly.err"
    local produced
    local status=0

    make_site "$site"
    mkdir -p "$work"
    : > "$STUB_LOG"
    (
        cd "$work" &&
            PATH="$STUB_BIN:$MIN_BIN" "$BASH" "$EXPORT_SCRIPT" -y --dump-only "$site" \
                > "$out" 2> "$err" < /dev/null
    ) || status=$?
    [ "$status" -eq 0 ] || fail "--dump-only must succeed: $(cat "$err")"
    produced=$(find "$work" -maxdepth 1 -type f -name 'example.com-kvs-export-*.sql.gz')
    [ -n "$produced" ] || fail "the dump must be named after the domain and the date: $(find "$work")"
    dump_contains "$produced" 'CREATE TABLE `ktvs_options`' || fail "the dump must hold the tables"
    [ ! -s "$out" ] || fail "--dump-only into a file must print nothing on stdout"
    find "$work" -maxdepth 1 -name '*.tar' | grep . >/dev/null && fail "--dump-only must not write an archive"

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o - "$site" ||
        fail "--dump-only with -o - must succeed"
    dump_contains "$out" '-- Dump completed' || fail "the dump must reach stdout with -o -"
    pass "--dump-only writes a dump next to the archive"
}

# The importer picks the decompressor, and SQL or native, from the name.
test_a_named_dump_holds_what_its_name_says() {
    local site="$TMP_ROOT/dumpname-site"
    local work="$TMP_ROOT/dumpname-work"
    local out="$TMP_ROOT/dumpname.out"
    local err="$TMP_ROOT/dumpname.err"
    local tools="$TMP_ROOT/dumpname-bin"

    make_site "$site"
    mkdir -p "$work" "$tools"
    # A native export needs a local mysql account; this user stands for it.
    cat > "$tools/id" <<EOF
#!/bin/bash
[ "\${2:-}" != mysql ] || exec "$(command -v id)" "\$1"
exec "$(command -v id)" "\$@"
EOF
    chmod +x "$tools/id"
    export STUB_NATIVE_CAPABLE=yes

    # zstd and native bundles are the defaults here, and .sql.gz is neither.
    run_export "$tools:$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$work/site.sql.gz" "$site" ||
        fail "a dump named .sql.gz must succeed: $(cat "$err")"
    gzip -t "$work/site.sql.gz" 2> /dev/null || fail "a dump named .sql.gz must be gzip"
    dump_contains "$work/site.sql.gz" '-- Dump completed' || fail "a dump named .sql.gz must be SQL"
    grep -F 'rename the file' "$err" > /dev/null && fail "a well named dump needs no warning: $(cat "$err")"

    # The zstd stub copies its input.
    run_export "$tools:$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$work/site.sql.zst" "$site" ||
        fail "a dump named .sql.zst must succeed: $(cat "$err")"
    grep -F -- '-- Dump completed' "$work/site.sql.zst" > /dev/null || fail "a dump named .sql.zst must be SQL"
    grep -F 'zstd argv' "$STUB_LOG" > /dev/null || fail "a dump named .sql.zst must be zstd"

    run_export "$tools:$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$work/site.mariadb.tar.gz" "$site" ||
        fail "a native bundle named as one must succeed: $(cat "$err")"
    archive_lists "$work/site.mariadb.tar.gz" -Fx SHA256SUMS > /dev/null || fail "the native name keeps the native format"

    # The default name still follows the best format.
    (cd "$work" && run_export "$tools:$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only "$site") ||
        fail "a dump without a name must succeed: $(cat "$err")"
    find "$work" -name 'example.com-kvs-export-*.mariadb.tar.zst' | grep . > /dev/null ||
        fail "the default format changed: $(find "$work")"

    # An explicit option wins, and the name is said to be wrong.
    run_export "$tools:$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only --compression 3 -o "$work/level.sql.gz" "$site" ||
        fail "an explicit level must succeed: $(cat "$err")"
    grep -F 'rename the file to end in .sql.zst' "$err" > /dev/null || fail "a misnamed dump must be announced: $(cat "$err")"
    unset STUB_NATIVE_CAPABLE
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$work/plain.sql" "$site" ||
        fail "a dump named .sql must succeed: $(cat "$err")"
    grep -F 'rename the file to end in .sql.gz' "$err" > /dev/null || fail "a compressed dump named .sql must be announced: $(cat "$err")"
    pass "a named dump holds what its name says"
}

# dump and the reports write on stdout: an --output they dropped in silence
# left no file behind a status 0.
test_an_output_file_is_refused_by_the_commands_that_print() {
    local site="$TMP_ROOT/printed-site"
    local out="$TMP_ROOT/printed.out"
    local err="$TMP_ROOT/printed.err"
    local file="$TMP_ROOT/printed.sql.gz"
    local command

    make_site "$site"
    for command in dump detect links; do
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" "$command" "$site" -o "$file" &&
            fail "$command --output FILE succeeded without writing the file"
        [ ! -s "$out" ] || fail "$command must print nothing before refusing --output"
        grep -F -- '--output' "$err" > /dev/null || fail "$command must name the refused option: $(cat "$err")"
    done
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" dump "$site" -o - || fail "dump -o - names stdout: $(cat "$err")"
    dump_contains "$out" '-- Dump completed' || fail "dump -o - must print the dump"
    pass "an output file is refused by the commands that print"
}

test_the_dump_is_staged_next_to_the_archive_and_outside_the_site() {
    local site="$TMP_ROOT/staging-site"
    local work="$TMP_ROOT/staging-work"
    local out="$TMP_ROOT/staging.out"
    local err="$TMP_ROOT/staging.err"
    local status=0

    make_site "$site"
    mkdir -p "$work"
    # TMPDIR is often a small tmpfs: the dump goes next to the archive, on
    # the filesystem the free space check looked at, and leaves no trace.
    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$work/export.tar" archive "$site" ||
        fail "the archive must be written: $(cat "$err")"
    grep -Eq "^zstd stdout: \[$work/\.kvs-export\.[^/]+/database\.sql\.zst\]$" "$STUB_LOG" ||
        fail "the dump must be staged next to the archive: $(grep 'stdout:' "$STUB_LOG")"
    find "$work" -maxdepth 1 -name '.kvs-export.*' | grep . >/dev/null && fail "the staging directory must be removed: $(ls -A "$work")"
    archive_lists "$work/export.tar" -Fxq "database.sql.zst" || fail "the archive must hold the dump"

    # Two existing directories differ only by the last byte. Check the
    # actual staging file's grandparent and the directory passed to sync.
    local exact="$work/"$'parent\n' sync_bin="$work/sync-bin"
    mkdir "$work/parent" "$exact" "$sync_bin"
    cat > "$sync_bin/sync" <<'SH'
#!/bin/bash
case $1 in
    --help) echo --file-system ;;
    --)
        if [ -d "$2" ]; then
            [ "$2" -ef "$EXACT_PARENT" ] || exit 1
            echo directory >> "$SYNC_EVENTS"
        else
            stage=${2%/*}
            [ "${stage%/*}" -ef "$EXACT_PARENT" ] || exit 1
            echo file >> "$SYNC_EVENTS"
        fi ;;
    *) exit 1 ;;
esac
SH
    chmod +x "$sync_bin/sync"
    EXACT_PARENT="$exact" SYNC_EVENTS="$work/synced" BASH_COMPAT=4.2 run_export "$sync_bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
        -y --dump-only --gzip --database-format=sql --no-size -o "$exact/backup.gz" "$site" ||
        fail "export under a parent ending in newline: $(cat "$err")"
    [ -s "$exact/backup.gz" ] && [ "$(cat "$work/synced")" = $'file\ndirectory' ] ||
        fail "the exact destination directory must hold the stage and be synced"

    # An archive or a dump inside the site would be served by its web server.
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$site/export.tar" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "an archive inside the site must be refused, got $status"
    grep -q "inside the site" "$err" || fail "the refusal must explain: $(cat "$err")"
    [ ! -e "$site/export.tar" ] || fail "nothing must be written inside the site"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$site/contents/dump.sql.gz" "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a dump inside the site must be refused, got $status"
    [ ! -e "$site/contents/dump.sql.gz" ] || fail "no dump may be written inside the site"

    # A content directory symlinked to a volume outside the site. tar
    # follows it (-h), so an output under that volume, or named through the
    # symlink, lands inside tar's own input and recurses until the disk is
    # full. The check resolves the symlink and refuses before tar starts.
    local outside="$TMP_ROOT/staging-outside"
    mkdir -p "$outside"
    ln -s "$outside" "$site/bigdata"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$outside/export.tar" archive "$site" || status=$?
    [ "$status" -eq 1 ] || fail "an output under a site symlink target must be refused, got $status"
    grep -q "inside the site" "$err" || fail "the symlink refusal must explain: $(cat "$err")"
    [ ! -e "$outside/export.tar" ] || fail "nothing may be written under a followed site symlink"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$site/bigdata/dump.sql.gz" "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a dump named through a site symlink must be refused, got $status"
    [ ! -e "$outside/dump.sql.gz" ] || fail "no dump may be written through a site symlink"

    pass "the dump is staged next to the archive and outside the site"
}

test_the_archive_never_takes_in_its_own_staging_directory() {
    local site="$TMP_ROOT/self-site" vol="$TMP_ROOT/self-vol"
    local out="$TMP_ROOT/self.out" err="$TMP_ROOT/self.err"
    local status listing

    # The path check cannot see every way back into the site: a symlink inside
    # a directory tar reaches through another symlink (find does not follow
    # it), a bind mount, or a TMPDIR under a followed target for the stdout
    # archive. tar itself must leave its staging directory out, or it
    # recurses through the staging www link until the disk is full. Bounded,
    # since that recursion only ends when tar crashes. A link leading out
    # of the directory contents leads to is no plain layout of a contents
    # directory on another disk: --follow-external-links says it was checked.
    make_site "$site"
    mkdir -p "$vol/data" "$vol/disk2"
    mv "$site/contents"/* "$vol/data/" && rmdir "$site/contents"
    ln -s "$vol/data" "$site/contents"
    ln -s "$vol/disk2" "$vol/data/videos_sources"
    status=0
    PATH="$STUB_BIN:$MIN_BIN" "$(command -v timeout)" 60 "$BASH" "$EXPORT_SCRIPT" \
        -y --no-size --follow-external-links -o "$vol/disk2/export.tar" archive "$site" > "$out" 2> "$err" < /dev/null || status=$?
    [ "$status" -eq 0 ] || fail "an output reached through a nested symlink must not recurse, got $status: $(tail -c 300 "$err")"
    listing=$(tar -tf "$vol/disk2/export.tar")
    grep -Fxq "www/contents/videos/1.mp4" <<< "$listing" || fail "the site must be archived: $listing"
    grep -Fq ".kvs-export." <<< "$listing" && fail "the staging directory must stay out of the archive: $listing"

    # The archive on stdout, staged in a TMPDIR under the target of a site
    # symlink.
    rm -f "$vol/disk2/export.tar"
    mkdir -p "$vol/tmp"
    ln -s "$vol" "$site/bigdata"
    status=0
    TMPDIR="$vol/tmp" PATH="$STUB_BIN:$MIN_BIN" "$(command -v timeout)" 60 "$BASH" "$EXPORT_SCRIPT" \
        -y --no-size --follow-external-links -o - archive "$site" > "$out" 2> "$err" < /dev/null || status=$?
    [ "$status" -eq 0 ] || fail "a stdout archive staged under a followed target must not recurse, got $status: $(tail -c 300 "$err")"
    listing=$(tar -tf "$out")
    grep -Fxq "www/admin/include/setup.php" <<< "$listing" || fail "the site must be on stdout: $listing"
    # TMPDIR holds only the staging directory.
    grep -q '^www/bigdata/tmp/.' <<< "$listing" && fail "the stdout staging directory must stay out of the archive: $listing"
    rm -f "$site/bigdata"

    # An output next to the site, named through the site path and "..", is
    # outside it and accepted.
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --no-size --follow-external-links -o "$site/../self-next.tar" archive "$site" || status=$?
    [ "$status" -eq 0 ] || fail "an output beside the site named with .. must be accepted: $(cat "$err")"
    [ -s "$TMP_ROOT/self-next.tar" ] || fail "the output beside the site must be written"

    # A site symlink to / puts every path under a followed target.
    ln -s / "$site/everything"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y --dump-only -o "$TMP_ROOT/self-root.sql.gz" "$site" || status=$?
    [ "$status" -eq 1 ] || fail "with a site symlink to / every output must be refused, got $status"
    grep -q "inside the site" "$err" || fail "the refusal must explain: $(cat "$err")"
    [ ! -e "$TMP_ROOT/self-root.sql.gz" ] || fail "nothing may be written under a followed /"
    rm -f "$site/everything"
    pass "the archive never takes in its own staging directory"
}

test_failed_exports_preserve_the_previous_output() {
    local site="$TMP_ROOT/atomic-site" work="$TMP_ROOT/atomic-output"
    local bin="$TMP_ROOT/atomic-bin" output out err kind failure present status
    local expected_mode
    local -a options

    make_site "$site"
    mkdir -p "$work" "$bin"
    printf 'previous completed export\n' > "$work/previous"
    cat > "$bin/tar" <<'EOF'
#!/bin/bash
"${REAL_EXPORT_TAR:?}" "$@" || exit $?
if [ "${STUB_TAR_FAIL:-no}" = yes ]; then
    echo 'tar: error after writing archive data' >&2
    exit 42
fi
EOF
    cat > "$bin/mv" <<'EOF'
#!/bin/bash
if [ "${STUB_PUBLISH_FAIL:-no}" = yes ]; then
    echo 'mv: failed to publish export' >&2
    exit 42
fi
exec "${REAL_EXPORT_MV:?}" "$@"
EOF
    cat > "$bin/gzip" <<'EOF'
#!/bin/bash
"${REAL_EXPORT_GZIP:?}" "$@" || exit $?
if [ "${STUB_COMPRESS_FAIL:-no}" = yes ]; then
    echo 'gzip: compression failed after writing data' >&2
    exit 42
fi
EOF
    chmod +x "$bin/tar" "$bin/mv" "$bin/gzip"
    export REAL_EXPORT_TAR REAL_EXPORT_MV REAL_EXPORT_GZIP
    REAL_EXPORT_TAR=$(command -v tar)
    REAL_EXPORT_MV=$(command -v mv)
    REAL_EXPORT_GZIP=$(command -v gzip)
    out="$work/stdout"
    err="$work/stderr"
    output="$work/export"
    for kind in dump archive; do
        options=()
        [ "$kind" != dump ] || options+=(--dump-only)
        for failure in dump compress tar publish none; do
            [ "$kind:$failure" != dump:tar ] || continue
            for present in yes no; do
                rm -f -- "$output"
                if [ "$present" = yes ]; then
                    cp "$work/previous" "$output"
                    chmod 0640 "$output"
                    expected_mode=$(stat -c '%a:%u:%g' "$output")
                fi
                export STUB_DUMP_FAIL=no STUB_COMPRESS_FAIL=no STUB_TAR_FAIL=no STUB_PUBLISH_FAIL=no
                case "$failure" in
                    dump) STUB_DUMP_FAIL=yes ;;
                    compress) STUB_COMPRESS_FAIL=yes ;;
                    tar) STUB_TAR_FAIL=yes ;;
                    publish) STUB_PUBLISH_FAIL=yes ;;
                esac
                status=0
                run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" \
                    --yes --gzip --no-size --database-format sql --output "$output" \
                    ${options[@]+"${options[@]}"} "$site" || status=$?
                if [ "$failure" != none ]; then
                    [ "$status" -ne 0 ] || fail "$kind accepted a $failure failure"
                    if [ "$present" = yes ]; then
                        cmp -s "$work/previous" "$output" ||
                            fail "$kind destroyed the previous export after a $failure failure"
                    else
                        [ ! -e "$output" ] || fail "$kind published an incomplete export after a $failure failure"
                    fi
                else
                    [ "$status" -eq 0 ] || fail "$kind replacement failed: $(cat "$err")"
                    if [ "$kind" = dump ]; then
                        dump_contains "$output" '-- Dump completed' || fail 'replacement dump is incomplete'
                    else
                        tar -xOf "$output" database.sql.gz | gzip -dc | grep -F -- '-- Dump completed' > /dev/null ||
                            fail 'replacement archive is incomplete'
                    fi
                    if [ "$present" = yes ]; then
                        [ "$(stat -c '%a:%u:%g' "$output")" = "$expected_mode" ] ||
                            fail "$kind replacement changed output permissions or ownership"
                    fi
                fi
                [ -z "$(find "$work" -maxdepth 1 -name '.kvs-export.*' -print -quit)" ] ||
                    fail "$kind left temporary output after $failure"
            done
        done
    done
    unset STUB_DUMP_FAIL STUB_COMPRESS_FAIL STUB_TAR_FAIL STUB_PUBLISH_FAIL
    unset REAL_EXPORT_TAR REAL_EXPORT_MV REAL_EXPORT_GZIP
    pass 'failed exports preserve the previous output and successful replacements are complete'
}

test_interrupted_exports_stop_their_database_processes() {
    local work="$TMP_ROOT/cancellation" site="$TMP_ROOT/cancellation-site"

    if ! command -v python3 >/dev/null 2>&1; then
        echo "skip - interrupted export cleanup requires python3"
        return 0
    fi
    mkdir -p "$work/bin"
    make_site "$site"
    cat > "$work/bin/mariadb-dump" <<'EOF'
#!/bin/bash
case " $* " in
    *' --help '*) exec "$CANCEL_STUB_DUMP" "$@" ;;
esac
"$CANCEL_PYTHON" "$CANCEL_BLOCKER"
exit $?
EOF
    chmod +x "$work/bin/mariadb-dump"
    python3 - "$EXPORT_SCRIPT" "$site" "$work" "$STUB_BIN" "$MIN_BIN" <<'PY' || fail 'an interrupted export left its database process running'
import ctypes
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

script, site, work, stubs, minimal = map(Path, sys.argv[1:])
# Adopt only this test's orphaned grandchildren so every process is reaped,
# including when the unfixed exporter leaves its database client alive.
assert ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0
blocker = work / 'block.py'
blocker.write_text('''import fcntl, os, signal, time
from pathlib import Path
case = Path(os.environ['CANCEL_CASE'])
lock = (case / 'database.lock').open('w')
fcntl.flock(lock, fcntl.LOCK_EX)
(case / 'ready').write_text(str(os.getpid()))
while True:
    signal.pause()
''')

for mode in ('stream', 'dump-only', 'archive'):
    for sig in (signal.SIGTERM, signal.SIGHUP):
        for from_stdin in (False, True):
            case = work / f'{mode}-{sig.name}-{from_stdin}'
            case.mkdir()
            (case / 'tmp').mkdir()
            output = case / 'export'
            sentinel = b'previous complete export\n'
            output.write_bytes(sentinel)
            env = dict(os.environ, PATH=f'{work / "bin"}:{stubs}:{minimal}',
                       TMPDIR=str(case / 'tmp'), CANCEL_CASE=str(case),
                       CANCEL_PYTHON=sys.executable, CANCEL_BLOCKER=str(blocker),
                       CANCEL_STUB_DUMP=str(stubs / 'mariadb-dump'))
            argv = ['/bin/bash', '-s', '--'] if from_stdin else ['/bin/bash', str(script)]
            argv += ['--yes', '--gzip', '--no-size', '--database-format=sql']
            if mode == 'stream':
                argv += ['dump', str(site)]
            else:
                argv += ['--output', str(output), str(site)]
                if mode == 'dump-only':
                    argv += ['--dump-only']
            with script.open('rb') as source, (case / 'stdout').open('wb') as stdout, (case / 'stderr').open('wb') as stderr:
                process = subprocess.Popen(argv, stdin=source if from_stdin else subprocess.DEVNULL,
                                           stdout=stdout, stderr=stderr, env=env, start_new_session=True)
                try:
                    deadline = time.monotonic() + 5
                    while not (case / 'ready').exists() and process.poll() is None and time.monotonic() < deadline:
                        time.sleep(0.01)
                    assert (case / 'ready').exists(), (case / 'stderr').read_text()
                    process.send_signal(sig)
                    assert process.wait(timeout=5) != 0, f'{case.name}: cancellation reported success'
                    with (case / 'database.lock').open('r') as lock:
                        try:
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            raise AssertionError(f'{case.name}: database descendant still holds its lock after exporter returned') from None
                    assert output.read_bytes() == sentinel, f'{case.name}: previous export changed'
                    assert not list(case.glob('.kvs-export.*')), f'{case.name}: staging remains'
                    assert not list((case / 'tmp').iterdir()), f'{case.name}: temporary files remain'
                finally:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait(timeout=5)
                    deadline = time.monotonic() + 5
                    while True:
                        try:
                            pid, _ = os.waitpid(-1, os.WNOHANG)
                        except ChildProcessError:
                            break
                        if not pid:
                            assert time.monotonic() < deadline, 'test descendants were not reaped'
                            time.sleep(0.01)
PY
    pass "parent cancellation stops database descendants before returning and preserves previous exports"
}

test_exports_refuse_non_regular_destinations() {
    local site="$TMP_ROOT/output-type-site" work="$TMP_ROOT/output-types"
    local kind destination status
    local -a options

    make_site "$site"
    mkdir -p "$work/directory"
    printf 'previous completed export\n' > "$work/target"
    cp "$work/target" "$work/previous"
    ln -s target "$work/link"
    ln -s missing "$work/dangling"
    mkfifo "$work/pipe"
    for kind in dump archive; do
        options=()
        [ "$kind" != dump ] || options+=(--dump-only)
        for destination in directory link dangling pipe; do
            status=0
            # Bound a regression that tries to open the FIFO for writing.
            PATH="$STUB_BIN:$MIN_BIN" "$(command -v timeout)" 10 "$BASH" "$EXPORT_SCRIPT" \
                --yes --gzip --no-size --database-format sql --output "$work/$destination" \
                ${options[@]+"${options[@]}"} "$site" > "$work/stdout" 2> "$work/stderr" < /dev/null || status=$?
            [ "$status" -eq 1 ] || fail "$kind did not promptly refuse a $destination output"
            grep -Fq 'is not a regular output file' "$work/stderr" ||
                fail "$kind did not explain the invalid output type"
            cmp -s "$work/previous" "$work/target" || fail "$kind wrote through the output symlink"
            [ -d "$work/directory" ] && [ -L "$work/link" ] && [ -L "$work/dangling" ] &&
                [ -p "$work/pipe" ] && [ ! -e "$work/missing" ] || fail "$kind replaced a non-regular output"
            [ -z "$(find "$work/directory" -mindepth 1 -print -quit)" ] || fail "$kind wrote into the output directory"
            [ -z "$(find "$work" -maxdepth 1 -name '.kvs-export.*' -print -quit)" ] ||
                fail "$kind left temporary output after refusing a $destination"
        done
    done
    pass 'named exports refuse directories, symlinks and FIFOs without replacing them'
}

test_reexport_with_old_cp() {
    local work="$TMP_ROOT/old-cp" site="$TMP_ROOT/old-cp-site" group expected before
    mkdir -p "$work/bin" "$work/acl-bin"
    make_site "$site"
    cat > "$work/bin/cp" <<'EOF'
#!/bin/bash
case " $* " in
    *' --attributes-only '*)
        if [ "${CP_HAS_ATTRIBUTES:-no}" = yes ] && [[ " $* " == *' --version '* ]]; then exit 0; fi
        exit 1 ;;
esac
exec "$REAL_CP" "$@"
EOF
    chmod +x "$work/bin/cp"
    export REAL_CP
    REAL_CP=$(command -v cp)
    if command -v getfacl >/dev/null; then
        ln -s "$(command -v getfacl)" "$work/acl-bin/getfacl"
    else
        # Base-only fixture on hosts without the optional ACL tools.
        printf '#!/bin/sh\nexit 0\n' > "$work/acl-bin/getfacl"
        chmod +x "$work/acl-bin/getfacl"
    fi
    local busybox tool
    busybox=$(command -v busybox || true)
    [ -x "$busybox" ] || busybox=/usr/lib/initcpio/busybox
    for tool in stat chown chmod; do
        if [ -x "$busybox" ]; then
            ln -s "$busybox" "$work/bin/$tool"
        else
            cat > "$work/bin/$tool" <<EOF
#!/bin/sh
case "\$*" in *--reference*) exit 2 ;; esac
exec "$(command -v "$tool")" "\$@"
EOF
            chmod +x "$work/bin/$tool"
        fi
    done
    printf 'previous export\n' > "$work/export"
    for group in $(id -G); do
        [ "$group" = "$(id -g)" ] || { chgrp "$group" "$work/export"; break; }
    done
    chmod 6640 "$work/export"
    expected=$(stat -c '%u:%g:%a' "$work/export")
    run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" --yes --no-size --gzip --dump-only \
        --output "$work/export" "$site" || fail "old cp could not replace a dump: $(cat "$work/stderr")"
    [ "$(stat -c '%u:%g:%a' "$work/export")" = "$expected" ] || fail "old cp lost ownership or mode"
    dump_contains "$work/export" '-- Dump completed' || fail "old cp did not publish the new data"

    # A chmod that succeeds without applying the mode must not publish.
    mkdir "$work/no-change"
    printf '#!/bin/sh\nexit 0\n' > "$work/no-change/chmod"
    chmod +x "$work/no-change/chmod"
    before=$(stat -c '%i %u:%g %a' "$work/export")
    if run_export "$work/no-change:$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
        --yes --no-size --gzip --dump-only --output "$work/export" "$site"; then
        fail "a successful chmod without a mode change allowed publication"
    fi
    [ "$(stat -c '%i %u:%g %a' "$work/export")" = "$before" ] || fail "failed mode verification replaced the dump"

    printf 'keep this export\n' > "$work/export"
    if CP_HAS_ATTRIBUTES=yes run_export "$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
        --yes --no-size --gzip --dump-only --output "$work/export" "$site"; then
        fail "a permission-copy failure on a capable cp must stop publication"
    fi
    [ "$(cat "$work/export")" = 'keep this export' ] || fail "permission-copy failure replaced the dump"

    if command -v getfacl >/dev/null && command -v setfacl >/dev/null; then
        setfacl -m u:65534:r--,g::--- "$work/export"
        before=$(getfacl -cpn -- "$work/export")
        if run_export "$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" --yes --no-size --gzip \
            --dump-only --output "$work/export" "$site"; then
            fail "old cp without ACL tools must not discard an extended ACL"
        fi
        [ "$(cat "$work/export")" = 'keep this export' ] || fail "unavailable ACL tools replaced the dump"
        # An ls without ACL support prints the mode without the '+' marker.
        cat > "$work/bin/ls" <<'EOF'
#!/bin/sh
case "$1" in
    --version) echo 'ls (GNU coreutils) 8.4'; exit 0 ;;
    -ld) printf '%s\n' '-rw-r----- 1 owner group 16 export'; exit 0 ;;
esac
exit 1
EOF
        chmod +x "$work/bin/ls"
        if run_export "$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" --yes --no-size --gzip \
            --dump-only --output "$work/export" "$site"; then
            fail "ls without ACL support allowed replacement"
        fi
        grep -q 'getfacl' "$work/stderr" || fail "the refusal must identify the missing ACL reader"
        grep -q 'another path with -o or explicitly remove the old file' "$work/stderr" ||
            fail "the refusal must identify the missing ACL reader and recovery options"
        [ "$(getfacl -cpn -- "$work/export")" = "$before" ] &&
            [ "$(cat "$work/export")" = 'keep this export' ] || fail "unverified ACL or data changed"
        if run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --no-size --gzip --dump-only --output "$work/export" "$site"; then
            fail "getfacl alone cannot copy an extended ACL"
        fi
        setfacl -b -- "$work/export"
        printf '#!/bin/sh\necho "Operation not supported" >&2\nexit 1\n' > "$work/acl-bin/setfacl"
        chmod +x "$work/acl-bin/setfacl"
        run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --no-size --gzip --dump-only --output "$work/export" "$site" ||
            fail "a verified base ACL must not need a working setfacl"
        rm "$work/acl-bin/setfacl"
        setfacl -m u:65534:r--,g::--- "$work/export"
        rm -f "$work/bin/ls"
        ln -s "$(command -v setfacl)" "$work/acl-bin/setfacl"
        run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --no-size --gzip --dump-only --output "$work/export" "$site" || fail "old cp with ACL tools failed"
        [ "$(getfacl -cpn -- "$work/export")" = "$before" ] || fail "replacement changed the extended ACL"
        dump_contains "$work/export" '-- Dump completed' || fail "replacement kept the old data"

        setfacl -b -- "$work/export"
        setfacl -dm u:65534:r-- "$work"
        printf 'previous export\n' > "$work/export"
        if run_export "$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" --yes --no-size --gzip \
            --dump-only --output "$work/export" "$site"; then
            fail "old cp without ACL tools must not publish an ACL inherited by the stage"
        fi
        [ "$(cat "$work/export")" = 'previous export' ] || fail "failure to remove an inherited ACL replaced the dump"
        rm "$work/acl-bin/setfacl"
        if run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --no-size --gzip --dump-only --output "$work/export" "$site"; then
            fail "a base source ACL alone cannot clear an inherited ACL"
        fi
        ln -s "$(command -v setfacl)" "$work/acl-bin/setfacl"
        run_export "$work/acl-bin:$work/bin:$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --no-size --gzip --dump-only --output "$work/export" "$site" || fail "inherited ACL could not be cleared"
        [ -z "$(getfacl -csn -- "$work/export")" ] || fail "an inherited ACL survived publication"
    fi
    unset REAL_CP
    pass "re-export with old cp preserves permissions and publishes complete data"
}

test_export_replacements_preserve_access_acls() {
    local site="$TMP_ROOT/output-acl-site" work="$TMP_ROOT/output-acl"
    local kind
    local -a options

    if ! command -v python3 >/dev/null 2>&1; then
        echo "skip - replacement access ACLs requires python3"
        return 0
    fi
    make_site "$site"
    mkdir -p "$work"
    for kind in dump archive; do
        options=()
        [ "$kind" != dump ] || options+=(--dump-only)
        printf 'previous completed export\n' > "$work/export"
        # Set a real Linux ACL without requiring the optional setfacl tool.
        # A named user may read, but the owning group has no access. Mode
        # bits alone cannot represent this distinction.
        python3 - "$work/export" "$work/acl" <<'PY'
import os
import pathlib
import struct
import sys

entries = [(1, 6, 0xFFFFFFFF), (2, 4, 65534), (4, 0, 0xFFFFFFFF),
           (16, 4, 0xFFFFFFFF), (32, 0, 0xFFFFFFFF)]
acl = struct.pack("<I", 2) + b"".join(struct.pack("<HHI", *entry) for entry in entries)
os.setxattr(sys.argv[1], "system.posix_acl_access", acl)
pathlib.Path(sys.argv[2]).write_bytes(os.getxattr(sys.argv[1], "system.posix_acl_access"))
PY
        run_export "$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
            --yes --gzip --no-size --database-format sql --output "$work/export" \
            ${options[@]+"${options[@]}"} "$site" || fail "$kind replacement with an ACL failed"
        python3 - "$work/export" "$work/acl" <<'PY' || fail "$kind replacement changed its access ACL"
import os
import pathlib
import sys

assert os.getxattr(sys.argv[1], "system.posix_acl_access") == pathlib.Path(sys.argv[2]).read_bytes()
PY
        if [ "$(id -u)" -ne 0 ]; then
            printf 'previous completed export\n' > "$work/previous"
            cp "$work/previous" "$work/write-only"
            chmod 200 "$work/write-only"
            if run_export "$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
                --yes --gzip --no-size --database-format sql --output "$work/write-only" \
                ${options[@]+"${options[@]}"} "$site"; then
                fail "$kind replaced an output whose permissions could not be copied"
            fi
            [ "$(stat -c %a "$work/write-only")" = 200 ] || fail "$kind changed the unreadable output mode"
            chmod 600 "$work/write-only"
            cmp -s "$work/previous" "$work/write-only" || fail "$kind lost the unreadable output"
        fi
    done
    pass 'export replacements preserve access ACLs as well as mode bits'
}

test_a_fresh_export_is_created_private() {
    local site="$TMP_ROOT/private-site" work="$TMP_ROOT/private"
    local kind mode
    local -a options

    make_site "$site"
    mkdir -p "$work"
    # A permissive caller umask must not leave a fresh export world-readable:
    # the archive and the dump carry the database and setup_db.php. An existing
    # output keeps its own mode (test_export_replacements_preserve_access_acls).
    for kind in dump archive; do
        options=()
        [ "$kind" != dump ] || options+=(--dump-only)
        rm -f "$work/export"
        (
            umask 022
            run_export "$STUB_BIN:$MIN_BIN" "$work/stdout" "$work/stderr" \
                --yes --gzip --no-size --database-format sql --output "$work/export" \
                ${options[@]+"${options[@]}"} "$site"
        ) || fail "a fresh $kind export failed: $(cat "$work/stderr")"
        mode=$(stat -c %a "$work/export")
        [ "$mode" = 600 ] || fail "a fresh $kind export must be mode 600, got $mode"
    done
    pass 'a fresh export archive and dump are created mode 600 under a permissive umask'
}

test_an_output_another_user_owns_is_not_inherited() {
    local site="$TMP_ROOT/foreign-site" work="$TMP_ROOT/foreign"
    local kind got
    local -a options

    # Another user who creates the output name first (a shared /tmp, a
    # predictable default name) must not end up owning the export or reading
    # it: only an output the running user owns lends its owner and mode. A
    # user namespace stands in for the two users; CI enables it.
    if ! unshare --map-root-user --map-auto true 2> /dev/null; then
        pass 'an output another user owns is not inherited (skipped: no user namespace with subordinate ids)'
        return 0
    fi
    make_site "$site"
    mkdir -p "$work"
    for kind in dump archive; do
        options=()
        [ "$kind" != dump ] || options+=(--dump-only)
        rm -f "$work/export"
        got=$(EXPORT_PATH="$STUB_BIN:$MIN_BIN" unshare --map-root-user --map-auto "$BASH" -c '
            work=$1
            shift
            : > "$work/export" && chown 1:1 "$work/export" && chmod 666 "$work/export" || exit 90
            umask 022
            PATH=$EXPORT_PATH "$BASH" "$0" "$@" > "$work/stdout" 2> "$work/stderr" < /dev/null || exit $?
            stat -c "%u:%g %a" "$work/export"
        ' "$EXPORT_SCRIPT" "$work" --yes --gzip --no-size --database-format sql --output "$work/export" \
            ${options[@]+"${options[@]}"} "$site") || fail "a $kind export over another user's output failed: $(cat "$work/stderr")"
        [ "$got" = "0:0 600" ] ||
            fail "a $kind export over another user's output must be ours and mode 600, got $got"
    done
    pass 'an output another user owns is not inherited'
}

test_array_expansions_are_guarded_for_old_bash() {
    local bare

    # bash 4.2 (CentOS 7) and 4.3 (Ubuntu 16.04, Debian 8) stop on "${a[@]}"
    # of an empty array under set -u; the guarded form expands to nothing.
    bare=$(grep -nE '^[^#]*(^|[^+])"\$\{[A-Za-z_][A-Za-z_0-9]*\[@\]\}"' "$EXPORT_SCRIPT" "$REPO_ROOT/tests/test_kvs_export.sh" || true)
    [ -z "$bare" ] || fail "array expansions must be written \${a[@]+\"\${a[@]}\"} for bash 4.2 and 4.3: $bare"
    pass "array expansions are guarded for old bash"
}

test_the_site_is_searched_under_the_configured_roots() {
    local roots="$TMP_ROOT/roots"
    local out="$TMP_ROOT/search.out"
    local err="$TMP_ROOT/search.err"
    local status=0
    local line

    mkdir -p "$roots/empty-root"
    make_site "$roots/first/example.com"
    # A copy of a site inside a contents directory must not be found: that
    # tree holds the media files and is pruned.
    mkdir -p "$roots/first/example.com/contents/backup/admin/include"
    cp "$roots/first/example.com/admin/include/setup.php" \
        "$roots/first/example.com/contents/backup/admin/include/setup.php"

    KVS_EXPORT_SEARCH_ROOTS="$roots/first:$roots/missing" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect ||
        fail "a single site under the roots must be used: $(cat "$err")"
    assert_key "$out" site_dir "$roots/first/example.com"

    make_site "$roots/first/other.example.com" "https://other.example.com"
    status=0
    KVS_EXPORT_SEARCH_ROOTS="$roots/first" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect || status=$?
    [ "$status" -eq 2 ] || fail "several sites must exit 2, got $status"
    grep -q '^site_candidate_1=' "$out" || fail "the candidates must be listed on stdout: $(cat "$out")"
    grep -q '^site_candidate_2=' "$out" || fail "both candidates must be listed: $(cat "$out")"
    while IFS= read -r line; do
        [[ $line =~ ^[a-z_0-9]+= ]] || fail "the candidate output must stay key=value, got '$line'"
    done < "$out"

    status=0
    KVS_EXPORT_SEARCH_ROOTS="$roots/empty-root" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect || status=$?
    [ "$status" -eq 2 ] || fail "no site must exit 2, got $status"
    grep -q "no KVS site found" "$err" || fail "the failed search must be explained: $(cat "$err")"
    grep -q "set IMPORT_REMOTE_DIR" "$err" ||
        fail "detect runs for the kvs-install setup, whose variable names the directory: $(cat "$err")"
    status=0
    KVS_EXPORT_SEARCH_ROOTS="$roots/empty-root" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive || status=$?
    [ "$status" -eq 2 ] || fail "no site must exit 2 for the archive too, got $status"
    grep -q "KVS_SITE_DIR or KVS_EXPORT_SEARCH_ROOTS" "$err" ||
        fail "the archive command must name its own variables: $(cat "$err")"

    # Control panels put the site seven levels under the root: ISPConfig
    # (/var/www/clients/client1/web1/web), DirectAdmin and Hestia under /home.
    make_site "$roots/panel/clients/client1/web1/web" "https://panel.example.com"
    KVS_EXPORT_SEARCH_ROOTS="$roots/panel" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect ||
        fail "a site seven levels under the root must be found: $(cat "$err")"
    assert_key "$out" site_dir "$roots/panel/clients/client1/web1/web"
    grep -q '^KVS_DEFAULT_SEARCH_ROOTS=.*:/www/wwwroot"' "$EXPORT_SCRIPT" ||
        fail "the aaPanel root /www/wwwroot must be searched by default"

    status=0
    KVS_EXPORT_SEARCH_ROOTS="$roots/first" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" archive || status=$?
    [ "$status" -eq 2 ] || fail "the archive command must exit 2 on an ambiguous search, got $status"
    grep -q "several KVS sites found" "$err" || fail "the ambiguity must be explained on stderr"
    grep -Fq "$roots/first/other.example.com" "$err" || fail "the candidates must be listed on stderr"
    unset KVS_EXPORT_SEARCH_ROOTS
    pass "the site is searched under the configured roots"
}

test_a_site_without_its_config_files_is_refused() {
    local site="$TMP_ROOT/broken-site"
    local out="$TMP_ROOT/broken.out"
    local err="$TMP_ROOT/broken.err"
    local status=0

    make_site "$site"
    rm "$site/admin/include/setup_db.php"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a site without setup_db.php must exit 1, got $status"
    grep -q "setup_db.php is missing" "$err" || fail "the missing file must be named: $(cat "$err")"

    make_site "$TMP_ROOT/broken-version"
    rm "$TMP_ROOT/broken-version/admin/include/version.php"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/broken-version" || status=$?
    [ "$status" -eq 1 ] || fail "a site without version.php must exit 1, got $status"

    mkdir -p "$TMP_ROOT/not-a-site"
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/not-a-site" || status=$?
    [ "$status" -eq 1 ] || fail "a directory without setup.php must exit 1, got $status"
    grep -q "holds no KVS site" "$err" || fail "the refusal must explain: $(cat "$err")"

    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$TMP_ROOT/absent" || status=$?
    [ "$status" -eq 1 ] || fail "a missing directory must exit 1, got $status"
    pass "a site without its config files is refused"
}

test_the_script_works_when_bash_reads_it_from_stdin() {
    local site="$TMP_ROOT/stdin-site"
    local out="$TMP_ROOT/stdin.out"
    local err="$TMP_ROOT/stdin.err"
    local status=0

    make_site "$site"
    : > "$STUB_LOG"
    PATH="$STUB_BIN:$MIN_BIN" "$BASH" -s -- detect "$site" \
        < "$EXPORT_SCRIPT" > "$out" 2> "$err" || status=$?
    [ "$status" -eq 0 ] || fail "the script must run when bash reads it from stdin: $(cat "$err")"
    assert_key "$out" kvs_export 1
    assert_key "$out" site_dir "$site"
    assert_key "$out" db_ok yes
    [ "$(wc -l < "$out")" -ge 20 ] || fail "the whole detect output must be printed, got $(cat "$out")"

    status=0
    : > "$STUB_LOG"
    PATH="$STUB_BIN:$MIN_BIN" "$BASH" -s -- dump "$site" \
        < "$EXPORT_SCRIPT" > "$out" 2> "$err" || status=$?
    [ "$status" -eq 0 ] || fail "the dump must run from stdin too: $(cat "$err")"
    dump_contains "$out" '-- Dump completed' || fail "the dump must be complete when read from stdin"
    pass "the script works when bash reads it from stdin"
}

test_an_unattended_run_asks_nothing() {
    local site="$TMP_ROOT/unattended-site"
    local archive="$TMP_ROOT/unattended.tar"
    local out="$TMP_ROOT/unattended.out"
    local err="$TMP_ROOT/unattended.err"

    make_site "$site"
    # No -y here: with no terminal on stdin and none on stderr the run must
    # go ahead instead of waiting for an answer nobody can give.
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -o "$archive" archive "$site" ||
        fail "an unattended archive must not stop for a confirmation: $(cat "$err")"
    archive_lists "$archive" -Fxq "kvs-export.manifest" || fail "the archive must be complete"
    grep -q "Installation detected on" "$err" || fail "the summary must be printed on stderr"
    grep -q "password it\*\*\*\*\*\*\*\*" "$err" || fail "the summary must mask the password: $(cat "$err")"
    grep -Fq "$REAL_PASSWORD" "$err" && fail "the summary must never print the password"
    pass "an unattended run asks nothing"
}

test_a_full_filesystem_stops_the_archive() {
    local site="$TMP_ROOT/space-site"
    local out="$TMP_ROOT/space.out"
    local err="$TMP_ROOT/space.err"
    local status=0

    make_site "$site"
    export STUB_DF_FULL=yes
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -y -o "$TMP_ROOT/space.tar" archive "$site" || status=$?
    unset STUB_DF_FULL
    [ "$status" -eq 1 ] || fail "a full filesystem must stop the archive, got $status"
    grep -q "not enough free space" "$err" || fail "the refusal must explain: $(cat "$err")"
    [ ! -e "$TMP_ROOT/space.tar" ] || fail "nothing must be written when the space check fails"
    pass "a full filesystem stops the archive"
}

test_the_usage_is_available_and_bad_options_are_refused() {
    local out="$TMP_ROOT/usage.out"
    local err="$TMP_ROOT/usage.err"
    local status=0

    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --help || fail "--help must exit 0"
    grep -q "Usage: kvs-export.sh" "$out" || fail "--help must print the usage"
    grep -q -- "--dump-only" "$out" || fail "the usage must document --dump-only"
    grep -Fq 'real contents, admin/data or tmp directory' "$out" || fail "the usage omits an eligible directory owner"
    [ "$(grep -Fc 'real `contents`, `admin/data` or `tmp` directory' "$REPO_ROOT/README.md")" -eq 2 ] ||
        fail "both import descriptions must list the eligible directory owners"

    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --nonsense || status=$?
    [ "$status" -eq 1 ] || fail "an unknown option must exit 1, got $status"
    grep -q "unknown option" "$err" || fail "the unknown option must be named"

    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" -o || status=$?
    [ "$status" -eq 1 ] || fail "an option without its value must exit 1, got $status"
    if run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --database-format invalid; then
        fail "an unknown database format must be refused"
    fi
    pass "the usage is available and bad options are refused"
}

# The compatibility job has Bash and a BusyBox userland. Run the exporter
# with those applets first and the fixture database clients behind them.
if [[ ${1:-} == --busybox ]]; then
    busybox=${2:?pass the BusyBox binary}
    [[ $(id -u) == 1000 ]] || fail 'the BusyBox export must run as uid 1000'
    mkdir "$TMP_ROOT/applets"
    "$busybox" --list > "$TMP_ROOT/list"
    while IFS= read -r applet; do
        ln -s "$busybox" "$TMP_ROOT/applets/$applet"
    done < "$TMP_ROOT/list"
    export PATH="$TMP_ROOT/applets:$PATH"
    for tool in tar find du stat mktemp; do
        [[ $(command -v "$tool") == "$TMP_ROOT/applets/$tool" ]] || fail "missing BusyBox $tool"
    done
    make_site "$TMP_ROOT/site"
    mkdir "$TMP_ROOT/site/tmp"
    echo transient > "$TMP_ROOT/site/tmp/partial"
    make_stubs
    # The Bash image installs its interpreter under /usr/local/bin.
    sed -i "1s|^#!/bin/bash$|#!$BASH|" "$STUB_BIN"/*
    # Limit tool discovery to the applets and the database clients. In
    # particular, a developer's zstd must not change the dump member name.
    run_export "$TMP_ROOT/applets:$STUB_BIN" "$TMP_ROOT/out" "$TMP_ROOT/err" \
        -y -o "$TMP_ROOT/export.tar" archive "$TMP_ROOT/site" || fail "$(cat "$TMP_ROOT/err")"
    tar -tf "$TMP_ROOT/export.tar" | LC_ALL=C sort > "$TMP_ROOT/members"
    diff -u - "$TMP_ROOT/members" <<'MEMBERS'
database.sql.gz
kvs-export.manifest
www/
www/admin/
www/admin/include/
www/admin/include/setup.php
www/admin/include/setup_db.php
www/admin/include/version.php
www/contents/
www/contents/videos/
www/contents/videos/1.mp4
www/tmp/
MEMBERS
    pass 'BusyBox exporter retains the tmp directory and omits its child'
    exit 0
fi

# JSON is parsed by a development-only oracle. The exporter itself runs
# with MIN_BIN, which deliberately contains neither Python nor PHP.
assert_json() {
    local file="$1" expression="$2"
    local python

    shift 2
    # The Bash 4.2 compatibility runner has only the CentOS 7 interpreter.
    python=$(command -v python3 || command -v python2) || fail "Python is required by the JSON assertion tests"
    "$python" - "$file" "$expression" "$@" <<'PY' || fail "structured JSON assertion failed"
import io, json, sys
with io.open(sys.argv[1], encoding='utf-8') as stream:
    report = json.load(stream)
expected = sys.argv[3:]
assert eval(sys.argv[2]), report
PY
}

test_readme_json_detect_command_runs_without_exporting() {
    local site="$TMP_ROOT/readme-site" work="$TMP_ROOT/readme-inspection"
    local out="$TMP_ROOT/readme.out" err="$TMP_ROOT/readme.err" command quoted_site

    make_site "$site"
    mkdir -p "$work/bin"
    ln -s "$EXPORT_SCRIPT" "$work/kvs-export.sh"
    ln -s "$BASH" "$work/bin/bash"
    command=$(sed -n '/^bash kvs-export\.sh detect .* > inspection\.json$/p' "$REPO_ROOT/README.md")
    [ -n "$command" ] && [[ "$command" != *$'\n'* ]] || fail "README must contain one JSON detect example"
    printf -v quoted_site '%q' "$site"
    command=${command//\/srv\/site/$quoted_site}
    : > "$STUB_LOG"
    (
        cd "$work"
        PATH="$work/bin:$STUB_BIN:$MIN_BIN" "$BASH" -c "$command"
    ) > "$out" 2> "$err" || fail "README detect example failed: $(cat "$err")"
    assert_json "$work/inspection.json" 'report["ready"] is True and report["exit_code"] == 0 and report["errors"] == []'
    assert_json "$work/inspection.json" 'report["site"]["directory"] == expected[0] and report["catalogue"]["videos"]["total"] == 6' "$site"
    [ ! -s "$out" ] || fail "README redirection must write the report to inspection.json"
    [ -z "$(find "$work" -maxdepth 1 -type f ! -name inspection.json -print -quit)" ] ||
        fail "README inspection must not create an export"
    pass "the README JSON detect command runs against a fixture without creating an export"
}

test_database_probe_rejects_malformed_numbers() {
    local site="$TMP_ROOT/probe-numbers" out="$TMP_ROOT/probe-numbers.out" err="$TMP_ROOT/probe-numbers.err"

    make_site "$site"
    STUB_PROBE_RESULT=$'11.8.2-MariaDB\tinvalid\t45\t0\t1\t0\n' \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "legacy detect remains diagnostic"
    assert_key "$out" db_ok no
    detect_value "$out" db_error > /dev/null || fail "invalid SQL numbers need a diagnostic"
    pass "the database probe rejects malformed numbers instead of accepting fabricated zero"
}

test_json_detect_reports_typed_catalogue_and_estimates() {
    local site="$TMP_ROOT/json-site" out="$TMP_ROOT/json.out" err="$TMP_ROOT/json.err"

    make_site "$site"
    # Transfer bytes come from the real file sizes, independently of the du stub.
    truncate -s 4M "$site/contents/videos/1.mp4"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || fail "JSON inspection failed: $(cat "$err")"
    assert_json "$out" 'report["kvs_export"] == 1 and report["ready"] is True and report["exit_code"] == 0 and report["status"] == "complete"'
    assert_json "$out" 'report["site"]["directory"] == expected[0]' "$site"
    assert_json "$out" 'report["catalogue"]["videos"] == {"status":"ok","total":6,"active":2,"disabled":1,"error":1,"error_message":None}'
    assert_json "$out" 'report["catalogue"]["albums"] == {"status":"ok","total":5,"active":2,"disabled":1,"error_message":None}'
    assert_json "$out" 'report["catalogue"]["users"] == {"status":"ok","total":6,"active":4,"error_message":None}'
    assert_json "$out" '[report["catalogue"][key]["total"] for key in ("categories","tags","models","dvds","comments")] == [3,4,5,2,7]'
    assert_json "$out" 'report["database"]["tables"] == 127 and type(report["database"]["tables"]) is int and report["database"]["ok"] is True'
    assert_json "$out" 'report["compression"] == {"algorithm":"gzip","level":6} and report["storage"]["size_mb"] == 4'
    assert_json "$out" 'report["estimate"]["state"] == "heuristic" and report["estimate"]["database_dump_mb"] == 14 and report["estimate"]["archive_mb"] == 18'
    assert_json "$out" 'expected[0] not in json.dumps(report) and "password_hint" not in json.dumps(report) and "db_password" not in json.dumps(report)' "$REAL_PASSWORD"
    STUB_VIDEO_STATUSES='' run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || fail "an empty table is not an error"
    assert_json "$out" 'report["catalogue"]["videos"]["status"] == "ok" and all(report["catalogue"]["videos"][key] == 0 for key in ("total","active","disabled","error"))'
    : > "$STUB_LOG"
    PATH="$STUB_BIN:$MIN_BIN" "$BASH" -s -- detect --json "$site" < "$EXPORT_SCRIPT" > "$out" 2> "$err" ||
        fail "JSON detect must also run with the script on stdin"
    assert_json "$out" 'report["ready"] is True and report["catalogue"]["videos"]["total"] == 6'
    pass "JSON detect reports typed SQL-derived counts, status breakdowns and honest tar estimates"
}

test_json_detect_distinguishes_missing_tables_and_sql_failures() {
    local site="$TMP_ROOT/json-sql" out="$TMP_ROOT/json-sql.out" err="$TMP_ROOT/json-sql.err" status

    make_site "$site"
    STUB_CATALOGUE_MISSING=comments run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" ||
        fail "a missing optional legacy table is a warning"
    assert_json "$out" 'report["catalogue"]["comments"]["status"] == "missing" and report["catalogue"]["comments"]["total"] is None and report["warnings"] and report["status"] == "partial" and report["ready"] is True'
    status=0
    STUB_CATALOGUE_MISSING=videos run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "a missing required catalogue table must return3"
    assert_json "$out" 'report["ready"] is False and report["exit_code"] == 3 and report["catalogue"]["videos"]["total"] is None and report["errors"]'
    status=0
    STUB_CATALOGUE_DENIED=tags run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "a SQL permission error must return3"
    assert_json "$out" 'report["ready"] is False and report["catalogue"]["tags"]["status"] == "error" and report["catalogue"]["tags"]["total"] is None and "1142" in report["catalogue"]["tags"]["error_message"]'
    status=0
    STUB_DB_FAIL=yes run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "JSON detect must fail when its database cannot be inspected"
    assert_json "$out" 'report["database"]["ok"] is False and report["database"]["tables"] is None and report["catalogue"]["videos"]["status"] == "unavailable" and report["catalogue"]["videos"]["total"] is None and report["ready"] is False'
    status=0
    STUB_CATALOGUE_RAW_TABLE=videos STUB_CATALOGUE_RAW=$'6\t0x2\t1\t1\n' \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "malformed SQL counters must fail rather than become zero"
    assert_json "$out" 'report["catalogue"]["videos"]["total"] is None and report["catalogue"]["videos"]["active"] is None and report["catalogue"]["videos"]["status"] == "error"'
    for raw in $'6\t2\t1\t1\t' $'6\t2\t1\t1\n7\t0\t0\t0' $'6\t7\t1\t1' $'6\t02\t1\t1' $'6\t9223372036854775808\t1\t1'; do
        status=0
        STUB_CATALOGUE_RAW_TABLE=videos STUB_CATALOGUE_RAW="$raw" \
            run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
        [ "$status" -eq 3 ] || fail "an extra field, extra row or invalid status count must be refused"
        assert_json "$out" 'report["catalogue"]["videos"]["total"] is None and report["ready"] is False'
    done
    status=0
    STUB_SERVERS_ERROR='ERROR 1142 (42000): SELECT command denied on storage servers' \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "denied storage SQL must not leave a ready JSON report"
    assert_json "$out" 'report["ready"] is False and any(item["component"] == "storage_servers" for item in report["errors"])'
    STUB_SERVERS_ERROR='ERROR 1146 (42S02): legacy storage table does not exist' \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || fail "a missing optional legacy storage table remains compatible"
    assert_json "$out" 'report["ready"] is True and report["warnings"]'
    STUB_SERVERS_ERROR='ERROR 1142 (42000): SELECT command denied on storage servers' \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect "$site" || fail "legacy SSH detect remains diagnostic"
    assert_key "$out" db_ok yes
    if grep -q 'kvs-export:catalogue:' "$STUB_LOG"; then fail "legacy detect must not perform detailed catalogue queries"; fi
    status=0
    STUB_SERVERS_ERROR="ERROR 1142 (42000): fixture client echoed $REAL_PASSWORD" \
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 3 ] || fail "a client error containing a secret must still fail"
    assert_json "$out" 'expected[0] not in json.dumps(report) and any("[redacted]" in item["message"] for item in report["errors"])' "$REAL_PASSWORD"
    if grep -Fq "$REAL_PASSWORD" "$err"; then fail "JSON diagnostics must not echo the database password"; fi
    chmod 000 "$site/admin/include/version.php"
    if [ ! -r "$site/admin/include/version.php" ]; then
        status=0
        run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
        [ "$status" -eq 1 ] || fail "an unreadable required configuration must not report ready"
        assert_json "$out" 'report["ready"] is False and report["database"]["tables"] is None and report["errors"]'
        [ ! -s "$STUB_LOG" ] || fail "unreadable configuration must fail before database inspection"
        assert_json "$out" 'report["compression"] == {"algorithm":None,"level":None}'
    else
        echo '# Permission subcase skipped: this user can read mode000 files.'
    fi
    chmod 600 "$site/admin/include/version.php"
    pass "JSON distinguishes empty and missing tables from denied, unreachable or malformed SQL"
}

test_json_storage_is_explicit_and_paths_round_trip() {
    local site="$TMP_ROOT/json-storage" out="$TMP_ROOT/json-storage.out" err="$TMP_ROOT/json-storage.err"
    local unusual=$'lib"quoted\\path\nnext' bin="$TMP_ROOT/json-find-failure" status

    make_site "$site"
    mkdir "$site/$unusual"
    printf data > "$site/$unusual/synthetic.bin"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || fail "LF paths must not break JSON inspection"
    assert_json "$out" 'any(item["path"] == expected[0] and item["size_mb"] == 1 for item in report["storage"]["entries"]) and report["storage"]["state"] == "exact"' "$unusual"
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --no-size detect --json "$site" || fail "an intentional skipped size remains diagnostic"
    assert_json "$out" 'report["storage"]["state"] == "skipped" and report["storage"]["size_mb"] is None and report["estimate"]["state"] == "unavailable" and report["estimate"]["archive_mb"] is None and report["ready"] is False and report["warnings"]'
    STUB_DU_SLEEP=20 run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --size-timeout 1 detect --json "$site" || fail "an intentional timeout must be explicit"
    assert_json "$out" 'report["storage"]["state"] == "incomplete" and report["estimate"]["state"] == "incomplete" and report["estimate"]["archive_mb"] is None and report["ready"] is False and report["warnings"]'
    status=0
    STUB_DU_FAIL=yes run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 1 ] || fail "failed size processes must not report an exact successful result"
    assert_json "$out" 'report["ready"] is False and report["storage"]["state"] == "failed" and report["storage"]["size_mb"] is None and report["errors"]'
    mkdir "$bin"
    printf '#!/bin/bash\necho "find: fixture: Permission denied" >&2\nexit 1\n' > "$bin/find"
    chmod +x "$bin/find"
    status=0
    run_export "$bin:$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" || status=$?
    [ "$status" -eq 1 ] || fail "a failed storage enumeration must not report success"
    assert_json "$out" 'report["ready"] is False and report["storage"]["size_mb"] is None and report["errors"]'
    pass "JSON preserves LF paths and distinguishes skipped, timed out and failed storage inspection"
}

test_json_detect_stays_utf8_with_a_latin1_directory() {
    local site="$TMP_ROOT/latin1-site"
    local out="$TMP_ROOT/latin1.json"
    local err="$TMP_ROOT/latin1.err"
    local locale

    make_site "$site"
    mkdir "$site/$(printf 'vid\351os')" "$site/$(printf 'caf\303\251')"
    for locale in C C.UTF-8; do
        LC_ALL=$locale run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" detect --json "$site" ||
            fail "detect --json must succeed in $locale: $(cat "$err")"
        python3 -I - "$out" <<'PY' || fail "the JSON report is not valid UTF-8 in $locale"
import json
import sys

with open(sys.argv[1], encoding='utf-8') as report:
    paths = [entry['path'] for entry in json.load(report)['storage']['entries']]
assert 'caf\u00e9' in paths, paths
assert 'vid\ufffdos' in paths, paths
PY
    done
    pass "the JSON report stays UTF-8 with a Latin-1 directory"
}

test_compression_levels_reach_zstd_and_preserve_payload() {
    local site="$TMP_ROOT/compression-levels" out="$TMP_ROOT/compression-levels.out" err="$TMP_ROOT/compression-levels.err"
    local level status argument

    make_site "$site"
    for level in 1 3 19; do
        run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --compression "$level" dump "$site" || fail "valid zstd level $level failed"
        grep -Fq -- "[-$level] [-q] [-c]" "$STUB_LOG" || fail "selected compression level must reach the real compressor invocation"
        grep -Fq -- '-- Dump completed' "$out" || fail "the successful stream must preserve the SQL payload"
    done
    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --compression=19 detect --json "$site" || fail "compression=VALUE must work"
    assert_json "$out" 'report["compression"] == {"algorithm":"zstd","level":19}'
    for argument in 0 20 -1 1.5 1e1 bad ''; do
        status=0
        run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --compression="$argument" dump "$site" || status=$?
        [ "$status" -eq 1 ] && [ ! -s "$out" ] || fail "invalid compression must fail before producing output"
    done
    status=0
    run_export "$STUB_BIN:$MIN_BIN" "$out" "$err" --compression 3 dump "$site" || status=$?
    [ "$status" -eq 1 ] && [ ! -s "$out" ] || fail "explicit zstd level must not silently use gzip"
    for argument in first last; do
        status=0
        if [ "$argument" = first ]; then
            run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --gzip --compression 3 dump "$site" || status=$?
        else
            run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --compression 3 --gzip dump "$site" || status=$?
        fi
        [ "$status" -eq 1 ] && [ ! -s "$out" ] || fail "gzip and an explicit zstd level must conflict in either order"
        [ ! -s "$STUB_LOG" ] || fail "conflicting options must fail before database access or compressor invocation"
    done
    status=0
    run_export "$EXTRA_BIN:$STUB_BIN:$MIN_BIN" "$out" "$err" --json dump "$site" || status=$?
    [ "$status" -eq 1 ] && [ ! -s "$out" ] || fail "JSON must not be mixed with the binary dump payload"
    pass "zstd levels are validated and used without changing payload or legacy gzip fallback"
}

make_stubs
make_min_bin
make_extra_bin
make_tar_stub

test_readme_json_detect_command_runs_without_exporting

test_detect_reports_the_installation_as_key_value_lines
test_detect_reports_the_encoding_and_the_web_server_configuration
test_tools_outside_the_secure_path_are_reported
test_flat_directories_are_measured_in_batches
test_the_size_matches_the_selected_transport
pass "transfer size matches the selected names and transport"
test_the_legacy_size_subtotal_survives_a_read_error
test_the_size_walk_stops_at_its_time_budget
test_the_size_walk_can_be_skipped
test_a_full_temporary_directory_does_not_shrink_the_site_size
test_detect_reports_the_entries_and_what_stays_behind
test_storage_servers_keep_their_columns
test_excluded_and_included_paths_change_what_travels
test_entry_plan_refuses_unrepresentable_directories
test_ancestor_links_follow_the_selected_transport
test_an_unknown_tar_cannot_archive_with_exclusions
test_exclusions_reach_a_tar_that_is_not_gnu_tar
test_named_paths_are_normalised_and_a_missing_one_is_reported
test_detect_lists_the_links_leading_out_of_the_site
test_a_contents_directory_on_another_disk_needs_no_question
test_the_link_search_has_no_deadline
test_links_reports_every_link_of_a_site_directory
test_a_name_ending_with_a_line_break_is_followed_as_the_copy_follows_it
test_the_owner_of_admin_data_or_tmp_stands_for_the_site
test_the_password_reaches_the_client_only_through_the_environment
test_the_connection_follows_the_host_written_in_setup_db
test_setup_db_parsing_ignores_comments_and_accepts_php_forms
test_an_unreachable_database_is_reported_without_stopping_detect
test_the_dump_uses_the_compressor_that_is_installed
test_a_server_without_utf8mb4_is_dumped_as_utf8
test_native_format_selection_and_bundle_integrity
test_column_statistics_is_passed_only_to_a_tool_that_knows_it
test_gtid_state_is_left_out_by_a_tool_that_records_it
test_non_transactional_tables_switch_the_dump_to_table_locks
test_inherited_dump_options_do_not_change_what_is_restored
test_an_inherited_transaction_does_not_turn_the_table_lock_off
test_stored_routines_and_events_travel_with_the_dump
test_routines_or_events_the_server_cannot_list_stay_behind_with_a_warning
test_views_are_dumped_apart_when_the_tables_are_locked
test_versioned_tables_are_refused_before_any_export_is_written
test_the_mysql_tools_are_used_when_the_mariadb_ones_are_absent
test_the_archive_holds_the_site_the_dump_and_the_manifest
test_dump_checks_read_the_whole_stream
test_archive_listing_checks_read_the_whole_listing
test_the_archive_can_be_written_on_stdout
test_a_file_changing_under_the_site_is_a_warning_not_a_failure
test_a_symlink_to_nothing_stops_the_archive
test_the_archive_follows_links_out_only_when_told
test_a_fatal_tar_error_fails_the_archive
test_dump_only_writes_a_dump_next_to_the_archive
test_a_named_dump_holds_what_its_name_says
test_an_output_file_is_refused_by_the_commands_that_print
test_the_dump_is_staged_next_to_the_archive_and_outside_the_site
test_the_archive_never_takes_in_its_own_staging_directory
test_failed_exports_preserve_the_previous_output
test_interrupted_exports_stop_their_database_processes
test_exports_refuse_non_regular_destinations
test_reexport_with_old_cp
test_export_replacements_preserve_access_acls
test_a_fresh_export_is_created_private
test_an_output_another_user_owns_is_not_inherited
test_array_expansions_are_guarded_for_old_bash
test_the_site_is_searched_under_the_configured_roots
test_a_site_without_its_config_files_is_refused
test_the_script_works_when_bash_reads_it_from_stdin
test_an_unattended_run_asks_nothing
test_a_full_filesystem_stops_the_archive
test_the_usage_is_available_and_bad_options_are_refused

test_database_probe_rejects_malformed_numbers
test_json_detect_reports_typed_catalogue_and_estimates
test_json_detect_distinguishes_missing_tables_and_sql_failures
test_json_storage_is_explicit_and_paths_round_trip
test_json_detect_stays_utf8_with_a_latin1_directory
test_compression_levels_reach_zstd_and_preserve_payload

echo "All $TESTS_RUN export tests passed."
