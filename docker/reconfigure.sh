#!/bin/bash
# KVS Docker Reconfiguration Script
# Applies .env changes without full reinstall

set -e
set -o pipefail
RUNTIME_ACTION=""
MANTICORE_ACTION=""
IMPORT_WATCH=no

# Keep help and option validation available from anywhere, before any check
# that assumes an installed stack.
while [[ $# -gt 0 ]]; do
    case $1 in
        --manticore)
            [ -z "$RUNTIME_ACTION" ] || { echo "ERROR: choose one operation" >&2; exit 1; }
            case "${2:-}" in enable|disable|status) MANTICORE_ACTION=$2 ;; *) echo "ERROR: use --manticore enable|disable|status" >&2; exit 1 ;; esac
            RUNTIME_ACTION=manticore
            shift 2
            ;;
        --import-status)
            [ -z "$RUNTIME_ACTION" ] || { echo "ERROR: choose one operation" >&2; exit 1; }
            RUNTIME_ACTION=import-status
            shift
            ;;
        --writeback-status)
            [ -z "$RUNTIME_ACTION" ] || { echo "ERROR: choose one operation" >&2; exit 1; }
            RUNTIME_ACTION=writeback-status
            shift
            ;;
        --watch)
            IMPORT_WATCH=yes
            shift
            ;;
        --help)
            cat << 'EOF'
KVS Docker Reconfiguration Script

USAGE:
    ./reconfigure.sh [OPTIONS]

DESCRIPTION:
    Applies the settings currently stored in .env to a running
    installation, without reinstalling it. It synchronizes the TLS
    services, rewrites the KVS server URLs when USE_WWW or the public
    HTTPS port changed, recreates Nginx with the updated environment,
    and verifies the persisted state afterwards.

    CLOUDFLARE_ENABLED=true restores visitor IPs for direct Cloudflare
    connections in single-site mode. Install a release whose Nginx image
    supports this setting first, or rebuild Nginx on a source checkout.

    Switching MODE between single and multi is not handled here,
    because it requires the orchestration performed by setup.sh.
    Neither is a domain change: a DOMAIN other than the one the running
    site was created with is refused before anything changes, here and
    by --manticore enable and disable. setup.sh changes the domain.

OPTIONS:
    --help      Show this help message
    --manticore enable|disable|status
                Manage search on an installed site without rerunning setup.
                Enable builds every index from the current database before
                Manticore answers, configures KVS and verifies it; run
                again while that build runs, it waits for it.
                Disable restores KVS search and keeps the index volume.
                Status also fails, and prints why, when a build of the
                indexes at a start failed.
    --import-status [--watch]
                Inspect MariaDB startup/import activity without changing it.
                --watch refreshes until TCP is ready, without a deadline
                unless MARIADB_WAIT_SECONDS is set to a positive value.
    --writeback-status
                Look at the kernel for 5 seconds, without changing
                anything: whether it still moves the cached inodes of
                removed cgroups, as after the last pass of a site of
                millions of files, and what to do when it does. Exits 1
                when the kernel is busy with it.

REQUIREMENTS:
    Run it from the docker directory of the installation. The .env file
    must exist and the stack must already be running. --manticore enable
    and disable need Docker Compose 2.13.0 or newer. Nothing is changed
    while kvsctl runs on the installation, nor while a kvsctl run that did
    not finish left kvsctl/journal.json: run 'kvsctl recover', or remove
    that file where recover says to finish by hand. The status options
    run anyway.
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
if [ "$IMPORT_WATCH" = yes ] && [ "$RUNTIME_ACTION" != import-status ]; then
    echo "ERROR: --watch goes with --import-status" >&2
    exit 1
