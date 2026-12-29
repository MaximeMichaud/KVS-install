#!/bin/bash
# Import of an existing KVS site into the Docker stack.
#
# The functions validate the site directory and the database dump of the
# old server, prepare the dump for the MariaDB init directory and place the
# site files where the containers expect them. The site and the dump can
# come from a directory, from an archive (zip, 7z, tar) or from the old
# server over SSH; every source ends as the same two local inputs. The
# functions take their inputs as arguments and print their results on
# stdout, so setup.sh and the standalone installer can share them and the
# tests can run them alone.

IMPORT_SQL_LIB_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

# Print the value of $config['<key>'] from a KVS PHP config file read on
# stdin, as PHP ends up with it: comments do not count and the last
# assignment wins, leaving out those that depend on a condition while another
# does not. Only a plain string is a value; one that PHP computes prints
# nothing. kvs-export.sh, which runs alone on the old server, holds the same
# program.
import_php_config_value() {
    local key="$1"
    if [ "$key" = tables_prefix ]; then
        # shellcheck source=/dev/null
        source "$IMPORT_SQL_LIB_DIR/../init/lib/kvs-archive.sh" || return 1
        kvs_read_tables_prefix - "${2:-setup.php}" new "${3:-}"
        return
    fi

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
    '
}

# import_read_php_config_value <file> <key>
import_read_php_config_value() {
    local file="$1"
    local key="$2"

    import_php_config_value "$key" "${4:-$file}" "${3:-}" < "$file"
}

# import_read_kvs_version <site directory>: the version in admin/include/version.php.
import_read_kvs_version() {
    local dir="$1"

    [ -f "$dir/admin/include/version.php" ] || return 1
    import_read_php_config_value "$dir/admin/include/version.php" project_version
}

# import_archive_version <KVS zip>: the version of the archive's version.php.
import_archive_version() {
    local archive="$1"

    unzip -p "$archive" admin/include/version.php 2>/dev/null | import_php_config_value project_version
}

# import_url_domain <url>: the host of a project URL without scheme, port,
# path or a leading www.
import_url_domain() {
    local LC_ALL=C
    local url="$1"

    url=${url#*://}
    url=${url%%/*}
    url=${url%%:*}
    url=${url#www.}
    [[ "$url" =~ ^[A-Za-z0-9.-]+$ ]] || return 0
    printf '%s' "${url,,}"
}

# import_validate_site <site directory>
# Prints "<KVS version><TAB><project_path><TAB><table prefix>" for a
# directory that holds a KVS site the Docker init can adopt; explains the
# refusal on stderr. The prefix is whatever the site was installed with,
# limited to identifier characters since it lands inside SQL.
import_validate_site() {
    local LC_ALL=C
    local dir="$1"
    local setup prefix multi path version

    if [ ! -d "$dir" ]; then
        echo "ERROR: IMPORT_SITE_DIR is not a directory: $dir" >&2
        return 1
    fi
    setup="$dir/admin/include/setup.php"
    if [ ! -f "$setup" ]; then
        echo "ERROR: $dir holds no KVS site (admin/include/setup.php is missing)" >&2
        return 1
    fi
    if [ ! -f "$dir/admin/include/setup_db.php" ]; then
        echo "ERROR: $dir/admin/include/setup_db.php is missing" >&2
        return 1
    fi
    prefix=$(import_read_php_config_value "$setup" tables_prefix "${2:-}" "${3:-$setup}") || return 1
    # A clone shares its database with another site under a second prefix
    # (KVS is_clone_db); the stack hosts one site per database.
    multi=$(import_read_php_config_value "$setup" tables_prefix_multi)
    if [ -n "$multi" ] && [ "$multi" != "$prefix" ]; then
        echo "ERROR: the site is a clone sharing the database of another site (tables_prefix_multi '$multi' differs from tables_prefix '$prefix'); import the site that owns the database" >&2
        return 1
    fi
    path=$(import_read_php_config_value "$setup" project_path)
    if [ -z "$path" ]; then
        echo "ERROR: project_path was not found in $setup" >&2
        return 1
    fi
    version=$(import_read_kvs_version "$dir") || version=""
    if [ -z "$version" ]; then
        echo "ERROR: the KVS version was not found in $dir/admin/include/version.php" >&2
        return 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$version" "$path" "$prefix" "$(import_site_ioncube "$dir")"
}

# import_site_ioncube <site directory>: yes, no or unknown, from the
# signatures ionCube leaves at the top of admin/include/functions_base.php
# (the "<?php //0xxxxx" header, the loader check), the file every request
# loads first. The PHP image is built with or without the loader from it
# when no KVS archive says.
import_site_ioncube() {
    local file="$1/admin/include/functions_base.php"
    local head="" first=""

    if [ ! -r "$file" ]; then
        printf 'unknown'
        return 0
    fi
    IFS= read -r -N 4096 head < "$file" || true
    first=${head%%$'\n'*}
    if [[ "$first" =~ ^[[:space:]]*\<\?php[[:space:]]+//[0-9a-f]{5,6} ]] ||
        [[ "$head" == *"extension_loaded('ionCube Loader')"* ]] ||
        [[ "$head" == *_il_exec* ]]; then
        printf 'yes'
    else
        printf 'no'
    fi
}

# import_field <tab separated line> <index from 1>
# One field of a line printed by the functions below. read with a tab IFS
# collapses consecutive tabs and would drop an empty field.
import_field() {
    local line="$1"
    local index="$2"
    local i=1

    while [ "$i" -lt "$index" ]; do
        case "$line" in
            *$'\t'*) line=${line#*$'\t'} ;;
            *) line="" ;;
        esac
        i=$((i + 1))
    done
    printf '%s' "${line%%$'\t'*}"
}

# import_kv <file> <key>: the value of a key=value line, the first one.
# The values come from another server and end up on the terminal, so
# control characters (terminal escapes among them) are dropped.
import_kv() {
    local file="$1"
    local key="$2"

    sed -n "s/^${key}=//p" "$file" 2>/dev/null | head -n 1 | tr -d '\000-\037\177'
}

# import_dump_cat <dump>: stream the dump decompressed.
import_dump_cat() {
    case "$1" in
        *.zst) zstd -dc -- "$1" ;;
        *.gz) gzip -dc -- "$1" ;;
        *.xz) xz -dc -- "$1" ;;
        *) cat -- "$1" ;;
    esac
}

# import_inspect_dump <dump> <table prefix>
# Prints one line: tables, INITIAL_VERSION, database statements, completed
# (yes/no) and the database names the dump holds, comma separated.
# One pass over the dump. Prints "<tables><TAB><initial version><TAB><database statements><TAB><completed>":
# the number of CREATE TABLE statements for the prefix, the INITIAL_VERSION
# value found in the options rows (empty when absent), the number of
# CREATE DATABASE or USE statements, which the prepared dump drops, and
# yes when the dump ends with the "Dump completed" line the dump tools
# write, no otherwise (a streamed dump that broke off has no such line).
# A decompressor error (a corrupt or truncated .gz, .zst or .xz) fails the
# inspection: the part read before the error can look complete.
import_inspect_dump() {
    local dump="$1"
    local prefix="$2"
    local tool result

    if import_is_native_dump "$dump"; then
        if ! declare -F native_import_inspect >/dev/null; then
            echo "ERROR: native MariaDB import support is missing from this checkout" >&2
            return 1
        fi
        native_import_inspect "$dump" "$prefix"
        return $?
    fi

    if [ ! -f "$dump" ]; then
        echo "ERROR: IMPORT_DB_DUMP is not a file: $dump" >&2
        return 1
    fi
    case "$dump" in
        *.zst) tool=zstd ;;
        *.gz) tool=gzip ;;
        *.xz) tool=xz ;;
        *) tool="" ;;
    esac
    if [ -n "$tool" ] && ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: $tool is needed to read $dump" >&2
        return 1
    fi
    local -a statuses
    if ! result=$(import_dump_cat "$dump" | awk -v prefix="$prefix" '
        BEGIN { tables = 0; initial = ""; statements = 0; completed = "no"; databases = "" }
        /^-- Dump completed/ { completed = "yes"; next }
        NF { completed = "no" }
        $0 ~ ("^CREATE TABLE (IF NOT EXISTS )?`?" prefix) { tables++; next }
        /^(CREATE DATABASE|USE )/ {
            statements++
            # The database names, in order of appearance: a dump made with
            # --databases or --all-databases holds several, and loading
            # them into one database would mix the sites.
            name = $0
            gsub(/\/\*[^*]*\*+([^\/*][^*]*\*+)*\//, "", name)
            sub(/^CREATE DATABASE[[:space:]]+/, "", name)
            sub(/^IF[[:space:]]+NOT[[:space:]]+EXISTS[[:space:]]+/, "", name)
            sub(/^USE[[:space:]]+/, "", name)
            sub(/[[:space:];].*$/, "", name)
            gsub(/`/, "", name)
            if (name != "" && index("," databases ",", "," name ",") == 0) {
                databases = (databases == "" ? name : databases "," name)
            }
            next
        }
        initial == "" && match($0, /\x27INITIAL_VERSION\x27[[:space:]]*,[[:space:]]*\x27[^\x27]*\x27/) {
            value = substr($0, RSTART, RLENGTH)
            sub(/^\x27INITIAL_VERSION\x27[[:space:]]*,[[:space:]]*\x27/, "", value)
            sub(/\x27$/, "", value)
            initial = value
        }
        END { printf "%d\t%s\t%d\t%s\t%s\n", tables, initial, statements, completed, databases }
    '
        statuses=("${PIPESTATUS[@]}")
        if [ "${statuses[1]}" -ne 0 ]; then
            echo "ERROR: $dump could not be inspected (awk failed)" >&2
            exit 1
        elif [ "${statuses[0]}" -ne 0 ]; then
            echo "ERROR: $dump could not be read to the end${tool:+ ($tool reported an error above: the file is corrupt or truncated)}" >&2
            exit 1
        fi
    ); then
        return 1
    fi
    printf '%s\n' "$result"
}

import_is_native_dump() {
    case "$1" in
        *.mariadb.tar.zst|*.mariadb.tar.gz) return 0 ;;
        *) return 1 ;;
    esac
}

import_transfer_identity() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    TZ=UTC0 LC_ALL=C stat -c '%d:%i:%s:%z' -- "$1"
}

# The source must still be the file inspected by setup before its full scan
# can be reused. Include nanosecond timestamps and inode identity.
import_dump_identity() {
    stat -Lc '%d:%i:%s:%y:%z' -- "$1"
}

# import_sql_escape <text>: escape a value for a single-quoted SQL string.
import_sql_escape() {
    local value="$1"

    value=${value//\\/\\\\}
    value=${value//\'/\\\'}
    printf '%s' "$value"
}

# import_sql_like_escape <text>: escape a value for the fixed part of a LIKE pattern.
import_sql_like_escape() {
    local value
    value=$(import_sql_escape "$1")

    value=${value//%/\\%}
    value=${value//_/\\_}
    printf '%s' "$value"
}

# import_path_rewrite_sql <table prefix> <old project path> <new project path>
# SQL that moves the storage and conversion server paths from the old
# project path to the container path, anchored on the path prefix. A
# project_path written with a trailing slash names the same directory; "/"
# stays "/", which never anchors the paths of every server.
import_path_rewrite_sql() {
    local prefix="$1"
    local old_path="$2"
    local new_path="$3"
    local old_sql new_sql old_like table

    old_path=${old_path%"${old_path##*[!/]}"}
    old_path=${old_path:-/}
    old_sql=$(import_sql_escape "$old_path")
    new_sql=$(import_sql_escape "$new_path")
    old_like=$(import_sql_like_escape "$old_path")
    for table in admin_servers admin_conversion_servers; do
        printf "UPDATE \`%s%s\` SET path = CONCAT('%s', SUBSTRING(path, CHAR_LENGTH('%s') + 1)) WHERE path = '%s' OR path LIKE '%s/%%';\n" \
            "$prefix" "$table" "$new_sql" "$old_sql" "$old_sql" "$old_like"
    done
}

# import_innodb_row_format <-|file...>: drop ROW_FORMAT=FIXED from the
# InnoDB table definitions of a dump, on stdin (-) or in the files given.
# A MyISAM table converted to InnoDB on a server with innodb_strict_mode off
# keeps the clause in its definition, with a warning, and is DYNAMIC all
# the same; the MariaDB of the stack is strict and refuses to create it
# ("Wrong create options"), which stopped the import. MyISAM keeps it.
import_innodb_row_format() {
    local expression="s/^(\\) ENGINE=InnoDB( [^']*)?) ROW_FORMAT=FIXED/\\1/"

    if [ "$1" = - ]; then
        sed -E "$expression"
    else
        sed -E -i "$expression" "$@"
    fi
}

# import_dump_write <output>: write stdin to the output, zstd-compressed
# when the name ends in .zst.
import_dump_write() {
    case "$1" in
        *.zst) zstd -q -T0 -3 - -o "$1" ;;
        *) cat > "$1" ;;
    esac
}

import_require_perl() {
    command -v perl >/dev/null 2>&1 && return 0
    echo 'ERROR: SQL import requires Perl on the setup host. Install the perl package and run setup again.' >&2
    return 1
}

# import_prepare_dump <dump> <table prefix> <KVS version> <old project path> <new project path> <output> <token>
# Write the dump the MariaDB init directory will replay: CREATE DATABASE,
# ALTER DATABASE and USE statements dropped (the init runs inside the
# database named in .env, and the old one does not exist here), the GTID
# and binary log session settings a MySQL 8 mysqldump writes dropped
# (MariaDB knows no GTID_PURGED and would stop the replay there),
# INITIAL_VERSION added when the old site never recorded it, server paths
# rewritten to the container path, DEFINER clauses of views, triggers,
# routines and events dropped (their user does not exist here), the old
# database name dropped from the view bodies the server qualified with it,
# and a completion marker row
# KVS_INSTALL_IMPORT=<token> as the very last statement: the MariaDB image
# restarts on a failed init file and would serve the partial database, so
# the caller checks the marker before touching anything.
import_prepare_dump() {
    local dump="$1"
    local prefix="$2"
    local version="$3"
    local old_path="$4"
    local new_path="$5"
    local output="$6"
    local token="$7"
    local inspection tables initial statements databases

    import_require_perl || return 1
    inspection=${8:-}
    if [ -z "$inspection" ]; then
        inspection=$(import_inspect_dump "$dump" "$prefix") || return 1
    fi
    tables=$(import_field "$inspection" 1)
    initial=$(import_field "$inspection" 2)
    statements=$(import_field "$inspection" 3)
    databases=$(import_field "$inspection" 5)
    if [ "${tables:-0}" -lt 1 ]; then
        echo "ERROR: $dump holds no CREATE TABLE for the ${prefix} tables" >&2
        return 1
    fi
    case $databases in
        *,*)
            echo "ERROR: $dump holds several databases (${databases//,/, }) and the import loads one; dump the KVS database alone (kvs-export.sh --dump-only, or mariadb-dump without --databases or --all-databases)" >&2
            return 1
            ;;
    esac
    # pipefail, in a subshell: a decompressor or filter error inside the
    # group, or a failed write, fails the whole pipeline, so no completion
    # marker is ever written after a partial dump and the output is removed.
    # Without it only the status of import_dump_write counted, and the
    # group's own "|| exit 1" was lost with it.
    if ! (
        set -o pipefail
        {
            # Enter the mariadb client sandbox before anything is replayed, so a
            # dump cannot run client commands (\!, system, source, \.): the
            # entrypoint replays this file with the mariadb client, as root in the
            # container, and an older mysqldump carries no such guard. The
            # /*M!999999\- ... */ directive is the one mariadb-dump itself writes
            # and is an inert comment to any other client.
            printf '%s\n' '/*M!999999\- enable the sandbox mode */'
            # The mariadb image maps utf8mb4 and utf8mb3 to the uca1400
            # collations (character-set-collations), so a CREATE TABLE that
            # names a charset without COLLATE - what MySQL 5.x and MariaDB
            # before 10.3.37 / 10.6.11 write - lands on uca1400_ai_ci instead of
            # the general_ci the source meant. That silently changes equality,
            # sorting and uniqueness for most KVS tables, and two spellings that
            # collate equal under uca1400 but not general_ci (an ASCII word and
            # its fullwidth form, say) in a UNIQUE column abort the whole replay.
            # Reset the session to the legacy per-charset
            # default so a charset-only table keeps its source collation. The
            # /*M!110300 ... */ guard runs this only on MariaDB 11.3+, where the
            # variable exists and the uca1400 mapping is; on older servers it is
            # an inert comment (the variable is unknown and the default is already
            # general_ci, so there is nothing to undo).
            printf "/*M!110300 SET SESSION character_set_collations='' */;\n"
            # shellcheck disable=SC2016  # The backticks are SQL quoting inside the sed program.
            # The dump tools wrap a routine, trigger or event whose recorded
            # database collation differs from the database's in ALTER DATABASE
            # `<old name>` lines, which would stop the replay here; without
            # them it takes the collation of this database.
            # A MySQL dump writes GTID_PURGED over several lines when the source
            # knew several servers (one UUID set per line, up to the semicolon).
            # The caller checks this function conditionally, disabling errexit.
            # Stop on read/filter failures before appending a completion marker.
            import_dump_cat "$dump" | perl "$IMPORT_SQL_LIB_DIR/prepare-dump.pl" | sed -E -e '/^(CREATE DATABASE|ALTER DATABASE|DROP DATABASE|\/\*!40000 DROP DATABASE|USE )/d' \
                -e '/^SET @@(GLOBAL|SESSION)\.GTID_PURGED/{' -e ':gtid' -e '/;[[:space:]]*$/!{' -e 'N' -e 'b gtid' -e '}' -e 'd' -e '}' \
                -e '/^SET @@(GLOBAL|SESSION)\.SQL_LOG_BIN/d' -e '/^(INSERT |REPLACE |[[:space:]]*\()/!s/DEFINER=`[^`]*`(@`[^`]*`)?//g' |
                import_innodb_row_format - || exit 1
            echo
            echo "-- kvs-install import"
            # --no-autocommit dumps can leave this session in manual commit mode.
            # Commit their final transaction and persist the adjustments and
            # completion marker below, including after the client disconnects.
            printf '\nSET autocommit=1;\n'
            if [ -z "$initial" ]; then
                printf "INSERT INTO \`%soptions\` (variable, value) VALUES ('INITIAL_VERSION', '%s') ON DUPLICATE KEY UPDATE value = value;\n" \
                    "$prefix" "$(import_sql_escape "$version")"
            fi
            if [ "$old_path" != "$new_path" ]; then
                import_path_rewrite_sql "$prefix" "$old_path" "$new_path"
            fi
            printf "INSERT INTO \`%soptions\` (variable, value) VALUES ('KVS_INSTALL_IMPORT', '%s') ON DUPLICATE KEY UPDATE value = VALUES(value);\n" \
                "$prefix" "$(import_sql_escape "$token")"
        } | import_dump_write "$output"
    ); then
        rm -f -- "$output"
        echo "ERROR: could not write $output from $dump: it could not be read to the end (corrupt or truncated) or the write failed" >&2
        return 1
    fi
    printf '%s\t%s\t%s\n' "$tables" "$initial" "$statements"
}

# import_marker_file <destination>
# The file that names the source a destination was filled from. It lives
# in IMPORT_MARKER_DIR when set (the setup keeps it out of the webroot),
# in the destination itself otherwise.
import_marker_file() {
    local destination="$1"

    if [ -n "${IMPORT_MARKER_DIR:-}" ]; then
        printf '%s/%s.source\n' "$IMPORT_MARKER_DIR" "$(basename -- "$destination")"
    else
        printf '%s/.kvs-import-source\n' "$destination"
    fi
}

# Rename only. A cross-mount rename can fail even when stat reports the
# same device (two bind mounts). Never let mv fall back to copy and remove.
import_take_over_rename() {
    if mv --help | grep -F -- '--no-copy' >/dev/null; then
        mv --no-copy -T -- "$1" "$2"
    else
        perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' -- "$1" "$2"
    fi
}

# Inspect records the identities in memory. Apply compares them again and
# publishes the intent before renaming over the absent or empty destination.
# A failed rename leaves the intent for the next inspection.
import_take_over_site() {
    local previous="${1%/}" destination="${2%/}" source="$3" operation="${4:-apply}"
    local previous_marker marker intent held held_marker parent device destination_id=absent
    local tree_id marker_id plan temporary moved=no completed=no entries

    if [ -L "$previous" ] || [ -L "$destination" ]; then
        echo "ERROR: IMPORT_REUSE_SITE_DIR needs directory paths without a final symlink" >&2
        return 1
    fi
    previous=$(realpath -m -- "$previous") || return 1
    destination=$(realpath -m -- "$destination") || return 1
    previous_marker=$(import_marker_file "$previous")
    marker=$(import_marker_file "$destination")
    intent="${IMPORT_MARKER_DIR:-${destination%/*}}/$(basename -- "$destination").source.takeover"
    parent=$(import_space_parent "$(dirname -- "$destination")")
    device=$(stat -Lc '%d' -- "$parent") || return 1
    held=$previous
    held_marker=$previous_marker

    if [ "$previous" = "$destination" ] || { [ ! -e "$intent" ] &&
        [ "$operation" != apply ] && [ -d "$destination" ] &&
        { [ ! -e "$previous" ] || [ "${IMPORT_FILES_ONLY:-no}" = yes ]; } &&
        [ -f "$marker" ] && [ "$(cat -- "$marker")" = "$source" ]; }; then
        # Includes completed runs from before the intent was introduced.
        completed=yes
        held=$destination
        held_marker=$marker
    elif [ ! -e "$previous" ] && [ -f "$intent" ]; then
        moved=yes
        held=$destination
        if [ ! -e "$previous_marker" ]; then held_marker=$marker; fi
    elif [ ! -e "$previous" ] && [ ! -e "$intent" ] && [ -d "$destination" ] && [ ! -e "$marker" ] &&
        [ -f "$previous_marker" ] && [ "$(cat -- "$previous_marker")" = "$source" ]; then
        echo "ERROR: $previous is missing and $destination has no source marker, but $previous_marker still records $source." >&2
        echo "An older take-over may have stopped between renames. Verify which directory holds the imported site before moving its marker." >&2
        return 1
    elif [ -e "$destination" ]; then
        if [ ! -d "$destination" ] || ! entries=$(find "$destination" -mindepth 1 -maxdepth 1 -printf x -quit) || [ -n "$entries" ]; then
            echo "ERROR: $destination already holds something; IMPORT_REUSE_SITE_DIR needs an absent or empty destination" >&2
            return 1
        fi
        destination_id=$(stat -c '%d:%i' -- "$destination") || return 1
    fi
    if [ ! -d "$held" ] || [ ! -f "$held_marker" ] || [ -L "$held_marker" ] || [ "$(cat -- "$held_marker")" != "$source" ]; then
        echo "ERROR: $held needs a directory and matching source marker for $source" >&2
        return 1
    fi
    tree_id=$(stat -c '%d:%i' -- "$held") || return 1
    marker_id=$(stat -c '%d:%i' -- "$held_marker") || return 1
    if [ "$completed" = no ] && { [ "${tree_id%:*}" != "$device" ] ||
        { [ "$destination_id" != absent ] && [ "${destination_id%:*}" != "$device" ]; }; }; then
        echo "ERROR: site directories are on different devices; use a normal copy import without IMPORT_REUSE_SITE_DIR" >&2
        return 1
    fi
    # After the directory rename the original empty destination no longer
    # exists. Only its recorded identity comes from disk; the held tree and
    # marker must independently match the recorded device and inode.
    if [ "$moved" = yes ]; then
        IFS= read -r destination_id < "$intent" || return 1
    fi
    printf -v plan '%s\n%q %q %q %q %q %q' "$destination_id" "$source" "$previous" "$destination" "$tree_id" "$marker_id" "$completed"
    if { [ -e "$intent" ] && [ "$(cat -- "$intent")" != "$plan" ]; } ||
        { [ "$operation" != inspect ] && [ -n "${IMPORT_TAKEOVER_PLAN:-}" ] && [ "$IMPORT_TAKEOVER_PLAN" != "$plan" ]; }; then
        echo "ERROR: the take-over paths, source or identities changed. Refusing to move the site or its marker." >&2
        if [ -f "$intent" ]; then
            echo "$intent records the import source, both paths, and the device and inode numbers." >&2
            echo "Restore the recorded layout to retry. Remove the intent file only after checking both paths and confirming where the site directory is." >&2
        fi
        return 1
    fi
    if [ "$operation" = inspect ]; then
        IMPORT_TAKEOVER_PLAN=$plan
        # shellcheck disable=SC2034  # Read by setup.sh during space checks.
        IMPORT_TAKEOVER_HELD=$held IMPORT_TAKEOVER_MARKER=$held_marker
        return 0
    fi
    [ "$completed" = no ] || return 0
    if [ ! -e "$intent" ]; then
        mkdir -p -- "$(dirname -- "$destination")" "$(dirname -- "$intent")" || return 1
        temporary=$(mktemp -- "$intent.XXXXXXXX") || return 1
        if ! printf '%s\n' "$plan" > "$temporary" || ! ln -T -- "$temporary" "$intent"; then
            rm -f -- "$temporary"
            return 1
        fi
        rm -f -- "$temporary" || return 1
    fi
    if [ "$moved" = no ] && ! import_take_over_rename "$previous" "$destination"; then
        echo "ERROR: could not rename $previous to $destination; for separate mounts use a normal copy import" >&2
        return 1
    fi
    if [ ! -d "$destination" ] || [ "$(stat -c '%d:%i' -- "$destination")" != "$tree_id" ]; then
        echo "ERROR: the directory at $destination changed during take-over" >&2
        return 1
    fi
    if [ -e "$previous_marker" ] && [ "$previous_marker" != "$marker" ]; then
        if [ "$(stat -c '%d:%i' -- "$previous_marker")" != "$marker_id" ] || [ "$(cat -- "$previous_marker")" != "$source" ]; then
            echo "ERROR: the source marker changed before its rename" >&2
            return 1
        fi
        import_take_over_rename "$previous_marker" "$marker" || return 1
    fi
    if [ "$(stat -c '%d:%i' -- "$marker")" != "$marker_id" ]; then
        echo "ERROR: the source marker changed during take-over" >&2
        return 1
    fi
    rm -f -- "$intent" || return 1
    echo "Site files of $previous taken over as $destination; the transfer carries the changes only"
}

