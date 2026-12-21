#!/bin/bash
# shellcheck disable=SC2016,SC2034,SC2329  # Literal code of setup.sh; the variables and stubs are used by the extracted functions.
# kvsctl manages an installation from the moment it adopts it: kvsctl adopt
# writes kvsctl/state.json beside the docker directory, and the first
# release kvsctl installs adds docker-compose.release.yml, which pins the
# images. setup.sh then keeps the MariaDB series (kvsctl upgrade
# --mariadb-series changes it, with a backup) and records in MARIADB_VERSION
# the series of the MariaDB image kvsctl runs, and keeps the PHP series
# (kvsctl upgrade installs the images of a new one). Only the release
# override needs the Docker Compose that reads it. Any other installation
# behaves as before kvsctl: the MariaDB question, the PHP series it picks,
# no word about kvsctl. Every installation needs Compose 2.10.0: this
# script starts the services with "up --pull missing" (2.8.0 and newer) and
# passes values through the environment, which 2.8.0 and 2.9.0 let .env
# override.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d -t kvs-setup-kvsctl.XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

awk '
    /^readonly SUPPORTED_PHP_VERSIONS=/ || /^SETUP_SCRIPT_DIR=/ { print }
    $0 == "kvsctl_manages_stack() {" || $0 == "compose_version_at_least() {" || $0 == "preflight_checks() {" ||
        $0 == "kvsctl_keep_mariadb_series() {" || $0 == "choose_mariadb_version() {" ||
        $0 == "kvsctl_note_php_change() {" || $0 == "preflight_kernel_writeback_status() {" ||
        $0 == "php_version_is_supported() {" || $0 == "kvs_documented_php_version() {" ||
        $0 == "setup_kvs_archive() {" || $0 == "saved_php_version() {" || $0 == "version_at_least() {" ||
        $0 == "refuse_unbuildable_kvs_php() {" || $0 == "select_php_version() {" || $0 == "set_php_bases() {" ||
        $0 == "set_env_value() {" || $0 == "remove_env_value() {" { capture = 1 }
    capture { print }
    capture && /^}$/ { capture = 0 }
' "$ROOT_DIR/docker/setup.sh" > "$TEST_DIR/functions.sh"
# shellcheck source=/dev/null
source "$TEST_DIR/functions.sh"
declare -F kvsctl_manages_stack preflight_checks kvsctl_keep_mariadb_series choose_mariadb_version \
    kvsctl_note_php_change > /dev/null ||
    fail 'setup.sh must define kvsctl_manages_stack, preflight_checks, kvsctl_keep_mariadb_series, choose_mariadb_version and kvsctl_note_php_change'

CYAN='' GREEN='' RED='' YELLOW='' NC=''
DOCKER_DIR="$TEST_DIR/root/docker"
mkdir -p "$TEST_DIR/bin"
cp "$ROOT_DIR/docker/bin/resolve-bases.sh" "$TEST_DIR/bin/resolve-bases.sh"
cp "$ROOT_DIR/docker/images.lock" "$TEST_DIR/images.lock"

# workdir <kind>: the docker directory setup.sh runs from, in an
# installation root. "adopted" holds the record kvsctl adopt writes and no
# release override yet, "release" both, "override" the release override
# alone, "plain" neither, and "stray" a kvsctl directory without a record.
workdir() {
    rm -rf "${TEST_DIR:?}/root"
    mkdir -p "$DOCKER_DIR"
    case "$1" in
        adopted|release|stray) mkdir -p "$TEST_DIR/root/kvsctl" ;;
    esac
    case "$1" in
        adopted|release) printf '{}\n' > "$TEST_DIR/root/kvsctl/state.json" ;;
    esac
    case "$1" in
        release|override) printf 'services: {}\n' > "$DOCKER_DIR/docker-compose.release.yml" ;;
    esac
    cd "$DOCKER_DIR"
}

# One definition of "managed": the record of kvsctl adopt, or the release
# override.
for kind in adopted release override; do
    workdir "$kind"
    kvsctl_manages_stack || fail "an installation with the $kind files of kvsctl must count as managed"
done
for kind in plain stray; do
    workdir "$kind"
    if kvsctl_manages_stack; then fail "a $kind installation must not count as managed"; fi
done
echo 'PASS: an installation is managed from kvsctl adopt on'

# The preflight on a host whose Compose plugin is the given version.
preflight() (
    COMPOSE=$1
    DEV_MODE='' PREFLIGHT_BYPASS='' IMPORT_MODE=false
    docker() {
        case "$1" in
            --version) echo 'Docker version 29.0.0, build test' ;;
            compose) echo "Docker Compose version v${COMPOSE}" ;;
        esac
    }
    preflight_free_disk_gb() { echo '40 /'; }
    free() {
        echo '               total        used        free      shared  buff/cache   available'
        echo 'Mem:            8000        1000        5000           0        2000        7000'
    }
    check_internet() { return 0; }
    uname() { echo 7.2.9; }
    curl() { :; }
    unzip() { :; }
    ss() { :; }
    preflight_checks < /dev/null
)

# accepts <kind> <compose version>
accepts() {
    workdir "$1"
    preflight "$2" > "$TEST_DIR/out" 2>&1 ||
        fail "a $1 installation must accept Docker Compose $2: $(cat "$TEST_DIR/out")"
    grep -Fxq "✓ Docker Compose installed: $2" "$TEST_DIR/out" || fail "the Compose line is missing: $(cat "$TEST_DIR/out")"
}

