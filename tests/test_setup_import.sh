#!/bin/bash
# Import of an existing KVS site: the shared functions of docker/lib/import.sh
# on fixtures, and the wiring of the Docker setup and init scripts.
# shellcheck disable=SC2016  # Fixture content and grep patterns hold literal dollar signs.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(mktemp -d -t kvs-import-test.XXXXXX)
TESTS_RUN=0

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

# shellcheck source=/dev/null
source "$REPO_ROOT/docker/lib/import.sh"

make_site() {
    local dir="$1"
    local project_path="$2"
    local prefix="${3:-ktvs_}"

    mkdir -p "$dir/admin/include" "$dir/contents/videos"
    cat > "$dir/admin/include/setup.php" <<EOF
<?php
\$config['project_path']="$project_path";
\$config['project_url']="https://old.example.com";
\$config['ffmpeg_path']="/opt/ffmpeg/bin/ffmpeg";
\$config['tables_prefix']="$prefix";
EOF
    echo "<?php define('DB_HOST','localhost');" > "$dir/admin/include/setup_db.php"
    printf '<?php\n/* Developed by Kernel Team. */\n$config['"'"'project_version'"'"'] = "7.0.2";\n' > "$dir/admin/include/version.php"
    echo "video" > "$dir/contents/videos/1.mp4"
}

make_dump() {
    local file="$1"
    local with_initial="$2"
    {
        echo "-- MariaDB dump"
        echo "CREATE DATABASE /*!32312 IF NOT EXISTS*/ \`oldsite\`;"
        echo "USE \`oldsite\`;"
        echo "CREATE TABLE \`ktvs_options\` (\`variable\` varchar(255) NOT NULL, \`value\` text NOT NULL, PRIMARY KEY (\`variable\`));"
        if [ "$with_initial" = yes ]; then
            echo "INSERT INTO \`ktvs_options\` VALUES ('CRON_TIME','1'),('INITIAL_VERSION','5.5.1'),('UPDATE_VERSION','7.0.2');"
        else
            echo "INSERT INTO \`ktvs_options\` VALUES ('CRON_TIME','1'),('UPDATE_VERSION','7.0.2');"
        fi
        echo "CREATE TABLE \`ktvs_admin_servers\` (\`server_id\` int, \`path\` varchar(255), \`urls\` text);"
        echo "INSERT INTO \`ktvs_admin_servers\` VALUES (1,'/home/old/www/contents/videos','https://old.example.com/contents/videos');"
        echo "CREATE TABLE \`other_table\` (\`id\` int);"
    } > "$file"
}

test_php_config_values_are_read_as_kvs_writes_them() {
    local site="$TMP_ROOT/site-read"
    make_site "$site" /home/old/www

    [ "$(import_read_php_config_value "$site/admin/include/setup.php" project_path)" = "/home/old/www" ] ||
        fail "project_path must be read from setup.php"
    [ "$(import_read_php_config_value "$site/admin/include/setup.php" tables_prefix)" = "ktvs_" ] ||
        fail "tables_prefix must be read from setup.php"
    [ "$(import_read_kvs_version "$site")" = "7.0.2" ] ||
        fail "the version must be read from version.php with spaces around the equal sign"
    pass "PHP config values are read as KVS writes them"
}

