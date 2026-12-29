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

# A setup run leaves PHP running. A backup still being written keeps writing to
# the original after the move removed it, and its end would be lost: wait until
# nothing changed for ten seconds. A date in the future is not a recent change.
recent_backup() {
    [ -d "$KVS_PATH/admin/data/backup" ] || return 1
    find "$KVS_PATH/admin/data/backup" -maxdepth 1 -type f \
        -newermt '10 seconds ago' ! -newermt '1 minute' -print -quit | grep -q .
}
deadline=$((SECONDS + 600))
while recent_backup; do
    if [ "$SECONDS" -ge "$deadline" ]; then
        log_error "A backup in admin/data/backup is still being written. No archive was moved. Let it finish, then retry."
        exit 1
    fi
    sleep 1
done

# Never parse site-controlled settings or copy site files as root.
exec setpriv --reuid=1000 --regid=1000 --clear-groups --no-new-privs --reset-env \
    php -n /init/lib/private-backups.php "$KVS_PATH" "$store"
