#!/bin/bash
# What kvs-export.sh reads on the old server before it writes anything:
# configuration files edited by hand, the search for the site, the paths
# named on the command line, the links and the files it cannot read. The
# tools are the ones of this machine, the database clients are stubs.
# shellcheck disable=SC2016  # Fixture content holds literal dollar signs.
set -uo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
EXPORT_SCRIPT="$ROOT_DIR/kvs-export.sh"
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/kvs-export-detection.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
OUT="$TEST_DIR/out" ERR="$TEST_DIR/err"
export CLIENT_LOG="$TEST_DIR/client.log"
export TMPDIR="$TEST_DIR" KVS_EXPORT_EXTRA_PATH="" KVS_EXPORT_NGINX_BIN="$TEST_DIR/none" KVS_EXPORT_NGINX_ROOT="$TEST_DIR/none"

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/mariadb" <<'SH'
#!/bin/bash
printf 'password=[%s]' "${MYSQL_PWD-}" >> "$CLIENT_LOG"
printf ' [%s]' "$@" >> "$CLIENT_LOG"
echo >> "$CLIENT_LOG"
case "$*" in
    *VERSION\(\)*character_sets*) printf '11.8.2-MariaDB\t180\t12\t0\t1\t0\n' ;;
    *information_schema.routines*) printf '0\t0\n' ;;
    *admin_servers*) printf '%b' "${STUB_SERVERS:-}" ;;
esac
SH
cat > "$TEST_DIR/bin/mariadb-dump" <<'SH'
#!/bin/bash
case "$*" in *--help*) echo ' --gtid '; exit 0 ;; esac
printf -- '-- dump\n-- Dump completed\n'
SH
chmod +x "$TEST_DIR/bin/mariadb" "$TEST_DIR/bin/mariadb-dump"

# make_site <directory>: a small KVS site.
make_site() {
    mkdir -p "$1/admin/include" "$1/contents/videos"
    printf '%s\n' '<?php' "\$config['project_path']=\"$1\";" '$config['"'project_url'"']="https://www.example.com";' \
        '$config['"'tables_prefix'"']="ktvs_";' > "$1/admin/include/setup.php"
    printf '%s\n' '<?php' '$config['"'project_version'"'] = "7.0.2";' > "$1/admin/include/version.php"
    write_setup_db "$1" "'localhost'" "'S3cret'"
    echo video > "$1/contents/videos/1.mp4"
}

# write_setup_db <site> <host as PHP writes it> <password as PHP writes it>
write_setup_db() {
    printf '%s\n' '<?php' "define('DB_HOST',$2);" "define('DB_LOGIN','kvs');" "define('DB_PASS',$3);" \
        "define('DB_DEVICE','oldsite');" > "$1/admin/include/setup_db.php"
}

# run_export [arguments...]: OUT, ERR and the status of the exporter.
run_export() {
    : > "$CLIENT_LOG"
    PATH="$TEST_DIR/bin:$PATH" "$BASH" "$EXPORT_SCRIPT" "$@" > "$OUT" 2> "$ERR" < /dev/null
}

# value <key>: the value of a line of the report.
value() { LC_ALL=C sed -n "s/^$1=//p" "$OUT"; }

# is <key> <expected> <what was read>
is() { [ "$(value "$1")" = "$2" ] || fail "$3: $1 must be '$2', got '$(value "$1")'"; }

# A comment in the encoding of an old site (Latin-1, Windows-1251) after a
# value: sed stopped at the first byte that is no UTF-8 and glued the rest
# of the comment to the value.
test_comments_in_another_encoding_leave_the_values_alone() {
    local site="$TEST_DIR/encoding" locale

    locale=$(locale -a 2>/dev/null | sed -n '/^\(C\|en_US\)\.utf-\{0,1\}8$/I{p;q;}')
    [ -n "$locale" ] || { echo 'SKIP: no UTF-8 locale'; return 0; }
    make_site "$site"
    printf '<?php\n$config["project_path"]="/srv/site"; // param\350tre\n$config["project_url"]="https://www.example.com"; // \357\360\356\n$config["tables_prefix"]="ktvs_"; # pr\351fixe\n' \
        > "$site/admin/include/setup.php"
    LC_ALL=$locale run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
    is project_path /srv/site "a comment in Latin-1"
    is domain example.com "a comment in Windows-1251"
    is tables_prefix ktvs_ "a comment in Latin-1"
    pass 'comments in another encoding leave the values of setup.php alone'
}

