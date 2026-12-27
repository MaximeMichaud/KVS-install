#!/bin/bash
# The paths a KVS site keeps from its visitors, on the single-site Docker,
# multi-site Docker and standalone configurations, with a real nginx
# and a real PHP-FPM. Each layout runs with two sets of site rules:
#
#   stock   plain "internal" prefix locations and system rewrites, in the
#           form of the nginx_config.txt of a KVS archive
#   own     rules an operator imports: "location ^~" cache policies and an
#           admin location with its own nested handlers, all of which nginx
#           prefers to a regular expression of the server
#
# With either, the server-side directories, the scripts of the plugins,
# phpMyAdmin, and the directories, hidden files and scripts of contents,
# contents2 and static answer 403, while the pages, the uploader, the
# billing, feed and API entry points, the media PHP hands to nginx and the
# public assets keep working. A last pass opens phpMyAdmin the way the
# configuration says, to prove that its location still works.
#
# The site is made of synthetic files. The containers have no network and
# publish no port; tests/run-integration.sh pulls the pinned images.
set -euo pipefail
cd "$(dirname "$0")/.."
nginx_image=$(docker/bin/resolve-bases.sh --get nginx)
php_image=$(docker/bin/resolve-bases.sh --get php-fpm 8.1)
docker image inspect "$nginx_image" "$php_image" >/dev/null
work=$(mktemp -d "${TMPDIR:-/tmp}/kvs-private-paths.XXXXXX")
container="kvs-private-paths-$$-$RANDOM"
cleanup() {
    docker rm -f "$container-php" "$container" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A script says which script ran with which query, any other file its path.
add_file() {
    mkdir -p "$(dirname "$work/$1/$2")"
    case "$2" in
        *.php) printf '%s\n' "<?php echo 'ran ', \$_SERVER['SCRIPT_NAME'], '?', \$_SERVER['QUERY_STRING'], \"\\n\";" ;;
        *) printf 'file /%s\n' "$2" ;;
    esac > "$work/$1/$2"
}

# --- what must be refused: 403, whatever the site rules --------------------
refused=()
for dir in admin/data admin/logs admin/smarty admin/stamp admin/template admin/tools \
    blocks langs template tmp _INSTALL; do
    refused+=("$dir" "$dir/" "$dir/example/")
    for file in example.php example.js example.svg example.dat example/example.tar.gz; do
        add_file site "$dir/$file"
        refused+=("$dir/$file")
    done
done
refused+=(admin/plugins admin/plugins/ admin/plugins/example/ admin/include admin/include/)
for file in admin/plugins/example/example.php admin/plugins/example/example.tpl admin/plugins/example/example.dat \
    admin/include/setup_db.php admin/include/example.js; do
    add_file site "$file"
    refused+=("$file")
done
for dir in contents contents2 static; do
    refused+=("$dir" "$dir/" "$dir/other/" "$dir/other/example.phar/example.php")
    for file in .hidden other/.hidden .hidden-dir/example.css \
        other/example.php other/EXAMPLE.PHP other/example.php7 other/example.php83 other/photo.php.jpg other/example.phtml other/example.phar \
        other/example.cgi other/example.pl other/example.py other/example.sh; do
        add_file site "$dir/$file"
        refused+=("$dir/$file")
    done
done
phpmyadmin=(phpmyadmin phpmyadmin/)
for file in index.php themes/example.css themes/example.woff2 doc/example.html .hidden; do
    add_file phpmyadmin "$file"
    phpmyadmin+=("phpmyadmin/$file")
done

# --- what must be served as a file ------------------------------------------
served=()
for file in admin/plugins/example/example.{css,js,png,svg,woff2} \
    admin/js/example.js admin/styles/example.css admin/tinymce/example.min.js player/skin/example.css \
    contents/videos_screenshots/0/1/320x180/1.jpg contents/albums/main/0/1/1.webp contents/avatars/1.png \
    contents/other/captions.vtt contents/other/manual.pdf contents/other/photo.jpg \
    contents/referers/example.pl/1.jpg contents2/videos_screenshots/0/1/1.jpg \
    static/js/example.js static/styles/example.css static/images/example.svg static/fonts/example.woff2; do
    add_file site "$file"
    served+=("$file")
