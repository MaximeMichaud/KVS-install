#!/bin/bash
# shellcheck disable=SC2034  # Variables are consumed by extracted production functions.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d /tmp/kvs-setup-acme.XXXXXX)

cleanup() {
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

extract_function() {
    local name="$1"

    awk -v signature="${name}() {" '
        $0 == signature { capture = 1 }
        capture { print }
        capture && /^}$/ { exit }
    ' "$ROOT_DIR/docker/setup.sh"
}

functions_file="$TEST_DIR/functions.sh"
{
    extract_function include_www_for_domain
    extract_function get_configured_acme_api
    extract_function acme_api_matches_provider
    extract_function setup_certificate_pair
    extract_function setup_restore_certificate_pair
    extract_function configure_direct_acme_certificate
} > "$functions_file"
# shellcheck source=/dev/null
source "$functions_file"

RED=''
GREEN=''
NC=''
RESUME_IMPORT=false

# Selecting a provider must preserve other settings and survive a fresh
# environment load, including an initially absent provider assignment.
selection_work="$TEST_DIR/provider-selection"
mkdir -p "$selection_work"
{
    extract_function remove_env_value
    extract_function set_env_value
} > "$selection_work/writer.sh"
awk '
    /^# SSL provider selection FIRST/ { capture = 1 }
    /^# Email is optional for self-signed/ { exit }
    capture { print }
' "$ROOT_DIR/docker/setup.sh" > "$selection_work/selection.sh"
cat > "$selection_work/driver.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
RED='' GREEN='' YELLOW='' CYAN='' NC=''
# shellcheck source=/dev/null
source "$1/writer.sh"
# shellcheck source=/dev/null
source .env
# shellcheck source=/dev/null
source "$1/selection.sh"
printf '%s' "$SSL_PROVIDER" > selected-provider
EOF
cat > "$selection_work/read-saved.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
# shellcheck source=/dev/null
source .env
printf '%s\0%s\0%s\0%s\0' "${SSL_PROVIDER:-}" "$KEEP" "${EXTRA:-}" "${SHADOW_SSL_PROVIDER:-}"
EOF
for selection in 1:letsencrypt 2:zerossl 3:selfsigned; do
    ssl_choice=${selection%%:*}
    provider=${selection#*:}
    for form in plain quoted exported shared-first shared-last absent multiline lookalike-key interpolated duplicate; do
        (
            mkdir -p "$selection_work/$provider-$form"
            cd "$selection_work/$provider-$form"
            printf 'KEEP=stable\n' > .env
            case "$form" in
                shared-first|shared-last) ;;
                *) printf 'EXTRA=neighbor\n' >> .env ;;
            esac
            case "$form" in
                plain|multiline|lookalike-key) printf 'SSL_PROVIDER=selfsigned\n' >> .env ;;
                quoted) printf 'SSL_PROVIDER="selfsigned"\n' >> .env ;;
                exported) printf 'export SSL_PROVIDER=selfsigned\n' >> .env ;;
                shared-first) printf 'export SSL_PROVIDER="selfsigned" EXTRA="neighbor"\n' >> .env ;;
                shared-last) printf 'export EXTRA="neighbor" SSL_PROVIDER="selfsigned"\n' >> .env ;;
                interpolated)
                    # shellcheck disable=SC2016
                    printf 'PROVIDER_SEED=selfsigned\nSSL_PROVIDER="${PROVIDER_SEED}"\n' >> .env
                    ;;
                duplicate) printf 'SSL_PROVIDER=zerossl\nexport SSL_PROVIDER=selfsigned\n' >> .env ;;
            esac
            expected_keep=stable
            expected_shadow=''
            if [ "$form" = multiline ]; then
                expected_keep=$'first\nSSL_PROVIDER=selfsigned\nlast'
                printf 'KEEP="%s"\n' "$expected_keep" >> .env
            elif [ "$form" = lookalike-key ]; then
                expected_shadow=selfsigned
                printf 'SHADOW_SSL_PROVIDER=selfsigned\n' >> .env
            fi
            chmod 0600 .env
            SSL_CHOICE=$ssl_choice bash "$selection_work/driver.sh" "$selection_work" > selection.log 2>&1
            [ "$(cat selected-provider)" = "$provider" ] || fail "$form did not select $provider"
            env -u SSL_PROVIDER -u KEEP -u EXTRA -u SHADOW_SSL_PROVIDER -u BASH_ENV \
                bash "$selection_work/read-saved.sh" > saved-values
            mapfile -d '' -t saved < saved-values
            [ "${saved[0]}" = "$provider" ] || fail "$form did not persist $provider"
            [ "${saved[1]}" = "$expected_keep" ] || fail "$provider/$form changed the unrelated multiline value"
            [ "${saved[2]}" = neighbor ] || fail "$provider/$form lost a shared export"
            [ "${saved[3]}" = "$expected_shadow" ] || fail "$provider/$form changed a different key"
            [ "$(stat -c %a .env)" = 600 ] || fail "$provider/$form changed environment permissions"
        ) || fail "provider selection failed for $provider/$form"
    done
