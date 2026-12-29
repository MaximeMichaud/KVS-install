#!/bin/bash
set -e

# Configure KVS PHP files (setup.php, setup_db.php)
# shellcheck disable=SC1091
source /init/lib/common.sh

# The literal value of a $config key in setup.php, from the first
# line that sets it, with any spacing around the brackets and the equal
# sign. Ports may also be unquoted integers.
setup_php_value() {
    local key="$1"

    # shellcheck disable=SC2016  # The dollar sign is part of the PHP text.
    sed -n -E "s/^[[:space:]]*\\\$config[[:space:]]*\\[[[:space:]]*['\"]${key}['\"][[:space:]]*\\][[:space:]]*=[[:space:]]*(['\"]([^'\"]*)['\"]|([0-9]+))[[:space:]]*;.*/\\2\\3/p" \
        "$KVS_PATH/admin/include/setup.php" | head -n 1
}

# adopt_setup_php_binary <key> <container path> [other path in the image...]
# KVS runs every background task through $config['php_path'], every
# screenshot through image_magick_path, conversions through ffmpeg_path and
# backups through mysqldump_path. A site imported from another server names
# them where that server had them; anything the PHP and cron images do not
# ship at that path is pointed at the container path. A key the file does
# not set is left alone.
adopt_setup_php_binary() {
    local key="$1"
    local container_path="$2"
    local current
    local known
    shift 2

    current=$(setup_php_value "$key")
    [ -n "$current" ] || return 0
    for known in "$container_path" "$@"; do
        [ "$current" != "$known" ] || return 0
    done
    set_setup_php_value "$key" "$container_path" || return 1
    log_info "${key%_path} path: $current is not in the container, set to $container_path"
}

