#!/bin/bash
# Exercise the container commands against an isolated certificate directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export DOMAIN=fixture.test NGINX_CONTAINER=fixture
live=$work/ssl/$DOMAIN
mkdir -p "$live" "$work/bin" "$work/cache"
export PATH="$work/bin:$PATH" live
include_www_for_domain() { return 0; }
# shellcheck disable=SC2329  # Called by the functions under test.
docker() (
    if [ "$1" = compose ]; then
        [ "${*:1:7}" = 'compose run --rm --no-deps -T --entrypoint sh' ] || exit 1
        shift 7
    else
        [ "$1" = exec ]; shift
    fi
    while [ "$1" = -e ]; do export "${2?}"; shift 2; done
    if [ "$1" = nginx ]; then
        [ "$2" = -c ]; shift 2
    else
        [ "$1 $2 $3" = 'fixture sh -c' ]; shift 3
    fi
    local script=$1
    shift
    sh -c "${script//\/etc\/nginx\/ssl/$work\/ssl}" "$@"
)
eval "$(sed -n '/^nginx_certificate_check_script() {/,/^}/p; /^nginx_certificate_matches_provider() {/,/^}/p; /^nginx_certificate_can_be_checked() {/,/^}/p; /^prepare_self_signed_certificate() {/,/^}/p' "$root/docker/reconfigure.sh")"
openssl req -x509 -nodes -days 2 -newkey rsa:2048 -subj "/CN=$DOMAIN" \
    -addext "subjectAltName=DNS:$DOMAIN,DNS:www.$DOMAIN" -addext 'basicConstraints=critical,CA:TRUE' \
    -keyout "$work/cache/key.pem" -out "$work/cache/cert.pem" >/dev/null 2>&1
ln "$work/cache/key.pem" "$live/key.pem"
ln -s "$work/cache/cert.pem" "$live/cert.pem"
! nginx_certificate_matches_provider selfsigned || { echo 'FAIL: accepted signing certificate'; exit 1; }
# A replaceable certificate can be read, whatever it holds. Only a file that
# cannot be read, or a missing openssl, leaves the question open.
nginx_certificate_can_be_checked || { echo 'FAIL: readable certificate'; exit 1; }
mkdir "$work/kept"
mv "$live/"*.pem "$work/kept/"
nginx_certificate_can_be_checked || { echo 'FAIL: missing certificate'; exit 1; }
echo damaged > "$live/cert.pem"
nginx_certificate_can_be_checked || { echo 'FAIL: damaged certificate'; exit 1; }
rm "$live/cert.pem"
mkdir "$live/cert.pem" # Reading it fails for root too.
! nginx_certificate_can_be_checked 2>/dev/null || { echo 'FAIL: unreadable certificate'; exit 1; }
rmdir "$live/cert.pem"
printf '#!/bin/sh\nexit 127\n' > "$work/bin/openssl"
chmod +x "$work/bin/openssl"
! nginx_certificate_can_be_checked || { echo 'FAIL: openssl does not run'; exit 1; }
rm "$work/bin/openssl"
mv "$work/kept/"*.pem "$live/"
cat > "$work/bin/mv" <<'STUB'
#!/bin/sh
if [ "${FAIL_RENAME:-}" = yes ] && [ "$3" = "$live/cert.pem" ]; then exit 1; fi
exec /bin/mv "$@"
STUB
cat > "$work/bin/openssl" <<'STUB'
#!/bin/sh
if [ "$1" = req ]; then
    case "${GENERATION:-}" in
        fail) exit 1 ;;
        mismatch) /usr/bin/openssl "$@" || exit; shift; while [ "$1" != -keyout ]; do shift; done
            /usr/bin/openssl genrsa -out "$2" 2048; exit ;;
    esac
fi
exec /usr/bin/openssl "$@"
STUB
chmod +x "$work/bin/"*
for fault in fail mismatch rename; do
    if GENERATION=$fault FAIL_RENAME=$([ "$fault" != rename ] || echo yes) prepare_self_signed_certificate; then
        echo "FAIL: accepted $fault"; exit 1
    fi
    for file in key.pem cert.pem; do cmp "$work/cache/$file" "$live/$file"; done
done
for _ in 1 2; do
    cp --remove-destination "$work/cache/cert.pem" "$live/cert.pem"
    cp --remove-destination "$work/cache/key.pem" "$live/key.pem"
    before=$(mktemp -d "$work/before.XXXXXX")
    cp "$live/"*.pem "$before/"
    prepare_self_signed_certificate > "$work/output"
    backup=$(sed -n 's/^Previous TLS files saved in //p' "$work/output")
    [ "$(stat -c %a "$backup")" = 700 ]
    [ "$(stat -c %a "$backup/key.pem")" = 600 ]
    for file in key.pem cert.pem; do cmp "$before/$file" "$backup/$file"; done
    nginx_certificate_matches_provider selfsigned
