#!/bin/bash
# Exercise plugin storage with synthetic archives, without a KVS license.
# Single-quoted expressions below run in PHP.
# shellcheck disable=SC2016
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
sandbox=$(mktemp -d "${TMPDIR:-/var/tmp}/kvs-private-backups.XXXXXXXX")
trap 'rm -rf "$sandbox"' EXIT
site=$sandbox/site
store=$sandbox/private
old=$site/admin/data/backup
cfg=$site/admin/data/plugins/backup/data.dat
mkdir -p "$old" "${cfg%/*}" "$store"
migrate() { php -n "$root/docker/init/lib/private-backups.php" "$site" "$store"; }
folder() { php -n -r 'echo unserialize(file_get_contents($argv[1]), ["allowed_classes"=>false])["backup_folder"];' "$cfg"; }
write_config() {
    php -n -r 'file_put_contents($argv[1], serialize(["backup_folder"=>$argv[2],"auto_backup_weekly"=>1,"custom"=>["preserve",false]]));' "$cfg" "$1"
}
refuse() {
    if migrate > "$sandbox/error" 2>&1; then
        echo "Expected a safe stop: $1" >&2
        exit 1
    fi
    grep -q 'Backup migration stopped' "$sandbox/error"
    cmp "$old/week 1.tar.gz" "$sandbox/original"
}

# Custom settings and malformed files must not be silently replaced.
printf 'archive contents' > "$sandbox/original"
cp -p "$sandbox/original" "$old/week 1.tar.gz"
printf 'bad-settings' > "$cfg"
refuse 'bad settings'
grep -Fxq bad-settings "$cfg"
write_config /operator/backups
cp "$cfg" "$sandbox/custom"
migrate
cmp "$cfg" "$sandbox/custom"
cmp "$old/week 1.tar.gz" "$sandbox/original"
write_config /
migrate
[ "$(folder)" = / ]
write_config "$old/"
ln -s "$sandbox/original" "$old/unrelated"
refuse 'link in backup folder'
rm "$old/unrelated"
mkdir "$old/by-hand"
printf partial > "$old/.return-0123456789abcdef01234567"
refuse 'folder in backup folder'
grep -Fq 'admin/data/backup holds a folder or a link' "$sandbox/error"
[ -f "$old/.return-0123456789abcdef01234567" ]
rmdir "$old/by-hand"

# A retry after a partial copy must not clobber an unrelated archive.
id=0123456789abcdef0123456789abcdef
mkdir "$store/$id"
printf '%s' "$id" > "$store/.pending"
printf 'different archive' > "$store/$id/week 1.tar.gz"
refuse 'conflicting name'
grep -Fxq 'different archive' "$store/$id/week 1.tar.gz"
[ "$(folder)" = "$old/" ]
cp -p "$sandbox/original" "$store/$id/week 1.tar.gz"
printf 'other data' > "$old/second.tar.gz"
printf 'Deny from all' > "$old/.htaccess"

# Fail just the directory flush after publication. A verified file alone
# is insufficient when the two directories live on different filesystems.
cat > "$sandbox/fail-sync.php" <<'PHP'
<?php
function fsync($stream): bool {
    return stream_get_meta_data($stream)['uri'] !== getenv('FAIL_SYNC');
}
PHP
fail_sync() {
    local path=$1
    shift
    if FAIL_SYNC="$path" php -n -d disable_functions=fsync -d auto_prepend_file="$sandbox/fail-sync.php" \
        "$@" > "$sandbox/error" 2>&1; then
        echo 'Expected an unsuccessful directory sync to stop the move.' >&2
        exit 1
    fi
    grep -Fq 'directory' "$sandbox/error"
}
move=("$root/docker/init/lib/private-backups.php" "$site" "$store")
fail_sync "$store/$id" "${move[@]}"
[ -f "$store/.pending" ]
[ "$(folder)" = "$old/" ]
cmp "$old/week 1.tar.gz" "$sandbox/original"
# The new setting can already be visible. Retrying must flush it as well.
for _ in 1 2; do
    fail_sync "${cfg%/*}" "${move[@]}"
    [ -f "$store/.pending" ]
    [ "$(folder)" = "$store/$id" ]
    cmp "$old/week 1.tar.gz" "$sandbox/original"
    grep -Fxq 'other data' "$old/second.tar.gz"