escape_sed_replacement() {
    local value="$1"

    value=${value//\\/\\\\}
    value=${value//&/\\&}
    value=${value//#/\\#}
    printf '%s' "$value"
}

# Rewrite literal settings without evaluating the imported PHP file.
# Keep unsupported expressions unchanged and fail before claiming success.
set_setup_php_value() {
    local key="$1" value="$2" encoded
    encoded=${value//\\/\\\\}
    encoded=${encoded//\"/\\\"}
    encoded=${encoded//\$/\\\$}
    encoded=$(escape_sed_replacement "$encoded")
    # shellcheck disable=SC2016  # The dollar sign is part of the PHP text.
    sed -E -i "s#^([[:space:]]*\\\$config[[:space:]]*\\[[[:space:]]*['\"]${key}['\"][[:space:]]*\\][[:space:]]*=[[:space:]]*)(\"[^\"]*\"|'[^']*'|[0-9]+)([[:space:]]*;)#\\1\"${encoded}\"\\3#" \
        "$KVS_PATH/admin/include/setup.php"
    if [ "$(setup_php_value "$key")" != "$value" ]; then
        log_error "Could not configure $key in setup.php"
        return 1
    fi
}

# adopt_user_ini_paths <old project path>
# PHP-FPM applies the .user.ini files of the site on every request. One that
# names a file under the directory the site had on the old server (an
# auto_prepend_file above all) fails every page once the site lives at
# KVS_PATH: point those paths at KVS_PATH. The old directory is one when a
# "/", a quote, ";", ":" (the separator of open_basedir and include_path),
# white space (a space, a tab, the carriage return of a CRLF line) or the
# end of the line follows it, never when it only starts a longer name.
# contents/ is not walked, PHP does not run there and it holds most of the
# files.
adopt_user_ini_paths() {
    local old="$1" old_pattern new file boundary=$'[/"\';:[:space:]]'

    old_pattern=$(printf '%s' "$old" | sed -e 's/[][\\.^$*+?(){}|#]/\\&/g')
    new=$(escape_sed_replacement "$KVS_PATH")
    while IFS= read -r -d '' file; do
        grep -Eq "${old_pattern}(${boundary}|\$)" "$file" || continue
        sed -E -i "s#${old_pattern}(${boundary}|\$)#${new}\\1#g" "$file"
        log_info "${file#"$KVS_PATH"/}: paths under $old now under $KVS_PATH"
    done < <(find "$KVS_PATH" -path "$KVS_PATH/contents" -prune -o -name .user.ini -type f -print0)
}

# adopt_plugin_setting_paths <old project path>
# KVS plugins keep their settings as a serialized PHP array in
# admin/data/plugins/<plugin>/data.dat, absolute paths included: the backup
# plugin its backup directory, which would still name the old server's and
# list none of the backups the site brought along. Settings naming a path
# under the old project directory move under KVS_PATH; a file that is not a
# plain serialized array stays as it is.
adopt_plugin_setting_paths() {
    local old="$1" file result

    for file in "$KVS_PATH"/admin/data/plugins/*/data.dat; do
        [ -f "$file" ] || continue
        grep -Fq "$old" "$file" || continue
        # shellcheck disable=SC2016  # PHP code.
        if ! result=$(php -r '
            [, $file, $old, $new] = $argv;
            $data = @unserialize(file_get_contents($file), ["allowed_classes" => false]);
            if (!is_array($data)) {
                exit(0);
            }
            $changed = false;
            $plain = true;
            array_walk_recursive($data, function (&$value) use ($old, $new, &$changed, &$plain) {
                if (is_object($value)) {
                    $plain = false;
                } elseif (is_string($value) && ($value === $old || strncmp($value, "$old/", strlen($old) + 1) === 0)) {
                    $value = $new . substr($value, strlen($old));
                    $changed = true;
                }
            });
            if ($changed && $plain) {
                if (file_put_contents("$file.kvs-install", serialize($data)) === false || !rename("$file.kvs-install", $file)) {
                    exit(1);
                }
                echo "changed";
            }
        ' "$file" "$old" "$KVS_PATH"); then
            log_warn "${file#"$KVS_PATH"/}: could not move its settings under $old to $KVS_PATH"
            continue
        fi
        [ "$result" != changed ] || log_info "${file#"$KVS_PATH"/}: settings under $old now under $KVS_PATH"
    done
}

# Configure setup.php
if [ -f "$KVS_PATH/admin/include/setup.php" ]; then
    log_info "Configuring setup.php..."

    # A working container site already uses KVS_PATH. Its cache may depend on
    # PHP/cron overrides that this init container cannot inspect. Preserve that
    # route on reruns; kvsctl handles eligible migrations for existing sites.
    # Read this before replacing /PATH, which marks a fresh archive.
    configured_project_path=$(setup_php_value project_path)
    configured_project_path=${configured_project_path%/}
    if [ "$configured_project_path" = "$KVS_PATH" ]; then
        # Read by 80-manticore.sh, in this run only.
        install -d -m 0700 "$KVS_INIT_RUN_DIR"
        : > "$KVS_INIT_RUN_DIR/site-in-place"
    fi

    # A fresh archive names the site "KVS": the domain takes its place while
    # project_path is still the placeholder, which only a fresh archive has.
    # An imported site keeps the title it was given, and so does a rerun.
    if [ -n "$DOMAIN" ] && [ "$configured_project_path" = /PATH ]; then
        sed -i "/\$config\[.project_title.\]=/s/KVS/${DOMAIN}/" "$KVS_PATH/admin/include/setup.php"
    fi

    # Replace /PATH placeholder (fresh archives)
    sed -i "s|/PATH|$KVS_PATH|g" "$KVS_PATH/admin/include/setup.php"

    # Imported files can use either quote style and ordinary PHP spacing.
    old_project_path=$(setup_php_value project_path)
    old_project_path=${old_project_path%/}
    if [ -n "$old_project_path" ] && [ "$old_project_path" != "$KVS_PATH" ]; then
        adopt_user_ini_paths "$old_project_path"
        adopt_plugin_setting_paths "$old_project_path"
        # 80-manticore.sh replaces the search engine of the old server. A run
        # stopped before it would leave that engine for the owner's.
        rm -f -- "$KVS_PATH/admin/data/plugins/external_search/data.dat"
    fi
    # Written once the other files follow: a run stopped before this line
    # still finds the old directory and rewrites what is left.
    set_setup_php_value project_path "$KVS_PATH"
    log_info "Project path: $KVS_PATH"

    # Configure project_url based on USE_WWW
    PROJECT_URL=$(get_project_url)
    set_setup_php_value project_url "$PROJECT_URL"
    log_info "Project URL: $PROJECT_URL"

    # Fresh archives and imports from another path adopt the private cache.
    # An import already using KVS_PATH is conservatively treated like a rerun.
    # Keep the loopback relay for existing consumers that use localhost.
    if [ "$configured_project_path" != "$KVS_PATH" ] && [ -n "$(setup_php_value memcache_server)" ]; then
        set_setup_php_value memcache_server cache
        if [ -n "$(setup_php_value memcache_port)" ]; then
            set_setup_php_value memcache_port 11211
        fi
        log_info "Memcache: direct connection to cache:11211"
    fi

    # The binaries as the PHP and cron images ship them (docker/php and
    # docker/cron Dockerfiles), with the links they add for KVS.
    adopt_setup_php_binary ffmpeg_path /usr/bin/ffmpeg /usr/local/bin/ffmpeg
    adopt_setup_php_binary php_path /usr/local/bin/php /usr/bin/php
    adopt_setup_php_binary image_magick_path /usr/bin/convert /usr/local/bin/convert
    adopt_setup_php_binary mysqldump_path /usr/bin/mysqldump /usr/bin/mariadb-dump

    # Two debug switches of setup.php fill admin/logs without limit:
    # $config['enable_debug'] ("for dev debugging" in the stock file) and
    # $config['sql_debug'], which the stock file does not carry (KVS support
    # adds the line by hand) and which writes every query into
    # debug_sql_get.txt and debug_sql_post.txt, gigabytes on a busy site. An
    # old server may have left either on; the site starts here without them.
    for debug_key in enable_debug sql_debug; do
        if [ "$(setup_php_value "$debug_key")" = true ]; then
            # shellcheck disable=SC2016  # The dollar sign is part of the PHP text.
            sed -E -i "s#^([[:space:]]*\\\$config[[:space:]]*\\[[[:space:]]*['\"]${debug_key}['\"][[:space:]]*\\][[:space:]]*=[[:space:]]*)['\"]true['\"]#\\1\"false\"#" \
                "$KVS_PATH/admin/include/setup.php"
            log_info "KVS $debug_key was on in setup.php: turned off, it fills admin/logs on every request"
        fi
    done
else
    log_warn "setup.php not found, skipping PHP configuration"
fi

# Configure database connection
if [ -f "$KVS_PATH/admin/include/setup_db.php" ]; then
    log_info "Configuring database connection..."
    db_file="$KVS_PATH/admin/include/setup_db.php"
    db_temp=$(
        umask 077
        mktemp -- "${db_file%/*}/.setup_db.XXXXXXXX.php"
    )
    trap 'rm -f -- "$db_temp"' EXIT

    # Parse literals without running imported PHP. A password can contain
    # quotes, backslashes and newlines, including a final newline.
    php -d short_open_tag=1 /dev/stdin "$db_file" "$db_temp" <<'PHP'
<?php
// The constant a string literal names, in either quote style. A
// double-quoted name with an escape sequence is refused, not decoded.
function literalName($token) {
    if (!$token || !$token->is(T_CONSTANT_ENCAPSED_STRING)) {
        return null;
    }
    $inner = substr($token->text, 1, -1);
    if ($token->text[0] === '"' && str_contains($inner, "\\")) {
        throw new RuntimeException("setup_db.php names a constant with an escape sequence: write it out");
    }
    return $inner;
}

function settingsIn($source, $values) {
    $tokens = PhpToken::tokenize($source, TOKEN_PARSE);
    $code = array_values(array_filter($tokens, fn($t) => !$t->isIgnorable()));
    $settings = [];
    foreach ($code as $i => $token) {
        // define() or \define(); any other call with that name counts too,
        // so a second definition of a setting is refused, never ignored.
        if (!$token->is([T_STRING, T_NAME_FULLY_QUALIFIED]) || strtolower(ltrim($token->text, "\\")) !== "define"
            || ($code[$i + 1]->text ?? "") !== "(") {
            continue;
        }
        $name = literalName($code[$i + 2] ?? null);
        if ($name === null || !array_key_exists($name, $values)) {
            continue;
        }
        $value = $code[$i + 4] ?? null;
        if (isset($settings[$name]) || ($code[$i + 3]->text ?? "") !== ","
            || !$value || !$value->is(T_CONSTANT_ENCAPSED_STRING) || $value->text[0] !== "'"
            || ($code[$i + 5]->text ?? "") !== ")") {
            throw new RuntimeException("setup_db.php does not define $name as a single literal");
        }
        $settings[$name] = $value;
    }
    foreach ($values as $name => $_) {
        if (!isset($settings[$name])) {
            throw new RuntimeException("setup_db.php does not define $name as expected");
        }
    }
    return [$tokens, $settings];
}

$password = getenv("MARIADB_PASSWORD");
if ($password === false) {
    fwrite(STDERR, "MARIADB_PASSWORD is missing from the environment\n");
    exit(1);
}
$domain = getenv("DOMAIN");
$values = ["DB_HOST" => "mariadb", "DB_LOGIN" => $domain, "DB_DEVICE" => $domain, "DB_PASS" => $password];
try {
    [$tokens, $settings] = settingsIn(file_get_contents($argv[1]), $values);
    foreach ($values as $name => $value) {
        $settings[$name]->text = var_export($value, true);
    }
    $output = implode("", $tokens);
    if (file_put_contents($argv[2], $output) !== strlen($output)) {
        throw new RuntimeException("Could not write the private setup_db.php");
    }
    [, $written] = settingsIn(file_get_contents($argv[2]), $values);
    foreach ($values as $name => $expected) {
        $literal = substr($written[$name]->text, 1, -1);
        if (strtr($literal, ["\\\\" => "\\", "\\'" => "'"]) !== $expected) {
            throw new RuntimeException("Could not encode $name in setup_db.php");
        }
    }
} catch (ParseError $error) {
    fwrite(STDERR, "Could not parse setup_db.php\n");
    exit(1);
} catch (RuntimeException $error) {
    fwrite(STDERR, $error->getMessage() . "\n");
    exit(1);
}
PHP
    chown 1000:1000 "$db_temp"
    mv -fT -- "$db_temp" "$db_file"
    trap - EXIT
    log_info "Database configured: mariadb/$DOMAIN"
else
    log_warn "setup_db.php not found, skipping database configuration"
fi
