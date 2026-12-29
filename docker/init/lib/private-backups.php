<?php
declare(strict_types=1);

// Run with the site owner's UID while PHP and cron are stopped. No KVS code
// is loaded. First verify every copy, then atomically switch the plugin, then
// remove only the verified originals. The volume records interrupted moves.
umask(0077);
set_error_handler(static function (int $code): bool {
    // A filename or a serialized value can contain private information.
    throw new RuntimeException('Backup storage operation failed. Check permissions and available space.');
});

function requireState(bool $valid, string $message): void
{
    if (!$valid) {
        throw new RuntimeException($message);
    }
}

// A file sync alone does not persist the name created by link or rename.
// Repeat these barriers on resume, even when the names are already visible.
function syncDirectory(string $path): void
{
    $dir = fopen($path, 'rb');
    try {
        requireState(fsync($dir), 'Cannot persist a backup directory.');
    } finally {
        fclose($dir);
    }
}

function replaceSettings(string $file, string $bytes): void
{
    $tmp = $file . '.' . bin2hex(random_bytes(12));
    $out = fopen($tmp, 'xb');
    try {
        requireState(fwrite($out, $bytes) === strlen($bytes) && fsync($out), 'Cannot persist backup settings.');
        fclose($out);
        rename($tmp, $file);
        syncDirectory(dirname($file));
    } finally {
        if (is_file($tmp)) {
            unlink($tmp);
        }
    }
}

function checkDirectory(string $path): void
{
    requireState(!is_link($path), 'Expected a real backup directory.');
    if (!is_dir($path)) {
        mkdir($path, 0700);
    }
    requireState(realpath($path) === $path && is_writable($path), 'Backup directory is not writable.');
}

// A process killed during a copy leaves its unfinished file behind: .copy- in
// the volume, or .return- in the site when kvsctl was bringing the archives
// back for an older version. The archive it was made from is still in place, so
// the file only takes space, and must never pass for an archive.
function dropUnfinished(string $dir, string $kind): void
{
    foreach (new FilesystemIterator($dir) as $entry) {
        if (preg_match("/^\\.$kind-[0-9a-f]{24}$/D", $entry->getFilename())) {
            unlink($entry->getPathname());
        }
    }
}

// A backup still written during an earlier run left its first part in the
// volume. The original holds all of it and more, so the copy can be made again.
function isFirstPart(string $target, string $source): bool
{
    $size = filesize($target);
    if (!is_file($target) || $size >= filesize($source)) {
        return false;
    }
    $input = fopen($source, 'rb');
    $hash = hash_init('sha256');
    hash_update_stream($hash, $input, $size);
    fclose($input);
    return hash_final($hash) === hash_file('sha256', $target);
}

function verifiedCopy(string $source, string $target): void
{
    requireState(!is_link($target), 'Unexpected link in the backup volume.');
    if (file_exists($target) && isFirstPart($target, $source)) {
        unlink($target);
    }
    if (!file_exists($target)) {
        $tmp = dirname($target) . '/.copy-' . bin2hex(random_bytes(12));
        $out = fopen($tmp, 'xb');
        try {
            $input = fopen($source, 'rb');
            $written = stream_copy_to_stream($input, $out);
            requireState($written === fstat($input)['size'], 'Incomplete backup copy.');
            fclose($input);
            touch($tmp, filemtime($source));
            requireState(fsync($out), 'Cannot persist the backup copy.');
            fclose($out);
            // Publish without replacing an existing file.
            link($tmp, $target);
        } finally {
            unlink($tmp);
        }
    }
    requireState(is_file($target) && hash_file('sha256', $source) === hash_file('sha256', $target),
        'A private backup differs from the original. Both copies were kept.');
}

// Keep the original bytes to detect changes before updating the plugin settings.
function readSettings(string $file): array
{
    $raw = file_exists($file) ? file_get_contents($file) : null;
    $config = $raw === null ? [] : unserialize($raw, ['allowed_classes' => false, 'max_depth' => 16]);
    requireState(is_array($config) && ($raw === null || serialize($config) === $raw),
        'Unrecognized backup plugin settings. No changes made.');
    array_walk_recursive($config, static function ($value): void {
        requireState(!is_object($value), 'Only plain backup settings are supported.');
    });
    return [$raw, $config];
}

