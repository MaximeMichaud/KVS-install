#!/bin/bash
# Later passes of an import from the old server. A site directory that
# already holds an earlier pass from the same old server is not measured
# again by the exporter, on any pass. IMPORT_FILES_ONLY=yes is a pass that
# brings the site files up to date and stops there: no dump is received;
# the database, its volume, a dump an earlier run staged, .env and the
# containers stay as they are; and the pass never vouches for a dump it
# did not receive.
# shellcheck disable=SC2034,SC2329,SC2030,SC2031,SC2016
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SETUP="$ROOT_DIR/docker/setup.sh"
TEST_DIR=$(mktemp -d /tmp/kvs-later-passes.XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/host-validation.sh"
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/import.sh"
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/native-import.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
pass() { passed=$((passed + 1)); echo "ok $passed - $*"; }
# provided <output>: the code under test called no function the test
# neither extracted nor stubbed.
provided() {
    if grep -F 'command not found' "$1"; then fail 'a function the test does not provide was called'; fi
}

# This suite reads setup.sh through fixed lines: the limits of the blocks
# it runs and the order of the steps of the main flow. When one of them is
# reworded or moved away, the suite says which one, instead of ending on
# the status of a pipeline, extracting nothing or running half a block.
# setup_line <first|last> <ERE>: the number of the first or last line of
# setup.sh the pattern matches.
setup_line() {
    local lines
    lines=$(grep -En -- "$2" "$SETUP" | cut -d: -f1) || true
    [ -n "$lines" ] || fail "setup.sh no longer has a line this suite reads: $2"
    if [ "$1" = first ]; then head -n 1; else tail -n 1; fi <<< "$lines"
}
# setup_has <ERE...>: every pattern matches a line of setup.sh.
setup_has() {
    local pattern
    for pattern in "$@"; do
        setup_line first "$pattern" > /dev/null
    done
}
# setup_block <start ERE> <end ERE> [<later ERE>]: the block the suite
# extracts from the first start line ends on the next end line, and that
# one comes before the next later line: an end line that matches again
# further down must not stretch the block.
setup_block() {
    local start end later
    start=$(setup_line first "$1")
    end=$(LIMIT="$2" awk -v start="$start" 'NR > start && $0 ~ ENVIRON["LIMIT"] { print NR; exit }' "$SETUP")
    [ -n "$end" ] || fail "setup.sh no longer ends the block this suite reads from '$1' on: $2"
    [ -n "${3:-}" ] || return 0
    later=$(LIMIT="$3" awk -v start="$start" 'NR > start && $0 ~ ENVIRON["LIMIT"] { print NR; exit }' "$SETUP")
    [ -n "$later" ] || fail "setup.sh no longer has a line this suite reads after '$1': $3"
    [ "$end" -lt "$later" ] || fail "setup.sh no longer ends the block this suite reads from '$1' on: $2 (expected before $3)"
}
# The helpers themselves, in a shell that stops on a failing command as
# this suite does.
helpers=$(declare -f fail setup_line setup_has setup_block)
for block_case in 'no-end|^import_files_only\(\) \{$|^a line setup\.sh never had$||on: ^a line setup\.sh never had$' \
    'end-before-start|^    import_files_only$|^import_files_only\(\) \{$||on: ^import_files_only\(\) \{$' \
    'stretched|^retirement_load initial |^stop_for_configured_ports |^select_import_source$|on: ^stop_for_configured_ports  (expected before ^select_import_source$)'; do
    IFS='|' read -r block_name block_start block_end block_later block_text <<< "$block_case"
    if missing=$(bash -euo pipefail -c "$helpers"$'\nSETUP=$1; shift; setup_block "$@"; echo found' _ "$SETUP" "$block_start" "$block_end" "$block_later" 2>&1); then
        fail "$block_name: a block without its limit went unnoticed"
    fi
    [[ "$missing" == "FAIL: setup.sh no longer ends the block this suite reads from '$block_start' $block_text" ]] || fail "$block_name: the limit must be named: $missing"
done
if missing=$(bash -euo pipefail -c "$helpers"$'\nSETUP=$1; shift; setup_has "$@"; echo found' _ "$SETUP" \
    '^import_files_only\(\) \{$' '^a line setup\.sh never had$' 2>&1); then
    fail 'a missing line of setup.sh went unnoticed'
fi
[ "$missing" = 'FAIL: setup.sh no longer has a line this suite reads: ^a line setup\.sh never had$' ] || fail "a missing line of setup.sh must be named: $missing"
[ "$(setup_line first '^}$')" -lt "$(setup_line last '^}$')" ] || fail 'setup_line must tell the first matching line from the last'

# extract <function...>: the functions of setup.sh, with /var/www/ moved
# under the test directory.
extract() {
    local name
    for name in "$@"; do
        setup_has "^$name\\(\\) \\{\$"
        awk -v signature="$name() {" '$0 == signature { capture = 1 } capture { print } capture && /^}$/ { exit }' "$SETUP"
    done | sed "s|/var/www/|$TEST_DIR/www/|g"
}

# An empty site directory for example.test and the directory of the
# source records; A and B are two old servers.
fresh_destination() {
    rm -rf "$TEST_DIR/www" "$TEST_DIR/import"
    mkdir -p "$TEST_DIR/www/example.test" "$TEST_DIR/import"
}
A=ssh://root@old.test:22/var/www/site
B=ssh://root@other.test:22/var/www/site
IMPORT_MARKER_DIR="$TEST_DIR/import"
marker="$TEST_DIR/import/example.test.source"

# The exporter measures nothing with skip, and the budget otherwise.
(
    import_ssh() { printf '%s\n' "$@" > "$TEST_DIR/ssh-args"; cat > /dev/null; }
    : > "$TEST_DIR/exporter"
    import_remote_detect "$TEST_DIR/exporter" /var/www/site "$TEST_DIR/report" skip
    grep -Fxq -- --no-size "$TEST_DIR/ssh-args" || fail "skip must ask the exporter not to measure: $(tr '\n' ' ' < "$TEST_DIR/ssh-args")"
    if grep -Fxq -- --size-timeout "$TEST_DIR/ssh-args"; then fail 'skip must not pass a budget'; fi
    import_remote_detect "$TEST_DIR/exporter" /var/www/site "$TEST_DIR/report" 300
    grep -A1 -Fx -- --size-timeout "$TEST_DIR/ssh-args" | grep -Fx 300 >/dev/null || fail 'a budget must reach the exporter'
    if grep -Fxq -- --no-size "$TEST_DIR/ssh-args"; then fail 'a budget must not skip the measure'; fi
)
pass 'the exporter is asked to skip the size measure, or given the budget'

# import_inspect_remote against a stub exporter: the budget it hands over
# and the tools, rewrites and take-over it asks for land in calls. It runs
# in a directory without .env by default; filter round trips provide one.
extract site_prefix_is_saved remove_env_value set_env_value import_save_nginx_config import_remote_size_text import_remote_earlier_pass import_remote_show_links import_inspect_remote select_import_source import_files_only import_fetch_source > "$TEST_DIR/inspect.sh"
# shellcheck source=/dev/null
source "$TEST_DIR/inspect.sh"
inspect() {
    local status=0
    local inspect_dir=${FIXTURE_INSPECT_DIR:-$TEST_DIR/inspect-cwd}

    mkdir -p "$inspect_dir" "$TEST_DIR/logs"
    (
        cd "$inspect_dir"
        LOG_DIR="$TEST_DIR/logs" HEADLESS=y RED='' GREEN='' YELLOW='' CYAN='' NC=''
        DOMAIN=example.test IMPORT_STAGING="$TEST_DIR/import" IMPORT_MARKER_DIR="$TEST_DIR/import"
        IMPORT_TRANSFER_JOBS=4 IMPORT_SIZE_TIMEOUT=300 IMPORT_REMOTE_PASSWORD=fixture
        IMPORT_REMOTE_HOST=old.test IMPORT_REMOTE_PORT=22 IMPORT_REMOTE_USER=root IMPORT_REMOTE_DIR=${FIXTURE_DIR-/var/www/site}
        IMPORT_SSH_KEY='' IMPORT_SSH_ACCEPT_NEW=y IMPORT_EXCLUDE=${FIXTURE_EXCLUDE:-} IMPORT_INCLUDE=${FIXTURE_INCLUDE:-}
        IMPORT_DATABASE_FORMAT=auto IMPORT_REMOTE_SUDO_ERROR='' IMPORT_EXPORTER="$ROOT_DIR/kvs-export.sh"
        IMPORT_NGINX_REWRITES=${FIXTURE_REWRITES:-} IMPORT_MODE=true IMPORT_REUSE_SITE_DIR=${FIXTURE_REUSE:-}
        IMPORT_EXTERNAL_LINKS=${FIXTURE_EXTERNAL_LINKS:-}
        IMPORT_SOURCE=remote IMPORT_CHOICE='' IMPORT_DATABASE_FORMAT_REQUEST=auto
        PREVIOUS_DOMAIN=example.test IMPORT_LIB="$ROOT_DIR/docker/lib/import.sh"
        import_ensure_tool() { echo "tool $1" >> "$TEST_DIR/calls"; }
        import_ssh_setup() { IMPORT_SSH_TARGET=root@old.test; }
        import_ssh_close() { return 0; }
        import_remote_privileges() { IMPORT_REMOTE_PRIVILEGES=root; }
        import_remote_show_entries() { return 0; }
        import_remote_show_servers() { return 0; }
        import_remote_load_excludes() { return 0; }
        import_remote_free_space_check() { echo "space ${4:-pending} ${IMPORT_VOLUME_PROJECT:-unselected}" >> "$TEST_DIR/calls"; }
        import_prepare_source_nginx_rewrites() { echo rewrites >> "$TEST_DIR/calls"; }
        import_take_over_site() { echo "take-over ${4:-apply}" >> "$TEST_DIR/calls"; }
        import_check_completed() { return 0; }
        import_check_kvs_archive_version() { return 0; }
        refuse_unbuildable_kvs_php() { return 0; }
        import_record_source_domain() { return 0; }
        import_check_domain() { return 0; }
        import_confirm() { echo confirmation >> "$TEST_DIR/calls"; }
        import_fetch_remote() { echo transfer >> "$TEST_DIR/calls"; }
        import_validate_local_materials() { return 0; }
        # Fail the real editor at its temporary-file boundary for one key.
        # Bash exposes the editor's local key to this command function.
        mktemp() {
            if [ -n "${FIXTURE_FAIL_KEY:-}" ] && [ "${key:-}" = "$FIXTURE_FAIL_KEY" ]; then
                return 73
            fi
            command mktemp "$@"
        }
        import_remote_detect() {
            echo "budget $4" >> "$TEST_DIR/calls"
            printf '%s\0%s\0' "$5" "$6" > "$TEST_DIR/detected-filters"
            printf 'kvs_export=1\nsite_dir=/var/www/site\nproject_path=/var/www/site\nkvs_version=7.0.2\n' > "$3"
            printf 'tables_prefix=ktvs_\ndb_ok=%s\nrsync=yes\ncompressor=zstd\ndomain=example.test\n' "${FIXTURE_DB_OK:-yes}" >> "$3"
            if [ -n "${FIXTURE_LINKS:-}" ]; then
                printf 'external_links=2\nexternal_links_review=1\nexternal_links_special=0\nexternal_links_digest=%s\nexternal_links_complete=yes\n' \
                    "${FIXTURE_LINKS_DIGEST:-$FIXTURE_DIGEST_A}" >> "$3"
                printf 'external_link_1=review|file|contents/leak -> /etc/shadow\nexternal_link_2=allowed|directory|contents/videos_sources -> /mnt/disk2/sources\n' >> "$3"
            elif [ -n "${FIXTURE_LAYOUT:-}" ]; then
                printf 'external_links=1\nexternal_links_review=0\nexternal_links_special=0\nexternal_links_digest=\nexternal_links_complete=yes\n' >> "$3"
                printf 'external_link_1=allowed|directory|contents/videos_sources -> /mnt/disk2/sources\n' >> "$3"
            fi
        }
        if [ "${FIXTURE_FROM_SAVED:-no}" = yes ]; then
            # A path must never run as a command while .env is reloaded.
            backup() { echo unexpected-path-command > "$TEST_DIR/filter-command"; return 127; }
            media() { echo unexpected-path-command > "$TEST_DIR/filter-command"; return 127; }
            if [ "${FIXTURE_FILTERS_INHERITED:-no}" = yes ]; then
                export IMPORT_EXCLUDE IMPORT_INCLUDE
            else
                unset IMPORT_EXCLUDE IMPORT_INCLUDE
            fi
            # shellcheck source=/dev/null
            source "$TEST_DIR/filter-defaults.sh"
            # shellcheck source=/dev/null
            source "$TEST_DIR/override-capture.sh"
            # shellcheck source=/dev/null
            source "$TEST_DIR/filter-load.sh" || exit $?
        fi
        : > "$TEST_DIR/calls"
        case "${FIXTURE_ENTRY:-inspect}" in
            normal)
                IMPORT_FILES_ONLY=no
                select_import_source
                import_fetch_source
                echo entry-success >> "$TEST_DIR/calls"
                ;;
            files-only)
                IMPORT_FILES_ONLY=yes
                import_files_only
                echo entry-success >> "$TEST_DIR/calls"
                ;;
            *) import_inspect_remote ;;
        esac
    ) > "$TEST_DIR/inspect.out" 2>&1 || status=$?
    provided "$TEST_DIR/inspect.out"
    return "$status"
}
budget() { sed -n 's/^budget //p' "$TEST_DIR/calls"; }
FIXTURE_DIGEST_A=$(printf 'a%.0s' {1..64})
FIXTURE_DIGEST_B=$(printf 'b%.0s' {1..64})