# An owner who changed setup.php by hand: the former values stay above in a
# block comment, or are set again below, and a test host has its own. The
# setup rewrites the paths of the storage servers from project_path, so a
# stale one left every video of the new site behind the old path.
test_setup_php_gives_the_values_php_ends_up_with() {
    local site="$TEST_DIR/values" key wanted

    make_site "$site"
    cat > "$site/admin/include/setup.php" <<'PHP'
<?php
/* former server
$config['project_path']="/old/commented";
$config['project_url']="https://old.example.net";
*/
$config['project_path']="/old/replaced";
$config['project_path']='/srv/it\'s here'; // moved, was "/old"
$config["project_url"] = "https://www.example.com";
if ($_SERVER['HTTP_HOST']=='dev.example.net') {
    $config['project_url']="https://dev.example.net";
}
$config['tables_prefix']="ktvs_"; $config['tables_prefix_multi']="ktvs_";
PHP
    run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
    is project_path "/srv/it's here" "a value set twice"
    is project_url https://www.example.com "a value commented out above, another for a test host below"
    is tables_prefix_multi ktvs_ "a second value on the line"

    # Computed by PHP: said to be unknown, never cut at its first string.
    for key in project_path project_url; do
        wanted=$(value "$key")
        [ -n "$wanted" ] || fail "$key must have a value first"
        printf '%s\n' "\$config['$key']=\"/srv/\".basename(__DIR__);" >> "$site/admin/include/setup.php"
        run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
        is "$key" '' "a computed value"
    done
    pass 'setup.php gives the values PHP ends up with'
}

# The JSON report gave an empty message for a setup_db.php it refuses.
test_json_says_why_setup_db_is_refused() {
    local site="$TEST_DIR/json-reason"

    make_site "$site"
    write_setup_db "$site" "'localhost'" '"Qz9Kq$word"'
    run_export detect --json --no-size "$site" && fail 'a password PHP would expand must be refused'
    grep -q '"code":"inspection_failed","message":"[^"]*setup_db.php: the double quoted value of DB_PASS' "$OUT" ||
        fail "the JSON report must say why: $(cat "$OUT")"
    grep -q Qz9Kq "$OUT" "$ERR" && fail 'the reason must not show the password'
    pass 'the JSON report says why setup_db.php is refused'
}

# A DB_HOST the exporter could not read became the local server (or the
# first part of a joined string), and the export carried whatever database
# answered there under the same name.
test_a_computed_database_setting_never_reaches_another_database() {
    local site="$TEST_DIR/computed" line status

    make_site "$site"
    for line in "define('DB_HOST', getenv('KVS_DB_HOST') ?: 'db1.example.com');" "define('DB_HOST', 'db1' . '.example.com');" \
        'define("DB_HOST", $host);' "const DB_HOST = 'db1.example.com';" "require '/etc/kvs-db.php';" \
        "if (PHP_OS=='x') { define('DB_HOST','localhost'); } else { define('DB_HOST','db1.example.com'); }"; do
        printf '%s\n' '<?php' "$line" "define('DB_LOGIN','kvs');" "define('DB_PASS','S3cret');" "define('DB_DEVICE','oldsite');" \
            > "$site/admin/include/setup_db.php"
        run_export detect --no-size "$site" || fail "detect must still report the files for $line: $(cat "$ERR")"
        [ ! -s "$CLIENT_LOG" ] || fail "no database may be read for $line: $(cat "$CLIENT_LOG")"
        is db_ok no "$line"
        grep -q "^db_error=.*computes DB_HOST in .*setup_db.php" "$OUT" || fail "the reason must name the setting: $(value db_error)"
        status=0
        run_export dump "$site" || status=$?
        [ "$status" -eq 3 ] && [ ! -s "$OUT" ] || fail "no dump may come out for $line, got $status"
    done

    # Plain values in less usual forms still connect.
    for line in "'S3cret'|S3cret" '123456|123456' "'S3cret', true|S3cret"; do
        write_setup_db "$site" "'db1.example.com'" "${line%|*}"
        run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
        is db_ok yes "$line"
        grep -Fq "password=[${line#*|}]" "$CLIENT_LOG" || fail "the password of $line: $(cat "$CLIENT_LOG")"
    done
    printf '%s\n' "if (!defined('DB_HOST')) define('DB_HOST','localhost');" >> "$site/admin/include/setup_db.php"
    run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
    is db_host db1.example.com 'a default behind the definition'
    is db_ok yes 'a default behind the definition'
    pass 'a database setting PHP computes never leads to another database'
}

