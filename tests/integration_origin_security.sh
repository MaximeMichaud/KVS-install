#!/bin/bash
# Exercise the generated configurations with real, isolated Nginx and Caddy.
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/kvs-origin-http.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
multi="$TEST_DIR/docker/multi-site"
mkdir -p "$multi/caddy/sites"
# Use the installer's real CLI in a temporary directory, with an internal CA.
cp "$ROOT_DIR/docker/multi-site/site-manager.sh" "$multi/site-manager.sh"
CADDY_SITES_DIR="$multi/caddy/sites"
bash "$multi/site-manager.sh" proxy-config example.test internal false true > "$TEST_DIR/caddy-generation.log"
sed -i 's/health_interval 30s/health_interval 1s/' "$CADDY_SITES_DIR/example.test.caddy"
cp "$ROOT_DIR/docker/multi-site/caddy/Caddyfile" "$multi/caddy/Caddyfile"
grep -Fxq 'example.test {' "$CADDY_SITES_DIR/example.test.caddy"
grep -Fxq 'www.example.test {' "$CADDY_SITES_DIR/example.test.caddy"
grep -Fxq '    tls internal' "$CADDY_SITES_DIR/example.test.caddy"
[[ -f $TEST_DIR/kvsctl/lock && -f $TEST_DIR/docker/.kvs-scripts.lock ]]
if [[ ${KVS_TEST_ORIGIN_ROUTE_ONLY:-0} == 1 ]]; then
    echo 'PASS: generated the internal Caddy route and installation locks in the fixture.'
    echo 'SKIP: live origin HTTP and TLS checks (route-only mode).'
    exit 0