FIXTURE_ENTRY=normal inspect || fail 'normal source inspection failed'
grep -Fxq 'space before-prefix unselected' "$TEST_DIR/calls" || fail 'inspection must check the site and dumps before prefix selection'
for project_case in placeholder legacy custom reselect; do
    expected=unselected
    case "$project_case" in
        placeholder) SITE_PREFIX=kvs SITE_PREFIX_LEGACY=no ;;
        legacy) SITE_PREFIX=kvs SITE_PREFIX_LEGACY=yes expected=kvs ;;
        custom) SITE_PREFIX=kvs-example expected=kvs-example ;;
        reselect) SITE_PREFIX=kvs SITE_PREFIX_RESELECT=yes ;;
    esac
    FIXTURE_ENTRY=files-only inspect || fail 'files-only inspection failed'
    grep -Fxq "space pending $expected" "$TEST_DIR/calls" || fail "wrong files-only volume for $project_case"
done
unset SITE_PREFIX SITE_PREFIX_LEGACY SITE_PREFIX_RESELECT

# Exercise the real persistence block and loading order for the next pass.
# The earlier inspection fixtures intentionally have no .env to update.
setup_block '^KVS_DOMAIN_OVERRIDE=' '^# Check if \.env exists' '^# Load environment$'
setup_has '^IMPORT_EXCLUDE=' '^IMPORT_INCLUDE='
setup_block '^# Load environment$' '^check_mariadb_stop_grace_period ' '^# Domain validation$'
sed -n '/^KVS_DOMAIN_OVERRIDE=/,/^# Check if .env exists/p' "$SETUP" > "$TEST_DIR/override-capture.sh"
sed -n '/^IMPORT_EXCLUDE=/p; /^IMPORT_INCLUDE=/p' "$SETUP" > "$TEST_DIR/filter-defaults.sh"
awk '
    $0 == "# Load environment" { capture = 1 }
    /^check_mariadb_stop_grace_period / { exit }
    capture { print }
' "$SETUP" > "$TEST_DIR/filter-load.sh"
for filter_case in single multiple assignments punctuation tabs empty; do
    filter_dir="$TEST_DIR/filters-$filter_case"
    mkdir -p "$filter_dir"
    printf 'DOMAIN=example.test\nOTHER=preserved\n' > "$filter_dir/.env"
    chmod 600 "$filter_dir/.env"
    case "$filter_case" in
        single) filter_exclude=cache; filter_include=.hidden ;;
        multiple) filter_exclude='contents/videos_sources backup'; filter_include='.hidden media' ;;
        assignments) filter_exclude='cache extra=path'; filter_include='.hidden mount=storage' ;;
        punctuation) filter_exclude='._@%+,-=first dir/._@%+,-=last'; filter_include='.hidden m=storage' ;;
        tabs) filter_exclude=$'cache\textra=path'; filter_include=$'.hidden\tmount=storage' ;;
        empty) filter_exclude=''; filter_include='' ;;
    esac
    printf '%s\0%s\0' "$filter_exclude" "$filter_include" > "$TEST_DIR/expected-filters"
    FIXTURE_INSPECT_DIR="$filter_dir" FIXTURE_EXCLUDE="$filter_exclude" FIXTURE_INCLUDE="$filter_include" inspect ||
        fail "$filter_case initial filter inspection failed: $(cat "$TEST_DIR/inspect.out")"
    cmp -s "$TEST_DIR/expected-filters" "$TEST_DIR/detected-filters" || fail "$filter_case changed the initial filters"
    FIXTURE_INSPECT_DIR="$filter_dir" FIXTURE_FROM_SAVED=yes inspect ||
        fail "$filter_case saved filters could not be reloaded: $(cat "$TEST_DIR/inspect.out")"
    cmp -s "$TEST_DIR/expected-filters" "$TEST_DIR/detected-filters" || fail "$filter_case changed the filters on the next pass"
    [ ! -e "$TEST_DIR/filter-command" ] || fail "$filter_case executed a path as a command"
    grep -Fxq 'OTHER=preserved' "$filter_dir/.env" || fail "$filter_case changed another saved setting"