done

sleep() {
    return 0
}

run_step() {
    shift
    "$@"
}

docker() {
    printf '%s\n' "$*" >> "${MOCK_CALLS:?}"
    if [ "${1:-}" = compose ] && [ "${2:-}" = exec ] &&
        [ "${4:-}" = acme ] && [ "${5:-}" = acme.sh ]; then
        case "${6:-}" in
            --issue)
                # What acme.sh 3.1.8 and later do.
                if [[ " $* " == *' --keylength ec-256 '* && " $* " != *' --force '* ]]; then
                    printf '%s\n' '--keylength ec-256 is no longer recommended'
                    return 1
                fi
                printf '%s\n' "${MOCK_ISSUE_OUTPUT:-Cert success}"
                return "${MOCK_ISSUE_STATUS:-0}"
                ;;
            --install-cert)
                return "${MOCK_INSTALL_STATUS:-0}"
                ;;
        esac
    fi
    # The pair Nginx serves, saved before --install-cert and put back
    # when the new certificate is rejected.
    if [ "${1:-}" = compose ] && [ "${2:-}" = exec ] &&
        [ "${4:-}" = acme ] && [ "${5:-}" = sh ] && [ "${8:-}" = sh ] &&
        [ "${10:-}" = "/etc/nginx/ssl/${DOMAIN}" ]; then
        printf 'certificate-pair %s\n' "$9" >> "$MOCK_CALLS"
        return 0
    fi
    if [ "${1:-}" = compose ] && [ "${2:-}" = exec ] &&
        [ "${4:-}" = acme ] && [ "${5:-}" = sh ]; then
        count=0
        if [ -f "${MOCK_ACME_API_STATE:?}" ]; then
            count=$(cat "$MOCK_ACME_API_STATE")
        fi
        count=$((count + 1))
        printf '%s\n' "$count" > "$MOCK_ACME_API_STATE"
        if [ "$count" -eq 1 ]; then
            printf '%s\n' "${MOCK_INITIAL_ACME_API:-__KVS_ABSENT__}"
        elif [ "$SSL_PROVIDER" = letsencrypt ]; then
            printf '%s\n' 'https://acme-v02.api.letsencrypt.org/directory'
        else
            printf '%s\n' 'https://acme.zerossl.com/v2/DV90'
        fi
        return 0
    fi
    if [ "${1:-}" = compose ] && [ "${2:-}" = exec ] &&
        [ "${4:-}" = nginx ] && [ "${5:-}" = nginx ]; then
        return "${MOCK_RELOAD_STATUS:-0}"
    fi
    return "${MOCK_START_STATUS:-0}"
}

