#!/bin/sh
set -e

DOMAIN="${DOMAIN:-example.com}"
USE_WWW="${USE_WWW:-false}"
SSL_PROVIDER="${SSL_PROVIDER:-selfsigned}"
PROJECT_HTTPS_PORT="${PROJECT_HTTPS_PORT:-443}"
MODE="${MODE:-single}"
CLOUDFLARE_ENABLED="${CLOUDFLARE_ENABLED:-false}"
KVS_ADMIN_ALLOWLIST="${KVS_ADMIN_ALLOWLIST:-}"

if [ -n "$KVS_ADMIN_ALLOWLIST" ]; then
    if [ "$MODE" != single ]; then
        echo "ERROR: KVS_ADMIN_ALLOWLIST requires single-site Nginx. Restrict access at the external proxy in multi-site mode." >&2
        exit 1
    fi
    case "$KVS_ADMIN_ALLOWLIST" in
        ,*|*,|*,,*|*[!0-9a-fA-F:.,]*)
            echo "ERROR: KVS_ADMIN_ALLOWLIST must contain comma-separated IP addresses" >&2
            exit 1 ;;
    esac
fi

case "$CLOUDFLARE_ENABLED" in
    true|false) ;;
    *)
        echo "ERROR: CLOUDFLARE_ENABLED must be true or false" >&2
        exit 1
        ;;
esac
if [ "$CLOUDFLARE_ENABLED" = true ] && [ "$MODE" != single ]; then
    echo "ERROR: CLOUDFLARE_ENABLED=true supports single-site mode only; Caddy multi-site is not supported" >&2
    exit 1
fi

case "$PROJECT_HTTPS_PORT" in
    ''|*[!0-9]*)
        echo "ERROR: PROJECT_HTTPS_PORT must be a numeric TCP port" >&2
        exit 1
        ;;
esac
if [ "$PROJECT_HTTPS_PORT" -lt 1 ] || [ "$PROJECT_HTTPS_PORT" -gt 65535 ]; then
    echo "ERROR: PROJECT_HTTPS_PORT must be between 1 and 65535" >&2
    exit 1
fi
HTTPS_PORT_SUFFIX=""
# KVS fetches its own URLs server side, the storage server checks among
# them, at https://DOMAIN:PROJECT_HTTPS_PORT, and inside the Docker network
# that name is an alias of this container. The host maps the public port to
# 443 here, so the TLS servers listen on it as well (add_https_port_listeners
# below); 80 and 8080 already serve plain HTTP in this container and cannot
# take TLS too.
HTTPS_EXTRA_PORT=""
if [ "$PROJECT_HTTPS_PORT" -ne 443 ]; then
    HTTPS_PORT_SUFFIX=":${PROJECT_HTTPS_PORT}"
    case "$PROJECT_HTTPS_PORT" in
        80|8080)
            echo "WARNING: PROJECT_HTTPS_PORT=${PROJECT_HTTPS_PORT} is a plain HTTP port of this container: requests of PHP and cron to https://${DOMAIN}:${PROJECT_HTTPS_PORT} fail inside the Docker network; publish HTTPS on another port" >&2
            ;;
        *)
            HTTPS_EXTRA_PORT=$PROJECT_HTTPS_PORT
            ;;
    esac
fi

DOMAIN_DOT_COUNT=$(printf '%s' "$DOMAIN" | tr -cd '.' | wc -c)
INCLUDE_WWW=false
if [ "$USE_WWW" = "true" ] || [ "$DOMAIN_DOT_COUNT" -eq 1 ]; then
    INCLUDE_WWW=true
fi
PUBLIC_SERVER_NAMES="$DOMAIN"
CERTIFICATE_SAN="DNS:${DOMAIN}"
if [ "$INCLUDE_WWW" = "true" ]; then
    PUBLIC_SERVER_NAMES="${DOMAIN} www.${DOMAIN}"
    CERTIFICATE_SAN="${CERTIFICATE_SAN},DNS:www.${DOMAIN}"
fi

# Keep the HTTP Host allowlist aligned with the certificate and public routes.
PUBLIC_HOST_RULES="    ${DOMAIN} 1;"
if [ "$INCLUDE_WWW" = "true" ]; then
    PUBLIC_HOST_RULES="${PUBLIC_HOST_RULES}
    www.${DOMAIN} 1;"
fi