done
pass 'saved multi-path filters reach the next inspection unchanged without executing path tokens'

# A filter-looking line inside another value is not a setting, even on a
# fresh pass after inspection removes genuine empty filter assignments.
for filter_entry in normal files-only; do
    for filter_case in double single empty quoted inherited inherited_empty; do
        filter_dir="$TEST_DIR/defaults-$filter_entry-$filter_case"
        mkdir -p "$filter_dir"
        filter_quote='"'
        [ "$filter_case" != single ] || filter_quote="'"
        printf 'DOMAIN=example.test\nOTHER=preserved\nKEEP=%sfirst line\nIMPORT_EXCLUDE=phantom/skip\nIMPORT_INCLUDE=phantom/take\nlast line%s\n' \
            "$filter_quote" "$filter_quote" > "$filter_dir/.env"
        cp "$filter_dir/.env" "$TEST_DIR/expected-env"
        filter_exclude=''; filter_include=''; filter_inherited=no
        case "$filter_case" in
            empty) printf "IMPORT_EXCLUDE=''\nIMPORT_INCLUDE=''\n" >> "$filter_dir/.env" ;;
            quoted|inherited)
                filter_exclude='cache extra=path'; filter_include='.hidden mount=storage'
                if [ "$filter_case" = quoted ]; then
                    printf "export IMPORT_EXCLUDE='cache extra=path'\nIMPORT_INCLUDE='.hidden mount=storage'\n" >> "$TEST_DIR/expected-env"
                    cp "$TEST_DIR/expected-env" "$filter_dir/.env"
                else
                    filter_inherited=yes
                    printf "IMPORT_EXCLUDE='cache extra=path'\nIMPORT_INCLUDE='.hidden mount=storage'\n" >> "$TEST_DIR/expected-env"
                fi
                ;;
            inherited_empty) filter_inherited=yes ;;
        esac
        chmod 600 "$filter_dir/.env"
        printf '%s\0%s\0' "$filter_exclude" "$filter_include" > "$TEST_DIR/expected-filters"
        for filter_pass in first fresh; do
            FIXTURE_INSPECT_DIR="$filter_dir" FIXTURE_ENTRY="$filter_entry" FIXTURE_FROM_SAVED=yes \
                FIXTURE_EXCLUDE="$filter_exclude" FIXTURE_INCLUDE="$filter_include" FIXTURE_FILTERS_INHERITED="$filter_inherited" inspect ||
                fail "$filter_entry/$filter_case/$filter_pass failed: $(cat "$TEST_DIR/inspect.out")"
            cmp -s "$TEST_DIR/expected-filters" "$TEST_DIR/detected-filters" ||
                fail "$filter_entry/$filter_case/$filter_pass used a multiline value as a filter"
            cmp -s "$TEST_DIR/expected-env" "$filter_dir/.env" ||
                fail "$filter_entry/$filter_case/$filter_pass persisted an unexpected setting"
            # The next process has no explicit filter input: it must read
            # only the settings actually persisted by the first pass.
            filter_inherited=no
        done
    done
done
pass 'both import callers ignore filter-looking multiline contents on first and fresh passes'

# Real callers must stop on persistence errors even when called in a
# conditional context, where Bash does not propagate failures via errexit.
for filter_entry in normal files-only; do
    for filter_case in save_first save_second remove_first remove_second guard_first guard_second save_ok remove_ok; do
        filter_dir="$TEST_DIR/persist-$filter_entry-$filter_case"
        mkdir -p "$filter_dir"
        printf 'DOMAIN=example.test\nOTHER=preserved\n' > "$filter_dir/.env"
        cp "$filter_dir/.env" "$TEST_DIR/expected-env"
        filter_exclude='cache extra=path'; filter_include='.hidden mount=storage'
        filter_key=IMPORT_EXCLUDE; filter_operation=save; filter_fail=''; filter_saved=no
        case "$filter_case" in
            save_first) filter_fail=IMPORT_EXCLUDE ;;
            save_second)
                filter_key=IMPORT_INCLUDE; filter_fail=IMPORT_INCLUDE
                printf "IMPORT_EXCLUDE='cache extra=path'\n" >> "$TEST_DIR/expected-env"
                ;;
            remove_first|remove_second|remove_ok)
                filter_exclude=''; filter_include=''; filter_operation=remove
                printf "IMPORT_EXCLUDE=''\nIMPORT_INCLUDE=''\n" >> "$filter_dir/.env"
                if [ "$filter_case" = remove_first ]; then
                    filter_fail=IMPORT_EXCLUDE
                    cp "$filter_dir/.env" "$TEST_DIR/expected-env"
                elif [ "$filter_case" = remove_second ]; then
                    filter_key=IMPORT_INCLUDE; filter_fail=IMPORT_INCLUDE
                    printf "IMPORT_INCLUDE=''\n" >> "$TEST_DIR/expected-env"
                fi
                ;;
            guard_first)
                filter_saved=yes
                printf "IMPORT_EXCLUDE=cache extra=path\nIMPORT_INCLUDE='.hidden'\n" >> "$filter_dir/.env"
                cp "$filter_dir/.env" "$TEST_DIR/expected-env"
                ;;
            guard_second)
                filter_saved=yes; filter_key=IMPORT_INCLUDE
                printf "IMPORT_EXCLUDE='cache'\nIMPORT_INCLUDE=.hidden mount=storage\n" >> "$filter_dir/.env"
                printf "IMPORT_INCLUDE=.hidden mount=storage\nIMPORT_EXCLUDE='cache'\n" >> "$TEST_DIR/expected-env"
                ;;
            save_ok)
                printf "IMPORT_EXCLUDE='cache extra=path'\nIMPORT_INCLUDE='.hidden mount=storage'\n" >> "$TEST_DIR/expected-env"
                ;;
        esac
        chmod 600 "$filter_dir/.env"
        filter_owner=$(stat -c '%u:%g' "$filter_dir/.env")
        filter_status=0
        FIXTURE_INSPECT_DIR="$filter_dir" FIXTURE_EXCLUDE="$filter_exclude" FIXTURE_INCLUDE="$filter_include" \
            FIXTURE_ENTRY="$filter_entry" FIXTURE_FAIL_KEY="$filter_fail" FIXTURE_FROM_SAVED="$filter_saved" inspect || filter_status=$?
        case "$filter_case" in
            *_ok)
                [ "$filter_status" = 0 ] || fail "$filter_entry/$filter_case failed: $(cat "$TEST_DIR/inspect.out")"
                grep -Fxq transfer "$TEST_DIR/calls" || fail 'a successful inspection did not reach its transfer boundary'
                ;;
            *)
                [ "$filter_status" = 1 ] || fail "$filter_entry/$filter_case did not stop on a persistence error: $(cat "$TEST_DIR/inspect.out")"
                grep -Fq "Could not $filter_operation $filter_key from .env" "$TEST_DIR/inspect.out" ||
                    grep -Fq "Could not $filter_operation $filter_key to .env" "$TEST_DIR/inspect.out" ||
                    fail "$filter_entry/$filter_case did not identify the failed setting"
                if grep -Eq '^(confirmation|transfer|entry-success)$' "$TEST_DIR/calls"; then
                    fail "$filter_entry/$filter_case continued after a persistence error"
                fi
                if grep -Fq 'kept in .env for the next pass' "$TEST_DIR/inspect.out"; then
                    fail "$filter_entry/$filter_case claimed a failed save succeeded"
                fi
                ;;
        esac
        cmp -s "$TEST_DIR/expected-env" "$filter_dir/.env" || fail "$filter_entry/$filter_case changed unexpected settings"
        [ "$(stat -c '%a:%u:%g' "$filter_dir/.env")" = "600:$filter_owner" ] || fail 'filter persistence changed file permissions or ownership'
        if compgen -G "$filter_dir/.env.tmp.*" > /dev/null; then fail 'filter persistence left a temporary file'; fi
    done
done
pass 'both import callers stop before confirmation or transfer on failed filter saves and removals'