# import_destination_ready <destination> <source marker>
# True when the destination is absent, empty, or was filled from the same
# source: the marker names the source from the first attempt on, so a run
# that failed later, or a second pass that picks up the changes on the old
# server, repeats without deleting the files by hand, while another site
# is never overwritten.
import_destination_ready() {
    local destination="$1"
    local source="$2"
    local marker probe parent entries

    marker=$(import_marker_file "$destination")
    # A failed stat below an unsearchable ancestor looks like absence.
    # Find the nearest existing component and verify traversal first.
    probe=$destination
    while [ ! -e "$probe" ] && [ ! -L "$probe" ]; do
        parent=$(dirname -- "$probe")
        [ "$parent" != "$probe" ] || return 1
        probe=$parent
    done
    if [ ! -d "$probe" ] || [ ! -x "$probe" ]; then
        echo "ERROR: cannot access destination directory or parent: $probe" >&2
        return 1
    fi
    if [ -d "$destination" ]; then
        if [ ! -r "$destination" ] || ! entries=$(find "$destination" -mindepth 1 -maxdepth 1 -print -quit); then
            echo "ERROR: cannot inspect destination directory: $destination" >&2
            return 1
        fi
        if [ -n "$entries" ]; then
            if [ -f "$marker" ] && [ "$(cat "$marker")" = "$source" ]; then
                return 0
            fi
            echo "ERROR: $destination is not empty; import into an empty site directory, or point IMPORT_SITE_DIR at it when the files are already there" >&2
            return 1
        fi
    fi
}

# Keep the old database credentials out of reach until init has rewritten
# them for PHP and opened the site root for nginx.
import_private_site_dir() {
    # shellcheck disable=SC2174  # Only the site root should become private.
    mkdir -p -m 700 -- "$1" || return 1
    [ "$(stat -Lc %a -- "$1")" = 700 ] || chmod 700 -- "$1"
}

# import_mark_destination <destination> <source marker>
import_mark_destination() {
    local destination="$1"
    local source="$2"
    local marker

    marker=$(import_marker_file "$destination")
    import_private_site_dir "$destination" || return 1
    mkdir -p "$(dirname -- "$marker")" || return 1
    printf '%s\n' "$source" > "$marker"
}

# import_mark_destination_files_only <destination> <source marker> <staged dump prefix>
# The record of the source for a pass of the files alone. Such a pass
# receives no dump and must not vouch for one: import_reuse_dump takes a
# dump older than the record as received by the run that wrote it, from
# that source. A record of the same source keeps its time; a new one is
# dated before the dumps staged under the prefix (<prefix>.sql.* and
# <prefix>.mariadb.tar.*), which IMPORT_REUSE_DUMP=yes then refuses.
import_mark_destination_files_only() {
    local destination="$1"
    local source="$2"
    local prefix="$3"
    local marker dump oldest=""

    marker=$(import_marker_file "$destination")
    if [ -f "$marker" ] && [ "$(cat -- "$marker")" = "$source" ]; then
        import_private_site_dir "$destination"
        return
    fi
    import_mark_destination "$destination" "$source" || return 1
    for dump in "$prefix".sql.* "$prefix".mariadb.tar.*; do
        [ -f "$dump" ] || continue
        if [ -z "$oldest" ] || [ "$dump" -ot "$oldest" ]; then
            oldest=$dump
        fi
    done
    [ -z "$oldest" ] || touch -d "@$(($(stat -c %Y -- "$oldest") - 1))" -- "$marker"
}

# import_external_search_host <site directory>
# The host the KVS External Search plugin of a site calls when the plugin
# is enabled (a Sphinx or Manticore API on the old server), nothing when
# the plugin is absent or disabled. The plugin keeps its settings in a PHP
# serialized file; only the enable flag and the video API URL matter here.
import_external_search_host() {
    local file="$1/admin/data/plugins/external_search/data.dat"
    local url

    [ -f "$file" ] || return 1
    tr -d '\000' < "$file" | grep 's:22:"enable_external_search";i:1;' >/dev/null || return 1
    url=$(tr -d '\000' < "$file" | grep -o 's:8:"api_call";s:[0-9]*:"[^"]*"' | head -n 1 | sed 's/.*:"\([^"]*\)"$/\1/')
    import_url_domain "$url"
}

# import_glob_escape <text>: the text as an rsync or tar wildcard pattern
# matching it alone.
import_glob_escape() {
    local rest="$1" char out=""

    while [ -n "$rest" ]; do
        char=${rest:0:1}
        rest=${rest:1}
        case "$char" in
            '*' | '?' | '[' | ']' | "\\") out="$out\\$char" ;;
            *) out="$out$char" ;;
        esac
    done
    printf '%s' "$out"
}

# import_show_external_links <report> <how the source is read>
# The symbolic links leading out of the site that the exporter's report
# (detect or links) lists. The copy follows them: what they point to is
# read on the source with the rights of the copy and lands here as files
# PHP owns. The layout of a contents directory on another disk is copied
# without a question; the others are asked about first, and a link to a
# device, a FIFO or a socket stops the import. The exporter lists the
# first 20 and counts them all.
import_show_external_links() {
    local report="$1" reader="$2" count review complete state kind link lines listed

    count=$(import_kv "$report" external_links)
    review=$(import_kv "$report" external_links_review)
    complete=$(import_kv "$report" external_links_complete)
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    [[ "$review" =~ ^[0-9]+$ ]] || review=0
    if [ "$count" -eq 0 ]; then
        [ "$complete" != no ] ||
            echo -e "  ${YELLOW:-}The search for symbolic links leading out of the site could not run (see the messages above): what the copy would follow is not known.${NC:-}"
        return 0
    fi
    if [ "$review" -gt 0 ]; then
        echo -e "  ${YELLOW:-}Links leading out of the site ($count, $review to check): the copy brings what they point to, read $reader, into files PHP owns here:${NC:-}"
    else
        echo "  Links leading out of the site ($count), a contents directory on another disk, copied with what they point to:"
    fi
    lines=$(sed -n 's/^external_link_[0-9]*=//p' "$report")
    listed=0
    while IFS='|' read -r state kind link; do
        [ -n "$link" ] || continue
        listed=$((listed + 1))
        case "$state" in
            allowed) echo "    $(printf '%-10s' "$kind") $link (contents on another disk)" ;;
            refused) echo -e "    ${RED:-}$(printf '%-10s' "$kind") $link (a device, a FIFO or a socket: never copied)${NC:-}" ;;
            *) echo "    $(printf '%-10s' "$kind") $link" ;;
        esac
    done <<< "$lines"
    if [ "$count" -gt "$listed" ]; then
        echo "    and $((count - listed)) more"
    fi
    if [ "$complete" = no ]; then
        echo "    The search for them did not enter every directory they lead to (one holding the site, a system directory, or none at all when it could not run): the copy may follow more than listed."
    fi
}

# import_confirm_external_links <report> <way out>
# The copy follows the symbolic links that lead out of the site and copies
# what they point to, read with the rights it runs with on the source
# (root most often), into files the PHP user owns here: a link to
# /etc/shadow or to / planted in the old site would hand those to PHP.
# The caller has listed them (import_show_external_links); this asks
# before anything is copied, when one of them is not the layout of a
# contents directory on another disk, or when the search did not finish.
# The same set as an earlier pass accepted (IMPORT_EXTERNAL_LINKS_ACCEPTED,
# kept in .env) goes on without asking; IMPORT_EXTERNAL_LINKS=copy agrees
# to any; a headless run without either stops, naming the way out the
# caller gives. A link to a device, a FIFO or a socket always stops it.
# Once agreed, IMPORT_EXTERNAL_LINKS_DIGEST holds the fingerprint of the
# set for import_remember_external_links (empty when there is nothing to
# remember). Status 0: copy, 1: stopped, 2: declined.
import_confirm_external_links() {
    local report="$1" way_out="$2" answer review special complete digest

    IMPORT_EXTERNAL_LINKS_DIGEST=""
    case "${IMPORT_EXTERNAL_LINKS:-}" in
        ''|copy) ;;
        *)
            echo "ERROR: IMPORT_EXTERNAL_LINKS takes copy or nothing, got '$IMPORT_EXTERNAL_LINKS'" >&2
            return 1
            ;;
    esac
    review=$(import_kv "$report" external_links_review)
    special=$(import_kv "$report" external_links_special)
    complete=$(import_kv "$report" external_links_complete)
    digest=$(import_kv "$report" external_links_digest)
    [[ "$review" =~ ^[0-9]+$ ]] || review=0
    [[ "$special" =~ ^[0-9]+$ ]] || special=0
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || digest=""
    if [ "$special" -gt 0 ]; then
        echo "ERROR: $special symbolic link(s) listed above lead out of the site to a device, a FIFO or a socket, which the import never copies. Remove them, then run the setup again." >&2
        return 1
    fi
    if [ "$review" -eq 0 ] && [ "$complete" != no ]; then
        return 0
    fi
    # A search that did not finish may hide a link: nothing to remember.
    [ "$complete" != no ] || digest=""
    if [ -n "$digest" ] && [ "$digest" = "${IMPORT_EXTERNAL_LINKS_ACCEPTED:-}" ]; then
        echo "  The same links as an earlier pass accepted (IMPORT_EXTERNAL_LINKS_ACCEPTED in .env): copied with the site."
        IMPORT_EXTERNAL_LINKS_DIGEST=$digest
        return 0
    fi
    if [ "${IMPORT_EXTERNAL_LINKS:-}" = copy ]; then
        echo "  IMPORT_EXTERNAL_LINKS=copy: what these links point to is copied with the site."
        IMPORT_EXTERNAL_LINKS_DIGEST=$digest
        return 0
    fi
    if [ "${HEADLESS:-}" = y ]; then
        if [ "$review" -eq 0 ]; then
            echo "ERROR: the search for symbolic links leading out of the site did not finish on the source (see the messages above), so what the copy would follow is not known. $way_out Or set IMPORT_EXTERNAL_LINKS=copy to copy whatever they point to." >&2
        else
            echo "ERROR: the copy would bring what the symbolic links listed above point to, outside the site, into files PHP owns here. $way_out Or set IMPORT_EXTERNAL_LINKS=copy once you have checked them." >&2
        fi
        return 1
    fi
    echo -n "Copy what these links point to along with the site? [y/N]: "
    read -r answer || answer=""
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        IMPORT_EXTERNAL_LINKS_DIGEST=$digest
        return 0
    fi
    echo "Import cancelled. $way_out"
    return 2
}

# import_remember_external_links
# Keep in .env the fingerprint of the links the operator agreed to, so a
# later pass asks again only when they change; forget it when there is
# none to remember.
import_remember_external_links() {
    [ -f .env ] || return 0
    if [ -n "${IMPORT_EXTERNAL_LINKS_DIGEST:-}" ]; then
        set_env_value IMPORT_EXTERNAL_LINKS_ACCEPTED "$IMPORT_EXTERNAL_LINKS_DIGEST" || return 1
        IMPORT_EXTERNAL_LINKS_ACCEPTED=$IMPORT_EXTERNAL_LINKS_DIGEST
    elif [ -n "${IMPORT_EXTERNAL_LINKS_ACCEPTED:-}" ]; then
        remove_env_value IMPORT_EXTERNAL_LINKS_ACCEPTED || return 1
        IMPORT_EXTERNAL_LINKS_ACCEPTED=""
    fi
    return 0
}

# import_resolve_path <path>: IMPORT_RESOLVED is the path with every
# symbolic link resolved, as readlink -f gives it, whole: a command
# substitution drops the line breaks it ends with, which names another
# directory. Status 1 when readlink fails.
import_resolve_path() {
    local out nl=$'\n'

    IMPORT_RESOLVED=""
    out=$( { readlink -f -- "$1" 2>/dev/null && printf x; } </dev/null) || return 1
    out=${out%x}
    out=${out%"$nl"}
    [ -n "$out" ] || return 1
    IMPORT_RESOLVED=$out
}

# import_same_path <path> <path>: both resolve to the same path, kept whole
# (import_resolve_path); a path that does not resolve is itself.
import_same_path() {
    local first="$1" second="$2"

    if import_resolve_path "$first"; then first=$IMPORT_RESOLVED; fi
    if import_resolve_path "$second"; then second=$IMPORT_RESOLVED; fi
    [ "$first" = "$second" ]
}