# refuses <kind> <compose version> <reason>
refuses() {
    workdir "$1"
    if preflight "$2" > "$TEST_DIR/out" 2>&1; then
        fail "a $1 installation must refuse Docker Compose $2: $(cat "$TEST_DIR/out")"
    fi
    grep -Fxq "✗ Docker Compose $2 is too old" "$TEST_DIR/out" || fail "the old Compose must be named: $(cat "$TEST_DIR/out")"
    grep -Fq "$3" "$TEST_DIR/out" || fail "the refusal must say why: $(cat "$TEST_DIR/out")"
}

setup_reason='this script starts the services with docker compose up --pull missing (Docker Compose 2.8.0 and newer) and passes values to Compose through the environment, which 2.8.0 and 2.9.0 let .env override'
override_reason='kvsctl manages this installation, and its release override needs Docker Compose 2.19.0 or newer'
for old in 2.7.0 2.8.0 2.9.0; do
    refuses plain "$old" "$setup_reason"
done
accepts plain 2.10.0
accepts plain 2.20.2
# An adopted installation still builds its images from the compose file:
# no release override to read yet.
refuses adopted 2.9.0 "$setup_reason"
accepts adopted 2.10.0
# 2.18 reads "build: !reset null" as a build from a directory named null;
# 2.19.0 is the first that clears the build section.
refuses release 2.18.1 "$override_reason"
accepts release 2.19.0
for candidate in 2.19.0-rc1 2.19.0-rc.1 2.19.0~rc1 2.19.0+ds1~rc1; do
    refuses release "$candidate" "$override_reason"
done
for build in 2.19.0+ds1 2.19.0-1 2.19.0+ds1-0ubuntu1~22.04.1 2.19.0-desktop.1 2.20.0~rc1; do
    accepts release "$build"
done
refuses release 2.18.1+ds1 "$override_reason"
refuses release 2.020.0 "$override_reason"
refuses override 2.18.1 "$override_reason"
echo 'PASS: Docker Compose 2.10.0 for every installation, 2.19.0 once a release override is there'

# choose <kind> <MARIADB_VERSION> [KEEP_VERSION] [KVS_MARIADB_IMAGE]: the
# MariaDB selection on a .env with those values, with select_mariadb_version
# recording that it ran. The .env it started from is kept in env.before.
choose() (
    workdir "$1"
    printf 'MARIADB_VERSION=%s\n' "$2" > .env
    if [ -n "${4:-}" ]; then
        printf 'KVS_MARIADB_IMAGE=%s\n' "$4" >> .env
    fi
    cp .env "$TEST_DIR/env.before"
    MARIADB_VERSION=$2 KEEP_VERSION=${3:-} KVS_MARIADB_IMAGE=${4:-}
    MARIADB_VERSION_CONFIRMED='' MARIADB_DEFAULT_VERSION=12.3
    select_mariadb_version() { echo 'select_mariadb_version ran'; }
    choose_mariadb_version < /dev/null
)
env_unchanged() { cmp -s "$TEST_DIR/env.before" "$DOCKER_DIR/.env"; }
digest="sha256:$(printf '%064d' 0 | tr 0 a)"

for kind in adopted release; do
    choose "$kind" 11.8 n > "$TEST_DIR/out" 2>&1 || fail "the selection failed: $(cat "$TEST_DIR/out")"
    if grep -Fq 'select_mariadb_version ran' "$TEST_DIR/out"; then
        fail "the MariaDB series was offered for change on a $kind installation"
    fi
    grep -Fq 'kvsctl manages this installation, so MariaDB stays on 11.8.' "$TEST_DIR/out" ||
        fail "the series kept must be named: $(cat "$TEST_DIR/out")"
    grep -Fq 'kvsctl upgrade --mariadb-series <series> changes the series' "$TEST_DIR/out" ||
        fail "the way to change the series must be named: $(cat "$TEST_DIR/out")"
    grep -Fq 'that backup is the way back to 11.8.' "$TEST_DIR/out" ||
        fail "the way back must be named: $(cat "$TEST_DIR/out")"
    env_unchanged || fail "MARIADB_VERSION must stay when kvsctl names no MariaDB image: $(cat "$DOCKER_DIR/.env")"
    choose "$kind" 12.3 > "$TEST_DIR/out" 2>&1 || fail "the selection failed: $(cat "$TEST_DIR/out")"
    if grep -Fq 'select_mariadb_version ran' "$TEST_DIR/out"; then
        fail "the default series was offered for change on a $kind installation"
    fi
done

# kvsctl moved the series to 12.3 with KVS_MARIADB_IMAGE: MARIADB_VERSION
# names the series that runs, or the check of the data volume would take
# the 12.3 volume for a downgrade from 11.8.
choose release 11.8 '' "mariadb:12.3.3@${digest}" > "$TEST_DIR/out" 2>&1 ||
    fail "the selection failed: $(cat "$TEST_DIR/out")"
if grep -Fq 'select_mariadb_version ran' "$TEST_DIR/out"; then
    fail "the MariaDB series was offered for change on an installation kvsctl manages"
fi
grep -Fq 'MARIADB_VERSION read 11.8; it now reads 12.3, the series of the image' "$TEST_DIR/out" ||
    fail "the new MARIADB_VERSION must be reported: $(cat "$TEST_DIR/out")"
grep -Fq 'MariaDB stays on 12.3.' "$TEST_DIR/out" || fail "the series that runs must be named: $(cat "$TEST_DIR/out")"
if ! { [ "$(grep -c '^MARIADB_VERSION=' "$DOCKER_DIR/.env")" -eq 1 ] &&
    grep -Fxq 'MARIADB_VERSION=12.3' "$DOCKER_DIR/.env" &&
    grep -Fxq "KVS_MARIADB_IMAGE=mariadb:12.3.3@${digest}" "$DOCKER_DIR/.env"; }; then
    fail "MARIADB_VERSION must name the series of KVS_MARIADB_IMAGE: $(cat "$DOCKER_DIR/.env")"
