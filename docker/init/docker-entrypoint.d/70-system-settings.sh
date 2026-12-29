#!/bin/bash
set -e

# Configure KVS system settings (GeoIP, nginx, memory limits)
# shellcheck disable=SC1091
source /init/lib/common.sh
TABLES_PREFIX=$(get_tables_prefix)

# Configure GeoIP database if available
GEOIP_DB=""
if [ -f "/usr/share/geoip/GeoLite2-City.mmdb" ]; then
    GEOIP_DB="/usr/share/geoip/GeoLite2-City.mmdb"
    log_info "Found GeoIP City database"
elif [ -f "/usr/share/geoip/GeoLite2-Country.mmdb" ]; then
    GEOIP_DB="/usr/share/geoip/GeoLite2-Country.mmdb"
    log_info "Found GeoIP Country database"
fi

if [ -z "$GEOIP_DB" ]; then
    log_info "No GeoIP database found in /usr/share/geoip/"
    log_info "To enable: copy GeoLite2-Country.mmdb to docker/geoip/"
fi

# Optimize system settings for nginx and Docker environment
log_info "Configuring system settings..."

# Only update $.geoip_database on existing rows when a GeoIP file is present,
# otherwise a missing file at restart would wipe a previously configured path.
# Always written: a path carried over from another server does not exist
# in the container, and an absent database must read as absent.
GEOIP_UPDATE_CLAUSE=", '\$.geoip_database', '$GEOIP_DB'"

if SQL_OUTPUT=$(MYSQL_PWD="$MARIADB_PASSWORD" \
    mariadb --skip-ssl-verify-server-cert --default-character-set=utf8mb4 -h mariadb -u "$DOMAIN" "$DOMAIN" 2>&1 <<-EOSQL
	INSERT INTO ${TABLES_PREFIX}settings (section, satellite_prefix, value, added_date, version_control)
	VALUES (
		'system',
		'',
		JSON_OBJECT(
			'server_type', 'nginx',
			'cpu_priority', '0',
			'timezone', 'UTC',
			'memory_limit_default', 256,
			'memory_limit_admin', 512,
			'memory_limit_background', 1024,
			'file_upload_disk', 'members',
			'file_upload_url', 'admins',
			'default_timeout', 20,
			'download_timeout', 1800,
			'geoip_info', '',
			'geoip_database', '$GEOIP_DB',
			'file_upload_max_size', 2048,
			'file_download_speed_limit', 0,
			'custom_user_agent', '',
			'custom_ip', '',
			'enable_debug_get_file', false,
			'enable_debug_get_image', false
		),
		NOW(),
		1
	)
	ON DUPLICATE KEY UPDATE
		value = JSON_SET(
			value,
			'$.server_type', 'nginx'$GEOIP_UPDATE_CLAUSE
		),
		version_control = version_control + 1;
	EOSQL
); then
    # The memory and upload limits above are first-run values: on an
    # existing row they stay as the admin left them, this step once put
    # them back at every run.
    log_info "System settings optimized:"
    log_info "  - Server type: nginx"
    log_info "  - Memory limit: 256 MB and upload limit: 2048 MB on a first run, kept as set afterwards"
    if [ -n "$GEOIP_DB" ]; then
        log_info "  - GeoIP: $GEOIP_DB"
    fi
else
    log_warn "Failed to update system settings: $SQL_OUTPUT"
fi