# A dollar sign no name follows and a backslash before a plain character
# are themselves in a double quoted PHP string: the site works with such a
# password, and the export refused to read it.
test_double_quoted_values_keep_what_php_keeps() {
    local site="$TEST_DIR/quoted" line

    make_site "$site"
    for line in '"Qz9$"|Qz9$' '"a$1b$ c"|a$1b$ c' '"5\%\d{x}"|5\%\d{x}' '"\$a\\\"b"|$a\"b' $'"p\303\251$-"|p\303\251$-'; do
        write_setup_db "$site" "'localhost'" "${line%|*}"
        run_export detect --no-size "$site" || fail "the password ${line%|*} must be read: $(cat "$ERR")"
        grep -Fq "password=[${line#*|}]" "$CLIENT_LOG" || fail "the password ${line%|*}: $(head -n 1 "$CLIENT_LOG")"
    done
    for line in '"a$b"' '"a$_"' '"a{$b}"' '"a${b}"' '"a\tb"' '"a\101"' $'"a$\303\251"'; do
        write_setup_db "$site" "'localhost'" "$line"
        run_export detect --no-size "$site" && fail "a password PHP expands must be refused: $line"
        [ ! -s "$CLIENT_LOG" ] || fail "no client may run with a guess for $line"
    done
    pass 'a double quoted value keeps what PHP keeps'
}

# entry <path>: "kind|state" of an entry of the report.
entry() { sed -n "s#^entry_[0-9]*=$1|[^|]*|##p" "$OUT"; }

# contents on a network mount, wanted, but not its sources: the exclusion
# was dropped for the wider inclusion, and the sources were copied.
test_an_exclusion_inside_an_included_path_holds() {
    local site="$TEST_DIR/nested"

    make_site "$site"
    mkdir -p "$site/contents/videos_sources" "$site/.well-known/keep" "$site/backup/old"
    echo source > "$site/contents/videos_sources/1.mp4"
    run_export archive -y --no-size --include contents --exclude contents/videos_sources -o "$TEST_DIR/nested.tar" "$site" ||
        fail "the archive must be written: $(cat "$ERR")"
    tar -tf "$TEST_DIR/nested.tar" > "$OUT"
    grep -q '^www/contents/videos/1.mp4$' "$OUT" || fail 'the included directory must travel'
    grep -q '^www/contents/videos_sources' "$OUT" && fail 'a path named with --exclude must stay behind'
    run_export detect --no-size --exclude contents/videos --include contents/videos "$site" || fail "detect must succeed: $(cat "$ERR")"
    [ "$(entry contents/videos)" = 'kvs|copied' ] || fail "the same path in both lists travels, as before: $(entry contents/videos)"
    pass 'an exclusion inside an included path holds'
}

# The reverse: a path included below one that stays behind was reported
# "copied" while the whole directory was left out.
test_an_inclusion_below_an_excluded_path_is_not_called_copied() {
    local site="$TEST_DIR/below"

    make_site "$site"
    run_export detect --no-size --exclude contents --include contents/videos "$site" || fail "detect must succeed: $(cat "$ERR")"
    grep -q '^exclude_1=/contents$' "$OUT" || fail "contents must stay behind: $(cat "$OUT")"
    [ "$(entry contents/videos)" = 'kvs|excluded' ] || fail "what stays behind must not be called copied: $(entry contents/videos)"
    grep -q '^WARNING: --include contents/videos: contents stays behind' "$ERR" || fail "the unused inclusion must be named: $(cat "$ERR")"
    run_export detect --no-size --exclude contents --exclude contents/videos "$site" || fail "detect must succeed: $(cat "$ERR")"
    grep -q WARNING "$ERR" && fail "exclusions alone are no reason to warn: $(cat "$ERR")"
    pass 'an inclusion below an excluded path is not called copied'
}

# /var/www moved to a larger disk behind a link: find does not enter a
# starting point that is a link, and no site was found there.
test_a_search_root_that_is_a_link_is_followed() {
    local disk="$TEST_DIR/disk" root

    make_site "$disk/contents/www/example.com"
    ln -s "$disk/contents/www" "$TEST_DIR/var-www"
    for root in "$TEST_DIR/var-www" "$disk/contents" "$TEST_DIR/var-www:$disk/contents"; do
        KVS_EXPORT_SEARCH_ROOTS=$root run_export detect --no-size || fail "the site under $root must be found once: $(cat "$ERR")"
        is site_dir "$disk/contents/www/example.com" "$root"
    done
    pass 'a search root that is a link is followed'
}