fi
choose release 11.8 '' "mariadb:11.8.9@${digest}" > "$TEST_DIR/out" 2>&1 ||
    fail "the selection failed: $(cat "$TEST_DIR/out")"
env_unchanged || fail "a MARIADB_VERSION that names the series that runs must stay: $(cat "$DOCKER_DIR/.env")"
if grep -Fq 'now reads' "$TEST_DIR/out"; then fail "nothing changed, nothing must be reported: $(cat "$TEST_DIR/out")"; fi

# Without kvsctl, the questions stay what they were.
choose plain 12.3 > "$TEST_DIR/out" 2>&1 || fail "the selection failed: $(cat "$TEST_DIR/out")"
grep -Fq 'select_mariadb_version ran' "$TEST_DIR/out" || fail "the default series must still offer the list"
choose plain 11.8 n > "$TEST_DIR/out" 2>&1 || fail "the selection failed: $(cat "$TEST_DIR/out")"
grep -Fq 'select_mariadb_version ran' "$TEST_DIR/out" || fail "declining to keep 11.8 must still offer the list"
choose plain 11.8 Y "mariadb:12.3.3@${digest}" > "$TEST_DIR/out" 2>&1 ||
    fail "the selection failed: $(cat "$TEST_DIR/out")"
grep -Fxq 'Keeping MariaDB 11.8' "$TEST_DIR/out" || fail "keeping 11.8 must still be said: $(cat "$TEST_DIR/out")"
if grep -Fq 'kvsctl' "$TEST_DIR/out"; then fail "an installation kvsctl does not manage must not hear of it"; fi
env_unchanged || fail "without kvsctl, .env must stay as the operator left it: $(cat "$DOCKER_DIR/.env")"
echo 'PASS: setup.sh keeps the MariaDB series kvsctl runs, records it in MARIADB_VERSION, and asks as before otherwise'

# php_version_in_env: the one PHP_VERSION line of .env, or a failure.
php_version_in_env() {
    [ "$(grep -c '^PHP_VERSION=' "$DOCKER_DIR/.env")" -eq 1 ] || return 1
    sed -n 's/^PHP_VERSION=//p' "$DOCKER_DIR/.env"
}

# note <kind> <PHP_VERSION before> <PHP_VERSION after>
note() (
    workdir "$1"
    printf 'IONCUBE=YES\nPHP_VERSION=%s\n' "$3" > .env
    # The production caller has already loaded the selected version.
    # shellcheck source=/dev/null
    source .env
    KVSCTL_PHP_CHANGE=''
    kvsctl_note_php_change "$2"
    printf 'repeated at the end: %s\n' "$KVSCTL_PHP_CHANGE"
)

kept_message="kvsctl manages this installation, so PHP stays on 8.1 instead of the 8.3 selected above. To move the site to PHP 8.3, set PHP_VERSION=8.3 in .env and run 'kvsctl upgrade', which installs the images of that series."
for kind in adopted release; do
    note "$kind" 8.1 8.3 > "$TEST_DIR/out" 2>&1 || fail "the note failed: $(cat "$TEST_DIR/out")"
    [ "$(php_version_in_env)" = 8.1 ] ||
        fail "a $kind installation must keep its PHP series: $(cat "$DOCKER_DIR/.env")"
    grep -Fxq 'IONCUBE=YES' "$DOCKER_DIR/.env" || fail "the rest of .env must stay: $(cat "$DOCKER_DIR/.env")"
    grep -Fxq "$kept_message" "$TEST_DIR/out" || fail "the series kept and the way to change it must be said: $(cat "$TEST_DIR/out")"
    grep -Fxq "repeated at the end: $kept_message" "$TEST_DIR/out" ||
        fail "the note must be kept for the end of the setup: $(cat "$TEST_DIR/out")"
done
note release 8.1 8.1 > "$TEST_DIR/out" 2>&1 || fail "the note failed: $(cat "$TEST_DIR/out")"
[ "$(cat "$TEST_DIR/out")" = 'repeated at the end: ' ] || fail "an unchanged PHP_VERSION needs no note: $(cat "$TEST_DIR/out")"
[ "$(php_version_in_env)" = 8.1 ] || fail "an unchanged PHP_VERSION must stay: $(cat "$DOCKER_DIR/.env")"
note release '' 8.3 > "$TEST_DIR/out" 2>&1 || fail "the note failed: $(cat "$TEST_DIR/out")"
[ "$(cat "$TEST_DIR/out")" = 'repeated at the end: ' ] || fail "a .env without a PHP series keeps the one picked: $(cat "$TEST_DIR/out")"
[ "$(php_version_in_env)" = 8.3 ] || fail "a .env without a PHP series keeps the one picked: $(cat "$DOCKER_DIR/.env")"
note plain 8.1 8.3 > "$TEST_DIR/out" 2>&1 || fail "the note failed: $(cat "$TEST_DIR/out")"
[ "$(cat "$TEST_DIR/out")" = 'repeated at the end: ' ] ||
    fail "setup.sh builds the new series itself without kvsctl: $(cat "$TEST_DIR/out")"
[ "$(php_version_in_env)" = 8.3 ] || fail "without kvsctl the series picked must stay: $(cat "$DOCKER_DIR/.env")"
grep -Fq 'if [ -n "${KVSCTL_PHP_CHANGE:-}" ]; then' "$ROOT_DIR/docker/setup.sh" ||
    fail "the end of the setup must repeat the PHP note"
echo 'PASS: an installation kvsctl manages keeps its PHP series and is pointed at kvsctl upgrade'