done
dirs=("$live"/replaced.*)
[ "${#dirs[@]}" = 3 ] # One failed publication and two successful ones.
prepare_self_signed_certificate > "$work/output"
[ ! -s "$work/output" ] # The correct leaf stays in place.
chmod g+w "$live"
if prepare_self_signed_certificate; then echo 'FAIL: writable certificate directory'; exit 1; fi
chmod g-w "$live"
mv "$live" "$work/elsewhere"
ln -s "$work/elsewhere" "$live"
if prepare_self_signed_certificate 2> "$work/error"; then echo 'FAIL: followed linked parent'; exit 1; fi
grep -Fq "linked TLS directory: $live" "$work/error"
rm "$live"
mkdir "$live"
ln -s missing "$live/key.pem"
ln -s gone "$live/cert.pem"
prepare_self_signed_certificate > "$work/output" 2> "$work/error"
grep -Fq "dangling TLS link: $live/cert.pem" "$work/error"
backup=$(sed -n 's/^Previous TLS files saved in //p' "$work/output")
[ "$(readlink "$backup/cert.pem")" = gone ]
[ "$(readlink "$backup/key.pem")" = missing ]
nginx_certificate_matches_provider selfsigned

# acme.sh --install-cert writes the new pair over the served one, key first.
# Cut short (a full disk) or refused by the check that follows, it must leave
# the pair Nginx had: a restart replaces a mismatched one by a self-signed one.
export ACME_CONTAINER=acme SSL_PROVIDER=letsencrypt EMAIL=admin@example.com
export CYAN='' RED='' NC=''
eval "$(sed -n '/^certificate_pair() {/,/^}/p; /^restore_certificate_pair() {/,/^}/p; /^issue_and_install_public_certificate() {/,/^}/p' "$root/docker/reconfigure.sh")"
get_configured_acme_api() { echo https://acme-v02.api.letsencrypt.org/directory; }
acme_api_matches_provider() { return 0; }
nginx_certificate_can_be_checked() { return 0; }
nginx_certificate_matches_provider() { [ "$INSTALL" = complete ] && [ -e "$work/installed" ]; }
docker() (
    [ "$1" = exec ]
    shift
    case "$1 $2 ${3-}" in
        'acme acme.sh --issue') ;;
        'acme acme.sh --install-cert')
            echo new-key > "$live/key.pem"
            [ "$INSTALL" != interrupted ] || exit 1
            echo new-certificate > "$live/cert.pem"
            : > "$work/installed" ;;
        'acme sh -c')
            script=${4//\/etc\/nginx\/ssl/$work\/ssl}
            shift 4
            sh -c "$script" "$1" "$2" "$live" "$work/saved" ;;
        'fixture nginx '*|'fixture sh '*) ;;
        *) echo "unexpected: $*" >&2; exit 1 ;;
    esac
)
for INSTALL in interrupted refused complete; do
    rm -f "$live/"*.pem "$work/installed"
    cp "$work/cache/"*.pem "$live/"
    if issue_and_install_public_certificate > "$work/output" 2>&1; then status=0; else status=1; fi
    if [ "$INSTALL" = complete ]; then
        [ "$status" = 0 ] || { echo 'FAIL: valid installation'; cat "$work/output"; exit 1; }
        [ "$(<"$live/key.pem")" = new-key ] || { echo 'FAIL: new certificate undone'; exit 1; }
    else
        [ "$status" = 1 ] || { echo "FAIL: accepted an $INSTALL installation"; exit 1; }
        for file in key.pem cert.pem; do
            cmp "$work/cache/$file" "$live/$file" ||
                { echo "FAIL: $file not put back after an $INSTALL installation"; exit 1; }
        done
    fi
    [ ! -e "$work/saved" ] || { echo "FAIL: copy left after an $INSTALL installation"; exit 1; }
done
# Without an earlier pair, no half of the new one stays.
rm -f "$live/"*.pem "$work/installed"
INSTALL=interrupted
! issue_and_install_public_certificate > "$work/output" 2>&1 || { echo 'FAIL: accepted a first installation cut short'; exit 1; }
[ -z "$(ls "$live"/*.pem 2>/dev/null)" ] || { echo 'FAIL: half a first installation stayed'; exit 1; }
echo 'PASS: staged certificates, preserved backups, rename and installation rollback'