# The size of a site that already holds an earlier pass from the same old
# server is not measured, on any pass.
fresh_destination
rmdir "$TEST_DIR/www/example.test"
inspect || fail "a fresh destination failed: $(cat "$TEST_DIR/inspect.out")"
[ "$(budget)" = 300 ] || fail "a fresh destination must be measured: $(budget)"
mkdir -p "$TEST_DIR/www/example.test"
printf '%s\n' "$A" > "$marker"
inspect || fail "an empty destination failed: $(cat "$TEST_DIR/inspect.out")"
[ "$(budget)" = 300 ] || fail "a destination with nothing in it must be measured: $(budget)"
echo video > "$TEST_DIR/www/example.test/video.mp4"
inspect || fail "a later pass failed: $(cat "$TEST_DIR/inspect.out")"
[ "$(budget)" = skip ] || fail "a later pass from the same source must not be measured: $(budget)"
grep -Fq 'its size is not measured' "$TEST_DIR/inspect.out" || fail 'the skipped measure must be explained'
FIXTURE_DIR='' inspect || fail "a later pass with the site directory searched failed: $(cat "$TEST_DIR/inspect.out")"
[ "$(budget)" = skip ] || fail "a later pass from the same old server, its site directory searched, must not be measured: $(budget)"
printf 'ssh://root@old.test:22/var/www/site2\n' > "$marker"
inspect && fail 'another site directory of the same old server must be refused'
[ "$(budget)" = 300 ] || fail "another site directory must be measured before it is refused: $(budget)"
printf '%s\n' "$B" > "$marker"
inspect && fail 'another old server must be refused'
[ "$(budget)" = 300 ] || fail "another old server must be measured before it is refused: $(budget)"
pass 'the size is measured unless the site directory holds an earlier pass from the same old server'

# IMPORT_FILES_ONLY: yes or no, nothing else, and never written to .env.
parse=$(awk '/^case "\$\{IMPORT_FILES_ONLY:-\}" in$/ { capture = 1 } capture { print } capture && /^esac$/ { exit }' "$SETUP")
[ -n "$parse" ] || fail 'setup.sh must read IMPORT_FILES_ONLY'
for value in y Y yes YES true; do
    [ "$(IMPORT_FILES_ONLY=$value bash -c "$parse"$'\necho "$IMPORT_FILES_ONLY"')" = yes ] || fail "'$value' must turn the pass of the files alone on"
done
for value in '' n N no NO false; do
    [ "$(IMPORT_FILES_ONLY=$value bash -c "$parse"$'\necho "$IMPORT_FILES_ONLY"')" = no ] || fail "'$value' must leave the pass of the files alone off"
done
if IMPORT_FILES_ONLY=maybe bash -c "$parse" > "$TEST_DIR/parse.out" 2>&1; then fail 'an unknown value was accepted'; fi
grep -Fq 'IMPORT_FILES_ONLY must be yes or no' "$TEST_DIR/parse.out" || fail 'an unknown value must be explained'
grep -Fq 'IMPORT_FILES_ONLY goes with IMPORT_REMOTE_HOST' "$SETUP" || fail 'the other sources must be refused'
grep -Fq 'IMPORT_FILES_ONLY receives no dump and loads none' "$SETUP" || fail 'IMPORT_REUSE_DUMP must be refused with it'
grep -Fq 'cannot be combined with IMPORT_FILES_ONLY' "$SETUP" || fail '--resume-import must refuse it'
if grep -Eq 'set_env_value[^#]*IMPORT_FILES_ONLY' "$SETUP"; then fail 'IMPORT_FILES_ONLY must never reach .env'; fi
grep -Fq 'IMPORT_FILES_ONLY=yes Bring the site files up to date' "$SETUP" || fail 'the usage must document IMPORT_FILES_ONLY'
pass 'IMPORT_FILES_ONLY is yes or no, with the old server only, and documented'

# The pass ends before anything that writes .env, picks images, stops
# containers or deletes a volume: right after the domain is known.
branch=$(setup_line first '^    import_files_only$')
sed -n "$((branch - 1))p;$((branch + 1))p" "$SETUP" | tr '\n' ' ' | grep -F 'if [ "$IMPORT_FILES_ONLY" = yes ]; then     exit 0' >/dev/null ||
    fail 'the pass of the files alone must exit right after it'
for later in '^retirement_load initial \|\| exit 1$' '^retirement_prepare_identity \|\| exit 1$' '^select_import_source$' '^import_require_empty_volume$' \
    '^stop_for_configured_ports \|\| exit 1$' '^import_fetch_source$' '^import_stage_dump$'; do
    line=$(setup_line first "$later")
    [ "$line" -gt "$branch" ] || fail "the pass of the files alone must end before '$later'"
done
validated=$(setup_line last 'ERROR: Invalid domain format: \$DOMAIN')
[ "$validated" -lt "$branch" ] || fail 'the domain must be validated before the pass of the files alone'
pass 'the pass of the files alone ends before .env, the images, the containers and the volume are touched'

# Exercise the production loading and override order. These configuration
# checks are unrelated to the saved-domain comparison and touch no host.
setup_block '^# Load environment$' '^# Domain validation$' '^if \[ -n "\$KVS_DOMAIN_OVERRIDE" \]; then$'
setup_block '^if \[ -n "\$KVS_DOMAIN_OVERRIDE" \]; then$' '^lowercase_domain$' '^retirement_load initial '
setup_block '^retirement_load initial ' '^require_single_kvs_archive ' '^select_import_source$'
{
    printf '%s\n' 'check_mariadb_stop_grace_period() { :; }' 'check_cloudflare_configuration() { :; }'
    awk '$0 == "# Load environment" { capture = 1 } $0 == "# Domain validation" { exit } capture { print }' "$SETUP"
    awk '$0 == "if [ -n \"$KVS_DOMAIN_OVERRIDE\" ]; then" { capture = 1 } capture { print } capture && $0 == "lowercase_domain" { exit }' "$SETUP"
} > "$TEST_DIR/load-domain.sh"
awk '/^retirement_load initial / { capture = 1 } /^require_single_kvs_archive / { exit } capture { print }' \
    "$SETUP" > "$TEST_DIR/invalidate-domain.sh"
# These receipt fixtures run both phases against an empty engine. The full
# setup entry-point test covers source inspection between masking and saving.
cat >> "$TEST_DIR/invalidate-domain.sh" <<'EOF'
: "${IMPORT_MODE:=false}"
retirement_prepare_identity || exit 1
EOF
extract remove_env_value set_env_value import_protect_supplied_dump import_check_completed lowercase_domain validate_domain validate_site_prefix \
    retirement_root retirement_ids_ok retirement_engine retirement_load retirement_validate_ids \
    retirement_list retirement_write retirement_mask_completion retirement_prepare_identity retirement_subset \
    retirement_request_prefix_selection > "$TEST_DIR/completed.sh"
MAX_SITE_PREFIX_LENGTH=235
database_docker_query() {
    case "$*" in
        'ps -aq --no-trunc --filter label=com.docker.compose.project='*|\
        'network ls --no-trunc --filter label=com.docker.compose.project='*) return 0 ;;
    esac
    fail 'receipt fixtures must only inspect an empty earlier project'
}
# shellcheck source=/dev/null
source "$TEST_DIR/completed.sh"
mkdir "$TEST_DIR/domain-cases"
for saved_domain in 'DOMAIN=example.test' "DOMAIN='example.test'" 'DOMAIN="example.test"' \
    'DOMAIN=example.test # current site' 'DOMAIN=EXAMPLE.TEST' 'export DOMAIN=example.test' \
    $'DOMAIN=old.test\nDOMAIN=example.test'; do
    for override_domain in '' other.test; do
        (
            cd "$TEST_DIR/domain-cases"
            printf '%s\nKVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\n' "$saved_domain" > .env
            unset DOMAIN
            KVS_DOMAIN_OVERRIDE=$override_domain
            HEADLESS=y VOLUME_CHOICE=2 RED='' GREEN='' YELLOW='' CYAN='' NC=''
            # shellcheck source=/dev/null
            source "$TEST_DIR/load-domain.sh"
            # shellcheck source=/dev/null
            source "$TEST_DIR/invalidate-domain.sh"
            IMPORT_MODE=true IMPORT_SOURCE=remote
            import_check_completed > "$TEST_DIR/completed.out"
            if [ -z "$override_domain" ]; then
                grep -Fxq 'KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z' .env || fail "the same domain lost its completed import: $saved_domain"
                [ "$IMPORT_MODE" = false ] && [ -z "$IMPORT_SOURCE" ] || fail 'a completed same-site import must ignore the source'
            else
                if grep -q '^KVS_IMPORT_COMPLETED=' .env; then fail "another domain kept the old import marker: $saved_domain"; fi
                [ "$IMPORT_MODE" = true ] || fail 'a genuine domain change must allow its own import'
            fi
            IMPORT_MODE=true IMPORT_SOURCE=remote VOLUME_CHOICE=1
            import_check_completed > "$TEST_DIR/completed.out"
            [ "$IMPORT_MODE" = true ] || fail 'explicit reimport consent must still be honored'
        ) || fail "saved-domain recognition failed for $saved_domain (override=$override_domain)"
    done
