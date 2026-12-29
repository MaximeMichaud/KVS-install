#!/bin/bash
# Common functions for KVS initialization scripts

# Paths
export KVS_PATH="/var/www/kvs"
export KVS_ARCHIVE_DIR="/kvs-archive"
# The files of the KVS archive the steps after the extraction use,
# install_permissions.sh and nginx_config.txt, as this run extracted them.
# The site belongs to uid 1000, which PHP-FPM and cron run as, so a file
# found there may have been put there since; this directory of the
# container's own /tmp may not. init-kvs.sh empties it when a run starts.
export KVS_INIT_RUN_DIR="/tmp/kvs-init-run"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Log functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_step() {
    echo ""
    echo -e "${GREEN}=== $1 ===${NC}"
}

# Find KVS archive (used in multiple scripts)
# Returns path to archive or empty string if not found
find_kvs_archive() {
    # shellcheck source=/dev/null
    source "${BASH_SOURCE[0]%/*}/kvs-archive.sh" || return 1
    select_kvs_archive "$KVS_ARCHIVE_DIR" "${DOMAIN:-}"
}

# Check if KVS is already installed
kvs_is_installed() {
    [ -f "$KVS_PATH/admin/include/setup.php" ]
}

# The MariaDB client of this image (11.4 and later) requires TLS with a
# verified certificate by default. A server without TLS, a MariaDB 10.x
# volume kept from an earlier install, answered "SSL is required, but the
# server does not support it", which the wait below reported as wrong
# credentials. Without the verification the client keeps TLS where the
# server offers it and connects where it does not; the network is the
# stack's own.
# The image sets no locale, and the client then talks latin1: the tables of
# a site kept with an accented prefix were not found, and an accented admin
# login came back in another encoding than the one KVS reads.
# Execute SQL query against MariaDB
# Usage: db_exec "SELECT 1"
db_exec() {
    MYSQL_PWD="$MARIADB_PASSWORD" \
        mariadb --skip-ssl-verify-server-cert --default-character-set=utf8mb4 -h mariadb -u "$DOMAIN" "$DOMAIN" -e "$1" 2>/dev/null
}

# Execute SQL query and capture output
# Usage: result=$(db_query "SELECT COUNT(*) FROM table")
db_query() {
    MYSQL_PWD="$MARIADB_PASSWORD" \
        mariadb --skip-ssl-verify-server-cert --default-character-set=utf8mb4 -h mariadb -u "$DOMAIN" -N -e "$1" "$DOMAIN" 2>/dev/null
}

# Check if database connection works
db_is_ready() {
    MYSQL_PWD="$MARIADB_PASSWORD" \
        mariadb --skip-ssl-verify-server-cert --default-character-set=utf8mb4 -h mariadb -u "$DOMAIN" -e "SELECT 1" "$DOMAIN" > /dev/null 2>&1
}

# Get project URL based on USE_WWW setting
get_project_url() {
    local host
    local port="${PROJECT_HTTPS_PORT:-443}"
    local port_suffix=""

    case "$port" in
        ''|*[!0-9]*)
            log_error "PROJECT_HTTPS_PORT must be a numeric TCP port"
            return 1
            ;;
    esac
    if ((10#$port < 1 || 10#$port > 65535)); then
        log_error "PROJECT_HTTPS_PORT must be between 1 and 65535"
        return 1
    fi
    port=$((10#$port))
    if [ "$port" -ne 443 ]; then
        port_suffix=":${port}"
    fi

    if [ "$USE_WWW" = "true" ]; then
        host="www.${DOMAIN}"
    else
        host="$DOMAIN"
    fi
    printf 'https://%s%s\n' "$host" "$port_suffix"
}

# Safe domain name for use in identifiers (replaces . and - with _)
get_safe_domain() {
    echo "${DOMAIN//[.-]/_}"
}

# Use the same prefix check as the host preflight before issuing SQL.
get_tables_prefix() {
    local setup="$KVS_PATH/admin/include/setup.php"
    local location="$setup${DOMAIN:+ (default host path /var/www/$DOMAIN/admin/include/setup.php)}"
    # shellcheck source=/dev/null
    source "${BASH_SOURCE[0]%/*}/kvs-archive.sh" || return 1
    if [ ! -r "$setup" ]; then
        printf 'ERROR: cannot read %s\n' "$location" >&2
        return 1
    fi
    kvs_read_tables_prefix "$setup" "$location"
}