fi

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# Must run from docker directory
script_path=$(realpath -e -- "${BASH_SOURCE[0]}") || exit 1
script_dir=${script_path%/*}
if [ ! . -ef "$script_dir" ] || [ ! -f docker-compose.yml ]; then
    echo -e "${RED}ERROR: Run from docker directory${NC}"
    exit 1
fi

# kvsctl changes the stack under its lock, kvsctl/lock beside the docker
# directory, and a run of it that did not finish leaves kvsctl/journal.json,
# from which kvsctl recover finishes or undoes that run: containers changed
# meanwhile, or before that recover, are not the ones kvsctl expects. Both
# are refused before anything changes. When recover cannot finish a run, it
# leaves the run to be finished by hand and the journal to be removed: the
# refusal says so, or this script and recover would each send the operator
# to the other. The script then holds that lock shared until it ends, on a
# descriptor of its own: a kvsctl run takes it exclusive, so one started
# meanwhile is refused (exit 6) instead of changing the stack beside this
# script, while kvsctl status, which reads it shared, still answers. The
# children of the script inherit the descriptor, and so hold it as long as
# they run. On an installation kvsctl never ran on, the lock file is made
# the way kvsctl makes it. setup.sh and kvs-install.sh do the same.
# An update of kvs-install.sh sets kvsctl/ aside in
# <install dir>.kvsctl.XXXXXX while it swaps the copy, and one stopped
# outright (kill -9, a power cut), or whose move back failed, leaves it
# there, where kvsctl does not look: the next run of kvs-install.sh moves
# it back, but only into an installation with no kvsctl/ or an empty one.
# The lock file made here would keep it out, its logs and the journal of a
# run to recover with it, so the script is refused until it is back.
# Beside a kvsctl/ the installation has of its own, it could not go back
# anyway: the script goes on.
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
            echo "ERROR: ${holding}/kvsctl holds the files of kvsctl that kvs-install.sh set aside for an update and has not moved back to ${root}/kvsctl: the update still runs, was stopped before it could, or could not move them, and the lock this script makes there would keep them out. Once no update runs, run kvs-install.sh again, which moves them back first, or move them back yourself: ${move}. Then run reconfigure.sh again. Nothing was changed." >&2
            return 1
        done
    fi
    if [ ! -e "$lock" ]; then
        if ! { [ -d "$root/kvsctl" ] || mkdir -m 0750 "$root/kvsctl"; } || ! (umask 077 && : >> "$lock"); then
            echo "ERROR: could not create ${lock}, the lock kvsctl and this script share. Nothing was changed." >&2
            return 1
        fi
    fi
    if ! exec {KVSCTL_LOCK_FD}< "$lock"; then
        echo "ERROR: could not open ${lock}, the lock kvsctl and this script share. Nothing was changed." >&2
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
        echo "ERROR: an interrupted kvsctl run left ${root}/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes reconfigure.sh, remove that file, then run reconfigure.sh again. Nothing was changed." >&2
        return 1
    fi
}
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
# The status options only read, as kvsctl status does during a run.
case "${RUNTIME_ACTION}:${MANTICORE_ACTION}" in
    import-status:* | writeback-status:* | manticore:status) ;;
    *)
        refuse_during_kvsctl_run "${script_dir%/*}" || exit 1
        hold_scripts_lock || exit 1
        ;;
esac

# Must have .env
if [ ! -f ".env" ]; then
    echo -e "${RED}ERROR: .env not found${NC}"
    exit 1
fi

# Load environment
inherited_tables_prefix=${TABLES_PREFIX:-}
unset CLOUDFLARE_ENABLED COMPOSE_PROFILES PROJECT_HTTPS_PORT PROJECT_HTTPS_PORT_PINNED TABLES_PREFIX
# shellcheck source=/dev/null
source .env
DOMAIN="${DOMAIN:-}"
# The table prefix of the site, as the setup wrote it from setup.php.
saved_tables_prefix=${TABLES_PREFIX:-}
TABLES_PREFIX=${TABLES_PREFIX:-$inherited_tables_prefix}
TABLES_PREFIX="${TABLES_PREFIX:-ktvs_}"
if [[ ! "$TABLES_PREFIX" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
    if [ -n "$saved_tables_prefix" ] && LC_ALL=C.UTF-8 expr + "$TABLES_PREFIX" : '[[:alnum:]_]\{1,32\}$' >/dev/null; then
        echo "WARNING: keeping non-ASCII TABLES_PREFIX '$TABLES_PREFIX' only because this site already uses it. To migrate, rename the database tables and update tables_prefix in setup.php and TABLES_PREFIX in .env together." >&2
    else
        echo "ERROR: TABLES_PREFIX in .env must be 1 to 32 identifier characters (ASCII letters, digits or underscores), got '$TABLES_PREFIX'" >&2
        exit 1
    fi
fi
# Compose reads it as a duration with its unit and rejects anything else
# for the whole project, so every docker compose command below would fail.
if [ -n "${MARIADB_STOP_GRACE_PERIOD:-}" ] && [[ ! "$MARIADB_STOP_GRACE_PERIOD" =~ ^([0-9]+(ms|s|m|h))+$ ]]; then
    echo "ERROR: MARIADB_STOP_GRACE_PERIOD in .env must be a duration with its unit, such as 600s or 15m, got '$MARIADB_STOP_GRACE_PERIOD'" >&2
    exit 1
fi

set_env_value() {
    local key="$1"
    local value="$2"
    local env_owner
    local temp_file
    local temp_owner

    if ! env_owner=$(stat -c '%u:%g' .env) ||
        ! temp_file=$(mktemp ./.env.tmp.XXXXXX); then
        return 1
    fi
    # The second expression ends the last line when an editor left it open.
    if ! sed -e "/^${key}=/d" -e "\$a\\" .env > "$temp_file" ||
        ! printf '%s=%s\n' "$key" "$value" >> "$temp_file" ||
        ! chmod 600 "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    if ! temp_owner=$(stat -c '%u:%g' "$temp_file"); then
        rm -f -- "$temp_file"
        return 1
    fi
    if [ "$temp_owner" != "$env_owner" ] &&
        ! chown "$env_owner" "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    : "${env_sync_help=$(LC_ALL=C sync --help 2>/dev/null || :)}"
    if [ "$(grep -Fxc "${key}=${value}" "$temp_file")" -ne 1 ] ||
        { [[ $env_sync_help == *--file-system* ]] && ! sync -- "$temp_file"; } ||
        ! mv -f -- "$temp_file" .env; then
        rm -f -- "$temp_file"
        return 1
    fi
    local sync_error
    local -a directory_args=()
    if [[ $env_sync_help == *--file-system* ]]; then directory_args=(-- .); fi
    if ! sync_error=$(LC_ALL=C sync "${directory_args[@]}" 2>&1); then
        case "$sync_error" in
            *": Invalid argument"|*": Operation not supported"|*": Not supported")
                if [[ $env_sync_help == *--file-system* ]] && sync; then
                    [ "$(grep -Fxc "${key}=${value}" .env)" -eq 1 ]
                    return
                fi ;;
        esac
        echo "ERROR: .env is in place but its durability is not confirmed. $sync_error" >&2
        return 1
    fi
    [ "$(grep -Fxc "${key}=${value}" .env)" -eq 1 ]
}

add_compose_profile() {
    local profile="$1"
    local profiles="${COMPOSE_PROFILES:-}"
    local filtered=""
    local item
    local -a profile_items

    IFS=',' read -r -a profile_items <<< "$profiles"
    for item in "${profile_items[@]}"; do
        [ -n "$item" ] || continue
        [ "$item" = "$profile" ] && continue
        case ",${filtered}," in
            *",${item},"*) continue ;;
        esac
        if [ -n "$filtered" ]; then
            filtered="${filtered},${item}"
        else
            filtered="$item"
        fi
    done
    if [ -n "$filtered" ]; then
        filtered="${filtered},${profile}"
    else
        filtered="$profile"
    fi
    if ! set_env_value COMPOSE_PROFILES "$filtered"; then
        return 1
    fi
    COMPOSE_PROFILES="$filtered"
    export COMPOSE_PROFILES
}

remove_compose_profile() {
    local profile="$1"
    local profiles="${COMPOSE_PROFILES:-}"
    local filtered=""
    local item
    local -a profile_items

    IFS=',' read -r -a profile_items <<< "$profiles"
    for item in "${profile_items[@]}"; do
        [ -n "$item" ] || continue
        [ "$item" = "$profile" ] && continue
        case ",${filtered}," in
            *",${item},"*) continue ;;
        esac
        if [ -n "$filtered" ]; then
            filtered="${filtered},${item}"
        else
            filtered="$item"
        fi
    done
    if ! set_env_value COMPOSE_PROFILES "$filtered"; then
        return 1
    fi
    COMPOSE_PROFILES="$filtered"
    export COMPOSE_PROFILES
}

# shellcheck source=/dev/null
source "$script_dir/lib/host-validation.sh" || exit 1

validate_domain() {
    local LC_ALL=C domain=$1
    [ "${#domain}" -le 64 ] && [[ $domain != *[A-Z]* ]] && valid_public_hostname "$domain"
}

validate_email() {
    valid_contact_address "$1"
}

parse_publish_endpoint_port() {
    local endpoint="$1"
    local host=""
    local port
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
    [ "${#port}" -le 5 ] && ((10#$port >= 1 && 10#$port <= 65535)) ||
        return 1
    PARSED_PUBLISH_PORT=$((10#$port))
}

resolve_project_https_port() {
    local endpoint="${HTTPS_PORT:-443}" bound

    case ${PROJECT_HTTPS_PORT_PINNED:-} in
        ''|true|false) ;;
        *) echo "ERROR: PROJECT_HTTPS_PORT_PINNED must be empty, true or false." >&2; return 1 ;;
    esac
    if [ "${MODE:-single}" = "multi" ]; then
        PROJECT_HTTPS_PORT=443
        PROJECT_HTTPS_PORT_PINNED=false
        return 0
    fi
    if ! parse_publish_endpoint_port "$endpoint"; then
        echo -e "${RED}ERROR: Invalid HTTPS_PORT endpoint: ${endpoint}${NC}"
        return 1
    fi
    bound=$PARSED_PUBLISH_PORT
    if [ "${SSL_PROVIDER:-}" = selfsigned ] && [ "${PROJECT_HTTPS_PORT_PINNED:-}" != false ] &&
        [ -n "${PROJECT_HTTPS_PORT:-}" ]; then
        if ! [[ "$PROJECT_HTTPS_PORT" =~ ^[0-9]{1,5}$ ]] || ! parse_publish_endpoint_port "$PROJECT_HTTPS_PORT"; then
            echo "ERROR: PROJECT_HTTPS_PORT must be a number from 1 to 65535." >&2
            return 1
        fi
        if [ -z "${PROJECT_HTTPS_PORT_PINNED:-}" ]; then
            if [ "$PARSED_PUBLISH_PORT" = "$bound" ]; then
                PROJECT_HTTPS_PORT_PINNED=false
            else
                PROJECT_HTTPS_PORT_PINNED=true
            fi
        fi
    else
        PROJECT_HTTPS_PORT_PINNED=false
    fi
    PROJECT_HTTPS_PORT="$PARSED_PUBLISH_PORT"
}

resolve_public_http_port() {
    local endpoint="${HTTP_PORT:-80}"

    if [ "${MODE:-single}" = "multi" ]; then
        PUBLIC_HTTP_PORT=80
        return 0
    fi
    if ! parse_publish_endpoint_port "$endpoint"; then
        echo -e "${RED}ERROR: Invalid HTTP_PORT endpoint: ${endpoint}${NC}"
        return 1
    fi
    PUBLIC_HTTP_PORT="$PARSED_PUBLISH_PORT"
}

include_www_for_domain() {
    local dot_count

    [ "${USE_WWW:-false}" = "true" ] && return 0
    dot_count=$(printf '%s' "$DOMAIN" | tr -cd '.' | wc -c)
    [ "$dot_count" -eq 1 ]
}

# Validate required vars and refuse mode changes that require setup orchestration.
MODE="${MODE:-single}"
SSL_PROVIDER="${SSL_PROVIDER:-letsencrypt}"
USE_WWW="${USE_WWW:-false}"
SITE_PREFIX="${SITE_PREFIX:-kvs}"

container_environment() {
    docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1"
}

# The domain the running site was created with, from the environment of its
# Nginx container, which has carried DOMAIN since the first stack, or of its
# PHP-FPM container when Nginx is not running.
installed_domain() {
    local container
    local environment
    local value

    for container in "$NGINX_CONTAINER" "$PHP_CONTAINER"; do
        grep -Fxq "$container" <<< "$RUNNING_CONTAINER_NAMES" || continue
        environment=$(container_environment "$container") || continue
        value=$(sed -n 's/^DOMAIN=//p' <<< "$environment" | tail -n 1)
        if [ -n "$value" ]; then
            printf '%s\n' "$value"
            return 0
        fi
    done
    return 1
}

# This script applies settings to the installed site and cannot move it to
# another domain: a DOMAIN other than the one the running containers were
# created with is refused, before anything changes.
refuse_edited_domain() {
    local installed

    if ! installed=$(installed_domain); then
        echo -e "${RED}ERROR: Could not tell which domain the running site serves: neither ${NGINX_CONTAINER} nor ${PHP_CONTAINER} reports a DOMAIN${NC}"
        echo "Start the Nginx container of the site (docker compose start nginx), then run reconfigure.sh again. Nothing was changed."
        return 1
    fi
    if [ "$installed" != "$DOMAIN" ]; then
        echo -e "${RED}ERROR: DOMAIN in .env is ${DOMAIN}, but the running site serves ${installed}${NC}"
        echo "reconfigure.sh cannot change the domain of an installed site: set DOMAIN=${installed} in .env again, or change the domain with setup.sh. Nothing was changed."
        return 1
    fi
}

if ! validate_domain "${DOMAIN:-}"; then
    echo -e "${RED}ERROR: DOMAIN is missing or invalid in .env. Set DOMAIN to the installed ASCII hostname (punycode for an international domain).${NC}"
    exit 1
fi
if [[ ! "$SITE_PREFIX" =~ ^[abcdefghijklmnopqrstuvwxyz0123456789][abcdefghijklmnopqrstuvwxyz0123456789_-]*$ ]] ||
    [ "${#SITE_PREFIX}" -gt 235 ]; then
    echo -e "${RED}ERROR: SITE_PREFIX is invalid in .env. Restore SITE_PREFIX to the existing Compose project name using ASCII lowercase letters, digits, hyphens or underscores.${NC}"
    exit 1
fi
if [ -z "${MARIADB_PASSWORD:-}" ]; then
    echo -e "${RED}ERROR: MARIADB_PASSWORD not set in .env${NC}"
    exit 1
fi
if [ -n "$RUNTIME_ACTION" ]; then
    case "$RUNTIME_ACTION" in
        import-status)
            # shellcheck source=/dev/null
            source "$script_dir/lib/database.sh"
            once=yes
            [ "$IMPORT_WATCH" != yes ] || once=no
            database_wait_ready "${MARIADB_WAIT_SECONDS:-0}" "$once"
            ;;
        writeback-status)
            # shellcheck source=/dev/null
            source "$script_dir/lib/import.sh"
            import_writeback_check "" 5 "$PWD"
            ;;
        manticore)
            # Enable and disable run kvs-init on the site directory and the
            # database user of DOMAIN.
            if [ "$MANTICORE_ACTION" != status ]; then
                NGINX_CONTAINER="${SITE_PREFIX:-kvs}-nginx"
                PHP_CONTAINER="${SITE_PREFIX:-kvs}-php"
                if ! RUNNING_CONTAINER_NAMES=$(docker ps --format '{{.Names}}' 2>/dev/null); then
                    echo -e "${RED}ERROR: Could not inspect running containers; nothing was changed${NC}"
                    exit 1
                fi
                refuse_edited_domain || exit 1
            fi
            # shellcheck source=/dev/null
            source "$script_dir/lib/manticore.sh"
            manticore_manage "$MANTICORE_ACTION"
            ;;
    esac
    exit $?
fi
case "${CLOUDFLARE_ENABLED:-false}" in
    true|false) ;;
    *) echo "ERROR: CLOUDFLARE_ENABLED must be true or false" >&2; exit 1 ;;
esac
if [ "${CLOUDFLARE_ENABLED:-false}" = true ] && [ "$MODE" != single ]; then
    echo "ERROR: CLOUDFLARE_ENABLED=true supports single-site mode only; Caddy multi-site is not supported" >&2
    exit 1
fi
case "$MODE" in
    single)
        if [[ ":${COMPOSE_FILE:-}:" == *":docker-compose.multi.yml:"* ]] ||
            [ -e multi-site/sites/.primary.env ] ||
            [ -L multi-site/sites/.primary.env ]; then
            echo -e "${RED}ERROR: Mode transitions must be performed with setup.sh${NC}"
            exit 1
        fi
        ;;
    multi)
        if [[ ":${COMPOSE_FILE:-}:" != *":docker-compose.multi.yml:"* ]]; then
            echo -e "${RED}ERROR: Multi-site mode requires docker-compose.multi.yml${NC}"
            echo "Run setup.sh to perform a mode transition safely."
            exit 1
        fi
        ;;
    *)
        echo -e "${RED}ERROR: Invalid MODE in .env: ${MODE}${NC}"
        exit 1
        ;;
esac
case "$SSL_PROVIDER" in
    letsencrypt|zerossl|selfsigned) ;;
    *)
        echo -e "${RED}ERROR: Invalid SSL_PROVIDER in .env: ${SSL_PROVIDER}${NC}"
        exit 1
        ;;
esac
case "$USE_WWW" in
    true|false) ;;
    *)
        echo -e "${RED}ERROR: USE_WWW must be true or false${NC}"
        exit 1
        ;;
esac
if [ "$MODE" = "multi" ] && [ "$SSL_PROVIDER" = "zerossl" ]; then
    echo -e "${RED}ERROR: Multi-site mode does not support selecting ZeroSSL explicitly${NC}"
    exit 1
fi
if [ "$MODE" = single ] && [ "$SSL_PROVIDER" != "selfsigned" ] && ! validate_email "${EMAIL:-}"; then
    echo -e "${RED}ERROR: A valid EMAIL is required for public certificates${NC}"
    exit 1
fi

resolve_project_https_port || exit $?
resolve_public_http_port || exit $?
if [ "$MODE" = "single" ] && [ "$SSL_PROVIDER" != "selfsigned" ] &&
    [ "$PUBLIC_HTTP_PORT" -ne 80 ]; then
    echo -e "${RED}ERROR: Direct ACME HTTP-01 validation requires host TCP port 80${NC}"
    exit 1
fi
export MODE SSL_PROVIDER USE_WWW SITE_PREFIX PROJECT_HTTPS_PORT
EXPECTED_SSL_SKIP=0
if [ "$SSL_PROVIDER" = "selfsigned" ] && [ "$MODE" = multi ]; then
    EXPECTED_SSL_SKIP=1
fi

echo -e "${CYAN}=== KVS Reconfiguration ===${NC}"
echo "Domain: $DOMAIN"
echo "SSL Provider: ${SSL_PROVIDER}"
echo ""

# Get container prefix
CONTAINER_PREFIX="${SITE_PREFIX:-kvs}"
PHP_CONTAINER="${CONTAINER_PREFIX}-php"
NGINX_CONTAINER="${CONTAINER_PREFIX}-nginx"
ACME_CONTAINER="${CONTAINER_PREFIX}-acme"
PENDING_MULTI_ROUTE=false
MULTI_DB_BEFORE=''
MULTI_DB_AFTER=''
MULTI_SETUP_BEFORE=''
MULTI_SETUP_AFTER=''
MULTI_PLUGIN_BEFORE=''
MULTI_PLUGIN_AFTER=''
MULTI_ROLLBACK_ARMED=false
MULTI_TRANSACTION_COMMITTED=false
CADDY_ROLLBACK_ARMED=false
CADDY_ROLLBACK_DIR=''
CADDY_ROUTE_FILE=''
CADDY_RESERVATION_FILE=''
CADDY_ROUTE_EXISTED=false
CADDY_RESERVATION_EXISTED=false
# The environment and configuration hash of each running service, kept in
# memory and never written to a file: an environment can hold the database
# password.
declare -A RUNTIME_RECORD_ENV=()
declare -A RUNTIME_RECORD_HASH=()
RUNTIME_RECREATED=false
RUNTIME_TOUCHED=()

# Check containers are running
if ! RUNNING_CONTAINER_NAMES=$(docker ps --format '{{.Names}}' 2>/dev/null); then
    echo -e "${RED}ERROR: Could not inspect running containers${NC}"
    exit 1
fi
if ! grep -Fxq "$PHP_CONTAINER" <<< "$RUNNING_CONTAINER_NAMES"; then
    echo -e "${RED}ERROR: ${PHP_CONTAINER} not running${NC}"
    exit 1
fi
# The recreations below do not start the services Nginx depends on, and the
# queries need MariaDB.
if ! grep -Fxq "${CONTAINER_PREFIX}-mariadb" <<< "$RUNNING_CONTAINER_NAMES"; then
    echo -e "${RED}ERROR: ${CONTAINER_PREFIX}-mariadb not running: start it (docker compose start mariadb, or docker compose up -d --no-deps mariadb if it was removed); nothing was changed${NC}"
    exit 1
fi
if [ "$MODE" = "multi" ]; then
    if ! grep -Fxq kvs-caddy <<< "$RUNNING_CONTAINER_NAMES"; then
        echo -e "${RED}ERROR: kvs-caddy must be running for multi-site reconfiguration${NC}"
        exit 1
    fi
    if ! docker exec kvs-caddy caddy validate --config /etc/caddy/Caddyfile \
        >/dev/null; then
        echo -e "${RED}ERROR: The current Caddy configuration is invalid${NC}"
        exit 1
    fi
    primary_tls_mode=public
    [ "$SSL_PROVIDER" != selfsigned ] || primary_tls_mode=internal
    ./multi-site/site-manager.sh caddy-live-check "$DOMAIN" "$primary_tls_mode" 8<&- 9<&- || exit 1
    PENDING_MULTI_ROUTE=true
fi

# Run MariaDB queries through stdin so neither credentials nor large SQL
# payloads appear in process arguments.
run_mariadb_query() {
    local mode="$1"
    local query="$2"
    # A 10.x server serves no TLS, which the 11.8 client refuses by default.
    local -a client_args=(--skip-ssl-verify-server-cert -h mariadb -u "$DOMAIN")

    if [ "$mode" = scalar ]; then
        client_args+=( -N -B )
    fi
    client_args+=( "$DOMAIN" )
    {
        printf '%s\n' "$MARIADB_PASSWORD"
        printf '%s\n' "$query"
    } | docker exec -i "$PHP_CONTAINER" sh -c '
        IFS= read -r MYSQL_PWD || exit 1
        export MYSQL_PWD
        exec mariadb "$@"
    ' sh "${client_args[@]}"
}

run_query() {
    run_mariadb_query normal "$1"
}

run_scalar_query() {
    run_mariadb_query scalar "$1"
}

capture_server_state() {
    run_scalar_query "SELECT CONCAT(
            server_id, '|',
            IF(urls IS NULL, 1, 0), '|',
            REPLACE(REPLACE(TO_BASE64(COALESCE(urls, '')), CHAR(10), ''), CHAR(13), ''), '|',
            IF(streaming_skip_ssl_check IS NULL, 1, 0), '|',
            COALESCE(CAST(streaming_skip_ssl_check AS CHAR), '')
        )
        FROM ${TABLES_PREFIX}admin_servers
        ORDER BY server_id;"
}

validate_server_state() {
    local snapshot="$1"
    local server_id
    local urls_null
    local urls_base64
    local skip_null
    local skip_value
    local extra
    local rows=0
    local -A seen_ids=()

    [ -n "$snapshot" ] || return 1
    while IFS='|' read -r server_id urls_null urls_base64 skip_null skip_value extra; do
        [[ "$server_id" =~ ^[0-9]+$ ]] || return 1
        [[ "$urls_null" =~ ^[01]$ ]] || return 1
        [[ "$urls_base64" =~ ^[A-Za-z0-9+/=]*$ ]] || return 1
        [[ "$skip_null" =~ ^[01]$ ]] || return 1
        [ -z "$extra" ] || return 1
        if [ "$urls_null" -eq 1 ] && [ -n "$urls_base64" ]; then
            return 1
        fi
        if [ "$skip_null" -eq 1 ]; then
            [ -z "$skip_value" ] || return 1
        else
            [[ "$skip_value" =~ ^-?[0-9]+$ ]] || return 1
        fi
        [ -z "${seen_ids[$server_id]:-}" ] || return 1
        seen_ids[$server_id]=1
        rows=$((rows + 1))
    done <<< "$snapshot"
    [ "$rows" -gt 0 ]
}

capture_php_file_state() {
    local path="$1"

    docker exec -e KVS_SNAPSHOT_PATH="$path" "$PHP_CONTAINER" php -r '
        $path = getenv("KVS_SNAPSHOT_PATH");
        if (!is_string($path) || $path === "" || is_link($path)) exit(2);
        if (!file_exists($path)) {
            echo "absent|||||", PHP_EOL;
            exit(0);
        }
        if (!is_file($path) || !is_readable($path)) exit(3);
        $contents = file_get_contents($path);
        $stat = stat($path);
        if (!is_string($contents) || !is_array($stat)) exit(4);
        printf(
            "file|%d|%d|%04o|%s|%s\n",
            $stat["uid"],
            $stat["gid"],
            $stat["mode"] & 07777,
            hash("sha256", $contents),
            base64_encode($contents)
        );
    '
}

update_php_file_guarded() {
    local path="$1"
    local update_kind="$2"
    local expected_snapshot="$3"

    printf '%s\n' "$expected_snapshot" |
        docker exec -i --user 1000:1000 \
            -e KVS_GUARDED_PATH="$path" \
            -e KVS_GUARDED_UPDATE="$update_kind" \
            -e PROJECT_URL="$SERVER_URL" \
            "$PHP_CONTAINER" php -r '
                function format_state(string $contents, array $stat, int $mode): string {
                    return sprintf(
                        "file|%d|%d|%04o|%s|%s",
                        $stat["uid"],
                        $stat["gid"],
                        $mode,
                        hash("sha256", $contents),
                        base64_encode($contents)
                    );
                }

                function snapshot(string $path): ?array {
                    clearstatcache(true, $path);
                    if (is_link($path)) return null;
                    if (!file_exists($path)) return ["absent|||||", null, null];
                    if (!is_file($path) || !is_readable($path)) return null;
                    $contents = file_get_contents($path);
                    $stat = stat($path);
                    if (!is_string($contents) || !is_array($stat)) return null;
                    $mode = $stat["mode"] & 07777;
                    return [format_state($contents, $stat, $mode), $contents, $stat];
                }

                $path = getenv("KVS_GUARDED_PATH");
                $kind = getenv("KVS_GUARDED_UPDATE");
                $projectUrl = getenv("PROJECT_URL");
                $expected = rtrim(stream_get_contents(STDIN), "\r\n");
                if (!is_string($path) || $path === "" ||
                    !is_string($kind) || !is_string($projectUrl) ||
                    !in_array($kind, ["setup", "plugin"], true)) exit(2);
                $before = snapshot($path);
                if (!is_array($before) || !hash_equals($expected, $before[0])) exit(3);
                if ($before[0] === "absent|||||") {
                    if ($kind !== "plugin") exit(4);
                    echo $before[0], PHP_EOL;
                    exit(0);
                }
                [, $contents, $stat] = $before;
                if (!is_string($contents) || !is_array($stat)) exit(5);

                if ($kind === "setup") {
                    # The forms the init accepts: either quote, any spacing.
                    $pattern = "/(\\\$config\s*\[\s*[\x27\"]project_url[\x27\"]\s*\]\s*=\s*)" .
                        "(?:\"[^\"]*\"|\x27[^\x27]*\x27)/";
                    $contents = preg_replace_callback(
                        $pattern,
                        static fn(array $match): string => $match[1] . "\"" . $projectUrl . "\"",
                        $contents,
                        -1,
                        $replacements
                    );
                    if (!is_string($contents)) exit(6);
                    if ($replacements < 1) exit(6);
                    $targetMode = $stat["mode"] & 07777;
                } else {
                    $data = @unserialize($contents, ["allowed_classes" => false]);
                    if (!is_array($data)) exit(7);
                    foreach (["outgoing_url", "outgoing_url_albums", "outgoing_url_searches"] as $key) {
                        $data[$key] = $projectUrl;
                    }
                    $contents = serialize($data);
                    $targetMode = 0600;
                }

                $targetState = format_state($contents, $stat, $targetMode);
                $temporary = tempnam(dirname($path), ".guarded.");
                if ($temporary === false) exit(8);
                $written = file_put_contents($temporary, $contents, LOCK_EX);
                $prepared = $written === strlen($contents) &&
                    @chown($temporary, (int) $stat["uid"]) &&
                    @chgrp($temporary, (int) $stat["gid"]) &&
                    chmod($temporary, $targetMode);
                $temporaryState = snapshot($temporary);
                if (!$prepared || !is_array($temporaryState) ||
                    !hash_equals($targetState, $temporaryState[0])) {
                    @unlink($temporary);
                    exit(9);
                }
                $current = snapshot($path);
                if (!is_array($current) || !hash_equals($expected, $current[0])) {
                    @unlink($temporary);
                    exit(10);
                }
                if (!rename($temporary, $path)) {
                    @unlink($temporary);
                    exit(11);
                }
                $after = snapshot($path);
                if (!is_array($after) || !hash_equals($targetState, $after[0])) exit(12);
                echo $targetState, PHP_EOL;
            '
}

validate_php_file_state() {
    local snapshot="$1"

    if [ "$snapshot" = 'absent|||||' ]; then
        return 0
    fi
    [[ "$snapshot" =~ ^file\|[0-9]+\|[0-9]+\|[0-7]{4}\|[0-9a-f]{64}\|[A-Za-z0-9+/=]+$ ]]
}

prepare_multi_application_snapshot() {
    if ! MULTI_DB_BEFORE=$(capture_server_state) ||
        ! validate_server_state "$MULTI_DB_BEFORE" ||
        ! MULTI_SETUP_BEFORE=$(capture_php_file_state \
            /var/www/kvs/admin/include/setup.php) ||
        ! validate_php_file_state "$MULTI_SETUP_BEFORE" ||
        [ "${MULTI_SETUP_BEFORE%%|*}" != file ] ||
        ! MULTI_PLUGIN_BEFORE=$(capture_php_file_state \
            /var/www/kvs/admin/data/plugins/external_search/data.dat) ||
        ! validate_php_file_state "$MULTI_PLUGIN_BEFORE"; then
        echo -e "${RED}ERROR: Could not snapshot the application state for Caddy rollback${NC}"
        return 1
    fi
}

capture_multi_application_result() {
    local current_db
    local current_setup
    local current_plugin

    if ! current_db=$(capture_server_state) ||
        ! validate_server_state "$current_db" ||
        ! current_setup=$(capture_php_file_state \
            /var/www/kvs/admin/include/setup.php) ||
        ! validate_php_file_state "$current_setup" ||
        [ "${current_setup%%|*}" != file ] ||
        ! current_plugin=$(capture_php_file_state \
            /var/www/kvs/admin/data/plugins/external_search/data.dat) ||
        ! validate_php_file_state "$current_plugin" ||
        [ "$current_db" != "$MULTI_DB_AFTER" ] ||
        [ "$current_setup" != "$MULTI_SETUP_AFTER" ] ||
        [ "$current_plugin" != "$MULTI_PLUGIN_AFTER" ]; then
        echo -e "${RED}ERROR: Could not capture the reconfigured application state${NC}"
        return 1
    fi
}

restore_php_file_state() {
    local path="$1"
    local expected_snapshot="$2"
    local target_snapshot="$3"

    printf '%s\n%s\n' "$expected_snapshot" "$target_snapshot" |
        docker exec -i -e KVS_ROLLBACK_PATH="$path" "$PHP_CONTAINER" php -r '
            function snapshot(string $path): string {
                if (is_link($path)) return "invalid";
                if (!file_exists($path)) return "absent|||||";
                if (!is_file($path) || !is_readable($path)) return "invalid";
                $contents = file_get_contents($path);
                $stat = stat($path);
                if (!is_string($contents) || !is_array($stat)) return "invalid";
                return sprintf(
                    "file|%d|%d|%04o|%s|%s",
                    $stat["uid"],
                    $stat["gid"],
                    $stat["mode"] & 07777,
                    hash("sha256", $contents),
                    base64_encode($contents)
                );
            }

            $path = getenv("KVS_ROLLBACK_PATH");
            $lines = file("php://stdin", FILE_IGNORE_NEW_LINES);
            if (!is_string($path) || $path === "" || !is_array($lines) || count($lines) !== 2) exit(2);
            [$expected, $target] = $lines;
            if (!hash_equals($expected, snapshot($path))) exit(3);
            if ($target === "absent|||||") {
                if ((file_exists($path) || is_link($path)) && !unlink($path)) exit(4);
                exit(snapshot($path) === $target ? 0 : 5);
            }
            $parts = explode("|", $target, 6);
            if (count($parts) !== 6 || $parts[0] !== "file") exit(6);
            [, $uid, $gid, $mode, $hash, $encoded] = $parts;
            if (!preg_match("/^[0-9]+$/D", $uid) ||
                !preg_match("/^[0-9]+$/D", $gid) ||
                !preg_match("/^[0-7]{4}$/D", $mode) ||
                !preg_match("/^[0-9a-f]{64}$/D", $hash)) exit(7);
            $contents = base64_decode($encoded, true);
            if (!is_string($contents) || !hash_equals($hash, hash("sha256", $contents))) exit(8);
            $temporary = tempnam(dirname($path), ".rollback.");
            if ($temporary === false) exit(9);
            $ok = file_put_contents($temporary, $contents, LOCK_EX) !== false &&
                chown($temporary, (int) $uid) &&
                chgrp($temporary, (int) $gid) &&
                chmod($temporary, octdec($mode)) &&
                rename($temporary, $path);
            if (!$ok) {
                @unlink($temporary);
                exit(10);
            }
            exit(hash_equals($target, snapshot($path)) ? 0 : 11);
        '
}

restore_server_state() {
    local target_snapshot="$1"
    local expected_snapshot="$2"
    local server_id
    local urls_null
    local urls_base64
    local skip_null
    local skip_value
    local extra
    local count=0
    local ids=''
    local url_cases=''
    local skip_cases=''
    local expected_conditions=''
    local url_expression
    local skip_expression
    local expected_urls_null
    local expected_urls_base64
    local expected_skip_null
    local expected_skip_value
    local expected_url_expression
    local expected_skip_expression
    local id_separator=''
    local condition_separator=''
    local sql
    local restored_snapshot
    local -A expected_rows=()

    validate_server_state "$target_snapshot" || return 1
    validate_server_state "$expected_snapshot" || return 1
    while IFS='|' read -r server_id urls_null urls_base64 skip_null skip_value extra; do
        expected_rows[$server_id]="${urls_null}|${urls_base64}|${skip_null}|${skip_value}"
    done <<< "$expected_snapshot"
    while IFS='|' read -r server_id urls_null urls_base64 skip_null skip_value extra; do
        [ -n "${expected_rows[$server_id]:-}" ] || return 1
        IFS='|' read -r expected_urls_null expected_urls_base64 \
            expected_skip_null expected_skip_value <<< "${expected_rows[$server_id]}"
        if [ "$urls_null" -eq 1 ]; then
            url_expression='NULL'
        else
            url_expression="FROM_BASE64('${urls_base64}')"
        fi
        if [ "$skip_null" -eq 1 ]; then
            skip_expression='NULL'
        else
            skip_expression="$skip_value"
        fi
        if [ "$expected_urls_null" -eq 1 ]; then
            expected_url_expression='NULL'
        else
            expected_url_expression="FROM_BASE64('${expected_urls_base64}')"
        fi
        if [ "$expected_skip_null" -eq 1 ]; then
            expected_skip_expression='NULL'
        else
            expected_skip_expression="$expected_skip_value"
        fi
        ids="${ids}${id_separator}${server_id}"
        url_cases="${url_cases} WHEN ${server_id} THEN ${url_expression}"
        skip_cases="${skip_cases} WHEN ${server_id} THEN ${skip_expression}"
        expected_conditions="${expected_conditions}${condition_separator}(server_id=${server_id} AND BINARY urls <=> BINARY ${expected_url_expression} AND streaming_skip_ssl_check <=> ${expected_skip_expression})"
        id_separator=','
        condition_separator=' OR '
        count=$((count + 1))
        unset 'expected_rows[$server_id]'
    done <<< "$target_snapshot"
    [ "$count" -gt 0 ] && [ "${#expected_rows[@]}" -eq 0 ] || return 1
    sql="UPDATE ${TABLES_PREFIX}admin_servers AS target
        JOIN (
            SELECT COUNT(*) AS total_count,
                COALESCE(SUM(CASE WHEN (${expected_conditions}) THEN 1 ELSE 0 END), 0) AS matching_count
            FROM ${TABLES_PREFIX}admin_servers
        ) AS guard
            ON guard.total_count=${count} AND guard.matching_count=${count}
        SET target.urls = CASE target.server_id${url_cases} ELSE target.urls END,
            target.streaming_skip_ssl_check = CASE target.server_id${skip_cases} ELSE target.streaming_skip_ssl_check END
        WHERE target.server_id IN (${ids});"
    run_query "$sql" || return 1
    restored_snapshot=$(capture_server_state) || return 1
    [ "$restored_snapshot" = "$target_snapshot" ]
}

rollback_multi_application_state() {
    local current_db
    local current_setup
    local current_plugin
    local rollback_status=0

    if ! current_db=$(capture_server_state) ||
        ! validate_server_state "$current_db" ||
        ! current_setup=$(capture_php_file_state \
            /var/www/kvs/admin/include/setup.php) ||
        ! validate_php_file_state "$current_setup" ||
        ! current_plugin=$(capture_php_file_state \
            /var/www/kvs/admin/data/plugins/external_search/data.dat) ||
        ! validate_php_file_state "$current_plugin" ||
        [ "$current_db" != "$MULTI_DB_AFTER" ] ||
        [ "$current_setup" != "$MULTI_SETUP_AFTER" ] ||
        [ "$current_plugin" != "$MULTI_PLUGIN_AFTER" ]; then
        echo -e "${RED}ERROR: Application state changed concurrently; rollback was not attempted${NC}"
        report_runtime_left_on_edited_env
        return 1
    fi
    if [ "$MULTI_SETUP_AFTER" != "$MULTI_SETUP_BEFORE" ] &&
        ! restore_php_file_state /var/www/kvs/admin/include/setup.php \
            "$MULTI_SETUP_AFTER" "$MULTI_SETUP_BEFORE"; then
        rollback_status=1
    fi
    if [ "$MULTI_PLUGIN_AFTER" != "$MULTI_PLUGIN_BEFORE" ] &&
        ! restore_php_file_state \
            /var/www/kvs/admin/data/plugins/external_search/data.dat \
            "$MULTI_PLUGIN_AFTER" "$MULTI_PLUGIN_BEFORE"; then
        rollback_status=1
    fi
    if [ "$MULTI_DB_AFTER" != "$MULTI_DB_BEFORE" ] &&
        ! restore_server_state "$MULTI_DB_BEFORE" "$MULTI_DB_AFTER"; then
        rollback_status=1
    fi
    if [ "$RUNTIME_RECREATED" = true ] && ! restore_runtime_environment; then
        rollback_status=1
    fi
    if [ "$rollback_status" -ne 0 ]; then
        echo -e "${RED}ERROR: Application rollback failed and requires manual recovery${NC}"
        return 1
    fi
    echo -e "${GREEN}Application state restored after the reconfiguration failure${NC}" || true
    return 0
}

# The two locks of site-manager.sh, in its order: the primary domain's, then
# the route lock. Told by KVS_SITE_LOCKS_INHERITED, site-manager.sh locks the
# files it finds open on 9 and 8 again, so the primary-config called in
# between shares them.
lock_caddy_route_state() {
    local locks="multi-site/.locks"

    if ! mkdir -p -- "$locks/$DOMAIN" "$locks/.routes" ||
        ! exec 9<"$locks/$DOMAIN"; then
        echo -e "${RED}ERROR: Could not lock the Caddy routes${NC}"
        return 1
    fi
    if ! flock -n 9; then
        echo -e "${CYAN}Waiting for another site-manager.sh command on ${DOMAIN} to finish...${NC}"
        if ! flock -w 30 9; then
            echo -e "${RED}ERROR: Another site-manager.sh command is working on ${DOMAIN}. Retry after it exits.${NC}"
            exec 9<&-
            return 1
        fi
    fi
    if ! exec 8<"$locks/.routes"; then
        echo -e "${RED}ERROR: Could not lock the Caddy routes${NC}"
        unlock_caddy_route_state
        return 1
    fi
    flock -n 8 && return 0
    echo -e "${CYAN}Waiting for another route operation to finish...${NC}"
    if ! flock -x 8; then
        echo -e "${RED}ERROR: Could not lock the Caddy routes${NC}"
        unlock_caddy_route_state
        return 1
    fi
}

# Unlock before closing, so that no process that still has the descriptors
# keeps the locks. The docker calls made under the locks do not get them
# (8<&- 9<&-): one that outlives a killed run, which unlocks nothing, would
# hold both locks until it ends.
unlock_caddy_route_state() {
    flock -u 8 2>/dev/null || true
    flock -u 9 2>/dev/null || true
    exec 8<&- 9<&-
}

restore_caddy_route_state() {
    local status=0

    [ "$CADDY_ROLLBACK_ARMED" = true ] || return 0
    restore_locked_caddy_route_state || status=$?
    unlock_caddy_route_state
    return "$status"
}

# Runs with the locks configure_multi_route took before its backup.
restore_locked_caddy_route_state() {
    local rollback_failed=false

    if [ "$CADDY_ROUTE_EXISTED" = true ]; then
        if ! rm -f -- "$CADDY_ROUTE_FILE" ||
            ! cp -a -- "$CADDY_ROLLBACK_DIR/route" "$CADDY_ROUTE_FILE"; then
            rollback_failed=true
        fi
    else
        rm -f -- "$CADDY_ROUTE_FILE" || rollback_failed=true
    fi
    if [ "$CADDY_RESERVATION_EXISTED" = true ]; then
        if ! rm -f -- "$CADDY_RESERVATION_FILE" ||
            ! cp -a -- "$CADDY_ROLLBACK_DIR/reservation" \
                "$CADDY_RESERVATION_FILE"; then
            rollback_failed=true
        fi
    else
        rm -f -- "$CADDY_RESERVATION_FILE" || rollback_failed=true
    fi
    if [ "$rollback_failed" = true ]; then
        echo -e "${RED}ERROR: Caddy rollback failed; recovery files remain in ${CADDY_ROLLBACK_DIR}${NC}"
        return 1
    fi
    if ! docker exec kvs-caddy caddy validate --config /etc/caddy/Caddyfile \
        >/dev/null 2>&1 8<&- 9<&- ||
        ! docker exec kvs-caddy caddy reload --force \
            --config /etc/caddy/Caddyfile \
        >/dev/null 2>&1 8<&- 9<&-; then
        echo -e "${RED}ERROR: Restored Caddy configuration could not be reloaded${NC}"
        return 1
    fi
    CADDY_ROLLBACK_ARMED=false
    if ! rm -rf -- "$CADDY_ROLLBACK_DIR"; then
        echo -e "${YELLOW}WARNING: Caddy was restored, but ${CADDY_ROLLBACK_DIR} could not be removed${NC}"
    fi
    CADDY_ROLLBACK_DIR=''
    echo -e "${GREEN}Caddy route restored after the reconfiguration failure${NC}" || true
    return 0
}

multi_rollback_on_exit() {
    local status=$?
    local caddy_restored=true

    trap - EXIT
    if [ "$MULTI_TRANSACTION_COMMITTED" = true ]; then
        if [ -n "$CADDY_ROLLBACK_DIR" ] &&
            ! rm -rf -- "$CADDY_ROLLBACK_DIR"; then
            echo -e "${YELLOW}WARNING: Could not remove ${CADDY_ROLLBACK_DIR}${NC}"
        fi
    else
        if [ "$CADDY_ROLLBACK_ARMED" = true ] &&
            ! restore_caddy_route_state; then
            caddy_restored=false
            status=1
        elif [ "$CADDY_ROLLBACK_ARMED" != true ] &&
            [ -n "$CADDY_ROLLBACK_DIR" ]; then
            if ! rm -rf -- "$CADDY_ROLLBACK_DIR"; then
                echo -e "${YELLOW}WARNING: Could not remove ${CADDY_ROLLBACK_DIR}${NC}"
                status=1
            fi
            CADDY_ROLLBACK_DIR=''
        fi
        if [ "$MULTI_ROLLBACK_ARMED" = true ]; then
            if [ "$caddy_restored" = true ]; then
                if ! rollback_multi_application_state; then
                    status=1
                fi
            else
                echo -e "${RED}ERROR: Application rollback was skipped because Caddy could not be restored${NC}"
                report_runtime_left_on_edited_env
            fi
        fi
    fi
    discard_runtime_environment
    exit "$status"
}

build_server_state_guard() {
    local snapshot="$1"
    local server_id
    local urls_null
    local urls_base64
    local skip_null
    local skip_value
    local extra
    local url_expression
    local skip_expression
    local separator=''

    validate_server_state "$snapshot" || return 1
    SERVER_STATE_GUARD=''
    SERVER_STATE_ROWS=0
    while IFS='|' read -r server_id urls_null urls_base64 skip_null skip_value extra; do
        if [ "$urls_null" -eq 1 ]; then
            url_expression='NULL'
        else
            url_expression="FROM_BASE64('${urls_base64}')"
        fi
        if [ "$skip_null" -eq 1 ]; then
            skip_expression='NULL'
        else
            skip_expression="$skip_value"
        fi
        SERVER_STATE_GUARD="${SERVER_STATE_GUARD}${separator}(server_id=${server_id} AND BINARY urls <=> BINARY ${url_expression} AND streaming_skip_ssl_check <=> ${skip_expression})"
        separator=' OR '
        SERVER_STATE_ROWS=$((SERVER_STATE_ROWS + 1))
    done <<< "$snapshot"
    [ "$SERVER_STATE_ROWS" -gt 0 ]
}

run_application_update_query() {
    local set_clause="$1"
    local where_clause="$2"
    local current_state
    local updated_state
    local guard_result
    local update_result

    if [ "$MODE" != multi ]; then
        run_query "UPDATE ${TABLES_PREFIX}admin_servers SET ${set_clause} WHERE ${where_clause};"
        return $?
    fi
    if ! current_state=$(capture_server_state) ||
        [ "$current_state" != "$MULTI_DB_AFTER" ]; then
        echo -e "${RED}ERROR: Database state changed concurrently before update${NC}"
        return 1
    fi
    if ! build_server_state_guard "$MULTI_DB_AFTER"; then
        echo -e "${RED}ERROR: Could not build the database update guard${NC}"
        return 1
    fi
    update_result=$(run_scalar_query "
        LOCK TABLES ${TABLES_PREFIX}admin_servers WRITE;
        SET @kvs_guard_ok = (
            SELECT IF(
                COUNT(*)=${SERVER_STATE_ROWS} AND
                COALESCE(SUM(CASE WHEN (${SERVER_STATE_GUARD}) THEN 1 ELSE 0 END), 0)=${SERVER_STATE_ROWS},
                1,
                0
            )
            FROM ${TABLES_PREFIX}admin_servers
        );
        UPDATE ${TABLES_PREFIX}admin_servers
        SET ${set_clause}
        WHERE (${where_clause}) AND @kvs_guard_ok=1;
        SELECT @kvs_guard_ok;
        SELECT CONCAT(
            server_id, '|',
            IF(urls IS NULL, 1, 0), '|',
            REPLACE(REPLACE(TO_BASE64(COALESCE(urls, '')), CHAR(10), ''), CHAR(13), ''), '|',
            IF(streaming_skip_ssl_check IS NULL, 1, 0), '|',
            COALESCE(CAST(streaming_skip_ssl_check AS CHAR), '')
        )
        FROM ${TABLES_PREFIX}admin_servers
        ORDER BY server_id;
        UNLOCK TABLES;
    ") || return 1
    guard_result=${update_result%%$'\n'*}
    if [ "$guard_result" = "$update_result" ]; then
        updated_state=''
    else
        updated_state=${update_result#*$'\n'}
    fi
    if [ "$guard_result" != 1 ]; then
        echo -e "${RED}ERROR: Database state changed concurrently during update${NC}"
        return 1
    fi
    if ! validate_server_state "$updated_state"; then
        echo -e "${RED}ERROR: Could not capture database state after update${NC}"
        return 1
    fi
    MULTI_DB_AFTER="$updated_state"
    if ! current_state=$(capture_server_state) ||
        ! validate_server_state "$current_state" ||
        [ "$current_state" != "$MULTI_DB_AFTER" ]; then
        echo -e "${RED}ERROR: Database state changed concurrently after update${NC}"
        return 1
    fi
}

sync_direct_tls_profile() {
    local acme_container_names

    if [ "$MODE" = "single" ] && [ "$SSL_PROVIDER" != "selfsigned" ]; then
        add_compose_profile direct-tls
    else
        remove_compose_profile direct-tls || return 1
        if ! acme_container_names=$(docker ps -a --format '{{.Names}}' 2>/dev/null); then
            echo -e "${RED}ERROR: Could not inspect ACME containers${NC}"
            return 1
        fi
        if grep -Fxq "$ACME_CONTAINER" <<< "$acme_container_names"; then
            if ! docker stop "$ACME_CONTAINER" >/dev/null; then
                echo -e "${RED}ERROR: Could not stop ${ACME_CONTAINER}${NC}"
                return 1
            fi
            if ! docker rm "$ACME_CONTAINER" >/dev/null; then
                echo -e "${RED}ERROR: Could not remove ${ACME_CONTAINER}${NC}"
                return 1
            fi
        fi
        if ! acme_container_names=$(docker ps -a --format '{{.Names}}' 2>/dev/null); then
            echo -e "${RED}ERROR: Could not verify ACME container removal${NC}"
            return 1
        fi
        if grep -Fxq "$ACME_CONTAINER" <<< "$acme_container_names"; then
            echo -e "${RED}ERROR: ${ACME_CONTAINER} is still present${NC}"
            return 1
        fi
    fi
}

nginx_certificate_check_script() {
    # shellcheck disable=SC2016  # Evaluated by sh inside nginx.
    printf '%s\n' '
            cert=${1:-/etc/nginx/ssl/${KVS_CERT_DOMAIN}/cert.pem}
            key=${2:-/etc/nginx/ssl/${KVS_CERT_DOMAIN}/key.pem}
            [ -s "$cert" ] && [ -s "$key" ] || exit 1
            san_entries=$(
                openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null |
                    sed "1d; s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d" |
                    tr "," "\n" |
                    sed "s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d"
            ) || exit 1
            [ -n "$san_entries" ] || exit 1
            if printf "%s\n" "$san_entries" | grep -Ev "^DNS:" >/dev/null; then
                exit 1
            fi
            actual_dns_names=$(
                printf "%s\n" "$san_entries" |
                    sed -n "s/^DNS://p" | LC_ALL=C sort
            ) || exit 1
            expected_dns_names=$(
                printf "%s\n" "$KVS_CERT_DOMAIN"
                if [ "$KVS_CERT_INCLUDE_WWW" = true ]; then
                    printf "%s\n" "www.${KVS_CERT_DOMAIN}"
                fi
            )
            expected_dns_names=$(
                printf "%s\n" "$expected_dns_names" | LC_ALL=C sort
            ) || exit 1
            [ "$actual_dns_names" = "$expected_dns_names" ] || exit 1
            not_before=$(openssl x509 -in "$cert" -noout -startdate) || exit 1
            not_before=${not_before#notBefore=}
            not_before_epoch=$(LC_ALL=C date -u -d "$not_before" +%s) || exit 1
            now_epoch=$(date -u +%s) || exit 1
            [ "$not_before_epoch" -le "$now_epoch" ] || exit 1
            openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || exit 1
            openssl x509 -in "$cert" -noout -checkhost "$KVS_CERT_DOMAIN" \
                >/dev/null 2>&1 || exit 1
            if [ "$KVS_CERT_INCLUDE_WWW" = true ]; then
                openssl x509 -in "$cert" -noout -checkhost "www.${KVS_CERT_DOMAIN}" \
                    >/dev/null 2>&1 || exit 1
            fi
            subject=$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253) || exit 1
            issuer=$(openssl x509 -in "$cert" -noout -issuer -nameopt RFC2253) || exit 1
            subject=${subject#subject=}
            issuer=${issuer#issuer=}
            case "$KVS_CERT_PROVIDER" in
                public|letsencrypt|zerossl)
                    [ "$subject" != "$issuer" ] || exit 1
                    ca_bundle=/etc/ssl/certs/ca-certificates.crt
                    [ -s "$ca_bundle" ] || exit 1
                    openssl verify -purpose sslserver -CAfile "$ca_bundle" \
                        -untrusted "$cert" "$cert" >/dev/null 2>&1 || exit 1
                    case "$KVS_CERT_PROVIDER" in
                        letsencrypt)
                            case "$issuer" in
                                *"O=Let"*"s Encrypt"*) ;;
                                *) exit 1 ;;
                            esac
                            ;;
                        zerossl)
                            case "$issuer" in
                                *"O=ZeroSSL"*|*"CN=ZeroSSL"*) ;;
                                *) exit 1 ;;
                            esac
                            ;;
                    esac
                    ;;
                selfsigned)
                    [ "$subject" = "$issuer" ] || exit 1
                    constraints=$(openssl x509 -in "$cert" -noout -ext basicConstraints) || exit 1
                    [ "$(printf "%s\n" "$constraints" | sed "1d" | tr -d " \t")" = CA:FALSE ] || exit 1
                    openssl x509 -in "$cert" -noout -purpose | grep -Fxq "SSL server CA : No" || exit 1
                    openssl verify -check_ss_sig -no-CApath -purpose sslserver -verify_hostname "$KVS_CERT_DOMAIN" -CAfile "$cert" "$cert" \
                        >/dev/null 2>&1 || exit 1
                    ;;
                *) exit 1 ;;
            esac
            cert_public_key=$(openssl x509 -in "$cert" -pubkey -noout) || exit 1
            private_public_key=$(openssl pkey -in "$key" -pubout -passin pass:) || exit 1
            [ "$cert_public_key" = "$private_public_key" ]
        '
}

nginx_certificate_matches_provider() {
    local expected_provider="$1"
    local include_www=false

    if include_www_for_domain; then
        include_www=true
    fi
    docker exec \
        -e KVS_CERT_DOMAIN="$DOMAIN" \
        -e KVS_CERT_INCLUDE_WWW="$include_www" \
        -e KVS_CERT_PROVIDER="$expected_provider" \
        "$NGINX_CONTAINER" sh -c "$(nginx_certificate_check_script)" >/dev/null 2>&1
}

# Whether the check above can run at all: it fails the same way on a missing
# certificate and on an Nginx that keeps restarting or cannot read its files.
nginx_certificate_can_be_checked() {
    docker exec -e KVS_CERT_DOMAIN="$DOMAIN" "$NGINX_CONTAINER" sh -c '
        openssl version >/dev/null || exit 1
        for name in cert.pem key.pem; do
            path=/etc/nginx/ssl/${KVS_CERT_DOMAIN}/$name
            [ ! -e "$path" ] || cat "$path" >/dev/null || exit 1
        done
    '
}

prepare_self_signed_certificate() {
    local certificate_san="DNS:${DOMAIN}"

    local include_www=false
    if include_www_for_domain; then
        include_www=true
        certificate_san="${certificate_san},DNS:www.${DOMAIN}"
    fi
    docker compose run --rm --no-deps -T --entrypoint sh \
        -e KVS_CERT_DOMAIN="$DOMAIN" \
        -e KVS_CERT_INCLUDE_WWW="$include_www" \
        -e KVS_CERT_SAN="$certificate_san" \
        nginx -c '
            set -eu
            target_dir="/etc/nginx/ssl/${KVS_CERT_DOMAIN}"
            umask 077
            for directory in /etc/nginx/ssl "$target_dir"; do
                if [ -L "$directory" ]; then echo "Refusing linked TLS directory: $directory" >&2; exit 1; fi
                if [ ! -d "$directory" ]; then mkdir "$directory"; fi
                unsafe=$(find "$directory" -maxdepth 0 \
                    \( ! -uid "$(id -u)" -o -perm /022 \) -print)
                if [ -n "$unsafe" ]; then echo "Unsafe TLS directory: $directory" >&2; exit 1; fi
            done
            for file in cert.pem key.pem; do
                path=$target_dir/$file
                if [ -e "$path" ] && [ ! -f "$path" ]; then
                    echo "TLS path is not a regular file: $path" >&2; exit 1
                fi
            done
            if KVS_CERT_PROVIDER=selfsigned sh -c "$1" sh "$target_dir/cert.pem" "$target_dir/key.pem" >/dev/null 2>&1; then
                exit 0
            fi
            staging_dir=$(mktemp -d "${target_dir}/.selfsigned.XXXXXX")
            cleanup_staging() { rm -rf "$staging_dir"; }
            trap cleanup_staging EXIT INT TERM
            openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
                -keyout "${staging_dir}/key.pem" \
                -out "${staging_dir}/cert.pem" \
                -subj "/CN=${KVS_CERT_DOMAIN}" \
                -addext "basicConstraints=critical,CA:FALSE" \
                -addext "extendedKeyUsage=serverAuth" \
                -addext "subjectAltName=${KVS_CERT_SAN}" >/dev/null 2>&1
            chmod 600 "${staging_dir}/key.pem"
            chmod 644 "${staging_dir}/cert.pem"
            KVS_CERT_PROVIDER=selfsigned sh -c "$1" sh "$staging_dir/cert.pem" "$staging_dir/key.pem"
            if [ -f "$target_dir/key.pem" ] || [ -L "$target_dir/key.pem" ] ||
                [ -f "$target_dir/cert.pem" ] || [ -L "$target_dir/cert.pem" ]; then
                backup=$(mktemp -d "$target_dir/replaced.XXXXXX")
                for file in cert.pem key.pem; do
                    if [ -f "$target_dir/$file" ]; then
                        cp -L "$target_dir/$file" "$backup/$file"
                        chmod 600 "$backup/$file"
                    elif [ -L "$target_dir/$file" ]; then
                        cp -P "$target_dir/$file" "$backup/$file"
                        echo "Saving dangling TLS link: $target_dir/$file" >&2
                    fi
                done
                echo "Previous TLS files saved in $backup"
            fi
            if [ -f "$target_dir/key.pem" ] || [ -L "$target_dir/key.pem" ]; then
                ln -P "$target_dir/key.pem" "$staging_dir/old-key"
            fi
            mv -f "${staging_dir}/key.pem" "${target_dir}/key.pem"
            if ! mv -f "${staging_dir}/cert.pem" "${target_dir}/cert.pem"; then
                if [ -e "$staging_dir/old-key" ] || [ -L "$staging_dir/old-key" ]; then
                    mv -f "$staging_dir/old-key" "$target_dir/key.pem"
                else
                    rm -f "$target_dir/key.pem"
                fi
                exit 1
            fi
        ' sh "$(nginx_certificate_check_script)"
}

configure_multi_route() {
    local tls_mode="public"
    local running_container_names

    [ "$SSL_PROVIDER" != "selfsigned" ] || tls_mode="internal"
    CADDY_ROUTE_FILE="multi-site/caddy/sites/${DOMAIN}.caddy"
    CADDY_RESERVATION_FILE="multi-site/sites/.primary.env"
    CADDY_ROUTE_EXISTED=false
    CADDY_RESERVATION_EXISTED=false
    # Held from the backup to the commit or the end of the rollback, so the
    # backup is the state the rollback replaces and no other command's route
    # or reservation is written in between.
    lock_caddy_route_state || return 1
    # Under the route lock: a caddy-start that replaces the container holds
    # it, so this waits for the new one instead of finding none.
    if ! running_container_names=$(exec 8<&- 9<&-
        docker ps --format '{{.Names}}' 2>/dev/null); then
        unlock_caddy_route_state
        echo -e "${RED}ERROR: Could not inspect Caddy state${NC}"
        return 1
    fi
    if ! grep -Fxq kvs-caddy <<< "$running_container_names"; then
        unlock_caddy_route_state
        echo -e "${RED}ERROR: kvs-caddy must be running for multi-site reconfiguration${NC}"
        return 1
    fi
    if ! ./multi-site/site-manager.sh caddy-live-check "$DOMAIN" "$tls_mode" 8<&- 9<&-; then
        unlock_caddy_route_state
        return 1
    fi
    if ! CADDY_ROLLBACK_DIR=$(mktemp -d); then
        unlock_caddy_route_state
        echo -e "${RED}ERROR: Could not create the Caddy rollback directory${NC}"
        return 1
    fi
    if [ -e "$CADDY_ROUTE_FILE" ] || [ -L "$CADDY_ROUTE_FILE" ]; then
        if ! cp -a -- "$CADDY_ROUTE_FILE" "$CADDY_ROLLBACK_DIR/route"; then
            rm -rf -- "$CADDY_ROLLBACK_DIR" || true
            CADDY_ROLLBACK_DIR=''
            unlock_caddy_route_state
            echo -e "${RED}ERROR: Could not back up the current Caddy route${NC}"
            return 1
        fi
        CADDY_ROUTE_EXISTED=true
    fi
    if [ -e "$CADDY_RESERVATION_FILE" ] || [ -L "$CADDY_RESERVATION_FILE" ]; then
        if ! cp -a -- "$CADDY_RESERVATION_FILE" \
            "$CADDY_ROLLBACK_DIR/reservation"; then
            rm -rf -- "$CADDY_ROLLBACK_DIR" || true
            CADDY_ROLLBACK_DIR=''
            unlock_caddy_route_state
            echo -e "${RED}ERROR: Could not back up the primary reservation${NC}"
            return 1
        fi
        CADDY_RESERVATION_EXISTED=true
    fi

    CADDY_ROLLBACK_ARMED=true
    if ! KVS_SITE_LOCKS_INHERITED=1 ./multi-site/site-manager.sh primary-config \
        "$DOMAIN" "$SITE_PREFIX" "$tls_mode" "$USE_WWW"; then
        echo -e "${RED}ERROR: Could not generate the updated primary Caddy route${NC}"
        return 1
    fi
    if ! docker exec kvs-caddy caddy validate --config /etc/caddy/Caddyfile \
        >/dev/null 8<&- 9<&-; then
        echo -e "${RED}ERROR: Caddy rejected the updated primary route${NC}"
        return 1
    fi
    if ! docker exec kvs-caddy caddy reload --force \
        --config /etc/caddy/Caddyfile 8<&- 9<&-; then
        echo -e "${RED}ERROR: Caddy could not reload the updated primary route${NC}"
        return 1
    fi
    # This assignment is the transaction commit point. The EXIT trap either
    # restores both Caddy and the application before it, or preserves both new
    # states after it, including when the shell receives INT or TERM.
    MULTI_TRANSACTION_COMMITTED=true
    CADDY_ROLLBACK_ARMED=false
    unlock_caddy_route_state
    if ! rm -rf -- "$CADDY_ROLLBACK_DIR"; then
        echo -e "${YELLOW}WARNING: Caddy was updated, but ${CADDY_ROLLBACK_DIR} could not be removed${NC}"
    fi
    CADDY_ROLLBACK_DIR=''
}

get_configured_acme_api() {
    docker exec -e KVS_ACME_DOMAIN="$DOMAIN" "$ACME_CONTAINER" sh -c '
        config_file="/acme.sh/${KVS_ACME_DOMAIN}_ecc/${KVS_ACME_DOMAIN}.conf"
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
    '
}

acme_api_matches_provider() {
    local api="$1"

    case "$SSL_PROVIDER:$api" in
        letsencrypt:*letsencrypt*) return 0 ;;
        zerossl:*zerossl*) return 0 ;;
        *) return 1 ;;
    esac
}

# As in setup.sh: acme.sh --install-cert writes the new pair over the one Nginx
# serves, key first. The copy stays inside the acme container.
certificate_pair() {
    # shellcheck disable=SC2016  # Expanded inside the container.
    docker exec "$ACME_CONTAINER" sh -c '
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
    ' sh "$1" "/etc/nginx/ssl/${DOMAIN}" /tmp/kvs-previous-certificate
}

restore_certificate_pair() {
    if certificate_pair restore; then
        echo "The certificate Nginx had is back in /etc/nginx/ssl/${DOMAIN}"
    else
        echo -e "${RED}ERROR: Could not put back the certificate Nginx had in /etc/nginx/ssl/${DOMAIN}${NC}"
    fi
}

issue_and_install_public_certificate() {
    local acme_output
    local acme_status=0
    local configured_acme_api
    local force_issuance=false
    local -a issue_args

    # ec-384 for the reason given in setup.sh: acme.sh 3.1.8 and later refuse
    # ec-256 without --force.
    issue_args=(
        acme.sh --issue
        -d "$DOMAIN"
        --webroot /var/www/_letsencrypt
        --keylength ec-384
        --accountemail "$EMAIL"
    )
    if include_www_for_domain; then
        issue_args+=( -d "www.${DOMAIN}" )
    fi
    if [ "$SSL_PROVIDER" = "letsencrypt" ]; then
        issue_args+=( --server letsencrypt )
    else
        issue_args+=( --server zerossl )
    fi
    if ! configured_acme_api=$(get_configured_acme_api); then
        echo -e "${RED}ERROR: Could not inspect the configured ACME provider${NC}"
        return 1
    fi
    if [ "$configured_acme_api" != __KVS_ABSENT__ ] &&
        ! acme_api_matches_provider "$configured_acme_api"; then
        force_issuance=true
    fi
    if ! nginx_certificate_matches_provider "$SSL_PROVIDER"; then
        if ! nginx_certificate_can_be_checked; then
            echo -e "${RED}ERROR: Could not check the certificate Nginx serves, no new one was requested${NC}"
            echo "See: docker logs ${NGINX_CONTAINER}"
            return 1
        fi
        force_issuance=true
    fi
    if [ "$force_issuance" = true ]; then
        issue_args+=( --force )
    fi

    if acme_output=$(docker exec "$ACME_CONTAINER" "${issue_args[@]}" 2>&1); then
        acme_status=0
    else
        acme_status=$?
    fi
    if [ "$acme_status" -ne 0 ] &&
        ! { [ "$acme_status" -eq 2 ] &&
            grep -Fq 'Domains not changed.' <<< "$acme_output" &&
            grep -Eq 'Skipping|Skip' <<< "$acme_output"; }; then
        echo -e "${RED}ERROR: Certificate issuance failed${NC}"
        printf '%s\n' "$acme_output"
        return 1
    fi
    if ! configured_acme_api=$(get_configured_acme_api) ||
        ! acme_api_matches_provider "$configured_acme_api"; then
        echo -e "${RED}ERROR: ACME did not persist the requested certificate provider${NC}"
        return 1
    fi
    if ! certificate_pair save; then
        echo -e "${RED}ERROR: Could not save the certificate Nginx serves before installing the new one${NC}"
        return 1
    fi
    if ! docker exec "$ACME_CONTAINER" acme.sh --install-cert \
        -d "$DOMAIN" \
        --ecc \
        --key-file "/etc/nginx/ssl/${DOMAIN}/key.pem" \
        --fullchain-file "/etc/nginx/ssl/${DOMAIN}/cert.pem" \
        --reloadcmd true; then
        echo -e "${RED}ERROR: Certificate installation failed${NC}"
        restore_certificate_pair
        return 1
    fi
    if ! nginx_certificate_matches_provider "$SSL_PROVIDER"; then
        echo -e "${RED}ERROR: Installed certificate was not issued by the requested provider${NC}"
        restore_certificate_pair
        return 1
    fi
    certificate_pair discard || true
    if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null; then
        echo -e "${RED}ERROR: Nginx rejected the installed certificate${NC}"
        return 1
    fi
    if ! docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null; then
        echo -e "${RED}ERROR: Nginx could not reload the installed certificate${NC}"
        return 1
    fi
    docker exec "$NGINX_CONTAINER" sh /usr/local/lib/kvs-tls/internal-trust.sh publish ||
        echo "WARNING: internal TLS trust could not be refreshed after issuance; the Nginx certificate monitor will retry." >&2
}

# The services recreate_runtime_services recreates: php-fpm, cron and the
# cache or search service of each active profile.
runtime_services() {
    local profile
    local -a active_profiles

    RUNTIME_SERVICES=(php-fpm cron)
    IFS=',' read -r -a active_profiles <<< "${COMPOSE_PROFILES:-}"
    for profile in "${active_profiles[@]}"; do
        case "$profile" in
            dragonfly|memcached|manticore) RUNTIME_SERVICES+=("$profile") ;;
        esac
    done
}

recreate_runtime_services() {
    runtime_services
    RUNTIME_TOUCHED+=("${RUNTIME_SERVICES[@]}")
    docker compose up -d --force-recreate --no-deps "${RUNTIME_SERVICES[@]}" >/dev/null
}

service_container_name() {
    case "$1" in
        php-fpm) printf '%s\n' "${CONTAINER_PREFIX}-php" ;;
        *) printf '%s\n' "${CONTAINER_PREFIX}-$1" ;;
    esac
}

# The hash Compose labels a container with, of the whole configuration it
# created the container from: environment, command, ports, image and the
# rest, whatever .env values went into them.
container_config_hash() {
    docker inspect --format '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$1"
}

# The variables a service's environment takes from .env under their own name
# (- NAME=${NAME...} in the Compose files of the stack). Compose reads a
# variable from the shell before .env, so exporting the value a container was
# created with creates it again with that value. Variables of the image, such
# as NGINX_VERSION, are not among them and are never passed back.
compose_passthrough_names() {
    local file
    local -a files

    if [ -n "${COMPOSE_FILE:-}" ]; then
        IFS=':' read -r -a files <<< "$COMPOSE_FILE"
    else
        files=(docker-compose.yml docker-compose.override.yml)
    fi
    for file in "${files[@]}"; do
        [ -f "$file" ] || continue
        sed -n -E 's/^[[:space:]]*-[[:space:]]*"?([A-Za-z_][A-Za-z0-9_]*)=\$\{\1([:?}-].*)?$/\1/p' "$file"
    done | sort -u
}

name_is_listed() {
    local name="$1"
    local listed

    shift
    for listed in "$@"; do
        [ "$listed" != "$name" ] || return 0
    done
    return 1
}

# Multi mode recreates Nginx and the application services from the edited
# .env before its commit point, and nothing kept the .env they were created
# from. Their running environment is that record, with the configuration
# hash Compose gave them: both are read before anything changes, so that a
# failure before the commit point can create them again and check they run
# as they ran. A service that is not running is not recorded.
capture_runtime_environment() {
    local service
    local container
    local environment
    local config_hash

    runtime_services
    RUNTIME_RECORD_ENV=()
    RUNTIME_RECORD_HASH=()
    for service in "${RUNTIME_SERVICES[@]}" nginx; do
        [ -z "${RUNTIME_RECORD_ENV[$service]+set}" ] || continue
        container=$(service_container_name "$service")
        grep -Fxq "$container" <<< "$RUNNING_CONTAINER_NAMES" || continue
        if ! environment=$(container_environment "$container"); then
            echo -e "${RED}ERROR: Could not read the environment of ${container}; nothing was changed${NC}"
            return 1
        fi
        if ! config_hash=$(container_config_hash "$container") ||
            [ -z "$config_hash" ] || [ "$config_hash" = '<no value>' ]; then
            echo -e "${RED}ERROR: Could not read the Compose configuration hash of ${container}; nothing was changed${NC}"
            return 1
        fi
        RUNTIME_RECORD_ENV[$service]=$environment
        RUNTIME_RECORD_HASH[$service]=$config_hash
    done
}

# The containers this run recreated from the edited .env, named when the
# rollback does not create them again.
report_runtime_left_on_edited_env() {
    local service
    local left=''
    local seen=' '

    for service in "${RUNTIME_TOUCHED[@]}"; do
        [[ "$seen" != *" ${service} "* ]] || continue
        seen="${seen}${service} "
        left="${left:+${left}, }$(service_container_name "$service")"
    done
    [ -z "$left" ] ||
        echo -e "${RED}Recreated from the edited .env and left on it: ${left}${NC}" || true
}

discard_runtime_environment() {
    RUNTIME_RECORD_ENV=()
    RUNTIME_RECORD_HASH=()
}

# The values of the listed variables in a recorded environment, as
# NAME=VALUE lines.
recorded_passthrough_lines() {
    local record="$1"
    local line
    local name

    shift
    while IFS= read -r line; do
        name=${line%%=*}
        [ -n "$name" ] && [ "$name" != "$line" ] || continue
        name_is_listed "$name" "$@" || continue
        printf '%s\n' "$line"
    done < <(printf '%s\n' "$record")
}

# Creates each service this run recreated, or tried to, again with the
# environment it ran with, the application services first and Nginx last, as
# Nginx resolves them when it starts, then checks every container took those
# values back and carries the configuration hash it ran with. A service this
# run did not recreate still runs as it ran and is left alone. A value .env
# gives a container outside its environment, such as CACHE_MEMORY on the
# command line of the cache, cannot be passed back: the hash tells, and the
# container is named. The recorded environments are read without a
# here-string: Bash writes one to a file under TMPDIR, before 5.1 always and
# since when it is larger than a pipe.
restore_runtime_environment() {
    local service
    local container
    local record
    local line
    local current
    local current_hash
    local status=0
    local restored=''
    local added=''
    local seen=' '
    local -a names
    local -a lines

    mapfile -t names < <(compose_passthrough_names)
    if [ "${#names[@]}" -eq 0 ]; then
        echo -e "${RED}ERROR: The Compose files list no variable a container takes from .env; no container was created again${NC}" || true
        report_runtime_left_on_edited_env
        return 1
    fi
    runtime_services
    for service in "${RUNTIME_SERVICES[@]}" nginx; do
        [[ "$seen" != *" ${service} "* ]] || continue
        seen="${seen}${service} "
        name_is_listed "$service" "${RUNTIME_TOUCHED[@]}" || continue
        container=$(service_container_name "$service")
        if [ -z "${RUNTIME_RECORD_ENV[$service]+set}" ]; then
            # Not running before this run: a profile the edited .env added.
            if container_environment "$container" >/dev/null 2>&1; then
                added="${added:+${added}, }${container}"
            fi
            continue
        fi
        record=${RUNTIME_RECORD_ENV[$service]}
        mapfile -t lines < <(recorded_passthrough_lines "$record" "${names[@]}")
        if ! (
            for line in "${lines[@]}"; do
                export "${line%%=*}=${line#*=}"
            done
            docker compose up -d --force-recreate --no-deps "$service" >/dev/null
        ) || ! current=$(container_environment "$container") ||
            ! current_hash=$(container_config_hash "$container"); then
            echo -e "${RED}ERROR: ${container} could not be created again as it ran; it runs with the edited .env${NC}" || true
            status=1
            continue
        fi
        for line in "${lines[@]}"; do
            if [[ $'\n'"$current"$'\n' != *$'\n'"$line"$'\n'* ]]; then
                echo -e "${RED}ERROR: ${container} could not be created again as it ran; it runs with the edited .env${NC}" || true
                status=1
                continue 2
            fi
        done
        if [ "$current_hash" != "${RUNTIME_RECORD_HASH[$service]}" ]; then
            echo -e "${RED}ERROR: ${container} could not be created again as it ran; its configuration keeps values of the edited .env${NC}" || true
            status=1
            continue
        fi
        restored="${restored:+${restored}, }${container}"
    done
    [ -z "$restored" ] ||
        echo -e "${GREEN}Recreated with the configuration they ran with: ${restored}${NC}" || true
    [ -z "$added" ] ||
        echo -e "${YELLOW}Not running before this run, left as the edited .env created them: ${added}${NC}" || true
    return "$status"
}

# DOMAIN names the site directory the containers mount, the Nginx host and
# its certificate, and the MariaDB user and database: an edited one is
# refused before anything changes.
refuse_edited_domain || exit 1

if [ "$MODE" = "multi" ]; then
    prepare_multi_application_snapshot || exit 1
    if ! capture_runtime_environment; then
        discard_runtime_environment
        exit 1
    fi
    MULTI_DB_AFTER="$MULTI_DB_BEFORE"
    MULTI_SETUP_AFTER="$MULTI_SETUP_BEFORE"
    MULTI_PLUGIN_AFTER="$MULTI_PLUGIN_BEFORE"
    MULTI_ROLLBACK_ARMED=true
    MULTI_TRANSACTION_COMMITTED=false
    trap multi_rollback_on_exit EXIT
fi

# 1. Synchronize TLS services and validate the effective certificate.
# Nginx and acme are recreated with --no-deps: PHP-FPM, the one service Nginx
# depends on, runs (checked above), and a dependency Compose found changed in
# the edited .env, MariaDB through PHP-FPM, would otherwise be recreated too.
echo -e "${CYAN}Configuring SSL settings...${NC}"
if ! sync_direct_tls_profile; then
    exit 1
fi
if [ "$MODE" = "multi" ]; then
    # From here a rollback must create the services again as they ran,
    # Nginx included when its own recreation fails: that can leave it
    # removed or on the edited .env.
    RUNTIME_RECREATED=true
    RUNTIME_TOUCHED+=(nginx)
    if ! docker compose up -d --force-recreate --no-deps nginx >/dev/null; then
        echo -e "${RED}ERROR: Could not recreate Nginx${NC}"
        exit 1
    fi
    if [ "$SSL_PROVIDER" = "selfsigned" ]; then
        echo -e "${GREEN}Caddy internal TLS selected${NC}"
    else
        run_application_update_query \
            "streaming_skip_ssl_check = 0" "1=1"
        echo -e "${GREEN}Caddy public TLS selected${NC}"
    fi
elif [ "$SSL_PROVIDER" = "selfsigned" ]; then
    # The entrypoint can regenerate an invalid or signing pair at startup.
    # Prepare the effective mount before starting even a stopped origin.
    if ! prepare_self_signed_certificate; then
        echo -e "${RED}ERROR: Could not prepare the self-signed certificate${NC}"
        exit 1
    fi
    if ! docker compose up -d --force-recreate --no-deps nginx >/dev/null; then
        echo -e "${RED}ERROR: Could not recreate Nginx${NC}"
        exit 1
    fi
    if ! nginx_certificate_matches_provider selfsigned; then
        echo -e "${RED}ERROR: Self-signed certificate validation failed${NC}"
        exit 1
    fi
    if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null ||
        ! docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null; then
        echo -e "${RED}ERROR: Nginx could not load the self-signed certificate${NC}"
        exit 1
    fi
    if ! docker exec "$NGINX_CONTAINER" \
        sh /usr/local/lib/kvs-tls/internal-trust.sh publish; then
        echo -e "${RED}ERROR: Could not publish internal TLS trust${NC}"
        exit 1
    fi
else
    if ! docker compose up -d --force-recreate --no-deps nginx acme >/dev/null; then
        echo -e "${RED}ERROR: Could not start Nginx and ACME${NC}"
        exit 1
    fi
    issue_and_install_public_certificate || exit 1
    run_query "UPDATE ${TABLES_PREFIX}admin_servers SET streaming_skip_ssl_check = 0;"
    echo -e "${GREEN}Public certificate installed and SSL verification enabled${NC}"
fi

if ! recreate_runtime_services; then
    echo -e "${RED}ERROR: Could not recreate the application services${NC}"
    exit 1
fi
if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1 ||
    ! docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null; then
    echo -e "${RED}ERROR: Nginx could not reload after backend recreation${NC}"
    exit 1
fi

if [ "$MODE" = single ] && [ "$SSL_PROVIDER" = selfsigned ]; then
    # Prove the actual PHP/cURL trust store in both application containers
    # before removing the old database workaround. Use port 443, which NGINX
    # always serves inside the network, even behind a port-translating proxy.
    for tls_container in "$PHP_CONTAINER" "${CONTAINER_PREFIX}-cron"; do
        if ! docker exec -e KVS_TLS_HOST="$DOMAIN" "$tls_container" php -r '
            $url = "https://" . getenv("KVS_TLS_HOST") . "/";
            foreach (range(1, 30) as $attempt) {
                $curl = curl_init($url);
                curl_setopt_array($curl, array(CURLOPT_NOBODY => true,
                    CURLOPT_RETURNTRANSFER => true, CURLOPT_TIMEOUT => 2,
                    CURLOPT_PROXY => "", CURLOPT_SSL_VERIFYPEER => true,
                    CURLOPT_SSL_VERIFYHOST => 2));
                $ok = curl_exec($curl) !== false;
                $error = curl_error($curl);
                curl_close($curl);
                if ($ok) { exit(0); }
                sleep(1);
            }
            fwrite(STDERR, "Internal TLS verification failed: $error\n");
            exit(1);
        '; then
            echo -e "${RED}ERROR: Internal TLS is not trusted by ${tls_container}${NC}"
            exit 1
        fi
    done
    run_query "UPDATE ${TABLES_PREFIX}admin_servers SET streaming_skip_ssl_check = 0;"
    echo -e "${GREEN}Self-signed TLS trusted by PHP and cron; SSL verification enabled${NC}"
fi
set_env_value PROJECT_HTTPS_PORT_PINNED "$PROJECT_HTTPS_PORT_PINNED" || exit 1
set_env_value PROJECT_HTTPS_PORT "$PROJECT_HTTPS_PORT" || exit 1
export PROJECT_HTTPS_PORT

# 2. Update server URLs based on USE_WWW
echo -e "${CYAN}Configuring server URLs...${NC}"
HTTPS_PORT_SUFFIX=""
if [ "$PROJECT_HTTPS_PORT" -ne 443 ]; then
    HTTPS_PORT_SUFFIX=":${PROJECT_HTTPS_PORT}"
fi
if [ "$USE_WWW" = "true" ]; then
    SERVER_URL="https://www.${DOMAIN}${HTTPS_PORT_SUFFIX}"
else
    SERVER_URL="https://${DOMAIN}${HTTPS_PORT_SUFFIX}"
fi

# Replace only this project's bounded storage prefix. The optional old port is
# consumed, so repeated runs and 443/non-443 transitions remain idempotent.
DOMAIN_PATTERN=${DOMAIN//./[.]}
# http endpoints move too, as the init step 40-configure-database.sh and
# the standalone installer rewrite them.
STORAGE_PREFIX="https?://(www[.])?${DOMAIN_PATTERN}(:[0-9]+)?/contents/"
CANONICAL_PREFIX="${SERVER_URL//./[.]}/contents/"
run_application_update_query \
    "urls = REGEXP_REPLACE(urls, '(?m)^${STORAGE_PREFIX}', '${SERVER_URL}/contents/')" \
    "urls REGEXP '(?m)^${STORAGE_PREFIX}'"
TLS_ROW_CONDITION='1=1'
if [ "$EXPECTED_SSL_SKIP" = 1 ]; then
    # The skip flag applies to every endpoint in the row. Keep external-only
    # rows as configured and require verification for every mixed row.
    LOCAL_ENDPOINT="https?://(www[.])?${DOMAIN_PATTERN}(:[0-9]+)?/"
    TLS_ROW_CONDITION="urls REGEXP '(?m)^${LOCAL_ENDPOINT}'"
    OTHER_ENDPOINT="urls REGEXP '(?m)^(?!${LOCAL_ENDPOINT})[[:blank:]]*[^[:space:]]'"
    EXPECTED_SSL_SKIP="IF(${OTHER_ENDPOINT}, 0, 1)"
    run_application_update_query "streaming_skip_ssl_check = ${EXPECTED_SSL_SKIP}" "$TLS_ROW_CONDITION"
fi

SETUP_PATH=/var/www/kvs/admin/include/setup.php
if [ "$MODE" = multi ]; then
    EXPECTED_SETUP_STATE="$MULTI_SETUP_AFTER"
elif ! EXPECTED_SETUP_STATE=$(capture_php_file_state "$SETUP_PATH") ||
    ! validate_php_file_state "$EXPECTED_SETUP_STATE" ||
    [ "${EXPECTED_SETUP_STATE%%|*}" != file ]; then
    echo -e "${RED}Failed to inspect the KVS project configuration${NC}"
    exit 1
fi
if ! UPDATED_SETUP_STATE=$(update_php_file_guarded \
    "$SETUP_PATH" setup "$EXPECTED_SETUP_STATE") ||
    ! validate_php_file_state "$UPDATED_SETUP_STATE" ||
    [ "${UPDATED_SETUP_STATE%%|*}" != file ]; then
    echo -e "${RED}Failed to update the KVS project URL${NC}"
    exit 1
fi
if [ "$MODE" = multi ]; then
    MULTI_SETUP_AFTER="$UPDATED_SETUP_STATE"
fi
if ! docker exec --user 1000:1000 -e PROJECT_URL="$SERVER_URL" \
    "$PHP_CONTAINER" php -r '
        $file = "/var/www/kvs/admin/include/setup.php";
        $pattern = "/\\\$config\s*\[\s*[\x27\"]project_url[\x27\"]\s*\]\s*=\s*\"" .
            preg_quote(getenv("PROJECT_URL"), "/") . "\"/";
        $contents = @file_get_contents($file);
        exit(is_string($contents) && preg_match($pattern, $contents) === 1 ? 0 : 1);
    '; then
    echo -e "${RED}Failed to verify the KVS project URL${NC}"
    exit 1
fi

PLUGIN_PATH=/var/www/kvs/admin/data/plugins/external_search/data.dat
if [ "$MODE" = multi ]; then
    EXPECTED_PLUGIN_STATE="$MULTI_PLUGIN_AFTER"
elif ! EXPECTED_PLUGIN_STATE=$(capture_php_file_state "$PLUGIN_PATH") ||
    ! validate_php_file_state "$EXPECTED_PLUGIN_STATE"; then
    echo -e "${RED}Failed to inspect the Manticore external-search data${NC}"
    exit 1
fi
if ! UPDATED_PLUGIN_STATE=$(update_php_file_guarded \
    "$PLUGIN_PATH" plugin "$EXPECTED_PLUGIN_STATE") ||
    ! validate_php_file_state "$UPDATED_PLUGIN_STATE"; then
    echo -e "${RED}Failed to update the Manticore external-search URL${NC}"
    exit 1
fi
if [ "$MODE" = multi ]; then
    MULTI_PLUGIN_AFTER="$UPDATED_PLUGIN_STATE"
fi
echo -e "${GREEN}Server URLs set to: ${SERVER_URL}/contents/...${NC}"

# 3. Validate the Nginx instance recreated with the updated environment.
echo -e "${CYAN}Validating nginx...${NC}"
if docker exec "$NGINX_CONTAINER" nginx -t 2>/dev/null; then
    echo -e "${GREEN}Nginx is using the updated public URL${NC}"
else
    echo -e "${RED}Nginx config test failed${NC}"
    exit 1
fi

# Verify the persisted server state before reporting success.
echo ""
echo "Current settings:"
if ! MATCHING_URL_COUNT=$(run_scalar_query \
    "SELECT COUNT(*) FROM ${TABLES_PREFIX}admin_servers WHERE urls REGEXP '(?m)^${CANONICAL_PREFIX}';") ||
    ! STALE_PROJECT_URL_COUNT=$(run_scalar_query \
        "SELECT COUNT(*) FROM ${TABLES_PREFIX}admin_servers WHERE urls REGEXP '(?m)^(?!${CANONICAL_PREFIX})${STORAGE_PREFIX}';") ||
    ! SSL_MISMATCH_COUNT=$(run_scalar_query \
        "SELECT COUNT(*) FROM ${TABLES_PREFIX}admin_servers WHERE COALESCE(streaming_skip_ssl_check,-1)<>${EXPECTED_SSL_SKIP} AND ${TLS_ROW_CONDITION};"); then
    echo -e "${RED}ERROR: Could not verify the reconfigured database state${NC}"
    exit 1
fi
if ! [[ "$MATCHING_URL_COUNT" =~ ^[0-9]+$ ]] ||
    ! [[ "$STALE_PROJECT_URL_COUNT" =~ ^[0-9]+$ ]] ||
    ! [[ "$SSL_MISMATCH_COUNT" =~ ^[0-9]+$ ]]; then
    echo -e "${RED}ERROR: Database verification returned invalid counters${NC}"
    exit 1
fi
if [ "$STALE_PROJECT_URL_COUNT" -ne 0 ] || [ "$SSL_MISMATCH_COUNT" -ne 0 ]; then
    echo -e "${RED}ERROR: Reconfigured database values do not match the requested state${NC}"
    exit 1
fi
# An imported site may serve all its storage from other hosts (a CDN, a
# separate storage server), as the init step 40-configure-database.sh accepts.
if [ "$MATCHING_URL_COUNT" -lt 1 ]; then
    if ! EXTERNAL_URL_COUNT=$(run_scalar_query \
        "SELECT COUNT(*) FROM ${TABLES_PREFIX}admin_servers WHERE urls NOT REGEXP '(?m)^https?://(www[.])?${DOMAIN_PATTERN}(:[0-9]+)?/';") ||
        ! [[ "$EXTERNAL_URL_COUNT" =~ ^[0-9]+$ ]] || [ "$EXTERNAL_URL_COUNT" -lt 1 ]; then
        echo -e "${RED}ERROR: Reconfigured database values do not match the requested state${NC}"
        exit 1
    fi
    echo -e "${YELLOW}Storage servers use external hosts (${EXTERNAL_URL_COUNT}), their URLs are left as they are${NC}"
fi
if ! run_query \
    "SELECT server_id, urls, streaming_skip_ssl_check FROM ${TABLES_PREFIX}admin_servers;"; then
    echo -e "${RED}ERROR: Could not verify the reconfigured server state${NC}"
    exit 1
fi
if [ "$PENDING_MULTI_ROUTE" = true ]; then
    capture_multi_application_result || exit 1
    if ! configure_multi_route; then
        exit 1
    fi
    MULTI_ROLLBACK_ARMED=false
    trap - EXIT
    discard_runtime_environment
    RUNTIME_RECREATED=false
    MULTI_DB_BEFORE=''
    MULTI_DB_AFTER=''
    MULTI_SETUP_BEFORE=''
    MULTI_SETUP_AFTER=''
    MULTI_PLUGIN_BEFORE=''
    MULTI_PLUGIN_AFTER=''
    MULTI_TRANSACTION_COMMITTED=false
    CADDY_ROLLBACK_ARMED=false
    CADDY_ROLLBACK_DIR=''
    CADDY_ROUTE_FILE=''
    CADDY_RESERVATION_FILE=''
    CADDY_ROUTE_EXISTED=false
    CADDY_RESERVATION_EXISTED=false
    echo -e "${GREEN}Caddy primary route updated and reloaded${NC}"
fi
echo ""
echo -e "${GREEN}=== Reconfiguration Complete ===${NC}"