# The PHP selection of the setup flow itself, from the PHP_VERSION it
# starts with to the bases it pins: the note runs after the selection and
# before the bases are written, so a managed installation keeps its series
# and its bases, and any other gets the series picked.
awk '
    /^# Reload .env to get user.s IonCube choice/ { capture = 1 }
    capture { print }
    capture && $0 == "set_php_bases" { exit }
' "$ROOT_DIR/docker/setup.sh" > "$TEST_DIR/php-flow.sh"
grep -Fxq 'set_php_bases' "$TEST_DIR/php-flow.sh" ||
    fail "setup.sh must capture PHP_VERSION_BEFORE_SETUP and then pin the bases: $(cat "$TEST_DIR/php-flow.sh")"

# Read the persisted series and exact lock references in a fresh process.
php_bases_match() (
    local expected="$1" actual fpm cli
    cd "$DOCKER_DIR"
    fpm=$("$TEST_DIR/bin/resolve-bases.sh" --get php-fpm "$expected") || return 1
    cli=$("$TEST_DIR/bin/resolve-bases.sh" --get php-cli "$expected") || return 1
    actual=$(env -u PHP_VERSION -u PHP_FPM_BASE -u PHP_CLI_BASE bash -c \
        'source .env; printf "%s\n%s\n%s" "$PHP_VERSION" "$PHP_FPM_BASE" "$PHP_CLI_BASE"') || return 1
    [ "$actual" = "$(printf '%s\n%s\n%s' "$expected" "$fpm" "$cli")" ]
)

# php_flow <kind> [KVS version] [encoding] [requested PHP]: actual loading,
# selection and pinned-base resolution, starting from a saved PHP 8.1.
php_flow() (
    workdir "$1"
    mkdir kvs-archive
    touch "kvs-archive/KVS_${2:-7.0.2}_[example.test].zip"
    printf 'PHP_VERSION=8.1\nIONCUBE=%s\n' "${3:-NO}" > .env
    KVSCTL_PHP_CHANGE=''
    HEADLESS=y KVS_PHP_VERSION=${4-8.3} IMPORT_MODE=false DOMAIN=example.test
    # shellcheck source=/dev/null
    source "$TEST_DIR/php-flow.sh"
)

php_flow release > "$TEST_DIR/out" 2>&1 || fail "the PHP selection failed: $(cat "$TEST_DIR/out")"
grep -Fq "PHP stays on 8.1 instead of the 8.3 selected above" "$TEST_DIR/out" ||
    fail "the setup flow must tell a managed installation that its PHP series stays: $(cat "$TEST_DIR/out")"
php_bases_match 8.1 ||
    fail "a managed installation must get the bases of the series it keeps: $(cat "$TEST_DIR/out")"
[ "$(php_version_in_env)" = 8.1 ] || fail "the setup flow must keep the PHP series of a managed installation: $(cat "$DOCKER_DIR/.env")"
php_flow adopted > "$TEST_DIR/out" 2>&1 || fail "the PHP selection failed: $(cat "$TEST_DIR/out")"
php_bases_match 8.1 ||
    fail "an adopted installation must keep its PHP series: $(cat "$TEST_DIR/out")"
php_flow plain > "$TEST_DIR/out" 2>&1 || fail "the PHP selection failed: $(cat "$TEST_DIR/out")"
php_bases_match 8.3 ||
    fail "an installation kvsctl does not manage must get the series picked: $(cat "$TEST_DIR/out")"
if grep -Fq 'kvsctl' "$TEST_DIR/out"; then fail "an installation kvsctl does not manage must not hear of it: $(cat "$TEST_DIR/out")"; fi
echo 'PASS: the setup flow notes a PHP change after the selection and before the bases'

# 7.0.3 must select and persist 8.3 without an explicit override, including
# both image bases. A release-managed installation keeps its existing
# images and must report the required kvsctl upgrade instead.
php_flow plain 7.0.3 YES '' > "$TEST_DIR/out" 2>&1 || fail "the 7.0.3 PHP selection failed: $(cat "$TEST_DIR/out")"
php_bases_match 8.3 || fail "7.0.3 must persist PHP 8.3 and its matching image bases: $(cat "$TEST_DIR/out")"
php_flow release 7.0.3 YES '' > "$TEST_DIR/out" 2>&1 || fail "the managed 7.0.3 PHP selection failed: $(cat "$TEST_DIR/out")"
php_bases_match 8.1 || fail "a managed 7.0.3 installation must keep its existing PHP images"
grep -Fq "$kept_message" "$TEST_DIR/out" || fail "a managed 7.0.3 installation must explain how to upgrade to PHP 8.3"
echo 'PASS: 7.0.3 persists PHP 8.3 and its bases, or reports the managed upgrade'

