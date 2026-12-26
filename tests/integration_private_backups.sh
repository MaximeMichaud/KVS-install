#!/bin/bash
# Run the shipped migration entrypoint, including its mount check, UID change
# and lock, with a synthetic site. No network, CMS, database or host files.
set -euo pipefail
image=${1:?usage: integration_private_backups.sh INIT_IMAGE}
step=/init/docker-entrypoint.d/65-private-backups.sh
docker image inspect "$image" >/dev/null
site=$(docker volume create)
store=
cleanup() {
    docker volume rm "$site" >/dev/null
    if [ -n "$store" ]; then docker volume rm "$store" >/dev/null; fi
}
trap cleanup EXIT
store=$(docker volume create)
run=(docker run --rm --pull never --network none -v "$site:/var/www/kvs")
mounted=(-v "$store:/var/lib/kvs-backups")

"${run[@]}" --entrypoint bash -i "$image" -eu <<'FIXTURE'
cd /var/www/kvs
mkdir -p admin/data/{backup,plugins/backup} admin/plugins/backup
touch admin/plugins/backup/backup.php
printf 'archive payload\n' > 'admin/data/backup/weekly copy.tar.gz'
php -n -r 'file_put_contents("admin/data/plugins/backup/data.dat", serialize([
    "backup_folder" => "/var/www/kvs/admin/data/backup", "auto_backup_weekly" => 1
]));'
chown -R 1000:1000 admin
FIXTURE

if output=$("${run[@]}" --entrypoint "$step" "$image" 2>&1); then
    echo 'A missing persistent volume must stop migration.' >&2
    exit 1
fi
grep -Fq 'Missing persistent kvs-backups volume' <<< "$output"

# The first container moves the archive, another sees the same settings and
# storage. A single copy must be available to both PHP and cron as UID 1000.
output=$("${run[@]}" "${mounted[@]}" --entrypoint "$step" "$image")
grep -Fq 'Verified 1 files' <<< "$output"
output=$("${run[@]}" "${mounted[@]}" --entrypoint "$step" "$image")
grep -Fq 'already uses private storage' <<< "$output"
"${run[@]}" "${mounted[@]}" --user 1000:1000 --entrypoint php -i "$image" -n <<'VERIFY'
<?php
$data = '/var/www/kvs/admin/data';
$settings = "$data/plugins/backup/data.dat";
$config = unserialize(file_get_contents($settings), ['allowed_classes' => false]);
$folder = $config['backup_folder'];
$file = "$folder/weekly copy.tar.gz";
if (!preg_match('~^/var/lib/kvs-backups/[0-9a-f]{32}$~D', $folder)
    || !is_writable($folder) || $config['auto_backup_weekly'] !== 1
    || file_exists("$data/backup/weekly copy.tar.gz")
    || (fileperms($settings) & 0777) !== 0600
    || (fileperms($folder) & 0777) !== 0700
    || file_get_contents($file) !== "archive payload\n"
    || glob('/var/lib/kvs-backups/*/*') !== [$file]) {
    exit(1);
}
VERIFY
echo 'PASS: the init image moves and reopens private backups across containers'