done

# --- what must reach PHP: <request>|<script and query it runs> --------------
routed=(
    '|/index.php?'
    'no-such-page/?from=2|/index.php?from=2'
    'template-guide/|/index.php?'
    'admin/index.php|/admin/index.php?'
    'admin/videos.php?action=add_new|/admin/videos.php?action=add_new'
    'admin/plugins.php?plugin_id=example|/admin/plugins.php?plugin_id=example'
    'admin/async/example.php|/admin/async/example.php?'
    'admin/include/uploader.php?chunk=1|/admin/include/uploader.php?chunk=1'
    'admin/include/get_upload_status.php?id=1|/admin/include/get_upload_status.php?id=1'
    'admin/feeds/example/|/admin/feeds/get_feed.php?external_id=example'
    'admin/api/fixture-token.php|/admin/api/kvs_api.php?'
    'admin/billings/example/fixture-token.php?type=initial|/admin/billings/example/example.php?type=initial'
    'embed/12/|/player/iframe_embed.php?video_id=12'
    'rss/|/rss_videos.php?'
)
for route in "${routed[@]}"; do
    script=${route#*|/}
    add_file site "${script%%\?*}"
done

# KVS checks the link in PHP, then hands the media file to nginx.
add_file site contents/videos/0/1/1.mp4
cat > "$work/site/get_file.php" <<'PHP'
<?php header('X-Accel-Redirect: /contents/videos/' . rtrim($_GET['file'], '/'));
PHP

cat > "$work/rewrites.conf" <<'NGINX'
rewrite ^/admin/feeds/(.*)/$ /admin/feeds/get_feed.php?external_id=$1 last;
rewrite ^/admin/api/fixture-token\.php$ /admin/api/kvs_api.php last;
rewrite ^/admin/billings/([^/]*)/fixture-token\.php$ /admin/billings/$1/$1.php last;
rewrite ^/embed/([0-9]+)/?$ /player/iframe_embed.php?video_id=$1 last;
rewrite ^/get_file/([0-9]+)/([^/]*)/(.*)$ /get_file.php?sg_id=$1&hash=$2&file=$3 last;
rewrite ^/rss/$ /rss_videos.php last;
rewrite ^/fixture-panel-style$ /phpmyadmin/themes/example.css last;
rewrite ^/fixture-panel-script$ /phpmyadmin/index.php last;
rewrite ^/fixture-panel-page$ /phpmyadmin/doc/example.html last;
rewrite ^/fixture-public$ /admin/plugins/example/example.css last;
NGINX
{
    for dir in admin/data admin/logs admin/plugins admin/smarty admin/stamp admin/template admin/tools \
        blocks template tmp langs; do
        printf 'location /%s/ { internal; }\n' "$dir"
    done
    # Check the URI after server rewrites, including static asset handlers.
    cat - "$work/rewrites.conf" <<'NGINX'
rewrite ^/moved/(.*)$ /admin/data/$1 last;
rewrite ^/fixture-private-style$ /template/example.js last;
rewrite ^/fixture-private-font$ /langs/example.svg last;
rewrite ^/fixture-private-text$ /blocks/example.dat last;
rewrite ^/fixture-private-script$ /contents2/other/example.php last;
NGINX
} > "$work/stock.conf"
{
    for dir in contents contents2 static blocks langs template tmp; do
        printf 'location ^~ /%s/ { expires 30d; }\n' "$dir"
    done
    cat <<'NGINX'
location /admin/ {
    location ~* \.(?:css|js|dat|tpl|gz)$ { expires 30d; }
    location ~ \.php$ {
        fastcgi_pass 127.0.0.1:9000;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
    }
}
NGINX
    cat "$work/rewrites.conf"
} > "$work/own.conf"

cat > "$work/nginx.conf" <<'NGINX'
worker_processes 1;
thread_pool default threads=2;
events {}
http {
    include mime.types;
    include /etc/nginx/conf.d/*.conf;
}
NGINX

# Reads "<status>|<path>|<first line of the body>" lines; no third field
# leaves the body unchecked.
cat > "$work/check.sh" <<'SH'
failed=0
while IFS='|' read -r status path body; do
    rm -f /tmp/body
    got=$(curl --noproxy '*' -ksS --max-time 5 --resolve example.test:443:127.0.0.1 \
        --resolve example.test:80:127.0.0.1 -o /tmp/body -w '%{http_code}' "$1://example.test/$path" \
        < /dev/null) || got="curl status $?"
    first=$(head -n 1 /tmp/body 2>/dev/null || true)
    if [ "$got" != "$status" ] || { [ -n "$body" ] && [ "$first" != "$body" ]; }; then
        echo "FAIL: /$path answered $got \"$first\", expected $status $body" >&2
        failed=$((failed + 1))
    fi
done
exit "$((failed > 0))"
SH

mkdir -p "$work/ssl/example.test"
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 1 -subj /CN=example.test \
    -keyout "$work/ssl/example.test/key.pem" -out "$work/ssl/example.test/cert.pem" 2>/dev/null

# render <layout> <site rules>: the configuration of the layout as its
# installer writes it, with PHP-FPM on the loopback address of the container.
render() {
    local layout=$1 rules=$2 template=conf/nginx/templates/kvs.conf.tpl
    rm -rf "${work:?}/etc"
    mkdir -p "$work/etc/conf.d" "$work/etc/includes"
    cp -R conf/nginx/globals "$work/etc/globals"
    if [ "$layout" != native ]; then
        if [ "$layout" = multi ]; then
            template=docker/multi-site/nginx/kvs-caddy.conf.template
        fi
        cp "$work/$rules.conf" "$work/etc/includes/kvs-rewrites.conf"
        # shellcheck disable=SC2016  # Only substitute template variables.
        DOMAIN=example.test PUBLIC_HOST_RULES='example.test 1;' MAIN_SERVER_NAME=example.test \
            PUBLIC_SERVER_NAMES=example.test KVS_ROOT=/var/www/example.test PHP_FPM_UPSTREAM=127.0.0.1:9000 \
            PROJECT_HTTPS_PORT=443 REDIRECT_HOST=example.test HTTPS_PORT_SUFFIX='' WWW_REDIRECT_BLOCK='' \
            RESOLVER_LINE='' \
            envsubst '${DOMAIN} ${PUBLIC_HOST_RULES} ${MAIN_SERVER_NAME} ${PUBLIC_SERVER_NAMES} ${KVS_ROOT} ${PHP_FPM_UPSTREAM} ${PROJECT_HTTPS_PORT} ${REDIRECT_HOST} ${HTTPS_PORT_SUFFIX} ${WWW_REDIRECT_BLOCK} ${RESOLVER_LINE}' \
            < "$template" > "$work/etc/conf.d/site.conf"
    else
        cp "$work/$rules.conf" "$work/etc/globals/kvs.conf"
        cp conf/nginx/conf.d/domain.conf "$work/etc/conf.d/site.conf"
        (
            set +u
            # shellcheck source=/dev/null
            source ./kvs-install.sh
            # shellcheck disable=SC2034  # Read by the installer's functions.
            DOMAIN=example.test PHP=8.3 USE_WWW=false
            set_site_hostnames
            render_nginx_site_config "$work/etc/conf.d/site.conf"
        )
        sed -i 's|unix:/var/run/php/php8.3-fpm.sock|127.0.0.1:9000|' "$work/etc/conf.d/site.conf"
    fi
    chmod -R a+rX "$work"
}

# check <name>: serves the rendered configuration and requests the paths of
# standard input. It runs in the subshell of a pipe: its status is its result.
check() {
    local name=$1 count attempt status=0 scheme=https
    if [ "$layout" = multi ]; then scheme=http; fi
    cat > "$work/cases"
    count=$(wc -l < "$work/cases")
    docker run -d --pull never --name "$container" --network none --memory 128m --pids-limit 64 \
        -v "$work/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$work/etc/conf.d:/etc/nginx/conf.d:ro" \
        -v "$work/etc/globals:/etc/nginx/globals:ro" -v "$work/etc/includes:/etc/nginx/includes:ro" \
        -v "$work/ssl:/etc/nginx/ssl:ro" -v "$work/site:/var/www/example.test:ro" \
        -v "$work/phpmyadmin:/usr/share/phpmyadmin:ro" -v "$work/check.sh:/check.sh:ro" \
        --entrypoint nginx "$nginx_image" -g 'daemon off;' >/dev/null
    docker run -d --pull never --name "$container-php" --network "container:$container" \
        --memory 256m --pids-limit 64 -v "$work/site:/var/www/example.test:ro" \
        -v "$work/phpmyadmin:/usr/share/phpmyadmin:ro" "$php_image" >/dev/null
    for ((attempt = 0; attempt < 50; attempt++)); do
        if echo '200|index.php|ran /index.php?' |
            docker exec -i "$container" sh /check.sh "$scheme" >/dev/null 2>&1; then
            break
        fi
        sleep 0.2
    done
    if [ "$attempt" -eq 50 ]; then
        docker logs "$container" >&2
        fail "$name: the site did not answer"
    fi
    docker exec -i "$container" sh /check.sh "$scheme" < "$work/cases" || status=1
    docker rm -f "$container-php" "$container" >/dev/null
    [ "$status" -eq 0 ] || fail "$name"
    echo "PASS: $name: $count requests"
}

site_cases() {
    printf '403|%s\n' "${refused[@]}" "${phpmyadmin[@]}"
    printf '403|fixture-panel-%s\n' style script page
    echo '200|fixture-public|file /admin/plugins/example/example.css'
    if [ "$1" = stock ]; then
        echo '403|moved/example.js'
        printf '403|fixture-private-%s\n' style font text script
    fi
    for path in "${served[@]}"; do echo "200|$path|file /$path"; done
    for route in "${routed[@]}"; do echo "200|${route%%|*}|ran ${route#*|}"; done
    echo '200|get_file/1/fixture-hash/0/1/1.mp4/|file /contents/videos/0/1/1.mp4'
    echo '404|contents/videos/0/1/1.mp4'
}

failures=0
for layout in docker multi native; do
    for rules in stock own; do
        render "$layout" "$rules"
        site_cases "$rules" | check "$layout, $rules rules" || failures=$((failures + 1))
    done

    # Without the map entry, phpMyAdmin is served from its own
    # location. Its PHP-FPM pool in Docker listens on a socket this suite
    # has not, hence the 502.
    render "$layout" stock
    sed -i '\|^    ~\*\^/phpmyadmin|d' "$work/etc/conf.d/site.conf"
    {
        echo '200|phpmyadmin/themes/example.css|file /themes/example.css'
        echo '403|phpmyadmin/.hidden'
        if [ "$layout" != native ]; then
            echo '502|phpmyadmin/index.php'
        else
            echo '200|phpmyadmin/index.php|ran /phpmyadmin/index.php?'
        fi
    } | check "$layout, phpMyAdmin opened" || failures=$((failures + 1))
done
[ "$failures" -eq 0 ] || fail "$failures configurations serve a private path or refuse a public one"
echo 'PASS: private paths are refused before the site rules and the KVS entry points keep working'