# Export, duplicate precedence and multiline values are interpreted by
# the real loader before selection. The resolver must use the version
# selected or restored, while inherited-only input is not a saved series.
for kind in plain adopted; do
    for php_form in exported indented quoted commented duplicate interpolated real_fake export_fake absent inherited; do
        (
            workdir "$kind"
            mkdir kvs-archive
            touch 'kvs-archive/KVS_7.0.2_[example.test].zip'
            printf 'IONCUBE=NO\nEXTRA=preserved\n' > .env
            saved=8.3
            case "$php_form" in
                exported|export_fake) echo 'export PHP_VERSION=8.3' >> .env ;;
                indented) echo '  PHP_VERSION=8.3' >> .env ;;
                quoted) echo "PHP_VERSION='8.3'" >> .env ;;
                commented) echo 'PHP_VERSION=8.3 # saved series' >> .env ;;
                duplicate) printf 'PHP_VERSION=8.2\nPHP_VERSION=8.3\n' >> .env ;;
                interpolated) printf 'PHP_SERIES_SEED=8.3\nPHP_VERSION="${PHP_SERIES_SEED}"\n' >> .env ;;
                real_fake) echo 'PHP_VERSION=8.3' >> .env ;;
                absent|inherited) saved='' ;;
            esac
            case "$php_form" in
                real_fake|export_fake) printf 'KEEP="first\nPHP_VERSION=8.4\nlast"\n' >> .env ;;
            esac
            chmod 600 .env
            unset PHP_VERSION PHP_FPM_BASE PHP_CLI_BASE
            [ "$php_form" != inherited ] || export PHP_VERSION=8.4
            HEADLESS=y KVS_PHP_VERSION=8.1 IMPORT_MODE=false DOMAIN=example.test KVSCTL_PHP_CHANGE=''
            # shellcheck source=/dev/null
            source "$TEST_DIR/php-flow.sh"
            expected=8.1
            if [ "$kind" = adopted ] && [ -n "$saved" ]; then expected=$saved; fi
            php_bases_match "$expected" || fail "$kind/$php_form selected inconsistent PHP bases"
            # The actual build follows later reloads of these settings.
            # shellcheck source=/dev/null
            source .env
            [ "$PHP_VERSION" = "$expected" ] || fail 'the reloaded PHP series changed'
            case "$php_form" in
                exported|export_fake|inherited)
                    [ "$(printenv PHP_VERSION)" = "$expected" ] || fail 'the selected exported PHP series is stale' ;;
            esac
            case "$php_form" in
                real_fake|export_fake)
                    [ "$KEEP" = $'first\nPHP_VERSION=8.4\nlast' ] || fail 'PHP selection changed an unrelated multiline value' ;;
            esac
            grep -Fxq EXTRA=preserved .env || fail 'PHP selection changed another setting'
            [ "$(stat -c %a .env)" = 600 ] || fail 'PHP selection changed saved file permissions'
        ) > "$TEST_DIR/php-syntax.out" 2>&1 || fail "$kind/$php_form failed: $(cat "$TEST_DIR/php-syntax.out")"
    done
done
echo 'PASS: parsed saved PHP series, selection and locked bases agree for ordinary and adopted installations'

# kvsctl backup and kvsctl restore run on any installation, adopted or not,
# and every kvsctl run that changes one holds kvsctl/lock; one that did not
# finish leaves kvsctl/journal.json, from which kvsctl recover finishes or
# undoes it. setup.sh must not start containers beside it: it stops right
# after its root check, before its logs and anything else, and names the
# reason, and for the journal the way out when recover leaves the run to be
# finished by hand. A run that holds the lock while its journal is there is
# running, not interrupted. A check that cannot take the lock (flock fails)
# cannot tell, and stops too. A lock no run holds, one held shared as
# kvsctl status holds it while it reads, or no kvsctl at all stops nothing.
# A setup that goes on holds the lock shared until it ends, so a kvsctl run
# started meanwhile, which takes it exclusive, is refused: each stand-in
# asks for it as kvsctl does and logs whether it was free. On an
# installation kvsctl never ran on the setup makes the lock file as kvsctl
# makes it. The copy here passes the root check (the suite runs as a user)
# and keeps its logs in the case; docker, curl, gum and ss are stand-ins
# that log their calls, and a Docker without Compose ends a run that got
# past the check in the preflight. An update of kvs-install.sh stopped
# outright leaves the kvsctl/ of the installation in
# <install dir>.kvsctl.XXXXXX, and moves it back on its next run only into
# an installation with no kvsctl/ or an empty one: beside such a kvsctl/
# set aside (aside), with an empty kvsctl/ of the installation too
# (aside-empty), the setup stops before it makes the lock and names the
# move that puts it back. Beside a kvsctl/ the installation has of its own
# (aside-own, and aside-dot where it holds only a dotfile), or a holding
# directory with only backups/ in it (aside-backups), nothing it makes
# keeps them out, and it goes on.
mkdir -p "$TEST_DIR/stub"
for tool in docker curl gum ss; do
    cat > "$TEST_DIR/stub/$tool" <<'EOF'
#!/bin/bash
printf '%s %s\n' "${0##*/}" "$*" >> "$SETUP_CALLS"
if [ -e "$KVSCTL_LOCK" ]; then
    if /usr/bin/flock --exclusive --nonblock "$KVSCTL_LOCK" true; then
        echo 'kvsctl-lock free' >> "$SETUP_CALLS"
    else
        echo 'kvsctl-lock held' >> "$SETUP_CALLS"
    fi
fi
if [ -e "$SCRIPTS_LOCK" ]; then
    if /usr/bin/flock --exclusive --nonblock "$SCRIPTS_LOCK" true; then
        echo 'scripts-lock free' >> "$SETUP_CALLS"
    else
        echo 'scripts-lock held' >> "$SETUP_CALLS"
    fi
fi
case "${0##*/} $*" in
    'docker --version') echo 'Docker version 29.0.0, build test' ;;
    'docker compose '*) exit 1 ;;
esac
exit 0
EOF
    chmod +x "$TEST_DIR/stub/$tool"
done
# A flock that fails other than on a held lock: it cannot open the file.
mkdir -p "$TEST_DIR/flock-fails" "$TEST_DIR/flock-fails-exclusive"
printf '#!/bin/bash\necho "flock: cannot open lock file" >&2\nexit 66\n' > "$TEST_DIR/flock-fails/flock"
chmod +x "$TEST_DIR/flock-fails/flock"
# One that fails on the exclusive lock of setup.sh and reconfigure.sh only.
printf '#!/bin/bash\nif [ "$1" = --exclusive ]; then echo "flock: cannot lock" >&2; exit 66; fi\nexec /usr/bin/flock "$@"\n' \
    > "$TEST_DIR/flock-fails-exclusive/flock"