fi
# The nginx docker/images.lock pins, and the Caddy the multi-site front end
# runs. tests/run-integration.sh pulls both; this suite never pulls.
NGINX_TEST_IMAGE=${NGINX_TEST_IMAGE:-$("$ROOT_DIR/docker/bin/resolve-bases.sh" --get nginx)}
CADDY_TEST_IMAGE=${CADDY_TEST_IMAGE:-$(sed -n 's/^ *image: *//p' "$ROOT_DIR/docker/multi-site/docker-compose.caddy.yml")}
endpoint=${DOCKER_HOST:-$(docker context inspect "${DOCKER_CONTEXT:-$(docker context show)}" --format '{{.Endpoints.docker.Host}}')}
case "$endpoint" in unix://*) ;; *) echo 'ERROR: local Docker socket required' >&2; exit 1 ;; esac
docker image inspect "$NGINX_TEST_IMAGE" "$CADDY_TEST_IMAGE" >/dev/null
network="kvs-origin-$$-$RANDOM"
containers=()
cleanup() {
    local status=$?
    for container in "${containers[@]}"; do
        if [ "$status" -ne 0 ]; then docker logs "$container" >&2 2>/dev/null || true; fi
        docker rm -f "$container" >/dev/null 2>&1 || true
    done
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

docker network create "$network" >/dev/null
mkdir -p "$TEST_DIR/site" "$TEST_DIR/acme/.well-known/acme-challenge" "$TEST_DIR/includes"
printf 'origin-site-sentinel\n' > "$TEST_DIR/site/index.html"
printf 'acme-sentinel\n' > "$TEST_DIR/acme/.well-known/acme-challenge/proof"
mkdir -p "$TEST_DIR/site/.private" "$TEST_DIR/phpmyadmin/.private"
for root in "$TEST_DIR/site" "$TEST_DIR/phpmyadmin"; do
    mkdir -p "$root/.well-known-backup"
    printf 'private-file-sentinel\n' > "$root/.well-known-backup/proof.css"
    printf 'private-file-sentinel\n' > "$root/.well-known-backup/proof.txt"
    printf 'private-file-sentinel\n' > "$root/.well-known.json"
    for asset in proof.css proof.js proof.svg proof.woff2 proof.txt; do
        printf 'private-file-sentinel\n' > "$root/.private/$asset"
    done
    printf 'public-asset-sentinel\n' > "$root/proof.css"
    printf 'public-asset-sentinel\n' > "$root/proof.svg"
    printf 'public-asset-sentinel\n' > "$root/proof.woff2"
done
mkdir -p "$TEST_DIR/site/.well-known"
printf 'well-known-sentinel\n' > "$TEST_DIR/site/.well-known/proof.txt"
# KVS keeps these out of a browser's reach: admin/include holds setup_db.php
# with the database password, the other directories plugins, logs, compiled
# templates and temporary files, and contents/videos the files KVS hands out
# itself. _INSTALL, the installation files of the archive (the database dump
# and the rewrites), stays on disk after a failed database import, and the
# init extracts it again while nginx serves the site. nginx must answer 403
# or 404 for them, never their source as a static file and never through the
# PHP handler.
protected_paths=(
    admin/include/setup_db.php admin/include/cron.php
    admin/data/proof.php admin/data/plugins/proof/proof.php admin/logs/proof.php
    admin/plugins/proof.php admin/smarty/proof.php admin/stamp/proof.php
    admin/template/proof.php admin/tools/proof.php
    tmp/proof.php blocks/proof.php langs/proof.php template/proof.php
    contents/videos/proof.mp4
    contents/other/evil.php contents/other/up.phar
    admin/data/system/leak.js admin/logs/leak.svg admin/smarty/leak.css
    admin/stamp/leak.png admin/template/leak.webp admin/tools/leak.js tmp/leak.mp4
    _INSTALL/install_db.sql _INSTALL/install_permissions.sh _INSTALL/nginx_config.txt
    _INSTALL/leak.css _INSTALL/proof.php
)
# The admin panel loads a plugin's admin JS and CSS from admin/plugins, so an
# asset there must still be served even though a .php under it is denied: the
# deny of the internal directories must not reach admin/plugins assets.
served_paths=(
    admin/plugins/example_plugin/proof.css admin/plugins/example_plugin/proof.js
    admin/plugins/example_plugin/proof.png
)
# Scripts the PHP handler must still receive, the two admin upload scripts of
# admin/include among them. No PHP-FPM listens behind these containers, so a
# request the handler takes gets 502.
handled_php_paths=(proof.php admin/index.php admin/include/uploader.php admin/include/get_upload_status.php)
for path in "${protected_paths[@]}" "${handled_php_paths[@]}"; do
    mkdir -p "$TEST_DIR/site/$(dirname "$path")"
    printf 'kvs-source-sentinel\n' > "$TEST_DIR/site/$path"
done
for path in "${served_paths[@]}"; do
    mkdir -p "$TEST_DIR/site/$(dirname "$path")"
    printf 'kvs-plugin-asset-sentinel\n' > "$TEST_DIR/site/$path"
done
# PATH_INFO paths through an existing file, which PHP-FPM would run in place
# of the script named: an uploaded up.phar, or any script. They must not reach
# the PHP handler either.
pathinfo_paths=(contents/other/up.phar/x.php proof.php/x.php)
protected_paths+=("${pathinfo_paths[@]}")
: > "$TEST_DIR/includes/kvs-rewrites.conf"
openssl genpkey -genparam -algorithm DH -pkeyopt group:ffdhe2048 \
    -out "$TEST_DIR/dhparam.pem" 2>/dev/null
sed -e 's/worker_processes     auto;/worker_processes     2;/' \
    -e 's|access_log           /var/log/nginx/access.log;|access_log /dev/stdout;|' \
    -e 's|error_log            /var/log/nginx/error.log warn;|error_log /dev/stderr warn;|' \
    "$ROOT_DIR/docker/nginx/nginx.conf" > "$TEST_DIR/nginx.conf"

render() {
    local name=$1 domain=$2 www=$3 provider=$4 template=$5
    local root="$TEST_DIR/$name"
    mkdir -p "$root/etc/nginx/templates" "$root/etc/nginx/conf.d" "$root/etc/nginx/ssl/$domain"
    cp "$template" "$root/etc/nginx/templates/kvs.conf.tpl"
    sed -e "s|/etc/nginx|$root/etc/nginx|g" \
        -e "s|/run/kvs-nginx|$root/run/kvs-nginx|g" \
        -e 's|exec /docker-entrypoint.sh "$@"|exec "$@"|' \
        -e '/^[[:space:]]*monitor_certificate_changes &$/c\    : # No background worker in the rendering fixture.' \
        -e '\|^/usr/local/bin/rotate-site-logs &$|c\: # No background worker in the rendering fixture.' \
        "$ROOT_DIR/docker/nginx/docker-entrypoint.sh" > "$root/entrypoint.sh"
    DOMAIN="$domain" USE_WWW="$www" SSL_PROVIDER="$provider" \
        sh "$root/entrypoint.sh" true > "$root/render.log"
    # Restore the production paths after rendering outside the container.
    sed -i "s|$root/etc/nginx|/etc/nginx|g" "$root/etc/nginx/conf.d/kvs.conf"
    chmod -R a+rX "$TEST_DIR"
}

start_nginx() {
    local name=$1
    local main_config="$TEST_DIR/nginx.conf"
    if [ -f "$TEST_DIR/$name/nginx.conf" ]; then main_config="$TEST_DIR/$name/nginx.conf"; fi
    nginx_container="$network-$name"
    containers+=("$nginx_container")
    docker run -d --pull never --name "$nginx_container" \
        --network "$network" --network-alias n.example.test \
        --add-host php-fpm:127.0.0.1 --memory 128m --pids-limit 128 \
        -p 127.0.0.1::80 -p 127.0.0.1::443 \
        -v "$main_config:/etc/nginx/nginx.conf:ro" \
        -v "$TEST_DIR/$name/etc/nginx/conf.d:/etc/nginx/conf.d:ro" \
        -v "$TEST_DIR/$name/etc/nginx/ssl:/etc/nginx/ssl:ro" \
        -v "$TEST_DIR/dhparam.pem:/etc/nginx/dhparam.pem:ro" \
        -v "$TEST_DIR/includes:/etc/nginx/includes:ro" \
        -v "$ROOT_DIR/conf/nginx/globals:/etc/nginx/globals:ro" \
        -v "$TEST_DIR/site:/var/www/kvs:ro" \
        -v "$TEST_DIR/site:/var/www/example.test:ro" \
        -v "$TEST_DIR/phpmyadmin:/usr/share/phpmyadmin:ro" \
        -v "$TEST_DIR/acme:/var/www/_letsencrypt:ro" \
        --entrypoint nginx "$NGINX_TEST_IMAGE" -g 'daemon off;' >/dev/null
    wait_nginx
}

wait_nginx() {
    # Docker can allocate new ephemeral host ports after a restart.
    http_port=$(docker port "$nginx_container" 80/tcp | sed -n 's/^127\.0\.0\.1://p')
    https_port=$(docker port "$nginx_container" 443/tcp | sed -n 's/^127\.0\.0\.1://p')
    for ((attempt=0; attempt<50; attempt++)); do
        if curl --noproxy '*' -sS --max-time 1 -H "Host: $domain" \
            "http://127.0.0.1:$http_port/" > /dev/null 2>&1; then
            docker exec "$nginx_container" nginx -t > "$TEST_DIR/validation.log" 2>&1
            return
        fi
        sleep 0.1
    done
    fail 'Nginx did not start'
}

request() {
    curl_status=0
    http_status=$(curl --noproxy '*' --http1.1 -ksS --max-time 4 \
        -D "$TEST_DIR/headers" -o "$TEST_DIR/body" -w '%{http_code}' "$@" \
        2> "$TEST_DIR/curl-error") || curl_status=$?
}
assert_closed() {
    request "$@"
    [ "$http_status" = 000 ] || fail "request leaked an HTTP response: $* ($http_status)"
    case "$curl_status" in 52|56) ;; *) fail "expected closed HTTP connection, got curl $curl_status: $*" ;; esac
    [ ! -s "$TEST_DIR/headers" ] || fail 'rejected request leaked headers'
}
assert_tls_rejected() {
    local port=$1 sni=$2
    local args=()
    if [ -n "$sni" ]; then args=(-servername "$sni"); else args=(-noservername); fi
    if timeout 5 openssl s_client -connect "127.0.0.1:$port" "${args[@]}" \
        -showcerts </dev/null > "$TEST_DIR/tls.log" 2>&1; then
        fail "TLS accepted unknown SNI: $sni"
    fi
    grep -q 'BEGIN CERTIFICATE' "$TEST_DIR/tls.log" && fail 'default TLS server exposed a certificate'
    grep -Eiq 'alert|handshake failure' "$TEST_DIR/tls.log" || fail 'TLS failed for an unrelated reason'
}