# The test tls/internal-trust.sh makes before it publishes a self-signed
# certificate as the root PHP and cron trust: an explicit CA:FALSE, without
# which GnuTLS (the wget of the PHP-FPM and cron images) takes a trusted root
# as the issuer of other certificates, and no SSL server CA for OpenSSL.
certificate_signs_no_certificate() {
    certificate_basic_constraints=$(
        openssl x509 -in "${SSL_DIR}/cert.pem" -noout -ext basicConstraints 2>/dev/null
    ) || return 1
    [ "$(printf '%s\n' "$certificate_basic_constraints" | sed '1d' | tr -d ' \t')" = 'CA:FALSE' ] ||
        return 1
    openssl x509 -in "${SSL_DIR}/cert.pem" -noout -purpose 2>/dev/null |
        grep -Fxq 'SSL server CA : No'
}

certificate_pair_is_valid() {
    certificate_pair_signs_others=false
    certificate_not_before=''
    certificate_not_before_epoch=''
    certificate_now_epoch=''
    certificate_san_entries=''
    certificate_actual_dns_names=''
    certificate_expected_dns_names=''
    certificate_pair_subject=''
    certificate_pair_issuer=''

    [ -s "${SSL_DIR}/cert.pem" ] || return 1
    [ -s "${SSL_DIR}/key.pem" ] || return 1
    certificate_san_entries=$(
        openssl x509 -in "${SSL_DIR}/cert.pem" -noout -ext subjectAltName \
            2>/dev/null |
            sed "1d; s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d" |
            tr ',' '\n' |
            sed "s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d"
    ) || return 1
    [ -n "$certificate_san_entries" ] || return 1
    if printf '%s\n' "$certificate_san_entries" | grep -Ev "^DNS:" >/dev/null; then
        return 1
    fi
    certificate_actual_dns_names=$(
        printf '%s\n' "$certificate_san_entries" |
            sed -n "s/^DNS://p" | LC_ALL=C sort
    ) || return 1
    certificate_expected_dns_names=$(
        printf '%s\n' "$DOMAIN"
        if [ "$INCLUDE_WWW" = "true" ]; then
            printf '%s\n' "www.${DOMAIN}"
        fi
    )
    certificate_expected_dns_names=$(
        printf '%s\n' "$certificate_expected_dns_names" | LC_ALL=C sort
    ) || return 1
    [ "$certificate_actual_dns_names" = "$certificate_expected_dns_names" ] || return 1

    certificate_not_before=$(
        LC_ALL=C openssl x509 -in "${SSL_DIR}/cert.pem" -noout -startdate 2>/dev/null
    ) || return 1
    case "$certificate_not_before" in
        notBefore=*) certificate_not_before=${certificate_not_before#notBefore=} ;;
        *) return 1 ;;
    esac
    certificate_not_before_epoch=$(
        LC_ALL=C date -u -d "$certificate_not_before" +%s 2>/dev/null
    ) || return 1
    certificate_now_epoch=$(date -u +%s) || return 1
    [ "$certificate_not_before_epoch" -le "$certificate_now_epoch" ] || return 1

    openssl x509 -in "${SSL_DIR}/cert.pem" -noout -checkend 0 \
        >/dev/null 2>&1 || return 1
    openssl x509 -in "${SSL_DIR}/cert.pem" -noout -checkhost "$DOMAIN" \
        >/dev/null 2>&1 || return 1
    if [ "$INCLUDE_WWW" = "true" ]; then
        openssl x509 -in "${SSL_DIR}/cert.pem" -noout -checkhost "www.${DOMAIN}" \
            >/dev/null 2>&1 || return 1
    fi

    # A self-signed certificate is published as the root PHP and cron trust,
    # which tls/internal-trust.sh refuses when it may sign other
    # certificates: such a pair, as this installer generated before it added
    # CA:FALSE, is replaced like any other this provider cannot use, and
    # kept next to the new one. A CA-issued certificate is not published,
    # and stays.
    if [ "$SSL_PROVIDER" = selfsigned ]; then
        certificate_pair_subject=$(
            openssl x509 -in "${SSL_DIR}/cert.pem" -noout -subject -nameopt RFC2253 2>/dev/null
        ) || return 1
        certificate_pair_issuer=$(
            openssl x509 -in "${SSL_DIR}/cert.pem" -noout -issuer -nameopt RFC2253 2>/dev/null
        ) || return 1
        if [ "${certificate_pair_subject#subject=}" = "${certificate_pair_issuer#issuer=}" ] &&
            ! certificate_signs_no_certificate; then
            certificate_pair_signs_others=true
            return 1
        fi
    fi

    certificate_public_key=$(
        openssl x509 -in "${SSL_DIR}/cert.pem" -pubkey -noout 2>/dev/null
    ) || return 1
    private_public_key=$(
        openssl pkey -in "${SSL_DIR}/key.pem" -pubout -passin pass: 2>/dev/null
    ) || return 1

    [ "$certificate_public_key" = "$private_public_key" ]
}