chmod +x "$TEST_DIR/flock-fails-exclusive/flock"

# setup_run <case> <kvsctl files: none, idle, watched, running,
# interrupted, both, unknown, aside, aside-empty, aside-own, aside-dot or
# aside-backups> [arguments of setup.sh]

# interrupted, both or unknown; or scripts, a run of reconfigure.sh holding
# .kvs-scripts.lock, or scripts-unknown, a flock failing on that lock>
# [arguments of setup.sh]
setup_run() {
    local case_root="$TEST_DIR/kvsctl-run/$1" files="$2" path="$TEST_DIR/stub:/usr/bin:/bin"
    shift 2
    rm -rf "$case_root" "$case_root".kvsctl.*
    mkdir -p "$case_root/docker/lib"
    cp "$ROOT_DIR/docker/lib/host-validation.sh" "$case_root/docker/lib/"
    # shellcheck disable=SC2016  # The EUID test is matched literally.
    sed -e "s|/opt/kvs/logs|${case_root}/logs|g" -e 's/if \[ "$EUID" -ne 0 \]; then/if false; then/' \
        "$ROOT_DIR/docker/setup.sh" > "$case_root/docker/setup.sh"
    case "$files" in
        idle | watched | running | interrupted | both | unknown | aside-own)
            mkdir -p "$case_root/kvsctl"
            : > "$case_root/kvsctl/lock"
            ;;
        aside-empty) mkdir -p "$case_root/kvsctl" ;;
        aside-dot) mkdir -p "$case_root/kvsctl" && : > "$case_root/kvsctl/.keep" ;;
    esac
    case "$files" in
        aside | aside-empty | aside-own | aside-dot)
            mkdir -p "$case_root.kvsctl.Ab12Cd/kvsctl/logs"
            printf 'backup\n' > "$case_root.kvsctl.Ab12Cd/kvsctl/logs/20261007-010000-backup.log"
            printf '{"action":"restore"}\n' > "$case_root.kvsctl.Ab12Cd/kvsctl/journal.json"
            ;;
        aside-backups)
            mkdir -p "$case_root.kvsctl.Ab12Cd/backups"
            printf 'dump\n' > "$case_root.kvsctl.Ab12Cd/backups/backup-unknown-20261007-010000.tar"
            ;;
    esac
    [ "$files" != unknown ] || path="$TEST_DIR/flock-fails:$path"
    [ "$files" != scripts-unknown ] || path="$TEST_DIR/flock-fails-exclusive:$path"
    [ "$files" != scripts ] || : > "$case_root/docker/.kvs-scripts.lock"
    case "$files" in
        interrupted | both) printf '{"action":"upgrade"}\n' > "$case_root/kvsctl/journal.json" ;;
    esac
    : > "$TEST_DIR/calls"
    (
        case "$files" in
            # Held as kvsctl holds it, on a descriptor of its own.
            running | both) exec 9< "$case_root/kvsctl/lock" && flock --exclusive 9 ;;
            # Held as kvsctl status holds it while it reads.
            watched) exec 9< "$case_root/kvsctl/lock" && flock --shared 9 ;;
            # Held as a run of reconfigure.sh holds it.
            scripts) exec 8< "$case_root/docker/.kvs-scripts.lock" && flock --exclusive 8 ;;
        esac
        cd "$case_root/docker"
        SETUP_CALLS="$TEST_DIR/calls" KVSCTL_LOCK="$case_root/kvsctl/lock" SCRIPTS_LOCK="$case_root/docker/.kvs-scripts.lock" \
            PATH="$path" bash ./setup.sh "$@" < /dev/null
    ) > "$TEST_DIR/out" 2> "$TEST_DIR/err"
}

# refused <case> <kvsctl files> <reason> [arguments of setup.sh]
refused() {
    local name="$1" case_root="$TEST_DIR/kvsctl-run/$1" files="$2" reason="$3" status=0
    shift 3
    setup_run "$name" "$files" "$@" || status=$?
    [ "$status" -eq 1 ] || fail "setup.sh $* went on beside kvsctl ($files, status $status): $(cat "$TEST_DIR/out" "$TEST_DIR/err")"
    grep -Fxq "ERROR: $reason Nothing was changed." "$TEST_DIR/err" ||
        fail "setup.sh $* does not say why it stops ($files): $(cat "$TEST_DIR/err")"
    [ ! -s "$TEST_DIR/calls" ] || fail "setup.sh $* ran commands beside kvsctl ($files): $(cat "$TEST_DIR/calls")"
    [ ! -e "$case_root/logs" ] || fail "setup.sh $* wrote its logs beside kvsctl ($files)"
    [ ! -s "$TEST_DIR/out" ] || fail "setup.sh $* printed more than the refusal ($files): $(cat "$TEST_DIR/out")"
}