done
pass 'completed imports follow the parsed saved domain, genuine overrides and explicit reimport consent'

# A receipt belongs to the parsed file, including empty and duplicate
# assignments. A physical line inside another value is not a receipt.
for receipt_form in exported indented quoted empty_single empty_double last_empty multiline real_and_multiline inherited absent; do
    for override_domain in '' other.test; do
        (
            case_dir="$TEST_DIR/receipt-$receipt_form-${override_domain:-same}"
            mkdir -p "$case_dir"
            cd "$case_dir"
            printf 'DOMAIN=example.test\nCOMPOSE_PROJECT_NAME=kvs-example-test\nEXTRA=preserved\n' > .env
            expected=''
            case "$receipt_form" in
                exported) echo 'export KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z' >> .env; expected=2026-10-01T10:00:00Z ;;
                indented) echo '  KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z' >> .env; expected=2026-10-01T10:00:00Z ;;
                quoted) echo "KVS_IMPORT_COMPLETED='2026-10-01T10:00:00Z'" >> .env; expected=2026-10-01T10:00:00Z ;;
                empty_single) echo "KVS_IMPORT_COMPLETED=''" >> .env ;;
                empty_double) echo 'KVS_IMPORT_COMPLETED=""' >> .env ;;
                last_empty) printf 'KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\nKVS_IMPORT_COMPLETED=\n' >> .env ;;
                real_and_multiline) echo 'KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z' >> .env; expected=2026-10-01T10:00:00Z ;;
            esac
            case "$receipt_form" in
                multiline|real_and_multiline)
                    printf 'KEEP="first\nKVS_IMPORT_COMPLETED=2030-01-02T03:04:05Z\nlast"\n' >> .env ;;
            esac
            chmod 600 .env
            unset DOMAIN KVS_IMPORT_COMPLETED
            [ "$receipt_form" != inherited ] || export KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z
            KVS_DOMAIN_OVERRIDE=$override_domain HEADLESS=y VOLUME_CHOICE=2
            RED='' GREEN='' YELLOW='' CYAN='' NC=''
            IMPORT_MODE=true IMPORT_SOURCE=remote IMPORT_DATABASE_FORMAT_REQUEST=auto IMPORT_LIB=unused
            # shellcheck source=/dev/null
            source "$TEST_DIR/load-domain.sh"
            cp .env before.env
            import_inspect_remote() { echo inspect >> calls; }
            import_fetch_remote() { echo fetch >> calls; }
            docker() { [ "$1" = ps ] || fail 'files-only requested a Docker mutation'; }
            import_files_only > files-only.out 2>&1 || fail "files-only receipt check failed: $(cat files-only.out)"
            cmp -s .env before.env || fail 'files-only changed the saved receipt'
            [ "$(paste -sd' ' calls)" = 'inspect fetch' ] || fail 'files-only did not inspect and fetch'
            receipt=no
            if [ -n "$expected" ] && [ -z "$override_domain" ]; then receipt=yes; fi
            if [ "$receipt" = yes ]; then
                grep -Fq "An import completed here on $expected" files-only.out || fail "files-only missed $receipt_form"
            elif grep -Fq 'An import completed here on' files-only.out; then
                fail "files-only invented a receipt from $receipt_form"
            fi
            # The full-import branch invalidates an old domain before
            # checking completion; files-only must remain before it.
            # shellcheck source=/dev/null
            source "$TEST_DIR/invalidate-domain.sh"
            import_check_completed > completed.out
            if [ "$receipt" = yes ]; then
                [ "$IMPORT_MODE" = false ] && [ -z "$IMPORT_SOURCE" ] || fail "the saved $receipt_form receipt was missed"
            else
                [ "$IMPORT_MODE" = true ] && [ "$IMPORT_SOURCE" = remote ] || fail "a receipt was invented from $receipt_form"
            fi
            [ -z "$override_domain" ] || expected=''
            actual=$(env -u KVS_IMPORT_COMPLETED bash -c 'source .env; printf "%s" "${KVS_IMPORT_COMPLETED-}"')
            [ "$actual" = "$expected" ] || fail 'the saved receipt disagrees with its domain'
            grep -Fxq 'EXTRA=preserved' .env || fail 'receipt handling changed another setting'
            case "$receipt_form" in
                multiline|real_and_multiline)
                    actual=$(bash -c 'source .env; printf "%s" "$KEEP"')
                    [ "$actual" = $'first\nKVS_IMPORT_COMPLETED=2030-01-02T03:04:05Z\nlast' ] || fail 'receipt handling changed a multiline value' ;;
            esac
            IMPORT_MODE=true IMPORT_SOURCE=remote VOLUME_CHOICE=1
            import_check_completed > completed.out
            [ "$IMPORT_MODE" = true ] || fail 'explicit replacement consent was lost'
        ) || fail "receipt parsing failed for $receipt_form (override=$override_domain)"
    done
done
pass 'receipt syntax, empty values, inheritance and multiline data agree across both import branches'

# A fresh reader at the deletion boundary must see no receipt. Failed
# removals must stop even when the caller handles its exit status.
extract import_replace_database_volume > "$TEST_DIR/replace-volume.sh"
for receipt_action in domain replace; do
    for receipt_failure in no yes; do
        case_dir="$TEST_DIR/receipt-lifecycle-$receipt_action-$receipt_failure"
        mkdir -p "$case_dir"
        printf 'DOMAIN=example.test\nexport KVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\nEXTRA=preserved\n' > "$case_dir/.env"
        chmod 600 "$case_dir/.env"
        cp "$case_dir/.env" "$case_dir/before.env"
        status=0
        (
            cd "$case_dir"
            KVS_DOMAIN_OVERRIDE=''
            [ "$receipt_action" != domain ] || KVS_DOMAIN_OVERRIDE=other.test
            # shellcheck source=/dev/null
            source "$TEST_DIR/load-domain.sh"
            # shellcheck source=/dev/null
            source "$TEST_DIR/replace-volume.sh"
            HEADLESS=y VOLUME_CHOICE=2 RED='' GREEN='' YELLOW='' CYAN='' NC=''
            IMPORT_MODE=true IMPORT_SOURCE=remote IMPORT_VOLUME_TO_DELETE=synthetic-volume
            mktemp() {
                if [ "$receipt_failure" = yes ] && [ "${key:-}" = KVS_IMPORT_COMPLETED ]; then return 73; fi
                command mktemp "$@"
            }
            delete_database_volume() {
                echo boundary >> calls
                actual=$(env -u KVS_IMPORT_COMPLETED bash -c 'source .env; printf "%s" "${KVS_IMPORT_COMPLETED-}"')
                [ -z "$actual" ] || fail 'volume deletion preceded receipt removal'
            }
            if [ "$receipt_action" = domain ]; then
                # shellcheck source=/dev/null
                source "$TEST_DIR/invalidate-domain.sh"
            else
                import_replace_database_volume
            fi
            import_check_completed > completed.out
            [ "$IMPORT_MODE" = true ] || fail 'a removed receipt remained effective in the same process'
            echo finished >> calls
        ) > "$case_dir/output" 2>&1 || status=$?
        if [ "$receipt_failure" = yes ]; then
            [ "$status" -ne 0 ] || fail 'failed receipt removal continued'
            [ ! -e "$case_dir/calls" ] || fail 'failed receipt removal reached a later boundary'
            cmp -s "$case_dir/.env" "$case_dir/before.env" || fail 'failed removal changed the saved receipt'
        else
            [ "$status" -eq 0 ] || fail "receipt removal failed: $(cat "$case_dir/output")"
            if [ "$receipt_action" = replace ]; then
                [ "$(paste -sd' ' "$case_dir/calls")" = 'boundary finished' ] || fail 'replacement did not follow receipt removal'
            fi
        fi
    done
done
pass 'domain changes and volume replacement clear effective receipts only after successful removal'