# A disk with a bad sector: read() returns the bytes before it, then fails.
# GNU tar says that the file shrank, completes it with zeros and exits 1 as
# for a file a live site changed, and the archive was published.
test_a_file_the_disk_cannot_read_fails_the_archive() {
    local site="$TEST_DIR/bad-disk" archive="$TEST_DIR/bad-disk.tar" name=$'a: b\\n\303\251.damaged' locale status=0

    command -v cc > /dev/null 2>&1 || { echo 'SKIP: no C compiler to play a disk with a bad sector'; return 0; }
    cat > "$TEST_DIR/eio.c" <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

ssize_t read(int fd, void *buffer, size_t count) {
    static ssize_t (*real_read)(int, void *, size_t);
    char link[64], path[4096];
    ssize_t length;
    off_t offset;

    if (!real_read) real_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    length = readlink(link, path, sizeof(path) - 1);
    if (length > 8 && memcmp(path + length - 8, ".damaged", 8) == 0) {
        offset = lseek(fd, 0, SEEK_CUR);
        if (offset >= 20500) { errno = EIO; return -1; }
        if (offset + (off_t)count > 20500) count = 20500 - offset;
    }
    return real_read(fd, buffer, count);
}

/* A cat that splices falls back to read(). */
ssize_t splice(int in, off_t *in_offset, int out, off_t *out_offset, size_t count, unsigned int flags) {
    (void)in; (void)in_offset; (void)out; (void)out_offset; (void)count; (void)flags;
    errno = EINVAL;
    return -1;
}
C
    cc -shared -fPIC -o "$TEST_DIR/eio.so" "$TEST_DIR/eio.c" -ldl || fail 'the read() of a bad sector does not build'
    make_site "$site"
    head -c 100000 /dev/urandom > "$site/contents/videos/$name"
    for locale in C "$(locale -a 2>/dev/null | sed -n '/^fr_[A-Z]*\.utf-\{0,1\}8$/I{p;q;}')"; do
        [ -n "$locale" ] || continue
        status=0
        LC_ALL=$locale LD_PRELOAD="$TEST_DIR/eio.so" run_export archive -y --no-size -o "$archive" "$site" || status=$?
        grep -q 'damaged: File shrank by' "$ERR" || fail "tar must take the bad sector for a file that shrank: $(cat "$ERR")"
        [ "$status" -eq 1 ] || fail "a file completed with zeros must fail the archive, got $status: $(cat "$ERR")"
        [ ! -e "$archive" ] || fail 'an archive with a file completed with zeros must not be published'
        grep -q '^ERROR: this server cannot read these files .*\.damaged; ' "$ERR" || fail "the file must be named: $(cat "$ERR")"
    done
    pass 'a file the disk cannot read to its end fails the archive'
}

# contents on a second disk, its albums on a third one that is not mounted:
# only the links of the site itself were looked at, and the archive came out
# without the albums, under a warning.
test_a_link_to_nothing_on_the_contents_disk_stops_the_archive() {
    local site="$TEST_DIR/disks" archive="$TEST_DIR/disks.tar" status=0

    make_site "$site"
    mkdir -p "$TEST_DIR/disk2" "$TEST_DIR/disk3"
    mv "$site/contents" "$TEST_DIR/disk2/contents"
    ln -s "$TEST_DIR/disk2/contents" "$site/contents"
    ln -s "$TEST_DIR/disk3/albums" "$TEST_DIR/disk2/contents/albums"
    run_export archive -y --no-size -o "$archive" --follow-external-links "$site" || status=$?
    [ "$status" -eq 1 ] && [ ! -e "$archive" ] || fail "a link to nothing on the contents disk must stop the archive, got $status: $(cat "$ERR")"
    grep -Fq "contents/albums -> $TEST_DIR/disk3/albums" "$ERR" || fail "the link must be named: $(cat "$ERR")"
    grep -q Dumping "$ERR" && fail 'the refusal must come before the dump'
    run_export archive -y --no-size -o "$archive" --follow-external-links --exclude contents/albums "$site" ||
        fail "a link left behind on purpose must not stop the archive: $(cat "$ERR")"
    mkdir "$TEST_DIR/disk3/albums"
    run_export archive -y --no-size -o "$archive" --follow-external-links "$site" || fail "a mounted disk must be archived: $(cat "$ERR")"
    pass 'a link to nothing on the contents disk stops the archive'
}