running_reason="kvsctl is running on this installation (it holds $TEST_DIR/kvsctl-run/%s/kvsctl/lock): wait until it is done; 'kvsctl status' shows what it does."
interrupted_reason="an interrupted kvsctl run left $TEST_DIR/kvsctl-run/%s/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes setup.sh, remove that file, then run setup.sh again."
unknown_reason="could not tell whether kvsctl is running: flock $TEST_DIR/kvsctl-run/%s/kvsctl/lock failed with status 66."
scripts_reason="another setup.sh, reconfigure.sh or site-manager.sh run is changing this installation (it holds $TEST_DIR/kvsctl-run/%s/docker/.kvs-scripts.lock): wait until it is done."
scripts_unknown_reason="could not tell whether setup.sh, reconfigure.sh or site-manager.sh runs: flock $TEST_DIR/kvsctl-run/%s/docker/.kvs-scripts.lock failed with status 66."
# shellcheck disable=SC2059  # The reasons are the formats.
for args in '' '--dev' '--resume-import'; do
    name=${args:-plain}
    name=${name#--}
    refused "running-$name" running "$(printf "$running_reason" "running-$name")" $args
    refused "both-$name" both "$(printf "$running_reason" "both-$name")" $args
    refused "interrupted-$name" interrupted "$(printf "$interrupted_reason" "interrupted-$name")" $args
    refused "unknown-$name" unknown "$(printf "$unknown_reason" "unknown-$name")" $args
    for files in aside aside-empty; do
        case_root="$TEST_DIR/kvsctl-run/$files-$name"
        refused "$files-$name" "$files" "$case_root.kvsctl.Ab12Cd/kvsctl holds the files of kvsctl that kvs-install.sh set aside for an update and has not moved back to $case_root/kvsctl: the update still runs, was stopped before it could, or could not move them, and the lock this setup makes there would keep them out. Once no update runs, run kvs-install.sh again, which moves them back first, or move them back yourself: mv -T -- $case_root.kvsctl.Ab12Cd/kvsctl $case_root/kvsctl. Then run setup.sh again." $args
        if [ "$files" = aside ] && { [ -e "$case_root/kvsctl" ] || [ -L "$case_root/kvsctl" ]; }; then
            fail "setup.sh $args made $case_root/kvsctl beside the kvsctl/ an update set aside: $(ls -lA "$case_root/kvsctl")"
        fi
        if [ "$files" = aside-empty ] && [ -n "$(ls -A "$case_root/kvsctl")" ]; then
            fail "setup.sh $args wrote into the empty kvsctl/ beside the kvsctl/ an update set aside: $(ls -lA "$case_root/kvsctl")"
        fi
        [ "$(ls -A "$case_root.kvsctl.Ab12Cd/kvsctl")" = "$(printf 'journal.json\nlogs')" ] ||
            fail "setup.sh $args changed the kvsctl/ an update set aside: $(ls -lA "$case_root.kvsctl.Ab12Cd/kvsctl")"
    done

    # F1: a run of reconfigure.sh (or of another setup.sh) holds the lock
    # both take exclusive; one that cannot be checked stops the run too.
    refused "scripts-$name" scripts "$(printf "$scripts_reason" "scripts-$name")" $args
    refused "scripts-unknown-$name" scripts-unknown "$(printf "$scripts_unknown_reason" "scripts-unknown-$name")" $args
done

for files in idle watched none aside-own aside-dot aside-backups; do
    status=0
    setup_run "past-$files" "$files" || status=$?
    [ "$status" -eq 1 ] || fail "the stand-in Docker without Compose must end the run ($files, status $status): $(cat "$TEST_DIR/out" "$TEST_DIR/err")"
    grep -Fq 'Pre-flight Checks' "$TEST_DIR/out" ||
        fail "setup.sh did not get past the check of kvsctl ($files): $(cat "$TEST_DIR/out" "$TEST_DIR/err")"
    if grep -Fq 'kvsctl' "$TEST_DIR/out" "$TEST_DIR/err"; then
        fail "an installation kvsctl does not run on must not hear of it ($files): $(cat "$TEST_DIR/out" "$TEST_DIR/err")"
    fi
    if ! grep -Fxq 'kvsctl-lock held' "$TEST_DIR/calls" || grep -Fxq 'kvsctl-lock free' "$TEST_DIR/calls"; then
        fail "a kvsctl run could take the lock while setup.sh ran ($files): $(cat "$TEST_DIR/calls")"
    fi
    if ! grep -Fxq 'scripts-lock held' "$TEST_DIR/calls" || grep -Fxq 'scripts-lock free' "$TEST_DIR/calls"; then
        fail "a reconfigure.sh run could take .kvs-scripts.lock while setup.sh ran ($files): $(cat "$TEST_DIR/calls")"
    fi
    scripts_lock="$TEST_DIR/kvsctl-run/past-$files/docker/.kvs-scripts.lock"
    /usr/bin/flock --exclusive --nonblock "$scripts_lock" true ||
        fail "setup.sh kept .kvs-scripts.lock after it ended ($files)"
    [ "$(stat -c %a "$scripts_lock")" = 600 ] || fail "setup.sh made .kvs-scripts.lock with mode $(stat -c %a "$scripts_lock"), not 600"
    lock="$TEST_DIR/kvsctl-run/past-$files/kvsctl/lock"
    /usr/bin/flock --exclusive --nonblock "$lock" true ||
        fail "setup.sh kept the kvsctl lock after it ended ($files)"
    case "$files" in
        none | aside-backups)
            if [ "$(stat -c %a "${lock%/lock}" "$lock" | tr '\n' ' ')" != '750 600 ' ]; then
                fail "setup.sh made the kvsctl lock with modes $(stat -c %a "${lock%/lock}" "$lock" | tr '\n' ' '), not 750 600 as kvsctl ($files)"
            fi
            ;;
    esac
done
echo 'PASS: setup.sh starts nothing while kvsctl runs or after a kvsctl run that did not finish, and holds the lock while it runs'
echo 'PASS: setup.sh starts nothing while another setup.sh or reconfigure.sh runs, and holds .kvs-scripts.lock while it runs'

