#!/bin/bash
# The backup plugin stores database dumps and the site configuration together.
# Only PHP, cron and this one-shot container mount the per-site volume.
set -eu
# shellcheck disable=SC1091
source /init/lib/common.sh

store=/var/lib/kvs-backups
if [ ! -f "$KVS_PATH/admin/plugins/backup/backup.php" ]; then
    exit 0
fi
if ! mountpoint -q "$store"; then
    log_error "Missing persistent kvs-backups volume. Update the Compose mounts for kvs-init, php-fpm and cron first."
    exit 1
fi
chown 1000:1000 "$store"
chmod 0700 "$store"
exec 8<"$store"
if ! flock -n 8; then
    log_error "Another backup migration is already running."
    exit 1
fi

# Never parse site-controlled settings or copy site files as root.
exec setpriv --reuid=1000 --regid=1000 --clear-groups --no-new-privs --reset-env \
    php -n /init/lib/private-backups.php "$KVS_PATH" "$store"