done
# A killed copy leaves its unfinished file on either side. A retry removes
# both and takes neither for an archive. Other hidden files are archives.
printf partial > "$store/$id/.copy-0123456789abcdef01234567"
printf partial > "$old/.return-0123456789abcdef01234567"
printf 'hidden data' > "$old/.return-kept"
migrate
[ ! -e "$store/$id/.copy-0123456789abcdef01234567" ]
[ ! -e "$old/.return-0123456789abcdef01234567" ]
[ ! -e "$store/$id/.return-0123456789abcdef01234567" ]
grep -Fxq 'hidden data' "$store/$id/.return-kept"
[ "$(folder)" = "$store/$id" ]
[ ! -f "$store/.pending" ] && [ -f "$old/.htaccess" ]
[ ! -e "$old/week 1.tar.gz" ] && [ ! -e "$old/second.tar.gz" ]
cmp "$sandbox/original" "$store/$id/week 1.tar.gz"
grep -Fxq 'other data' "$store/$id/second.tar.gz"
[ "$(stat -c %a "$store/$id/second.tar.gz")" = 600 ]
[ "$(stat -c %a "$cfg")" = 600 ]
php -n -r '$a=unserialize(file_get_contents($argv[1]), ["allowed_classes"=>false]); exit($a["auto_backup_weekly"]===1 && $a["custom"]===["preserve",false] ? 0 : 1);' "$cfg"
cp "$cfg" "$sandbox/done"
chmod 0644 "$cfg"
migrate
cmp "$cfg" "$sandbox/done"
[ "$(stat -c %a "$cfg")" = 600 ]

# Resume after publishing the config but before removing the old copies.
cp "$sandbox/original" "$old/week 1.tar.gz"
printf '%s' "$id" > "$store/.pending"
migrate
[ ! -f "$old/week 1.tar.gz" ]
cmp "$cfg" "$sandbox/done"
mv "$store/$id" "$store/detached"
cp "$sandbox/original" "$old/week 1.tar.gz"
refuse 'missing volume contents'
cmp "$cfg" "$sandbox/done"

# Fresh installs get a private random folder without enabling a schedule.
rm "$cfg"
migrate
new=$(folder)
[[ "$new" =~ ^$store/[a-f0-9]{32}$ ]]
[ "$(stat -c %a "$new")" = 700 ]
cmp "$sandbox/original" "$new/week 1.tar.gz"
php -n -r 'exit(array_keys(unserialize(file_get_contents($argv[1]))) === ["backup_folder"] ? 0 : 1);' "$cfg"

# An interrupted rollback must also leave all private originals intact.
back=("$root/cli/internal/upgrade/private_backups.php" return "$site" "$store")
fail_sync "$old" "${back[@]}"
[ "$(folder)" = "$new" ]
cmp "$new/week 1.tar.gz" "$sandbox/original"
fail_sync "${cfg%/*}" "${back[@]}"
[ "$(folder)" = "$old" ]
[ -f "$store/.pending" ]
cmp "$new/week 1.tar.gz" "$sandbox/original"
migrate
[ "$(folder)" = "$new" ]
[ ! -f "$store/.pending" ]
cmp "$new/week 1.tar.gz" "$sandbox/original"
# A new site and an empty volume for each of the cases below.
fresh() {
    rm -rf "$site" "$store"
    mkdir -p "$old" "${cfg%/*}" "$store"
}

# setup.sh leaves PHP running. A backup still written during the copy left its
# first part in the volume, and every retry then met two different archives.
fresh
mkdir "$store/$id"
printf '%s' "$id" > "$store/.pending"
printf 'first part' > "$store/$id/week.tar.gz"
printf 'first part, second part' > "$old/week.tar.gz"
migrate || { echo 'The first part of an archive must not block the move.' >&2; exit 1; }
grep -Fxq 'first part, second part' "$store/$id/week.tar.gz"
[ ! -e "$old/week.tar.gz" ]
# Only a file the original fully contains is replaced.
fresh
mkdir "$store/$id"
printf '%s' "$id" > "$store/.pending"
printf 'first part, second part' > "$store/$id/week 1.tar.gz"
printf 'first part' > "$old/week 1.tar.gz"
cp "$old/week 1.tar.gz" "$sandbox/original"
refuse 'shorter original'
grep -Fxq 'first part, second part' "$store/$id/week 1.tar.gz"

# A copy that cannot fit stops before it fills the filesystem that the
# database usually shares. The stub reports the room left in the volume.
fresh
printf '0123456789' > "$old/one.tar.gz"
printf '0123456789' > "$old/two.tar.gz"
cat > "$sandbox/room.php" <<'PHP'
<?php
function disk_free_space(string $dir): float {
    return (float) getenv('ROOM');
}
PHP
with_room() {
    ROOM=$1 php -n -d disable_functions=disk_free_space -d auto_prepend_file="$sandbox/room.php" "${move[@]}"
}
if with_room 19 2> "$sandbox/error"; then
    echo 'A move that cannot fit must stop.' >&2
    exit 1
