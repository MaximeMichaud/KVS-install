<?php
declare(strict_types=1);
/* KVSCTL_PRIVATE_BACKUPS: where the KVS backup plugin keeps its archives.
   "inspect" and "access" change nothing. "return" is the way back to a release
   without the private volume: the init image only ships the move into it. It
   runs as the owner of the site while PHP and cron are stopped, and loads no
   KVS code. Every copy is verified and on disk before the plugin is switched,
   and only then are the copies of the volume removed. The .pending record is
   the one of the init step, which finishes a return that was cut short by
   moving the archives into the volume again. */
umask(0077);
set_error_handler(static function (int $code): bool {
    // The message of PHP names files, which can hold private information.
    throw new RuntimeException('a file operation failed: check the permissions, the free space and the settings of the plugin');
});

function need(bool $valid, string $why): void
{
    if (!$valid) { throw new RuntimeException($why); }
}

// Distinguish the KVS default, the managed volume and a custom folder.
function placeOf(string $folder, string $site, string $store): string
{
    if (in_array($folder, ['', "$site/admin/data/backup", '/PATH/admin/data/backup', 'admin/data/backup'], true)) {
        return 'default';
    }
    return preg_match('~^' . preg_quote($store, '~') . '/[0-9a-f]{32}$~D', $folder) ? 'private' : 'custom';
}

// The folder the plugin is set to, read the way the init step reads it.
function pluginSettings(string $site, string $store): array
{
    $file = "$site/admin/data/plugins/backup/data.dat";
    need(!is_link($file), 'the settings of the plugin are a link');
    $raw = file_exists($file) ? file_get_contents($file) : null;
    $config = $raw === null ? [] : unserialize($raw, ['allowed_classes' => false]);
    need(is_array($config) && ($raw === null || serialize($config) === $raw)
        && is_string($config['backup_folder'] ?? ''), 'the settings of the plugin are not recognized');
    $set = $config['backup_folder'] ?? '';
    $folder = $set === '' ? '' : (rtrim($set, '/') ?: '/');
    return ['file' => $file, 'raw' => $raw, 'config' => $config, 'folder' => $folder,
        'place' => placeOf($folder, $site, $store)];
}

// The unfinished copy of a move or of a return that was cut short.
const UNFINISHED = '/^\.(?:copy|return)-[0-9a-f]{24}$/D';

// The archives of a folder, name to size. The access file KVS writes and the
// unfinished copies of a move or a return cut short are not archives.
function archives(string $dir): array
{
    $found = [];
    if (!file_exists($dir) && !is_link($dir)) { return $found; }
    need(realpath($dir) === $dir && is_dir($dir), 'a backup folder is not a plain directory');
    foreach (new FilesystemIterator($dir) as $entry) {
        need(!$entry->isLink() && $entry->isFile(), (str_ends_with($dir, '/admin/data/backup') ? 'admin/data/backup' : 'the private folder of the plugin')
            . ' holds a folder or a link: move it elsewhere');
        $name = $entry->getFilename();
        if ($name !== '.htaccess' && !preg_match(UNFINISHED, $name)) {
            $found[$name] = $entry->getSize();
        }
    }
    return $found;
}

// What a copy cut short left in its target: the archives already there, which
// the next one keeps, and an unfinished file, which it removes first. Neither
// needs new room.
function held(string $source, string $target): int
{
    if ($source === '' || !is_dir($target)) { return 0; }
    $bytes = array_sum(array_intersect_assoc(archives($target), archives($source)));
    foreach (new FilesystemIterator($target) as $entry) {
        if (preg_match(UNFINISHED, $entry->getFilename())) { $bytes += $entry->getSize(); }
    }
    return $bytes;
}

function usage(string $dir, string $other, string $filesystem): array
{
    $found = $dir === '' ? [] : archives($dir);
    return ['files' => count($found), 'bytes' => array_sum($found), 'held' => held($other, $dir),
        'free' => is_dir($filesystem) ? (int) disk_free_space($filesystem) : 0];
}

function toDisk(string $path): void
{
    $file = fopen($path, 'rb');
    try {
        need(fsync($file), 'a file or directory could not be written to disk');
    } finally {
        fclose($file);
    }
}

function same(string $first, string $second): bool
{
    return !is_link($first) && !is_link($second) && is_file($first) && is_file($second)
        && hash_file('sha256', $first) === hash_file('sha256', $second);
}

function replaceFile(string $path, string $bytes): void
{
    $tmp = $path . '.' . bin2hex(random_bytes(12));
    try {
        need(file_put_contents($tmp, $bytes) === strlen($bytes), 'a setting could not be written');
        toDisk($tmp);
        rename($tmp, $path);
        toDisk(dirname($path));
    } finally {
        clearstatcache();
        if (is_file($tmp)) { unlink($tmp); }
    }
}

function bringBack(string $source, string $target): void
{
    $tmp = dirname($target) . '/.return-' . bin2hex(random_bytes(12));
    try {
        need(copy($source, $tmp), 'an archive could not be copied');
        touch($tmp, filemtime($source));
        toDisk($tmp);
        // Publish without overwriting. The caller syncs the directory once
        // all the copies are verified, before switching the plugin.
        link($tmp, $target);
    } finally {
        clearstatcache();
        if (is_file($tmp)) { unlink($tmp); }
    }
}

// A process killed during a copy leaves its unfinished file behind.
function dropUnfinished(string $dir, string $kind): void
{
    foreach (new FilesystemIterator($dir) as $entry) {
        if (preg_match("/^\\.$kind-[0-9a-f]{24}$/D", $entry->getFilename())) { unlink($entry->getPathname()); }
    }
}