generate_self_signed_pair() (
    mkdir -p "$SSL_DIR"
    staging_dir=$(mktemp -d "$SSL_DIR/.selfsigned.XXXXXX")
    trap 'rm -rf "$staging_dir"' EXIT
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout "$staging_dir/key.pem" -out "$staging_dir/cert.pem" \
        -subj "/CN=${DOMAIN}" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'extendedKeyUsage=serverAuth' \
        -addext "subjectAltName=${CERTIFICATE_SAN}" 2>/dev/null || exit 1
    chmod 600 "$staging_dir/key.pem" || exit 1
    chmod 644 "$staging_dir/cert.pem" || exit 1
    mv -f "$staging_dir/key.pem" "$SSL_DIR/key.pem" || exit 1
    mv -f "$staging_dir/cert.pem" "$SSL_DIR/cert.pem" || exit 1
    echo "Self-signed certificate generated for ${DOMAIN}"
)

# A certificate issued by a CA whose names or dates do not suit this site (a
# wildcard, one more name, an expired one): its key may exist nowhere else.
certificate_pair_is_issued() {
    [ -s "${SSL_DIR}/key.pem" ] || return 1
    issued_subject=$(
        openssl x509 -in "${SSL_DIR}/cert.pem" -noout -subject -nameopt RFC2253 2>/dev/null
    ) || return 1
    issued_issuer=$(
        openssl x509 -in "${SSL_DIR}/cert.pem" -noout -issuer -nameopt RFC2253 2>/dev/null
    ) || return 1
    [ "${issued_subject#subject=}" != "${issued_issuer#issuer=}" ]
}

# keep_replaced_pair <reason>: a self-signed pair that may sign other
# certificates, or a CA-issued one this site cannot use, can be one an
# operator put there: keep it, the key included, before generating a new one.
keep_replaced_pair() (
    replaced_suffix="replaced-$(date -u +%Y%m%dT%H%M%SZ)"
    umask 077
    cp -p "${SSL_DIR}/key.pem" "${SSL_DIR}/key.pem.${replaced_suffix}" || exit 1
    chmod 600 "${SSL_DIR}/key.pem.${replaced_suffix}" || exit 1
    cp -p "${SSL_DIR}/cert.pem" "${SSL_DIR}/cert.pem.${replaced_suffix}" || exit 1
    echo "$1; keeping it as cert.pem.${replaced_suffix} and key.pem.${replaced_suffix}. To serve a certificate of your own, use one issued by your own CA and mount that CA's public .crt in PHP and cron (docker/SECURITY.md). Generating a new self-signed certificate..."
)

# Generate self-signed cert if not exists (fallback until ACME runs)
# Skip if SSL_PROVIDER=none (behind reverse proxy like Caddy)
if [ "$SSL_PROVIDER" != "none" ]; then
    SSL_DIR="/etc/nginx/ssl/${DOMAIN}"
    if ! certificate_pair_is_valid; then
        if [ "$certificate_pair_signs_others" = true ]; then
            keep_replaced_pair "The self-signed certificate may sign other certificates, which PHP and cron would then trust"
        elif certificate_pair_is_issued; then
            keep_replaced_pair "The certificate is not in its validity period, does not match its key, or does not name exactly ${PUBLIC_SERVER_NAMES}"
        else
            echo "SSL certificate pair is missing, invalid, or mismatched; generating a self-signed certificate..."
        fi
        generate_self_signed_pair
    fi
else
    echo "SSL_PROVIDER=none: Skipping SSL certificate generation (behind reverse proxy)"
fi

publish_internal_trust() {
    if [ -f /usr/local/lib/kvs-tls/internal-trust.sh ]; then
        DOMAIN="$DOMAIN" SSL_PROVIDER="$SSL_PROVIDER" \
            sh /usr/local/lib/kvs-tls/internal-trust.sh publish
    fi
}
publish_internal_trust

# Remove default nginx config (conflicts with our server blocks)
rm -f /etc/nginx/conf.d/default.conf

# Docker-specific settings
export KVS_ROOT="/var/www/kvs"
export PHP_FPM_UPSTREAM="php-fpm:9000"
export RESOLVER_LINE="resolver 127.0.0.11 valid=30s;"