fi
grep -Fq 'Not enough space' "$sandbox/error"
[ -z "$(find "$store" -name '*.tar.gz')" ]
[ -f "$old/one.tar.gz" ] && [ -f "$old/two.tar.gz" ]
# What an earlier run already copied needs no new room.
cp -p "$old/one.tar.gz" "$store/$(cat "$store/.pending")/one.tar.gz"
with_room 10
[ "$(cat "$(folder)/two.tar.gz")" = 0123456789 ]

# A migration is two passes: the last one brings the settings and the archives
# of the old server back. The archives moved by the first are not stored twice.
fresh
printf 'kept' > "$old/one.tar.gz"
migrate
first=$(folder)
rm "$cfg"
printf 'kept' > "$old/one.tar.gz"
printf 'added since' > "$old/two.tar.gz"
migrate
[ "$(folder)" = "$first" ] || { echo 'A second pass stored the archives twice.' >&2; exit 1; }
[ "$(find "$store" -name '*.tar.gz' | wc -l)" = 2 ]
grep -Fxq 'added since' "$first/two.tar.gz"
# A folder that holds another archive under the same name is left alone.
rm "$cfg"
printf 'different' > "$old/one.tar.gz"
migrate
[ "$(folder)" != "$first" ]
grep -Fxq kept "$first/one.tar.gz"
grep -Fxq different "$(folder)/one.tar.gz"

# A site imported from another Docker server brings settings that name a folder
# of that server's volume. An empty volume holds nothing to protect: the same
# folder is created, so that archives copied from the old volume fit in later.
fresh
write_config "$store/$id"
cp "$cfg" "$sandbox/moved"
mkdir "$store/00000000000000000000000000000000"
printf 'Deny from all' > "$store/00000000000000000000000000000000/.htaccess"
migrate > "$sandbox/output" || { echo 'An imported private folder must not stop an empty volume.' >&2; exit 1; }
grep -Fq "created empty" "$sandbox/output"
cmp "$cfg" "$sandbox/moved"
[ "$(stat -c %a "$store/$id")" = 700 ]
grep -Fq 'already uses private storage' <<< "$(migrate)"
# With archives of another folder in the volume, the step still stops.
rmdir "$store/$id"
mkdir "$store/ffffffffffffffffffffffffffffffff"
printf 'other' > "$store/ffffffffffffffffffffffffffffffff/.hidden.tar.gz"
cp "$sandbox/original" "$old/week 1.tar.gz"
refuse 'archives of another folder'
grep -Fq 'Restore the matching volume' "$sandbox/error"
[ ! -e "$store/$id" ]

# The step of the init image, which setup.sh runs while PHP can still write a
# backup. The writer keeps its file open: what it writes after the removal of
# the original would be lost, and the first part would pass for the archive.
fresh
mkdir -p "$sandbox/bin" "$site/admin/plugins/backup"
touch "$site/admin/plugins/backup/backup.php"
for tool in mountpoint chown; do
    printf '#!/bin/bash\nexit 0\n' > "$sandbox/bin/$tool"
done
printf '#!/bin/bash\nwhile [ "$1" != php ]; do shift; done\nexec "$@"\n' > "$sandbox/bin/setpriv"
chmod +x "$sandbox"/bin/*
sed -e "s|^source .*|source '$root/docker/init/lib/common.sh'; KVS_PATH='$site'|" \
    -e "s|php -n /init/|php -n $root/docker/init/|; s|^store=.*|store='$store'|" \
    "$root/docker/init/docker-entrypoint.d/65-private-backups.sh" > "$sandbox/step.sh"
printf 'complete' > "$old/finished.tar.gz"
touch -d '1 hour ago' "$old/finished.tar.gz"
touch -d '1 day' "$old/finished.tar.gz.future"
(
    exec 3> "$old/current.tar.gz"
    printf 'first part, ' >&3
    sleep 3
    printf 'second part' >&3
) &
writer=$!
until [ -s "$old/current.tar.gz" ]; do sleep 0.1; done
PATH="$sandbox/bin:$PATH" bash "$sandbox/step.sh"
wait "$writer"
[ "$(cat "$(folder)/current.tar.gz")" = 'first part, second part' ] || {
    echo 'The end of a backup written during the move was lost.' >&2
    exit 1
}
[ "$(cat "$(folder)/finished.tar.gz")" = complete ]
[ -f "$(folder)/finished.tar.gz.future" ]

for compose in docker-compose.yml multi-site/docker-compose.site.yml.template; do
    docker compose --env-file "$root/docker/.env.example" -f "$root/docker/$compose" \
        --profile setup config --format json | jq -e '
        [.services | to_entries[] | select(any(.value.volumes[]?;
            .source=="kvs-backups" and .target=="/var/lib/kvs-backups")) | .key] | sort ==
        ["cron","kvs-init","php-fpm"]' >/dev/null
done
echo 'Private backup tests passed.'