# A limit written with a leading zero was taken, then broke the lines that
# give a duration: bash reads 090 as an octal number.
test_a_time_limit_with_a_leading_zero_is_a_decimal_number() {
    local site="$TEST_DIR/limit"

    make_site "$site"
    run_export detect --size-timeout 090 "$site" || fail "detect must succeed: $(cat "$ERR")"
    grep -Fq 'for at most 1m30s' "$ERR" || fail "090 seconds must be 1m30s: $(cat "$ERR")"
    grep -Fq 'value too great' "$ERR" && fail "no shell error must show: $(cat "$ERR")"
    pass 'a time limit with a leading zero is a decimal number'
}

# project_path with a final slash, for a site reached through a link: its own
# storage was reported out of the site, although the import moves its path.
test_a_final_slash_in_project_path_keeps_the_storage_inside() {
    local site="$TEST_DIR/slash" www="$TEST_DIR/www"

    make_site "$site"
    ln -s "$site" "$www"
    printf '%s\n' "\$config['project_path']=\"$www/\";" >> "$site/admin/include/setup.php"
    STUB_SERVERS="Local\t$www/contents/videos\t0\thttps://www.example.com/contents/videos\nOther\t${www}2/videos\t0\thttps://www.example.com/v2\n" \
        run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
    grep -Fq "Local|$www/contents/videos|0|inside|" "$OUT" || fail "the storage of the site must be inside: $(grep Local "$OUT")"
    grep -Fq "Other|${www}2/videos|0|outside|" "$OUT" || fail "a neighbouring directory must stay outside: $(grep Other "$OUT")"
    pass 'a final slash in project_path keeps the storage inside'
}

# The backup plugin of KVS can keep its archives out of the site, as the
# Docker stack of kvs-install makes it do: nothing said that they stay on the
# old server.
test_backups_out_of_the_site_are_named() {
    local site="$TEST_DIR/backups" folder settings

    make_site "$site"
    settings="$site/admin/data/plugins/backup"
    mkdir -p "$settings" "$TEST_DIR/kvs archives é" "$TEST_DIR/no-archive"
    echo sql > "$TEST_DIR/kvs archives é/1.tar.gz"
    write_backup_folder() {
        printf 'a:2:{s:18:"auto_backup_weekly";i:1;s:13:"backup_folder";s:%s:"%s";}' "$(printf '%s' "$1" | wc -c | tr -d ' ')" "$1" \
            > "$settings/data.dat"
    }
    for folder in "$TEST_DIR/kvs archives é" /var/lib/kvs-backups/0123456789abcdef0123456789abcdef; do
        write_backup_folder "$folder"
        run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
        grep -q 'WARNING: .*backup plugin .*do not travel' "$ERR" || fail "archives in $folder must be named: $(cat "$ERR")"
        run_export --dump-only -y -o "$TEST_DIR/backups.sql.gz" --gzip "$site" || fail "the dump must succeed: $(cat "$ERR")"
        grep -q 'backup plugin' "$ERR" && fail 'a dump alone carries no file, the archives are no news'
    done
    grep -Fq 'kvs-backups volume' <(run_export detect --no-size "$site"; cat "$ERR") || fail "the volume must be named: $(cat "$ERR")"
    for folder in "$site/admin/data/backup" "$TEST_DIR/no-archive/" /PATH/admin/data/backup admin/data/backup ''; do
        write_backup_folder "$folder"
        run_export detect --no-size "$site" || fail "detect must succeed: $(cat "$ERR")"
        grep -q 'backup plugin' "$ERR" && fail "nothing stays behind with '$folder': $(cat "$ERR")"
    done
    printf 'a:1:{s:13:"backup_folder";s:9999:"/x' > "$settings/data.dat"
    run_export detect --no-size "$site" || fail "damaged settings must not stop the report: $(cat "$ERR")"
    pass 'the archives of the backup plugin out of the site are named'
}

test_comments_in_another_encoding_leave_the_values_alone
test_setup_php_gives_the_values_php_ends_up_with
test_json_says_why_setup_db_is_refused
test_a_computed_database_setting_never_reaches_another_database
test_double_quoted_values_keep_what_php_keeps
test_an_exclusion_inside_an_included_path_holds
test_an_inclusion_below_an_excluded_path_is_not_called_copied
test_a_search_root_that_is_a_link_is_followed
test_a_file_the_disk_cannot_read_fails_the_archive
test_a_link_to_nothing_on_the_contents_disk_stops_the_archive
test_a_time_limit_with_a_leading_zero_is_a_decimal_number
test_a_final_slash_in_project_path_keeps_the_storage_inside
test_backups_out_of_the_site_are_named