# import_entry_path <field> <directory>: IMPORT_ENTRY_PATH is the
# directory joined with the path of an external_entry_N line of the
# exporter (written by its kvs_entry_field), when that path names a place
# under the directory beyond doubt: no byte written %XX but "%" and "|"
# (a control character), relative, without "." or "..". Status 1
# otherwise.
import_entry_path() {
    local field="$1" directory="$2" rest

    IMPORT_ENTRY_PATH=""
    rest=${field//"%25"/}
    rest=${rest//"%7C"/}
    case "$rest" in
        *%*) return 1 ;;
    esac
    field=${field//"%7C"/|}
    field=${field//"%25"/%}
    case "/$field/" in
        //* | */./* | */../* | *//*) return 1 ;;
    esac
    IMPORT_ENTRY_PATH="$directory/$field"
}

# import_compare_external_links <report shown> <report after the copy> <destination> <source>
# The copy follows the links it meets when it meets them, hours after the
# search the operator saw on a large site: a link planted in between
# brings what it points to into files PHP owns here. The exporter has
# searched again (the same search, on the same source, with the same
# exclusions), and every link it found now must lead to something the
# list shown led to, of the same kind (external_entry_N, compared by kind
# and resolved target, as the fingerprint does). Each other one is named,
# and what it brought into the destination, its own path there, is
# removed when that path can be named beyond doubt and stays under the
# destination; otherwise the operator is told to remove it. A search that
# could not finish now when it had before is a change too. Status 0: the
# same links, 1: changed (or not known), the import must stop.
import_compare_external_links() {
    local shown="$1" after="$2" destination="$3" source="$4"
    local resolved_destination line state kind rel target path parent name changed=0 incomplete=no
    local -a removed=() manual=()

    if [ "$(import_kv "$after" kvs_export)" != 1 ]; then
        echo "ERROR: the symbolic links of the site on $source could not be listed again after the copy (see the messages above), so what the copy followed is not known. Check what came into $destination, then run the setup again." >&2
        return 1
    fi
    if [ "$(import_kv "$after" site_dir)" != "$(import_kv "$shown" site_dir)" ]; then
        echo "ERROR: the site directory on $source now resolves to $(import_kv "$after" site_dir), not to $(import_kv "$shown" site_dir) as when its links were listed. Check what came into $destination, then run the setup again." >&2
        return 1
    fi
    if [ "$(import_kv "$after" external_links_complete)" = no ] && [ "$(import_kv "$shown" external_links_complete)" != no ]; then
        incomplete=yes
    fi
    import_resolve_path "$destination" || {
        echo "ERROR: $destination cannot be resolved" >&2
        return 1
    }
    resolved_destination=$IMPORT_RESOLVED
    while IFS= read -r line; do
        IFS='|' read -r state kind rel target <<< "$line"
        [ -n "$rel" ] || continue
        changed=$((changed + 1))
        [ "$changed" -gt 1 ] || echo -e "${RED:-}ERROR: symbolic links leading out of the site on $source changed after they were listed; the copy may have brought what they point to into $destination:${NC:-}" >&2
        echo "    $(printf '%-10s' "$kind") $rel -> $target" >&2
        if ! import_entry_path "$rel" "$resolved_destination"; then
            manual+=("$rel")
            continue
        fi
        path=$IMPORT_ENTRY_PATH
        parent=${path%/*}
        name=${path##*/}
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            continue
        fi
        # Only under the destination: a directory on the way may be a link
        # the copy kept, inside the site.
        if ! import_resolve_path "$parent"; then
            manual+=("$rel")
            continue
        fi
        case "$IMPORT_RESOLVED/" in
            "$resolved_destination"/*) ;;
            *)
                manual+=("$rel")
                continue
                ;;
        esac
        if rm -rf -- "${IMPORT_RESOLVED:?}/$name" && [ ! -e "$IMPORT_RESOLVED/$name" ] && [ ! -L "$IMPORT_RESOLVED/$name" ]; then
            removed+=("$path")
        else
            manual+=("$rel")
        fi
    done < <(LC_ALL=C awk '
        !sub(/^external_entry_[0-9]+=/, "") { next }
        { split($0, field, "|"); key = field[2] "|" field[4] }
        FILENAME == ARGV[1] { known[key] = 1; next }
        !(key in known) { print }
    ' "$shown" "$after")
    if [ "$changed" -eq 0 ] && [ "$incomplete" = no ]; then
        return 0
    fi
    if [ "$changed" -eq 0 ]; then
        echo -e "${RED:-}ERROR: the search for symbolic links leading out of the site on $source did not finish after the copy (see the messages above), while it had when they were listed: what the copy followed is not known. Check what came into $destination, then run the setup again.${NC:-}" >&2
        return 1
    fi
    if [ "$incomplete" = yes ]; then
        echo "  The search after the copy did not finish either (see the messages above): the copy may have followed more than listed here." >&2
    fi
    if [ "${#removed[@]}" -gt 0 ]; then
        echo "  Removed from $destination, what those links brought:" >&2
        printf '    %s\n' "${removed[@]}" >&2
    fi
    if [ "${#manual[@]}" -gt 0 ]; then
        echo -e "  ${RED:-}Remove yourself what these links brought under $destination (their path there, as listed above, %XX standing for a byte the list cannot show as it is):${NC:-}" >&2
        printf '    %s\n' "${manual[@]}" >&2
    fi
    echo "  The import stopped before anything else. Run the setup again: it lists the links again and asks about them." >&2
    return 1
}

# import_place_site <source> <destination>
# Copy the site into the destination unless the source already is the
# destination. Ownership is left to the init container, which sets the
# whole tree to the PHP user. A symbolic link leading out of the site, or
# an absolute one, is copied as what it points to, which only rsync does:
# import_check_site_links already looked for links (IMPORT_SITE_LINKS,
# yes or no); without it, the copy looks for one itself. Devices, FIFOs
# and sockets are never copied: rsync skips them, and cp -a, which would
# copy them as they are, runs only where rsync is missing and none of
# them is found first.
import_place_site() {
    local source="$1"
    local destination="$2"
    local resolved_source resolved_destination

    import_resolve_path "$source" || return 1
    resolved_source=$IMPORT_RESOLVED
    resolved_destination=$destination
    if import_resolve_path "$destination"; then
        resolved_destination=$IMPORT_RESOLVED
    fi
    if [ "$resolved_source" = "$resolved_destination" ]; then
        import_private_site_dir "$destination" || return 1
        echo "Site files already in place at $destination"
    else
        import_destination_ready "$destination" "$resolved_source" || return 1
        if [ -f "$(import_marker_file "$destination")" ]; then
            echo "Resuming the copy of $source into $destination"
        fi
        import_mark_destination "$destination" "$resolved_source" || return 1
        case "${IMPORT_SITE_LINKS:-}" in
            no) ;;
            yes) import_ensure_tool rsync || return 1 ;;
            *)
                if [ -n "$(find "$resolved_source" -type l -print -quit 2>/dev/null)" ]; then
                    import_ensure_tool rsync || return 1
                fi
                ;;
        esac
        if ! command -v rsync >/dev/null 2>&1 &&
            [ -n "$(find "$resolved_source" \( -type p -o -type b -o -type c -o -type s \) -print -quit 2>/dev/null)" ]; then
            import_ensure_tool rsync || return 1
        fi
        if command -v rsync >/dev/null 2>&1; then
            # Copy the entries, including dotfiles, without applying the
            # source root's permissions to the private destination itself.
            (set -o pipefail
                find "$resolved_source" -mindepth 1 -maxdepth 1 -printf './%P\0' |
                    rsync -ar --no-implied-dirs --from0 --files-from=- --no-devices --no-specials --copy-unsafe-links -- "$resolved_source/" "$destination/"
            ) || return 1
        else
            (
                shopt -s nullglob dotglob
                local -a top_entries=("$resolved_source"/*)
                [ "${#top_entries[@]}" -gt 0 ] || exit 0
                cp -a -t "$destination/" -- "${top_entries[@]}" && exit 0
                status=$?
                [ "$status" -eq 126 ] || exit "$status"
                # Too many top-level names for exec. Keep one stream so a
                # hard link across entries still names the same inode.
                set -o pipefail
                tar --acls --xattrs --sparse -cf - -C "$resolved_source" . |
                    tar --acls --xattrs --xattrs-include='*' -xpf - --anchored --no-recursion --exclude=. -C "$destination/"
            ) || return 1
        fi
        echo "Site files copied from $source to $destination"
    fi
    rm -f "$destination/.kvs-extraction-in-progress"
}

# Locate the existing filesystem that will receive a new directory.
import_space_parent() {
    local probe="$1"
    while [ ! -d "$probe" ] && [ "$probe" != / ]; do
        probe=$(dirname -- "$probe")
    done
    printf '%s\n' "$probe"
}

# A daemon path is meaningful here only for a local engine. A Unix socket
# can also be forwarded, so match the engine ID to its file on this host.
import_mariadb_storage_path() {
    local project="$1" volume="${1}_mariadb-data" endpoint path info engine root missing=no
    [ -n "$project" ] || return 1
    if ! path=$(LC_ALL=C docker volume inspect --format '{{.Mountpoint}}' "$volume" 2>&1); then
        # The CLI may print an empty formatted result before the error.
        case "${path#$'\n'}" in
            "Error response from daemon: get $volume: no such volume"|"Error: No such volume: $volume") missing=yes ;;
            *) return 1 ;;
        esac
    elif [[ "$path" != /* || ! -d "$path" ]]; then
        return 1
    fi

    # DOCKER_CONTEXT overrides DOCKER_HOST. With neither set, inspect the
    # active context, which can point to a different machine.
    if [ -n "${DOCKER_CONTEXT:-}" ] || [ -z "${DOCKER_HOST:-}" ]; then
        endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || return 1
    else
        endpoint=$DOCKER_HOST
    fi
    [[ "$endpoint" = unix:///* ]] || return 1
    info=$(docker info --format '{{.ID}}{{println}}{{.DockerRootDir}}' 2>/dev/null) || return 1
    engine=${info%%$'\n'*}
    root=${info#*$'\n'}
    [[ -n "$engine" && "$root" = /* && -f "$root/engine-id" && -r "$root/engine-id" ]] || return 1
    [ "$engine" = "$(< "$root/engine-id")" ] || return 1
    if [ "$missing" = yes ]; then
        path=$root
        if [ -d "$root/volumes" ]; then path="$root/volumes"; fi
    fi
    printf '%s\n' "$path"
}

# Normalize a numeric report field before arithmetic. The largest accepted
# MiB count still fits in a signed 64-bit byte count, including rounding.
import_decimal_mb() {
    local value=$1
    value=${value#"${value%%[!0]*}"}
    if (( ${#value} > 13 || (${#value} == 13 && value > 8796093022207) )); then
        echo "ERROR: $2 is too large to convert to bytes" >&2
        return 1
    fi
    printf '%s\n' "${value:-0}"
}

# Check database needs on other devices and return only the database
# reserve sharing free space with the remaining site files.
import_remote_database_space_mb() {
    local report="$1" stage="$2" destination="$3" db volume site_path
    local site_device path device
    local -a paths
    local -A needs=() probes=()

    db=$(import_kv "$report" db_size_mb)
    if ! [[ "$db" =~ ^[0-9]+$ ]]; then echo 0; return 0; fi
    db=$(import_decimal_mb "$db" db_size_mb) || return 1
    if [ "$db" = 0 ]; then echo 0; return 0; fi
    site_path=$(import_space_parent "$destination")
    paths=("$(import_space_parent mariadb/init)")
    if [ "$stage" != received ] && [ "${IMPORT_REUSE_DUMP:-no}" != yes ]; then
        paths+=("$(import_space_parent "${IMPORT_STAGING:-$PWD/import}")")
    fi
    if [ "$stage" != before-prefix ]; then
        if ! volume=$(import_mariadb_storage_path "${IMPORT_VOLUME_PROJECT:-}"); then
            echo "WARNING: MariaDB volume storage is unknown or not visible here; reserving $db MB on the filesystem holding $destination." >&2
            volume=$site_path
        fi
        paths+=("$volume")
    fi
    site_device=$(stat -Lc %d -- "$site_path") || return 1
    for path in "${paths[@]}"; do
        device=$(stat -Lc %d -- "$path") || return 1
        needs[$device]=$(( ${needs[$device]:-0} + 10#$db ))
        probes[$device]=$path
    done
    for device in "${!needs[@]}"; do
        [ "$device" != "$site_device" ] || continue
        if ! import_filesystem_space_mb_ok "${needs[$device]}" "${probes[$device]}" explain >&2; then
            echo "ERROR: not enough free space for the dumps and loaded database on the filesystem holding ${probes[$device]} (about ${needs[$device]} MB plus a tenth of margin)" >&2
            return 1
        fi
    done
    echo "${needs[$site_device]:-0}"
}

# import_free_space_mb_ok <needed MB> <destination>
# True when the filesystem holding the destination (or its nearest existing
# parent) has room for that many megabytes, with a tenth of margin.
import_free_space_mb_ok() {
    local needed="$1"
    local destination="$2"
    import_filesystem_space_mb_ok "$needed" "$(import_space_parent "$destination")" "${3:-}"
}

import_filesystem_space_mb_ok() {
    local needed="$1" path="$2" available
    available=$(df -Pm -- "$path" 2>/dev/null | awk 'NR==2 {print $4}')
    [ -n "$needed" ] || return 1
    needed=$((needed + needed / 10))
    if [[ "$available" =~ ^[0-9]+$ ]] && [ "$available" -ge "$needed" ]; then
        return 0
    fi
    if [ "${3:-}" = explain ]; then
        if [[ "$available" =~ ^[0-9]+$ ]]; then
            printf '  %s MB needed including margin, %s MB free on %s.\n' "$needed" "$available" "$path"
        else
            printf '  %s MB needed including margin, free space unknown on %s.\n' "$needed" "$path"
        fi
    fi
    return 1
}

# import_free_space_ok <source> <destination>: room for a copy of the source.
# When an earlier pass from the same source wrote under the destination (its
# marker names the source), the copy resumes and only what is not there yet
# needs room: the space the destination already takes is taken off the size
# of the source.
import_free_space_ok() {
    local source="$1"
    local destination="$2"
    local needed held marker resolved

    needed=$(du -sLm -- "$source" 2>/dev/null | awk '{print $1}')
    [ -n "$needed" ] || return 1
    marker=$(import_marker_file "$destination")
    resolved=$(readlink -f -- "$source")
    if [ -f "$marker" ] && [ "$(cat "$marker")" = "$resolved" ]; then
        # A destination du cannot measure prints nothing: nothing is held.
        held=$(du -sm -- "$destination" 2>/dev/null | awk '{print $1}')
        needed=$((needed > held ? needed - held : 0))
    fi
    import_free_space_mb_ok "$needed" "$destination"
}

#################################################################
# Archives: the site directory and the dump in one file
#################################################################

# import_archive_kind <file>: zip, 7z or tar from the name.
import_archive_kind() {
    case "${1,,}" in
        *.zip) echo zip ;;
        *.7z) echo 7z ;;
        *.tar|*.tar.gz|*.tgz|*.tar.zst|*.tzst|*.tar.xz|*.txz|*.tar.bz2|*.tbz2) echo tar ;;
        *) return 1 ;;
    esac
}

# import_compressor_for <file>: the decompressor a name implies, empty for none.
import_compressor_for() {
    case "${1,,}" in
        *.gz|*.tgz) echo gzip ;;
        *.zst|*.tzst) echo zstd ;;
        *.xz|*.txz) echo xz ;;
        *.bz2|*.tbz2) echo bzip2 ;;
        *) echo "" ;;
    esac
}

# import_tool_package <command>: the Debian package that provides a command.
import_tool_package() {
    case "$1" in
        unzip) echo unzip ;;
        7zz|7z|7za) echo 7zip ;;
        zstd) echo zstd ;;
        python3) echo python3 ;;
        xz) echo xz-utils ;;
        bzip2) echo bzip2 ;;
        gzip) echo gzip ;;
        rsync) echo rsync ;;
        ssh) echo openssh-client ;;
        sshpass) echo sshpass ;;
        *) return 1 ;;
    esac
}

# import_apt_install <package>: quiet install, the index refreshed once when
# the first attempt fails. The last lines of apt's output explain a failure.
import_apt_install() {
    local package="$1"
    local output

    if ! command -v apt-get >/dev/null 2>&1; then
        echo "ERROR: apt-get is not available; install $package by hand and run the setup again" >&2
        return 1
    fi
    if output=$(DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$package" 2>&1); then
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null 2>&1 || true
    if output=$(DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$package" 2>&1); then
        return 0
    fi
    printf '%s\n' "$output" | tail -n 5 >&2
    return 1
}

# import_ensure_tool <command>: install the package of a command that is
# missing. Only the tool an input needs is installed.
import_ensure_tool() {
    local command="$1"
    local package

    command -v "$command" >/dev/null 2>&1 && return 0
    if ! package=$(import_tool_package "$command"); then
        echo "ERROR: $command is missing and no package is known for it" >&2
        return 1
    fi
    echo "Installing $package ($command is needed for this import)..." >&2
    if import_apt_install "$package" && command -v "$command" >/dev/null 2>&1; then
        return 0
    fi
    echo "ERROR: could not install $package; install it and run the setup again" >&2
    return 1
}

# import_7z_command: the 7-Zip command present, or installed for the
# occasion: 7zip on current releases, p7zip-full where only the older port
# exists.
import_7z_command() {
    local command

    for command in 7zz 7z 7za; do
        if command -v "$command" >/dev/null 2>&1; then
            echo "$command"
            return 0
        fi
    done
    echo "Installing 7zip (needed for this archive)..." >&2
    if ! import_apt_install 7zip && ! import_apt_install p7zip-full; then
        echo "ERROR: could not install 7zip or p7zip-full; install one and run the setup again" >&2
        return 1
    fi
    for command in 7zz 7z 7za; do
        if command -v "$command" >/dev/null 2>&1; then
            echo "$command"
            return 0
        fi
    done
    echo "ERROR: no 7-Zip command found after the installation" >&2
    return 1
}

# import_archive_tools <file>
# Make sure the tools an archive needs are present and print the command
# that extracts it (unzip, 7zz, 7z, 7za or tar).
import_archive_tools() {
    local file="$1"
    local kind compressor

    if ! kind=$(import_archive_kind "$file"); then
        echo "ERROR: unsupported archive $file (zip, 7z, tar, tar.gz, tar.zst, tar.xz and tar.bz2 are accepted)" >&2
        return 1
    fi
    case "$kind" in
        zip)
            import_ensure_tool unzip || return 1
            echo unzip
            ;;
        7z)
            import_7z_command
            ;;
        tar)
            compressor=$(import_compressor_for "$file")
            if [ -n "$compressor" ]; then
                import_ensure_tool "$compressor" || return 1
            fi
            echo tar
            ;;
    esac
}

# Only for display. Keep the original archive member for file operations.
import_archive_display_name() {
    local LC_ALL=C.UTF-8 text=$1 char value output="" i
    for ((i=0; i<${#text}; i++)); do
        char=${text:i:1}
        printf -v value '%d' "'$char"
        if (( value < 32 || (value >= 127 && value <= 159) )); then
            char='?'
        fi
        output+=$char
    done
    printf '%s' "$output"
}

# import_archive_locked <tool output file>: the tool stopped on a password.
# Its own words only: the output also names members and the archive, and a
# damaged one can hold a reset_password.php.
import_archive_locked() {
    grep -qiE '(unable to get|incorrect|wrong) password|encrypted (archive|file)' "$1"
}

# import_archive_report_failure <archive> <tool output file>
# Why an archive tool failed: a password, which the setup never asks for
# (the archive tools would wait on a prompt nobody sees, so their stdin is
# closed and 7-Zip gets an empty password), or the tool's own last lines.
import_archive_report_failure() {
    local file="$1"
    local output="$2" line

    if import_archive_locked "$output"; then
        echo "ERROR: $file is password protected; the setup never asks for a password, extract it yourself and use IMPORT_SITE_DIR with IMPORT_DB_DUMP" >&2
    else
        while IFS= read -r line || [ -n "$line" ]; do
            printf '%s\n' "$(import_archive_display_name "$line")" >&2
        done < <(tail -n 5 "$output")
    fi
}

# import_archive_list <file> <command>
# One line per member: "<type><TAB><size><TAB><name>", type f, d or l (zip
# and 7z listings do not tell symlinks apart from files, tar does). Names
# are as stored, without a leading "./" or trailing "/", except a path
# component of a tar member that holds a control character: it keeps the
# escaped spelling of tar.
import_archive_list() {
    local file="$1"
    local command="$2"
    local raw

    case "$command" in
        unzip)
            # The long listing is uniform whatever made the zip; zipinfo's
            # short format changes with the origin of the archive. Outside a
            # UTF-8 locale unzip spells a non-ASCII name #U00e9: the listing,
            # the peek and the extraction all name the same locale.
            LC_ALL=C.UTF-8 unzip -l "$file" | LC_ALL=C awk '
                /^ *[0-9]+ +[0-9][0-9][0-9-]* +[0-9][0-9]:[0-9][0-9] +/ {
                    size = $1
                    match($0, / +[0-9][0-9][0-9-]* +[0-9][0-9]:[0-9][0-9] +/)
                    name = substr($0, RSTART + RLENGTH)
                    sub(/^\.\//, "", name)
                    if (name == "" || name == ".") next
                    if (name ~ /\/$/) { sub(/\/+$/, "", name); printf "d\t0\t%s\n", name }
                    else printf "f\t%s\t%s\n", size, name
                }'
            ;;
        7zz|7z|7za)
            raw=$(mktemp) || return 1
            if ! LC_ALL=C "$command" l -slt -p "$file" > "$raw" 2>&1 < /dev/null; then
                import_archive_report_failure "$file" "$raw"
                rm -f "$raw"
                return 1
            fi
            awk '
                function emit() {
                    if (path == "") return
                    sub(/^\.\//, "", path)
                    if (path == "" || path == ".") return
                    if (folder == "+" || attributes ~ /^D/) printf "d\t0\t%s\n", path
                    else printf "f\t%s\t%s\n", size + 0, path
                }
                BEGIN { started = 0; path = ""; size = 0; folder = "-"; attributes = "" }
                /^----------$/ { started = 1; next }
                !started { next }
                /^Path = / { emit(); path = substr($0, 8); size = 0; folder = "-"; attributes = ""; next }
                /^Size = / { size = substr($0, 8); next }
                /^Folder = / { folder = substr($0, 10); next }
                /^Attributes = / { attributes = substr($0, 14); next }
                END { emit() }' "$raw"
            rm -f "$raw"
            ;;
        tar)
            # GNU tar escapes in this listing what is not printable ASCII
            # (\303\251 for an e with an acute accent, \\ for a backslash);
            # the names are decoded back to their stored bytes, in the C
            # locale so that one escape gives one byte. A path component
            # that holds a control character once decoded stays escaped:
            # this listing cannot carry a newline or a tab, and the setup
            # prints the names it reports, where an escape sequence would
            # drive the terminal. The other components of that name are
            # decoded, so it still starts with the site root it is under.
            # Numeric owners: a group name can hold a space ("domain users"),
            # which would shift the size and the name.
            LC_ALL=C tar --numeric-owner --quoting-style=escape -tvf "$file" | LC_ALL=C awk '
                function decode(s,    result, c) {
                    result = ""
                    while (match(s, /\\([0-7][0-7][0-7]|.)/)) {
                        c = substr(s, RSTART + 1, 1)
                        if (RLENGTH == 4) c = sprintf("%c", c * 64 + substr(s, RSTART + 2, 1) * 8 + substr(s, RSTART + 3, 1))
                        else if (c == "a") c = "\a"
                        else if (c == "b") c = "\b"
                        else if (c == "f") c = "\f"
                        else if (c == "n") c = "\n"
                        else if (c == "r") c = "\r"
                        else if (c == "t") c = "\t"
                        else if (c == "v") c = "\v"
                        result = result substr(s, 1, RSTART - 1) c
                        s = substr(s, RSTART + RLENGTH)
                    }
                    return result s
                }
                function decode_path(s,    n, parts, i, part, result) {
                    n = split(s, parts, "/")
                    result = ""
                    for (i = 1; i <= n; i++) {
                        part = decode(parts[i])
                        if (part ~ /[\001-\037\177]/) part = parts[i]
                        result = result (i > 1 ? "/" : "") part
                    }
                    return result
                }
                {
                    type = substr($1, 1, 1)
                    size = $3
                    name = $0
                    sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +/, "", name)
                    if (type == "l") sub(/ -> .*$/, "", name)
                    if (type == "h") { sub(/ link to .*$/, "", name); type = "f" }
                    name = decode_path(name)
                    if (type == "-") type = "f"
                    if (type != "f" && type != "d" && type != "l") type = "o"
                    sub(/^\.\//, "", name)
                    sub(/\/+$/, "", name)
                    if (name == "" || name == ".") next
                    if (type == "d") size = 0
                    printf "%s\t%s\t%s\n", type, size, name
                }'
            ;;
        *)
            echo "ERROR: unknown extraction command $command" >&2
            return 1
            ;;
    esac
}

# import_archive_analyze <listing file>
# Reads the lines of import_archive_list and prints
# "<site root><TAB><dump><TAB><manifest><TAB><MB><TAB><ignored>": the
# directory prefix that holds admin/include/setup.php (empty when the site
# is at the top, "dir/" or deeper otherwise), the dump member outside the
# site, the kvs-export.manifest member, the uncompressed size in megabytes
# and the other top-level entries, which are extracted into the staging
# directory but never reach the site (a readme, a saved vhost, listing
# junk). Refuses members that would escape the destination, more or less
# than one site (a copy inside the site is part of it) and more or less than
# one dump.
import_archive_analyze() {
    local listing="$1" result

    if ! result=$(LC_ALL=C awk -F'\t' '
        function base(name,    n, parts) { n = split(name, parts, "/"); return parts[n] }
        function ancestor_of(dir, member) { return index(member, dir "/") == 1 }
        {
            type = $1; size = $2; name = $3
            if (name ~ /^\// || name == ".." || name ~ /^\.\.\// || name ~ /\/\.\.\// || name ~ /\/\.\.$/) {
                unsafe++
                if (unsafe_first == "") unsafe_first = name
                next
            }
            if (name ~ /^__MACOSX(\/|$)/ || base(name) == ".DS_Store" || base(name) == "Thumbs.db") next
            if (type == "f") total += size
            if (name ~ /(^|\/)admin\/include\/setup\.php$/) {
                sites[substr(name, 1, length(name) - length("admin/include/setup.php"))] = 1
            }
            count++
            names[count] = name
            types[count] = type
        }
        END {
            if (unsafe) {
                printf "ERROR: the archive holds %d member(s) with an absolute path or \"..\" (%s)\n", unsafe, unsafe_first
                exit 1
            }
            # A copy of the site kept in one of its folders comes along with
            # its files: only a site outside every other one counts.
            roots = 0; root = ""
            for (site in sites) {
                outer = 1
                for (other in sites) {
                    if (other != site && (other == "" || index(site, other) == 1)) outer = 0
                }
                if (outer) { roots++; root = site }
            }
            if (roots == 0) {
                print "ERROR: the archive holds no KVS site (admin/include/setup.php is missing)"
                exit 1
            }
            if (roots > 1) {
                printf "ERROR: the archive holds %d KVS sites; it must hold one\n", roots
                exit 1
            }
            dumps = 0; dump = ""; manifest = ""; extras = 0; extra_list = ""
            for (i = 1; i <= count; i++) {
                name = names[i]
                if (root != "" && index(name, root) == 1) continue
                if (root == "" && index(name, "/") > 0) continue
                if (name ~ /(\.sql(\.gz|\.xz|\.zst)?|\.mariadb\.tar\.(gz|zst))$/ && types[i] == "f") {
                    dumps++
                    if (dumps == 1) dump = name; else dump_list = dump_list ", " name
                    continue
                }
                if (name == "kvs-export.manifest" && types[i] == "f") { manifest = name; continue }
                if (root == "") continue
                if (types[i] == "d") {
                    keep = ancestor_of(name, root)
                    for (j = 1; j <= count; j++) {
                        if (names[j] ~ /(\.sql(\.gz|\.xz|\.zst)?|\.mariadb\.tar\.(gz|zst))$/ && types[j] == "f" && ancestor_of(name, names[j])) keep = 1
                    }
                    if (keep) continue
                }
                if (index(name, "/") > 0) continue
                extras++
                if (extras <= 5) extra_list = extra_list (extra_list == "" ? "" : ", ") name
            }
            if (dumps == 0) {
                print "ERROR: the archive holds no database dump (.sql, compressed SQL or .mariadb.tar.gz/.zst) next to the site"
                exit 1
            }
            if (dumps > 1) {
                printf "ERROR: the archive holds %d database dumps (%s%s); it must hold one\n", dumps, dump, dump_list
                exit 1
            }
            if (extras > 5) extra_list = extra_list ", ..."
            printf "%s\t%s\t%s\t%d\t%s\n", root, dump, manifest, (total + 1048575) / 1048576, extra_list
        }' "$listing"); then
        [ -z "$result" ] || printf '%s\n' "$(import_archive_display_name "$result")" >&2
        return 1
    fi
    # Only the final field lists names for display. The preceding fields
    # are structured lookup keys and must retain their stored bytes.
    printf '%s\t%s\n' "${result%$'\t'*}" "$(import_archive_display_name "${result##*$'\t'}")"
}

# import_stage_dir_for <destination>
# Where an archive is unpacked before the site moves into the destination:
# a private directory next to the destination, on the same filesystem so
# the move is a rename. For a mount point, allocate a unique private stage
# inside it, so an existing site entry is never used as the stage.
import_stage_dir_for() {
    local destination="$1"
    local resolved parent stage

    resolved=$(readlink -f -- "$destination" 2>/dev/null) || resolved=$destination
    parent=$(dirname -- "$resolved")
    stage="$parent/.kvs-import-$(basename -- "$resolved")"
    if [ -d "$resolved" ] && [ "$(stat -c %d -- "$resolved")" != "$(stat -c %d -- "$parent")" ]; then
        stage=$(mktemp -d "$resolved/.kvs-import-stage.XXXXXXXX") || return 1
    fi
    printf '%s\n' "$stage"
}

# import_archive_extract <file> <command> <destination>
# Extract the whole archive into the destination. unzip returns 1 for
# warnings after a complete extraction, which is not a failure.
import_archive_extract() {
    local file="$1"
    local command="$2"
    local destination="$3"
    local status=0 output

    mkdir -p "$destination" || return 1
    case "$command" in
        unzip)
            # unzip reports an exclusion that matched nothing as a caution;
            # its output only matters when the extraction failed.
            output=$(mktemp) || return 1
            LC_ALL=C.UTF-8 unzip -q -o "$file" -x '__MACOSX/*' -d "$destination" > "$output" 2>&1 < /dev/null || status=$?
            if [ "$status" -gt 1 ]; then
                import_archive_report_failure "$file" "$output"
                rm -f "$output"
                return "$status"
            fi
            rm -f "$output"
            ;;
        7zz|7z|7za)
            output=$(mktemp) || return 1
            if ! "$command" x -y -bd -bso0 -p -o"$destination" "$file" > "$output" 2>&1 < /dev/null; then
                import_archive_report_failure "$file" "$output"
                rm -f "$output"
                return 1
            fi
            rm -f "$output"
            ;;
        tar)
            tar -xf "$file" --no-same-owner -C "$destination" < /dev/null || return 1
            ;;
        *)
            echo "ERROR: unknown extraction command $command" >&2
            return 1
            ;;
    esac
}

# import_archive_settle <stage> <site root> <dump> <manifest> <dump staging> <destination>
# After the extraction into the stage: the dump and the manifest go to the
# dump staging directory, the site's entries move into the destination
# (renames on the same filesystem; an entry already there from an earlier
# attempt is replaced), listing junk and anything else in the archive stay
# behind and go with the stage. Print the two paths followed by their
# receipt-time identities, separated by tabs.
import_archive_settle() {
    local stage="$1"
    local root="$2"
    local dump="$3"
    local manifest="$4"
    local staging="$5"
    local destination="$6"
    local dump_path="" manifest_path="" dump_identity="" manifest_identity="" site entry name member

    # ZIP listings cannot distinguish symlinks from regular files. Check the
    # extracted materials before moving or chmodding anything outside the site.
    for member in "$dump" "$manifest"; do
        [ -n "$member" ] || continue
        if [ ! -f "$stage/$member" ] || [ -L "$stage/$member" ]; then
            echo "ERROR: archive member is not a regular file: $(import_archive_display_name "$member")" >&2
            return 1
        fi
    done
    site="$stage/$root"
    if [ ! -f "${site}admin/include/setup.php" ]; then
        echo "ERROR: the extracted archive has no site in $(import_archive_display_name "${root:-its top level}")" >&2
        return 1
    fi
    import_private_site_dir "$destination" || return 1
    mkdir -p "$staging" || return 1
    if [ -n "$dump" ]; then
        dump_path="$staging/$(basename -- "$dump")"
        chmod 600 -- "$stage/$dump" || return 1
        mv -fT -- "$stage/$dump" "$dump_path" || return 1
        dump_identity=$(import_transfer_identity "$dump_path") || return 1
    fi
    if [ -n "$manifest" ]; then
        manifest_path="$staging/$(basename -- "$manifest")"
        mv -fT -- "$stage/$manifest" "$manifest_path" || return 1
        manifest_identity=$(import_transfer_identity "$manifest_path") || return 1
    fi
    find "$site" -name .DS_Store -type f -delete 2>/dev/null || true
    while IFS= read -r -d '' entry; do
        name=${entry##*/}
        if [ "$destination/$name" -ef "$stage" ]; then
            echo "ERROR: archive entry conflicts with its extraction directory: $(import_archive_display_name "$name")" >&2
            return 1
        fi
        rm -rf -- "${destination:?}/$name" || return 1
        mv -- "$entry" "$destination/" || return 1
    done < <(find "$site" -mindepth 1 -maxdepth 1 -print0)
    rm -rf -- "$stage"
    printf '%s\t%s\t%s\t%s\n' "$dump_path" "$manifest_path" "$dump_identity" "$manifest_identity"
}

# import_archive_peek <file> <command> <site root> <output directory>
# Extract only the site's configuration files (setup.php, setup_db.php
# and version.php, plus functions_base.php for the encoding when it is
# there) so the site can be validated before the whole archive is
# unpacked. zip and 7z find members through their index; tar reads until
# it has found them.
import_archive_peek() {
    local file="$1"
    local command="$2"
    local root="$3"
    local output="$4"
    local member target errors status

    mkdir -p "$output/admin/include" || return 1
    errors=$(mktemp) || return 1
    for member in setup.php setup_db.php version.php functions_base.php; do
        target="$output/admin/include/$member"
        status=0
        case "$command" in
            unzip)
                # unzip takes the name as a pattern: [ in it opens a class.
                LC_ALL=C.UTF-8 unzip -p "$file" "$(import_glob_escape "$root")admin/include/$member" > "$target" 2> "$errors" < /dev/null || status=$?
                ;;
            7zz|7z|7za)
                "$command" e -so -p "$file" "${root}admin/include/$member" > "$target" 2> "$errors" < /dev/null || status=$?
                ;;
            tar)
                # tar matches the stored name; an archive made from inside
                # its directory stores "./" in front of every member. The
                # root is as stored, so tar must not unquote it.
                tar --no-unquote -xOf "$file" --occurrence=1 "${root}admin/include/$member" > "$target" 2> "$errors" < /dev/null ||
                    tar --no-unquote -xOf "$file" --occurrence=1 "./${root}admin/include/$member" > "$target" 2> "$errors" < /dev/null || status=$?
                ;;
            *)
                status=1
                ;;
        esac
        if [ "$status" -ne 0 ] || [ ! -s "$target" ]; then
            if [ "$member" = functions_base.php ]; then
                # Only the encoding comes from it: an archive without it
                # is still a site, of unknown encoding.
                rm -f "$target"
                continue
            fi
            if import_archive_locked "$errors"; then
                import_archive_report_failure "$file" "$errors"
            fi
            rm -f "$errors"
            return 1
        fi
    done
    rm -f "$errors"
}

#################################################################
# The web server configuration of the old server
#################################################################

# import_nginx_config_save <report> <output file>
# The nginx configuration of the old server, as the exporter's detect (or
# the manifest of its archive) carries it, one nginx_config_N line each,
# written back as text for the operator's custom rules and for the KVS
# rewrite rules. Prints the number of lines; fails when the report
# carries none.
import_nginx_config_save() {
    local report="$1" output="$2" lines

    sed -n 's/^nginx_config_[0-9][0-9]*=//p' "$report" 2>/dev/null | tr -d '\000-\010\013-\037\177' > "$output.tmp" || {
        rm -f "$output.tmp"
        return 1
    }
    if [ ! -s "$output.tmp" ]; then
        rm -f "$output.tmp"
        return 1
    fi
    chmod 600 "$output.tmp"
    mv -f "$output.tmp" "$output" || return 1
    lines=$(wc -l < "$output")
    printf '%s\n' "${lines//[!0-9]/}"
}