# TLS 1.3 early data (0-RTT) can be captured and replayed, and PHP cannot
# tell a replayed request from the original. A first handshake stores the
# session; resuming it with a request as early data must not get that data
# accepted.
assert_no_early_data() {
    local port=$1 sni=$2
    printf 'GET /index.html HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$sni" > "$TEST_DIR/early-request"
    rm -f "$TEST_DIR/early-session"
    timeout 5 openssl s_client -connect "127.0.0.1:$port" -servername "$sni" -tls1_3 \
        -sess_out "$TEST_DIR/early-session" -ign_eof < "$TEST_DIR/early-request" > "$TEST_DIR/early.log" 2>&1 || true
    [ -s "$TEST_DIR/early-session" ] || fail "no TLS 1.3 session to resume for $sni"
    timeout 5 openssl s_client -connect "127.0.0.1:$port" -servername "$sni" -tls1_3 \
        -sess_in "$TEST_DIR/early-session" -early_data "$TEST_DIR/early-request" < /dev/null > "$TEST_DIR/early.log" 2>&1 || true
    grep -q '^Reused, TLSv1.3' "$TEST_DIR/early.log" || fail "the TLS 1.3 session of $sni was not resumed: $(cat "$TEST_DIR/early.log")"
    if grep -q 'Early data was accepted' "$TEST_DIR/early.log" ||
        ! grep -Eq 'Early data was (not sent|rejected)' "$TEST_DIR/early.log"; then
        fail "TLS 1.3 early data was accepted for $sni"
    fi
}