# An owner who changed setup.php by hand: the former values stay above in a
# block comment or are set again below, and a test host has its own. The first
# line was taken, and the paths of the storage servers were then rewritten
# from a directory the site no longer uses.
test_php_config_values_are_the_ones_php_ends_up_with() {
    local site="$TMP_ROOT/site-edited" report

    make_site "$site" /unused
    printf '%s\n' '<?php' '/* former server' '$config['"'"'project_path'"'"']="/old/commented";' \
        '$config['"'"'project_url'"'"']="https://commented.example.net";' '*/' \
        '$config["project_path"]="/old/replaced"; $config["project_path"]="/srv/site"; // moved' \
        '$config["project_url"] = "https://www.example.com";' \
        'if ($_SERVER["HTTP_HOST"]=="dev.example.net") {' \
        '    $config["project_url"]="https://dev.example.net";' '}' \
        '$config["tables_prefix"]="ktvs_";' '$config["tables_prefix_multi"]="ktvs_"; // pr\351fixe' |
        LC_ALL=C sed 's/\\351/\xe9/' > "$site/admin/include/setup.php"
    [ "$(import_read_php_config_value "$site/admin/include/setup.php" project_path)" = /srv/site ] ||
        fail "project_path must be the last one PHP sets, not a commented or replaced one"
    [ "$(import_read_php_config_value "$site/admin/include/setup.php" project_url)" = https://www.example.com ] ||
        fail "project_url must not be the one of a comment or of a test host"
    report=$(import_validate_site "$site") || fail "the edited site must be accepted"
    [ "$(cut -f 2 <<< "$report")" = /srv/site ] || fail "the import must rewrite the paths of /srv/site"

    # One that PHP computes is unknown, never cut at its first string.
    printf '%s\n' '$config["project_path"]="/srv/".basename(__DIR__);' >> "$site/admin/include/setup.php"
    [ -z "$(import_read_php_config_value "$site/admin/include/setup.php" project_path)" ] ||
        fail "a computed project_path must not be cut at its first string"
    import_validate_site "$site" > /dev/null 2>&1 && fail "a computed project_path must be refused"

    # The exporter runs alone on the old server and carries its own copy.
    diff <(sed -n '/^import_php_config_value() {/,/^}/p' "$REPO_ROOT/docker/lib/import.sh" | sed -n '/ awk -v key=/,/^    .$/p') \
        <(sed -n '/^kvs_config_value() {/,/^}/p' "$REPO_ROOT/kvs-export.sh" | sed -n "/ awk -v key=/,/^    ' /p" | sed "\$s/ .*file.*//;\$s/.*/    '/") > /dev/null ||
        fail "the exporter and the import must read setup.php the same way"
    pass "PHP config values are the ones PHP ends up with"
}

test_site_validation_accepts_a_kvs_site_and_refuses_the_rest() {
    local site="$TMP_ROOT/site-valid"
    local output
    make_site "$site" /home/old/www

    output=$(import_validate_site "$site") || fail "a KVS site must validate"
    [ "$output" = $'7.0.2\t/home/old/www\tktvs_\tunknown' ] || fail "validation must print the version, the project path, the prefix and the encoding (unknown without functions_base.php): got '$output'"
    printf '<?php\nfunction sql() {}\n' > "$site/admin/include/functions_base.php"
    [ "$(import_validate_site "$site")" = $'7.0.2\t/home/old/www\tktvs_\tno' ] || fail "a plain functions_base.php means no encoding"
    printf "<?php //004fb\nif(!extension_loaded('ionCube Loader')){die();}\n" > "$site/admin/include/functions_base.php"
    [ "$(import_validate_site "$site")" = $'7.0.2\t/home/old/www\tktvs_\tyes' ] || fail "the ionCube header means an encoded site"
    printf '<?php\n/* long preamble */\nif (!extension_loaded("x")) { _il_exec(); }\n' > "$site/admin/include/functions_base.php"
    [ "$(import_validate_site "$site")" = $'7.0.2\t/home/old/www\tktvs_\tyes' ] || fail "the loader call means an encoded site"
    rm -f "$site/admin/include/functions_base.php"

    output=$(import_validate_site "$TMP_ROOT/missing" 2>&1) && fail "a missing directory must be refused"
    grep -q "not a directory" <<< "$output" || fail "a missing directory must be named: $output"

    mkdir -p "$TMP_ROOT/empty"
    output=$(import_validate_site "$TMP_ROOT/empty" 2>&1) && fail "a directory without setup.php must be refused"
    grep -q "setup.php is missing" <<< "$output" || fail "the missing setup.php must be named: $output"

    make_site "$TMP_ROOT/site-prefix" /home/old/www "site_"
    output=$(import_validate_site "$TMP_ROOT/site-prefix") || fail "a site with another table prefix must validate"
    [ "$output" = $'7.0.2\t/home/old/www\tsite_\tunknown' ] || fail "the site's own prefix must be returned: got '$output'"
    printf '%s\n' "\$config ['tables_prefix']='other_' . 'part';" >> "$TMP_ROOT/site-prefix/admin/include/setup.php"
    if import_validate_site "$TMP_ROOT/site-prefix" > "$TMP_ROOT/invalid" 2>&1; then fail "computed prefix accepted"; fi
    grep -Fq "$TMP_ROOT/site-prefix/admin/include/setup.php" "$TMP_ROOT/invalid" || fail "missing import path"
    make_site "$TMP_ROOT/site-badprefix" /home/old/www "kt vs;"
    output=$(import_validate_site "$TMP_ROOT/site-badprefix" 2>&1) && fail "a prefix that is not an identifier must be refused"
    grep -Fq "$TMP_ROOT/site-badprefix/admin/include/setup.php" <<< "$output" || fail "the bad prefix must name its file: $output"
    make_site "$TMP_ROOT/site-clone" /home/old/www "kvs2_"
    echo "\$config['tables_prefix_multi']=\"ktvs_\";" >> "$TMP_ROOT/site-clone/admin/include/setup.php"
    output=$(import_validate_site "$TMP_ROOT/site-clone" 2>&1) && fail "a clone sharing another site's database must be refused"
    grep -q "clone sharing the database" <<< "$output" || fail "the clone must be explained: $output"
    make_site "$TMP_ROOT/site-same" /home/old/www "kvs2_"
    echo "\$config['tables_prefix_multi']=\"kvs2_\";" >> "$TMP_ROOT/site-same/admin/include/setup.php"
    output=$(import_validate_site "$TMP_ROOT/site-same") || fail "equal prefixes are the ordinary site"
    [ "$output" = $'7.0.2\t/home/old/www\tkvs2_\tunknown' ] || fail "the ordinary site keeps its prefix: got '$output'"

    make_site "$TMP_ROOT/site-nodb" /home/old/www
    rm "$TMP_ROOT/site-nodb/admin/include/setup_db.php"
    output=$(import_validate_site "$TMP_ROOT/site-nodb" 2>&1) && fail "a site without setup_db.php must be refused"

    make_site "$TMP_ROOT/site-noversion" /home/old/www
    rm "$TMP_ROOT/site-noversion/admin/include/version.php"
    output=$(import_validate_site "$TMP_ROOT/site-noversion" 2>&1) && fail "a site without version.php must be refused"

    pass "site validation accepts a KVS site and refuses the rest"
}

test_archive_version_is_read_from_the_zip() {
    local stage="$TMP_ROOT/archive-stage"
    make_site "$stage" /var/www/kvs
    (cd "$stage" && zip -q -r "$TMP_ROOT/KVS_7.0.2_[example.com].zip" admin)

    [ "$(import_archive_version "$TMP_ROOT/KVS_7.0.2_[example.com].zip")" = "7.0.2" ] ||
        fail "the archive version must come from its version.php"
    [ -z "$(import_archive_version "$TMP_ROOT/missing.zip")" ] ||
        fail "a missing archive must yield an empty version"
    pass "archive version is read from the zip"
}

test_dump_inspection_counts_tables_and_finds_the_markers() {
    local dump="$TMP_ROOT/dump-with.sql"
    make_dump "$dump" yes

    [ "$(import_inspect_dump "$dump" ktvs_)" = $'2\t5.5.1\t2\tno\toldsite' ] ||
        fail "inspection must count the ktvs_ tables, the INITIAL_VERSION and the database statements: got '$(import_inspect_dump "$dump" ktvs_)'"

    make_dump "$TMP_ROOT/dump-without.sql" no
    [ "$(import_inspect_dump "$TMP_ROOT/dump-without.sql" ktvs_)" = $'2\t\t2\tno\toldsite' ] ||
        fail "a dump without INITIAL_VERSION must report it empty"

    zstd -q -f "$dump" -o "$TMP_ROOT/dump.sql.zst"
    gzip -c "$dump" > "$TMP_ROOT/dump.sql.gz"
    [ "$(import_inspect_dump "$TMP_ROOT/dump.sql.zst" ktvs_)" = $'2\t5.5.1\t2\tno\toldsite' ] || fail "a zstd dump must be read"
    [ "$(import_inspect_dump "$TMP_ROOT/dump.sql.gz" ktvs_)" = $'2\t5.5.1\t2\tno\toldsite' ] || fail "a gzip dump must be read"

    [ "$(import_inspect_dump "$dump" site_)" = $'0\t5.5.1\t2\tno\toldsite' ] || fail "tables of another prefix must not count"

    { cat "$dump"; echo; echo "-- Dump completed on 2026-09-23 10:00:00"; echo; } > "$TMP_ROOT/dump-complete.sql"
    [ "$(import_inspect_dump "$TMP_ROOT/dump-complete.sql" ktvs_)" = $'2\t5.5.1\t2\tyes\toldsite' ] ||
        fail "a dump that ends with the completion line must report it: got '$(import_inspect_dump "$TMP_ROOT/dump-complete.sql" ktvs_)'"
    { cat "$TMP_ROOT/dump-complete.sql"; echo "INSERT INTO \`ktvs_options\` VALUES ('LATE','1');"; } > "$TMP_ROOT/dump-truncated.sql"
    [ "$(import_inspect_dump "$TMP_ROOT/dump-truncated.sql" ktvs_)" = $'2\t5.5.1\t2\tno\toldsite' ] ||
        fail "statements after the completion line mean the dump did not end there"
    import_inspect_dump "$TMP_ROOT/missing.sql" ktvs_ 2>/dev/null && fail "a missing dump must be refused"
    pass "dump inspection counts tables and finds the markers"
}

test_a_dump_of_several_databases_is_refused() {
    local dump="$TMP_ROOT/dump-two-databases.sql"
    local inspection

    make_dump "$dump" yes
    {
        echo "CREATE DATABASE /*!32312 IF NOT EXISTS*/ \`second\` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;"
        echo "USE \`second\`;"
        echo "CREATE TABLE \`ktvs_options\` (\`variable\` varchar(255) NOT NULL, \`value\` text NOT NULL, PRIMARY KEY (\`variable\`));"
        echo "CREATE DATABASE IF NOT EXISTS third;"
        echo "USE third;"
    } >> "$dump"
    inspection=$(import_inspect_dump "$dump" ktvs_) || fail "the dump must be inspected"
    [ "$(import_field "$inspection" 5)" = "oldsite,second,third" ] ||
        fail "every database of the dump must be named once: got '$(import_field "$inspection" 5)'"
    # Loaded into one database, the second site would overwrite the first.
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/two.sql" token 2> "$TMP_ROOT/two.err" &&
        fail "a dump of several databases must be refused"
    grep -q "several databases (oldsite, second, third)" "$TMP_ROOT/two.err" ||
        fail "the refusal must name the databases: $(cat "$TMP_ROOT/two.err")"
    [ ! -e "$TMP_ROOT/two.sql" ] || fail "nothing must be prepared from a refused dump"
    pass "a dump of several databases is refused"
}

test_an_old_rsync_on_the_old_server_runs_one_stream() {
    local out err

    # rsync 3.0.6 (CentOS 6) answers the workers' --ignore-missing-args with
    # "on remote machine: --ignore-missing-args: unknown option".
    out=$(import_remote_transfer_jobs 4 3.0.6 2> "$TMP_ROOT/jobs.err") || fail "the gate must succeed"
    [ "$out" = 1 ] || fail "rsync 3.0.6 must bring the transfer to one stream, got $out"
    grep -q "no --ignore-missing-args" "$TMP_ROOT/jobs.err" || fail "the reason must be given: $(cat "$TMP_ROOT/jobs.err")"
    out=$(import_remote_transfer_jobs 4 3.1.2 2> "$TMP_ROOT/jobs.err") || fail "the gate must succeed"
    [ "$out" = 4 ] && [ ! -s "$TMP_ROOT/jobs.err" ] || fail "rsync 3.1.2 keeps the workers silently, got $out: $(cat "$TMP_ROOT/jobs.err")"
    out=$(import_remote_transfer_jobs 4 3.4.1 2>&1) && [ "$out" = 4 ] || fail "rsync 3.4.1 keeps the workers, got $out"
    out=$(import_remote_transfer_jobs 1 3.0.6 2>&1) && [ "$out" = 1 ] || fail "one stream stays one stream silently, got $out"
    out=$(import_remote_transfer_jobs 4 "" 2>&1) && [ "$out" = 4 ] || fail "an unknown version changes nothing, got $out"
    err=$(import_remote_transfer_jobs 4 3.0.6 2>&1 > /dev/null)
    [ -n "$err" ] || fail "the reason goes to stderr"
    pass "an old rsync on the old server runs one stream"
}

test_prepared_dump_loads_into_the_container_database() {
    local dump="$TMP_ROOT/dump-prepare.sql"
    local output="$TMP_ROOT/prepared.sql.zst"
    local result content
    make_dump "$dump" no

    result=$(import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$output" token-123) ||
        fail "a dump with ktvs_ tables must be prepared"
    [ "$result" = $'2\t\t2' ] || fail "preparation must report the inspection: got '$result'"
    [ "$(import_field $'a\t\tc' 2)" = "" ] && [ "$(import_field $'a\t\tc' 3)" = "c" ] || fail "import_field must keep empty fields"
    content=$(zstd -dc "$output")
    [ "$(head -n 1 <<< "$content")" = '/*M!999999\- enable the sandbox mode */' ] ||
        fail "the prepared dump must open the mariadb client sandbox on its first line, so a dump cannot run client commands: got '$(head -n 1 <<< "$content")'"
    grep -q "^CREATE DATABASE" <<< "$content" && fail "CREATE DATABASE must be dropped"
    grep -q "^USE " <<< "$content" && fail "USE must be dropped"
    grep -q "^CREATE TABLE \`ktvs_options\`" <<< "$content" || fail "the tables must be kept"
    grep -Fxq "SET autocommit=1;" <<< "$content" || fail "post-import changes must commit even when the source leaves autocommit off"
    grep -Fq "('INITIAL_VERSION', '7.0.2')" <<< "$content" || fail "a missing INITIAL_VERSION must be recorded with the site version"
    grep -Fq "UPDATE \`ktvs_admin_servers\` SET path = CONCAT('/var/www/kvs', SUBSTRING(path, CHAR_LENGTH('/home/old/www') + 1)) WHERE path = '/home/old/www' OR path LIKE '/home/old/www/%';" <<< "$content" ||
        fail "the storage server paths must move to the container path"
    grep -Fq "UPDATE \`ktvs_admin_conversion_servers\` SET path" <<< "$content" || fail "the conversion server paths must move too"
    [ "$(tail -n 1 <<< "$content")" = "INSERT INTO \`ktvs_options\` (variable, value) VALUES ('KVS_INSTALL_IMPORT', 'token-123') ON DUPLICATE KEY UPDATE value = VALUES(value);" ] ||
        fail "the completion marker must be the last statement: got '$(tail -n 1 <<< "$content")'"

    make_dump "$TMP_ROOT/dump-same.sql" yes
    import_prepare_dump "$TMP_ROOT/dump-same.sql" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/same.sql" token-456 >/dev/null ||
        fail "a dump for the same path must be prepared"
    grep -q "INITIAL_VERSION', '7.0.2'" "$TMP_ROOT/same.sql" && fail "a present INITIAL_VERSION must not be rewritten"
    grep -q "^UPDATE " "$TMP_ROOT/same.sql" && fail "no path rewrite when the project path is already the container path"
    grep -Fq "'KVS_INSTALL_IMPORT', 'token-456'" "$TMP_ROOT/same.sql" || fail "the marker must be present in a plain output too"

    echo "-- nothing here" > "$TMP_ROOT/dump-empty.sql"
    import_prepare_dump "$TMP_ROOT/dump-empty.sql" ktvs_ 7.0.2 /a /b "$TMP_ROOT/empty.sql" t 2>/dev/null &&
        fail "a dump without ktvs_ tables must be refused"
    { cat "$dump"; echo "SET @@SESSION.SQL_LOG_BIN= 0;"; echo "SET @@GLOBAL.GTID_PURGED=/*!80000 '+'*/ '3E11FA47-71CA-11E1-9E33-C80AA9429562:1-5';"; } > "$TMP_ROOT/mysql8.sql"
    import_prepare_dump "$TMP_ROOT/mysql8.sql" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/prepared-mysql8.sql" token >/dev/null || fail "a MySQL 8 dump must be prepared"
    grep -q 'GTID_PURGED\|SQL_LOG_BIN' "$TMP_ROOT/prepared-mysql8.sql" && fail "the GTID and binary log settings of a MySQL 8 dump must be dropped"

    # A source that knew several servers writes one UUID set per line.
    {
        cat "$dump"
        echo "SET @@GLOBAL.GTID_PURGED=/*!80000 '+'*/ '3E11FA47-71CA-11E1-9E33-C80AA9429562:1-5,"
        echo "4E11FA47-71CA-11E1-9E33-C80AA9429562:1-3';"
        echo "INSERT INTO \`ktvs_options\` VALUES ('AFTER','1');"
    } > "$TMP_ROOT/mysql8-multi.sql"
    import_prepare_dump "$TMP_ROOT/mysql8-multi.sql" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/prepared-mysql8-multi.sql" token >/dev/null ||
        fail "a MySQL 8 dump with several GTID sets must be prepared"
    grep -q '4E11FA47\|GTID_PURGED' "$TMP_ROOT/prepared-mysql8-multi.sql" &&
        fail "every line of a multi-line GTID_PURGED must be dropped, the rest is a syntax error: $(grep -n '4E11FA47\|GTID_PURGED' "$TMP_ROOT/prepared-mysql8-multi.sql")"
    grep -Fq "('AFTER','1')" "$TMP_ROOT/prepared-mysql8-multi.sql" || fail "the statements after GTID_PURGED must stay"

    # Views and triggers name the user that created them on the old server,
    # which does not exist here; the row data is never touched.
    {
        cat "$dump"
        echo '/*!50001 CREATE ALGORITHM=UNDEFINED */'
        echo '/*!50013 DEFINER=`kvs`@`localhost` SQL SECURITY DEFINER */'
        echo '/*!50001 VIEW `ktvs_view` AS select 1 AS `one` */;'
        echo '/*!50003 CREATE*/ /*!50017 DEFINER=`kvs`@`10.0.0.%`*/ /*!50003 TRIGGER `ktvs_trigger` BEFORE INSERT ON `ktvs_options` FOR EACH ROW SET NEW.value = NEW.value */;'
        echo "INSERT INTO \`ktvs_options\` VALUES ('NOTE','DEFINER=\`keep\`@\`me\` in a value');"
    } > "$TMP_ROOT/definers.sql"
    import_prepare_dump "$TMP_ROOT/definers.sql" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/prepared-definers.sql" token-4 >/dev/null ||
        fail "a dump with views and triggers must be prepared"
    grep -q 'DEFINER=`kvs`' "$TMP_ROOT/prepared-definers.sql" && fail "the DEFINER clauses of views and triggers must be dropped"
    grep -Fq '/*!50013  SQL SECURITY DEFINER */' "$TMP_ROOT/prepared-definers.sql" || fail "the view must keep its SQL SECURITY clause"
    grep -Fq "DEFINER=\`keep\`@\`me\` in a value" "$TMP_ROOT/prepared-definers.sql" || fail "row data must never be rewritten"

    # A routine (trigger, event) whose recorded database collation differs
    # from the database's comes wrapped in ALTER DATABASE lines naming the
    # old database, which does not exist here; the routine itself stays.
    {
        cat "$dump"
        echo '/*!50003 DROP FUNCTION IF EXISTS `kvs_one` */;'
        echo 'ALTER DATABASE `oldsite` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci ;'
        echo 'DELIMITER ;;'
        echo 'CREATE DEFINER=`kvs`@`localhost` FUNCTION `kvs_one`() RETURNS int(11)'
        echo 'RETURN 1 ;;'
        echo 'DELIMITER ;'
        echo 'ALTER DATABASE `oldsite` CHARACTER SET latin1 COLLATE latin1_swedish_ci ;'
        echo "INSERT INTO \`ktvs_options\` VALUES ('NOTE','ALTER DATABASE x');"
    } > "$TMP_ROOT/routines.sql"
    import_prepare_dump "$TMP_ROOT/routines.sql" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/prepared-routines.sql" token-6 >/dev/null ||
        fail "a dump with routines must be prepared"
    grep -q '^ALTER DATABASE' "$TMP_ROOT/prepared-routines.sql" && fail "ALTER DATABASE of the old database must be dropped"
    grep -Fxq 'CREATE  FUNCTION `kvs_one`() RETURNS int(11)' "$TMP_ROOT/prepared-routines.sql" ||
        fail "the routine must stay, without its DEFINER: $(grep -n FUNCTION "$TMP_ROOT/prepared-routines.sql")"
    grep -Fq "('NOTE','ALTER DATABASE x')" "$TMP_ROOT/prepared-routines.sql" || fail "row data must never be rewritten"

    # An InnoDB table converted from MyISAM on a lenient server keeps
    # ROW_FORMAT=FIXED, which a strict MariaDB refuses to create. MyISAM
    # keeps it, and neither a comment nor row data is touched.
    {
        cat "$dump"
        printf 'CREATE TABLE `ktvs_flags_videos` (\n  `id` int(10) unsigned NOT NULL\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci ROW_FORMAT=FIXED;\n'
        printf 'CREATE TABLE `ktvs_noted` (\n  `id` int(10) unsigned NOT NULL\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 ROW_FORMAT=FIXED COMMENT=%s;\n' "'was ROW_FORMAT=FIXED'"
        printf 'CREATE TABLE `ktvs_legacy` (\n  `id` int(10) unsigned NOT NULL\n) ENGINE=MyISAM DEFAULT CHARSET=utf8mb4 ROW_FORMAT=FIXED;\n'
        printf "INSERT INTO \`ktvs_options\` VALUES ('NOTE',') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 ROW_FORMAT=FIXED');\n"
    } > "$TMP_ROOT/row-format.sql"
    import_prepare_dump "$TMP_ROOT/row-format.sql" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/prepared-row-format.sql" token-5 >/dev/null ||
        fail "a dump with ROW_FORMAT=FIXED tables must be prepared"
    grep -Fxq ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;' "$TMP_ROOT/prepared-row-format.sql" ||
        fail "an InnoDB table must lose ROW_FORMAT=FIXED"
    grep -Fxq ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='was ROW_FORMAT=FIXED';" "$TMP_ROOT/prepared-row-format.sql" ||
        fail "an InnoDB table must lose ROW_FORMAT=FIXED and keep its comment"
    grep -Fxq ') ENGINE=MyISAM DEFAULT CHARSET=utf8mb4 ROW_FORMAT=FIXED;' "$TMP_ROOT/prepared-row-format.sql" ||
        fail "a MyISAM table must keep its row format"
    grep -Fq "('NOTE',') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 ROW_FORMAT=FIXED')" "$TMP_ROOT/prepared-row-format.sql" ||
        fail "row data must never be rewritten"
    pass "prepared dump loads into the container database"
}

# phpMyAdmin (an option, the default before 4.5) and HeidiSQL write CREATE
# TABLE IF NOT EXISTS.
test_a_dump_that_creates_tables_if_missing_is_accepted() {
    local dump="$TMP_ROOT/if-not-exists.sql"
    {
        echo '-- phpMyAdmin SQL Dump'
        echo 'SET SQL_MODE = "NO_AUTO_VALUE_ON_ZERO";'
        echo '-- Database: `oldsite`'
        printf 'CREATE TABLE IF NOT EXISTS `ktvs_options` (\n  `variable` varchar(255) NOT NULL,\n  `value` text NOT NULL\n) ENGINE=InnoDB DEFAULT CHARSET=utf8;\n'
        printf "INSERT INTO \`ktvs_options\` (\`variable\`, \`value\`) VALUES\n('CRON_TIME', '1'),\n('INITIAL_VERSION', '5.5.1');\n"
        echo 'CREATE TABLE IF NOT EXISTS `other_table` (`id` int);'
        echo 'ALTER TABLE `ktvs_options` ADD PRIMARY KEY (`variable`);'
    } > "$dump"
    [ "$(import_inspect_dump "$dump" ktvs_)" = $'1\t5.5.1\t0\tno\t' ] ||
        fail "CREATE TABLE IF NOT EXISTS must count as a table: got '$(import_inspect_dump "$dump" ktvs_)'"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/if-not-exists.out" token >/dev/null ||
        fail "a dump that creates its tables only when missing must be prepared"
    grep -Fxq 'CREATE TABLE IF NOT EXISTS `ktvs_options` (' "$TMP_ROOT/if-not-exists.out" || fail "the table definition must stay"
    pass "a dump that creates tables only when missing is accepted"
}

# mariadb-dump and phpMyAdmin put each row of an INSERT on its own line, and
# HeidiSQL indents it; --replace writes REPLACE.
test_definer_text_in_row_data_is_kept_on_every_line() {
    local dump="$TMP_ROOT/definer-rows.sql" text='DEFINER=`keep`@`me`' name

    make_dump "$dump" yes
    {
        printf "INSERT INTO \`ktvs_options\` VALUES\n('ROW_1','%s'),\n('ROW_2','%s');\n" "$text" "$text"
        printf "INSERT INTO \`ktvs_options\` (\`variable\`, \`value\`) VALUES\n\t('ROW_3', '%s');\n" "$text"
        printf "REPLACE INTO \`ktvs_options\` VALUES ('ROW_4','%s');\n" "$text"
        echo 'CREATE DEFINER=`kvs`@`localhost` FUNCTION `kvs_one`() RETURNS int RETURN 1;'
    } >> "$dump"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/definer-rows.out" token >/dev/null ||
        fail "a dump with one row per line must be prepared"
    for name in ROW_1 ROW_2 ROW_3 ROW_4; do
        grep -Fq "'$text'" <<< "$(grep -F "'$name'" "$TMP_ROOT/definer-rows.out")" ||
            fail "row data must never be rewritten: $(grep -F "'$name'" "$TMP_ROOT/definer-rows.out")"
    done
    grep -Fxq 'CREATE  FUNCTION `kvs_one`() RETURNS int RETURN 1;' "$TMP_ROOT/definer-rows.out" || fail "the DEFINER of a routine must still go"
    pass "DEFINER text in row data is kept on every line of an INSERT"
}

# MariaDB takes a role as definer, and dumps it without a host.
test_the_definer_of_a_role_is_dropped() {
    local dump="$TMP_ROOT/definer-role.sql" text='DEFINER=`keep`'

    make_dump "$dump" yes
    {
        echo '/*!50003 CREATE*/ /*!50017 DEFINER=`staff`*/ /*!50003 TRIGGER `t` BEFORE INSERT ON `ktvs_options` FOR EACH ROW SET NEW.value = 1 */;'
        echo 'CREATE DEFINER=`staff` FUNCTION `kvs_one`() RETURNS int RETURN 1;'
        printf "INSERT INTO \`ktvs_options\` VALUES\n('NOTE','%s');\n" "$text"
    } >> "$dump"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/definer-role.out" token >/dev/null ||
        fail "a dump with a role as definer must be prepared"
    if grep -F 'DEFINER=`staff`' "$TMP_ROOT/definer-role.out" >/dev/null; then
        fail "a role that does not exist here must not stay the definer: $(grep -F 'DEFINER=`staff`' "$TMP_ROOT/definer-role.out")"
    fi
    grep -Fxq 'CREATE  FUNCTION `kvs_one`() RETURNS int RETURN 1;' "$TMP_ROOT/definer-role.out" || fail "the routine itself must stay"
    grep -Fq "('NOTE','$text')" "$TMP_ROOT/definer-role.out" || fail "row data must never be rewritten"
    pass "the DEFINER of a role is dropped like the one of a user"
}

# The container database is named after the domain, as the old one can be:
# dropping it would leave the replay without a database.
test_drop_database_never_reaches_the_replay() {
    local dump="$TMP_ROOT/drop-database.sql"
    {
        echo '/*!40000 DROP DATABASE IF EXISTS `example.com`*/;'
        echo 'DROP DATABASE IF EXISTS `example.com`;'
    } > "$dump"
    make_dump "$TMP_ROOT/drop-database-rest.sql" yes
    cat "$TMP_ROOT/drop-database-rest.sql" >> "$dump"
    echo "INSERT INTO \`ktvs_options\` VALUES ('NOTE','DROP DATABASE x');" >> "$dump"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/drop-database.out" token >/dev/null ||
        fail "a dump made with --add-drop-database must be prepared"
    grep -q 'DROP DATABASE IF' "$TMP_ROOT/drop-database.out" &&
        fail "DROP DATABASE must be dropped with CREATE DATABASE and USE: $(grep 'DROP DATABASE IF' "$TMP_ROOT/drop-database.out")"
    grep -Fq "('NOTE','DROP DATABASE x')" "$TMP_ROOT/drop-database.out" || fail "row data must never be rewritten"
    pass "DROP DATABASE of the old server never reaches the replay"
}

test_sql_escaping_survives_quotes_and_like_wildcards() {
    local sql
    sql=$(import_path_rewrite_sql ktvs_ "/srv/it's_100%/www" /var/www/kvs)
    grep -Fq "CHAR_LENGTH('/srv/it\\'s_100%/www')" <<< "$sql" || fail "quotes must be escaped in the SQL string"
    grep -Fq "LIKE '/srv/it\\'s\\_100\\%/www/%'" <<< "$sql" || fail "LIKE wildcards must be escaped in the pattern: $sql"
    pass "SQL escaping survives quotes and LIKE wildcards"
}

# KVS reads project_path with or without a trailing slash; the server paths
# in the database are anchored on the directory either way. "/" never
# anchors the paths of every server.
test_a_trailing_slash_in_project_path_still_moves_the_server_paths() {
    local dump="$TMP_ROOT/dump-slash.sql" expected content
    make_dump "$dump" yes

    expected=$(import_path_rewrite_sql ktvs_ /home/old/www /var/www/kvs)
    grep -Fq "WHERE path = '/home/old/www' OR path LIKE '/home/old/www/%';" <<< "$expected" ||
        fail "the reference rewrite must anchor on the directory: $expected"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www/ /var/www/kvs "$TMP_ROOT/prepared-slash.sql" token-slash >/dev/null ||
        fail "a dump from a project_path with a trailing slash must be prepared"
    content=$(cat "$TMP_ROOT/prepared-slash.sql")
    for table in admin_servers admin_conversion_servers; do
        grep -Fxq "$(grep -F "\`ktvs_$table\`" <<< "$expected")" <<< "$content" ||
            fail "the $table paths must move as for the path without the slash: $(grep -F "ktvs_$table" <<< "$content")"
    done
    [ "$(import_path_rewrite_sql ktvs_ /home/old/www// /var/www/kvs)" = "$expected" ] ||
        fail "several trailing slashes name the same directory"
    [ "$(import_path_rewrite_sql ktvs_ / /var/www/kvs)" = "$(import_path_rewrite_sql ktvs_ // /var/www/kvs)" ] ||
        fail "/ and // name the same directory"
    grep -Fq "WHERE path = '/' OR path LIKE '//%';" <<< "$(import_path_rewrite_sql ktvs_ // /var/www/kvs)" ||
        fail "a project at / must not anchor every server path: $(import_path_rewrite_sql ktvs_ // /var/www/kvs)"
    pass "a trailing slash in project_path still moves the server paths"
}

test_site_placement_copies_once_and_refuses_a_used_directory() {
    local source="$TMP_ROOT/place-source"
    local destination="$TMP_ROOT/place-destination"
    local output
    make_site "$source" /home/old/www
    touch "$source/.kvs-extraction-in-progress"

    output=$(import_place_site "$source" "$destination") || fail "a copy into an absent directory must succeed"
    [ -f "$destination/contents/videos/1.mp4" ] || fail "the site files must be copied"
    [ ! -e "$destination/.kvs-extraction-in-progress" ] || fail "an interrupted extraction marker must not travel"
    grep -q "copied" <<< "$output" || fail "the copy must be reported: $output"

    [ "$(cat "$destination/.kvs-import-source")" = "$(readlink -f "$source")" ] || fail "the copy must record its source"

    echo "changed" > "$source/contents/videos/2.mp4"
    output=$(import_place_site "$source" "$destination") || fail "a copy of the same source must be resumable"
    grep -q "Resuming" <<< "$output" || fail "the resumed copy must be reported: $output"
    [ -f "$destination/contents/videos/2.mp4" ] || fail "the resumed copy must bring the new files"

    rm "$destination/.kvs-import-source"
    output=$(import_place_site "$source" "$destination" 2>&1) && fail "a non-empty destination without the marker must be refused"
    grep -q "not empty" <<< "$output" || fail "the refusal must explain: $output"

    make_site "$TMP_ROOT/place-other" /home/other/www
    readlink -f "$TMP_ROOT/place-other" > "$destination/.kvs-import-source"
    output=$(import_place_site "$source" "$destination" 2>&1) && fail "a copy of another source must be refused"
    readlink -f "$source" > "$destination/.kvs-import-source"

    output=$(import_place_site "$destination" "$destination") || fail "the destination itself must be accepted as source"
    grep -q "already in place" <<< "$output" || fail "an in-place import must be reported: $output"

    ln -s "$destination" "$TMP_ROOT/place-link"
    output=$(import_place_site "$destination" "$TMP_ROOT/place-link") || fail "a symlink to the destination must be accepted"
    grep -q "already in place" <<< "$output" || fail "a symlinked destination must count as in place: $output"

    mkdir -p "$TMP_ROOT/place-empty"
    import_place_site "$source" "$TMP_ROOT/place-empty" >/dev/null || fail "an empty destination directory must be accepted"
    [ -f "$TMP_ROOT/place-empty/admin/include/setup.php" ] || fail "the files must land in the empty directory"
    pass "site placement copies once and refuses a used directory"
}

test_free_space_check_uses_the_nearest_existing_parent() {
    local source="$TMP_ROOT/space-source"
    make_site "$source" /home/old/www
    import_free_space_ok "$source" "$TMP_ROOT/absent/deeper/site" || fail "a small site must fit next to the temp directory"
    (
        # shellcheck disable=SC2329  # Stub consumed by the extracted function.
        df() { echo "Filesystem 1M-blocks Used Available Capacity Mounted on"; echo "fs 1 1 0 100% /"; }
        import_free_space_ok "$source" "$TMP_ROOT/absent"
    ) && fail "a full filesystem must fail the check"
    pass "free space check uses the nearest existing parent"
}

# A copy cut short and run again resumes: it needs room for the files not
# copied yet, not for the whole site a second time. Another source, or no
# earlier pass at all, still needs room for all of it.
test_free_space_check_counts_what_a_resumed_copy_still_needs() {
    local source="$TMP_ROOT/resume-space-source" link="$TMP_ROOT/resume-space-link"
    local destination="$TMP_ROOT/resume-space-dest" i

    make_site "$source" /home/old/www
    for i in 1 2 3 4 5 6 7 8 9 10; do
        head -c 1048576 /dev/urandom > "$source/contents/videos/big$i.bin"
    done
    ln -s "$source" "$link"
    # The first pass goes through a link to the site and writes the marker.
    import_place_site "$link" "$destination" >/dev/null || fail "the first pass must copy the site"
    (
        # shellcheck disable=SC2329  # Stub consumed by the extracted function.
        df() { echo "Filesystem 1M-blocks Used Available Capacity Mounted on"; echo "fs 100 95 5 95% /"; }
        import_free_space_ok "$link" "$destination" || fail "a repeat after a complete copy needs no room for the files"
        rm -f "$destination/contents/videos/big9.bin" "$destination/contents/videos/big10.bin"
        import_free_space_ok "$link" "$destination" || fail "a copy cut short needs room for the files left only"
        rm -f "$destination"/contents/videos/big[1-8].bin
        import_free_space_ok "$link" "$destination" && fail "the files left must still fit"
        printf '%s\n' "$TMP_ROOT/elsewhere" > "$(import_marker_file "$destination")"
        cp "$source"/contents/videos/big*.bin "$destination/contents/videos/"
        import_free_space_ok "$link" "$destination" && fail "files from another source do not count"
        import_free_space_ok "$link" "$TMP_ROOT/resume-space-fresh" && fail "a first copy needs room for the whole site"
        exit 0
    ) || exit 1
    (
        # shellcheck disable=SC2329  # Stub consumed by the extracted function.
        df() { echo "Filesystem 1M-blocks Used Available Capacity Mounted on"; echo "fs 100 80 20 80% /"; }
        export IMPORT_MARKER_DIR="$TMP_ROOT/resume-space-markers"
        import_mark_destination "$TMP_ROOT/resume-space-gone" "$(readlink -f -- "$source")"
        rm -rf "$TMP_ROOT/resume-space-gone"
        import_free_space_ok "$link" "$TMP_ROOT/resume-space-gone" || fail "a marker left without its destination is a first copy"
        (
            # shellcheck disable=SC2329  # Stub consumed by the extracted function.
            df() { echo "Filesystem 1M-blocks Used Available Capacity Mounted on"; echo "fs 100 95 5 95% /"; }
            import_free_space_ok "$link" "$TMP_ROOT/resume-space-gone" && fail "a marker left without its destination is not a complete copy"
            exit 0
        ) || exit 1
        # A destination du cannot measure counts as empty.
        import_mark_destination "$TMP_ROOT/resume-space-unread" "$(readlink -f -- "$source")"
        cp -a "$source/." "$TMP_ROOT/resume-space-unread/"
        # shellcheck disable=SC2329  # Stub consumed by the extracted function.
        du() { if [ "$3" = "$TMP_ROOT/resume-space-unread" ]; then return 1; fi; command du "$@"; }
        import_free_space_ok "$link" "$TMP_ROOT/resume-space-unread" || fail "an unmeasured destination still gets the check of a first copy"
        # shellcheck disable=SC2329  # Stub consumed by the extracted function.
        df() { echo "Filesystem 1M-blocks Used Available Capacity Mounted on"; echo "fs 100 95 5 95% /"; }
        import_free_space_ok "$link" "$TMP_ROOT/resume-space-unread" && fail "an unmeasured destination is not taken as a complete copy"
        exit 0
    ) || exit 1
    pass "free space check counts what a resumed copy still needs"
}

test_setup_and_init_are_wired_for_imports() {
    local setup="$REPO_ROOT/docker/setup.sh"
    local configure="$REPO_ROOT/docker/init/docker-entrypoint.d/40-configure-database.sh"
    local settings="$REPO_ROOT/docker/init/docker-entrypoint.d/70-system-settings.sh"
    local config_php="$REPO_ROOT/docker/init/docker-entrypoint.d/10-config-php.sh"

    grep -Fq 'IMPORT_LIB="$SETUP_SCRIPT_DIR/lib/import.sh"' "$setup" || fail "setup.sh must locate lib/import.sh next to itself"
    grep -Fq 'if [ -f "$IMPORT_LIB" ]; then' "$setup" || fail "a copy of setup.sh without the library must still install a fresh site"
    grep -Fq 'declare -F import_validate_site' "$setup" || fail "an import without the library must stop with an explanation"
    grep -Fq 'Import an existing KVS site (experimental)' "$setup" || fail "the import must be labelled experimental"
    grep -Fq 'IMPORT_SITE_DIR=DIR' "$setup" || fail "the usage must document IMPORT_SITE_DIR"
    grep -Fq 'IMPORT_SITE_DIR and IMPORT_DB_DUMP must be set together' "$setup" || fail "the two inputs must be required together"
    for step in select_import_source import_require_empty_volume import_fetch_source import_stage_dump import_place_site_files import_verify_database import_finish; do
        grep -Eq "^${step}$|^    ${step}$|^${step}\$" "$setup" || grep -Eq "^\s*${step}(\s|$)" "$setup" || fail "setup.sh must call $step"
    done
    grep -Fq 'KVS_IMPORT_COMPLETED' "$setup" || fail "a completed import must be recorded in .env"
    grep -Fq 'holds several databases' "$setup" || fail "setup.sh must refuse a dump of several databases before anything is transferred"
    grep -Fq 'IMPORT_TRANSFER_JOBS=$(import_remote_transfer_jobs "$IMPORT_TRANSFER_JOBS" "$IMPORT_REMOTE_RSYNC_VERSION")' "$setup" ||
        fail "setup.sh must bring the transfer to one stream for an rsync older than 3.1.0 on the old server"
    grep -q 'prepare_import' "$setup" && fail "the early validation moved into the questionnaire; no call to prepare_import may remain"
    grep -Fq 'importing again (VOLUME_CHOICE=1 replaces the database)' "$setup" || fail "VOLUME_CHOICE=1 must repeat a completed import"
    grep -Fq 'the import source is ignored for this run' "$setup" || fail "without VOLUME_CHOICE=1 a completed import must turn into a re-run"
    grep -Fq 'IMPORT_ARCHIVE=FILE' "$setup" || fail "the usage must document IMPORT_ARCHIVE"
    grep -Fq 'IMPORT_REMOTE_HOST=H' "$setup" || fail "the usage must document IMPORT_REMOTE_HOST"
    grep -Fq 'IMPORT_ARCHIVE, IMPORT_SITE_DIR with IMPORT_DB_DUMP, and IMPORT_REMOTE_HOST are exclusive' "$setup" || fail "the sources must be exclusive"
    grep -Fq 'Import an existing KVS site (experimental)?' "$setup" || fail "interactive runs must ask about an import"
    grep -Fq '4) Yes, from the old server over SSH' "$setup" || fail "the questionnaire must offer the remote source"
    grep -Eq '^select_import_source$' "$setup" || fail "the questionnaire must run after the domain prompt"
    grep -Eq '^import_fetch_source$' "$setup" || fail "the source must be fetched before the build"
    grep -Fq 'IMPORT_VOLUME_TO_DELETE=$volume_name' "$setup" || fail "the volume deletion must be deferred"
    grep -A3 -F 'if [ -n "$IMPORT_VOLUME_TO_DELETE" ]; then' "$setup" | grep -F 'delete_database_volume "$IMPORT_VOLUME_TO_DELETE"' >/dev/null || fail "the deferred deletion must happen before MariaDB starts"
    grep -A5 -E '^import_require_empty_volume$' "$setup" | grep -F 'ask_existing_volume' >/dev/null || fail "the generic volume prompt must be skipped in import mode"
    grep -A2 -E '^import_require_empty_volume$' "$setup" | grep -F 'if [ "$IMPORT_MODE" = true ]; then' >/dev/null || fail "the generic volume prompt must be skipped in import mode"
    grep -Fq 'Installation detected on $IMPORT_REMOTE_HOST' "$setup" || fail "the remote detection must be displayed"
    grep -Fq 'db_password_hint' "$setup" || fail "the database password must only be shown masked"
    grep -Fq 'IMPORT_EXPORTER="$SETUP_SCRIPT_DIR/../kvs-export.sh"' "$setup" || fail "the exporter travels from the repository root"
    grep -Fq 'stage=$(import_stage_dir_for "$destination")' "$setup" || fail "an archive must be unpacked in a private stage, not in the webroot"
    grep -Fq 'IMPORT_SSH_ACCEPT_NEW' "$setup" || fail "accepting unknown host keys must be an opt-in"
    grep -B4 -F 'Transferring the site files from $IMPORT_SSH_TARGET' "$setup" | grep -F 'Dump received:' >/dev/null || fail "the dump must be taken before the files travel"
    grep -Fq 'tables use MyISAM or Aria' "$setup" || fail "non transactional tables must be announced before the remote dump"
    grep -Fq 'the transfer broke off' "$setup" || fail "a remote dump without the completion line must stop the import"
    grep -Fq 'The KVS license is bound to the domain' "$setup" || fail "a domain mismatch must be explained"
    grep -Fq 'docker/import/' "$REPO_ROOT/.gitignore" || fail "raw dumps must be ignored by git"
    grep -A2 -F '[ "${KEEP_EXISTING_DB:-false}" != true ] &&' "$setup" | grep -F '[ "$IMPORT_MODE" != true ]; then' >/dev/null ||
        fail "an imported database must keep its admin password instead of getting a one-time one"
    grep -Fq "SELECT value FROM \${IMPORT_TABLES_PREFIX}options WHERE variable='KVS_INSTALL_IMPORT';" "$setup" || fail "the completion marker must be verified before the KVS init"
    grep -Fq 'MARIADB_WAIT_SECONDS=${MARIADB_WAIT_SECONDS:-0}' "$setup" || fail "an import must wait without an arbitrary deadline"
    grep -Fq '{{.RestartCount}} {{.State.Status}}' "$REPO_ROOT/docker/lib/database.sh" || fail "a restarted MariaDB container must be reported"
    grep -Fq "database_root_query -h 127.0.0.1 --protocol=tcp -e 'SELECT 1'" "$REPO_ROOT/docker/lib/database.sh" || fail "the readiness probe must use TCP, the socket answers during the init replay"
    grep -Fq 'IMPORT_MARKER_DIR="$IMPORT_STAGING"' "$setup" || fail "the source marker must live outside the webroot"
    grep -Fq 'set_env_value TABLES_PREFIX "$TABLES_PREFIX"' "$setup" || fail "the table prefix must reach .env for the Manticore container and reconfigure.sh"
    grep -Fq 'import_prepare_dump "$IMPORT_DB_DUMP" "$IMPORT_TABLES_PREFIX"' "$setup" || fail "the dump must be prepared with the site's own prefix"
    for file in "$setup" "$configure" "$settings" "$REPO_ROOT/docker/init/docker-entrypoint.d/30-import-database.sh" \
        "$REPO_ROOT/docker/init/docker-entrypoint.d/35-harden-admin-users.sh" "$REPO_ROOT/docker/reconfigure.sh" \
        "$REPO_ROOT/docker/manticore/manticore.conf.template" "$REPO_ROOT/docker/multi-site/site-manager.sh" "$REPO_ROOT/kvs-install.sh"; do
        if grep -Eq 'ktvs_(options|admin_users|admin_servers|admin_conversion_servers|settings|videos|albums|tags|categories|models|content_sources|dvds|searches)' "$file"; then
            fail "$file still names a KVS table with the ktvs_ prefix hardcoded"
        fi
    done
    grep -Fq 'TABLES_PREFIX=${TABLES_PREFIX:-ktvs_}' "$REPO_ROOT/docker/docker-compose.yml" || fail "the Manticore container must receive the table prefix"
    grep -Fq 'TABLES_PREFIX=$(get_tables_prefix)' "$configure" || fail "the init must read the prefix from the site"
    grep -Fq 'rm -f "/var/www/$DOMAIN/.kvs-import-source"' "$setup" && fail "the source marker must stay for a later pass from the same source"
    grep -Fq "find mariadb/init -maxdepth 1 -type f -name '*kvs-import*' -delete" "$setup" || fail "stale staged dumps must be removed before staging"
    grep -Fq 'rm -rf -- mariadb/init/10-kvs-import-native' "$setup" || fail "stale native data must be removed before staging"
    grep -Eq '^    trap import_ssh_close EXIT$' "$setup" || fail "the ssh master must be closed however the setup ends"
    grep -Fq 'if ! import_remote_privileges; then' "$setup" || fail "the SSH user privileges must be probed on the first connection"
    grep -Fq 'passwordless sudo, used for the dump and the files' "$setup" || fail "the use of sudo on the old server must be displayed"
    grep -Eq '^    import_check_site_links$' "$setup" || fail "links leaving the site must be checked once the files are here"
    grep -Eq '^    import_note_external_search$' "$setup" || fail "a site using the External Search plugin must be announced"
    grep -Fq 'otherwise KVS uses its MySQL search here' "$setup" || fail "the fate of the plugin without Manticore must be spelled out"
    grep -Fq 'remove the dangling ones' "$setup" || fail "dangling links must be refused with the fix spelled out"
    grep -Eq '^import_check_leftover_dump$' "$setup" || fail "a staged dump left by an unfinished import must stop an ordinary run"
    grep -A4 -F 'import_stage_dump() {' "$setup" | grep '\[ "$IMPORT_MODE" = true \] || return 0' >/dev/null || fail "the staging must stay an import-only step"
    grep -B2 -F 'if [ -n "$IMPORT_VOLUME_TO_DELETE" ]; then' "$setup" | grep -F 'remove_env_value KVS_IMPORT_COMPLETED' >/dev/null || fail "a new import must clear the completion of an earlier one before touching the database"

    grep -Fq 'STORAGE_PREFIX="https?://(www[.])?${HOST_PATTERN}(:[0-9]+)?/contents/"' "$configure" || fail "http storage URLs must be adopted too"
    grep -Fq 'HOST_PATTERN="(${DOMAIN_PATTERN}|${IMPORT_SOURCE_DOMAIN//./[.]})"' "$configure" || fail "storage URLs on the source domain must follow the installation"
    grep -Fq 'IMPORT_SOURCE_DOMAIN=${IMPORT_SOURCE_DOMAIN:-}' "$REPO_ROOT/docker/docker-compose.yml" || fail "the init must receive the source domain"
    grep -Fq 'set_env_value IMPORT_SOURCE_DOMAIN "$IMPORT_DETECTED_DOMAIN"' "$setup" || fail "the source domain must reach .env for the init"
    grep -Fq 'IMPORT_REUSE_SITE_DIR=DIR' "$setup" || fail "the usage must document IMPORT_REUSE_SITE_DIR"
    grep -Fq 'import_take_over_site "$IMPORT_REUSE_SITE_DIR" "/var/www/$DOMAIN"' "$setup" || fail "the files of an earlier import under another domain must be taken over before the transfer"
    grep -Fq 'IMPORT_REUSE_SITE_DIR goes with IMPORT_REMOTE_HOST' "$setup" || fail "the take-over must be refused with the other sources"
    grep -Fq 'import_remote_free_space_check "$IMPORT_REMOTE_REPORT" "/var/www/$DOMAIN" "$IMPORT_REMOTE_SPACE_SOURCE"' "$setup" || fail "a later pass must check the free space for the dump alone"
    grep -Fq 'the import completed under the old one does not count' "$setup" || fail "a domain change must forget the completion of the earlier import"
    grep -Fq 'Removing the containers of ${RETIRE_PROJECT} (${RETIRE_OLD_DOMAIN}); its volumes stay' "$setup" || fail "an import under a new domain must retire the earlier stack and say what stays"
    grep -Fq 'retirement_prepare_identity || exit 1' "$setup" || fail "an import under a new domain must prepare a recoverable identity"
    grep -Fq 'retirement_finish || exit 1' "$setup" || fail "an import under a new domain must finish its pending retirement"
    grep -Fq 'Storage servers use external hosts' "$configure" || fail "external storage hosts must be tolerated"
    grep -Fq "GEOIP_UPDATE_CLAUSE=\", '\\\$.geoip_database', '\$GEOIP_DB'\"" "$settings" || fail "the GeoIP path must always follow the container"
    grep -Fq "adopt_setup_php_binary ffmpeg_path /usr/bin/ffmpeg" "$config_php" || fail "an ffmpeg path from another server must be replaced"
    grep -Fq "adopt_setup_php_binary php_path /usr/local/bin/php" "$config_php" || fail "a php path from another server must be replaced"
    grep -Fq "adopt_setup_php_binary image_magick_path /usr/bin/convert" "$config_php" || fail "an ImageMagick path from another server must be replaced"
    grep -Fq 'docker/mariadb/init/*kvs-import*' "$REPO_ROOT/.gitignore" || fail "staged dumps must be ignored by git"
    pass "setup and init are wired for imports"
}

# shellcheck disable=SC2034,SC2329  # Variables and stubs used by sourced setup functions.
test_source_domain_persistence_errors_stop_import() {
    local lib="$TMP_ROOT/source-domain-functions.sh" name source_kind scenario case_dir
    local detected expected_domain failure operation status actual owner

    : > "$lib"
    for name in remove_env_value set_env_value import_record_source_domain select_import_source import_fetch_source; do
        awk -v signature="$name() {" '$0 == signature { capture = 1 } capture { print } capture && /^}$/ { exit }' \
            "$REPO_ROOT/docker/setup.sh" >> "$lib"
    done
    for source_kind in archive directory remote; do
        for scenario in save_missing_error save_stale_error remove_error save_missing_ok save_stale_ok remove_ok remove_absent_ok \
            remove_exported_ok remove_inherited_ok remove_exported_invalid_ok remove_shared_export_ok save_exported_ok remove_exported_error; do
            case_dir="$TMP_ROOT/source-domain-$source_kind-$scenario"
            mkdir -p "$case_dir"
            printf 'DOMAIN=dev.example.test\nOTHER=preserved\n' > "$case_dir/.env"
            case "$scenario" in
                save_stale_*|remove_error|remove_ok) echo 'IMPORT_SOURCE_DOMAIN=stale.example.test' >> "$case_dir/.env" ;;
                remove_exported_*|save_exported_ok) echo 'export IMPORT_SOURCE_DOMAIN=stale.example.test' >> "$case_dir/.env" ;;
                remove_shared_export_ok) echo "export IMPORT_SOURCE_DOMAIN='stale.example.test' RELATED='retained'" >> "$case_dir/.env" ;;
            esac
            detected=source.example.test; operation=save; failure=no
            case "$scenario" in remove_*) detected=''; operation=remove ;; esac
            [ "$scenario" != remove_exported_invalid_ok ] || detected=invalid_host
            expected_domain=$detected
            [ "$operation" != remove ] || expected_domain=''
            case "$scenario" in *_error) failure=yes ;; esac
            chmod 600 "$case_dir/.env"
            owner=$(stat -c '%u:%g' "$case_dir/.env")
            status=0
            (
                cd "$case_dir"
                # shellcheck source=/dev/null
                source "$lib"
                unset IMPORT_SOURCE_DOMAIN
                if [ "$scenario" = remove_inherited_ok ]; then
                    export IMPORT_SOURCE_DOMAIN=stale.example.test
                fi
                # shellcheck source=/dev/null
                source .env
                # Check the child-process environment, including on fatal
                # persistence errors, rather than an unexported Bash value.
                trap '/usr/bin/printenv IMPORT_SOURCE_DOMAIN > source-on-exit || true' EXIT
                HEADLESS=y RED='' GREEN='' YELLOW='' CYAN='' NC=''
                IMPORT_SOURCE=$source_kind IMPORT_MODE=true IMPORT_CHOICE='' IMPORT_LIB=unused
                IMPORT_SITE_DIR=/synthetic-source
                inspect_fixture() {
                    IMPORT_DETECTED_DOMAIN=$detected
                    set_env_value IMPORT_EXCLUDE "'fixture/cache'"
                    cp .env before-domain.env
                }
                import_inspect_archive() { inspect_fixture; }
                import_inspect_directory() { inspect_fixture; }
                import_inspect_remote() { inspect_fixture; }
                import_check_completed() { return 0; }
                import_check_kvs_archive_version() { return 0; }
                refuse_unbuildable_kvs_php() { return 0; }
                import_check_domain() { echo domain-check >> calls; }
                import_confirm() { echo confirmation >> calls; }
                import_fetch_archive() { echo transfer >> calls; }
                import_fetch_remote() { echo transfer >> calls; }
                import_place_site() { echo transfer >> calls; }
                import_validate_local_materials() { return 0; }
                # Only the final rename for this key fails. Real staged
                # edits and the earlier independent filter write proceed.
                mv() {
                    if [ "$failure" = yes ] && [ "${key:-}" = IMPORT_SOURCE_DOMAIN ] && [ "${!#}" = .env ]; then
                        echo rename-failure >> calls
                        return 73
                    fi
                    command mv "$@"
                }
                : > calls
                select_import_source
                echo selected >> calls
                # Production reloads saved settings before initialization.
                # shellcheck source=/dev/null
                source .env
                import_fetch_source
            ) > "$case_dir/output" 2>&1 || status=$?
            # Calling conditionally deliberately disables errexit: the
            # failure must still propagate through the real source chooser.
            if [ "$failure" = yes ]; then
                [ "$status" = 1 ] || fail "$source_kind/$scenario did not stop on a source-domain persistence error"
                grep -Fq "Could not $operation IMPORT_SOURCE_DOMAIN" "$case_dir/output" || fail 'the failed source-domain operation must be named'
                grep -Fxq rename-failure "$case_dir/calls" || fail 'the writer did not reach its final rename'
                if grep -Eq '^(domain-check|confirmation|selected|transfer)$' "$case_dir/calls"; then
                    fail "$source_kind/$scenario continued after the failed domain write"
                fi
                cmp -s "$case_dir/before-domain.env" "$case_dir/.env" || fail 'the failed domain write must preserve earlier independent settings'
                if [ "$scenario" = remove_exported_error ]; then
                    [ "$(cat "$case_dir/source-on-exit")" = stale.example.test ] || fail 'a failed removal changed the exported domain'
                fi
            else
                [ "$status" = 0 ] || fail "$source_kind/$scenario failed: $(cat "$case_dir/output")"
                grep -Fxq transfer "$case_dir/calls" || fail 'successful persistence did not reach the bounded transfer'
                actual=$(cd "$case_dir" && env -u IMPORT_SOURCE_DOMAIN -u IMPORT_EXCLUDE bash -c 'source .env; printf "%s\n%s" "${IMPORT_SOURCE_DOMAIN-}" "$IMPORT_EXCLUDE"')
                [ "$actual" = "$(printf '%s\n%s' "$expected_domain" fixture/cache)" ] || fail 'fresh source-domain readback differs from the saved choice'
                if [ -s "$case_dir/source-on-exit" ] && [ "$(cat "$case_dir/source-on-exit")" != "$expected_domain" ]; then
                    fail "$source_kind/$scenario passed a cleared source domain to a child process"
                fi
                if [ "$scenario" = remove_shared_export_ok ]; then
                    actual=$(cd "$case_dir" && env -u RELATED bash -c 'source .env; printenv RELATED')
                    [ "$actual" = retained ] || fail 'clearing the source domain changed another exported setting'
                fi
            fi
            grep -Fxq 'OTHER=preserved' "$case_dir/.env" || fail 'an unrelated setting changed'
            [ "$(stat -c '%a:%u:%g' "$case_dir/.env")" = "600:$owner" ] || fail 'source-domain persistence changed file permissions or ownership'
            if compgen -G "$case_dir/.env.tmp.*" > /dev/null; then fail 'source-domain persistence left a temporary file'; fi
        done
    done
    pass 'all source choices stop on persistence errors and keep cleared source domains out of child processes'
}

test_cached_dump_inspection_preserves_output() {
    local dump="$TMP_ROOT/cached-source.sql" inspection identity
    make_dump "$dump" yes
    inspection=$(import_inspect_dump "$dump" ktvs_)
    identity=$(import_dump_identity "$dump")
    import_prepare_dump "$dump" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/uncached.sql" cached-token >/dev/null
    (
        # shellcheck disable=SC2329  # Fail if the sourced preparation helper rescans the dump.
        import_inspect_dump() { fail 'an unchanged validated dump must not be scanned again'; }
        import_prepare_dump "$dump" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/cached.sql" cached-token "$inspection" >/dev/null
    ) || fail 'preparation with a cached inspection failed'
    cmp "$TMP_ROOT/uncached.sql" "$TMP_ROOT/cached.sql" || fail 'cached preparation changed the SQL payload'
    printf '\n-- changed\n' >> "$dump"
    [ "$identity" != "$(import_dump_identity "$dump")" ] || fail 'a changed source must invalidate its inspection identity'
    pass 'cached inspection avoids a full scan without changing prepared SQL'
}

test_dump_preparation_stops_after_a_decompression_failure() {
    local first="$TMP_ROOT/first-stream.sql" second="$TMP_ROOT/second-stream.sql"
    local dump="$TMP_ROOT/mixed-streams.sql.xz" control="$TMP_ROOT/small-streams.sql.xz"
    local inspection identity

    cat > "$first" <<'SQL'
CREATE TABLE `ktvs_options` (`variable` varchar(255) PRIMARY KEY, `value` text);
INSERT INTO `ktvs_options` VALUES ('INITIAL_VERSION', '7.0.2');
SQL
    cat > "$second" <<'SQL'
CREATE TABLE `ktvs_example` (`id` int PRIMARY KEY);
INSERT INTO `ktvs_example` VALUES (1);
-- Dump completed on 2026-10-22 00:00:00
SQL
    xz -0c "$first" > "$dump"
    cp "$dump" "$control"
    xz -9c "$second" >> "$dump"
    xz -0c "$second" >> "$control"
    inspection=$(import_inspect_dump "$dump" ktvs_) || fail 'the complete source must pass inspection'
    identity=$(import_dump_identity "$dump")
    import_prepare_dump "$dump" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/full.sql" memory-token "$inspection" >/dev/null || fail 'both xz streams must prepare without a memory limit'
    grep -q '^CREATE TABLE `ktvs_example`' "$TMP_ROOT/full.sql" || fail 'the second stream must normally be included'

    (
        # setup.sh runs with set -e alone: this file's pipefail would hide a
        # decompressor status the functions themselves ignore.
        set +o pipefail
        # The first dictionary fits; the second needs 64 MiB. This reproduces
        # a real read failure after valid SQL, without replacing the source.
        ulimit -v 32768
        [ "$(import_dump_identity "$dump")" = "$identity" ] || fail 'cached inspection must remain valid'
        import_prepare_dump "$control" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/control.sql" memory-token "$inspection" >/dev/null || fail 'the low-memory control must prepare successfully'
        if import_prepare_dump "$dump" ktvs_ 7.0.2 /var/www/kvs /var/www/kvs "$TMP_ROOT/partial.sql" memory-token "$inspection" > "$TMP_ROOT/partial.out" 2> "$TMP_ROOT/partial.err"; then
            fail 'a decompression failure must abort preparation, not append a completion marker'
        fi
        [ ! -e "$TMP_ROOT/partial.sql" ] || fail 'a failed preparation must remove its incomplete output'
    ) || fail 'preparation must propagate read errors when called conditionally'
    pass 'dump preparation rejects a failed second stream without leaving a partial import'
}

test_inspection_names_a_failed_awk() (
    local dump="$TMP_ROOT/awk.sql.gz"
    printf 'SELECT 1;\n' | gzip > "$dump"
    # shellcheck disable=SC2329  # Invoked by the inspection pipeline.
    awk() { cat >/dev/null; echo partial; return 2; }
    if import_inspect_dump "$dump" ktvs_ > "$TMP_ROOT/awk.out" 2> "$TMP_ROOT/awk.err"; then
        fail "inspection accepted an awk failure"
    fi
    grep -Fq 'awk failed' "$TMP_ROOT/awk.err" || fail "inspection blamed the dump: $(cat "$TMP_ROOT/awk.err")"
    [ ! -s "$TMP_ROOT/awk.out" ] || fail "inspection returned a partial result"
    ! grep -q 'corrupt or truncated' "$TMP_ROOT/awk.err" || fail "inspection described an intact dump as corrupt"
    # Stop reading before gzip can finish writing its valid stream.
    dd if=/dev/zero bs=1M count=2 status=none | gzip > "$dump"
    # shellcheck disable=SC2329  # Called by the inspection pipeline.
    awk() { return 2; }
    if import_inspect_dump "$dump" ktvs_ > "$TMP_ROOT/awk.out" 2> "$TMP_ROOT/awk.err"; then fail "accepted a failed parser"; fi
    grep -q 'awk failed' "$TMP_ROOT/awk.err" || fail "reader SIGPIPE hid the parser failure"
)

# M3: a CRC-corrupted gzip or a truncated zstd dump decompresses part way
# and looks complete to the line filters. Inspection must fail, and
# preparation, with or without the cached inspection setup.sh passes, must
# fail and leave no output, so no completion marker follows a partial dump.
# Run as setup.sh runs them, without pipefail.
test_corrupt_or_truncated_compressed_dumps_are_refused() {
    local plain="$TMP_ROOT/m3-dump.sql" gz="$TMP_ROOT/m3-crc.sql.gz" zst="$TMP_ROOT/m3-cut.sql.zst"
    local full="$TMP_ROOT/m3-full.sql.zst" inspection i

    {
        echo 'CREATE TABLE `ktvs_options` (`variable` varchar(255) PRIMARY KEY, `value` text);'
        echo "INSERT INTO \`ktvs_options\` VALUES ('INITIAL_VERSION', '7.0.2');"
        echo 'CREATE TABLE `ktvs_videos` (`id` int PRIMARY KEY, `title` text);'
        for i in $(seq 1 20000); do printf "INSERT INTO \`ktvs_videos\` VALUES (%d, 'title %08d');\n" "$i" "$i"; done
        echo '-- Dump completed on 2026-11-13 10:00:00'
    } > "$plain"
    gzip -c "$plain" > "$gz"
    # Flip a byte of the CRC32 trailer: every byte of SQL comes out, then
    # gzip reports the error.
    python3 - "$gz" <<'PYCODE'
import sys
path = sys.argv[1]
data = bytearray(open(path, 'rb').read())
data[-8] ^= 0xff
open(path, 'wb').write(data)
PYCODE
    gzip -t "$gz" 2>/dev/null && fail 'the gzip fixture must fail its CRC check'
    zstd -q -c "$plain" > "$full"
    head -c "$(( $(stat -c %s "$full") / 2 ))" "$full" > "$zst"
    inspection=$(import_inspect_dump "$full" ktvs_) || fail 'the intact zstd dump must pass inspection'
    [ "$(import_field "$inspection" 4)" = yes ] || fail 'the intact dump must be complete'
    (
        set +o pipefail
        for dump in "$gz" "$zst"; do
            if import_inspect_dump "$dump" ktvs_ > "$TMP_ROOT/m3.out" 2> "$TMP_ROOT/m3.err"; then
                fail "inspection must fail on ${dump##*/}: got '$(cat "$TMP_ROOT/m3.out")'"
            fi
            grep -q 'could not be read to the end' "$TMP_ROOT/m3.err" ||
                fail "the refusal must say the dump could not be read: $(cat "$TMP_ROOT/m3.err")"
            if import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/m3-out.sql.zst" token >/dev/null 2>&1; then
                fail "preparation must fail on ${dump##*/}"
            fi
            [ ! -e "$TMP_ROOT/m3-out.sql.zst" ] || fail "a failed preparation of ${dump##*/} must leave no output"
            # setup.sh passes the inspection it made when the file is unchanged.
            if import_prepare_dump "$dump" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/m3-out.sql" token "$inspection" >/dev/null 2>&1; then
                fail "preparation with a cached inspection must fail on ${dump##*/}"
            fi
            [ ! -e "$TMP_ROOT/m3-out.sql" ] || fail "a failed preparation of ${dump##*/} must leave no plain output either"
        done
        import_prepare_dump "$full" ktvs_ 7.0.2 /home/old/www /var/www/kvs "$TMP_ROOT/m3-ok.sql.zst" token-m3 "$inspection" >/dev/null ||
            fail 'the intact zstd dump must still be prepared without pipefail'
        [ "$(zstd -dc "$TMP_ROOT/m3-ok.sql.zst" | tail -n 1)" = "INSERT INTO \`ktvs_options\` (variable, value) VALUES ('KVS_INSTALL_IMPORT', 'token-m3') ON DUPLICATE KEY UPDATE value = VALUES(value);" ] ||
            fail 'the intact dump must end with its completion marker'
    ) || fail 'corrupt or truncated dumps must be refused'
    pass 'a corrupt or truncated compressed dump fails inspection and preparation'
}

# The staged dump is the whole source database. It waits in mariadb/init,
# which the MariaDB image replays as its mysql user, uid 999: root keeps it,
# group 999 may only read it, and nobody else gets in, from before the dump
# is written. Where the group cannot be set the image must still read it.
test_the_staged_dump_is_readable_by_the_database_group_only() {
    local work="$TMP_ROOT/stage" functions="$TMP_ROOT/stage-functions.sh" out staged
    awk '$0 == "import_stage_dump() {" { capture = 1 } capture { print } capture && /^}$/ { exit }' \
        "$REPO_ROOT/docker/setup.sh" > "$functions"
    grep -q '^import_stage_dump() {$' "$functions" || fail "import_stage_dump is extracted"

    stage_case() {
        rm -rf "$work" && mkdir -p "$work" && cd "$work" || return 1
        # shellcheck disable=SC2034,SC2329  # Read and called by the extracted import_stage_dump.
        (
            # shellcheck source=/dev/null
            source "$functions"
            umask 022
            RED='' GREEN='' YELLOW='' NC=''
            IMPORT_MODE=true IMPORT_DB_DUMP="$work/source.sql" IMPORT_DUMP_IDENTITY=""
            IMPORT_TABLES_PREFIX=ktvs_ IMPORT_SITE_VERSION=7.0.2 IMPORT_OLD_PATH=/var/www/old
            import_is_native_dump() { return 1; }
            chown() { printf '%s\n' "$*" >> "$work/chown.log"; [ "${CHOWN_FAILS:-no}" != yes ]; }
            import_prepare_dump() {
                stat -c %a mariadb/init > "$work/mode-at-write"
                printf 'CREATE TABLE t (a int);\n' > "$6"
            }
            import_stage_dump
            printf '%s\n' "$IMPORT_STAGED_DUMP" > "$work/staged"
        )
    }

    out=$(stage_case 2>&1) || fail "the dump is staged: $out"
    staged=$work/$(cat "$work/staged")
    [ "$(cat "$work/mode-at-write")" = 750 ] || fail "mariadb/init is closed before the dump is written (mode $(cat "$work/mode-at-write"))"
    [ "$(stat -c %a "$work/mariadb/init")" = 750 ] || fail "mariadb/init is 0750"
    [ "$(stat -c %a "$staged")" = 640 ] || fail "the staged dump is 0640, got $(stat -c %a "$staged")"
    grep -Fxq '0:999 mariadb/init' "$work/chown.log" || fail "mariadb/init stays root's, readable by group 999: $(cat "$work/chown.log")"
    grep -Fxq "0:999 $(cat "$work/staged")" "$work/chown.log" || fail "the dump stays root's, readable by group 999: $(cat "$work/chown.log")"
    grep -q '999:999' "$work/chown.log" && fail "uid 999 must not own the staged files: $(cat "$work/chown.log")"

    out=$(CHOWN_FAILS=yes stage_case 2>&1) || fail "the dump is staged without the group: $out"
    staged=$work/$(cat "$work/staged")
    [ "$(stat -c %a "$work/mariadb/init")" = 755 ] || fail "without the group mariadb/init stays readable by the image"
    [ "$(stat -c %a "$staged")" = 644 ] || fail "without the group the dump stays readable by the image"
    grep -q 'WARNING: mariadb/init could not be given to group 999' <<< "$out" || fail "the readable fallback is announced: $out"
    cd "$REPO_ROOT"
    unset -f stage_case
    pass "the staged dump is readable by the database group only"
}

# The README's directory example: the site already lives in
# /var/www/<domain>, so the init of the first pass rewrites the very
# setup.php the next pass reads the old project path and domain from.
# shellcheck disable=SC2034,SC2329  # Read and called by the extracted setup functions.
test_a_repeated_in_place_import_still_moves_the_old_server_paths() {
    local work="$TMP_ROOT/in-place" name stop staged pass_name
    local site="$work/www/example.com"

    mkdir -p "$work"
    for name in remove_env_value set_env_value import_record_site_origin import_validate_local_materials \
        import_inspect_directory import_record_source_domain import_stage_dump; do
        awk -v signature="$name() {" '$0 == signature { capture = 1 } capture { print } capture && /^}$/ { exit }' \
            "$REPO_ROOT/docker/setup.sh"
    done | sed "s#\"/var/www/\$DOMAIN\"#\"$work/www/\$DOMAIN\"#g" > "$work/functions.sh"
    cat > "$work/common.sh" <<EOF
KVS_PATH=$site
log_info() { :; }
log_warn() { printf '%s\n' "\$1" >&2; }
log_error() { printf '%s\n' "\$1" >&2; }
get_project_url() { [ "\${STOP_BEFORE_URL:-no}" != yes ] || exit 9; printf 'https://www.%s\n' "\$DOMAIN"; }
EOF
    sed "s|source /init/lib/common.sh|source $work/common.sh|" \
        "$REPO_ROOT/docker/init/docker-entrypoint.d/10-config-php.sh" > "$work/config.sh"

    in_place_import() {
        (
            cd "$work/docker"
            # shellcheck source=/dev/null
            source "$work/functions.sh"
            RED='' GREEN='' YELLOW='' CYAN='' NC=''
            DOMAIN=example.com IMPORT_MODE=true IMPORT_SOURCE=directory
            IMPORT_SITE_DIR=$site IMPORT_DB_DUMP="$work/source.sql" IMPORT_STAGING="$work/docker/import"
            import_check_site_links() { :; }
            chown() { :; }
            import_inspect_directory
            import_record_source_domain
            import_stage_dump
            printf '%s\n' "$IMPORT_STAGED_DUMP" > "$work/staged"
        ) > "$work/output" 2>&1 || fail "$1: the import stopped: $(cat "$work/output")"
        staged="$work/docker/$(cat "$work/staged")"
        case "$staged" in
            *.zst) zstd -dcf "$staged" > "$work/replayed.sql" ;;
            *) cp "$staged" "$work/replayed.sql" ;;
        esac
        grep -Fq "UPDATE \`ktvs_admin_servers\` SET path = CONCAT('/var/www/kvs', SUBSTRING(path, CHAR_LENGTH('/home/old/www') + 1))" \
            "$work/replayed.sql" || fail "$1: the storage servers keep the paths of the old server"
        grep -Fxq IMPORT_SOURCE_DOMAIN=old.example.com "$work/docker/.env" ||
            fail "$1: the init is not told the old domain: $(cat "$work/docker/.env")"
    }

    # The init stops between the two settings, or runs to its end.
    for stop in yes no; do
        rm -rf "$work/docker" "$site"
        mkdir -p "$work/docker"
        echo 'DOMAIN=example.com' > "$work/docker/.env"
        make_site "$site" /home/old/www
        printf "define('%s','old');\n" DB_LOGIN DB_PASS DB_DEVICE >> "$site/admin/include/setup_db.php"
        make_dump "$work/source.sql" yes
        in_place_import 'first pass'
        STOP_BEFORE_URL=$stop DOMAIN=example.com MARIADB_PASSWORD=test USE_WWW=true \
            bash "$work/config.sh" > "$work/init.log" 2>&1 || [ "$stop" = yes ] || fail "the init failed: $(cat "$work/init.log")"
        # The container sees the site directory as /var/www/kvs.
        sed -i "s#\"$site\"#\"/var/www/kvs\"#" "$site/admin/include/setup.php"
        grep -Fq "\$config['project_path']=\"/var/www/kvs\";" "$site/admin/include/setup.php" ||
            fail "the init must have adopted the site: $(cat "$site/admin/include/setup.php")"
        for pass_name in 'second pass' 'third pass'; do in_place_import "$pass_name"; done
        [ "$(stat -c %a "$work/docker/import")" = 700 ] || fail 'the import directory must stay private'
    done

    # Another site put in the same directory speaks for itself.
    rm -rf "$site"
    make_site "$site" /srv/other
    sed -i 's#old.example.com#other.example.com#' "$site/admin/include/setup.php"
    (in_place_import 'another site') > /dev/null 2>&1 && fail 'the origin of the earlier site was kept for another one'
    grep -Fq "CHAR_LENGTH('/srv/other')" "$work/replayed.sql" || fail 'the paths of the new site must be moved'
    # So does one that comes from another installation of this stack.
    rm -rf "$site"
    make_site "$site" /var/www/kvs
    sed -i 's#old.example.com#third.example.com#' "$site/admin/include/setup.php"
    (in_place_import 'a container site') > /dev/null 2>&1 && fail 'the origin of the earlier site was kept for a container site'
    if grep -Fq 'SUBSTRING(path' "$work/replayed.sql"; then fail 'a site already at /var/www/kvs has no path to move'; fi
    unset -f in_place_import
    pass 'a repeated in-place import still moves the paths and the domain of the old server'
}

# Imported events exist but do not run while the event scheduler of the
# stack's MariaDB is off, its default: the setup says so once the replay is
# verified. The stub answers the count from fixture events and the
# scheduler state, by the predicates the query holds.
test_the_setup_says_when_imported_events_do_not_run() {
    local lib="$TMP_ROOT/verify-database.sh"
    local fixture statuses scheduler expected output

    sed -n '/^import_verify_database() {/,/^}/p; /^import_report_events() {/,/^}/p' "$REPO_ROOT/docker/setup.sh" > "$lib"
    for fixture in 'ENABLED ENABLED DISABLED|OFF|2' 'ENABLED|DISABLED|1' 'DISABLED|OFF|' 'ENABLED|ON|' '|OFF|' 'fail|OFF|'; do
        IFS='|' read -r statuses scheduler expected <<< "$fixture"
        output=$(
            # shellcheck source=/dev/null
            source "$lib"
            # shellcheck disable=SC2034  # Read by the extracted function.
            IMPORT_MODE=true IMPORT_TOKEN=token-7 IMPORT_DUMP_TABLES=3 IMPORT_TABLES_PREFIX=ktvs_ DOMAIN=example.com
            # shellcheck disable=SC2034  # Read by the extracted function.
            GREEN='' YELLOW='' RED='' NC=''
            # shellcheck disable=SC2329  # Called by the extracted function.
            run_root_mariadb() {
                local query="${!#}" status count=0

                [ "$1 $2 $3" = "-u root example.com" ] || return 1
                case $query in
                    *"FROM ktvs_options WHERE variable='KVS_INSTALL_IMPORT'"*) printf '%s\r\n' "$IMPORT_TOKEN" ;;
                    *"FROM information_schema.events WHERE event_schema = DATABASE()"*)
                        [ "$statuses" != fail ] || return 1
                        for status in $statuses; do
                            [[ "$query" != *"status = 'ENABLED'"* || "$status" = ENABLED ]] && count=$((count + 1))
                        done
                        [[ "$query" == *"@@event_scheduler <> 'ON'"* && "$scheduler" = ON ]] && count=0
                        printf '%s\r\n' "$count"
                        ;;
                    *) return 1 ;;
                esac
            }
            import_verify_database
            import_report_events
        ) || fail "the verification must pass with events $statuses: $output"
        grep -Fq 'Database imported (3 tables in the dump)' <<< "$output" || fail "the import must be confirmed: $output"
        if [ -n "$expected" ]; then
            grep -Fxq "  The database holds $expected enabled events, which do not run while the event scheduler of MariaDB is off, its default here; the README says how to turn it on" <<< "$output" ||
                fail "events $statuses with the scheduler $scheduler must be announced: $output"
        elif grep -Fq 'enabled events' <<< "$output"; then
            fail "events $statuses with the scheduler $scheduler need no notice: $output"
        fi
    done
    pass "the setup says when imported events do not run"
}

# The server writes the body of a view whose DEFINER no longer exists with
# its columns qualified by the old database name; the replay runs in the
# database named after the domain, so the prepared dump drops that name,
# read from the header of the dump, and nothing else.
test_view_bodies_lose_the_old_database_name() {
    bash "$REPO_ROOT/tests/test_import_views.sh" --prepare-only || fail "view dump preparation"
    pass "view bodies lose the old database name"
}

# shellcheck disable=SC2034,SC2329  # Variables and stubs for the sourced questionnaire.
test_sql_import_checks_perl_before_confirmation() {
    local kind log="$TMP_ROOT/missing-perl.log"
    for kind in archive directory remote; do
        if (
            # shellcheck source=/dev/null
            source <(sed -n '/^select_import_source() {$/,/^}$/p' "$REPO_ROOT/docker/setup.sh")
            HEADLESS=y IMPORT_MODE=true IMPORT_SOURCE=$kind CYAN='' NC=''
            import_check_completed() { :; }
            import_inspect_archive() { IMPORT_ARCHIVE_DUMP=export.sql.gz; }
            import_inspect_directory() { IMPORT_DB_DUMP=export.sql; }
            import_inspect_remote() { IMPORT_REMOTE_DATABASE_FORMAT=sql; }
            import_check_kvs_archive_version() { echo continued; exit 0; }
            PATH="$TMP_ROOT/empty-path" select_import_source
        ) > "$log" 2>&1; then
            fail "$kind SQL import continued without Perl"
        fi
        grep -Fq 'Install the perl package' "$log" || fail "$kind SQL preflight must name the package"
    done
    # A remote native export can become SQL once the target series is selected.
    local fallback="$TMP_ROOT/format-check.sh"
    sed -n '/^choose_mariadb_version$/,/^fi$/p' "$REPO_ROOT/docker/setup.sh" > "$fallback"
    if (
        choose_mariadb_version() { MARIADB_VERSION=11.4; }
        # shellcheck source=/dev/null
        source <(sed -n '/^import_native_target_supported() {$/,/^}$/p' "$REPO_ROOT/docker/setup.sh")
        IMPORT_SOURCE=remote IMPORT_REMOTE_DATABASE_FORMAT=directory IMPORT_DATABASE_FORMAT=auto
        # shellcheck source=/dev/null
        PATH="$TMP_ROOT/empty-path" source "$fallback"
    ) > "$log" 2>&1; then
        fail 'the SQL fallback on an older MariaDB target needs Perl'
    fi
    grep -Fq 'Install the perl package' "$log" || fail 'SQL fallback must name the missing package'
    if PATH="$TMP_ROOT/empty-path" import_prepare_dump unused ktvs_ 7.0.2 /site /site "$TMP_ROOT/out" token 2>"$log"; then
        fail 'standalone SQL preparation continued without Perl'
    fi
    grep -Fq 'Install the perl package' "$log" || fail 'check for Perl before standalone dump inspection'
    pass 'SQL imports check the host Perl package before preparation or transfer'
}

# A setup killed while it prepares a native bundle leaves the whole database
# in mariadb/init under a name nothing else looks for: the next import
# removes it before it checks the free space.
# shellcheck disable=SC2034,SC2329  # Variables and stubs for the sourced functions.
test_a_repeated_import_reclaims_a_killed_native_preparation() {
    local work="$TMP_ROOT/killed-native" leader start

    mkdir -p "$work/mariadb/init/10-kvs-import-native"
    cat > "$work/prepare.sh" <<EOF
#!/bin/bash
source "$REPO_ROOT/docker/lib/import.sh"
source "$REPO_ROOT/docker/lib/native-import.sh"
native_import_archive_check() { echo rows > "\${2%/list}/payload.sql"; : > "$work/started"; sleep 30; }
cd "$work" || exit 1
native_import_prepare bundle.tar ktvs_ 7.0.2 /home/old/www /var/www/kvs mariadb/init/new-native token example.com 1
EOF
    setsid bash "$work/prepare.sh" > "$work/output" 2>&1 &
    leader=$!
    start=$SECONDS
    until [ -e "$work/started" ] || [ $((SECONDS - start)) -ge 30 ]; do sleep 0.1; done
    [ -e "$work/started" ] || fail "the native preparation did not start: $(cat "$work/output")"
    kill -KILL -- "-$leader"
    wait "$leader" 2>/dev/null || true
    [ -n "$(find "$work/mariadb/init" -name payload.sql)" ] || fail 'the killed preparation must leave its work, or this test proves nothing'
    (
        cd "$work"
        # shellcheck source=/dev/null
        source <(sed -n '/^select_import_source() {$/,/^}$/p' "$REPO_ROOT/docker/setup.sh")
        HEADLESS=y IMPORT_MODE=true IMPORT_SOURCE=archive CYAN='' NC='' IMPORT_CHOICE=''
        import_check_completed() { :; }
        import_inspect_archive() { find mariadb/init -name payload.sql > at-inspection; exit 0; }
        select_import_source
    ) > "$work/output" 2>&1 || fail "the import was not inspected: $(cat "$work/output")"
    [ ! -s "$work/at-inspection" ] || fail "the database copy of a killed run is still there: $(cat "$work/at-inspection")"
    [ -d "$work/mariadb/init/10-kvs-import-native" ] || fail 'a published stage is not removed before the import is confirmed'
    pass 'a repeated import reclaims a killed native preparation'
}

test_dump_mode_preserves_invalid_dates_and_zero_ids() {
    local dump="$TMP_ROOT/mode.sql" prepared="$TMP_ROOT/prepared-mode.sql"
    local save="/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;"
    local restore='/*!40101 SET SQL_MODE=@OLD_SQL_MODE */;'
    local row="INSERT INTO \`ktvs_options\` VALUES ('mode',\"$save\");"

    printf '%s\r\n' "$save" > "$dump"
    make_dump "$dump.body" yes
    cat "$dump.body" >> "$dump"
    printf '%s\r\n' "$row" "$restore" >> "$dump"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null
    grep -Fxq "${save/NO_AUTO_VALUE_ON_ZERO/NO_AUTO_VALUE_ON_ZERO,ALLOW_INVALID_DATES}"$'\r' "$prepared" ||
        fail 'the dump session must keep explicit zero IDs and invalid dates'
    grep -Fxq "$row"$'\r' "$prepared" || fail 'SQL mode text in a row must survive'
    grep -Fxq "$restore"$'\r' "$prepared" || fail 'the dump must restore the original SQL mode'
    pass 'the dump mode preserves invalid dates and zero IDs'
}

# A dump file made of several dumps, one after the other, restores the
# saved mode at the end of each and sets its own again at the start of
# the next: every such assignment allows invalid dates, the creation mode
# of a routine (version 50003) and SQL text in rows or routine bodies stay.
test_dump_mode_allows_invalid_dates_after_the_header() {
    local dump="$TMP_ROOT/later-mode.sql" prepared="$TMP_ROOT/prepared-later-mode.sql" warnings="$TMP_ROOT/later-mode.err"
    local expected="$TMP_ROOT/expected-later-mode.sql" allowed=",ALLOW_INVALID_DATES"
    local save="/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;"
    local restore='/*!40101 SET SQL_MODE=@OLD_SQL_MODE */;'
    local long
    # More than the 64 KiB the filter reads at a time, before the second header.
    long=$(head -c 100000 /dev/zero | tr '\0' x)

    make_dump "$dump.body" yes
    {
        printf '%s\n' "$save"
        cat "$dump.body"
        printf '%s\n' "INSERT INTO \`ktvs_options\` VALUES ('long','$long');" "$restore"
        cat <<SQL
-- begin later modes
$save
INSERT INTO \`ktvs_options\` VALUES ('row','
SET SQL_MODE=''STRICT_ALL_TABLES'';
$save
');
/*!50003 SET @saved_sql_mode       = @@sql_mode */ ;
/*!50003 SET sql_mode              = 'STRICT_TRANS_TABLES,NO_ZERO_DATE' */ ;
DELIMITER ;;
CREATE PROCEDURE \`p\`() BEGIN
  SET SESSION sql_mode='TRADITIONAL';
END ;;
DELIMITER ;
CREATE PROCEDURE \`q\`() SET SESSION sql_mode='TRADITIONAL';
/*!50003 SET sql_mode              = @saved_sql_mode */ ;
$restore
SET SESSION sql_mode = '';
SET @a = 'SQL_MODE', sql_mode='ANSI_QUOTES' , @b = 2;
SET sql_mode="NO_BACKSLASH_ESCAPES";
SET sql_mode='allow_invalid_dates,NO_AUTO_VALUE_ON_ZERO';
SET sql_mode=@OLD_SQL_MODE;
SET @@GLOBAL.sql_mode='';
DELIMITER \$\$
SET LOCAL sql_mode='PIPES_AS_CONCAT'\$\$
DELIMITER ;
-- end later modes
SQL
    } > "$dump"
    sed -n '/^-- begin later modes$/,/^-- end later modes$/p' "$dump" > "$expected"
    # Line 2 is the header of the second dump; the row holding its text is line 6.
    sed -i -e "2s/NO_AUTO_VALUE_ON_ZERO'/NO_AUTO_VALUE_ON_ZERO$allowed'/" \
        -e "s/^SET SESSION sql_mode = '';\$/SET SESSION sql_mode = 'ALLOW_INVALID_DATES';/" \
        -e "s/sql_mode='ANSI_QUOTES' ,/sql_mode='ANSI_QUOTES$allowed' ,/" \
        -e "s/^SET LOCAL sql_mode='PIPES_AS_CONCAT'/SET LOCAL sql_mode='PIPES_AS_CONCAT$allowed'/" "$expected"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null 2>"$warnings" ||
        fail "a dump made of two dumps must prepare: $(cat "$warnings")"
    grep -Fxq "${save/NO_AUTO_VALUE_ON_ZERO/NO_AUTO_VALUE_ON_ZERO$allowed}" <(head -n 5 "$prepared") ||
        fail 'the header of the first dump must still allow invalid dates'
    sed -n '/^-- begin later modes$/,/^-- end later modes$/p' "$prepared" |
        diff -u "$expected" - || fail 'every literal session mode after the header, and nothing else, must allow invalid dates'
    grep -Fq "('long','$long');" "$prepared" || fail 'the long row before the second header changed'
    [ ! -s "$warnings" ] || fail "a mode assignment after the header must not warn: $(cat "$warnings")"
    import_prepare_dump "$prepared" ktvs_ 7.0.2 /site /site "$prepared.again" token >/dev/null 2>"$warnings" ||
        fail "a prepared dump must prepare again: $(cat "$warnings")"
    sed -n '/^-- begin later modes$/,/^-- end later modes$/p' "$prepared.again" |
        diff -u "$expected" - || fail 'a prepared dump must not change when it is prepared again'

    # A compact dump does not say how it reads a backslash. Read one way,
    # the two assignments below are statements; read the other way, they
    # are text inside a value. The import goes on with their bytes as they
    # were and says so once.
    cat > "$dump" <<'SQL'
CREATE TABLE `ktvs_options` (`variable` varchar(64) PRIMARY KEY, `value` text);
INSERT INTO `ktvs_options` VALUES ('path','C:\');
SET sql_mode='ANSI';
SET sql_mode='';
SQL
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null 2>"$warnings" ||
        fail "an ambiguous mode assignment must not stop the import: $(cat "$warnings")"
    sed -n '/^CREATE TABLE/,$p' "$prepared" | head -n 4 | cmp -s "$dump" - ||
        fail 'an ambiguous mode assignment must stay as it is'
    [ "$(grep -c 'SQL_MODE assignment after the dump header is ambiguous' "$warnings")" = 1 ] && [ "$(wc -l < "$warnings")" = 1 ] ||
        fail "an ambiguous mode assignment must be reported once: $(cat "$warnings")"
    pass 'session modes set after the header allow invalid dates, routine modes and SQL text stay'
}

test_ngram_indexes_keep_their_columns_and_use_the_default_parser() {
    local dump="$TMP_ROOT/ngram.sql" prepared="$TMP_ROOT/prepared-ngram.sql" warnings="$TMP_ROOT/ngram.err"
    cat > "$dump" <<'SQL'
CREATE TABLE `ktvs_options` (`variable` varchar(64) PRIMARY KEY, `value` text);
CREATE TABLE `ktvs_search` (
  `title` text,
  `body` text,
  -- FULLTEXT KEY notes /*!50100 WITH PARSER ngram */
  FULLTEXT KEY `ft_title` (`title`) /*!50100 WITH PARSER `ngram` */,
  FULLTEXT KEY `ft_both` (`title`,`body`) /*!50100 WITH PARSER ngram */ COMMENT 'kept',
  FULLTEXT KEY `other` (`body`) /*!50100 WITH PARSER `other_parser` */,
  FULLTEXT KEY `literal /*!50100 WITH PARSER ngram */` (`body`) COMMENT 'keep /*!50100 WITH PARSER ngram */'
) ENGINE=InnoDB;
INSERT INTO `ktvs_options` VALUES ('sample','/*!50100 WITH PARSER ngram */');
SQL
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null 2>"$warnings"
    grep -Fxq '  FULLTEXT KEY `ft_title` (`title`),' "$prepared" || fail 'the first index and its comma must survive'
    grep -Fxq "  FULLTEXT KEY \`ft_both\` (\`title\`,\`body\`) COMMENT 'kept'," "$prepared" || fail 'the composite index and its comment must survive'
    local marker original
    for marker in 'KEY notes' 'other_parser' 'KEY `literal' "('sample',"; do
        original=$(grep -F "$marker" "$dump")
        grep -Fxq "$original" "$prepared" || fail "import changed a line that should be kept: $original"
    done
    [ "$(grep -ic 'ngram.*default.*parser' "$warnings")" = 1 ] || fail 'the change of parser must be reported once'
    import_prepare_dump "$prepared" ktvs_ 7.0.2 /site /site "$TMP_ROOT/ngram-again.sql" token >/dev/null 2>"$warnings"
    [ ! -s "$warnings" ] || fail 'no warning is due for literal text or another parser'
    pass 'ngram indexes keep their columns and use the default parser'
}

test_ngram_only_changes_index_options() {
    local dump="$TMP_ROOT/ddl.sql" prepared="$TMP_ROOT/prepared-ddl.sql" warnings="$TMP_ROOT/ddl.err"
    local template="$TMP_ROOT/index-forms" expected="$TMP_ROOT/expected-ddl"
    make_dump "$dump.body" yes
    printf "SET SQL_MODE='';\n" > "$dump"
    cat "$dump.body" >> "$dump"
    cat > "$template" <<'SQL'
-- begin index cases
INSERT INTO ktvs_options VALUES ('row','a doubled '' quote and an escaped \';
CREATE TABLE fake (
  FULLTEXT KEY ft (body) /*!50100 WITH PARSER ngram */
);
end');
CREATE TABLE "multi;
CREATE TABLE fake (
  FULLTEXT KEY ft (body) /*!50100 WITH PARSER ngram */
)" (id INT);
CREATE TABLE `multi``line;
CREATE TABLE fake (
  FULLTEXT KEY ft (body) /*!50100 WITH PARSER ngram */
)` (id INT);
/* A block comment;
CREATE TABLE fake (
  FULLTEXT KEY ft (body) WITH PARSER ngram
);
*/
DELIMITER ;;
CREATE PROCEDURE p() BEGIN
  SELECT "start
CREATE TABLE fake (
  FULLTEXT KEY ft (body) /*!50100 WITH PARSER ngram */
);
end";
  CREATE TABLE scratch (body TEXT, FULLTEXT KEY ft (body) WITH PARSER ngram);
END;;
DELIMITER ;
CREATE TABLE db.t (body TEXT, id INT, FULLTEXT INDEX ft (body)@DIRECT@,
  KEY ordinary (id) COMMENT 'WITH PARSER ngram',
  FULLTEXT (body)
@VERSIONED@
  , FULLTEXT KEY adjacent (body) KEY_BLOCK_SIZE=1@ADJACENT@COMMENT 'kept'
);
ALTER TABLE db.t ADD COLUMN more TEXT,
  ADD FULLTEXT INDEX another (more, body)@VERSIONED@,
  ADD FULLTEXT (body)@DIRECT@, ADD FULLTEXT (more) WITH PARSER ngram_other;
SET sql_mode='NO_BACKSLASH_ESCAPES,ANSI_QUOTES';
INSERT INTO ktvs_options VALUES ('backslash','ends in \');
CREATE TABLE "quoted\name" (body TEXT, FULLTEXT INDEX ft (body)@DIRECT@);
-- end index cases
SQL
    sed -e 's|@DIRECT@| WITH PARSER ngram|g' -e 's|@VERSIONED@| /*!50100 WITH PARSER `ngram` */|g' -e 's|@ADJACENT@|/*!50100 WITH PARSER ngram */|g' "$template" >> "$dump"
    sed -e 's/@DIRECT@//g' -e 's/@VERSIONED@//g' -e 's/@ADJACENT@/ /g' \
        -e "s/^SET sql_mode='NO_BACKSLASH_ESCAPES,ANSI_QUOTES';\$/SET sql_mode='NO_BACKSLASH_ESCAPES,ANSI_QUOTES,ALLOW_INVALID_DATES';/" "$template" > "$expected"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null 2>"$warnings"
    sed -n '/^-- begin index cases$/,/^-- end index cases$/p' "$prepared" |
        diff -u "$expected" - || fail 'only real index options and the session mode may change'
    [ "$(grep -cF 'Search results may differ.' "$warnings")" = 1 ] || fail 'one warning is due for all converted indexes'

    make_dump "$dump.body" yes
    printf "SET SQL_MODE='';\n" > "$dump"
    cat "$dump.body" >> "$dump"
    sed -n '/^-- begin index cases$/,/^DELIMITER ;$/p' "$template" >> "$dump"
    import_prepare_dump "$dump" ktvs_ 7.0.2 /site /site "$prepared" token >/dev/null 2>"$warnings"
    [ ! -s "$warnings" ] || fail 'DDL in stored text and routine bodies must not warn'
    pass 'parser clauses change only after the indexed columns in table DDL'
}

test_ngram_modes_and_client_delimiters() {
    local root="$TMP_ROOT/parser-modes" table="CREATE TABLE ktvs_options (variable VARCHAR(64) PRIMARY KEY, value TEXT);"
    local marker='WITH PARSER ngram'
    mkdir -p "$root"
    cat > "$root/path" <<'SQL'
INSERT INTO ktvs_options VALUES ('path','C:\');
INSERT INTO ktvs_options VALUES ('sample',';
CREATE TABLE example (body TEXT, FULLTEXT KEY ft (body) WITH PARSER ngram);
');
SQL
    {
        echo "$table"
        cat "$root/path"
    } > "$root/input"
    if import_prepare_dump "$root/input" ktvs_ 7.0.2 /site /site "$root/out" token > /dev/null 2>"$root/warnings"; then
        fail 'an ambiguous compact dump changed stored DDL'
    fi
    [ ! -e "$root/out" ] || fail 'ambiguous SQL left a staged import'
    grep -Fq 'ambiguous' "$root/warnings" || fail 'an ambiguous compact dump must explain why it stopped'

    {
        echo "$table"
        echo "SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES,ANSI_QUOTES';"
        cat "$root/path"
        cat <<'SQL'
DELIMITER //
CREATE TABLE "table\" (body TEXT, FULLTEXT KEY ft (body) WITH /* choice */ PARSER "ngram")//
ALTER TABLE "table\" ADD FULLTEXT (body) WITH -- before parser
 PARSER # before name
 `ngram`//
DELIMITER $$
CREATE PROCEDURE p() BEGIN
  CREATE TABLE nested (body TEXT, FULLTEXT KEY ft (body) WITH PARSER ngram);
END$$
CREATE TABLE after_p (body TEXT, FULLTEXT KEY ft (body) WITH PARSER ngram)$$
ALTER TABLE after_p ADD FULLTEXT (body) WITH PARSER ngram$$
SET @save=@@SESSION.sql_mode$$
SET SESSION sql_mode=''$$
SET SESSION sql_mode=@save$$
ALTER TABLE after_p ADD FULLTEXT (body) WITH PARSER "ngram"$$
SET SESSION sql_mode=''$$
DELIMITER ;
CREATE TABLE normal (body TEXT, FULLTEXT KEY ft (body) WITH PARSER "ngram");
SQL
    } > "$root/input"
    import_prepare_dump "$root/input" ktvs_ 7.0.2 /site /site "$root/out" token > /dev/null 2>"$root/warnings" || fail 'known SQL modes must prepare'
    sed -n '/^INSERT INTO ktvs_options VALUES (.*path/,/^DELIMITER \/\//{ /^DELIMITER/d; p; }' "$root/out" |
        cmp "$root/path" - || fail 'the stored DDL or backslash path changed'
    grep -Fxq 'CREATE TABLE "table\" (body TEXT, FULLTEXT KEY ft (body))//' "$root/out" || fail 'ANSI identifier or commented parser option'
    grep -Fxq 'ALTER TABLE "table\" ADD FULLTEXT (body)//' "$root/out" || fail 'line comments between parser keywords'
    grep -Fxq "  CREATE TABLE nested (body TEXT, FULLTEXT KEY ft (body) $marker);" "$root/out" || fail 'procedure DDL changed'
    grep -Fxq 'CREATE TABLE after_p (body TEXT, FULLTEXT KEY ft (body))$$' "$root/out" || fail 'custom delimiter following a routine'
    [ "$(grep -Fxc 'ALTER TABLE after_p ADD FULLTEXT (body)$$' "$root/out")" = 2 ] || fail 'saved mode or delimiter after the parser name'
    grep -Fxq 'CREATE TABLE normal (body TEXT, FULLTEXT KEY ft (body) WITH PARSER "ngram");' "$root/out" || fail 'double-quoted string consumed as an identifier'
    [ "$(grep -cF 'Search results may differ.' "$root/warnings")" = 1 ] || fail 'converted indexes must warn once'
    pass 'client delimiters, SQL modes and compact ambiguity protect stored SQL'
}

test_executable_comment_bounds() {
    local dir="$TMP_ROOT/comment-bounds" mode
    mkdir "$dir"
    for mode in compact within_limit agreed explicit; do
        perl - "$mode" > "$dir/input" <<'PERL'
use strict;
use warnings;
my $mode = shift;
my $ddl = 'CREATE TABLE ft (body TEXT, FULLTEXT (body) WITH PARSER ngram);';
my $head = $mode eq 'explicit' ? "SET SQL_MODE='';\n" : '';
# Release an input chunk before the executable comment. Put the star and
# slash of its first lexical terminator on opposite sides of a later refill.
$head .= '-- ' . ('p' x 65536) . "\nSELECT 1;\n";
$head .= "/*!50100 SELECT ";
# Two escaped quotes split one token in the other mode, then both
# readings enter the long literal at the same byte.
$head .= "'a\\'b\\'c', " if $mode eq 'within_limit' || $mode eq 'explicit';
$head .= $mode eq 'compact' ? "'it\\'s' " : "'";
my $fill = $mode eq 'compact' ? ' ' : 'x';
print $head, $fill x (20 * 65536 - 1 - length($head)), '*/';
if ($mode eq 'compact') {
    # Only the speculative reading sees the final quote as closing a string.
    # Its apparent terminator ends one byte beyond the lookahead budget.
    my $tail = ";\n$ddl\n-- ";
    print $tail, 'x' x ((1 << 20) + 1 - length($tail) - 4), "' */\n";
} else {
    # SQL-looking bytes inside the literal must survive up to the budget,
    # and past it under an explicit mode or when all readings agree.
    my $tail = "; $ddl ";
    my $distance = (1 << 20) + ($mode eq 'within_limit' ? 0 : 65536);
    print $tail, 'x' x ($distance - length($tail) - 4), "' */;\n$ddl\n";
}
PERL
        perl "$REPO_ROOT/docker/lib/prepare-dump.pl" < "$dir/input" > "$dir/out" 2>"$dir/err" ||
            fail "executable comment scan failed for $mode"
        grep -Fxq 'CREATE TABLE ft (body TEXT, FULLTEXT (body));' "$dir/out" ||
            fail "the real ngram index following the $mode comment was hidden"
        if [ "$mode" != compact ]; then
            grep -aF '/*!50100 SELECT' "$dir/input" | cmp - <(grep -aF '/*!50100 SELECT' "$dir/out") ||
                fail "the $mode executable comment changed inside its literal"
        fi
    done
    pass 'executable comments bound inherited quoting from the first terminator across refills'
}

test_executable_comment_bounds
test_ngram_modes_and_client_delimiters
test_ngram_only_changes_index_options
test_ngram_indexes_keep_their_columns_and_use_the_default_parser
test_sql_import_checks_perl_before_confirmation
test_a_repeated_import_reclaims_a_killed_native_preparation
test_dump_mode_preserves_invalid_dates_and_zero_ids
test_dump_mode_allows_invalid_dates_after_the_header
test_php_config_values_are_read_as_kvs_writes_them
test_php_config_values_are_the_ones_php_ends_up_with
test_site_validation_accepts_a_kvs_site_and_refuses_the_rest
test_archive_version_is_read_from_the_zip
test_dump_inspection_counts_tables_and_finds_the_markers
test_a_dump_of_several_databases_is_refused
test_an_old_rsync_on_the_old_server_runs_one_stream
test_prepared_dump_loads_into_the_container_database
test_a_dump_that_creates_tables_if_missing_is_accepted
test_definer_text_in_row_data_is_kept_on_every_line
test_the_definer_of_a_role_is_dropped
test_drop_database_never_reaches_the_replay
test_sql_escaping_survives_quotes_and_like_wildcards
test_a_trailing_slash_in_project_path_still_moves_the_server_paths
test_site_placement_copies_once_and_refuses_a_used_directory
test_free_space_check_uses_the_nearest_existing_parent
test_free_space_check_counts_what_a_resumed_copy_still_needs
test_setup_and_init_are_wired_for_imports
test_source_domain_persistence_errors_stop_import
test_cached_dump_inspection_preserves_output
test_dump_preparation_stops_after_a_decompression_failure
test_inspection_names_a_failed_awk
test_corrupt_or_truncated_compressed_dumps_are_refused
test_the_staged_dump_is_readable_by_the_database_group_only
test_a_repeated_in_place_import_still_moves_the_old_server_paths
test_the_setup_says_when_imported_events_do_not_run
test_view_bodies_lose_the_old_database_name

echo "All $TESTS_RUN import tests passed."