# import_nginx_rewrites_from_config <configuration> <site directory> [project path] [source] [source host]
# Recover server-level rewrites only. Rules inside another context cannot be
# flattened without changing request routing. Parse the dumped files and follow
# includes in their calling context; reject ambiguous input without emitting a
# partial result. The explicit source mode also imports complete routing
# fragments included at server level and adapts their local PHP backends.
import_nginx_rewrites_from_config() {
    local config="$1" site="${2%/}" project="${3:-}" mode="${4:-plain}" source_host="${5:-}"

    project=${project%/}
    awk -v site="$site" -v project="$project" -v mode="$mode" -v source_host="${source_host,,}" '
        function trim(s) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            return s
        }
        function unquote(s,    q) {
            q = substr(s, 1, 1)
            if ((q == "\"" || q == sprintf("%c", 39)) && substr(s, length(s), 1) == q)
                return substr(s, 2, length(s) - 2)
            return s
        }
        function serves_site(r) {
            sub(/\/$/, "", r)
            return r == site || (project != "" && r == project) || index(r, site "/") == 1 || (project != "" && index(r, project "/") == 1)
        }
        function describe_failure(f, id, reason) {
            if (failure == "") failure = (f == "" ? "<configuration>" : f) ":" node_line[f, id] ": " reason
        }
        function reject(f, id, reason) {
            unsafe = 1
            describe_failure(f, id, reason)
        }
        function node(f, s, kind, line_number,    id, name) {
            id = ++nodes[f]
            name = s
            sub(/[[:space:]].*$/, "", name)
            command[f, id] = unquote(name)
            argument[f, id] = trim(substr(s, length(name) + 1))
            raw[f, id] = s
            ending[f, id] = kind
            node_line[f, id] = line_number
            if (kind == "}") {
                if (s != "" || depth < 1) invalid = 1
                else closing[f, stack[depth--]] = id
            } else {
                if (s == "" || (kind == "{" && command[f, id] ~ /^(rewrite|root|include)$/)) invalid = 1
                if (kind == "{") stack[++depth] = id
            }
        }
        # Token boundaries follow nginx quoting, escaping and comments. A brace
        # in a quoted regex or in ${variable} is part of a word, not a block.
        function tokenize(f,    text, i, c, s, quote, escaped, comment, space, after_quote, line_number, first_line) {
            text = content[f]
            depth = 0
            space = 1
            line_number = 1
            for (i = 1; i <= length(text); i++) {
                c = substr(text, i, 1)
                if (c == "\n") line_number++
                if (comment) {
                    if (c != "\n") continue
                    comment = 0
                }
                if (escaped) { s = s c; escaped = 0; space = 0; continue }
                if (c == "\\") { s = s c; escaped = 1; space = 0; continue }
                if (quote != "") {
                    s = s c
                    if (c == quote) { quote = ""; after_quote = 1 }
                    continue
                }
                if (after_quote) {
                    if (c !~ /[[:space:];{)]/) invalid = 1
                    after_quote = 0
                }
                if (c == "#" && space) { comment = 1; continue }
                if (!first_line && c !~ /[[:space:]]/) first_line = line_number
                if ((c == "\"" || c == sprintf("%c", 39)) && space) {
                    quote = c; s = s c; space = 0; continue
                }
                if (c == "{" && !space && substr(s, length(s), 1) == "$") {
                    s = s c; continue
                }
                if (c == ";" || c == "{" || (c == "}" && space)) {
                    node(f, trim(s), c, first_line ? first_line : line_number)
                    s = ""; space = 1
                    first_line = 0
                    continue
                }
                if (c ~ /[[:space:]]/) {
                    if (!space) s = s " "
                    space = 1
                } else { s = s c; space = 0 }
            }
            if (quote != "" || escaped || trim(s) != "" || depth != 0) invalid = 1
        }
        # Match only dumped files. Never read source paths on the destination.
        function glob_regex(g,    re, i, c) {
            re = ""
            for (i = 1; i <= length(g); i++) {
                c = substr(g, i, 1)
                if (c == "*") re = re "[^/]*"
                else if (c == "?") re = re "[^/]"
                else if (c ~ /[.+(){}^$|\\]/) re = re "\\" c
                else re = re c
            }
            return re
        }
        function files_named(pattern, level,    n, i, j, re, value) {
            n = 0
            # Dynamic or escaped include paths cannot be resolved reliably.
            if (pattern ~ /[$\\]/) return 0
            if (mode == "source" && (index(pattern, "[") || index(pattern, "]"))) return 0
            re = "^" glob_regex(pattern ~ /^\// ? pattern : prefix "/" pattern) "$"
            for (i = 1; i <= nfiles; i++) if (files[i] ~ re) found[level, ++n] = files[i]
            if (n == 0 && pattern !~ /^\//) {
                re = "/" glob_regex(pattern) "$"
                for (i = 1; i <= nfiles; i++) if (files[i] ~ re) found[level, ++n] = files[i]
            }
            if (mode == "source" && n > 1 && !index(pattern, "*") && !index(pattern, "?")) return 0
            # nginx expands include globs in filename order.
            for (i = 2; i <= n; i++) {
                value = found[level, i]
                j = i - 1
                while (j > 0 && found[level, j] > value) {
                    found[level, j + 1] = found[level, j]; j--
                }
                found[level, j + 1] = value
            }
            return n
        }
        # Only an entire server-context routing fragment can be carried across.
        # A vhost or a general-purpose include is traversed for smaller fragments.
        function fragment_file(f, level,    result) {
            if (level > 32 || checking[f]) return 0
            checking[f] = 1
            result = fragment_nodes(f, level)
            delete checking[f]
            return result
        }
        function fragment_nodes(f, level,    i, name, kind, n, k, key) {
            key = "check" level
            for (i = 1; i <= nodes[f]; i++) {
                name = command[f, i]; kind = ending[f, i]
                if (kind == "{") {
                    if (name !~ /^(location|if)$/) return 0
                    i = closing[f, i]
                } else if (name == "include") {
                    n = files_named(unquote(argument[f, i]), key)
                    if (!n) return 0
                    for (k = 1; k <= n; k++) if (!fragment_file(found[key, k], level + 1)) return 0
                } else if (name == "access_log" && argument[f, i] != "off") return 0
                else if (name !~ /^(rewrite|set|return|break|error_page|add_header|expires|default_type|index|try_files|deny|allow|log_not_found|recursive_error_pages|access_log|auth_request|auth_request_set)$/) return 0
            }
            return 1
        }
        # Render complete blocks, including sibling handlers and access controls.
        # Expand dependencies from the dump, never from the destination filesystem.
        function render(f, first, last, indent, level, location_uri,    out, i, name, arg, kind, line, pad, n, k, key, child, backend, child_uri) {
            if (level > 32) { reject(f, first, "routing nesting exceeds the supported depth"); return "" }
            key = "render" level
            pad = sprintf("%*s", indent * 4, "")
            for (i = first; i <= last; i++) {
                name = command[f, i]; arg = argument[f, i]; kind = ending[f, i]
                line = raw[f, i]
                if (name == "include" && kind == ";") {
                    n = files_named(unquote(arg), key)
                    if (!n) reject(f, i, "include cannot be resolved from the source dump")
                    for (k = 1; k <= n; k++) {
                        child = found[key, k]
                        if (rendering[child]) { reject(f, i, "cyclic include"); continue }
                        rendering[child] = 1
                        out = out render(child, 1, nodes[child], indent, level + 1, location_uri)
                        delete rendering[child]
                    }
                    continue
                }
                if (kind == "{") {
                    if (name !~ /^(location|if)$/) { reject(f, i, "unsupported routing block: " name); return "" }
                    if (name == "location" && unquote(arg) == "/") reject(f, i, "root location conflicts with the destination vhost")
                    child_uri = location_uri
                    if (name == "location") {
                        child_uri = ""
                        if (arg ~ /^=[[:space:]]+/) {
                            child_uri = arg
                            sub(/^=[[:space:]]+/, "", child_uri)
                            child_uri = unquote(child_uri)
                            exact_locations[server_key, child_uri]++
                        }
                    }
                    out = out pad line " {\n"
                    # A recovered prefix or nested location can be selected
                    # directly by a server rewrite. Check the new URI before
                    # any local handler, even when it returns immediately.
                    if (name == "location") {
                        out = out pad "    if ($kvs_private_path) { return 403; }\n"
                        out = out pad "    include /run/kvs-nginx/admin/*.conf;\n"
                    }
                    out = out render(f, i + 1, closing[f, i] - 1, indent + 1, level + 1, child_uri) pad "}\n"
                    i = closing[f, i]
                    continue
                }
                if (name == "auth_request") {
                    backend = unquote(arg)
                    if (backend != "off") {
                        if (backend !~ /^\/[^[:space:]?$\\#]+$/) reject(f, i, "auth_request requires a literal local URI")
                        auth_uri[++auth_count] = backend
                        auth_file[auth_count] = f
                        auth_node[auth_count] = i
                    }
                } else if (name == "internal") {
                    if (location_uri != "") internal_locations[server_key, location_uri] = 1
                } else if (name == "fastcgi_pass") {
                    backend = unquote(arg)
                    if (backend !~ /^unix:[^[:space:]]*php[^[:space:]]*\.sock$/ &&
                        backend !~ /^(127\.0\.0\.1|localhost|\[::1\]|php-fpm):9000$/) reject(f, i, "fastcgi_pass is not a supported local PHP backend")
                    line = "fastcgi_pass php-fpm:9000"
                } else if (name == "fastcgi_param") {
                    if (arg ~ /^SCRIPT_FILENAME[[:space:]]+["\047]?\//) reject(f, i, "absolute SCRIPT_FILENAME requires an explicit path adaptation")
                } else if (name == "set" && arg ~ /^\$base[[:space:]]/) {
                    backend = arg
                    sub(/^\$base[[:space:]]+/, "", backend)
                    if (!serves_site(unquote(backend))) reject(f, i, "base path does not match the imported site")
                    line = "set $base /var/www/kvs"
                } else if (name == "access_log") {
                    if (arg != "off") reject(f, i, "access_log depends on source-specific logging")
                } else if (name !~ /^(rewrite|set|return|break|error_page|add_header|expires|default_type|index|try_files|deny|allow|log_not_found|recursive_error_pages|auth_request_set|fastcgi_index|fastcgi_read_timeout|fastcgi_send_timeout|fastcgi_connect_timeout|fastcgi_buffering|fastcgi_buffer_size|fastcgi_buffers|fastcgi_request_buffering|fastcgi_pass_request_body|fastcgi_pass_request_headers|fastcgi_intercept_errors|fastcgi_keep_conn|fastcgi_hide_header)$/) reject(f, i, "unsupported routing directive: " name)
                if (name == "rewrite") routing++
                out = out pad line ";\n"
            }
            return out
        }
        function collect(f, first, last, context, level,    i, name, arg, kind, n, k, child, rendered, base_path, names, parts, hostname) {
            if (level > 32) { reject(f, first, "include nesting exceeds the supported depth"); return }
            for (i = first; i <= last; i++) {
                name = command[f, i]; arg = argument[f, i]; kind = ending[f, i]
                if (name == "include" && kind == ";") {
                    n = files_named(unquote(arg), level)
                    if (!n) reject(f, i, "include cannot be resolved from the source dump")
                    for (k = 1; k <= n; k++) {
                        child = found[level, k]
                        if (active[child]) { reject(f, i, "cyclic include"); continue }
                        active[child] = 1
                        if (mode == "source" && context == 0 && fragment_file(child, 0)) {
                            rendering[child] = 1
                            rendered = render(child, 1, nodes[child], 0, 0)
                            delete rendering[child]
                            if (rendered != "") rules[++count] = rendered
                        } else collect(child, 1, nodes[child], context, level + 1)
                        delete active[child]
                    }
                } else if (kind == "{") {
                    if (name == "if" && context == 0) {
                        control = 1
                        describe_failure(f, i, "inline server-level if requires a complete routing fragment")
                    }
                    collect(f, i + 1, closing[f, i] - 1, context + 1, level + 1)
                    i = closing[f, i]
                } else if (name == "server_name" && context == 0) {
                    parts = split(arg, names, /[[:space:]]+/)
                    for (k = 1; k <= parts; k++) {
                        hostname = tolower(unquote(names[k]))
                        sub(/\.$/, "", hostname)
                        if (hostname == source_host || hostname == "www." source_host) host_matches = 1
                        else if (hostname ~ /^[a-z0-9][a-z0-9.-]*$/) other_host = 1
                        else any_host = 1
                    }
                } else if (name == "root" && context == 0 && serves_site(unquote(arg))) {
                    qualifies = 1
                } else if (mode == "source" && context == 0 && name == "root" && arg == "$base") {
                    uses_base = 1
                } else if (name == "rewrite") {
                    if (context != 0) reject(f, i, "nested rewrite requires its complete routing context")
                    routing++
                    rules[++count] = raw[f, i] ";"
                } else if (mode == "source" && context == 0 && name == "error_page") {
                    rules[++count] = raw[f, i] ";"
                } else if (mode == "source" && context == 0 && name ~ /^(auth_request|auth_request_set)$/) {
                    rules[++count] = render(f, i, i, 0, 0)
                } else if (name ~ /^(auth_request|auth_request_set)$/) {
                    control = 1
                    describe_failure(f, i, "authorization requires its complete routing context")
                } else if (mode == "source" && context == 0 && name == "set" && arg ~ /^\$base[[:space:]]/) {
                    base_path = arg
                    sub(/^\$base[[:space:]]+/, "", base_path)
                    if (serves_site(unquote(base_path))) base_matches = 1
                    else {
                        control = 1
                        describe_failure(f, i, "base path does not match the imported site")
                    }
                } else if (context == 0 && name ~ /^(set|return|break)$/) {
                    control = 1
                    describe_failure(f, i, "server-level " name " requires a complete routing fragment")
                }
            }
        }
        /^# configuration file .*:$/ {
            current = substr($0, 22, length($0) - 22)
            if (!(current in content)) {
                files[++nfiles] = current
                content[current] = ""
                if (nfiles == 1) {
                    prefix = current
                    sub(/\/[^\/]*$/, "", prefix)
                }
            }
            next
        }
        { content[current] = content[current] $0 "\n" }
        END {
            if (trim(content[""]) != "") files[++nfiles] = ""
            for (file_index = 1; file_index <= nfiles; file_index++) tokenize(files[file_index])
            if (invalid) {
                print "ERROR: nginx configuration syntax cannot be recovered safely; use IMPORT_NGINX_REWRITES." > "/dev/stderr"
                exit 1
            }
            # Whether a vhost named after the site serves its files: a vhost of
            # another host sharing them (a CDN origin) is then left out below.
            if (mode != "source" && source_host != "") {
                for (file_index = 1; file_index <= nfiles; file_index++) {
                    f = files[file_index]
                    for (entry = 1; entry <= nodes[f]; entry++) {
                        if (command[f, entry] != "server" || ending[f, entry] != "{" || argument[f, entry] != "") continue
                        qualifies = 0; host_matches = 0
                        active[f] = 1
                        collect(f, entry + 1, closing[f, entry] - 1, 0, 0)
                        delete active[f]
                        if (qualifies && host_matches) site_served = 1
                    }
                }
            }
            for (file_index = 1; file_index <= nfiles; file_index++) {
                f = files[file_index]
                for (entry = 1; entry <= nodes[f]; entry++) {
                    if (command[f, entry] != "server" || ending[f, entry] != "{" || argument[f, entry] != "") continue
                    qualifies = 0; unsafe = 0; control = 0; count = 0; routing = 0; uses_base = 0; base_matches = 0; host_matches = 0; failure = ""
                    other_host = 0; any_host = 0
                    server_key = f SUBSEP entry
                    auth_count = 0
                    active[f] = 1
                    collect(f, entry + 1, closing[f, entry] - 1, 0, 0)
                    delete active[f]
                    if (!qualifies && !(mode == "source" && uses_base && base_matches)) continue
                    # A CDN or development vhost can share the same filesystem.
                    # Never import its routing into the original public host. A
                    # catch-all, wildcard or regex name, or a site no vhost is
                    # named after, keeps the plain mode as it was.
                    if (source_host != "" && !host_matches && (mode == "source" || (site_served && other_host && !any_host))) continue
                    matched_servers++
                    if (mode == "source" && !routing) continue
                    # An omitted authorization endpoint might hit the destination
                    # front controller and return 200, accidentally granting access.
                    for (auth_index = 1; auth_index <= auth_count; auth_index++) {
                        if (exact_locations[server_key, auth_uri[auth_index]] != 1 || !internal_locations[server_key, auth_uri[auth_index]])
                            reject(auth_file[auth_index], auth_node[auth_index], "auth_request requires an imported exact internal location")
                    }
                    if (unsafe || (control && count > 0)) {
                        if (failure != "") print "ERROR: " failure > "/dev/stderr"
                        print "ERROR: nginx recovery requires a complete compatible routing fragment; set IMPORT_NGINX_REWRITES to a prepared file." > "/dev/stderr"
                        exit 1
                    }
                    if (mode == "source") {
                        candidate = ""
                        for (rule_index = 1; rule_index <= count; rule_index++) candidate = candidate rules[rule_index] "\n"
                        if (source_result != "" && source_result != candidate) {
                            print "ERROR: matching nginx servers use different routing rules; provide IMPORT_NGINX_REWRITES as a prepared file." > "/dev/stderr"
                            exit 1
                        }
                        source_result = candidate
                        continue
                    }
                    for (rule_index = 1; rule_index <= count; rule_index++) {
                        if (!seen[rules[rule_index]]++) output[++total] = rules[rule_index]
                    }
                }
            }
            if (mode == "source" && source_host != "" && !matched_servers) {
                print "ERROR: no exact source server_name with a matching site root; provide IMPORT_NGINX_REWRITES as a prepared file." > "/dev/stderr"
                exit 1
            }
            if (mode == "source") printf "%s", source_result
            else for (rule_index = 1; rule_index <= total; rule_index++) print output[rule_index]
        }' "$config"
}

#################################################################
# The old server over SSH
#################################################################

IMPORT_SSH_TARGET=""
IMPORT_SSH_OPTS=()
# ssh, or sshpass in front of it when the old server takes a password.
IMPORT_SSH_COMMAND=(ssh)
# The private directory of the control socket, where the transfer workers
# keep theirs too: a socket path must stay short.
IMPORT_SSH_SOCKET_DIR=""
# shellcheck disable=SC2034  # Read by docker/setup.sh.
IMPORT_REMOTE_PRIVILEGES=none
IMPORT_REMOTE_SUDO_ERROR=""
IMPORT_REMOTE_SUDO=no
IMPORT_REMOTE_PREFIX=()
# The program of the ordered copy, next to this file, for the old
# server's perl (import_ordered_copy).
IMPORT_ORDERED_COPY_WALKER_DEFAULT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/import-ordered-copy.pl"

# import_remote_path_ok <path>: paths travel through the remote shell and
# through rsync, so they are limited to characters no shell interprets.
import_remote_path_ok() {
    case "$1" in
        /*) [[ "$1" =~ ^[A-Za-z0-9._/@+,:=-]+$ ]] ;;
        *) return 1 ;;
    esac
}

# import_remote_path_check <path>: the same check, with the refusal
# explained. The path is not always typed by the operator: the detection
# on the old server can answer with a directory the transfer refuses.
import_remote_path_check() {
    import_remote_path_ok "$1" && return 0
    echo "ERROR: the remote site directory must be an absolute path without spaces or shell characters: '$1'" >&2
    return 1
}

# import_ssh_setup <host> <port> <user> <identity file> <batch yes|no> <accept new host keys yes|no> [password]
# One multiplexed connection for the whole import: a password is typed
# once on ssh's own prompt, never read by the setup, and every later
# command and the file transfer reuse the connection. Batch mode makes a
# headless run fail at once instead of waiting on a prompt nobody sees.
# An unknown host key is shown and confirmed by ssh itself unless the
# caller opted into accepting it: the first connection is the one where
# the old server's password travels. A password given to the setup
# (IMPORT_REMOTE_PASSWORD, for runs nobody attends) is handed to sshpass
# through its environment, never on a command line.
import_ssh_setup() {
    local host="$1"
    local port="${2:-22}"
    local user="${3:-root}"
    local key="$4"
    local batch="${5:-no}"
    local accept_new="${6:-no}"
    local password="${7:-}"
    local control_dir="${IMPORT_SSH_CONTROL_DIR:-/run/kvs-install}"

    if [ -z "$host" ] || [[ "$host" =~ [[:space:]] ]]; then
        echo "ERROR: invalid SSH host: '$host'" >&2
        return 1
    fi
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo "ERROR: invalid SSH port: '$port'" >&2
        return 1
    fi
    if [[ ! "$user" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "ERROR: invalid SSH user: '$user'" >&2
        return 1
    fi
    if [ -n "$key" ] && [ ! -r "$key" ]; then
        echo "ERROR: the SSH key $key is not readable" >&2
        return 1
    fi
    mkdir -p "$control_dir" && chmod 700 "$control_dir" || return 1
    IMPORT_SSH_PORT=$port
    IMPORT_SSH_SOCKET_DIR=$control_dir
    IMPORT_SSH_TARGET="${user}@${host}"
    IMPORT_SSH_OPTS=(
        -o ControlMaster=auto
        -o "ControlPath=$control_dir/ssh-%C"
        -o ControlPersist=15m
        -o ServerAliveInterval=30
        -o ConnectTimeout=20
        -p "$port"
    )
    if [ "${IMPORT_SSH_LEGACY_ALGORITHMS:-no}" = yes ]; then
        IMPORT_SSH_OPTS+=(-o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa)
    fi
    IMPORT_SSH_COMMAND=(ssh)
    if [ -n "$password" ]; then
        # sshpass answers ssh's password prompt from SSHPASS, so ssh's
        # password prompt must stay (no batch mode, one attempt).
        import_ensure_tool sshpass || return 1
        SSHPASS=$password
        export SSHPASS
        IMPORT_SSH_COMMAND=(sshpass -e ssh)
        IMPORT_SSH_OPTS+=(-o NumberOfPasswordPrompts=1)
        batch=no
    fi
    if [ "$batch" = yes ]; then
        IMPORT_SSH_OPTS+=(-o BatchMode=yes)
    fi
    if [ "$accept_new" = yes ]; then
        IMPORT_SSH_OPTS+=(-o StrictHostKeyChecking=accept-new)
    elif [ -n "$password" ]; then
        IMPORT_SSH_OPTS+=(-o StrictHostKeyChecking=yes)
    fi
    if [ -n "$key" ]; then
        IMPORT_SSH_OPTS+=(-i "$key" -o IdentitiesOnly=yes)
    fi
}

# import_ssh <command...>: run a command on the old server.
import_ssh() {
    # shellcheck disable=SC2029  # The arguments are meant for the remote shell.
    "${IMPORT_SSH_COMMAND[@]}" "${IMPORT_SSH_OPTS[@]}" "$IMPORT_SSH_TARGET" "$@"
}

# Quote a literal shell word. Keep apostrophes, backslashes and history
# expansion outside single quotes, escaped for both sh and login shells.
import_shquote() {
    local rest="$1" prefix quoted="'"
    local special="[\\\\'!]"
    while [[ $rest == *$special* ]]; do
        # shellcheck disable=SC2295  # special is the bracket pattern above.
        prefix=${rest%%$special*}
        rest=${rest#"$prefix"}
        quoted+="$prefix'\\${rest:0:1}'"
        rest=${rest:1}
    done
    printf "%s%s'" "$quoted" "$rest"
}

# import_ssh_close: end the multiplexed connection.
import_ssh_close() {
    [ -n "$IMPORT_SSH_TARGET" ] || return 0
    "${IMPORT_SSH_COMMAND[@]}" "${IMPORT_SSH_OPTS[@]}" -O exit "$IMPORT_SSH_TARGET" >/dev/null 2>&1 || true
}

# import_remote_privileges: what the SSH user may do on the old server.
# Sets IMPORT_REMOTE_PRIVILEGES to root, sudo (passwordless) or none (with
# sudo's last word in IMPORT_REMOTE_SUDO_ERROR: a password required, a tty
# required), and the prefix the remote commands and rsync run with. This
# is the first command on the connection: with a password, ssh asks for it
# here and the multiplexed connection keeps it for the rest of the import.
# shellcheck disable=SC2034  # The privilege variables are read by docker/setup.sh.
import_remote_privileges() {
    local uid

    IMPORT_REMOTE_PRIVILEGES=none
    IMPORT_REMOTE_SUDO_ERROR=""
    IMPORT_REMOTE_SUDO=no
    IMPORT_REMOTE_PREFIX=()
    # Keep stdout for the uid and relay diagnostics while SSH is running.
    # The inner substitution returns only the kind of actionable failure.
    uid=$(
        exec 3>&1
        if failure=$(
            set -o pipefail
            import_ssh id -u < /dev/null 2>&1 >&3 | {
                kind=""
                while IFS= read -r line || [ -n "$line" ]; do
                    printf '%s\n' "$line" >&2
                    line=${line%$'\r'}
                    [[ "$line" =~ [^[:space:]] ]] || continue
                    # Bash 4.2 parses a case inside a command substitution
                    # only when every pattern opens with a parenthesis.
                    case "$line" in
                        ('Host key verification failed.')
                            # OpenSSH follows the unknown-key detail with this line.
                            [ "$kind" = unknown ] || kind="" ;;
                        ('No '*' host key is known for '*) kind=unknown ;;
                        ('Unable to negotiate'*': no matching host key type found. Their offer: '*)
                            case ",${line##*Their offer: }," in
                                (*,ssh-rsa,*) kind=rsa ;;
                                (*) kind="" ;;
                            esac ;;
                        (*) kind="" ;;
                    esac
                done
                printf '%s' "$kind"
            }
        ); then exit 0; else status=$?; fi
        if [ "${IMPORT_SSH_COMMAND[0]:-}" = sshpass ] && { [ "$failure" = unknown ] || [ "$status" = 6 ]; }; then
            echo "  Verify the host key and record it in known_hosts for $IMPORT_SSH_TARGET (port $IMPORT_SSH_PORT), or set IMPORT_SSH_ACCEPT_NEW=y for this run." >&2
        fi
        if [ "$status" = 255 ] && [ "$failure" = rsa ]; then
            echo "  Enabling RSA/SHA-1 weakens the SSH policy. Prefer to upgrade the old server. If needed, set IMPORT_SSH_LEGACY_ALGORITHMS=yes for this import only, or limit the SSH option to that server's Host block. For key login, use an RSA identity only if the source refuses your modern key." >&2
        fi
        exit 1
    ) || return 1
    uid=${uid//[!0-9]/}
    if [ "$uid" = 0 ]; then
        IMPORT_REMOTE_PRIVILEGES=root
        return 0
    fi
    if IMPORT_REMOTE_SUDO_ERROR=$(import_ssh sudo -n true < /dev/null 2>&1 >/dev/null); then
        IMPORT_REMOTE_PRIVILEGES=sudo
        IMPORT_REMOTE_SUDO=yes
        IMPORT_REMOTE_PREFIX=(sudo -n)
        IMPORT_REMOTE_SUDO_ERROR=""
    else
        IMPORT_REMOTE_SUDO_ERROR=$(printf '%s' "$IMPORT_REMOTE_SUDO_ERROR" | tr -d '\000-\037\177' | tail -c 120)
    fi
}

# import_ssh_rsh: the remote shell command for rsync, one string. rsync
# splits it on spaces and honours quotes, so an option holding a space
# (a key path) is single-quoted.
import_ssh_rsh() {
    local option result="${IMPORT_SSH_COMMAND[*]}"

    for option in "$@" "${IMPORT_SSH_OPTS[@]}"; do
        case "$option" in
            *[[:space:]\'\"]*) result="$result '${option//\'/\'\'}'" ;;
            *) result="$result $option" ;;
        esac
    done
    printf '%s' "$result"
}

# import_mb_text <megabytes>: a size for a summary line.
import_mb_text() {
    local mb="$1"

    [[ "$mb" =~ ^[0-9]+$ ]] || { echo "?"; return 0; }
    if [ "$mb" -lt 1024 ]; then
        echo "$mb MB"
    elif [ "$mb" -lt 1048576 ]; then
        echo "$((mb / 1024)).$(((mb * 10 / 1024) % 10)) GB"
    else
        echo "$((mb / 1048576)).$(((mb * 10 / 1048576) % 10)) TB"
    fi
}

# import_remote_paths_ok <space separated paths>
# Paths for the exporter's --exclude and --include: plain, relative to the
# site directory, no .. component, only characters that survive the
# command line the old server's shell splits.
import_remote_paths_ok() {
    local item
    local -a items=()

    # Not split by an unquoted expansion, which would replace a wildcard
    # with the names it matches in the current directory.
    read -r -d '' -a items <<< "$1" || true
    for item in ${items[@]+"${items[@]}"}; do
        [[ "$item" =~ ^[A-Za-z0-9._@%+,=-][A-Za-z0-9._@%+,=/-]*$ ]] || return 1
        [[ "$item" != ".." && "$item" != ../* && "$item" != */.. && "$item" != */../* ]] || return 1
    done
    return 0
}

# import_remote_detect <exporter script> <site directory or empty> <output file> [size budget] [excluded paths] [included paths]
# Run the exporter's detection on the old server; the script travels on
# stdin, nothing is written there. The key=value report lands in the
# output file. The budget is how many seconds the exporter may spend
# measuring the site size (0: all of it); past it the report carries a
# lower bound and the filesystem usage; skip measures nothing, for a pass
# whose free space does not depend on it. The paths, space separated and
# relative to the site directory, are what the transfer leaves behind on
# top of what the exporter leaves on its own, and what it takes along
# after all.
import_remote_detect() {
    local exporter="$1"
    local dir="$2"
    local output="$3"
    local budget="${4:-}"
    local excludes="${5:-}"
    local includes="${6:-}"
    local item
    local -a options=()

    if [ -n "$dir" ]; then
        import_remote_path_check "$dir" || return 1
    fi
    case "$budget" in
        '') ;;
        skip) options=(--no-size) ;;
        *) options=(--size-timeout "$budget") ;;
    esac
    if [ -n "${IMPORT_DATABASE_FORMAT:-}" ]; then
        options+=(--database-format "$IMPORT_DATABASE_FORMAT")
    fi
    if [ -n "$excludes$includes" ] && ! import_remote_paths_ok "$excludes $includes"; then
        echo "ERROR: the paths to leave behind or take along must be plain paths relative to the site directory, space separated: '$excludes $includes'" >&2
        return 1
    fi
    for item in $excludes; do
        options+=(--exclude "$item")
    done
    for item in $includes; do
        options+=(--include "$item")
    done
    if [ -n "$dir" ]; then
        import_ssh "${IMPORT_REMOTE_PREFIX[@]}" bash -s -- "${options[@]}" detect "$dir" < "$exporter" > "$output"
    else
        import_ssh "${IMPORT_REMOTE_PREFIX[@]}" bash -s -- "${options[@]}" detect < "$exporter" > "$output"
    fi
}

# import_remote_links <exporter script> <site directory> <output file> [pattern...]
# Run the exporter's links command on the old server, leaving out what the
# transfer leaves out (the exclude_N patterns of the detection), as the
# detection searched. The patterns are names of the old server: the script
# goes to bash -s on its standard input behind a line setting the
# arguments, quoted for that bash (import_shquote), never as words for the
# login shell. The key=value report lands in the output file.
import_remote_links() {
    local exporter="$1"
    local dir="$2"
    local output="$3"
    local pattern words=""

    shift 3
    import_remote_path_check "$dir" || return 1
    for pattern in "$@"; do
        words+=" --exclude-pattern $(import_shquote "$pattern")"
    done
    { printf 'set --%s links %s\n' "$words" "$(import_shquote "$dir")"; cat -- "$exporter"; } |
        import_ssh "${IMPORT_REMOTE_PREFIX[@]}" bash -s > "$output"
}

# import_remote_recheck_links <report shown> <destination> [best-effort]
# After the transfer: search the old server for the links leading out of
# the site again and compare them with the report the operator saw
# (import_compare_external_links). best-effort, after a failed transfer,
# says nothing when the search cannot run (the connection may be gone).
# Status 0: the same links; 1: changed, unknown, or the search failed.
import_remote_recheck_links() {
    local shown="$1" destination="$2" mode="${3:-}" after status=0

    after=$(mktemp) || return 1
    if ! import_remote_links "$IMPORT_EXPORTER" "$IMPORT_REMOTE_DIR" "$after" ${IMPORT_EXCLUDE_PATTERNS[@]+"${IMPORT_EXCLUDE_PATTERNS[@]}"} ||
        [ "$(import_kv "$after" kvs_export)" != 1 ]; then
        rm -f "$after"
        [ "$mode" = best-effort ] && return 1
        echo -e "${RED:-}ERROR: the symbolic links of the site on $IMPORT_SSH_TARGET could not be listed again after the transfer (see the messages above), so what it followed is not known. Check what came into $destination, then run the setup again.${NC:-}" >&2
        return 1
    fi
    import_compare_external_links "$shown" "$after" "$destination" "$IMPORT_SSH_TARGET" || status=$?
    rm -f "$after"
    return "$status"
}

# import_remote_dump <exporter script> <site directory> <output file>
# Stream the compressed dump from the old server into the output file.
import_remote_dump() {
    local exporter="$1"
    local dir="$2"
    local output="$3"
    local -a options=()

    import_remote_path_check "$dir" || return 1
    if [ -n "${IMPORT_REMOTE_DATABASE_FORMAT:-}" ]; then
        options+=(--database-format "$IMPORT_REMOTE_DATABASE_FORMAT")
    fi
    import_ssh "${IMPORT_REMOTE_PREFIX[@]}" bash -s -- "${options[@]}" dump "$dir" < "$exporter" > "$output"
}

# import_reuse_dump <dump> <destination> <source> <table prefix>
# A run that stopped during the file transfer leaves the dump it received
# in place. IMPORT_REUSE_DUMP=yes takes it again instead of exporting the
# database once more, which takes hours on a large site. The files copied
# next are then newer than the rows, the order a live site tolerates, and
# the next pass exports a fresh dump. The dump must have come from the same
# source and be whole: a dump cut off by a lost connection is refused here,
# before the transfer, not once the files are in. A run records its source
# right after its dump, so a dump newer than that record comes from a run
# that stopped in between, possibly one pointed at another old server.
import_reuse_dump() {
    local dump="$1"
    local destination="$2"
    local source="$3"
    local prefix="$4"
    local marker_file marker info

    if [ ! -f "$dump" ] || [ -L "$dump" ] || [ ! -s "$dump" ]; then
        echo "ERROR: IMPORT_REUSE_DUMP=yes, but no dump received by an earlier run is in $dump; run without it to export the database again" >&2
        return 1
    fi
    marker_file=$(import_marker_file "$destination")
    marker=$(cat -- "$marker_file" 2>/dev/null) || marker=""
    if [ "$marker" != "$source" ]; then
        echo "ERROR: IMPORT_REUSE_DUMP=yes, but $dump was not received from $source${marker:+ (the last import here came from $marker)}; run without it to export the database again" >&2
        return 1
    fi
    if [ "$marker_file" -ot "$dump" ]; then
        echo "ERROR: IMPORT_REUSE_DUMP=yes, but $dump arrived after the last import from $source started, from a run that stopped before its files and may have read another old server; run without it to export the database again" >&2
        return 1
    fi
    if ! info=$(import_inspect_dump "$dump" "$prefix") || [ "$(import_field "$info" 4)" != yes ] ||
        [ "$(import_field "$info" 1)" -lt 1 ]; then
        echo "ERROR: IMPORT_REUSE_DUMP=yes, but $dump is incomplete or unreadable; run without it to export the database again" >&2
        return 1
    fi
    echo "  Reusing the dump received on $(date -r "$dump" '+%Y-%m-%d %H:%M') ($(du -h -- "$dump" | cut -f1)): the database is the one of that moment, the next pass exports a fresh one"
}

#################################################################
# Transfer progress
#################################################################

# import_bytes_text <bytes>: a size for a summary line, in the units of
# import_mb_text; below a megabyte, in kilobytes.
import_bytes_text() {
    local bytes="$1"

    [[ "$bytes" =~ ^[0-9]+$ ]] || { echo "?"; return 0; }
    if [ "$bytes" -lt 1048576 ]; then
        echo "$((bytes / 1024)) kB"
    else
        import_mb_text "$((bytes / 1048576))"
    fi
}

# import_count_text <number>: thousands separated, for a summary line.
import_count_text() {
    local n="$1" out=""

    [[ "$n" =~ ^[0-9]+$ ]] || { echo "?"; return 0; }
    while [ "${#n}" -gt 3 ]; do
        out=",${n: -3}$out"
        n=${n:0:${#n}-3}
    done
    echo "$n$out"
}

# import_rsync_stats_totals: reads the --stats block of an rsync dry run
# and prints "<files>\t<bytes>\t<site files>\t<site bytes>\t<site
# entries>": what the transfer moves (regular files and their size) and
# what the site holds: its regular files and their size, then its
# entries, the files, directories and links its whole scan lists. With -H
# the site counts every name of a hard-linked file and the transfer one;
# the entries count every name, as the checks of the transfer do. Prints
# nothing without the two transfer figures.
import_rsync_stats_totals() {
    awk '
        function number(s) { gsub(/[^0-9]/, "", s); return s + 0 }
        /^Number of files: / {
            site_entries = number($4)
            site_files = site_entries
            if (match($0, /reg: [0-9,.]+/)) site_files = number(substr($0, RSTART + 5, RLENGTH - 5))
        }
        /^Number of (regular )?files transferred: / { files = number($NF); have_files = 1 }
        /^Total file size: / { site_bytes = number($4) }
        /^Total transferred file size: / { bytes = number($5); have_bytes = 1 }
        END { if (have_files && have_bytes) printf "%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", files, bytes, site_files, site_bytes, site_entries }
    '
}

# import_count_file <destination>: where the last complete count of the
# site copied into a destination is kept, next to its source marker in
# IMPORT_MARKER_DIR. Nothing without that directory: a file in the
# destination would leave with the --delete of the mirror.
import_count_file() {
    [ -n "${IMPORT_MARKER_DIR:-}" ] || return 1
    printf '%s/%s.count\n' "$IMPORT_MARKER_DIR" "$(basename -- "$1")"
}

# import_count_timeout_file <destination>: present while the last count of
# the site copied into a destination ran out of its time
# (IMPORT_SIZE_TIMEOUT). The same scan over the same disks would run out
# of time again, so a later pass measures against the saved count instead
# of spending that time once more.
import_count_timeout_file() {
    [ -n "${IMPORT_MARKER_DIR:-}" ] || return 1
    printf '%s/%s.count-timeout\n' "$IMPORT_MARKER_DIR" "$(basename -- "$1")"
}

# import_count_scope <patterns...>: the exclusion patterns of a transfer
# as one word; a count describes the site under these patterns only.
import_count_scope() {
    printf '%s\n' "$@" | cksum | awk '{ print $1 "-" $2 }'
}

# import_count_save <destination> <scope> <entries> <files> <bytes>
# Keeps what a complete scan of the site found (the dry run of the count or
# of the plan, or the final rsync), with its date and the source the
# marker of the destination names: a later pass whose count does not
# finish in time measures its progress against it. Saves nothing without
# a marker or a figure, and never fails the transfer.
import_count_save() {
    local destination="$1" scope="$2" entries="$3" files="$4" bytes="$5" file source

    file=$(import_count_file "$destination") || return 0
    source=$(cat -- "$(import_marker_file "$destination")" 2>/dev/null) || return 0
    [ -n "$source" ] || return 0
    [[ "$entries" =~ ^[1-9][0-9]*$ && "$files" =~ ^[0-9]+$ && "$bytes" =~ ^[0-9]+$ ]] || return 0
    if ! {
        printf 'source=%s\nscope=%s\ndate=%s\n' "$source" "$scope" "$(date +%s)"
        printf 'entries=%s\nfiles=%s\nbytes=%s\n' "$entries" "$files" "$bytes"
    } > "$file.tmp" 2>/dev/null || ! mv -f -- "$file.tmp" "$file" 2>/dev/null; then
        rm -f -- "$file.tmp"
    fi
    return 0
}

# import_count_load <destination> <scope>
# Prints "<entries> <files> <bytes> <epoch>" of the saved count when it
# was made from the source the marker of the destination names now and
# under the same exclusions; nothing, and status 1, otherwise.
import_count_load() {
    local file source

    file=$(import_count_file "$1") || return 1
    [ -f "$file" ] || return 1
    source=$(cat -- "$(import_marker_file "$1")" 2>/dev/null) || return 1
    [ -n "$source" ] || return 1
    awk -v source="$source" -v scope="$2" '
        { key = $0; sub(/=.*/, "", key); value = $0; sub(/^[^=]*=/, "", value); saved[key] = value }
        END {
            if (saved["source"] != source || saved["scope"] != scope) exit 1
            if (saved["entries"] !~ /^[1-9][0-9]*$/ || saved["files"] !~ /^[0-9]+$/) exit 1
            if (saved["bytes"] !~ /^[0-9]+$/ || saved["date"] !~ /^[0-9]+$/) exit 1
            print saved["entries"], saved["files"], saved["bytes"], saved["date"]
        }
    ' "$file"
}

# Check the estimated remainder when the transport has no usable count.
# The saved rsync count uses logical bytes per name. A source inspection
# measures allocated blocks instead, so compare like units on both ends.
import_check_estimated_transfer_space() {
    local destination="$1" reserve="$2" saved_bytes="$3" report="${IMPORT_RESUME_SPACE_REPORT:-}"
    local total held remaining size field status="" stage=received
    local -a du_args=(-sbl)
    shift 3
    if [ -n "$saved_bytes" ]; then
        total=$saved_bytes
    elif [ -n "$report" ]; then
        # The allocation the copy needs; an older exporter reports it as
        # site_size_mb.
        field=site_required_mb
        size=$(import_kv "$report" "$field")
        if ! [[ "$size" =~ ^[0-9]+$ ]]; then
            field=site_size_mb
            size=$(import_kv "$report" "$field")
        fi
        status=$(import_kv "$report" site_size_status)
        if [[ "$size" =~ ^[0-9]+$ && ( "$status" = exact || "$status" = upper_bound || -z "$status" ) ]]; then
            size=$(import_decimal_mb "$size" "$field") || return 1
            total=$((size * 1048576))
            du_args=(-s -B1)
        else
            # Use the first pass's filesystem check and warning for an
            # unknown site size. A files-only pass still needs the raw dump.
            [ "${IMPORT_FILES_ONLY:-no}" != yes ] || stage=pending
            import_remote_free_space_check "$report" "$destination" '' "$stage"
            return $?
        fi
    else
        return 0
    fi
    if held=$(cd -- "$destination/" && du "${du_args[@]}" "$@" -- . 2>/dev/null); then
        held=${held%%[[:space:]]*}
    else
        echo "  Cannot measure the local site; checking space for the full estimate." >&2
        held=0
    fi
    remaining=$((total > held ? total - held : 0))
    [[ "$reserve" =~ ^[0-9]+$ ]] || reserve=0
    reserve=$(import_decimal_mb "$reserve" IMPORT_TRANSFER_RESERVE_MB) || return 1
    local details
    if ! details=$(import_free_space_mb_ok "$(((remaining + 1048575) / 1048576 + reserve))" "$destination" explain); then
        # Some filesystems allocate blocks even for an empty directory.
        if [ "$status" = upper_bound ] && [ "$held" -gt 0 ] &&
            [ -n "$(find "$destination/." -mindepth 1 -maxdepth 1 -printf x -quit)" ] &&
            import_free_space_mb_ok "$reserve" "$destination"; then
            echo "  WARNING: the unfiltered upper bound is only an estimate on this resumed pass; the database reserve fits. Files renamed on the source can still occupy space here." >&2
            return 0
        fi
        printf '%s\n' "$details" >&2
        echo "ERROR: cannot confirm space under $destination for the estimated $(import_bytes_text "$remaining") left and $(import_mb_text "$reserve") reserved for the database and its dumps, with a tenth of margin" >&2
        return 1
    fi
}

# import_rsync_totals <rsync arguments...>
# The dry run of the transfer, its statistics reduced by
# import_rsync_stats_totals: a scan of the old server without a byte
# moved, its memory bounded by the incremental recursion as for the
# transfer itself. An optional count gets IMPORT_SIZE_TIMEOUT seconds
# (300; 0 for no limit). A parallel worker plan must scan the whole tree:
# truncating it would leave all undiscovered files to the single final
# mirror. Prints nothing when rsync gave no statistics; returns 124 when
# the optional count ran out of time.
import_rsync_totals() {
    local budget="${IMPORT_SIZE_TIMEOUT:-300}"
    local -a listing=() statuses=()

    [[ "$budget" =~ ^[0-9]+$ ]] || budget=300
    if [ -n "${IMPORT_RSYNC_PLAN:-}" ]; then
        budget=0
        listing=(--out-format='KVS-PLAN %i %l %n')
    fi
    # --foreground keeps the scan in the process group of the setup, the one
    # Ctrl-C reaches: timeout otherwise moves itself, rsync and ssh into a
    # group of their own, and the setup waited for the whole scan of the
    # old server, minutes on a large site, before it stopped.
    LC_ALL=C timeout --foreground "$budget" rsync --dry-run --stats ${listing[@]+"${listing[@]}"} "$@" 2>"${IMPORT_RSYNC_COUNT_ERROR:-/dev/null}" |
        import_rsync_plan "${IMPORT_RSYNC_PLAN:-}" "${IMPORT_TRANSFER_CHUNK:-20000}" |
        import_rsync_stats_totals
    statuses=("${PIPESTATUS[@]}")
    [ "${statuses[1]}" -eq 0 ] || return "${statuses[1]}"
    [ "${statuses[2]}" -eq 0 ] || return "${statuses[2]}"
    return "${statuses[0]}"
}

# import_rsync_plan <directory> <chunk files>
# Keeps the regular files needing data, using rsync's own exclusions and
# link traversal, and decodes its documented octal filename escapes in the
# C locale. Their names go, NUL-delimited and in the order of the scan,
# into pieces with a "<files> <bytes>" line for each in <directory>/pieces;
# no name stays in memory. A piece holds a sixteenth of a chunk or 64 MB of
# data, then ends where the directory changes, so that a directory stays
# in one chunk when it can: rsync lists the parent directories of every
# name it is given, and a directory spread over several lists is listed
# in each. Inside a large directory a piece stops at twice that size. Once
# the scan is complete, import_rsync_chunks groups the pieces into the
# chunks the workers copy. The other lines of the dry run pass through.
import_rsync_plan() {
    LC_ALL=C awk -v directory="$1" -v chunk="$2" '
        function decode(s,    result, code) {
            result = ""
            while (match(s, /\\#[0-7][0-7][0-7]/)) {
                code = substr(s, RSTART + 2, 1) * 64 + substr(s, RSTART + 3, 1) * 8 + substr(s, RSTART + 4, 1)
                result = result substr(s, 1, RSTART - 1) sprintf("%c", code)
                s = substr(s, RSTART + 5)
            }
            return result s
        }
        function close_piece() {
            close(piece)
            printf "%.0f %.0f\n", piece_files, piece_bytes > (directory "/pieces")
            piece = ""
            full = 0
        }
        BEGIN {
            piece_limit = int(chunk / 16)
            if (piece_limit < 1) piece_limit = 1
            piece_cap = 2 * piece_limit
            if (piece_cap > chunk) piece_cap = chunk
        }
        directory != "" && /^KVS-PLAN (<|>)f[^ ]* [0-9]+ / {
            size = $3 + 0
            name = $0
            sub(/^KVS-PLAN [^ ]+ [0-9]+ /, "", name)
            name = decode(name)
            if (name == "" || name ~ /^\// || name ~ /(^|\/)\.\.(\/|$)/) {
                failed = 1
                exit 1
            }
            # Only a full piece looks at directories: the one it ends in.
            if (full) {
                folder = name
                if (!sub(/\/[^\/]*$/, "", folder)) folder = ""
            }
            if (piece != "" && ((full && folder != piece_folder) || piece_files >= piece_cap || piece_bytes + size > 134217728)) close_piece()
            if (piece == "") {
                piece = directory "/" (++pieces) ".piece"
                piece_files = 0
                piece_bytes = 0
            }
            printf "./%s%c", name, 0 > piece
            piece_files++
            piece_bytes += size
            if (!full && (piece_files >= piece_limit || piece_bytes >= 67108864)) {
                full = 1
                piece_folder = name
                if (!sub(/\/[^\/]*$/, "", piece_folder)) piece_folder = ""
            }
            files++
            bytes += size
            if (systime() - reported >= 10) {
                printf "  Planning parallel transfer: %.0f files to copy, %.2f GiB discovered; scan running.\n", files, bytes / 1073741824 > "/dev/stderr"
                fflush("/dev/stderr")
                reported = systime()
            }
            next
        }
        !/^KVS-PLAN / { print }
        END {
            if (failed) exit 1
            if (piece != "") close_piece()
        }
    '
}

# import_rsync_chunks <plan directory> <jobs> <chunk files>
# Groups the pieces of import_rsync_plan, in the order of the scan, into
# the chunk lists 1.list, 2.list... the workers take in turn, and prints
# how many there are. rsync builds the whole file list of a --files-from
# before it copies a byte, and keeps it in memory on both sides: a chunk
# holds at most <chunk files> files and 1 GB of data. Each chunk is also
# at most a (2 x jobs)th of the work left, counted as its data plus 64 kB
# a file, so the chunks shrink toward the end of the plan and the workers
# finish close together instead of waiting on a last large one.
import_rsync_chunks() {
    local plan="$1" jobs="$2" chunk="$3" number first last i count=0
    local -a pieces=()

    if [ -s "$plan/pieces" ]; then
        LC_ALL=C awk -v jobs="$jobs" -v chunk="$chunk" '
            { files[NR] = $1; bytes[NR] = $2; left += $2 + 65536 * $1 }
            END {
                i = 1
                while (i <= NR) {
                    target = left / (2 * jobs)
                    first = i
                    n = 0
                    b = 0
                    do {
                        n += files[i]
                        b += bytes[i]
                        i++
                    } while (i <= NR && b + 65536 * n < target && n + files[i] <= chunk && b + bytes[i] <= 1073741824)
                    left -= b + 65536 * n
                    printf "%d %d %d\n", ++count, first, i - 1
                }
            }
        ' "$plan/pieces" > "$plan/chunks" || return 1
        while read -r number first last; do
            pieces=()
            for ((i = first; i <= last; i++)); do
                pieces+=("$plan/$i.piece")
            done
            cat -- "${pieces[@]}" > "$plan/$number.list" || return 1
            rm -f -- "${pieces[@]}"
            count=$number
        done < "$plan/chunks"
        rm -f -- "$plan/pieces" "$plan/chunks"
    fi
    echo "$count"
}

# import_rsync_rechunk <plan directory> <files>
# Cuts the chunk lists of the plan, in order, into lists of at most <files>
# names, numbered from 1 again, and prints how many there are.
import_rsync_rechunk() {
    local plan="$1" files="$2" chunk=1 count=0 part
    local -a parts=()

    while [ -e "$plan/$chunk.list" ]; do
        mv -- "$plan/$chunk.list" "$plan/$chunk.whole" || return 1
        chunk=$((chunk + 1))
    done
    for ((chunk = 1; ; chunk++)); do
        [ -e "$plan/$chunk.whole" ] || break
        split -t '\0' -l "$files" -a 7 -d -- "$plan/$chunk.whole" "$plan/part." || return 1
        parts=("$plan"/part.*)
        for part in "${parts[@]}"; do
            [ -e "$part" ] || continue
            count=$((count + 1))
            mv -- "$part" "$plan/$count.list" || return 1
        done
        rm -f -- "$plan/$chunk.whole"
    done
    echo "$count"
}

# import_remote_plan_room <bytes>: whether the temporary directory of the
# old server takes chunk lists of that size and keeps 1 GB free: the old
# server still runs the live site, which must not run out of room because
# of an import. Prints the free space found there, in kB, when df tells it.
import_remote_plan_room() {
    local free

    # shellcheck disable=SC2016  # TMPDIR is the old server's.
    free=$(import_ssh sh -c "$(import_shquote 'df -Pk "${TMPDIR:-/var/tmp}"')" < /dev/null 2>/dev/null | awk 'NR == 2 { print $4 }')
    [[ "$free" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$free"
    [ "$free" -ge $(($1 / 1024 + 1048576)) ]
}

# import_remote_plan_dir: a new private directory on the old server for
# the chunk lists, printed.
import_remote_plan_dir() {
    local remote script

    # shellcheck disable=SC2016  # The source shell expands TMPDIR and parent.
    script='export LC_ALL=C; parent=${TMPDIR:-/var/tmp}; '
    # shellcheck disable=SC2016
    script+='case "$parent" in /|*[!A-Za-z0-9._/-]*) exit 1 ;; /*) ;; *) exit 1 ;; esac; '
    # shellcheck disable=SC2016
    script+='umask 077 && mktemp -d "$parent/kvs-import-plan.XXXXXX"'
    remote=$(import_ssh sh -c "$(import_shquote "$script")" < /dev/null 2>/dev/null) || return 1
    [[ "$remote" =~ ^/[A-Za-z0-9._/-]+/kvs-import-plan\.[A-Za-z0-9]+$ ]] || return 1
    printf '%s\n' "$remote"
}

# import_remote_plan_upload <plan directory> <remote directory>
# rsync relays a --files-from list read on this side to the sender on the
# old server, and that relay grows with the square of the list: with the
# rsync of Debian 13, 50,000 names kept one worker from copying anything
# for 30 s where the same list read on the old server took 3 s. The chunk
# lists go to the directory import_remote_plan_dir made there, in one tar
# stream over one SSH session, and the workers read them there.
import_remote_plan_upload() {
    local plan="$1" remote="$2"
    local -a statuses=()

    [[ "$remote" =~ ^/[A-Za-z0-9._/-]+/kvs-import-plan\.[A-Za-z0-9]+$ ]] || return 1
    (cd "$plan" && exec tar -cf - -- *.list) 2>/dev/null |
        import_ssh "tar -xmf - -C '$remote'" > /dev/null 2>&1
    statuses=("${PIPESTATUS[@]}")
    [ "${statuses[0]}" -eq 0 ] && [ "${statuses[1]}" -eq 0 ]
}

# import_remote_plan_remove <directory>: the directory
# import_remote_plan_dir made on the old server goes, and nothing else.
import_remote_plan_remove() {
    [[ "$1" =~ ^/[A-Za-z0-9._/-]+/kvs-import-plan\.[A-Za-z0-9]+$ ]] || return 0
    import_ssh "rm -rf -- '$1'" < /dev/null > /dev/null 2>&1 || true
}

# import_rsync_masters_close <directory>: the SSH masters the transfer
# workers kept in that directory end, and the directory goes.
import_rsync_masters_close() {
    local socket

    [ -n "$1" ] && [ -d "$1" ] || return 0
    for socket in "$1"/*; do
        [ -e "$socket" ] || continue
        "${IMPORT_SSH_COMMAND[@]}" -S "$socket" -O exit "$IMPORT_SSH_TARGET" < /dev/null > /dev/null 2>&1 || true
    done
    rm -rf -- "$1"
}

# import_rsync_log_progress <log> [bytes] [files]
# The bytes and files of the last progress record in the bounded tail of
# an rsync --info=progress2 log, or the given figures where they are
# larger: a record without a file count (inside a large file) or a log cut
# short never takes the count back.
import_rsync_log_progress() {
    tail -c 8192 -- "$1" 2>/dev/null | LC_ALL=C awk -v b="${2:-0}" -v f="${3:-0}" '
        BEGIN { RS = "\r|\n" }
        /^ *[0-9][0-9,.]*B? +[0-9]+% / {
            n = $1
            gsub(/[,.B]/, "", n)
            if (n + 0 > b + 0) b = n
            if (match($0, /xfr#[0-9]+/) && substr($0, RSTART + 4, RLENGTH - 4) + 0 > f + 0) f = substr($0, RSTART + 4, RLENGTH - 4)
        }
        END { printf "%.0f %.0f\n", b, f }
    '
}

# import_rsync_retry_delay <status> <attempt> <retries> <pause>
# The pause before another attempt at a chunk whose rsync lost the old
# server (statuses 5, 10, 12, 30, 35 and the 255 of ssh: the connection or
# the rsync of the old server gone, a timeout): <pause> seconds, doubled
# after each attempt, 5 minutes at most. False for any other status, or
# once <attempt> used the <retries> allowed after the first.
import_rsync_retry_delay() {
    local delay steps=$(($2 - 1))

    case "$1" in
        5 | 10 | 12 | 30 | 35 | 255) ;;
        *) return 1 ;;
    esac
    [ "$2" -le "$3" ] || return 1
    [ "$steps" -le 5 ] || steps=5
    delay=$(($4 << steps))
    [ "$delay" -le 300 ] || delay=300
    printf '%s\n' "$delay"
}

# import_rsync_workers <plan directory> <jobs> <remote shell> <rsync arguments...>
# Up to <jobs> workers copy the chunk lists 1.list, 2.list... of the plan
# in turn: when the rsync of a worker ends, the worker takes the next chunk
# nobody took, so a slow chunk holds no other back. A list goes once its
# chunk is copied. Each rsync runs in a process group of its own, which
# interruption stops with its SSH child. Every worker keeps one private
# log, started again for each chunk, whose bounded tail supplies one
# aggregate progress record per second to the existing progress renderer:
# the finished chunks plus the progress of the running ones, which never
# goes back. The messages of the chunks of worker <n> stay in <n>.err,
# the status of its last chunk in <n>.status. With IMPORT_RSYNC_REMOTE_PLAN,
# the lists are read in that directory of the old server instead of being
# relayed by rsync. With IMPORT_RSYNC_CONTROL_DIR, worker <n> reaches the
# old server through its own SSH master, socket <n> in that directory,
# which its first chunk opens and its later chunks reuse without
# authenticating again; the caller closes the masters
# (import_rsync_masters_close). A chunk whose rsync lost the old server
# starts again on the same worker after a pause, at most
# IMPORT_TRANSFER_RETRIES more times (8, about 20 minutes of pauses with
# IMPORT_TRANSFER_RETRY_PAUSE at 15 s), while the other workers go on:
# running the whole import again would mean a new dump and a new scan.
import_rsync_workers() (
    local plan="$1" jobs="$2" rsh="$3"
    shift 3
    local worker pid active result=0 status bytes files arg remote_program=rsync files_from worker_rsh
    local chunk last=0 next=1 shown=-1 done_bytes=0 done_files=0 markers offset delay tries
    local retries="${IMPORT_TRANSFER_RETRIES:-8}" pause="${IMPORT_TRANSFER_RETRY_PAUSE:-15}"
    local error_dir="${IMPORT_TRANSFER_LOG_DIR:-$plan}" control="${IMPORT_RSYNC_CONTROL_DIR:-}"
    local -a pids=() chunks=() seen_bytes=() seen_files=() offsets=() connected=() rsync_args=()
    local -a attempts=() retry_at=()
    if [[ "$retries" =~ ^[0-9]{1,3}$ ]]; then retries=$((10#$retries)); else retries=8; fi
    if [[ "$pause" =~ ^[0-9]{1,3}$ ]]; then pause=$((10#$pause)); else pause=15; fi
    # Keep the PID returned by $! as the session/process-group leader even
    # when a caller enabled shell job control (otherwise setsid may fork).
    set +m
    for arg in "$@"; do
        case "$arg" in
            --delete) ;;
            --rsync-path=*)
                remote_program=${arg#*=}
                [ "${IMPORT_RSYNC_SERIAL_AUTH:-no}" = yes ] || rsync_args+=("$arg")
                ;;
            *) rsync_args+=("$arg") ;;
        esac
    done
    if [ "${IMPORT_RSYNC_SERIAL_AUTH:-no}" = yes ]; then
        # This stderr marker comes from the remote shell after SSH has
        # authenticated, before rsync starts. Wait for it before opening
        # the next connection: established transfers remain concurrent,
        # but our unauthenticated connections never pile up at MaxStartups.
        rsync_args+=(--rsync-path="sh -c 'echo KVS_IMPORT_SSH_READY >&2; exec \"\$@\"' sh $remote_program")
    fi
    trap 'for pid in "${pids[@]}"; do [ -z "$pid" ] || kill -TERM -- "-$pid" 2>/dev/null || true; done; wait' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    while [ -e "$plan/$((last + 1)).list" ]; do
        last=$((last + 1))
    done
    while :; do
        active=0
        for ((worker = 1; worker <= jobs; worker++)); do
            pid=${pids[worker]:-}
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                active=$((active + 1))
                continue
            fi
            if [ -n "$pid" ]; then
                chunk=${chunks[worker]}
                status=0
                wait "$pid" || status=$?
                pids[worker]=""
                printf '%s\n' "$status" > "$error_dir/$worker.status"
                tail -c +$((offsets[worker] + 1)) -- "$error_dir/$worker.err" | sed '/^KVS_IMPORT_SSH_READY$/d' >&2
                # Its last record joins the count of the finished chunks,
                # also for an attempt that stopped: what it copied stays,
                # and only the file it was on is counted again.
                read -r bytes files <<< "$(import_rsync_log_progress "$plan/$worker.log" "${seen_bytes[worker]}" "${seen_files[worker]}")"
                done_bytes=$((done_bytes + bytes))
                done_files=$((done_files + files))
                case "$status" in
                    0) rm -f -- "$plan/$chunk.list" ;;
                    24)
                        [ "$result" -ne 0 ] || result=24
                        rm -f -- "$plan/$chunk.list"
                        ;;
                    *)
                        if ! delay=$(import_rsync_retry_delay "$status" "${attempts[worker]}" "$retries" "$pause"); then
                            tries=""
                            [ "${attempts[worker]}" -le 1 ] || tries=" after ${attempts[worker]} attempts"
                            echo "ERROR: transfer worker $worker failed on chunk $chunk of $last (rsync status $status)$tries" >&2
                            return "$status"
                        fi
                        echo "  Transfer worker $worker lost its connection on chunk $chunk of $last (rsync status $status); attempt $((attempts[worker] + 1)) of $((retries + 1)) in $delay s." >&2
                        retry_at[worker]=$((SECONDS + delay))
                        connected[worker]=""
                        ;;
                esac
            fi
            if [ -n "${retry_at[worker]:-}" ]; then
                # The same chunk again once the pause is over; the worker
                # takes no other one meanwhile. A master that died with the
                # connection leaves a stale socket, which ssh replaces.
                if [ "$SECONDS" -lt "${retry_at[worker]}" ]; then
                    active=$((active + 1))
                    continue
                fi
                retry_at[worker]=""
                chunk=${chunks[worker]}
                attempts[worker]=$((attempts[worker] + 1))
            else
                while [ "$next" -le "$last" ] && [ ! -s "$plan/$next.list" ]; do
                    next=$((next + 1))
                done
                [ "$next" -le "$last" ] || continue
                chunk=$next
                next=$((next + 1))
                attempts[worker]=1
            fi
            worker_rsh=$rsh
            if [ -n "$control" ]; then
                # -S names the socket whatever ControlPath the options give.
                worker_rsh="$rsh -S '${control//\'/\'\'}/$worker'"
            fi
            files_from="$plan/$chunk.list"
            if [ -n "${IMPORT_RSYNC_REMOTE_PLAN:-}" ]; then
                files_from=":$IMPORT_RSYNC_REMOTE_PLAN/$chunk.list"
            fi
            if [ -z "${offsets[worker]:-}" ]; then
                : > "$error_dir/$worker.err" || return 1
            fi
            offset=$(wc -c < "$error_dir/$worker.err")
            offsets[worker]=$offset
            markers=$(grep -cFx KVS_IMPORT_SSH_READY -- "$error_dir/$worker.err" || true)
            # --force permits a planned file to replace an obsolete nonempty
            # directory. It does not enable mirroring/deletion of sibling files.
            # A live site can remove a file after the plan was built. Missing
            # --files-from entries otherwise return 23 instead of vanished-file
            # status 24. The final whole-site pass still reconciles these paths.
            # Open both logs in the parent before forking. Redirections on the
            # background command itself run in the child, so readiness polling
            # can otherwise reach grep before the diagnostics file exists.
            # umask 0: see rsync_args in import_remote_files.
            if ! {
                (umask 0 && exec setsid rsync "${rsync_args[@]}" --force --no-recursive --dirs --from0 \
                    --ignore-missing-args --files-from="$files_from" -e "$worker_rsh" --info=progress2 --outbuf=L) \
                    < /dev/null &
                pids[worker]=$!
            } > "$plan/$worker.log" 2>> "$error_dir/$worker.err"; then
                echo "ERROR: could not open logs for transfer worker $worker" >&2
                return 1
            fi
            chunks[worker]=$chunk
            seen_bytes[worker]=0
            seen_files[worker]=0
            active=$((active + 1))
            # A worker with a master of its own authenticates once, on its
            # first chunk; without one, every chunk opens a new connection.
            if [ "${IMPORT_RSYNC_SERIAL_AUTH:-no}" = yes ] && [ -z "${connected[worker]:-}" ]; then
                while kill -0 "${pids[worker]}" 2>/dev/null &&
                    [ "$(grep -cFx KVS_IMPORT_SSH_READY -- "$error_dir/$worker.err" || true)" -le "$markers" ]; do
                    sleep 0.05
                done
                if [ "$(grep -cFx KVS_IMPORT_SSH_READY -- "$error_dir/$worker.err" || true)" -le "$markers" ]; then
                    status=0
                    wait "${pids[worker]}" || status=$?
                    pids[worker]=""
                    tail -c +$((offsets[worker] + 1)) -- "$error_dir/$worker.err" >&2
                    [ "$status" -ne 0 ] || status=1
                    printf '%s\n' "$status" > "$error_dir/$worker.status"
                    if ! delay=$(import_rsync_retry_delay "$status" "${attempts[worker]}" "$retries" "$pause"); then
                        tries=""
                        [ "${attempts[worker]}" -le 1 ] || tries=" after ${attempts[worker]} attempts"
                        echo "ERROR: transfer worker $worker ended before SSH was ready (status $status)$tries" >&2
                        return "$status"
                    fi
                    echo "  Transfer worker $worker could not reach the old server for chunk $chunk of $last (status $status); attempt $((attempts[worker] + 1)) of $((retries + 1)) in $delay s." >&2
                    retry_at[worker]=$((SECONDS + delay))
                    continue
                fi
                [ -z "$control" ] || connected[worker]=yes
            fi
        done
        [ "$active" -gt 0 ] || break
        if [ "$SECONDS" -ne "$shown" ]; then
            shown=$SECONDS
            bytes=$done_bytes
            files=$done_files
            for ((worker = 1; worker <= jobs; worker++)); do
                [ -n "${pids[worker]:-}" ] || continue
                read -r "seen_bytes[$worker]" "seen_files[$worker]" <<< "$(import_rsync_log_progress "$plan/$worker.log" "${seen_bytes[worker]}" "${seen_files[worker]}")"
                bytes=$((bytes + seen_bytes[worker]))
                files=$((files + seen_files[worker]))
            done
            printf ' %s 0%% 0.00B/s 0:00:00 (xfr#%s)\n' "$bytes" "$files"
        fi
        # A worker whose chunk ended waits for this poll before it takes
        # the next one: short, since the last chunks are small.
        sleep 0.05
    done
    printf ' %s 0%% 0.00B/s 0:00:00 (xfr#%s)\n' "$done_bytes" "$done_files"
    return "$result"
)

# What import_disk_sampler reads on the old server: its clock, the I/O
# counters of its block devices and which of them are whole disks.
# shellcheck disable=SC2016  # Expanded by the shell of the old server.
IMPORT_DISKSTATS_COMMAND='cat /proc/uptime /proc/diskstats; for d in /sys/block/*; do if [ -e "$d/device" ]; then echo "disk ${d##*/}"; fi; done'

# import_disk_busy <previous reading> <reading>
# How long each disk was busy between two readings of
# IMPORT_DISKSTATS_COMMAND, in percent of the time between them on the
# old server's own clock (/proc/uptime): field 13 of /proc/diskstats
# counts the milliseconds a device spent doing I/O. Prints one line,
# "<seconds between the readings> <disk> <percent>...", the busiest disk
# first, or "<seconds> nodisk" when the readings hold no whole disk, and
# nothing when they cannot be compared. The whole disks are those the old
# server lists in /sys/block with a device (a partition, md,
# device-mapper and loop devices have none, and md counts no I/O time),
# or the usual names of whole disks when /sys tells nothing.
import_disk_busy() {
    LC_ALL=C awk '
        FNR == 1 {
            part++
            if (NF == 2 && $1 ~ /^[0-9]+([.][0-9]+)?$/) clock[part] = $1 + 0
            else bad = 1
            next
        }
        $1 == "disk" && NF == 2 { if (part == 2) { disk[$2] = 1; listed = 1 }; next }
        NF >= 14 && $1 ~ /^[0-9]+$/ && $13 ~ /^[0-9]+$/ { ticks[part, $3] = $13 + 0; names[$3] = 1 }
        END {
            if (part != 2 || bad) exit
            elapsed = (clock[2] - clock[1]) * 1000
            if (elapsed <= 0) exit
            if (!listed) {
                for (name in names) if (name ~ /^(sd[a-z]+|hd[a-z]+|vd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/) disk[name] = 1
            }
            n = 0
            for (name in disk) {
                if (!((1, name) in ticks) || !((2, name) in ticks)) continue
                busy = (ticks[2, name] - ticks[1, name]) * 100 / elapsed
                # A counter that went back wrapped or was reset.
                if (busy < 0) continue
                if (busy > 100) busy = 100
                n++
                who[n] = name
                pct[n] = int(busy + 0.5)
            }
            out = sprintf("%d", elapsed / 1000 + 0.5)
            if (n == 0) out = out " nodisk"
            # The busiest first, then by name: a few disks, a plain selection.
            for (i = 1; i <= n; i++) {
                best = i
                for (j = i + 1; j <= n; j++) {
                    if (pct[j] > pct[best] || (pct[j] == pct[best] && who[j] < who[best])) best = j
                }
                name = who[i]; who[i] = who[best]; who[best] = name
                busy = pct[i]; pct[i] = pct[best]; pct[best] = busy
                out = out " " who[i] " " pct[i]
            }
            print out
        }
    ' "$1" "$2"
}

# import_disk_sampler <file> <seconds> [owner pid]
# Every <seconds>, reads the I/O counters of the old server through the
# multiplexed SSH connection (a few hundred bytes, read-only, no sudo)
# and writes into <file> "<epoch> <seconds measured> <disk> <percent>...",
# what import_disk_busy found between the last two readings that came,
# or "<epoch> 0 unknown noanswer|nodisk" while there is none. A reading
# that does not come within 15 s is dropped. It never prompts (BatchMode,
# unless sshpass answers the password): a lost master connection that
# needs a password typed in is not opened again.
# Runs until TERM, which ends its SSH command and its pause at once, or
# until the owner process is gone: a caller killed outright cannot stop
# it, and nothing should read the old server for a transfer that ended.
import_disk_sampler() {
    local file="$1" interval="$2" owner="${3:-}" probe="" nap="" good=no result
    local -a batch=()

    [ "${IMPORT_SSH_COMMAND[0]}" = sshpass ] || batch=(-o BatchMode=yes)
    # TERM can arrive after wait reaped a child but before its PID is cleared.
    # An already-finished probe or pause must not interrupt shutdown under -e.
    trap '[ -z "$probe" ] || kill "$probe" 2>/dev/null || true; [ -z "$nap" ] || kill "$nap" 2>/dev/null || true; rm -f -- "$file.reading" "$file.previous" "$file.tmp"; exit 0' TERM
    while [ -z "$owner" ] || kill -0 "$owner" 2>/dev/null; do
        timeout 15 "${IMPORT_SSH_COMMAND[@]}" "${batch[@]}" "${IMPORT_SSH_OPTS[@]}" "$IMPORT_SSH_TARGET" "sh -c '$IMPORT_DISKSTATS_COMMAND'" \
            < /dev/null > "$file.reading" 2>/dev/null &
        probe=$!
        if wait "$probe" && [ -s "$file.reading" ]; then
            probe=""
            result=""
            [ ! -s "$file.previous" ] || result=$(import_disk_busy "$file.previous" "$file.reading")
            case "$result" in
                "") ;;
                *" nodisk") good=yes; printf '%s 0 unknown nodisk\n' "$(date +%s)" > "$file.tmp" ;;
                *) good=yes; printf '%s %s\n' "$(date +%s)" "$result" > "$file.tmp" ;;
            esac
            [ -z "$result" ] || mv -f -- "$file.tmp" "$file"
            mv -f -- "$file.reading" "$file.previous"
        else
            probe=""
            # A reading that did not come leaves the last one in place,
            # which ages: the renderer says when it is too old.
            if [ "$good" = no ]; then
                printf '%s 0 unknown noanswer\n' "$(date +%s)" > "$file.tmp" && mv -f -- "$file.tmp" "$file"
            fi
        fi
        sleep "$interval" &
        nap=$!
        wait "$nap"
        nap=""
    done
    rm -f -- "$file.reading" "$file.previous" "$file.tmp"
}

# Turns the carriage returns of rsync into newlines, unbuffered so that awk
# gets each progress record at once. uutils stdbuf, the coreutils of Ubuntu
# 26.04, makes a directory in TMPDIR for the library it preloads and leaves
# it there at every run: it gets a TMPDIR of its own, which goes with the
# pipe, an interrupted one too.
import_progress_lines() (
    local buffer_dir

    buffer_dir=$(mktemp -d "${TMPDIR:-/tmp}/kvs-stdbuf.XXXXXX" 2>/dev/null) || exec stdbuf -o0 tr '\r' '\n'
    trap 'rm -rf -- "$buffer_dir"' EXIT
    TMPDIR=$buffer_dir stdbuf -o0 tr '\r' '\n'
)

# import_rsync_progress <bytes to transfer> <files to transfer> [terminal yes|no] [state file]
# Reads the output of rsync --info=progress2 and shows the transfer, one
# line a topic. Copied: the bytes and files done, out of the totals of the
# dry run when there are some. Checked: the entries rsync has checked
# (files, directories and links, every name of a hard-linked file), out
# of the entries of the whole site when they are known, or of those its
# scan has found so far: a repeat of a large site spends most of its time
# there, moving nothing. Rates: those of the last twenty seconds (the
# average since the start before that). Time: elapsed, and left, the
# longest of what the bytes, the files and the entries left take at the
# pace of the last five minutes (IMPORT_PROGRESS_PACE seconds; since the
# start before that), since the tail of a site is many small files where
# the bytes hardly move while the files go by. A repeat moves bytes in
# bursts, where the walk meets a changed file: a figure that did not move
# in the window while another did keeps its average since the start, one
# that never moved makes the time left a floor ("at least"), and a window
# where nothing moved gives no time left. No time left before five
# seconds have passed, and "left unknown" when nothing tells what is
# left. Disks: how busy the disks of the old server are, the last reading
# of import_disk_sampler in the file IMPORT_PROGRESS_DISKS names.
# Every line holds within 79 columns, so that an 80 column terminal
# never wraps it, even one that wraps as soon as its last column is
# written. The lines are rewritten in place on a terminal, and cut to its
# width when it is narrower (IMPORT_PROGRESS_COLUMNS, read from the
# terminal otherwise); a log gets them every thirty seconds. Whatever else
# rsync prints passes through, except its --stats block, which goes to
# IMPORT_PROGRESS_STATS when that names a file. rsync's own figures
# mislead here: the line it prints when a file completes carries the time
# elapsed and the average rate, not an estimate (its code switches to them
# on that line), and its percentage is relative to the files the scan has
# found so far. Use seconds from systime(), supported by Debian mawk and
# gawk. A random seed is not a portable timestamp.
# IMPORT_PROGRESS_ENTRIES gives the entries of the whole site from a
# complete scan; with IMPORT_PROGRESS_COUNTED, the date of the earlier
# pass that made it, shown with the figure since the site may have
# changed since. A scan of this pass that is done supersedes it, and a
# scan that finds more entries than it holds sets it aside.
# With a state file, the figures of the last record go there at the end,
# "<bytes> <files>", for a new attempt to count what is left.
import_rsync_progress() {
    local total_bytes="${1:-0}" total_files="${2:-0}" terminal="${3:-}" state="${4:-}"
    local entries="${IMPORT_PROGRESS_ENTRIES:-0}" counted="${IMPORT_PROGRESS_COUNTED:-}"
    local disks="${IMPORT_PROGRESS_DISKS:-}" stats="${IMPORT_PROGRESS_STATS:-}"
    local columns="${IMPORT_PROGRESS_COLUMNS:-}" pace="${IMPORT_PROGRESS_PACE:-300}" size=""
    local -a awk_options=()

    if [ -z "$terminal" ]; then
        if [ -t 1 ]; then terminal=yes; else terminal=no; fi
    fi
    if [ "$terminal" = yes ] && [ -z "$columns" ] && [ -t 1 ]; then
        # stty reads the size of the terminal on its standard input.
        { size=$(stty size <&3 2>/dev/null); } 3>&1
        columns=${size##* }
    fi
    [[ "$columns" =~ ^[0-9]+$ ]] || columns=0
    [[ "$entries" =~ ^[0-9]+$ ]] || entries=0
    # The Time line names the window: an hour at most keeps it in 79
    # columns.
    if [[ ! "$pace" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$pace" -gt 3600 ]; then pace=300; fi
    # mawk otherwise waits for a full input buffer. Its interactive mode
    # requires newline records, so normalize rsync carriage returns first.
    if awk -W version 2>&1 | grep '^mawk ' >/dev/null; then awk_options=(-W interactive); fi
    import_progress_lines | awk ${awk_options[@]+"${awk_options[@]}"} -v total_bytes="$total_bytes" -v total_files="$total_files" \
        -v terminal="$terminal" -v state="$state" -v entries="$entries" -v counted="$counted" -v disks="$disks" \
        -v stats="$stats" -v columns="$columns" -v pace="$pace" '
        function now() { return systime() }
        function commas(n,    s, r) {
            s = sprintf("%.0f", int(n))
            r = ""
            while (length(s) > 3) {
                r = "," substr(s, length(s) - 2) r
                s = substr(s, 1, length(s) - 3)
            }
            return s r
        }
        function size(b) {
            if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824)
            if (b >= 1048576) return sprintf("%.1f MB", b / 1048576)
            if (b >= 1024) return sprintf("%.0f kB", b / 1024)
            return sprintf("%d B", b)
        }
        function clock(s,    h, m) {
            s = int(s + 0.5)
            h = int(s / 3600)
            m = int((s % 3600) / 60)
            return sprintf("%d:%02d:%02d", h, m, s % 60)
        }
        # The block is rewritten by moving up one line per line drawn: a
        # line the terminal wraps would leave its first part behind.
        function fit(text) {
            if (columns > 1 && length(text) >= columns) return substr(text, 1, columns - 1)
            return text
        }
        # Back to the first line drawn, cleared with all below it.
        function erase() {
            if (!drawn) return
            printf "\r"
            if (drawn > 1) printf "\033[%dA", drawn - 1
            printf "\033[J"
            drawn = 0
        }
        function emit(n,    i, out) {
            if (terminal == "yes") {
                out = ""
                if (drawn) out = "\r"
                if (drawn > 1) out = out sprintf("\033[%dA", drawn - 1)
                for (i = 1; i <= n; i++) out = out fit(line[i]) (i < n ? "\033[K\n" : "\033[J")
                printf "%s", out
                drawn = n
            } else {
                for (i = 1; i <= n; i++) printf "%s\n", line[i]
            }
            fflush()
        }
        # The last reading of import_disk_sampler: "<epoch> <seconds>"
        # then "<disk> <percent>" pairs, busiest first, or "unknown" and
        # why. As many disks as 80 columns take.
        function disk_line(t,    text, n, f, i, item) {
            if (disks == "") return ""
            text = ""
            if ((getline text < disks) <= 0) { close(disks); return "" }
            close(disks)
            n = split(text, f, " ")
            if (n < 3 || f[1] !~ /^[0-9]+$/ || f[2] !~ /^[0-9]+$/) return ""
            if (t - f[1] > 3 * f[2] + 60) return "  Disks:   no reading from the old server for " clock(t - f[1])
            if (f[3] == "unknown") {
                if (f[4] == "nodisk") return "  Disks:   the old server lists no whole disk in /proc/diskstats"
                return "  Disks:   the old server gave no reading over SSH"
            }
            text = "  Disks:   old server busy"
            for (i = 3; i + 1 <= n; i += 2) {
                item = sprintf("%s %s %d%%", (i > 3 ? "," : ""), f[i], f[i + 1])
                # Room for ", 12 more" unless this is the last disk, and
                # for " (last 120 s)", within 79 columns.
                if (i > 3 && length(text item) > (i + 1 >= n ? 66 : 56)) {
                    text = text sprintf(", %d more", (n - i + 1) / 2)
                    break
                }
                text = text item
            }
            return text sprintf(" (last %d s)", f[2])
        }
        # The seconds the rest of a figure takes at its pace over the
        # window, or at its average since the start when it did not move
        # in the window; -1 when it never moved.
        function needs(rest, recent, average) {
            if (recent > 0) return rest / recent
            if (average > 0) return rest / average
            return -1
        }
        function report(final,    t, elapsed, i, o, byte_rate, file_rate, check_rate, checked, n, pct, whole, estimate, outdated, dt, pace_bytes, pace_files, pace_checked, known, partial, left, r, text, check_text) {
            t = now()
            if (!final) {
                if (terminal == "yes" && t == shown) return
                if (terminal != "yes" && t - shown < 30) return
            }
            shown = t
            elapsed = t - start
            if (elapsed < 0) elapsed = 0
            checked = found - to_check
            if (checked < 0) checked = 0
            seen_bytes[t] = bytes
            seen_files[t] = files
            seen_checked[t] = checked
            for (i in seen_bytes) if (i < t - 20 || i > t) {
                delete seen_bytes[i]
                delete seen_files[i]
                delete seen_checked[i]
            }
            o = -1
            for (i = t - 20; i < t; i++) if (i in seen_bytes) { o = i; break }
            if (o >= 0) {
                byte_rate = (bytes - seen_bytes[o]) / (t - o)
                file_rate = (files - seen_files[o]) / (t - o)
                check_rate = (checked - seen_checked[o]) / (t - o)
            } else if (elapsed > 0) {
                byte_rate = bytes / elapsed
                file_rate = files / elapsed
                check_rate = checked / elapsed
            } else {
                byte_rate = 0
                file_rate = 0
                check_rate = 0
            }
            if (check_rate < 0) check_rate = 0
            if (final) {
                if (elapsed > 0) {
                    byte_rate = bytes / elapsed
                    file_rate = files / elapsed
                }
                n = 0
                line[++n] = sprintf("  Transferred %s files, %s in %s", commas(files), size(bytes), clock(elapsed))
                text = sprintf("  Average %s/s, %s files/s", size(byte_rate), commas(file_rate))
                if (found > 0) text = text sprintf("; %s entries checked", commas(checked))
                line[++n] = text
                if (terminal == "yes") erase()
                for (i = 1; i <= n; i++) printf "%s\n", line[i]
                fflush()
                return
            }
            # The pace of the time left: thirty samples over the window,
            # the oldest the last one at least a window old.
            if (t - pace_t[pace_last] >= pace_step) {
                pace_last++
                pace_t[pace_last] = t
                pace_b[pace_last] = bytes
                pace_f[pace_last] = files
                pace_c[pace_last] = checked
            }
            while (pace_first < pace_last && pace_t[pace_first + 1] <= t - pace) {
                delete pace_t[pace_first]
                delete pace_b[pace_first]
                delete pace_f[pace_first]
                delete pace_c[pace_first]
                pace_first++
            }
            dt = t - pace_t[pace_first]
            pace_bytes = 0
            pace_files = 0
            pace_checked = 0
            if (dt > 0) {
                pace_bytes = (bytes - pace_b[pace_first]) / dt
                pace_files = (files - pace_f[pace_first]) / dt
                pace_checked = (checked - pace_c[pace_first]) / dt
            }
            # The whole of the entries: this pass, once its scan is done;
            # otherwise the given count, unless the scan found more.
            whole = entries
            estimate = (counted != "")
            outdated = 0
            if (found > 0 && scan_done) {
                whole = found
                estimate = 0
            } else if (whole > 0 && found > whole) {
                whole = 0
                outdated = 1
            }
            n = 0
            if (total_bytes > 0 || total_files > 0) {
                if (total_bytes > 0) pct = 100 * bytes / total_bytes
                else pct = 100 * files / total_files
                if (pct > 100) pct = 100
                line[++n] = sprintf("  Copied:  %s of %s (%d%%), %s of %s files", size(bytes), size(total_bytes), pct, commas(files), commas(total_files))
            } else {
                line[++n] = sprintf("  Copied:  %s, %s files", size(bytes), commas(files))
            }
            if (found > 0) {
                if (whole > 0) {
                    pct = 100 * checked / whole
                    if (pct > 100) pct = 100
                    if (estimate) line[++n] = sprintf("  Checked: %s of about %s entries (%d%%), count of %s", commas(checked), commas(whole), pct, counted)
                    else line[++n] = sprintf("  Checked: %s of %s entries (%d%%)", commas(checked), commas(whole), pct)
                } else {
                    line[++n] = sprintf("  Checked: %s of %s entries found so far, scan running", commas(checked), commas(found))
                }
            }
            text = sprintf("  Rates:   %s/s, %s files/s copied", size(byte_rate), commas(file_rate))
            if (found > 0) {
                check_text = sprintf("%s entries/s checked", (elapsed > 0 ? commas(check_rate) : "?"))
                if (length(text ", " check_text) > 79) {
                    line[++n] = text
                    text = "           " check_text
                } else text = text ", " check_text
            }
            line[++n] = text
            known = (total_bytes > 0 || total_files > 0 || (whole > 0 && found > 0))
            if (!known) {
                if (outdated) text = "left unknown, the site grew since " counted
                else text = "left unknown: no complete count of this site yet"
            } else if (elapsed < 5 || dt < 1) {
                text = "time left unknown yet"
            } else if (pace_bytes <= 0 && pace_files <= 0 && pace_checked <= 0) {
                text = "time left unknown: no progress " (elapsed >= pace ? "in the last " window : "so far")
            } else {
                left = 0
                partial = 0
                if (total_bytes > bytes) {
                    r = needs(total_bytes - bytes, pace_bytes, bytes / elapsed)
                    if (r < 0) partial = 1
                    else if (r > left) left = r
                }
                if (total_files > files) {
                    r = needs(total_files - files, pace_files, files / elapsed)
                    if (r < 0) partial = 1
                    else if (r > left) left = r
                }
                if (whole > 0 && found > 0 && whole > checked) {
                    r = needs(whole - checked, pace_checked, checked / elapsed)
                    if (r < 0) partial = 1
                    else if (r > left) left = r
                }
                # Past 10,000 hours the figure says nothing more and would
                # widen the line.
                if (left >= 36000000) text = "over 10,000 hours"
                else text = (partial ? "at least " : "about ") clock(left)
                text = text " left (pace " (elapsed >= pace ? "of the last " window : "so far") ")"
                if (partial && left < 1) text = "time left unknown: nothing copied so far"
            }
            line[++n] = sprintf("  Time:    %s elapsed, %s", clock(elapsed), text)
            text = disk_line(t)
            if (text != "") line[++n] = text
            emit(n)
        }
        BEGIN {
            start = now()
            shown = -100
            bytes = 0
            files = 0
            found = 0
            to_check = 0
            scan_done = 0
            drawn = 0
            in_stats = 0
            pace += 0
            pace_step = int(pace / 30)
            if (pace_step < 1) pace_step = 1
            if (pace >= 60) window = sprintf("%d min", pace / 60)
            else window = sprintf("%d s", pace)
            pace_first = 1
            pace_last = 1
            pace_t[1] = start
            pace_b[1] = 0
            pace_f[1] = 0
            pace_c[1] = 0
        }
        # Some rsync versions retain the B suffix with --no-human-readable.
        /^ *[0-9][0-9,.]*B? +[0-9]+% +[0-9.]+[kMGT]?B\/s +[0-9]+:[0-9][0-9]:[0-9][0-9]/ {
            b = $1
            gsub(/[,.B]/, "", b)
            bytes = b + 0
            if (match($0, /xfr#[0-9]+/)) files = substr($0, RSTART + 4, RLENGTH - 4) + 0
            if (match($0, /chk=[0-9]+\/[0-9]+/)) {
                split(substr($0, RSTART + 4, RLENGTH - 4), chk, "/")
                to_check = chk[1] + 0
                found = chk[2] + 0
                scan_done = ($0 ~ /to-chk=/)
            }
            report(0)
            next
        }
        /^[[:space:]]*$/ { next }
        # The --stats block rsync ends with: the counts of the whole site,
        # for the caller, not for the screen.
        stats != "" && /^Number of files: / { in_stats = 1 }
        in_stats && /^(Number of |Total |Literal data|Matched data|File list |sent |total size is )/ {
            print > stats
            next
        }
        {
            if (terminal == "yes") erase()
            print
            fflush()
        }
        END {
            report(1)
            if (stats != "") close(stats)
            if (state != "") printf "%.0f %.0f\n", bytes, files > state
        }
    '
}

# import_remote_transfer_jobs <jobs> <rsync version on the old server>
# The parallel workers pass rsync --ignore-missing-args, which rsync knows
# from 3.1.0 (2013); the 3.0.x of CentOS 6 or Debian 7 answers "unknown
# option" and every worker fails. Prints the streams to use: one for such
# a server, with the reason on stderr, else the number given.
import_remote_transfer_jobs() {
    local jobs="$1" version="$2"

    if [ "$jobs" -gt 1 ] && [[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] &&
        [ "$(printf '%s\n' 3.1.0 "$version" | sort -V | head -n 1)" != 3.1.0 ]; then
        echo "  rsync $version on the old server has no --ignore-missing-args (rsync 3.1.0): the parallel workers would fail, so the transfer runs in one stream" >&2
        jobs=1
    fi
    printf '%s\n' "$jobs"
}

# POSIX sh shared by the exclusion probe and the binary transfer.
import_remote_tar_selection() {
    cat <<'SH'
site_tar=tar
version=$(tar --version 2>&1 </dev/null)
case $version in
    *'GNU tar'*|*BusyBox*|*busybox*) ;;
    *)
        if command -v gtar >/dev/null 2>&1 && alternate=$(gtar --version 2>/dev/null </dev/null); then
            case $alternate in *'GNU tar'*) site_tar=gtar; version=$alternate ;; esac
        fi ;;
esac
SH
}

# Check the old server's matching before a dump, take-over or file copy.
# A tar accepting --exclude can still silently omit a wanted directory.
import_remote_tar_exclusions_ok() {
    {
        import_remote_tar_selection
        cat <<'SH'
case $version in
    *'GNU tar'*) set -- --wildcards ;;
    *BusyBox*|*busybox*) set -- ;;
    *)
        first=${version%%'
'*}
        echo "ERROR: tar reports: $first. Transient directories (tmp and compiled templates) are always left out. Put GNU tar or BusyBox tar first on PATH or install GNU tar as gtar, or install rsync on the old server." >&2
        exit 2 ;;
esac
probe=$(mktemp -d) || exit 2
trap 'rm -rf -- "$probe"' 0
mkdir -p "$probe/src/tmp" "$probe/src/other/tmp" "$probe/out" || exit 2
: > "$probe/src/tmp/member" && : > "$probe/src/other/tmp/member" || exit 2
if "$site_tar" -C "$probe/src" "$@" '--exclude=./tmp/*' -cf "$probe/archive" . &&
    "$site_tar" -C "$probe/out" -xf "$probe/archive" &&
    [ -d "$probe/out/tmp" ] && [ ! -e "$probe/out/tmp/member" ] && [ -f "$probe/out/other/tmp/member" ]; then
    exit 0
fi
echo "ERROR: the old server tar cannot apply --exclude as required; install GNU tar and retry" >&2
exit 2
SH
    } | import_ssh "${IMPORT_REMOTE_PREFIX[@]}" sh -s
}

# import_remote_tar_reread <messages of tar> <site directory>
# GNU tar completes a file it cannot read to its end with zeros. When the
# read that met a bad sector returned the bytes before it, tar only says
# that the file shrank and exits as for a file a live site changed. Reads
# these files again on the old server: false when one cannot be read.
import_remote_tar_reread() {
    local messages="$1" dir="$2" names name

    names=$(LC_ALL=C sed -n 's/^[^:]*: \.\/\(.*\): File shrank by .*$/\1/p' "$messages")
    [ -n "$names" ] || return 0
    {
        printf 'cd %s || exit 1\nstatus=0\n' "$(import_shquote "$dir")"
        while IFS= read -r name; do
            printf -v name '%b' "${name//\\:/:}"
            name=$(import_shquote "./$name")
            printf '[ ! -e %s ] || cat %s > /dev/null || status=1\n' "$name" "$name"
        done <<< "$names"
        # shellcheck disable=SC2016  # The status is the one of the old server's shell.
        echo 'exit "$status"'
    } | import_ssh "${IMPORT_REMOTE_PREFIX[@]}" sh -s
}

#################################################################
# Ordered copy
#################################################################

# import_ordered_copy_state <destination>: the file that keeps the point
# an ordered copy of the destination reached, next to its source marker
# in IMPORT_MARKER_DIR. Nothing without that directory: the point then
# lasts the run only.
import_ordered_copy_state() {
    [ -n "${IMPORT_MARKER_DIR:-}" ] || return 0
    printf '%s/%s.order\n' "$IMPORT_MARKER_DIR" "$(basename -- "$1")"
}

# import_ordered_copy_point <destination> <state file>
# Where an ordered copy of the destination starts, printed: "start" when
# the destination is empty, the point an interrupted ordered copy recorded
# otherwise. False when the destination holds files no ordered copy left
# unfinished (a repeat, which one rsync carries change by change).
import_ordered_copy_point() {
    local destination="$1" state="$2" point=""

    local entry
    entry=$(find "$destination" -mindepth 1 -maxdepth 1 ! -name .kvs-import-source -print -quit) || return 1
    if [ -z "$entry" ]; then
        echo start
        return 0
    fi
    [ -n "$state" ] && [ -s "$state" ] && read -r point < "$state" || return 1
    [[ "$point" =~ ^(start|([0-9a-f]{2})+)$ ]] || return 1
    printf '%s\n' "$point"
}

# import_ordered_copy_path <point>: the file a point names, for a message,
# with control characters replaced.
import_ordered_copy_path() {
    printf '%b' "$(printf '%s' "$1" | sed 's/../\\x&/g')" | tr '\000-\037\177' '?'
}

# import_ordered_copy_drop_unread <messages of the walker> <destination>
# The old server's tar completes a file it cannot read to its end (a bad
# sector) with zeros, under its size and modification time there: the rsync
# pass would take that copy for complete and say nothing. The files the
# walker names go, so that the rsync reads them again and reports them.
import_ordered_copy_drop_unread() {
    local messages="$1" destination="$2" hex path

    while read -r hex; do
        [[ "$hex" =~ ^([0-9a-f]{2})+$ ]] || continue
        printf -v path '%b' "$(printf '%s' "$hex" | sed 's/../\\x&/g')"
        [[ "/$path/" != */../* ]] || continue
        rm -f -- "$destination/$path" || return 1
    done < <(sed -n 's/^KVS-ORDER unread //p' "$messages" 2>/dev/null)
}

# import_ordered_copy <walker> <site directory> <destination> <state file> <chunk files> <point> [patterns...]
# The bulk of a transfer with one worker. The walker (import-ordered-copy.pl,
# which perl on the old server reads from stdin; nothing is written there)
# goes through the site in name order and sends chunks of at most <chunk
# files> files and 1 GB as tar archives, each in the order of the blocks of
# its files on the disk of the old server: a disk that holds millions of
# small files reads them in one sweep per chunk instead of seeking between
# directories. A tar here unpacks each chunk, with the modification times
# to the nanosecond. The final rsync normalizes ownership. Each chunk is one
# SSH session over the shared connection, and its last file goes to the
# state file once it is in: a lost connection starts again from there
# after the pauses of import_rsync_retry_delay, and so does the next run if
# this one stops. Prints progress records for import_rsync_progress that
# never go back, messages on stderr. Returns 0 once the walk reached the end
# of the site; 3 when the ordered copy cannot go on (no perl, GNU tar or
# block map on the old server, or a chunk failed another way), so that the
# rsync pass copies what is left; 255 once a lost connection used its
# attempts.
import_ordered_copy() (
    local walker="$1" dir="$2" destination="$3" state="$4" chunk="$5" point="$6"
    shift 6
    local pattern work line reason ended attempt=1 delay tries sent=0
    local done_files=0 done_bytes=0 shown_files=0 shown_bytes=0
    local retries="${IMPORT_TRANSFER_RETRIES:-8}" pause="${IMPORT_TRANSFER_RETRY_PAUSE:-15}"
    local -a hex=() statuses=()

    if [[ "$retries" =~ ^[0-9]{1,3}$ ]]; then retries=$((10#$retries)); else retries=8; fi
    if [[ "$pause" =~ ^[0-9]{1,3}$ ]]; then pause=$((10#$pause)); else pause=15; fi
    work=$(mktemp -d "${TMPDIR:-/var/tmp}/kvs-import-order.XXXXXX" 2>/dev/null || mktemp -d) || return 1
    trap 'import_ordered_copy_drop_unread "$work/walk.err" "$destination"; rm -rf -- "$work"' EXIT
    [ -n "$state" ] || state="$work/state"
    # The patterns and the point travel in hexadecimal: the shell of the
    # old server splits the command line. The walker reads rsync wildcards,
    # and only the "/*" at the end of a pattern is one.
    for pattern in "$@"; do
        case "$pattern" in
            */\*) pattern="$(import_glob_escape "${pattern%/\*}")/*" ;;
            *) pattern=$(import_glob_escape "$pattern") ;;
        esac
        hex+=("$(printf '%s' "$pattern" | od -An -v -tx1 | tr -d ' \n')")
    done
    while :; do
        # Recorded before the first chunk too: an interrupted chunk leaves
        # files behind, and the next run resumes the ordered copy instead
        # of handing a partly filled site to the rsync pass.
        { printf '%s\n' "$point" > "$state.new" && mv -f -- "$state.new" "$state"; } || return 1
        import_ssh "${IMPORT_REMOTE_PREFIX[@]}" perl - chunk "$dir" "$chunk" 1073741824 "$point" "${hex[@]}" < "$walker" 2> "$work/walk.err" |
            (umask 0; LC_ALL=C tar --no-same-owner --numeric-owner -C "$destination" -xvvf -) 2> "$work/tar.err" |
            LC_ALL=C awk -v files="$done_files" -v bytes="$done_bytes" -v shown_files="$shown_files" -v shown_bytes="$shown_bytes" -v out="$work/count" '
                function show() {
                    if (files > shown_files) shown_files = files
                    if (bytes > shown_bytes) shown_bytes = bytes
                    printf " %.0f 0%% 0.00B/s 0:00:00 (xfr#%.0f)\n", shown_bytes, shown_files
                    fflush()
                }
                # The verbose listing of tar, a line per member as it
                # comes: regular files only, their size in the third field,
                # after the numbers of the owner (a name can hold a space).
                /^-/ {
                    files++
                    bytes += $3
                    if (systime() != shown) {
                        shown = systime()
                        show()
                    }
                }
                END {
                    show()
                    printf "%.0f %.0f %.0f %.0f\n", files, bytes, shown_files, shown_bytes > out
                }
            '
        statuses=("${PIPESTATUS[@]}")
        line=$(grep '^KVS-ORDER chunk ' "$work/walk.err" | tail -n 1)
        reason=$(sed -n 's/^KVS-ORDER unsupported //p' "$work/walk.err" | head -n 1 | tr -d '\000-\037\177')
        ended=no
        if grep -qx 'KVS-ORDER end' "$work/walk.err"; then
            ended=yes
        fi
        grep -v '^KVS-ORDER ' "$work/walk.err" >&2 || true
        cat "$work/tar.err" >&2 || true
        import_ordered_copy_drop_unread "$work/walk.err" "$destination" || return 1
        # Whatever the attempt unpacked counts as shown: the next one
        # stays there until it copies more.
        if [ -s "$work/count" ]; then
            read -r _ _ shown_files shown_bytes < "$work/count" || true
        fi
        if [ "${statuses[0]}" -eq 0 ] && [ "${statuses[1]}" -eq 0 ] && [ "${statuses[2]}" -eq 0 ] &&
            { [ -n "$line" ] || [ "$ended" = yes ]; }; then
            if [ -n "$line" ]; then
                read -r done_files done_bytes _ _ < "$work/count" || true
                point=${line##* }
                if [[ ! "$point" =~ ^([0-9a-f]{2})+$ ]]; then
                    echo "  The ordered copy got an unreadable report from the old server; one rsync copies what is left." >&2
                    return 3
                fi
                sent=$((sent + 1))
            fi
            if [ "$ended" = yes ]; then
                printf '%s\n' "$point" > "$state"
                return 0
            fi
            attempt=1
            continue
        fi
        if [ "${statuses[0]}" -eq 3 ] && [ -n "$reason" ]; then
            echo "  The old server cannot give the order of its disk ($reason); one rsync copies the site in name order." >&2
            return 3
        fi
        if [ "${statuses[0]}" -eq 255 ]; then
            if ! delay=$(import_rsync_retry_delay 255 "$attempt" "$retries" "$pause"); then
                tries=""
                [ "$attempt" -le 1 ] || tries=" after $attempt attempts"
                echo "ERROR: the ordered copy lost its connection to the old server$tries; the same command resumes it after the last complete chunk" >&2
                return 255
            fi
            echo "  The ordered copy lost its connection to the old server; attempt $((attempt + 1)) of $((retries + 1)) in $delay s, after the last complete chunk." >&2
            sleep "$delay"
            attempt=$((attempt + 1))
            continue
        fi
        if [ "$sent" -eq 0 ]; then
            echo "  The ordered copy could not run on the old server (status ${statuses[0]}, unpacking status ${statuses[1]}; see the messages above); one rsync copies the site in name order." >&2
        else
            echo "  The ordered copy stopped after $(import_count_text "$done_files") files (status ${statuses[0]}, unpacking status ${statuses[1]}; see the messages above); one rsync copies what is left." >&2
        fi
        return 3
    done
)

# import_remote_files <site directory> <destination> <rsync yes|no> [patterns...]
# Mirror the site files. rsync when both sides have it (resumable through
# the partial directory, a repeat only transfers the changes), a tar
# stream otherwise. The transfer is counted first, a dry run, and shown
# against that count by import_rsync_progress. Counting and the final
# mirror use incremental recursion. Parallel workers take the chunks of a
# complete count, stored on disk in the order of the scan, one after the
# other, and only handle their listed files (IMPORT_TRANSFER_CHUNK files at
# most in a chunk, 20,000 by default). With one worker and disk order enabled, the files of an
# empty destination, or of one an interrupted ordered copy left, come
# chunk by chunk in the order of their blocks on the old server's disk
# (import_ordered_copy; IMPORT_TRANSFER_ORDER=name leaves the whole
# transfer to the rsync in name order), and the rsync pass then checks
# the whole site, moving no data for the files already here, copying the
# links and what changed, applying deletions. A lost connection to the old server
# starts the scan of a plan again from its beginning and the final mirror
# again from what arrived, after the pauses a chunk gets (see
# import_rsync_workers). The patterns are the exporter's
# exclude_N lines, anchored at the site directory (/tmp/*, /backup): what
# stays behind. rsync takes them as they are; the tar on the old server
# gets them under its ./ prefix, which anchors them too, quoted for the
# shell that splits its command line.
# Symbolic links that leave the site (a contents directory on another
# disk) come as their targets, since the container only mounts the site;
# links inside it stay links. Files that vanish during the transfer are
# what a live site does and not a failure; files rsync could not read or
# links pointing nowhere are.
# A complete scan (the count, the plan or the final rsync) is saved next
# to the source marker (import_count_save): when the count of a later
# pass runs out of time, the progress measures the entries checked
# against it, an estimate dated as such, instead of showing no whole.
# With IMPORT_DISKSTATS_INTERVAL seconds (0, the default, for none), the
# progress also shows how busy the disks of the old server are
# (import_disk_sampler).
import_remote_files() (
    local dir="$1"
    local destination="$2"
    local use_rsync="$3"
    local status=0
    local pattern excluded totals count_status files=0 bytes=0 site_files site_bytes site_entries=0
    local scope saved saved_files saved_bytes="" saved_date counted="" sampler="" owner disks="" interval="${IMPORT_DISKSTATS_INTERVAL:-0}"
    local count_flag="" skip_count=no
    local jobs="${IMPORT_TRANSFER_JOBS:-1}" chunk="${IMPORT_TRANSFER_CHUNK:-20000}" chunks
    local worker_rsh worker_auth=no plan="" work error_dir remote_plan="" masters="" rsync_host
    local lists_size started relay="${IMPORT_RSYNC_RELAY_FILES:-5000}" remote_free relayed
    local reserve="${IMPORT_TRANSFER_RESERVE_MB:-0}" free_mb left
    local retries="${IMPORT_TRANSFER_RETRIES:-8}" pause="${IMPORT_TRANSFER_RETRY_PAUSE:-15}" attempt delay tries done_bytes done_files
    local -a independent=(-o ControlMaster=auto -o ControlPersist=300 -o Compression=no)
    local order="${IMPORT_TRANSFER_ORDER:-name}" walker state point
    local remote_rsync=rsync detected_rsync
    local -a rsync_path=()
    local -a rsync_args=()
    local -a transfer_status=()
    local -a patterns=("${@:4}")
    local -a tar_excludes=()
    local -a tar_glob_excludes=()
    local -a du_excludes=()

    if [[ ! "$jobs" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]]; then
        echo "ERROR: IMPORT_TRANSFER_JOBS must be an integer from 1 to 32" >&2
        return 1
    fi
    if [[ ! "$chunk" =~ ^[1-9][0-9]{0,6}$ ]] || [ "$chunk" -gt 1000000 ]; then
        echo "ERROR: IMPORT_TRANSFER_CHUNK must be an integer from 1 to 1000000" >&2
        return 1
    fi
    if [ "$order" != disk ] && [ "$order" != name ]; then
        echo "ERROR: IMPORT_TRANSFER_ORDER must be disk or name" >&2
        return 1
    fi
    [[ "$relay" =~ ^[1-9][0-9]{0,6}$ ]] || relay=5000
    if [[ "$retries" =~ ^[0-9]{1,3}$ ]]; then retries=$((10#$retries)); else retries=8; fi
    if [[ "$pause" =~ ^[0-9]{1,3}$ ]]; then pause=$((10#$pause)); else pause=15; fi
    import_remote_path_check "$dir" || return 1
    if [ "$use_rsync" != yes ] && [ "${#patterns[@]}" -gt 0 ]; then
        import_remote_tar_exclusions_ok || return 1
    fi
    import_private_site_dir "$destination" || return 1
    for pattern in ${patterns[@]+"${patterns[@]}"}; do
        case "$pattern" in
            /*) ;;
            *)
                echo "ERROR: an exclusion pattern must start at the site directory, got '$pattern'" >&2
                return 1
                ;;
        esac
        # rsync takes these exclusions from kvs_rsync_options. du and tar
        # match a name as it is written (".c[1]" is no wildcard): only the
        # "/*" that leaves what a directory holds behind is one. GNU tar is
        # told so with --wildcards and --no-wildcards. Another tar (BusyBox)
        # stops on these options before it reads a file, and reads every
        # exclude as a wildcard pattern: it gets the names escaped instead.
        excluded=${pattern%/\*}
        if [ "$excluded" != "$pattern" ]; then
            du_excludes+=("--exclude=.$(import_glob_escape "$excluded")/*")
            tar_excludes+=(--wildcards "$(import_shquote "--exclude=.$(import_glob_escape "$excluded")/*")")
            tar_glob_excludes+=("$(import_shquote "--exclude=.$(import_glob_escape "$excluded")/*")")
        else
            du_excludes+=("--exclude=.$(import_glob_escape "$excluded")")
            tar_excludes+=(--no-wildcards "$(import_shquote "--exclude=.$excluded")")
            tar_glob_excludes+=("$(import_shquote "--exclude=.$(import_glob_escape "$excluded")")")
        fi
    done
    scope=$(import_count_scope "${patterns[@]}")
    if saved=$(import_count_load "$destination" "$scope"); then
        read -r site_entries saved_files saved_bytes saved_date <<< "$saved"
    fi
    if [ "$use_rsync" = yes ]; then
        # The chunk lists take about 55 bytes a file, 0.6 GB for ten million
        # files: on disk, not in the RAM of a tmpfs /tmp.
        work=$(mktemp -d "${TMPDIR:-/var/tmp}/kvs-import-transfer.XXXXXX" 2>/dev/null || mktemp -d) || return 1
        # Interrupted or not, the SSH masters of the workers end and the
        # chunk lists leave the old server.
        # Optional statistics may already have stopped or failed. Their exit
        # status must not replace rsync's result or skip transfer cleanup.
        trap '[ -z "$sampler" ] || { kill "$sampler" 2>/dev/null || true; wait "$sampler" 2>/dev/null || true; }; import_rsync_masters_close "$masters"; import_remote_plan_remove "$remote_plan"; rm -rf -- "$work"' EXIT
        error_dir=${IMPORT_TRANSFER_LOG_DIR:-$work}
        # The caller owns the private persistent directory when diagnostics
        # must survive a failure; file lists and progress logs stay temporary.
        [ -d "$error_dir" ] || return 1
        umask 077
        # The disks are read from the start, so that two readings are
        # there once the copy shows its progress. The trap stops the
        # sampler; were this shell killed outright, the sampler sees it is
        # gone (BASHPID read here: a background command expands its words
        # in the child).
        [[ "$interval" =~ ^[0-9]{1,3}$ ]] || interval=0
        if [ "$interval" -gt 0 ] && [ -n "${IMPORT_SSH_TARGET:-}" ]; then
            disks="$work/disks"
            owner=$BASHPID
            import_disk_sampler "$disks" "$interval" "$owner" 2>/dev/null &
            sampler=$!
        fi
        # The login shell and sudo can both have a shorter PATH than the
        # exporter. Only pass an absolute program name safe for that shell.
        if [ -f "${IMPORT_REMOTE_REPORT:-}" ]; then
            # import_kv strips control bytes for display; a program path must
            # round-trip literally, including tabs. The report is line-based.
            detected_rsync=$(sed -n '/^rsync_path=/{s/^rsync_path=//;p;q;}' "$IMPORT_REMOTE_REPORT")
            if [[ $detected_rsync == /* && $detected_rsync == */rsync &&
                $detected_rsync != *$'\r'* && $detected_rsync != *$'\n'* ]]; then
                remote_rsync=$(import_shquote "$detected_rsync")
            fi
        fi
        if [ "$IMPORT_REMOTE_SUDO" = yes ]; then
            rsync_path=(--rsync-path="sudo -n $remote_rsync")
        elif [ "$remote_rsync" != rsync ]; then
            rsync_path=(--rsync-path="$remote_rsync")
        fi
        # rsync reads host:path up to the first colon, so an IPv6 address
        # goes in brackets; ssh takes it without them.
        rsync_host=$IMPORT_SSH_TARGET
        case "$rsync_host" in
            *@*:*) rsync_host="${rsync_host%%@*}@[${rsync_host#*@}]" ;;
        esac
        # -H keeps a file linked under several names as one file: copied
        # once per name it would take more room than the site measured
        # and the free space checked. The plan leaves the other names of
        # a group to the final mirror, which links them without data.
        # The files arrive owned by 1000:1000, the owner the init gives
        # the whole site, and the files already here keep the modes the
        # init set: with -a alone, every pass gave each file back its
        # owner and mode on the old server and the init then changed them
        # again, two metadata writes per file and per pass, the last one
        # too. A new file takes its mode on the old server less the umask
        # of the rsync, so the copying rsyncs run under umask 0, as -a
        # gave it that mode whole; the 077 of this transfer would make it
        # private.
        # shellcheck source=/dev/null
        source "${BASH_SOURCE[0]%/*}/../../kvs-export.sh" --rsync-options-library || return 1
        kvs_rsync_options ${patterns[@]+"${patterns[@]}"}
        rsync_args+=(-s --no-perms --chown=1000:1000 --delete --no-human-readable)
        rsync_args+=(${rsync_path[@]+"${rsync_path[@]}"} -e "$(import_ssh_rsh)" "$rsync_host:$dir/" "$destination/")
        if [ "$jobs" -gt 1 ] && command -v setsid >/dev/null 2>&1; then
            plan=$work
        elif [ "$jobs" -gt 1 ]; then
            echo "  setsid is unavailable; using one transfer worker."
        fi
        # The count of a single stream that ran out of its time on the last
        # pass would run out again over the same disks: a later pass into
        # the filled directory measures against the last complete scan
        # from this source instead, and the frozen pass is spared that
        # time. IMPORT_SIZE_TIMEOUT=0 asks for the whole count anyway.
        count_flag=$(import_count_timeout_file "$destination") || count_flag=""
        if [ -z "$plan" ] && [ "${IMPORT_SIZE_TIMEOUT:-300}" != 0 ] && [ -n "$count_flag" ] && [ -f "$count_flag" ] &&
            find "$destination/" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep . >/dev/null &&
            [ -n "$saved" ]; then
            skip_count=yes
        elif [ -n "$plan" ]; then
            echo "  Planning all files for $jobs parallel workers, in chunks of at most $(import_count_text "$chunk") files (complete scan; no size-count timeout)..."
        elif [ "${IMPORT_SIZE_TIMEOUT:-300}" = 0 ]; then
            echo "  Counting what the transfer moves (a scan of the old server, without a time limit: IMPORT_SIZE_TIMEOUT=0)..."
        else
            echo "  Counting what the transfer moves (a scan of the old server, at most ${IMPORT_SIZE_TIMEOUT:-300} s)..."
        fi
        # The scan of a plan reads the whole site on the old server, long
        # enough on millions of files to lose the connection on the way;
        # running the import again would take a new dump first. It starts
        # again after a pause, with an empty plan: a scan that ended early
        # leaves pieces a shorter one would not overwrite.
        attempt=1
        totals=""
        count_status=124
        while [ "$skip_count" = no ]; do
            count_status=0
            totals=$(IMPORT_RSYNC_PLAN="$plan" IMPORT_RSYNC_COUNT_ERROR="$error_dir/count.err" import_rsync_totals "${rsync_args[@]}") || count_status=$?
            printf '%s\n' "$count_status" > "$error_dir/count.status"
            [ -n "$plan" ] || break
            case "$count_status" in
                0|24) break ;;
            esac
            cat "$error_dir/count.err" >&2
            if ! delay=$(import_rsync_retry_delay "$count_status" "$attempt" "$retries" "$pause"); then
                tries=""
                [ "$attempt" -le 1 ] || tries=" after $attempt attempts"
                echo "ERROR: parallel transfer planning failed (status $count_status)$tries; no partial plan or final mirror was started" >&2
                return "$count_status"
            fi
            echo "  The planning scan lost its connection to the old server (rsync status $count_status); attempt $((attempt + 1)) of $((retries + 1)) in $delay s." >&2
            rm -f -- "$plan"/*.piece "$plan/pieces"
            sleep "$delay"
            attempt=$((attempt + 1))
        done
        if [[ -n "$totals" && ( "$count_status" = 0 || "$count_status" = 24 ) ]]; then
            IFS=$'\t' read -r files bytes site_files site_bytes site_entries <<< "$totals"
            import_count_save "$destination" "$scope" "$site_entries" "$site_files" "$site_bytes"
            [ -z "$count_flag" ] || rm -f -- "$count_flag"
            if [ "$files" -eq 0 ] && [ "$bytes" -eq 0 ]; then
                echo "  To transfer:     nothing, the site's $(import_count_text "$site_files") files ($(import_bytes_text "$site_bytes")) are already here; rsync checks them"
            else
                echo "  To transfer:     $(import_count_text "$files") files, $(import_bytes_text "$bytes") of the site's $(import_count_text "$site_files") files, $(import_bytes_text "$site_bytes")"
                # The same command again after an interrupted transfer
                # checked the room of the database alone, the files of the
                # earlier pass being there: what is left to copy is only
                # known here, and has to fit with the database loaded next
                # before a byte is copied.
                [[ "$reserve" =~ ^[0-9]+$ ]] || reserve=0
                if ! import_free_space_mb_ok "$(((bytes + 1048575) / 1048576 + reserve))" "$destination"; then
                    free_mb=$(df -Pm -- "$destination" 2>/dev/null | awk 'NR == 2 { print $4 }')
                    left="the transfer still copies $(import_bytes_text "$bytes")"
                    [ "$reserve" -eq 0 ] || left="$left and the database and dump staging need about $(import_mb_text "$reserve")"
                    echo "ERROR: not enough free space under $destination: $left, with a tenth of margin, and $(import_mb_text "$free_mb") is free; free some room, then run the same command again" >&2
                    return 1
                fi
            fi
        else
            if [ "$count_status" -eq 124 ] && [ "$skip_count" = no ] && [ -n "$count_flag" ]; then
                : > "$count_flag" 2>/dev/null || true
            fi
            import_check_estimated_transfer_space "$destination" "$reserve" "$saved_bytes" "${du_excludes[@]}" || return 1
            # The site of an earlier pass from the same source is the best
            # whole there is, dated: never a guess when there is none.
            if [ -n "$saved" ]; then
                counted=$(date -d "@$saved_date" +%Y-%m-%d 2>/dev/null) || counted="@$saved_date"
                if [ "$skip_count" = yes ]; then
                    echo "  Not counted: the count of the last pass ran out of its time (IMPORT_SIZE_TIMEOUT=${IMPORT_SIZE_TIMEOUT:-300}, 0 counts anyway); the progress measures against the count of $counted, an estimate (the site then held $(import_count_text "$site_entries") entries, $(import_count_text "$saved_files") files, $(import_bytes_text "$saved_bytes"))"
                elif [ "$count_status" != 124 ]; then
                    echo "  No usable rsync count (status $count_status); progress uses the estimate from $counted."
                else
                    echo "  The count did not finish in time (IMPORT_SIZE_TIMEOUT=${IMPORT_SIZE_TIMEOUT:-300}, 0 for no limit): the progress measures against the count of $counted instead, an estimate (the site then held $(import_count_text "$site_entries") entries, $(import_count_text "$saved_files") files, $(import_bytes_text "$saved_bytes"))"
                fi
            elif [ "$count_status" -eq 124 ]; then
                echo "  The count did not finish in time (IMPORT_SIZE_TIMEOUT=${IMPORT_SIZE_TIMEOUT:-300}, 0 for no limit) and no earlier pass from this source finished one: the transfer shows its counts without a whole, and what is left stays unknown"
            fi
        fi
        if [ -n "$plan" ] && [ -s "$plan/pieces" ]; then
            if ! chunks=$(import_rsync_chunks "$plan" "$jobs" "$chunk"); then
                echo "ERROR: the chunk lists of the parallel transfer could not be written in $plan" >&2
                return 1
            fi
            # New SSH connections spread encryption across cores. A password
            # typed into the original master cannot be replayed unattended:
            # probe without prompts, then reuse that master when necessary.
            # Each worker keeps a master of its own, one TCP stream its
            # chunks share: it authenticates once, not once a chunk, and
            # the probe opens the master of the first worker.
            if [ "${IMPORT_SSH_COMMAND[0]}" != sshpass ]; then
                independent+=(-o BatchMode=yes)
            fi
            masters=$(mktemp -d "${IMPORT_SSH_SOCKET_DIR:-$work}/xfer.XXXXXX") || return 1
            if "${IMPORT_SSH_COMMAND[@]}" "${independent[@]}" -S "$masters/1" "${IMPORT_SSH_OPTS[@]}" "$IMPORT_SSH_TARGET" true < /dev/null 2>/dev/null; then
                worker_rsh=$(import_ssh_rsh "${independent[@]}")
                worker_auth=yes
                echo "  Transferring $(import_count_text "$chunks") chunks with up to $jobs workers on separate SSH connections."
            else
                import_rsync_masters_close "$masters"
                masters=""
                # OpenSSH normally allows ten sessions per master. Refuse
                # a larger shared pool instead of dropping planned shards.
                worker_rsh=$(import_ssh_rsh)
                if [ "$jobs" -gt 8 ]; then
                    echo "ERROR: separate SSH authentication is unavailable; set IMPORT_TRANSFER_JOBS to 8 or less, or provide a key or IMPORT_REMOTE_PASSWORD" >&2
                    return 1
                fi
                echo "  Transferring $(import_count_text "$chunks") chunks with up to $jobs workers sharing the authenticated SSH connection."
            fi
            # The directory is known before the upload starts, so that an
            # interruption during the upload still removes it.
            lists_size=$(du -cb -- "$plan"/*.list 2>/dev/null | awk 'END { print $1 + 0 }')
            if ! remote_free=$(import_remote_plan_room "$lists_size"); then
                if [ -n "$remote_free" ]; then
                    relayed="The temporary directory of the old server has $(import_bytes_text "$((remote_free * 1024))") free, too little for the chunk lists ($(import_bytes_text "$lists_size")) and the 1 GB its live site keeps"
                else
                    relayed="The free space of the temporary directory of the old server is unknown, so the chunk lists ($(import_bytes_text "$lists_size")) stay here"
                fi
            else
                echo "  Copying the chunk lists ($(import_bytes_text "$lists_size")) to the old server in one stream..."
                started=$SECONDS
                if remote_plan=$(import_remote_plan_dir) && import_remote_plan_upload "$plan" "$remote_plan"; then
                    echo "  Chunk lists copied to $remote_plan on the old server in $((SECONDS - started)) s; the workers read them there."
                else
                    import_remote_plan_remove "$remote_plan"
                    remote_plan=""
                    relayed="The chunk lists could not be copied to the old server"
                fi
            fi
            if [ -z "$remote_plan" ]; then
                # A relayed list delays its chunk by a time that grows with
                # the square of its length: about 0.15 s for 5,000 names,
                # 2.4 s for 20,000, 15 s for 50,000. Lists of 5,000 names
                # cost ten million files a few minutes of worker time in
                # all, where stopping would refuse the parallel transfer to
                # an old server that only lacks the room or the tools to
                # keep the lists.
                if [ "$chunk" -gt "$relay" ]; then
                    if ! chunks=$(import_rsync_rechunk "$plan" "$relay"); then
                        echo "ERROR: the chunk lists of the parallel transfer could not be cut in $plan" >&2
                        return 1
                    fi
                    chunk=$relay
                fi
                echo "  $relayed: rsync relays each list from here, at a cost that grows with the square of its length, so a chunk holds $(import_count_text "$chunk") files at most ($(import_count_text "$chunks") chunks)."
            fi
            echo "  Each rsync lists its chunk of up to $(import_count_text "$chunk") files on the old server before copying it; the first bytes follow the listing of the first chunks."
            IMPORT_RSYNC_CONTROL_DIR="$masters" IMPORT_RSYNC_REMOTE_PLAN="$remote_plan" IMPORT_RSYNC_SERIAL_AUTH="$worker_auth" \
                import_rsync_workers "$plan" "$jobs" "$worker_rsh" "${rsync_args[@]}" |
                IMPORT_PROGRESS_DISKS="$disks" import_rsync_progress "$bytes" "$files"
            transfer_status=("${PIPESTATUS[@]}")
            import_rsync_masters_close "$masters"
            masters=""
            import_remote_plan_remove "$remote_plan"
            remote_plan=""
            printf 'rsync=%s progress=%s\n' "${transfer_status[@]}" > "$error_dir/parallel.status"
            if [ "${transfer_status[1]}" -ne 0 ]; then
                echo "ERROR: parallel transfer progress failed (status ${transfer_status[1]})" >&2
                return "${transfer_status[1]}"
            fi
            status=${transfer_status[0]}
            case "$status" in
                0|24) ;;
                *) echo "ERROR: parallel file transfer failed (status $status)" >&2; return "$status" ;;
            esac
            echo "  Checking the whole site with one rsync, catching new changes and applying deletions..."
            # Workers never delete and never recurse into each other's lists.
            # This ordinary mirror restores directory metadata and links,
            # catches changes since planning, and removes stale files.
            bytes=0
            files=0
        fi
        walker="${IMPORT_ORDERED_COPY_WALKER:-$IMPORT_ORDERED_COPY_WALKER_DEFAULT}"
        state=$(import_ordered_copy_state "$destination")
        if [ "$jobs" -eq 1 ] && [ -z "$plan" ] && [ "$order" = disk ] && [ -r "$walker" ] &&
            { [ -z "$totals" ] || [ "$files" -gt 0 ]; } &&
            point=$(import_ordered_copy_point "$destination" "$state"); then
            if [ "$point" = start ]; then
                echo "  Copying the files in chunks of at most $(import_count_text "$chunk"), each read in the order of its blocks on the old server's disk; one rsync then checks the whole site."
            else
                echo "  Resuming the ordered copy after $(import_ordered_copy_path "$point"), where an earlier run stopped; one rsync then checks the whole site."
            fi
            rm -f -- "$work/order.progress"
            import_ordered_copy "$walker" "$dir" "$destination" "$state" "$chunk" "$point" "${patterns[@]}" |
                import_rsync_progress "$bytes" "$files" "" "$work/order.progress"
            transfer_status=("${PIPESTATUS[@]}")
            printf 'order=%s progress=%s\n' "${transfer_status[@]}" > "$error_dir/order.status"
            if [ "${transfer_status[1]}" -ne 0 ]; then
                echo "ERROR: ordered copy progress failed (status ${transfer_status[1]})" >&2
                return "${transfer_status[1]}"
            fi
            case "${transfer_status[0]}" in
                0)
                    echo "  Checking the whole site with one rsync: links, directories, changes made meanwhile and deletions..."
                    bytes=0
                    files=0
                    ;;
                3)
                    # The rsync copies what the chunks did not.
                    if [ -s "$work/order.progress" ] && read -r done_bytes done_files < "$work/order.progress" &&
                        [[ "$done_bytes" =~ ^[0-9]+$ ]] && [[ "$done_files" =~ ^[0-9]+$ ]]; then
                        bytes=$((bytes > done_bytes ? bytes - done_bytes : 0))
                        files=$((files > done_files ? files - done_files : 0))
                    fi
                    ;;
                *)
                    return "${transfer_status[0]}"
                    ;;
            esac
        fi
        # From here the rsync answers for every file, an interrupted run
        # included: a run after it repeats the rsync.
        [ -z "$state" ] || rm -f -- "$state"
        # With one worker this rsync is the whole transfer, and after the
        # workers it checks every file of the site, both long on a large
        # site. A lost connection starts it again after a pause: what
        # arrived stays, a file cut short too (the partial directory), and
        # the count goes on with what is left. Its checks are measured
        # against the entries of the site, which its own --stats count
        # once it went through all of them, for the next pass.
        attempt=1
        while :; do
            rm -f -- "$work/final.progress" "$work/final.stats"
            (umask 0 && exec rsync "${rsync_args[@]}" --info=progress2 --stats) 2> "$error_dir/final-rsync.err" |
                IMPORT_PROGRESS_ENTRIES="$site_entries" IMPORT_PROGRESS_COUNTED="$counted" IMPORT_PROGRESS_DISKS="$disks" \
                    IMPORT_PROGRESS_STATS="$work/final.stats" import_rsync_progress "$bytes" "$files" "" "$work/final.progress"
            transfer_status=("${PIPESTATUS[@]}")
            printf 'rsync=%s progress=%s\n' "${transfer_status[@]}" > "$error_dir/final.status"
            cat "$error_dir/final-rsync.err" >&2
            if [ "${transfer_status[1]}" -ne 0 ]; then
                echo "ERROR: final transfer progress failed (status ${transfer_status[1]})" >&2
                return "${transfer_status[1]}"
            fi
            status=${transfer_status[0]}
            delay=$(import_rsync_retry_delay "$status" "$attempt" "$retries" "$pause") || break
            echo "  The final rsync lost its connection to the old server (rsync status $status); attempt $((attempt + 1)) of $((retries + 1)) in $delay s, from what already arrived." >&2
            if [ -s "$work/final.progress" ] && read -r done_bytes done_files < "$work/final.progress" &&
                [[ "$done_bytes" =~ ^[0-9]+$ ]] && [[ "$done_files" =~ ^[0-9]+$ ]]; then
                bytes=$((bytes > done_bytes ? bytes - done_bytes : 0))
                files=$((files > done_files ? files - done_files : 0))
            fi
            sleep "$delay"
            attempt=$((attempt + 1))
        done
        tries=""
        [ "$attempt" -le 1 ] || tries=" after $attempt attempts"
        case "$status" in
            0|24)
                if [ -s "$work/final.stats" ] && totals=$(import_rsync_stats_totals < "$work/final.stats") && [ -n "$totals" ]; then
                    IFS=$'\t' read -r _ _ site_files site_bytes site_entries <<< "$totals"
                    import_count_save "$destination" "$scope" "$site_entries" "$site_files" "$site_bytes"
                fi
                # rsync never deletes its partial directories: the part of a
                # file cut in an earlier run and gone from the old server
                # since would stay in the site.
                find "$destination/" -type d -name .rsync-partial -prune -exec rm -rf -- {} + ||
                    echo "  WARNING: parts of files an interrupted transfer left could not be removed (.rsync-partial directories in $destination)." >&2
                ;;
        esac
        case "$status" in
            24)
                echo "  Some files vanished on the old server during the transfer, as a live site does; the next pass carries what is left." >&2
                status=0
                ;;
            23)
                echo "ERROR: rsync completed only part of the transfer (status 23); see the errors above, fix the reported cause and run the same command again" >&2
                ;;
            0) ;;
            *) echo "ERROR: final rsync synchronization failed (status $status)$tries; see the errors above" >&2 ;;
        esac
        return "$status"
    fi
    import_check_estimated_transfer_space "$destination" "$reserve" "$saved_bytes" "${du_excludes[@]}" || return 1
    # The login shell gets only "sh -s". The remote sh interprets status 1
    # while it still knows which tar produced the stream.
    local -a pipe_status=()
    local remote_tar remote_glob_tar messages
    remote_tar="\$site_tar -C $(import_shquote "$dir")"
    remote_glob_tar=$remote_tar
    for pattern in ${tar_excludes[@]+"${tar_excludes[@]}"}; do
        remote_tar+=" $pattern"
    done
    for pattern in ${tar_glob_excludes[@]+"${tar_glob_excludes[@]}"}; do
        remote_glob_tar+=" $pattern"
    done
    remote_tar="$(import_remote_tar_selection)
    case \"\$version\" in
        *'GNU tar'*)
            LC_ALL=C; export LC_ALL
            $remote_tar -chf - .
            status=\$?
            [ \"\$status\" != 1 ] || exit 42 ;;
        *)
            $remote_glob_tar -chf - .
            status=\$?
            case \"\$version:\$status\" in
                *BusyBox*:1|*busybox*:1)
                    echo 'BusyBox tar also returns 1 for files removed while it read them; run the command again, or install rsync on the old server.' >&2 ;;
            esac ;;
    esac
    # Only the GNU warning can use the reserved status on this channel.
    [ \"\$status\" != 42 ] || exit 2
    exit \"\$status\""
    messages=$(mktemp) || return 1
    trap 'rm -f -- "$messages"' EXIT
    # The messages of the old server show as they come and stay for the check
    # of the files its tar completed with zeros.
    {
        import_ssh "${IMPORT_REMOTE_PREFIX[@]}" sh -s <<< "$remote_tar" 2>&1 >&3 3>&- | tee -- "$messages" >&2 3>&-
        exit "${PIPESTATUS[0]}"
    } 3>&1 | tar -xf - --no-same-owner --anchored --no-recursion --exclude=. -C "$destination"
    pipe_status=("${PIPESTATUS[@]}")
    if [ "${pipe_status[0]}" -eq 42 ]; then
        if ! import_remote_tar_reread "$messages" "$dir"; then
            echo "ERROR: $IMPORT_SSH_TARGET cannot read to their end files its tar completed with zeros (see the messages above); fix them on the old server and run the same command again" >&2
            return 1
        fi
        echo "  Some files changed or vanished on the old server during the transfer, as a live site does; the next pass carries what is left." >&2
    elif [ "${pipe_status[0]}" -ne 0 ]; then
        echo "ERROR: the tar stream from $IMPORT_SSH_TARGET ended with status ${pipe_status[0]} (see the messages above): files unreadable by $IMPORT_SSH_TARGET, or the connection broke; fix them on the old server and run the same command again" >&2
        return 1
    fi
    if [ "${pipe_status[1]}" -ne 0 ]; then
        echo "ERROR: the tar stream from $IMPORT_SSH_TARGET could not be unpacked into $destination (see the messages above)" >&2
        return "${pipe_status[1]}"
    fi
)

# import_watch_file_size <file> <pid> <label>
# Print the growing size of a file every few seconds while a process
# runs, on one line, so a long transfer shows it is alive. The cursor goes
# back to the start of that line after each redraw: a message the process
# prints meanwhile (the old server's "Dumping ...") covers the size and
# keeps its own line instead of following it ("Received 0 MBDumping ...").
import_watch_file_size() {
    local file="$1"
    local pid="$2"
    local label="$3"
    local size

    while kill -0 "$pid" 2>/dev/null; do
        size=$(du -m -- "$file" 2>/dev/null | awk '{print $1}')
        printf '\033[K  %s %s MB\r' "$label" "${size:-0}"
        sleep 3
    done
    printf '\033[K'
}

# The kernel after the last pass of a large site. An inode in the inode
# cache is attached to the writeback of the memory cgroup that dirties it
# first (a file it creates or writes, a mode or an owner it changes, a
# directory whose access time a walk refreshes). When that cgroup is
# removed, as a one-shot container's is when it ends, kernel workers of
# the inode_switch_wbs workqueue move each of its inodes still in the
# cache to a cgroup that lives on, before the removed one can be freed.
# Right after the last pass of a site of millions of files, that move
# once held a server's CPUs in the kernel, with the memory reclaim
# spinning on the locks of the writeback lists: MariaDB and SSH barely
# ran, and a clean reboot ended it. Before 7.2.9, each batch of the move
# scanned again the inodes still waiting, so its time grew with the
# square of their number; setup.sh warns on such a kernel
# (preflight_kernel_writeback_status). The functions below read what the
# kernel shows of it, nothing more, under IMPORT_PROC_ROOT (/proc) and
# IMPORT_CGROUP_ROOT (/sys/fs/cgroup).

# import_writeback_dying: how many removed cgroups the kernel has not freed
# yet, from cgroup.stat at the root of cgroup v2: those whose memory
# controller is still there when the kernel counts them per controller
# (nr_dying_subsys_memory), all of them otherwise (nr_dying_descendants).
# A removed cgroup waits there while memory is charged to it or inodes are
# attached to its writeback. Nothing, and status 1, without cgroup v2.
import_writeback_dying() {
    awk '
        $1 == "nr_dying_subsys_memory" && $2 ~ /^[0-9]+$/ { memory = $2 }
        $1 == "nr_dying_descendants" && $2 ~ /^[0-9]+$/ { all = $2 }
        END { if (memory != "") print memory; else if (all != "") print all; else exit 1 }
    ' "${IMPORT_CGROUP_ROOT:-/sys/fs/cgroup}/cgroup.stat" 2>/dev/null
}

# import_writeback_switching: how many kernel workers run a work item of
# the inode_switch_wbs workqueue at this moment. /proc/<pid>/comm of a
# kworker ends in +<workqueue> while it runs a work item of that queue,
# and in -<workqueue> once it is done with it. The paths reach cat in
# batches: tens of thousands of processes exceed what one exec takes
# (ARG_MAX), and that cat would fail and leave a count of 0.
import_writeback_switching() {
    printf '%s\0' "${IMPORT_PROC_ROOT:-/proc}"/[0-9]*/comm |
        xargs -0 -r cat 2>/dev/null |
        awk '/^kworker\/.*[+]inode_switch_wbs$/ { n++ } END { print n + 0 }'
}

# import_cpu_ticks: "<kernel> <all>", the clock ticks of all the CPUs
# since boot spent in the kernel (system, irq and softirq) and in all, from
# the first line of /proc/stat; the time of guests is part of user time
# there already. Nothing, and status 1, when it cannot be read.
import_cpu_ticks() {
    awk '
        $1 == "cpu" && NF >= 9 { printf "%.0f %.0f\n", $4 + $7 + $8, $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9; found = 1; exit }
        END { exit !found }
    ' "${IMPORT_PROC_ROOT:-/proc}/stat" 2>/dev/null
}

# import_writeback_check <removed cgroups before> [seconds] [docker directory]
# Looks at the kernel once a second for <seconds> (5): whether a worker
# moves inodes between cgroups, how much of the CPU time went to the
# kernel, and how many removed cgroups wait to be freed, against <removed
# cgroups before> (import_writeback_dying when the KVS init started, the
# step that walks every file in a container removed when it ends; empty
# when unknown). Prints one line and returns 0 when the kernel is quiet.
# When a worker moved inodes in at least half of the looks, or the kernel
# took at least half of the CPU time, prints what it saw and what to do,
# with the commands to run from the docker directory of the installation
# (the current directory by default), and returns 1. One look in two, not
# one, since a cgroup of a few thousand inodes is moved in a moment; what
# holds a server is a move that lasts.
import_writeback_check() {
    local before="$1" seconds="${2:-5}" directory
    local looks=0 busy=0 kernel="" load="" cpus="" dying="" waiting="" seen
    local start_kernel="" start_all="" end_kernel="" end_all=""

    directory=$(printf '%q' "${3:-$PWD}")
    [[ "$seconds" =~ ^[1-9][0-9]*$ ]] || seconds=5
    read -r start_kernel start_all < <(import_cpu_ticks) || true
    while [ "$looks" -lt "$seconds" ]; do
        sleep 1
        looks=$((looks + 1))
        [ "$(import_writeback_switching)" -eq 0 ] || busy=$((busy + 1))
    done
    read -r end_kernel end_all < <(import_cpu_ticks) || true
    if [[ "$start_kernel $start_all $end_kernel $end_all" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] &&
        [ "$end_all" -gt "$start_all" ]; then
        kernel=$(((end_kernel - start_kernel) * 100 / (end_all - start_all)))
    fi
    load=$(cut -d ' ' -f 1 "${IMPORT_PROC_ROOT:-/proc}/loadavg" 2>/dev/null) || load=""
    cpus=$(nproc 2>/dev/null) || cpus=""
    dying=$(import_writeback_dying) || dying=""
    if [ -n "$dying" ]; then
        waiting="$dying removed cgroups wait to be freed"
        [[ ! "$before" =~ ^[0-9]+$ ]] || waiting="$waiting ($before when the KVS init started)"
    fi

    seen="inodes moving between cgroups (inode_switch_wbs) in $busy of $looks looks"
    seen="$seen${kernel:+, $kernel% of the CPU time in the kernel}"
    if [ $((busy * 2)) -lt "$looks" ] && { [ -z "$kernel" ] || [ "$kernel" -lt 50 ]; }; then
        echo "  Kernel after the import: $seen${waiting:+, $waiting}."
        return 0
    fi
    seen="$seen${load:+, load $load${cpus:+ on $cpus CPUs}}${waiting:+, $waiting}"
    cat << EOF
WARNING: the kernel is still busy after the import: $seen.
  The kernel moves the cached inodes of a removed cgroup (a container that
  ended, a closed session) to a cgroup that lives on. After a pass over
  millions of files this can hold the CPUs for a long time, and MariaDB,
  PHP-FPM and SSH get little of them. Start nothing heavy meanwhile (no
  other pass, no reindex) and watch it:
    cd $directory && ./reconfigure.sh --writeback-status
  Never write 2 or 3 to /proc/sys/vm/drop_caches meanwhile: freeing
  inodes waits on the locks of the move. 1 frees the page cache only,
  which eases the CPUs without ending the move; the reboot below ends it.
  If the server stays saturated, stop the stack and reboot, in this order:
    cd $directory
    docker compose stop cron manticore nginx php-fpm
    docker compose stop -t 600 mariadb
    systemctl reboot
  Once the server is back, start the containers stopped by hand, which
  their restart policy (unless-stopped) leaves stopped at boot:
    cd $directory && docker compose start
  README.md, "After the last pass of a large site", has the details.
EOF
    return 1
}