hidden_file_failures=0
assert_hidden_files_denied() {
    local base=$1 prefix asset path
    shift
    for prefix in '' /phpmyadmin; do
        for path in .private/proof.css .private/proof.js .private/proof.svg .private/proof.woff2 .private/proof.txt \
            .well-known-backup/proof.css .well-known-backup/proof.txt .well-known.json; do
            request "$@" "$base$prefix/$path"
            if [ "$http_status" != 403 ] || grep -q private-file-sentinel "$TEST_DIR/body"; then
                printf 'FAIL: hidden file %s returned HTTP %s\n' "$base$prefix/$path" "$http_status" >&2
                hidden_file_failures=$((hidden_file_failures + 1))
            fi
        done
        for asset in proof.css proof.svg; do
            request "$@" "$base$prefix/$asset"
            if [ "$prefix" = /phpmyadmin ]; then
                [ "$http_status" = 403 ] || fail "phpMyAdmin is open at $base$prefix/$asset: HTTP $http_status"
                continue
            fi
            [ "$http_status" = 200 ] || fail "public asset $base$prefix/$asset failed: HTTP $http_status"
            grep -qx public-asset-sentinel "$TEST_DIR/body" || fail 'incorrect public asset body'
        done
    done
}

# A location with its own add_header inherits none of the server's: the SVG
# and font location, which adds Access-Control-Allow-Origin, must still send
# every security header a CSS file gets from the server.
asset_header_failures=0
security_headers() {
    tr -d '\r' < "$TEST_DIR/headers" |
        grep -iE '^(x-frame-options|x-content-type-options|x-xss-protection|referrer-policy|strict-transport-security|permissions-policy):' |
        tr '[:upper:]' '[:lower:]' | sort
}
assert_asset_security_headers() {
    local base=$1 expected asset
    shift
    request "$@" "$base/proof.css"
    [ "$http_status" = 200 ] || fail "public asset $base/proof.css failed: HTTP $http_status"
    expected=$(security_headers)
    grep -q '^x-content-type-options: nosniff$' <<< "$expected" ||
        fail "$base/proof.css lacks the server security headers: $expected"
    if grep -qi '^access-control-allow-origin:' "$TEST_DIR/headers"; then
        fail "$base/proof.css got the CORS header of the SVG and font location"
    fi
    for asset in proof.svg proof.woff2; do
        request "$@" "$base/$asset"
        [ "$http_status" = 200 ] || fail "public asset $base/$asset failed: HTTP $http_status"
        if [ "$(security_headers)" != "$expected" ] ||
            ! tr -d '\r' < "$TEST_DIR/headers" | grep -ix 'access-control-allow-origin: \*' >/dev/null; then
            printf 'FAIL: %s does not send the security headers of %s/proof.css with its CORS header: %s\n' \
                "$base/$asset" "$base" "$(security_headers | tr '\n' ' ')" >&2
            asset_header_failures=$((asset_header_failures + 1))
        fi
    done
}

