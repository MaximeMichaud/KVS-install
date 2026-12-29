#!/bin/bash
# The External Search plugin of KVS can call an engine the owner runs. With
# Manticore off, the init clears the settings an imported site or this stack
# left there. Run again on the site in place, it must not take those of the
# owner, nor the search script of the owner in the web root.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d -t kvs-init-search.XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

site="$TEST_DIR/site"
settings="$site/admin/data/plugins/external_search/data.dat"
script="$site/kvs_manticore_search_videos.php"
mkdir -p "$site/admin/include" "${settings%/*}" "$TEST_DIR/api"
{
    cat "$ROOT_DIR/docker/init/lib/common.sh"
    # shellcheck disable=SC2016  # Each step expands it.
    printf 'KVS_PATH=%q\nKVS_INIT_RUN_DIR=$TEST_RUN_DIR\n' "$site"
} > "$TEST_DIR/common.sh"
for step in 10-config-php 80-manticore; do
    sed "s|source /init/lib/common.sh|source $TEST_DIR/common.sh|" \
        "$ROOT_DIR/docker/init/docker-entrypoint.d/$step.sh" > "$TEST_DIR/$step.sh"
done

# The order of init-kvs.sh, which starts each run with its own directory.
run_init() {
    new_run
    run_step 10-config-php
    run_step 80-manticore
}
new_run() {
    TEST_RUN_DIR=$(mktemp -u "$TEST_DIR/run.XXXXXX")
    export TEST_RUN_DIR
}
run_step() {
    DOMAIN=example.com MARIADB_PASSWORD=local-test ENABLE_MANTICORE=false MANTICORE_API_DIR="$TEST_DIR/api" \
        bash "$TEST_DIR/$1.sh" > "$TEST_DIR/$1.log" 2>&1 || fail "$1 failed: $(cat "$TEST_DIR/$1.log")"
}
use_engine() {
    printf 'a:2:{s:22:"enable_external_search";i:1;s:8:"api_call";s:%s:"%s";}' "${#1}" "$1" > "$settings"
    cp "$settings" "$TEST_DIR/expected"
    echo '<?php // search' > "$script"
}
set_path() {
    printf "<?php\n\$config['project_path']=\"%s\";\n\$config['project_url']=\"https://example.com\";\n" "$1" \
        > "$site/admin/include/setup.php"
}

# An imported site calls the engine of its old server, as announced.
set_path /home/old/www
use_engine "http://search.example.net/kvs_sphinx.php?query=%QUERY%"
run_init
[ ! -e "$settings" ] || fail "an import must fall back to the search of KVS"
[ ! -e "$script" ] || fail "an import must drop the old search script"

# The same import, stopped once setup.php names the new directory: the next
# run finds a site in place, whose engine is still the one of the old server.
set_path /home/old/www
use_engine "http://search.example.net/kvs_sphinx.php?query=%QUERY%"
new_run
run_step 10-config-php
run_init
[ ! -e "$settings" ] || fail "an import run again must fall back to the search of KVS"
[ ! -e "$script" ] || fail "an import run again must drop the old search script"

# The owner then sets an engine, and setup runs again.
use_engine "https://example.com/kvs_manticore_search_videos.php?query=%QUERY%"
run_init
cmp -s "$settings" "$TEST_DIR/expected" || fail "a second run removed the search settings of the owner"
[ -f "$script" ] || fail "a second run removed the search script of the owner"
grep -Fq "External Search settings kept" "$TEST_DIR/80-manticore.log" || fail "the kept settings must be announced"

# What this stack wrote goes, the address of its first releases included.
for address in http://manticore-api:8080 http://manticore-api; do
    use_engine "$address/kvs_manticore_search_videos.php?query=%QUERY%"
    run_init
    [ ! -e "$settings" ] || fail "the settings for $address must go with Manticore"
    [ ! -e "$script" ] || fail "the script of an earlier release must go with Manticore"
done

# reconfigure.sh --manticore disable runs the step alone and asks for the
# search of KVS.
use_engine "http://search.example.net/kvs_sphinx.php?query=%QUERY%"
new_run
run_step 80-manticore
[ ! -e "$settings" ] || fail "an explicit disable must return to the search of KVS"

echo "PASS: the init keeps the External Search settings of the owner"
