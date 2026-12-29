#!/bin/bash
set -euo pipefail

# The KVS rewrites file (_INSTALL/nginx_config.txt, "SYSTEM / DO NOT CHANGE")
# maps /embed/<id>/ to /player/iframe_embed.php: the player that other sites
# put in an iframe. A server-wide "X-Frame-Options: SAMEORIGIN" reaches that
# response through add_header inheritance and every browser then refuses to
# render the embed, so the site templates must drop the header for it.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRYPOINT="${ROOT_DIR}/docker/nginx/docker-entrypoint.sh"
TEST_DIR=$(mktemp -d)
REAL_OPENSSL=$(type -P openssl || true)

cleanup() {
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -n "$REAL_OPENSSL" ] || fail "OpenSSL is required"

# shellcheck disable=SC2016
MAP_RULE='map $uri $kvs_frame_options {'
# shellcheck disable=SC2016
HEADER_RULE='add_header X-Frame-Options $kvs_frame_options always;'
EMBED_RULE='~^/player/iframe_embed\.php$ "";'

assert_embed_player_not_frame_restricted() {
    local file="$1"

    if grep -Fq 'add_header X-Frame-Options "SAMEORIGIN" always;' "$file"; then
        fail "a fixed X-Frame-Options header also covers the embed player in ${file}"
    fi
    grep -Fq "$MAP_RULE" "$file" ||
        fail "no frame options map in ${file}"
    grep -Fq "$EMBED_RULE" "$file" ||
        fail "the frame options map does not exempt the embed player in ${file}"
    grep -Fq 'default                      "SAMEORIGIN";' "$file" ||
        fail "the frame options map does not keep SAMEORIGIN for the site in ${file}"
    grep -Fq "$HEADER_RULE" "$file" ||
        fail "X-Frame-Options is not sent from the map in ${file}"
    # The map must sit in the http context, before the first server block.
    [ "$(grep -nF "$MAP_RULE" "$file" | head -n 1 | cut -d: -f1)" -lt \
        "$(grep -n '^server {' "$file" | head -n 1 | cut -d: -f1)" ] ||
        fail "the frame options map is not declared before the server blocks in ${file}"
}

# The generated config must keep the nginx variables of the map untouched.
run_rendered_template_case() {
    local domain='example.com'
    local case_dir="${TEST_DIR}/rendered"
    local ssl_dir="${case_dir}/etc/nginx/ssl/${domain}"
    local generated_config="${case_dir}/etc/nginx/conf.d/kvs.conf"

    mkdir -p "$ssl_dir" "${case_dir}/etc/nginx/templates" \
        "${case_dir}/etc/nginx/conf.d"
    "$REAL_OPENSSL" req -x509 -nodes -days 1 -newkey rsa:1024 \
        -keyout "${ssl_dir}/key.pem" \
        -out "${ssl_dir}/cert.pem" \
        -subj "/CN=${domain}" \
        -addext "subjectAltName=DNS:${domain},DNS:www.${domain}" \
        >/dev/null 2>&1
    cp "${ROOT_DIR}/conf/nginx/templates/kvs.conf.tpl" \
        "${case_dir}/etc/nginx/templates/kvs.conf.tpl"
    sed \
        -e "s|/etc/nginx|${case_dir}/etc/nginx|g" \
        -e "s|/run/kvs-nginx|${case_dir}/run/kvs-nginx|g" \
        -e 's|exec /docker-entrypoint.sh "$@"|exec "$@"|' \
        -e '/^[[:space:]]*monitor_certificate_changes &$/c\    : # Not needed here.' \
        -e '\|^/usr/local/bin/rotate-site-logs &$|c\: # Not needed here.' \
        "$ENTRYPOINT" > "${case_dir}/docker-entrypoint.sh"

    DOMAIN="$domain" USE_WWW=false SSL_PROVIDER=selfsigned \
        bash "${case_dir}/docker-entrypoint.sh" true >/dev/null

    assert_embed_player_not_frame_restricted "$generated_config"
    # A location with its own add_header inherits none of the server's, so
    # the SVG and font location repeats the header: each response gets it
    # once, from the server or from that location.
    [ "$(grep -Fc "$HEADER_RULE" "$generated_config")" -eq 2 ] ||
        fail "the rendered config does not send X-Frame-Options exactly once per response"
    [ "$(HEADER_RULE="$HEADER_RULE" awk '
        /location ~\* \\\.\(\?:svgz\?\|ttf\|ttc\|otf\|eot\|woff2\?\)\$ \{/ { inside = 1; next }
        inside && /^[[:space:]]*\}/ { inside = 0 }
        inside && index($0, ENVIRON["HEADER_RULE"]) { count++ }
        END { print count + 0 }
    ' "$generated_config")" -eq 1 ] ||
        fail "the SVG and font location does not send X-Frame-Options exactly once"
}

assert_embed_player_not_frame_restricted \
    "${ROOT_DIR}/conf/nginx/templates/kvs.conf.tpl"
assert_embed_player_not_frame_restricted \
    "${ROOT_DIR}/docker/multi-site/nginx/kvs-caddy.conf.template"
run_rendered_template_case

# Caddy, in front of the multi-site one, must not put back the header that
# Nginx leaves out of the embed player.
assert_caddy_route_leaves_frame_options_to_nginx() {
    local work="${TEST_DIR}/route" route

    mkdir -p "$work/docker"
    (cd "$ROOT_DIR/docker" && cp --parents bin/resolve-bases.sh images.lock lib/kvs-php.sh \
        init/lib/kvs-archive.sh multi-site/site-manager.sh "$work/docker")
    mkdir -p "$work/docker/multi-site/caddy/sites"
    bash "$work/docker/multi-site/site-manager.sh" proxy-config example.com internal false false \
        > "$work/out" 2>&1 || fail "no Caddy route was generated: $(cat "$work/out")"
    route="$work/docker/multi-site/caddy/sites/example.com.caddy"
    grep -Fq 'reverse_proxy n.example.com:80' "$route" || fail "the Caddy route does not reach the site"
    for route in "$route" "$ROOT_DIR/docker/multi-site/caddy/sites/example.com.caddy.template"; do
        if grep -Eiq '^[[:space:]]*[+?>]?X-Frame-Options' "$route"; then
            fail "Caddy sends X-Frame-Options for the embed player too in ${route##*/}"
        fi
    done
}
assert_caddy_route_leaves_frame_options_to_nginx

echo "PASS: Nginx embed frame hardening"