protected_path_failures=0
assert_kvs_paths_protected() {
    local base=$1 path
    shift
    for path in "${protected_paths[@]}"; do
        request "$@" "$base/$path"
        if { [ "$http_status" != 403 ] && [ "$http_status" != 404 ]; } ||
            grep -q kvs-source-sentinel "$TEST_DIR/body"; then
            printf 'FAIL: protected KVS path %s returned HTTP %s\n' "$base/$path" "$http_status" >&2
            protected_path_failures=$((protected_path_failures + 1))
        fi
    done
    for path in "${handled_php_paths[@]}"; do
        request "$@" "$base/$path"
        if [ "$http_status" != 502 ] || grep -q kvs-source-sentinel "$TEST_DIR/body"; then
            printf 'FAIL: PHP script %s did not reach the PHP handler: HTTP %s\n' "$base/$path" "$http_status" >&2
            protected_path_failures=$((protected_path_failures + 1))
        fi
    done
    for path in "${served_paths[@]}"; do
        request "$@" "$base/$path"
        if [ "$http_status" != 200 ] || ! grep -q kvs-plugin-asset-sentinel "$TEST_DIR/body"; then
            printf 'FAIL: plugin asset %s was not served: HTTP %s\n' "$base/$path" "$http_status" >&2
            protected_path_failures=$((protected_path_failures + 1))
        fi
    done
}

for variant in direct www subdomain; do
    domain=example.test
    www=false
    if [ "$variant" = www ]; then www=true; fi
    if [ "$variant" = subdomain ]; then domain=sub.example.test; fi
    canonical="$domain"
    if [ "$www" = true ]; then canonical="www.$domain"; fi
    render "$variant" "$domain" "$www" selfsigned "$ROOT_DIR/conf/nginx/templates/kvs.conf.tpl"
    start_nginx "$variant"

    for pass in initial regenerated; do
        assert_closed "http://127.0.0.1:$http_port/"
        assert_closed -H 'Host: unrelated.test' "http://127.0.0.1:$http_port/"
        assert_closed -H 'Host: [::1]' "http://127.0.0.1:$http_port/"
        assert_closed --http1.0 -H 'Host:' "http://127.0.0.1:$http_port/"
        assert_tls_rejected "$https_port" ''
        assert_tls_rejected "$https_port" unrelated.test
        assert_closed --resolve "$canonical:$https_port:127.0.0.1" \
            -H 'Host: unrelated.test' "https://$canonical:$https_port/"
        assert_closed --http1.0 --resolve "$canonical:$https_port:127.0.0.1" \
            -H 'Host:' "https://$canonical:$https_port/"
        request --resolve "$canonical:$https_port:127.0.0.1" "https://$canonical:$https_port/index.html"
        [ "$http_status" = 200 ] || fail "canonical site failed: HTTP $http_status, curl $curl_status"
        grep -qx 'origin-site-sentinel' "$TEST_DIR/body" || fail 'incorrect canonical site body'
        assert_no_early_data "$https_port" "$canonical"
        assert_hidden_files_denied "https://$canonical:$https_port" --resolve "$canonical:$https_port:127.0.0.1"
        assert_asset_security_headers "https://$canonical:$https_port" --resolve "$canonical:$https_port:127.0.0.1"
        assert_kvs_paths_protected "https://$canonical:$https_port" --resolve "$canonical:$https_port:127.0.0.1"
        request -H "Host: $domain" "http://127.0.0.1:$http_port/path"
        [ "$http_status" = 301 ] || fail 'domain redirect failed'
        grep -Fq "Location: https://$canonical/path" "$TEST_DIR/headers" || fail 'incorrect canonical redirect'
        request -H "Host: $domain" "http://127.0.0.1:$http_port/.well-known/acme-challenge/proof"
        [ "$http_status" = 200 ] || fail 'ACME challenge failed'
        grep -qx acme-sentinel "$TEST_DIR/body" || fail 'incorrect ACME challenge body'
        assert_closed "http://127.0.0.1:$http_port/.well-known/acme-challenge/proof"
        if [ "$variant" = subdomain ]; then assert_tls_rejected "$https_port" "www.$domain"; fi
        if [ "$pass" = initial ]; then
            render "$variant" "$domain" "$www" selfsigned "$ROOT_DIR/conf/nginx/templates/kvs.conf.tpl"
            docker restart "$nginx_container" >/dev/null
            wait_nginx
        fi
    done
    docker rm -f "$nginx_container" >/dev/null
    printf 'PASS: %s host/SNI rejection, valid site, redirects and ACME after regeneration/restart.\n' "$variant"
done

domain=example.test
render proxy "$domain" false none "$ROOT_DIR/docker/multi-site/nginx/kvs-caddy.conf.template"
start_nginx proxy
assert_closed "http://127.0.0.1:$http_port/"
request -H 'Host: example.test' "http://127.0.0.1:$http_port/health"
[ "$http_status" = 200 ] || fail 'named health check failed'
assert_hidden_files_denied "http://127.0.0.1:$http_port" -H 'Host: example.test'
assert_asset_security_headers "http://127.0.0.1:$http_port" -H 'Host: example.test'
assert_kvs_paths_protected "http://127.0.0.1:$http_port" -H 'Host: example.test'
# Run the actual additional-site Compose health check against this upstream.
env DOMAIN=example.test SITE_PREFIX=origin-test MARIADB_ROOT_PASSWORD=test-root MARIADB_PASSWORD=test-user \
    docker compose --env-file "$ROOT_DIR/docker/.env.example" \
    -f "$ROOT_DIR/docker/multi-site/docker-compose.site.yml.template" \
    config --format json > "$TEST_DIR/additional-site.json"
