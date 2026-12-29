#!/bin/bash
# The init image sets no locale. Its MariaDB client then talks latin1: a
# table named with an accent was not found, and an accented value came back
# in another encoding than the one KVS reads.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d /tmp/kvs-init-charset.XXXXXX)

cleanup() {
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

export DOMAIN=example.com MARIADB_PASSWORD=test-only TEST_STATE="$TEST_DIR"
SITE="$TEST_DIR/www"
mkdir -p "$TEST_DIR/bin" "$SITE/admin/include" "$SITE/admin/data/system"
printf '%s\n' '<?php' "\$config['tables_prefix']='café_';" > "$SITE/admin/include/setup.php"
printf '{"admins":[{"id":"1","hash":"old"}]}' > "$SITE/admin/data/system/ap.dat"

# A server whose tables start with café_ and whose admin is éric, behind a
# client that converts from and to latin1 unless told otherwise, as the real
# one does without a locale.
cat > "$TEST_DIR/bin/mariadb" <<'MOCK'
#!/bin/bash
charset=latin1
query=''
while [ $# -gt 0 ]; do
    case "$1" in
        --default-character-set=*) charset=${1#*=} ;;
        -e) query=$2; shift ;;
    esac
    shift
done
[ -n "$query" ] || query=$(cat)
if [ "$charset" = latin1 ]; then
    query=$(printf '%s' "$query" | iconv -f latin1 -t utf-8)
fi
case "$query" in
    *information_schema.tables*) answer=2 ;;
    *'`café_options`'*INITIAL_VERSION*) answer=7.0.2 ;;
    *'SELECT login FROM café_admin_users'*) answer=éric ;;
    *'UPDATE café_admin_users SET pass='*) : > "$TEST_STATE/password-set"; exit 0 ;;
    *'COUNT(*) FROM café_admin_users'*) answer=0 ;;
    *'INSERT INTO café_settings'*) : > "$TEST_STATE/settings-written"; exit 0 ;;
    *) echo "ERROR 1146 (42S02): Table doesn't exist" >&2; exit 1 ;;
esac
if [ "$charset" = latin1 ]; then
    printf '%s\n' "$answer" | iconv -f utf-8 -t latin1
else
    printf '%s\n' "$answer"
fi
MOCK
chmod +x "$TEST_DIR/bin/mariadb"

run_step() {
    sed "s|source /init/lib/common.sh|source '$ROOT_DIR/docker/init/lib/common.sh'; KVS_PATH='$SITE'|" \
        "$ROOT_DIR/docker/init/docker-entrypoint.d/$1" > "$TEST_DIR/step.sh"
    env -u LANG -u LC_CTYPE LC_ALL=C PATH="$TEST_DIR/bin:$PATH" \
        bash "$TEST_DIR/step.sh" > "$TEST_DIR/output" 2>&1
}

run_step 30-import-database.sh ||
    fail "a site in place with an accented prefix was refused ($(tail -n 2 "$TEST_DIR/output"))"
grep -Fq 'INITIAL_VERSION=7.0.2' "$TEST_DIR/output" ||
    fail "the tables of the site were not recognized"

password=test-only-admin-password-32-chars
KVS_ADMIN_PASSWORD=$password run_step 35-harden-admin-users.sh ||
    fail "the admin step stopped ($(tail -n 2 "$TEST_DIR/output"))"
[ -f "$TEST_DIR/password-set" ] || fail "the admin password was not replaced"
hash=$(printf '%s' "$password" | md5sum | cut -c1-32)
hash=$(printf 'pass:%s' "$hash" | md5sum | cut -c1-32)
expected=$(printf 'éric%s' "$hash" | md5sum | cut -c1-20)
grep -Fq "\"$expected\"" "$SITE/admin/data/system/ap.dat" ||
    fail "the login list does not hold the fingerprint of the accented login"

run_step 70-system-settings.sh || fail "the system settings step stopped"
[ -f "$TEST_DIR/settings-written" ] || fail "the system settings were not written"

echo "Init database charset tests passed"