# Determine server names based on USE_WWW
if [ "$USE_WWW" = "true" ]; then
    MAIN_SERVER_NAME="www.${DOMAIN}"
    REDIRECT_HOST="www.${DOMAIN}"
    WWW_REDIRECT_BLOCK="server {
    listen 443 ssl;
    http2 on;
    server_name ${DOMAIN};
    if (\$kvs_known_host = 0) { return 444; }
    if (\$http_host = \"\") { return 444; }
    ssl_certificate /etc/nginx/ssl/${DOMAIN}/cert.pem;
    ssl_certificate_key /etc/nginx/ssl/${DOMAIN}/key.pem;
    return 301 https://www.${DOMAIN}${HTTPS_PORT_SUFFIX}\$request_uri;
}"
elif [ "$INCLUDE_WWW" = "true" ]; then
    MAIN_SERVER_NAME="${DOMAIN}"
    REDIRECT_HOST="${DOMAIN}"
    WWW_REDIRECT_BLOCK="server {
    listen 443 ssl;
    http2 on;
    server_name www.${DOMAIN};
    if (\$kvs_known_host = 0) { return 444; }
    if (\$http_host = \"\") { return 444; }
    ssl_certificate /etc/nginx/ssl/${DOMAIN}/cert.pem;
    ssl_certificate_key /etc/nginx/ssl/${DOMAIN}/key.pem;
    return 301 https://${DOMAIN}${HTTPS_PORT_SUFFIX}\$request_uri;
}"
else
    MAIN_SERVER_NAME="${DOMAIN}"
    REDIRECT_HOST="${DOMAIN}"
    WWW_REDIRECT_BLOCK=""
fi

export DOMAIN MAIN_SERVER_NAME PUBLIC_SERVER_NAMES PUBLIC_HOST_RULES REDIRECT_HOST \
    PROJECT_HTTPS_PORT HTTPS_PORT_SUFFIX WWW_REDIRECT_BLOCK

monitor_certificate_changes() (
    certificate_monitor_cert_file="/etc/nginx/ssl/${DOMAIN}/cert.pem"
    certificate_monitor_key_file="/etc/nginx/ssl/${DOMAIN}/key.pem"
    certificate_monitor_interval="${CERTIFICATE_RELOAD_INTERVAL:-300}"

    case "$certificate_monitor_interval" in
        ''|*[!0-9]*) certificate_monitor_interval=300 ;;
    esac
    if [ "$certificate_monitor_interval" -lt 1 ]; then
        certificate_monitor_interval=300
    fi
    certificate_monitor_previous_hash=$(
        sha256sum "$certificate_monitor_cert_file" "$certificate_monitor_key_file" \
            2>/dev/null || true
    )
    while sleep "$certificate_monitor_interval"; do
        # Renew our self-signed leaf before expiry, including on an installation
        # that runs for more than a year without a container restart. A retained
        # public/private-CA certificate remains the operator/ACME's responsibility.
        if [ "$SSL_PROVIDER" = selfsigned ] &&
            ! openssl x509 -in "$certificate_monitor_cert_file" -noout -checkend 604800 >/dev/null 2>&1; then
            certificate_subject=$(openssl x509 -in "$certificate_monitor_cert_file" -noout -subject -nameopt RFC2253) || continue
            certificate_issuer=$(openssl x509 -in "$certificate_monitor_cert_file" -noout -issuer -nameopt RFC2253) || continue
            if [ "${certificate_subject#subject=}" = "${certificate_issuer#issuer=}" ] &&
                openssl verify -no_check_time -CAfile "$certificate_monitor_cert_file" \
                    -no-CApath -check_ss_sig "$certificate_monitor_cert_file" >/dev/null 2>&1; then
                generate_self_signed_pair || continue
            fi
        fi
        certificate_monitor_current_hash=$(
            sha256sum "$certificate_monitor_cert_file" "$certificate_monitor_key_file" \
                2>/dev/null || true
        )
        [ -n "$certificate_monitor_current_hash" ] || continue
        [ "$certificate_monitor_current_hash" != "$certificate_monitor_previous_hash" ] || continue
        if certificate_pair_is_valid && nginx -t >/dev/null 2>&1 &&
            publish_internal_trust && nginx -s reload; then
            certificate_monitor_previous_hash="$certificate_monitor_current_hash"
            echo "Reloaded Nginx after a certificate change"
        fi
    done
)

# add_https_port_listeners <config>: after each "listen 443 ssl;" and
# "listen 443 ssl default_server;" line of the rendered site, the same line
# for HTTPS_EXTRA_PORT. The template comes from the checkout, bind-mounted,
# while this script is part of the image, and either can be the older one
# after an update: the template therefore names no new variable, and an
# older template gets the listeners too.
add_https_port_listeners() (
    listeners_temp=$(mktemp "$(dirname "$1")/.kvs.conf.XXXXXX") || exit 1
    trap 'rm -f "$listeners_temp"' EXIT
    awk -v port="$HTTPS_EXTRA_PORT" '
        { print }
        /^[ \t]*listen[ \t]+443[ \t]+ssl([ \t]+default_server)?[ \t]*;[ \t]*$/ {
            sub(/443/, port)
            print
        }
    ' "$1" > "$listeners_temp" || exit 1
    chmod 0644 "$listeners_temp" || exit 1
    mv -f "$listeners_temp" "$1"
)

