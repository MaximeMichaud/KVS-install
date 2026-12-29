#!/bin/bash
# Real-Nginx proof that a site follows PHP-FPM to another address. Docker
# may give the php-fpm container another one when it is recreated alone,
# which "docker compose up -d" does after a change of a PHP setting in .env:
# the lowest free address of the network, not the one it had. Nginx is not
# recreated with it, and a server name written in fastcgi_pass is resolved
# only once, when Nginx starts: every page answered 502 until Nginx was
# restarted, with its health check still green.
#
# One container per layout, with no network: Docker's DNS server and the two
# PHP-FPM addresses are stand-ins on its loopback. The configuration comes
# from the real docker/nginx/docker-entrypoint.sh. NGINX_TEST_IMAGE names
# another image than the one docker/images.lock pins.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
readonly ROOT_DIR
readonly DOMAIN=example.com

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

command -v docker >/dev/null 2>&1 || fail "docker is required"
IMAGE=${NGINX_TEST_IMAGE:-$("$ROOT_DIR/docker/bin/resolve-bases.sh" --get nginx)}
readonly IMAGE
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull --quiet "$IMAGE" >/dev/null ||
    fail "cannot pull $IMAGE"

TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/kvsctltest-nginx-php-address.XXXXXX")
readonly TEST_DIR
readonly CONTAINER="kvsctltest-nginx-php-address-$$-$RANDOM"
cleanup() {
    local status=$?
    if [ "$status" -ne 0 ]; then docker logs "$CONTAINER" >&2 2>&1 || true; fi
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

openssl dhparam -dsaparam -out "$TEST_DIR/dhparam.pem" 2048 >/dev/null 2>&1 ||
    fail "openssl could not write DH parameters"
mkdir -p "$TEST_DIR/includes" "$TEST_DIR/webroot"
: > "$TEST_DIR/includes/kvs-rewrites.conf"
printf '<?php\n' > "$TEST_DIR/webroot/index.php"
# One worker instead of one per CPU keeps the container small.
sed 's/^worker_processes .*/worker_processes 1;/' "$ROOT_DIR/docker/nginx/nginx.conf" > "$TEST_DIR/nginx.conf"
install -m 0755 "$ROOT_DIR/docker/nginx/docker-entrypoint.sh" "$TEST_DIR/custom-entrypoint.sh"

# Answers every A question with the address in /tmp/php-address, as Docker's
# DNS server does for php-fpm, and any other question with no record.
cat > "$TEST_DIR/dns.pl" <<'PERL'
use strict; use IO::Socket::INET;
my $s = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.11', LocalPort => 53) or die "dns: $!";
while (my $peer = $s->recv(my $q, 512)) {
    my $end = 12;
    $end += 1 + ord substr($q, $end, 1) while ord substr($q, $end, 1);
    my $question = substr($q, 12, $end + 5 - 12);
    my $type = unpack 'n', substr($q, $end + 1, 2);
    open my $f, '<', '/tmp/php-address' or die; chomp(my $address = <$f>); close $f;
    my $answer = $type == 1 ? pack('nnnNn', 0xc00c, 1, 1, 600, 4) . inet_aton($address) : '';
    $s->send(substr($q, 0, 2) . pack('nnnnn', 0x8180, 1, $answer ? 1 : 0, 0, 0) . $question . $answer, 0, $peer);
}
PERL
# A FastCGI responder on <address>:9000 that answers with its address.
cat > "$TEST_DIR/fpm.pl" <<'PERL'
use strict; use IO::Socket::INET;
my $address = shift;
my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => $address, LocalPort => 9000, ReuseAddr => 1) or die "fpm: $!";
while (my $c = $s->accept) {
    while (read($c, my $header, 8) == 8) {
        my (undef, $type, undef, $length, $padding) = unpack 'CCnnC', $header;
        read $c, my $body, $length + $padding if $length + $padding;
        last if $type == 5 && !$length;
    }
    my $out = "Content-Type: text/plain\r\n\r\n$address";
    print $c pack('CCnnCC', 1, 6, 1, length $out, 0, 0), $out, pack('CCnnCC', 1, 3, 1, 8, 0, 0), "\0" x 8;
    close $c;
}
PERL
chmod -R a+rX "$TEST_DIR"

# page <scheme> <port>: the body and the status of index.php.
page() {
    docker exec "$CONTAINER" curl -ks --max-time 5 --resolve "$DOMAIN:$2:127.0.0.1" \
        -w ' %{http_code}' "$1://$DOMAIN/index.php" | tr '\r\n' '  ' || true
}

wait_for_page() {
    local attempt answer=''
    for ((attempt = 0; attempt < $4; attempt++)); do
        answer=$(page "$1" "$2")
        [ "$answer" != "$3" ] || return 0
        sleep 1
    done
    echo "last answer: $answer" >&2
    return 1
}

check_layout() {
    local layout="$1" scheme="$2" port="$3" template="$4" provider="$5"

    docker run -d --name "$CONTAINER" --pull never --network none --memory 512m \
        --add-host php-fpm:127.0.0.2 --entrypoint /custom-entrypoint.sh \
        -e "DOMAIN=$DOMAIN" -e "SSL_PROVIDER=$provider" \
        -v "$TEST_DIR/custom-entrypoint.sh:/custom-entrypoint.sh:ro" \
        -v "$ROOT_DIR/docker/nginx/rotate-site-logs.sh:/usr/local/bin/rotate-site-logs:ro" \
        -v "$TEST_DIR:/fixture:ro" -v "$TEST_DIR/webroot:/var/www/kvs:ro" \
        -v "$TEST_DIR/nginx.conf:/etc/nginx/nginx.conf:ro" \
        -v "$ROOT_DIR/conf/nginx/globals:/etc/nginx/globals:ro" \
        -v "$TEST_DIR/includes:/etc/nginx/includes:ro" \
        -v "$TEST_DIR/dhparam.pem:/etc/nginx/dhparam.pem:ro" \
        -v "$ROOT_DIR/$template:/etc/nginx/templates/kvs.conf.tpl:ro" \
        "$IMAGE" nginx -g 'daemon off;' >/dev/null ||
        fail "$layout: the nginx container did not start"
    docker exec "$CONTAINER" sh -c 'echo 127.0.0.2 > /tmp/php-address'
    docker exec -d "$CONTAINER" perl /fixture/dns.pl
    docker exec -d "$CONTAINER" perl /fixture/fpm.pl 127.0.0.2
    wait_for_page "$scheme" "$port" '127.0.0.2 200' 30 ||
        fail "$layout: PHP does not answer at its first address"

    # PHP-FPM comes back at another address; nothing listens at the old one.
    docker exec "$CONTAINER" sh -c '
        for process in /proc/[0-9]*; do
            if tr "\0" " " < "$process/cmdline" 2>/dev/null | grep -q "^perl /fixture/fpm.pl"; then
                kill "${process#/proc/}"
            fi
        done
        echo 127.0.0.3 > /tmp/php-address'
    docker exec -d "$CONTAINER" perl /fixture/fpm.pl 127.0.0.3
    wait_for_page "$scheme" "$port" '127.0.0.3 200' 45 ||
        fail "$layout: Nginx did not follow PHP-FPM to its new address"
    docker rm -f "$CONTAINER" >/dev/null
    echo "PASS: $layout: Nginx follows PHP-FPM to another address"
}

check_layout single https 443 conf/nginx/templates/kvs.conf.tpl selfsigned
check_layout multi-site http 80 docker/multi-site/nginx/kvs-caddy.conf.template none