# Step 1 of the setup builds the images Compose builds on this stack: all
# of them on a checkout, Manticore only when it is enabled, and none on a
# stack kvsctl installed a release on, whose docker-compose.release.yml
# pins the image of every service the release builds and clears its build
# section, as kvsctl-release writes it. There the setup says that nothing
# is to be built, where Compose only warned "No services to build". A
# configuration Compose cannot read is left to the build, which says why.
# The docker CLI is a stand-in that logs every call and hands config to the
# real Docker Compose, which renders copies of the real compose files
# without a daemon.
unset COMPOSE_FILE COMPOSE_PROFILES COMPOSE_PROJECT_NAME
REAL_DOCKER=$(type -P docker) || fail 'docker is required to render the compose files'
export REAL_DOCKER BUILD_CALLS="$TEST_DIR/build-calls"
mkdir -p "$TEST_DIR/build-bin"
cat > "$TEST_DIR/build-bin/docker" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$BUILD_CALLS"
[ "$1 $2" != 'compose config' ] || exec "$REAL_DOCKER" "$@"
exit 0
EOF
chmod +x "$TEST_DIR/build-bin/docker"
awk '
    $0 == "compose_services_to_build() {" || $0 == "setup_build_images() {" { capture = 1 }
    capture { print }
    capture && /^}$/ { capture = 0 }
' "$ROOT_DIR/docker/setup.sh" > "$TEST_DIR/build-functions.sh"

# build_images <stack> <ENABLE_MANTICORE>: Step 1 on a copy of the docker
# directory, a "checkout" as kvs-install.sh clones it, a "release" stack
# with the release override and the images kvsctl writes to .env, or an
# "unreadable" one, whose .env lacks those images.
build_images() (
    local stack="$1" dir="$TEST_DIR/build-$1" digest
    digest="sha256:$(printf 'a%.0s' {1..64})"
    rm -rf "$dir"
    mkdir -p "$dir"
    cp -R "$ROOT_DIR/docker/." "$dir/"
    printf '%s\n' DOMAIN=example.com SITE_PREFIX=kvs-example MARIADB_ROOT_PASSWORD=root-password \
        MARIADB_PASSWORD=site-password > "$dir/.env"
    if [ "$stack" != checkout ]; then
        cat > "$dir/docker-compose.release.yml" <<EOF
services:
  nginx:
    build: !reset null
    image: "ghcr.io/example/kvs-install/nginx:26.10.0@${digest}"
  php-fpm:
    build: !reset null
    image: "\${KVS_PHP_FPM_IMAGE:?kvsctl writes it to .env when it applies a release}"
  mariadb:
    image: "\${KVS_MARIADB_IMAGE:?kvsctl writes it to .env when it applies a release}"
  manticore:
    build: !reset null
    image: "ghcr.io/example/kvs-install/manticore:26.10.0@${digest}"
  cron:
    build: !reset null
    image: "\${KVS_CRON_IMAGE:?kvsctl writes it to .env when it applies a release}"
  kvs-init:
    build: !reset null
    image: "ghcr.io/example/kvs-install/init:26.10.0@${digest}"
EOF
        echo 'COMPOSE_FILE=docker-compose.yml:docker-compose.release.yml' >> "$dir/.env"
    fi
    if [ "$stack" = release ]; then
        printf '%s\n' "KVS_PHP_FPM_IMAGE=ghcr.io/example/kvs-install/php:26.10.0-php8.1@${digest}" \
            "KVS_CRON_IMAGE=ghcr.io/example/kvs-install/cron:26.10.0-php8.1@${digest}" \
            "KVS_MARIADB_IMAGE=mariadb:11.8.9@${digest}" >> "$dir/.env"
    fi
    : > "$BUILD_CALLS"
    cd "$dir"
    PATH="$TEST_DIR/build-bin:$PATH"
    progress_bar() { :; }
    run_step() { shift && "$@"; }
    ENABLE_MANTICORE=$2
    DOCKER_BUILD_FLAGS=''
    # shellcheck source=/dev/null
    source "$TEST_DIR/build-functions.sh"
    setup_build_images
)
builds() { grep '^compose build' "$BUILD_CALLS" | paste -sd'|' -; }

build_images checkout false > "$TEST_DIR/out" 2>&1 || fail "Step 1 failed on a checkout: $(cat "$TEST_DIR/out")"
[ "$(builds)" = 'compose build php-fpm|compose build cron|compose build nginx kvs-init' ] ||
    fail "a checkout must build every image but Manticore's: $(cat "$BUILD_CALLS")"
build_images checkout true > "$TEST_DIR/out" 2>&1 || fail "Step 1 failed on a checkout: $(cat "$TEST_DIR/out")"
[ "$(builds)" = 'compose build php-fpm|compose build cron|compose build nginx kvs-init manticore' ] ||
    fail "a checkout with search must build the Manticore image too: $(cat "$BUILD_CALLS")"
if grep -Fq 'nothing to build' "$TEST_DIR/out"; then fail "a checkout builds its images: $(cat "$TEST_DIR/out")"; fi

build_images release true > "$TEST_DIR/out" 2>&1 || fail "Step 1 failed on a release stack: $(cat "$TEST_DIR/out")"
[ -z "$(builds)" ] || fail "a release stack must build none of the images its release pins: $(cat "$BUILD_CALLS")"
for line in 'PHP-FPM container: its image is pinned, nothing to build' \
    'Cron container: its image is pinned, nothing to build' \
    'Nginx and initialization containers: their images are pinned, nothing to build'; do
    grep -Fxq "  ✓ $line" "$TEST_DIR/out" || fail "a release stack must say what it does not build: $(cat "$TEST_DIR/out")"
done

build_images unreadable true > "$TEST_DIR/out" 2>&1 || fail "Step 1 failed: $(cat "$TEST_DIR/out")"
[ "$(builds)" = 'compose build php-fpm|compose build cron|compose build nginx kvs-init manticore' ] ||
    fail "a configuration Compose cannot read must be left to the build: $(cat "$BUILD_CALLS")"
echo 'PASS: setup.sh builds the images Compose builds, none on a stack that runs the images of a release'