# Generate site config from template (before official entrypoint runs)
if [ -f /etc/nginx/templates/kvs.conf.tpl ]; then
    # shellcheck disable=SC2016
    envsubst '${DOMAIN} ${MAIN_SERVER_NAME} ${PUBLIC_SERVER_NAMES} ${PUBLIC_HOST_RULES} ${REDIRECT_HOST} ${PROJECT_HTTPS_PORT} ${HTTPS_PORT_SUFFIX} ${WWW_REDIRECT_BLOCK} ${KVS_ROOT} ${PHP_FPM_UPSTREAM} ${RESOLVER_LINE}' \
        < /etc/nginx/templates/kvs.conf.tpl \
        > /etc/nginx/conf.d/kvs.conf
    if [ -n "$HTTPS_EXTRA_PORT" ]; then
        add_https_port_listeners /etc/nginx/conf.d/kvs.conf
    fi
    echo "Generated kvs.conf for domain: ${DOMAIN} (USE_WWW=${USE_WWW})"
fi

# geo uses the connection address after trusted Real IP processing. Never
# authorize by a request header. Nginx validates each address at startup.
admin_map=/run/kvs-nginx/admin-access.conf
admin_rule=/run/kvs-nginx/admin/allowlist.conf
if [ -n "$KVS_ADMIN_ALLOWLIST" ]; then
    if ! grep -Fq 'include /run/kvs-nginx/admin/*.conf;' /etc/nginx/conf.d/kvs.conf; then
        echo "ERROR: update the site template before enabling KVS_ADMIN_ALLOWLIST" >&2
        exit 1
    fi
    mkdir -p /run/kvs-nginx/admin
    {
        # shellcheck disable=SC2016 # Nginx variable
        echo 'geo $kvs_admin_allowed {'
        echo '    default 0;'
        printf '%s\n' "$KVS_ADMIN_ALLOWLIST" | tr ',' '\n' | while IFS= read -r address; do
            printf '    %s 1;\n' "$address"
        done
        cat <<'NGINX'
}
map "$kvs_admin_allowed:$uri" $kvs_admin_denied {
    volatile;
    default 0;
    ~^0:/admin/(?:billings|feeds|api)/ 0;
    ~*^0:/admin(?:/|$) 1;
}
NGINX
    } > "$admin_map"
    # shellcheck disable=SC2016 # Nginx variable
    echo 'if ($kvs_admin_denied) { return 403; }' > "$admin_rule"
else
    rm -f "$admin_map" "$admin_rule"
fi

# Keep generated Real IP settings out of the host's persistent conf.d: a
# rollback must not inherit settings produced by the newer image.
cloudflare_config=/run/kvs-nginx/cloudflare-realip.conf
if [ "$CLOUDFLARE_ENABLED" = true ]; then
    if [ ! -s /etc/nginx/globals/cloudflare-ip-list.conf ]; then
        echo "ERROR: CLOUDFLARE_ENABLED=true requires a non-empty Cloudflare IP list" >&2
        exit 1
    fi
    mkdir -p /run/kvs-nginx
    cloudflare_temp=$(mktemp /run/kvs-nginx/.cloudflare-realip.XXXXXX)
    trap 'rm -f "$cloudflare_temp"' EXIT
    cat > "$cloudflare_temp" <<'EOF'
# Managed by kvs-install. Configure CLOUDFLARE_ENABLED in docker/.env.
include /etc/nginx/globals/cloudflare-ip-list.conf;
real_ip_header CF-Connecting-IP;
EOF
    chmod 0644 "$cloudflare_temp"
    mv -f "$cloudflare_temp" "$cloudflare_config"
    trap - EXIT

    # The official entrypoint validates this through its late hook, after
    # rendering any additional operator-provided *.template files.
else
    # A restart of the same container retains its writable layer.
    rm -f "$cloudflare_config"
fi

if [ "$SSL_PROVIDER" != "none" ]; then
    monitor_certificate_changes &
fi

# Rotate the site logs so that they cannot fill the disk (rotate-site-logs.sh).
/usr/local/bin/rotate-site-logs &

# Execute the original nginx entrypoint
exec /docker-entrypoint.sh "$@"