# A dump an earlier run staged next to the record, whole.
make_dump() {
    mkdir -p "$TEST_DIR/import"
    {
        echo 'CREATE TABLE `ktvs_options` (`variable` varchar(64));'
        echo '-- Dump completed on 2026-10-02'
    } | gzip > "$TEST_DIR/import/example.test.sql.gz"
}
# reuse: whether a later pass with IMPORT_REUSE_DUMP=yes takes that dump.
reuse() {
    import_reuse_dump "$TEST_DIR/import/example.test.sql.gz" "$TEST_DIR/www/example.test" "$1" ktvs_ > "$TEST_DIR/reuse.out" 2>&1
}

# A run of source A received its dump, recorded A, and stopped during the
# files: the pass of the files alone keeps the record as it is, and the
# dump stays reusable.
fresh_destination
make_dump
touch -d '2 minutes ago' "$TEST_DIR/import/example.test.sql.gz"
printf '%s\n' "$A" > "$marker"
touch -d '1 minute ago' "$marker"
before=$(stat -c %Y "$marker")
import_mark_destination_files_only "$TEST_DIR/www/example.test" "$A" "$TEST_DIR/import/example.test"
[ "$(cat "$marker")" = "$A" ] && [ "$(stat -c %Y "$marker")" = "$before" ] || fail 'the record of the same source must keep its time'
reuse "$A" || fail "a dump received before the record must stay reusable: $(cat "$TEST_DIR/reuse.out")"
pass 'the record of the same source keeps its time and its dump stays reusable'

# A dump newer than the record came from a run that stopped between its
# dump and its record, possibly one pointed at another old server: the
# pass of the files alone must not make it look older than the record.
fresh_destination
printf '%s\n' "$A" > "$marker"
touch -d '2 minutes ago' "$marker"
make_dump
reuse "$A" && fail 'the fixture dump must start out refused'
import_mark_destination_files_only "$TEST_DIR/www/example.test" "$A" "$TEST_DIR/import/example.test"
if reuse "$A"; then fail 'the pass of the files alone vouched for a dump it did not receive'; fi
grep -Fq 'arrived after the last import' "$TEST_DIR/reuse.out" || fail "missing reason: $(cat "$TEST_DIR/reuse.out")"
# The plain record, written now, would have let that dump through.
import_mark_destination "$TEST_DIR/www/example.test" "$A"
reuse "$A" || fail 'the fixture must show what a plain record lets through'
pass 'a dump newer than the record stays refused after the pass of the files alone'

# No record yet, or the record of another source over an empty directory:
# the new record is dated before the dumps staged here.
for previous in none "$B"; do
    fresh_destination
    [ "$previous" = none ] || printf '%s\n' "$previous" > "$marker"
    make_dump
    touch -d '1 hour ago' "$TEST_DIR/import/example.test.sql.gz"
    import_mark_destination_files_only "$TEST_DIR/www/example.test" "$A" "$TEST_DIR/import/example.test"
    [ "$(cat "$marker")" = "$A" ] || fail "the record must name the source after $previous"
    [ "$marker" -ot "$TEST_DIR/import/example.test.sql.gz" ] || fail "a new record must be older than the staged dump (after $previous)"
    if reuse "$A"; then fail "a dump staged before the first record of A was taken as A's (after $previous)"; fi
done
fresh_destination
rm -rf "$TEST_DIR/www/example.test"
import_mark_destination_files_only "$TEST_DIR/www/example.test" "$A" "$TEST_DIR/import/example.test"
[ -d "$TEST_DIR/www/example.test" ] && [ "$(cat "$marker")" = "$A" ] || fail 'a new destination must get its record'
[ "$(($(date +%s) - $(stat -c %Y "$marker")))" -lt 60 ] || fail 'without a staged dump the record is dated now'
pass 'a new record is dated before the dumps staged next to it'

# import_fetch_remote with IMPORT_FILES_ONLY=yes: no dump, the staged one
# untouched, the files transferred, nothing set for a database load.
extract import_fetch_remote > "$TEST_DIR/fetch.sh"
# shellcheck source=/dev/null
source "$TEST_DIR/fetch.sh"
(
    DOMAIN=example.test IMPORT_STAGING="$TEST_DIR/import" LOG_DIR="$TEST_DIR/logs"
    IMPORT_REMOTE_COMPRESSOR=gzip IMPORT_REMOTE_DATABASE_FORMAT=directory IMPORT_DATABASE_FORMAT=directory IMPORT_REMOTE_PORT=22
    IMPORT_REMOTE_DIR=/var/www/site IMPORT_REMOTE_RSYNC=yes IMPORT_EXPORTER=unused
    IMPORT_SSH_TARGET=root@old.test IMPORT_EXCLUDE_PATTERNS=() IMPORT_FILES_ONLY=yes IMPORT_REUSE_DUMP=no
    RED='' GREEN='' CYAN='' NC='' IMPORT_DB_DUMP='' IMPORT_RAW_DUMP='' IMPORT_SITE_DIR=''
    mkdir -p "$LOG_DIR"
    fresh_destination
    printf '%s\n' "$A" > "$marker"
    touch -d '1 minute ago' "$marker"
    make_dump
    cp "$TEST_DIR/import/example.test.sql.gz" "$TEST_DIR/staged.copy"
    import_native_target_supported() { return 1; }
    import_remote_dump() { echo dump >> "$TEST_DIR/calls"; }
    import_ssh_close() { return 0; }
    cd "$TEST_DIR"
    mkdir -p mariadb/init docker-data/volumes
    IMPORT_VOLUME_PROJECT=kvs-example
    docker() { [ "$1" = info ] || return 1; echo "$TEST_DIR/docker-data"; }
    IMPORT_REMOTE_REPORT="$TEST_DIR/space-report"
    printf 'db_size_mb=4\n' > "$IMPORT_REMOTE_REPORT"
    import_remote_files() {
        [ "$IMPORT_RESUME_SPACE_REPORT" = "$IMPORT_REMOTE_REPORT" ] || fail 'missing inspection report for the resumed copy'
        local expected=8
        [ "$IMPORT_FILES_ONLY" != yes ] || expected=12
        [ "$IMPORT_TRANSFER_RESERVE_MB" = "$expected" ] || fail "incorrect reserve: $IMPORT_TRANSFER_RESERVE_MB"
        echo "files $2" >> "$TEST_DIR/calls"
        echo video > "$2/video.mp4"
    }
    import_remote_recheck_links() { echo "links $2" >> "$TEST_DIR/calls"; }
    : > "$TEST_DIR/calls"
    import_fetch_remote > "$TEST_DIR/fetch.out" 2>&1 || fail "the pass of the files alone failed: $(cat "$TEST_DIR/fetch.out")"
    provided "$TEST_DIR/fetch.out"
    [ "$(paste -sd' ' "$TEST_DIR/calls")" = "files $TEST_DIR/www/example.test links $TEST_DIR/www/example.test" ] ||
        fail "only the files may travel, and the links are searched again after them: $(cat "$TEST_DIR/calls")"
    cmp -s "$TEST_DIR/import/example.test.sql.gz" "$TEST_DIR/staged.copy" || fail 'the staged dump changed'
    [ -f "$TEST_DIR/www/example.test/video.mp4" ] || fail 'the files did not arrive'
    [ -z "$IMPORT_DB_DUMP$IMPORT_RAW_DUMP$IMPORT_SITE_DIR" ] || fail 'a pass of the files alone must not prepare a database load'
    grep -Fq 'No dump in a pass of the files alone' "$TEST_DIR/fetch.out" || fail 'the missing dump must be explained'
    if grep -Fq 'native directory import requires MariaDB 11.8' "$TEST_DIR/fetch.out"; then fail 'the database format must not matter without a dump'; fi
    [ "$(stat -c %Y "$marker")" -lt "$(($(date +%s) - 30))" ] || fail 'the record of the same source must keep its time'
    # The same function still exports a dump first on a full pass.
    : > "$TEST_DIR/calls"
    IMPORT_FILES_ONLY=no IMPORT_REMOTE_DATABASE_FORMAT=sql
    # A later .env reload changes the variable, not the open SSH session.
    IMPORT_SSH_PORT=22 IMPORT_REMOTE_PORT=2222
    import_remote_dump() { echo dump >> "$TEST_DIR/calls"; printf 'new export\n' > "$3"; }
    import_fetch_remote > "$TEST_DIR/fetch.out" 2>&1 || fail "a full pass failed: $(cat "$TEST_DIR/fetch.out")"
    provided "$TEST_DIR/fetch.out"
    [ "$(paste -sd' ' "$TEST_DIR/calls")" = "dump files $TEST_DIR/www/example.test links $TEST_DIR/www/example.test" ] ||
        fail "a full pass must dump first: $(cat "$TEST_DIR/calls")"
    # Links that changed during the transfer stop the pass there.
    import_remote_recheck_links() { echo "links $2" >> "$TEST_DIR/calls"; return 1; }
    : > "$TEST_DIR/calls"
    if (import_fetch_remote) > "$TEST_DIR/fetch.out" 2>&1; then fail 'changed links must stop the pass'; fi
    if grep -q 'Site files in' "$TEST_DIR/fetch.out"; then fail "changed links must stop the pass before it reports the files in: $(cat "$TEST_DIR/fetch.out")"; fi
)
pass 'the transfer of a pass of the files alone receives no dump and keeps the staged one'