mapfile -t health_command < <(jq -r '.services.nginx.healthcheck.test[1:][]' "$TEST_DIR/additional-site.json")
docker exec "$nginx_container" "${health_command[@]}" > "$TEST_DIR/container-health.log"

caddy_container="$network-caddy"
containers+=("$caddy_container")
docker run -d --pull never --name "$caddy_container" --network "$network" \
    --memory 192m --pids-limit 64 -p 127.0.0.1::80 -p 127.0.0.1::443 \
    -v "$multi/caddy:/etc/caddy:ro" --tmpfs /data --tmpfs /config \
    "$CADDY_TEST_IMAGE" >/dev/null
caddy_http=$(docker port "$caddy_container" 80/tcp | sed -n 's/^127\.0\.0\.1://p')
caddy_https=$(docker port "$caddy_container" 443/tcp | sed -n 's/^127\.0\.0\.1://p')
for ((attempt=0; attempt<50; attempt++)); do
    request --resolve "example.test:$caddy_https:127.0.0.1" "https://example.test:$caddy_https/index.html"
    if [ "$http_status" = 200 ]; then break; fi
    sleep 0.1
done
[ "$http_status" = 200 ] || fail 'Caddy site failed'
grep -qx origin-site-sentinel "$TEST_DIR/body" || fail 'incorrect Caddy site body'
assert_hidden_files_denied "https://example.test:$caddy_https" --resolve "example.test:$caddy_https:127.0.0.1"
assert_kvs_paths_protected "https://example.test:$caddy_https" --resolve "example.test:$caddy_https:127.0.0.1"
# Let active health checks run before proving the route still serves the site.
sleep 3
request --resolve "example.test:$caddy_https:127.0.0.1" "https://example.test:$caddy_https/index.html"
[ "$http_status" = 200 ] || fail 'Caddy marked the hostname-protected upstream unhealthy'
assert_closed "http://127.0.0.1:$caddy_http/"
assert_closed -H 'Host: unrelated.test' "http://127.0.0.1:$caddy_http/"
assert_tls_rejected "$caddy_https" ''
assert_tls_rejected "$caddy_https" unrelated.test
request -H 'Host: example.test' "http://127.0.0.1:$caddy_http/path"
[ "$http_status" = 308 ] || fail 'Caddy HTTP-to-HTTPS redirect failed'
grep -Fq 'Location: https://example.test/path' "$TEST_DIR/headers" || fail 'incorrect Caddy redirect'
printf 'PASS: real Caddy routing, active health checks, unknown HTTP hosts and unknown/missing TLS SNI.\n'

# Exercise the standalone templates using the same Nginx binary in isolation.
domain=example.test
render native "$domain" false selfsigned "$ROOT_DIR/conf/nginx/templates/kvs.conf.tpl"
sed -e 's/user                 www-data;/user                 nginx;/' \
    -e 's/worker_processes     auto;/worker_processes     2;/' \
    "$ROOT_DIR/conf/nginx/nginx.conf" > "$TEST_DIR/native/nginx.conf"
sed -e 's/domain.tld/example.test/g' -e 's/project_url/example.test/g' \
    "$ROOT_DIR/conf/nginx/conf.d/sslgen.conf" > "$TEST_DIR/native/etc/nginx/conf.d/kvs.conf"
start_nginx native
assert_closed "http://127.0.0.1:$http_port/"
assert_tls_rejected "$https_port" ''
request -H 'Host: example.test' "http://127.0.0.1:$http_port/.well-known/acme-challenge/proof"
[ "$http_status" = 200 ] || fail 'standalone ACME bootstrap failed'