nginx_has_public_certificate() {
    local expected_provider="${1:-public}"
    local count=${MOCK_CERT_CALL_COUNT:-0}
    local result=${MOCK_CERT_VALID:-true}
    local -a results

    count=$((count + 1))
    MOCK_CERT_CALL_COUNT=$count
    printf 'validate-certificate %s\n' "$expected_provider" >> "${MOCK_CALLS:?}"
    if [ -n "${MOCK_CERT_RESULTS:-}" ]; then
        IFS=',' read -r -a results <<< "$MOCK_CERT_RESULTS"
        if [ "$count" -le "${#results[@]}" ]; then
            result=${results[$((count - 1))]}
        else
            result=${results[$((${#results[@]} - 1))]}
        fi
    fi
    case "$result" in
        true) return 0 ;;
        # The probe could not run: Nginx keeps restarting, for example.
        error) return 1 ;;
        # What the real one answers once it has examined the certificate.
        *) return 42 ;;
    esac
}

run_case() {
    local name="$1"
    local domain="$2"
    local provider="$3"

    MOCK_CALLS="$TEST_DIR/${name}.calls"
    MOCK_ACME_API_STATE="$TEST_DIR/${name}.api-state"
    : > "$MOCK_CALLS"
    rm -f "$MOCK_ACME_API_STATE"
    export MOCK_CALLS MOCK_ACME_API_STATE
    DOMAIN="$domain"
    SSL_PROVIDER="$provider"
    EMAIL=admin@example.com
    USE_WWW=false
    MOCK_CERT_CALL_COUNT=0
    configure_direct_acme_certificate > "$TEST_DIR/${name}.output" 2>&1
}

unset MOCK_ISSUE_STATUS MOCK_INSTALL_STATUS MOCK_CERT_VALID MOCK_RELOAD_STATUS
run_case apex example.com letsencrypt
grep -Fq 'compose exec -T acme acme.sh --issue -d example.com' "$TEST_DIR/apex.calls" ||
    fail "the apex certificate was not issued"
grep -Fq -- '-d www.example.com --server letsencrypt' "$TEST_DIR/apex.calls" ||
    fail "the apex certificate omitted its required www SAN"
grep -Fq 'compose exec -T acme acme.sh --install-cert -d example.com' \
    "$TEST_DIR/apex.calls" || fail "the issued apex certificate was not installed"
grep -Fq 'compose exec -T nginx nginx -s reload' "$TEST_DIR/apex.calls" ||
    fail "Nginx was not reloaded after certificate validation"
awk '/^compose exec -T nginx nginx -s reload$/ { loaded = 1 }
    /^compose exec -T nginx sh .*internal-trust.sh publish$/ && loaded { refreshed = 1 }
    END { exit !refreshed }' "$TEST_DIR/apex.calls" || fail "fallback publication survived ACME installation"
if ! grep -Fxq 'certificate-pair save' "$TEST_DIR/apex.calls" ||
    ! grep -Fxq 'certificate-pair discard' "$TEST_DIR/apex.calls"; then
    fail "the pair Nginx served was not saved before the install, or its copy was kept"
fi
if grep -Fxq 'certificate-pair restore' "$TEST_DIR/apex.calls"; then
    fail "an accepted certificate was undone"
fi

RESUME_IMPORT=true run_case resume example.com letsencrypt
grep -Fxq 'compose up -d --no-deps --no-recreate --no-build --pull missing acme' "$TEST_DIR/resume.calls" ||
    fail "import recovery could recreate dependencies while starting ACME"
if grep -Eq 'force-recreate| up .* mariadb' "$TEST_DIR/resume.calls"; then
    fail "import recovery must preserve the existing database during certificate setup"
fi

run_case subdomain 7.0.2.example.org zerossl
grep -Fq -- '--accountemail admin@example.com --server zerossl' \
    "$TEST_DIR/subdomain.calls" || fail "ZeroSSL did not receive the account email"
if grep -Fq 'www.7.0.2.example.org' "$TEST_DIR/subdomain.calls"; then
    fail "the requested subdomain unexpectedly received a nested www SAN"
fi

MOCK_INITIAL_ACME_API='https://acme-v02.api.letsencrypt.org/directory'
export MOCK_INITIAL_ACME_API
run_case provider-switch 7.0.2.example.org zerossl
grep -Fq -- '--server zerossl --force' "$TEST_DIR/provider-switch.calls" ||
    fail "a Let's Encrypt to ZeroSSL transition was not forced"
unset MOCK_INITIAL_ACME_API

# acme.sh may persist the new Le_API before a forced provider transition
# fails. The still-installed certificate issuer must therefore force every
# retry independently of that mutable marker.
MOCK_INITIAL_ACME_API='https://acme.zerossl.com/v2/DV90'
MOCK_CERT_RESULTS='false,true'
export MOCK_INITIAL_ACME_API MOCK_CERT_RESULTS
run_case provider-retry 7.0.2.example.org zerossl
grep -Fq -- '--server zerossl --force' "$TEST_DIR/provider-retry.calls" ||
    fail "a stale certificate issuer did not force the provider retry"
[ "$(grep -Fc 'validate-certificate zerossl' "$TEST_DIR/provider-retry.calls")" -eq 2 ] ||
    fail "the requested provider was not checked before and after issuance"
unset MOCK_INITIAL_ACME_API MOCK_CERT_RESULTS

# A certificate that could not be examined says nothing about its issuer:
# forcing an issuance then would use up the limits of the authority on every
# rerun, for an Nginx that a new certificate does not repair.
MOCK_CERT_RESULTS='error,error'
export MOCK_CERT_RESULTS
if run_case probe-error example.com letsencrypt; then
    fail "a certificate that could not be checked was accepted"
fi
grep -Fq 'acme.sh --issue -d example.com' "$TEST_DIR/probe-error.calls" ||
    fail "acme.sh was not asked for a certificate that is missing or due"
if grep -Eq -- '--issue .*--force( |$)' "$TEST_DIR/probe-error.calls"; then
    fail "an issuance was forced although the certificate could not be checked"
fi
grep -Fxq 'certificate-pair restore' "$TEST_DIR/probe-error.calls" ||
    fail "the pair Nginx served was not put back after an unverified install"
MOCK_CERT_RESULTS='error,true'
run_case probe-late example.com letsencrypt || fail "a certificate checked after its install was refused"
unset MOCK_CERT_RESULTS

MOCK_CALLS="$TEST_DIR/issue-failure.calls"
MOCK_ACME_API_STATE="$TEST_DIR/issue-failure.api-state"
: > "$MOCK_CALLS"
rm -f "$MOCK_ACME_API_STATE"
export MOCK_CALLS MOCK_ACME_API_STATE
DOMAIN=example.com
SSL_PROVIDER=letsencrypt
EMAIL=admin@example.com
USE_WWW=false
MOCK_ISSUE_STATUS=42
MOCK_ISSUE_OUTPUT='test issuance failure'
export MOCK_ISSUE_STATUS MOCK_ISSUE_OUTPUT
if configure_direct_acme_certificate > "$TEST_DIR/issue-failure.output" 2>&1; then
    fail "a certificate issuance failure returned success"
fi
grep -Fq 'SSL certificate issue failed' "$TEST_DIR/issue-failure.output" ||
    fail "the certificate issuance failure was not explicit"
if grep -Fq -- '--install-cert' "$MOCK_CALLS"; then
    fail "installation ran after a failed certificate issuance"
fi
unset MOCK_ISSUE_STATUS MOCK_ISSUE_OUTPUT

MOCK_CALLS="$TEST_DIR/install-failure.calls"
MOCK_ACME_API_STATE="$TEST_DIR/install-failure.api-state"
: > "$MOCK_CALLS"
rm -f "$MOCK_ACME_API_STATE"
export MOCK_CALLS MOCK_ACME_API_STATE
MOCK_INSTALL_STATUS=43
export MOCK_INSTALL_STATUS
if configure_direct_acme_certificate > "$TEST_DIR/install-failure.output" 2>&1; then
    fail "a certificate installation failure returned success"
fi
[ "$(grep -Fc validate-certificate "$MOCK_CALLS")" -eq 1 ] ||
    fail "certificate validation ran again after installation failed"
grep -Fxq 'certificate-pair restore' "$MOCK_CALLS" ||
    fail "a failed installation did not put back the pair Nginx served"
unset MOCK_INSTALL_STATUS

MOCK_CALLS="$TEST_DIR/validation-failure.calls"
MOCK_ACME_API_STATE="$TEST_DIR/validation-failure.api-state"
: > "$MOCK_CALLS"
rm -f "$MOCK_ACME_API_STATE"
export MOCK_CALLS MOCK_ACME_API_STATE
MOCK_CERT_VALID=false
export MOCK_CERT_VALID
if configure_direct_acme_certificate > "$TEST_DIR/validation-failure.output" 2>&1; then
    fail "an invalid installed certificate returned success"
fi
if grep -Fq 'compose exec -T nginx nginx -s reload' "$MOCK_CALLS"; then
    fail "Nginx reloaded an invalid installed certificate"
fi
grep -Fxq 'certificate-pair restore' "$MOCK_CALLS" ||
    fail "an invalid installed certificate was left in place of the pair Nginx served"
unset MOCK_CERT_VALID

MOCK_CALLS="$TEST_DIR/reload-failure.calls"
MOCK_ACME_API_STATE="$TEST_DIR/reload-failure.api-state"
: > "$MOCK_CALLS"
rm -f "$MOCK_ACME_API_STATE"
export MOCK_CALLS MOCK_ACME_API_STATE
MOCK_RELOAD_STATUS=1
export MOCK_RELOAD_STATUS
if configure_direct_acme_certificate > "$TEST_DIR/reload-failure.output" 2>&1; then
    fail "a refused Nginx reload returned success"
fi
grep -Fxq 'certificate-pair restore' "$MOCK_CALLS" ||
    fail "a certificate Nginx refused to reload was left in place of the pair it served"
unset MOCK_RELOAD_STATUS

MOCK_ISSUE_STATUS=2
MOCK_ISSUE_OUTPUT='Domains not changed. Skipping, Next renewal time is later.'
export MOCK_ISSUE_STATUS MOCK_ISSUE_OUTPUT
run_case skipped example.com letsencrypt
grep -Fq -- '--install-cert' "$TEST_DIR/skipped.calls" ||
    fail "an existing ACME certificate was not reinstalled"
unset MOCK_ISSUE_STATUS MOCK_ISSUE_OUTPUT

# shellcheck disable=SC2016
grep -Fq 'private_public_key=$(openssl pkey' "$ROOT_DIR/docker/setup.sh" ||
    fail "setup does not validate the certificate and private key pair"
grep -Fq 'subject#subject=' "$ROOT_DIR/docker/setup.sh" ||
    fail "setup does not reject a self-signed ACME fallback"
grep -Fq 'openssl verify -purpose sslserver' "$ROOT_DIR/docker/setup.sh" ||
    fail "setup does not validate the public certificate trust chain"
grep -Fq 'O=ZeroSSL' "$ROOT_DIR/docker/setup.sh" ||
    fail "setup does not validate the selected public certificate issuer"

echo "PASS: Setup ACME hardening"