function configuredFolder(array $config): string
{
    $configured = $config['backup_folder'] ?? '';
    return $configured === '' ? '' : (rtrim($configured, '/') ?: '/');
}

// Anything in the volume but the record of a move and folders without archive:
// KVS writes an access file in its own.
function volumeInUse(string $store): bool
{
    foreach (new FilesystemIterator($store) as $entry) {
        if ($entry->isLink() || !$entry->isDir()) {
            if (!str_starts_with($entry->getFilename(), '.pending')) {
                return true;
            }
        } elseif (!$entry->isReadable() || array_diff(scandir($entry->getPathname()), ['.', '..', '.htaccess'])) {
            return true;
        }
    }
    return false;
}

// Verify the private folder and restrict access to the settings to its owner.
// The settings of a site imported from another server name a folder of the
// volume there. Creating it in an empty volume hides no archive.
function checkManaged(string $folder, string $file, string $raw): void
{
    if (!file_exists($folder) && !is_link($folder) && !volumeInUse(dirname($folder))) {
        checkDirectory($folder);
        syncDirectory(dirname($folder));
        echo 'The backup volume was empty. The private folder of the plugin was created empty: ',
            "copy its archives from the kvs-backups volume of the previous server to keep them.\n";
    }
    requireState(realpath($folder) === $folder && is_dir($folder) && is_writable($folder),
        'The configured private backups are missing. Restore the matching volume before continuing.');
    if (fileperms($file) & 0077) {
        replaceSettings($file, $raw);
    }
}

// An empty notice means the migration still needs to run.
function settledNotice(string $folder, bool $managed, string $old, string $pending): string
{
    if ($managed) {
        return file_exists($pending) ? '' : "Backup plugin already uses private storage.\n";
    }
    if (in_array($folder, ['', $old, '/PATH/admin/data/backup', 'admin/data/backup'], true)) {
        return '';
    }
    return "Custom backup path preserved. Verify its storage is private and accessible in PHP and cron.\n";
}

// Validate the entire site folder before removing unfinished copies.
function siteArchives(string $old): array
{
    $archives = [];
    if (!file_exists($old) && !is_link($old)) {
        return $archives;
    }
    requireState(realpath($old) === $old && is_dir($old), 'Unexpected default backup directory.');
    foreach (new FilesystemIterator($old) as $entry) {
        requireState(!$entry->isLink() && $entry->isFile(), 'admin/data/backup holds a folder or a link. Move it elsewhere before continuing.');
        $name = $entry->getFilename();
        if ($name !== '.htaccess' && !preg_match('/^\.return-[0-9a-f]{24}$/D', $name)) {
            $archives[] = $name;
        }
    }
    dropUnfinished($old, 'return');
    return $archives;
}

// The settings of the plugin return to the default folder when an import runs
// again or the site comes back from a copy. The folder of the earlier move
// serves again, unless an archive of the site has another content there.
function earlierFolder(array $archives, string $old, string $store): ?string
{
    foreach (new FilesystemIterator($store) as $entry) {
        $folder = $entry->getPathname();
        if (!preg_match('/^[0-9a-f]{32}$/D', $entry->getFilename()) || $entry->isLink()
            || !$entry->isDir() || !$entry->isWritable()) {
            continue;
        }
        foreach ($archives as $name) {
            if (is_link("$folder/$name") || (file_exists("$folder/$name") && (!is_file("$folder/$name")
                || filesize("$folder/$name") !== filesize("$old/$name")
                || hash_file('sha256', "$folder/$name") !== hash_file('sha256', "$old/$name")))) {
                continue 2;
            }
        }
        return $entry->getFilename();
    }
    return null;
}