# import_files_only from the inspection to the report, with the containers
# of the installation running: only docker ps is asked, .env stays as it
# is, the completed import and the running copy are pointed out.
extract prompt_read import_files_only > "$TEST_DIR/files-only.sh"
# shellcheck source=/dev/null
source "$TEST_DIR/files-only.sh"
(
    cd "$TEST_DIR"
    DOMAIN=example.test HEADLESS=y RED='' GREEN='' YELLOW='' CYAN='' NC=''
    IMPORT_DATABASE_FORMAT_REQUEST=auto IMPORT_LIB=unused
    printf 'DOMAIN=example.test\nCOMPOSE_PROJECT_NAME=kvs-example-test\nKVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\n' > .env
    KVS_DOMAIN_OVERRIDE=''
    # shellcheck source=/dev/null
    source "$TEST_DIR/load-domain.sh"
    cp .env env.copy
    import_inspect_remote() { echo inspect >> "$TEST_DIR/calls"; }
    import_fetch_remote() { echo fetch >> "$TEST_DIR/calls"; }
    docker() {
        echo "docker $*" >> "$TEST_DIR/docker-calls"
        [ "$1" = ps ] || return 1
        [ "${FIXTURE_RUNNING:-no}" = no ] || echo 0123456789ab
    }
    : > "$TEST_DIR/calls"
    : > "$TEST_DIR/docker-calls"
    FIXTURE_RUNNING=yes import_files_only > "$TEST_DIR/files-only.out" 2>&1 || fail "the pass failed: $(cat "$TEST_DIR/files-only.out")"
    provided "$TEST_DIR/files-only.out"
    for statement in 'With rsync, files deleted on the old server are removed here.' 'With tar, files deleted or renamed on the old server remain here under their old names.'; do
        grep -Fq "$statement" "$TEST_DIR/files-only.out" || fail "missing files-only transport notice"
        grep -Fq "$statement" "$ROOT_DIR/README.md" || fail "missing files-only transport documentation"
    done
    [ "$(paste -sd' ' "$TEST_DIR/calls")" = 'inspect fetch' ] || fail "the pass must inspect then fetch: $(cat "$TEST_DIR/calls")"
    if grep -v '^docker ps -q --filter label=com.docker.compose.project=kvs-example-test$' "$TEST_DIR/docker-calls"; then
        fail 'the pass of the files alone may only look at the containers'
    fi
    cmp -s .env env.copy || fail '.env changed'
    grep -Fq 'An import completed here on 2026-10-01T10:00:00Z' "$TEST_DIR/files-only.out" || fail 'the completed import must be pointed out'
    grep -Fq 'Never run this once the site is live here' "$TEST_DIR/files-only.out" || fail 'the risk after the cutover must be spelled out'
    grep -Fq 'no dump was received, the database and the containers were left as they were' "$TEST_DIR/files-only.out" || fail 'missing report'
    grep -Fq 'The containers of kvs-example-test still run on these files' "$TEST_DIR/files-only.out" || fail 'the running copy must be pointed out'
    for saved_domain in "DOMAIN='example.test'" 'DOMAIN="example.test"' 'DOMAIN=example.test # current site' \
        'DOMAIN=EXAMPLE.TEST' 'export DOMAIN=example.test'; do
        printf '%s\nCOMPOSE_PROJECT_NAME=kvs-example-test\nKVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\n' "$saved_domain" > .env
        # shellcheck source=/dev/null
        source "$TEST_DIR/load-domain.sh"
        cp .env env.copy
        FIXTURE_RUNNING=yes import_files_only > "$TEST_DIR/files-only.out" 2>&1 || fail 'the pass of the files alone failed'
        provided "$TEST_DIR/files-only.out"
        grep -Fq 'An import completed here on 2026-10-01T10:00:00Z' "$TEST_DIR/files-only.out" || fail "a completed import was hidden by domain syntax: $saved_domain"
        grep -Fq 'The containers of kvs-example-test still run on these files' "$TEST_DIR/files-only.out" || fail 'the running copy warning disappeared'
        cmp -s .env env.copy || fail 'recognizing the saved domain changed .env'
    done
    # Saved project identity follows the same parsed file as the domain.
    # A project-looking line in another value is never a container target.
    for project_form in plain quoted exported commented indented duplicate reference real_fake fake_only absent inherited empty; do
        printf 'DOMAIN=example.test\nKVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\n' > .env
        expected_project=kvs-example-test
        case "$project_form" in
            plain|real_fake) echo 'COMPOSE_PROJECT_NAME=kvs-example-test' >> .env ;;
            quoted) echo "COMPOSE_PROJECT_NAME='kvs-example-test'" >> .env ;;
            exported) echo 'export COMPOSE_PROJECT_NAME=kvs-example-test' >> .env ;;
            commented) echo 'COMPOSE_PROJECT_NAME=kvs-example-test # saved project' >> .env ;;
            indented) echo '  COMPOSE_PROJECT_NAME=kvs-example-test' >> .env ;;
            duplicate) printf 'COMPOSE_PROJECT_NAME=kvs-decoy\nexport COMPOSE_PROJECT_NAME=kvs-example-test\n' >> .env ;;
            reference) printf 'PROJECT_SEED=kvs-example-test\nCOMPOSE_PROJECT_NAME="${PROJECT_SEED}"\n' >> .env ;;
            fake_only|absent|inherited) expected_project='' ;;
            empty) echo "COMPOSE_PROJECT_NAME=''" >> .env; expected_project='' ;;
        esac
        case "$project_form" in
            real_fake|fake_only) printf '%s\n' 'KEEP="first' 'COMPOSE_PROJECT_NAME=kvs-decoy' 'last"' >> .env ;;
        esac
        unset COMPOSE_PROJECT_NAME
        [ "$project_form" != inherited ] || export COMPOSE_PROJECT_NAME=kvs-inherited
        # shellcheck source=/dev/null
        source "$TEST_DIR/load-domain.sh"
        cp .env env.copy
        : > "$TEST_DIR/docker-calls"
        FIXTURE_RUNNING=yes import_files_only > "$TEST_DIR/files-only.out" 2>&1 || fail "$project_form files-only failed"
        if [ -n "$expected_project" ]; then
            [ "$(cat "$TEST_DIR/docker-calls")" = "docker ps -q --filter label=com.docker.compose.project=$expected_project" ] ||
                fail "$project_form inspected another project"
            grep -Fq "The containers of $expected_project still run on these files" "$TEST_DIR/files-only.out" ||
                fail "$project_form hid the running project warning"
        else
            [ ! -s "$TEST_DIR/docker-calls" ] || fail "$project_form invented a saved project"
            if grep -Fq 'still run on these files' "$TEST_DIR/files-only.out"; then fail "$project_form invented a running project"; fi
        fi
        cmp -s .env env.copy || fail "$project_form changed saved settings"
    done
    printf 'DOMAIN=example.test\nCOMPOSE_PROJECT_NAME=kvs-example-test\nKVS_IMPORT_COMPLETED=2026-10-01T10:00:00Z\n' > .env
    # shellcheck source=/dev/null
    source "$TEST_DIR/load-domain.sh"
    : > "$TEST_DIR/calls"
    FIXTURE_RUNNING=no import_files_only > "$TEST_DIR/files-only.out" 2>&1
    provided "$TEST_DIR/files-only.out"
    if grep -Fq 'still run on these files' "$TEST_DIR/files-only.out"; then fail 'no running copy, no warning'; fi
    # Another domain's installation: its completion and its containers are not this site's.
    : > "$TEST_DIR/calls"
    DOMAIN=other.test FIXTURE_RUNNING=yes import_files_only > "$TEST_DIR/files-only.out" 2>&1
    provided "$TEST_DIR/files-only.out"
    if grep -Eq 'An import completed here|still run on these files' "$TEST_DIR/files-only.out"; then
        fail "another domain's installation was taken for this one"
    fi
    # Interactive runs confirm first; no stops before the transfer.
    : > "$TEST_DIR/calls"
    unset HEADLESS
    (import_files_only < <(echo n)) > "$TEST_DIR/files-only.out" 2>&1 || fail 'a cancelled pass must end quietly'
    provided "$TEST_DIR/files-only.out"
    grep -Fq 'Cancelled.' "$TEST_DIR/files-only.out" || fail "a cancelled pass must say so: $(cat "$TEST_DIR/files-only.out")"
    [ "$(cat "$TEST_DIR/calls")" = inspect ] || fail "a cancelled pass must not transfer: $(cat "$TEST_DIR/calls")"
)
pass 'the pass of the files alone reports, looks at the containers only, and keeps .env'