// Check that a pending move belongs to this folder before resuming it.
function hasBegun(string $pending, string $folderId): bool
{
    need(!is_link($pending), 'the record of an unfinished move is a link');
    $began = file_exists($pending);
    need(!$began || file_get_contents($pending) === $folderId, 'the record of an unfinished move names another folder');
    return $began;
}

function openSiteFolder(string $old): void
{
    if (!file_exists($old) && !is_link($old)) { mkdir($old, 0700); }
    archives($old);
    toDisk(dirname($old));
    dropUnfinished($old, 'return');
}

// Verify each shared name refers to the same archive before copying anything.
function missingArchives(array $names, string $folder, string $old): array
{
    $missing = [];
    foreach ($names as $name) {
        if (!file_exists("$old/$name")) {
            $missing[] = $name;
            continue;
        }
        need(same("$folder/$name", "$old/$name"),
            'an archive in admin/data/backup has the name of a private one and another content');
    }
    return $missing;
}

// Record the return, or flush the record of the one that was cut short.
function recordReturn(string $pending, string $folderId, bool $began): void
{
    if ($began) {
        toDisk(dirname($pending));
        return;
    }
    replaceFile($pending, $folderId);
}

// Bring the missing archives back, then switch the plugin to the site.
function switchBack(array $plugin, array $missing, string $old, string $pending, bool $began): void
{
    $folder = $plugin['folder'];
    $made = [];
    try {
        foreach ($missing as $name) {
            bringBack("$folder/$name", "$old/$name");
            $made[] = "$old/$name";
            need(same("$folder/$name", "$old/$name"), 'a copy differs from its archive');
        }
        toDisk($old);
        need(file_get_contents($plugin['file']) === $plugin['raw'], 'the settings of the plugin changed meanwhile');
        $config = $plugin['config'];
        $config['backup_folder'] = $old;
        replaceFile($plugin['file'], serialize($config));
    } catch (Throwable $error) {
        clearstatcache();
        if (file_get_contents($plugin['file']) === $plugin['raw']) {
            // The plugin still reads the volume: leave the site as it was.
            foreach ($made as $path) { unlink($path); }
            if (!$began) { unlink($pending); }
        }
        throw $error;
    }
}

function removePrivate(array $names, string $folder, string $old): void
{
    foreach ($names as $name) {
        need(same("$folder/$name", "$old/$name"), 'an archive changed meanwhile, both copies were kept');
        unlink("$folder/$name");
    }
    // Only the verified copies above, and the unfinished one of a move cut
    // short, belong to this move. Leave any operator files or new arrivals in
    // the volume.
    dropUnfinished($folder, 'copy');
    toDisk($folder);
    if (!(new FilesystemIterator($folder))->valid()) { rmdir($folder); }
}

function returnBackups(string $site, string $store): int
{
    $plugin = pluginSettings($site, $store);
    need($plugin['place'] === 'private', 'the plugin does not use the private volume');
    $folder = $plugin['folder'];
    $folderId = basename($folder);
    $old = "$site/admin/data/backup";
    $pending = "$store/.pending";
    need(!is_link($folder) && is_dir($folder), 'the private folder of the plugin is missing from the volume');
    $began = hasBegun($pending, $folderId);
    openSiteFolder($old);
    $names = array_map('strval', array_keys(archives($folder)));
    $missing = missingArchives($names, $folder, $old);
    recordReturn($pending, $folderId, $began);
    switchBack($plugin, $missing, $old, $pending, $began);
    removePrivate($names, $folder, $old);
    unlink($pending);
    toDisk($store);
    return count($names);
}

try {
    [, $mode, $site, $store] = $argv;
    if ($mode === 'inspect') {
        $plugin = pluginSettings($site, $store);
        $private = $plugin['place'] === 'private';
        $old = $plugin['place'] === 'custom' ? '' : "$site/admin/data/backup";
        $id = is_file("$store/.pending") ? file_get_contents("$store/.pending") : '';
        // The folder of the plugin, or the one an unfinished move was filling.
        $folder = $private ? $plugin['folder']
            : ($old !== '' && preg_match('/^[0-9a-f]{32}$/D', $id) ? "$store/$id" : '');
        echo json_encode([
            'plugin' => is_file("$site/admin/plugins/backup/backup.php"),
            'place' => $plugin['place'],
            'folder' => $plugin['folder'],
            'missing' => $private && !is_dir($plugin['folder']),
            'pending' => file_exists("$store/.pending"),
            'site' => usage($old, $folder, "$site/admin/data"),
            'store' => usage($folder, $old, $store),
        ]);
    } elseif ($mode === 'access') {
        $folder = $argv[4];
        need(is_dir($folder) && is_readable($folder) && is_writable($folder) && is_executable($folder),
            'the folder is missing, or uid 1000 cannot read and write it');
        $resolved = realpath($folder);
        $root = realpath($site);
        need($resolved !== false && $root !== false && !str_starts_with("$folder/", "$site/")
            && !str_starts_with("$resolved/", "$root/"),
            'choose a backup folder outside the web root in the plugin');
        echo '{}';
    } elseif ($mode === 'return') {
        echo json_encode(['files' => returnBackups($site, $store)]);
    } else {
        throw new RuntimeException('unknown mode');
    }
} catch (Throwable $error) {
    fwrite(STDERR, 'Plugin backups: ' . ($error instanceof RuntimeException
        ? $error->getMessage() : 'the settings or the folders of the plugin could not be read') . "\n");
    exit(1);
}
