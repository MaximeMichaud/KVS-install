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

function requireState(bool $ok, string $message): void
{
    if (!$ok) {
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

function verifiedCopy(string $source, string $target): void
{
    requireState(!is_link($target), 'Unexpected link in the backup volume.');
    if (!file_exists($target)) {
        $tmp = dirname($target) . '/.copy-' . bin2hex(random_bytes(12));
        $out = fopen($tmp, 'xb');
        try {
            $in = fopen($source, 'rb');
            $written = stream_copy_to_stream($in, $out);
            requireState($written === fstat($in)['size'], 'Incomplete backup copy.');
            fclose($in);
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
    $raw = file_exists($file) ? file_get_contents($file) : null;
    $config = $raw === null ? [] : unserialize($raw, ['allowed_classes' => false, 'max_depth' => 16]);
    requireState(is_array($config) && ($raw === null || serialize($config) === $raw),
        'Unrecognized backup plugin settings. No changes made.');
    array_walk_recursive($config, static function ($value): void {
        requireState(!is_object($value), 'Only plain backup settings are supported.');
    });
    $configured = $config['backup_folder'] ?? '';
    $folder = $configured === '' ? '' : (rtrim($configured, '/') ?: '/');
    $managed = preg_match('~^' . preg_quote($store, '~') . '/[0-9a-f]{32}$~D', $folder);
    if ($managed) {
        requireState(realpath($folder) === $folder && is_dir($folder) && is_writable($folder),
            'The configured private backups are missing. Restore the matching volume before continuing.');
        if (fileperms($file) & 0077) {
            replaceSettings($file, $raw);
        }
        if (!file_exists($pending)) {
            echo "Backup plugin already uses private storage.\n";
            return;
        }
    } elseif (!in_array($folder, ['', $old, '/PATH/admin/data/backup', 'admin/data/backup'], true)) {
        echo "Custom backup path preserved. Verify its storage is private and accessible in PHP and cron.\n";
        return;
    }

    $archives = [];
    if (file_exists($old) || is_link($old)) {
        requireState(realpath($old) === $old && is_dir($old), 'Unexpected default backup directory.');
        foreach (new FilesystemIterator($old) as $entry) {
            requireState(!$entry->isLink() && $entry->isFile(), 'admin/data/backup holds a folder or a link. Move it elsewhere before continuing.');
            $name = $entry->getFilename();
            if ($name !== '.htaccess' && !preg_match('/^\.return-[0-9a-f]{24}$/D', $name)) {
                $archives[] = $name;
            }
        }
        dropUnfinished($old, 'return');
    }

    if (!file_exists($pending)) {
        replaceSettings($pending, bin2hex(random_bytes(16)));
    }
    $id = file_get_contents($pending);
    requireState((bool) preg_match('/^[0-9a-f]{32}$/D', $id), 'Invalid private backup migration state.');
    $dest = "$store/$id";
    requireState(!$managed || $dest === $folder, 'Private backup migration state does not match this site.');
    checkDirectory($dest);
    dropUnfinished($dest, 'copy');
    syncDirectory($store);
    foreach ($archives as $name) {
        verifiedCopy("$old/$name", "$dest/$name");
    }
    syncDirectory($dest);
    if (!$managed) {
        syncDirectory("$data/plugins");
        syncDirectory($data);
        requireState(($raw === null && !file_exists($file)) || ($raw !== null && file_get_contents($file) === $raw),
            'Backup settings changed during migration. Stop PHP and cron before retrying.');
        $config['backup_folder'] = $dest;
        replaceSettings($file, serialize($config));
    } else {
        syncDirectory($plugin);
    }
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