# The inspection of a pass of the files alone: no take-over, no source
# rewrites, no database needed.
fresh_destination
printf '%s\n' "$A" > "$marker"
echo video > "$TEST_DIR/www/example.test/video.mp4"
FIXTURE_DB_OK=no inspect && fail 'a full pass must refuse a database that does not answer'
IMPORT_FILES_ONLY=yes FIXTURE_DB_OK=no inspect || fail "a pass of the files alone needs no database: $(cat "$TEST_DIR/inspect.out")"
if grep -Fxq 'tool zstd' "$TEST_DIR/calls"; then fail 'a pass of the files alone needs no dump compressor'; fi
IMPORT_FILES_ONLY=yes FIXTURE_REWRITES=source inspect || fail "source rewrites failed: $(cat "$TEST_DIR/inspect.out")"
if grep -Fxq rewrites "$TEST_DIR/calls"; then fail 'a pass of the files alone writes no rewrites'; fi
FIXTURE_REWRITES=source inspect || fail "source rewrites failed on a full pass: $(cat "$TEST_DIR/inspect.out")"
grep -Fxq rewrites "$TEST_DIR/calls" || fail 'a full pass must still check the source rewrites'
mkdir -p "$TEST_DIR/www/dev.example.test"
rm -f "$marker"
rm -rf "$TEST_DIR/www/example.test"
if IMPORT_FILES_ONLY=yes FIXTURE_REUSE="$TEST_DIR/www/dev.example.test" inspect; then fail 'a pass of the files alone took a site over'; fi
grep -Fq 'IMPORT_FILES_ONLY does not take over' "$TEST_DIR/inspect.out" || fail "missing reason: $(cat "$TEST_DIR/inspect.out")"
if grep -q '^take-over ' "$TEST_DIR/calls"; then fail 'the take-over ran'; fi
FIXTURE_REUSE="$TEST_DIR/www/dev.example.test" inspect || fail "take-over inspection failed"
grep -Fxq 'take-over inspect' "$TEST_DIR/calls" || fail 'a full pass must check take-over eligibility'
pass 'the inspection of a pass of the files alone takes nothing over, writes no rewrites and needs no database'

# A link leading out of the site on the old server stops a headless pass
# before anything is written here or transferred, on both entries, and
# IMPORT_EXTERNAL_LINKS=copy lets it go on. The set agreed to is kept in
# .env: the next pass, a later one into the filled directory, searches the
# links again and goes on when they are the same, stops when they changed,
# and forgets the set when none is left to ask about. A contents directory
# on another disk needs nothing set. Another value stops the run before
# the old server is asked anything.
fresh_destination
for links_entry in normal files-only; do
    links_dir="$TEST_DIR/links-$links_entry"
    mkdir -p "$links_dir"
    printf 'DOMAIN=example.test\n' > "$links_dir/.env"
    chmod 600 "$links_dir/.env"
    cp "$links_dir/.env" "$TEST_DIR/expected-env"
    rm -f "$marker"
    rm -rf "$TEST_DIR/www/example.test"/*
    links_status=0
    FIXTURE_INSPECT_DIR="$links_dir" FIXTURE_ENTRY="$links_entry" FIXTURE_LINKS=yes FIXTURE_EXCLUDE=cache inspect || links_status=$?
    [ "$links_status" = 1 ] || fail "$links_entry: a link leading out must stop a headless pass: $(cat "$TEST_DIR/inspect.out")"
    grep -Fq 'file       contents/leak -> /etc/shadow' "$TEST_DIR/inspect.out" || fail "$links_entry: the link must be listed: $(cat "$TEST_DIR/inspect.out")"
    grep -Fq 'directory  contents/videos_sources -> /mnt/disk2/sources (contents on another disk)' "$TEST_DIR/inspect.out" ||
        fail "$links_entry: the accepted layout must be listed as such: $(cat "$TEST_DIR/inspect.out")"
    grep -Fq 'IMPORT_EXTERNAL_LINKS=copy' "$TEST_DIR/inspect.out" || fail "$links_entry: the refusal must name the way to agree"
    if grep -Eq '^(rewrites|confirmation|transfer|entry-success)$' "$TEST_DIR/calls"; then fail "$links_entry: the pass went on past the link"; fi
    cmp -s "$TEST_DIR/expected-env" "$links_dir/.env" || fail "$links_entry: .env changed before the question"
    FIXTURE_INSPECT_DIR="$links_dir" FIXTURE_ENTRY="$links_entry" FIXTURE_LINKS=yes FIXTURE_EXCLUDE=cache FIXTURE_EXTERNAL_LINKS=copy inspect ||
        fail "$links_entry: IMPORT_EXTERNAL_LINKS=copy must let the pass go on: $(cat "$TEST_DIR/inspect.out")"
    grep -Fxq transfer "$TEST_DIR/calls" || fail "$links_entry: the agreed pass must reach its transfer"
    grep -Fxq "IMPORT_EXTERNAL_LINKS_ACCEPTED=$FIXTURE_DIGEST_A" "$links_dir/.env" || fail "$links_entry: the agreed set must be kept in .env: $(cat "$links_dir/.env")"
    grep -q '^IMPORT_EXTERNAL_LINKS=' "$links_dir/.env" && fail "$links_entry: IMPORT_EXTERNAL_LINKS itself is never kept"
    # The next pass, into the directory the first one filled.
    printf '%s\n' "$A" > "$marker"
    echo video > "$TEST_DIR/www/example.test/video.mp4"
    FIXTURE_INSPECT_DIR="$links_dir" FIXTURE_ENTRY="$links_entry" FIXTURE_FROM_SAVED=yes FIXTURE_LINKS=yes inspect ||
        fail "$links_entry: the same links must let the next pass go on headless: $(cat "$TEST_DIR/inspect.out")"
    [ "$(budget)" = skip ] || fail "$links_entry: the next pass must be a later one: $(budget)"
    grep -Fq 'The same links as an earlier pass accepted' "$TEST_DIR/inspect.out" || fail "$links_entry: the remembered set must be said: $(cat "$TEST_DIR/inspect.out")"
    grep -Fxq transfer "$TEST_DIR/calls" || fail "$links_entry: the next pass must reach its transfer"
    links_status=0
    FIXTURE_INSPECT_DIR="$links_dir" FIXTURE_ENTRY="$links_entry" FIXTURE_FROM_SAVED=yes FIXTURE_LINKS=yes FIXTURE_LINKS_DIGEST="$FIXTURE_DIGEST_B" inspect || links_status=$?
    [ "$links_status" = 1 ] || fail "$links_entry: changed links must stop the next pass: $(cat "$TEST_DIR/inspect.out")"
    if grep -Fxq transfer "$TEST_DIR/calls"; then fail "$links_entry: changed links must stop before the transfer"; fi
    grep -Fxq "IMPORT_EXTERNAL_LINKS_ACCEPTED=$FIXTURE_DIGEST_A" "$links_dir/.env" || fail "$links_entry: a refused pass must keep the agreed set"
    FIXTURE_INSPECT_DIR="$links_dir" FIXTURE_ENTRY="$links_entry" FIXTURE_FROM_SAVED=yes FIXTURE_LAYOUT=yes inspect ||
        fail "$links_entry: a contents directory on another disk must go on headless: $(cat "$TEST_DIR/inspect.out")"
    grep -Fxq transfer "$TEST_DIR/calls" || fail "$links_entry: the layout pass must reach its transfer"
    grep -q '^IMPORT_EXTERNAL_LINKS_ACCEPTED=' "$links_dir/.env" && fail "$links_entry: a set with nothing to ask about is forgotten: $(cat "$links_dir/.env")"
done
FIXTURE_EXTERNAL_LINKS=yes inspect && fail 'another IMPORT_EXTERNAL_LINKS value must be refused'
grep -Fq 'IMPORT_EXTERNAL_LINKS takes copy or nothing' "$TEST_DIR/inspect.out" || fail "missing reason: $(cat "$TEST_DIR/inspect.out")"
if grep -q '^budget' "$TEST_DIR/calls"; then fail 'a wrong IMPORT_EXTERNAL_LINKS must stop the run before the detection'; fi
pass 'links leading out of the site stop a headless pass until agreed, and the agreed set carries over to the next pass'

echo "All $passed tests of the later passes passed."