// Persist the destination before creating it so a retry uses the same folder.
function pendingFolder(string $store, string $pending, array $archives, string $old): string
{
    if (!file_exists($pending)) {
        replaceSettings($pending, earlierFolder($archives, $old, $store) ?? bin2hex(random_bytes(16)));
    }
    $folderId = file_get_contents($pending);
    requireState((bool) preg_match('/^[0-9a-f]{32}$/D', $folderId), 'Invalid private backup migration state.');
    return "$store/$folderId";
}

// A copy that cannot fit would first fill the filesystem of the volume, which
// usually holds the database as well.
function requireRoom(array $archives, string $old, string $dest): void
{
    $missing = 0;
    foreach ($archives as $name) {
        if (!file_exists("$dest/$name")) {
            $missing += filesize("$old/$name");
        }
    }
    requireState($missing === 0 || $missing <= disk_free_space($dest),
        'Not enough space in the backup volume for a copy of the archives. Free some space, then retry.');
}

function copyArchives(array $archives, string $old, string $dest): void
{
    checkDirectory($dest);
    dropUnfinished($dest, 'copy');
    requireRoom($archives, $old, $dest);
    syncDirectory(dirname($dest));
    foreach ($archives as $name) {
        verifiedCopy("$old/$name", "$dest/$name");
    }
    syncDirectory($dest);
}

// The copies are durable. If the plugin has already switched, sync its
// settings directory again before removing the original archives.
function switchPlugin(string $file, ?string $raw, array $config, string $dest): void
{
    $plugin = dirname($file);
    if (configuredFolder($config) === $dest) {
        syncDirectory($plugin);
        return;
    }
    syncDirectory(dirname($plugin));
    syncDirectory(dirname($plugin, 2));
    requireState(($raw === null && !file_exists($file)) || ($raw !== null && file_get_contents($file) === $raw),
        'Backup settings changed during migration. Stop PHP and cron before retrying.');
    $config['backup_folder'] = $dest;
    replaceSettings($file, serialize($config));
}

function removeOriginals(array $archives, string $old, string $dest): void
{
    foreach ($archives as $name) {
        clearstatcache();
        requireState(!is_link("$old/$name") && !is_link("$dest/$name")
            && hash_file('sha256', "$old/$name") === hash_file('sha256', "$dest/$name"),
            'An archive changed during migration. Both copies were kept. Stop PHP and cron before retrying.');
        unlink("$old/$name");
    }
    if ($archives) {
        syncDirectory($old);
    }
}

function migrateBackups(string $site, string $store): void
{
    $data = "$site/admin/data";
    $plugin = "$data/plugins/backup";
    $old = "$data/backup";
    $file = "$plugin/data.dat";
    $pending = "$store/.pending";
    requireState(realpath($data) === $data && realpath($store) === $store && is_dir($store)
        && !str_starts_with("$store/", "$site/"), 'Expected a separate backup volume outside the site.');
    checkDirectory("$data/plugins");
    checkDirectory($plugin);
    requireState(!is_link($file) && !is_link($pending), 'Unexpected link in backup settings.');
    [$raw, $config] = readSettings($file);
    $folder = configuredFolder($config);
    $managed = (bool) preg_match('~^' . preg_quote($store, '~') . '/[0-9a-f]{32}$~D', $folder);
    if ($managed) {
        checkManaged($folder, $file, $raw);
    }
    $notice = settledNotice($folder, $managed, $old, $pending);
    if ($notice !== '') {
        echo $notice;
        return;
    }

    $archives = siteArchives($old);
    $dest = pendingFolder($store, $pending, $archives, $old);
    requireState(!$managed || $dest === $folder, 'Private backup migration state does not match this site.');
    copyArchives($archives, $old, $dest);
    switchPlugin($file, $raw, $config, $dest);
    removeOriginals($archives, $old, $dest);
    unlink($pending);
    syncDirectory($store);
    printf("Backup plugin moved to private storage. Verified %d files.\n", count($archives));
}

try {
    migrateBackups($argv[1], $argv[2]);
} catch (Throwable $error) {
    fwrite(STDERR, "Backup migration stopped. " . ($error instanceof RuntimeException
        ? $error->getMessage() : 'Check the plugin settings and volume.') . "\n");
    exit(1);
}