# The site vhost as kvs-install.sh writes it: its own host names for the
# domain and USE_WWW, and its own placeholder substitution.
render_native_site() {
    local use_www=$1 dest="$TEST_DIR/native/etc/nginx/conf.d/kvs.conf"
    cp "$ROOT_DIR/conf/nginx/conf.d/domain.conf" "$dest"
    (
        set +eu
        # shellcheck source=/dev/null
        source "$ROOT_DIR/kvs-install.sh"
        # shellcheck disable=SC2034  # read by the installer's functions
        DOMAIN=example.test USE_WWW=$use_www PHP=8.3
        set_site_hostnames
        render_nginx_site_config "$dest"
    ) || fail 'the installer could not render the site vhost'
    chmod a+r "$dest"
}
# Every other host of the domain gets a 301 to the canonical one, whatever
# its name: the redirect server's server_name selects them already.
assert_native_redirect() {
    local host=$1 target=$2
    request --resolve "$host:$https_port:127.0.0.1" "https://$host:$https_port/path"
    [ "$http_status" = 301 ] || fail "standalone redirect of $host failed (HTTP $http_status, curl $curl_status)"
    grep -Fq "Location: https://$target/path" "$TEST_DIR/headers" || fail "incorrect standalone redirect of $host"
}

render_native_site false
docker restart "$nginx_container" >/dev/null
wait_nginx
assert_closed "http://127.0.0.1:$http_port/"
assert_closed -H 'Host: unrelated.test' "http://127.0.0.1:$http_port/"
assert_tls_rejected "$https_port" ''
assert_tls_rejected "$https_port" unrelated.test
assert_closed --resolve "example.test:$https_port:127.0.0.1" \
    -H 'Host: unrelated.test' "https://example.test:$https_port/"
assert_closed --http1.0 --resolve "example.test:$https_port:127.0.0.1" \
    -H 'Host:' "https://example.test:$https_port/"
request --resolve "example.test:$https_port:127.0.0.1" "https://example.test:$https_port/index.html"
[ "$http_status" = 200 ] || fail 'standalone site failed'
grep -qx origin-site-sentinel "$TEST_DIR/body" || fail 'incorrect standalone site body'
assert_no_early_data "$https_port" example.test
assert_hidden_files_denied "https://example.test:$https_port" --resolve "example.test:$https_port:127.0.0.1"
assert_asset_security_headers "https://example.test:$https_port" --resolve "example.test:$https_port:127.0.0.1"
assert_kvs_paths_protected "https://example.test:$https_port" --resolve "example.test:$https_port:127.0.0.1"
request --resolve "example.test:$https_port:127.0.0.1" "https://example.test:$https_port/.well-known/proof.txt"
[ "$http_status" = 200 ] || fail 'standalone well-known directory failed'
grep -qx well-known-sentinel "$TEST_DIR/body" || fail 'incorrect well-known body'
assert_native_redirect www.example.test example.test
assert_native_redirect cdn.example.test example.test

# USE_WWW=true: the site answers on www, the apex and the other subdomains
# are sent there.
render_native_site true
docker restart "$nginx_container" >/dev/null
wait_nginx
request --resolve "www.example.test:$https_port:127.0.0.1" "https://www.example.test:$https_port/index.html"
[ "$http_status" = 200 ] || fail 'standalone www site failed'
grep -qx origin-site-sentinel "$TEST_DIR/body" || fail 'incorrect standalone www site body'
assert_native_redirect example.test www.example.test
assert_native_redirect cdn.example.test www.example.test
assert_tls_rejected "$https_port" unrelated.test
printf 'PASS: standalone bootstrap ACME, host/SNI rejection, configured site and canonical redirect in both www modes.\n'

# A site's own rewrites can already hold a /_INSTALL/ location: the
# operator's own fix, or rules imported with IMPORT_NGINX_REWRITES or
# recovered from the old server. nginx refuses two prefix locations for one
# path ("duplicate location") and would not start, so the generated
# configurations must deny _INSTALL without one. Each layout runs here, with
# no network, with such a location in the file its site rules live in:
# kvs-rewrites.conf for the Docker templates, globals/kvs.conf, where the
# installer copies the KVS rewrites, for the standalone one. nginx -t must
# pass and the files under _INSTALL must still be denied, by the site's own
# ^~ location or, when the site's location is a plain prefix that would serve
# them, by the generated deny.
site_rule_failures=0
assert_site_install_location() {
    local name=$1 rule=$2 base=$3 main_config="$TEST_DIR/nginx.conf" dir="$TEST_DIR/site-rule"
    local container="$network-site-rule" path response status
    shift 3
    if [ -f "$TEST_DIR/$name/nginx.conf" ]; then main_config="$TEST_DIR/$name/nginx.conf"; fi
    rm -rf "$dir"
    mkdir -p "$dir/includes"
    cp -R "$ROOT_DIR/conf/nginx/globals" "$dir/globals"
    printf '%s\n' "$rule" > "$dir/includes/kvs-rewrites.conf"
    printf '%s\n' "$rule" >> "$dir/globals/kvs.conf"
    chmod -R a+rX "$dir"
    local mounts=(
        -v "$main_config:/etc/nginx/nginx.conf:ro"
        -v "$TEST_DIR/$name/etc/nginx/conf.d:/etc/nginx/conf.d:ro"
        -v "$TEST_DIR/$name/etc/nginx/ssl:/etc/nginx/ssl:ro"
        -v "$TEST_DIR/dhparam.pem:/etc/nginx/dhparam.pem:ro"
        -v "$dir/includes:/etc/nginx/includes:ro"
        -v "$dir/globals:/etc/nginx/globals:ro"
        -v "$TEST_DIR/site:/var/www/kvs:ro"
        -v "$TEST_DIR/site:/var/www/example.test:ro"
        -v "$TEST_DIR/phpmyadmin:/usr/share/phpmyadmin:ro"
        -v "$TEST_DIR/acme:/var/www/_letsencrypt:ro"
    )
    if ! docker run --rm --pull never --network none --add-host php-fpm:127.0.0.1 \
        "${mounts[@]}" --entrypoint nginx "$NGINX_TEST_IMAGE" -t > "$dir/validation.log" 2>&1; then
        printf 'FAIL: %s does not start with "%s" in its site rules: %s\n' \
            "$name" "$rule" "$(grep -m 1 emerg "$dir/validation.log")" >&2
        site_rule_failures=$((site_rule_failures + 1))
        return
    fi
    containers+=("$container")
    docker run -d --pull never --name "$container" --network none --add-host php-fpm:127.0.0.1 \
        --memory 128m --pids-limit 128 "${mounts[@]}" \
        --entrypoint nginx "$NGINX_TEST_IMAGE" -g 'daemon off;' >/dev/null
    for ((attempt=0; attempt<50; attempt++)); do
        status=$(docker exec "$container" curl -ksS -o /dev/null -w '%{http_code}' "$@" "$base/index.html" 2>/dev/null) || true
        [ "$status" = 200 ] && break
        sleep 0.1
    done
    [ "$status" = 200 ] || fail "$name did not serve its site with \"$rule\" in its site rules"
    for path in install_db.sql install_permissions.sh nginx_config.txt leak.css proof.php; do
        response=$(docker exec "$container" curl -ksS -w '\n%{http_code}' "$@" "$base/_INSTALL/$path" 2>&1) || true
        if [ "${response##*$'\n'}" != 403 ] || grep -q kvs-source-sentinel <<< "$response"; then
            printf 'FAIL: %s with "%s" in its site rules answered _INSTALL/%s with HTTP %s\n' \
                "$name" "$rule" "$path" "${response##*$'\n'}" >&2
            site_rule_failures=$((site_rule_failures + 1))
        fi
    done
    docker rm -f "$container" >/dev/null
}
render_native_site false
for rule in 'location /_INSTALL/ { }' 'location ^~ /_INSTALL/ { deny all; }'; do
    assert_site_install_location direct "$rule" https://example.test --resolve example.test:443:127.0.0.1
    assert_site_install_location proxy "$rule" http://127.0.0.1 -H 'Host: example.test'
    assert_site_install_location native "$rule" https://example.test --resolve example.test:443:127.0.0.1
done
[ "$site_rule_failures" -eq 0 ] || fail "$site_rule_failures checks failed with a /_INSTALL/ location in the site rules"
printf 'PASS: a /_INSTALL/ location in the site rules keeps nginx starting and _INSTALL denied in every layout.\n'
printf 'PASS: TLS 1.3 early data is refused by the Docker and standalone Nginx configurations.\n'
[ "$hidden_file_failures" -eq 0 ] || fail "$hidden_file_failures hidden-file requests bypassed access restrictions"
printf 'PASS: hidden files are denied and public CSS/SVG assets remain available in every layout.\n'
[ "$asset_header_failures" -eq 0 ] || fail "$asset_header_failures SVG or font responses lost the security headers"
printf 'PASS: SVG and font responses keep the security headers in every layout.\n'
[ "$protected_path_failures" -eq 0 ] || fail "$protected_path_failures requests for KVS internal paths were served or misrouted"
printf 'PASS: KVS internal directories are denied in every layout, and their allowed scripts reach PHP.\n'
