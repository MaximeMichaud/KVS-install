#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/kvs-reconfigure-hardening.XXXXXX")
ASSERTIONS=0
LAST_DIR=''
LAST_STATUS=0

cleanup() {
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    ASSERTIONS=$((ASSERTIONS + 1))
    [ "$actual" = "$expected" ] ||
        fail "${message}: expected '${expected}', got '${actual}'"
}

assert_gt() {
    local minimum="$1"
    local actual="$2"
    local message="$3"

    ASSERTIONS=$((ASSERTIONS + 1))
    [[ "$actual" =~ ^[0-9]+$ ]] && [ "$actual" -gt "$minimum" ] ||
        fail "${message}: expected more than '${minimum}', got '${actual}'"
}

assert_success() {
    local message="$1"

    assert_eq 0 "$LAST_STATUS" "$message"
}

assert_failure() {
    local message="$1"

    ASSERTIONS=$((ASSERTIONS + 1))
    [ "$LAST_STATUS" -ne 0 ] || fail "${message}: command unexpectedly succeeded"
}

assert_contains() {
    local file="$1"
    local needle="$2"
    local message="$3"

    ASSERTIONS=$((ASSERTIONS + 1))
    grep -Fq -- "$needle" "$file" || fail "$message"
}

assert_not_contains() {
    local file="$1"
    local needle="$2"
    local message="$3"

    ASSERTIONS=$((ASSERTIONS + 1))
    if grep -Fq -- "$needle" "$file"; then
        fail "$message"
    fi
}

assert_count() {
    local expected="$1"
    local file="$2"
    local needle="$3"
    local message="$4"
    local actual

    actual=$(grep -Fc -- "$needle" "$file" || true)
    assert_eq "$expected" "$actual" "$message"
}

assert_before() {
    local file="$1"
    local first="$2"
    local second="$3"
    local message="$4"
    local first_line
    local second_line

    first_line=$(grep -nFm 1 -- "$first" "$file" | cut -d : -f 1 || true)
    second_line=$(grep -nFm 1 -- "$second" "$file" | cut -d : -f 1 || true)
    ASSERTIONS=$((ASSERTIONS + 1))
    [ -n "$first_line" ] && [ -n "$second_line" ] &&
        [ "$first_line" -lt "$second_line" ] || fail "$message"
}

# The number of the first line equal to $2 after the first line containing
# $3, or nothing.
line_after() {
    local file="$1"
    local line="$2"
    local anchor="$3"
    local start

    start=$(grep -nFm 1 -- "$anchor" "$file" | cut -d : -f 1 || true)
    [ -n "$start" ] || return 0
    awk -v start="$start" -v line="$line" \
        'NR > start && $0 == line { print NR; exit }' "$file"
}

assert_line_after() {
    local file="$1"
    local anchor="$2"
    local line="$3"
    local message="$4"

    ASSERTIONS=$((ASSERTIONS + 1))
    [ -n "$(line_after "$file" "$line" "$anchor")" ] || fail "$message"
}

assert_no_line_after() {
    local file="$1"
    local anchor="$2"
    local line="$3"
    local message="$4"

    ASSERTIONS=$((ASSERTIONS + 1))
    [ -z "$(line_after "$file" "$line" "$anchor")" ] || fail "$message"
}

assert_lines_ordered_after() {
    local file="$1"
    local anchor="$2"
    local first="$3"
    local second="$4"
    local message="$5"
    local first_line
    local second_line

    first_line=$(line_after "$file" "$first" "$anchor")
    second_line=$(line_after "$file" "$second" "$anchor")
    ASSERTIONS=$((ASSERTIONS + 1))
    [ -n "$first_line" ] && [ -n "$second_line" ] &&
        [ "$first_line" -lt "$second_line" ] || fail "$message"
}

file_snapshot() {
    local contents="$1"
    local digest
    local encoded

    digest=$(printf '%s' "$contents" | sha256sum)
    digest=${digest%% *}
    encoded=$(printf '%s' "$contents" | base64 -w 0)
    printf 'file|1000|1000|0600|%s|%s\n' "$digest" "$encoded"
}

database_snapshot() {
    local url="$1"
    local skip="$2"
    local encoded

    encoded=$(printf '%s' "$url" | base64 -w 0)
    printf '1|0|%s|0|%s\n' "$encoded" "$skip"
}

database_snapshot_url() {
    local snapshot_file="$1"
    local encoded

    encoded=$(cut -d '|' -f 3 "$snapshot_file")
    printf '%s' "$encoded" | base64 -d
}

fixture_env_value() {
    local fixture="$1"
    local key="$2"

    sed -n "s/^${key}=//p" "$fixture/.env" | tail -n 1
}

initialize_application_state() {
    local fixture="$1"
    local domain
    local mode
    local provider
    local use_www
    local https_endpoint
    local https_port
    local host
    local port_suffix=''
    local before_url
    local after_url
    local case_conflict_url
    local expected_skip=0

    domain=$(fixture_env_value "$fixture" DOMAIN)
    mode=$(fixture_env_value "$fixture" MODE)
    provider=$(fixture_env_value "$fixture" SSL_PROVIDER)
    use_www=$(fixture_env_value "$fixture" USE_WWW)
    https_endpoint=$(fixture_env_value "$fixture" HTTPS_PORT)
    https_port=${https_endpoint##*:}
    host="$domain"
    [ "$use_www" != true ] || host="www.${domain}"
    if [ "$mode" != multi ] && [ "$https_port" -ne 443 ]; then
        port_suffix=":${https_port}"
    fi
    if [ "$provider" = selfsigned ] && [ "$mode" = multi ]; then expected_skip=1; fi

    before_url="https://${domain}:9443/contents/"
    after_url="https://${host}${port_suffix}/contents/"
    case_conflict_url="${after_url%contents/}Contents/"
    database_snapshot "$before_url" 0 > "$fixture/state/db-before"
    database_snapshot "$after_url" "$expected_skip" > "$fixture/state/db-after"
    database_snapshot "https://concurrent.example/contents/" 9 > \
        "$fixture/state/db-conflict"
    database_snapshot "$case_conflict_url" "$expected_skip" > \
        "$fixture/state/db-case-conflict"
    cp "$fixture/state/db-before" "$fixture/state/db-current"
    cp "$fixture/state/db-before" "$fixture/state/db-expected-current"

    file_snapshot "setup-before:${domain}" > "$fixture/state/setup-before"
    file_snapshot "setup-after:https://${host}${port_suffix}" > \
        "$fixture/state/setup-after"
    file_snapshot "setup-concurrent:${domain}" > "$fixture/state/setup-conflict"
    cp "$fixture/state/setup-before" "$fixture/state/setup-current"

    file_snapshot "plugin-before:${domain}" > "$fixture/state/plugin-before"
    file_snapshot "plugin-after:https://${host}${port_suffix}" > \
        "$fixture/state/plugin-after"
    file_snapshot "plugin-concurrent:${domain}" > "$fixture/state/plugin-conflict"
    cp "$fixture/state/plugin-before" "$fixture/state/plugin-current"
}

initialize_long_database_state() {
    local fixture="$1"
    local rows="$2"
    local before_line
    local after_line
    local row
    local -a before
    local -a after

    before_line=$(<"$fixture/state/db-before")
    after_line=$(<"$fixture/state/db-after")
    IFS='|' read -r -a before <<< "$before_line"
    IFS='|' read -r -a after <<< "$after_line"
    : > "$fixture/state/db-before"
    : > "$fixture/state/db-after"
    for ((row = 1; row <= rows; row++)); do
        printf '%s|%s|%s|%s|%s\n' "$row" "${before[1]}" "${before[2]}" \
            "${before[3]}" "${before[4]}" >> "$fixture/state/db-before"
        printf '%s|%s|%s|%s|%s\n' "$row" "${after[1]}" "${after[2]}" \
            "${after[3]}" "${after[4]}" >> "$fixture/state/db-after"
    done
    cp "$fixture/state/db-before" "$fixture/state/db-current"
    cp "$fixture/state/db-before" "$fixture/state/db-expected-current"
}

set_env_value() {
    local fixture="$1"
    local key="$2"
    local value="$3"

    sed -i "/^${key}=/d" "$fixture/.env"
    printf '%s=%s\n' "$key" "$value" >> "$fixture/.env"
}

create_fixture() {
    local name="$1"
    local fixture="$TEST_ROOT/$name"

    mkdir -p "$fixture/bin" "$fixture/multi-site/sites" \
        "$fixture/multi-site/caddy/sites"
    cp "$ROOT_DIR/docker/reconfigure.sh" "$fixture/reconfigure.sh"
    mkdir -p "$fixture/lib"
    cp "$ROOT_DIR/docker/lib/host-validation.sh" "$fixture/lib/"
    chmod +x "$fixture/reconfigure.sh"
    # The entries a multi rollback passes back, as in the real stack.
    cat > "$fixture/docker-compose.yml" <<'EOF'
services:
  nginx:
    environment:
      - DOMAIN=${DOMAIN}
      - MODE=${MODE:-single}
      - USE_WWW=${USE_WWW:-false}
      - SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
  php-fpm:
    environment:
      - DOMAIN=${DOMAIN}
      - SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
EOF

    cat > "$fixture/.env" <<'EOF'
DOMAIN=7.0.2.example.org
EMAIL=admin@example.com
USE_WWW=false
SITE_PREFIX=kvs
SSL_PROVIDER=letsencrypt
MARIADB_PASSWORD=test-password
COMPOSE_PROFILES=dragonfly
COMPOSE_FILE=docker-compose.yml
HTTP_PORT=80
HTTPS_PORT=443
PROJECT_HTTPS_PORT=443
MODE=single
EOF

    cat > "$fixture/multi-site/site-manager.sh" <<'EOF'
#!/bin/bash
set -u
printf 'site-manager' >> "${MOCK_CALLS:?}"
printf ' %q' "$@" >> "$MOCK_CALLS"
printf '\n' >> "$MOCK_CALLS"

if [[ $1 == caddy-live-check && $# == 3 ]]; then exit 0; fi
[ "${1:-}" = primary-config ] || exit 64
mkdir -p multi-site/caddy/sites multi-site/sites
printf 'domain=%s prefix=%s tls=%s www=%s\n' \
    "$2" "$3" "$4" "$5" > "multi-site/caddy/sites/${2}.caddy"
printf 'DOMAIN=%s\nSITE_PREFIX=%s\n' "$2" "$3" > multi-site/sites/.primary.env
exit "${MOCK_SITE_MANAGER_STATUS:-0}"
EOF
    chmod +x "$fixture/multi-site/site-manager.sh"

    cat > "$fixture/bin/docker" <<'EOF'
#!/bin/bash
set -u

log_call() {
    printf 'docker' >> "${MOCK_CALLS:?}"
    printf ' %q' "$@" >> "$MOCK_CALLS"
    printf '\n' >> "$MOCK_CALLS"
    printf 'docker-text %s\n' "$*" >> "$MOCK_CALLS"
}

next_status() {
    local values_name="$1"
    local counter_name="$2"
    local values="${!values_name:-0}"
    local counter_file="${MOCK_STATE:?}/${counter_name}"
    local count=0
    local index
    local -a statuses

    if [ -f "$counter_file" ]; then
        read -r count < "$counter_file" || count=0
    fi
    count=$((count + 1))
    NEXT_COUNT="$count"
    printf '%s\n' "$count" > "$counter_file"
    IFS=',' read -r -a statuses <<< "$values"
    index=$((count - 1))
    if [ "$index" -ge "${#statuses[@]}" ]; then
        index=$((${#statuses[@]} - 1))
    fi
    NEXT_STATUS="${statuses[$index]}"
}

print_names() {
    local name

    for name in $1; do
        printf '%s\n' "$name"
    done
}

set_expected_database_url() {
    local current_line
    local expected_line
    local temporary="${MOCK_STATE:?}/db-current.tmp"
    local -a current
    local -a expected

    : > "$temporary"
    while IFS=$'\t' read -r current_line expected_line; do
        IFS='|' read -r -a current <<< "$current_line"
        IFS='|' read -r -a expected <<< "$expected_line"
        [ "${current[0]}" = "${expected[0]}" ] || return 1
        printf '%s|%s|%s|%s|%s\n' "${current[0]}" "${expected[1]}" \
            "${expected[2]}" "${current[3]}" "${current[4]}" >> "$temporary"
    done < <(paste "$MOCK_STATE/db-current" "$MOCK_STATE/db-after")
    mv "$temporary" "$MOCK_STATE/db-current"
    cp "$MOCK_STATE/db-current" "$MOCK_STATE/db-expected-current"
}

set_expected_database_skip() {
    local current_line
    local expected_line
    local temporary="${MOCK_STATE:?}/db-current.tmp"
    local -a current
    local -a expected

    : > "$temporary"
    while IFS=$'\t' read -r current_line expected_line; do
        IFS='|' read -r -a current <<< "$current_line"
        IFS='|' read -r -a expected <<< "$expected_line"
        [ "${current[0]}" = "${expected[0]}" ] || return 1
        printf '%s|%s|%s|%s|%s\n' "${current[0]}" "${current[1]}" \
            "${current[2]}" "${expected[3]}" "${expected[4]}" >> "$temporary"
    done < <(paste "$MOCK_STATE/db-current" "$MOCK_STATE/db-after")
    mv "$temporary" "$MOCK_STATE/db-current"
    cp "$MOCK_STATE/db-current" "$MOCK_STATE/db-expected-current"
}

record_query_kind() {
    local kind="$1"
    local bytes="$2"
    local maximum=0

    printf 'mariadb-query %s bytes=%s\n' "$kind" "$bytes" >> "$MOCK_CALLS"
    if [ -f "$MOCK_STATE/max-query-bytes" ]; then
        read -r maximum < "$MOCK_STATE/max-query-bytes" || maximum=0
    fi
    if [ "$bytes" -gt "$maximum" ]; then
        printf '%s\n' "$bytes" > "$MOCK_STATE/max-query-bytes"
    fi
}

inject_concurrent_mutation() {
    case "${MOCK_CONCURRENT_MUTATION_TARGET:-}" in
        db) cp "$MOCK_STATE/db-conflict" "$MOCK_STATE/db-current" ;;
        setup) cp "$MOCK_STATE/setup-conflict" "$MOCK_STATE/setup-current" ;;
        plugin) cp "$MOCK_STATE/plugin-conflict" "$MOCK_STATE/plugin-current" ;;
        '') return 0 ;;
        *) exit 97 ;;
    esac
    printf 'concurrent-mutation %s\n' "$MOCK_CONCURRENT_MUTATION_TARGET" >> \
        "$MOCK_CALLS"
}

# The environment of a service container: the one a modelled compose up
# gave it, or what the stack's .env gives it, or MOCK_INITIAL_ENV_<service>
# for a container created before .env was edited.
container_environment() {
    local service="$1"
    local initial_name="MOCK_INITIAL_ENV_${service//-/_}"
    local key

    if [ -f "${MOCK_STATE:?}/env-${service}" ]; then
        cat "$MOCK_STATE/env-${service}"
    elif [ -n "${!initial_name:-}" ]; then
        printf '%s\n' "${!initial_name}"
    else
        for key in DOMAIN USE_WWW SSL_PROVIDER MODE PROJECT_HTTPS_PORT; do
            printf '%s=%s\n' "$key" "$(sed -n "s/^${key}=//p" .env | tail -n 1)"
        done
    fi
}

# The value Compose interpolates for a variable: the caller's environment
# wins over .env, as with the real Compose.
compose_value() {
    local key="$1"

    if [ -n "${!key+x}" ] && [ "${MOCK_COMPOSE_IGNORES_SHELL:-false}" != true ]; then
        printf '%s\n' "${!key}"
    else
        sed -n "s/^${key}=//p" .env | tail -n 1
    fi
}

# The com.docker.compose.config-hash label: a digest of the values Compose
# interpolated for the service, its environment and, for the cache
# services, CACHE_MEMORY on their command line.
config_hash_of() {
    local service="$1"
    local environment="$2"
    local cache_memory="$3"

    {
        grep -E '^(DOMAIN|USE_WWW|SSL_PROVIDER|MODE)=' <<< "$environment" | sort
        case "$service" in
            dragonfly|memcached) printf 'CACHE_MEMORY=%s\n' "$cache_memory" ;;
        esac
    } | sha256sum | cut -c1-64
}

# The label of a running container: the one a modelled compose up gave it,
# or the one of a container created before .env was edited, with
# MOCK_INITIAL_CACHE_MEMORY_<service> as the CACHE_MEMORY it was created with.
container_config_hash() {
    local service="$1"
    local initial_name="MOCK_INITIAL_CACHE_MEMORY_${service//-/_}"

    if [ -f "${MOCK_STATE:?}/hash-${service}" ]; then
        cat "$MOCK_STATE/hash-${service}"
    else
        config_hash_of "$service" "$(container_environment "$service")" \
            "${!initial_name:-$(sed -n 's/^CACHE_MEMORY=//p' .env | tail -n 1)}"
    fi
}

# Models the interpolation of compose up: a variable set in the caller's
# environment wins over .env, as with the real Compose.
record_compose_environment() {
    local service="$1"
    local key
    local value

    for key in DOMAIN USE_WWW SSL_PROVIDER MODE PROJECT_HTTPS_PORT; do
        if [ -n "${!key+x}" ] && [ "${MOCK_COMPOSE_IGNORES_SHELL:-false}" != true ]; then
            value=${!key}
        else
            value=$(sed -n "s/^${key}=//p" .env | tail -n 1)
        fi
        printf '%s=%s\n' "$key" "$value"
    done > "${MOCK_STATE:?}/env-${service}"
    if [ -n "${NGINX_VERSION+x}" ]; then
        printf 'compose-saw-image-variable NGINX_VERSION\n' >> "$MOCK_CALLS"
    fi
    printf 'compose-environment %s %s\n' "$service" \
        "$(tr '\n' ' ' < "$MOCK_STATE/env-${service}")" >> "$MOCK_CALLS"
    config_hash_of "$service" "$(cat "$MOCK_STATE/env-${service}")" \
        "$(compose_value CACHE_MEMORY)" > "$MOCK_STATE/hash-${service}"
}

log_call "$@"
joined=" $* "

case "${1:-}" in
    inspect)
        container="${!#}"
        if [[ $container == kvs-caddy && $joined == *ACME_EMAIL* ]]; then
            if [[ -e $MOCK_STATE/contact-read && -v MOCK_NEXT_CONTACT ]]; then
                echo "ACME_EMAIL=$MOCK_NEXT_CONTACT"
            else
                echo "ACME_EMAIL=${MOCK_LIVE_CONTACT:-ops@sub.example.com}"
            fi
            touch "$MOCK_STATE/contact-read"
            exit 0
        fi
        case "$container" in
            kvs-php) service=php-fpm ;;
            kvs-*) service=${container#kvs-} ;;
            *) exit 1 ;;
        esac
        # No such container: neither running nor created by compose up.
        if [ ! -f "${MOCK_STATE:?}/env-${service}" ] &&
            ! print_names "${MOCK_RUNNING_NAMES:-kvs-php}" | grep -Fxq "$container"; then
            exit 1
        fi
        if [[ "$joined" == *'com.docker.compose.config-hash'* ]]; then
            # A container Compose did not create has no such label.
            if [ "${MOCK_NO_CONFIG_HASH:-}" = "$container" ]; then
                printf '\n'
                exit 0
            fi
            container_config_hash "$service"
        else
            container_environment "$service"
        fi
        exit "${MOCK_INSPECT_STATUS:-0}"
        ;;
    ps)
        if [[ "$joined" == *' -a '* ]]; then
            if [ "${MOCK_PS_ALL_STATUS:-0}" -ne 0 ]; then
                exit "$MOCK_PS_ALL_STATUS"
            fi
            print_names "${MOCK_ALL_NAMES:-}"
            if [ -f "${MOCK_STATE:?}/acme-present" ]; then
                printf '%s\n' kvs-acme
            fi
        else
            print_names "${MOCK_RUNNING_NAMES:-kvs-php}"
            [ "${MOCK_MARIADB_STOPPED:-false}" = true ] || printf '%s\n' kvs-mariadb
            exit "${MOCK_PS_STATUS:-0}"
        fi
        exit 0
        ;;
    stop)
        exit "${MOCK_STOP_STATUS:-0}"
        ;;
    rm)
        if [ "${MOCK_RM_STATUS:-0}" -eq 0 ]; then
            rm -f "${MOCK_STATE:?}/acme-present"
        fi
        exit "${MOCK_RM_STATUS:-0}"
        ;;
    compose)
        if [[ "$joined" == *' --entrypoint sh '* && "$joined" == *' KVS_CERT_SAN='*' nginx -c '* ]]; then
            exit "${MOCK_GENERATE_STATUS:-0}"
        fi
        # Nginx (and acme with it) on one side, the application services on
        # the other, each with its own sequence of results.
        if [[ "$joined" == *' nginx '* ]]; then
            next_status MOCK_COMPOSE_STATUS nginx-recreate-count
        else
            next_status MOCK_RUNTIME_STATUS runtime-recreate-count
        fi
        # Without --no-deps Compose brings the dependencies of Nginx up to
        # date: PHP-FPM, then MariaDB, recreated when the edited .env changed
        # its configuration, its image included.
        if [[ "$joined" == *' up '* ]] && [[ "$joined" == *' nginx '* ]] &&
            [[ "$joined" != *' --no-deps '* ]] &&
            [ "$(compose_value MARIADB_VERSION)" != \
                "${MOCK_INITIAL_MARIADB_VERSION:-$(compose_value MARIADB_VERSION)}" ]; then
            printf 'compose-recreated-dependency mariadb %s\n' \
                "$(compose_value MARIADB_VERSION)" >> "$MOCK_CALLS"
        fi
        if [ "$NEXT_STATUS" -eq 0 ] && [[ "$joined" == *' up '* ]]; then
            for argument in "$@"; do
                case "$argument" in
                    nginx|php-fpm|cron|dragonfly|memcached|manticore)
                        record_compose_environment "$argument"
                        ;;
                esac
            done
        fi
        exit "$NEXT_STATUS"
        ;;
    exec)
        # Nginx keeps restarting: Docker refuses every command in it.
        if [ "${MOCK_NGINX_RESTARTING:-false}" = true ] && [[ "$joined" == *' kvs-nginx '* ]]; then
            printf '%s\n' 'Error response from daemon: Container kvs-nginx is restarting, wait until the container is running' >&2
            exit 1
        fi
        if [[ "$joined" == *' KVS_TLS_HOST='* ]]; then
            exit "${MOCK_TLS_VERIFY_STATUS:-0}"
        fi
        if [[ "$joined" == *'/internal-trust.sh publish '* ]]; then
            exit "${MOCK_TLS_PUBLISH_STATUS:-0}"
        fi
        if [[ "$joined" == *' kvs-caddy caddy validate '* ]]; then
            next_status MOCK_CADDY_VALIDATE_RESULTS caddy-validate-count
            printf 'caddy-validate count=%s status=%s\n' \
                "$NEXT_COUNT" "$NEXT_STATUS" >> "$MOCK_CALLS"
            if [ "$NEXT_COUNT" -eq 2 ] &&
                [ "${MOCK_CADDY_VALIDATE_SIGNAL:-}" = TERM ]; then
                printf 'caddy-validate signal=TERM\n' >> "$MOCK_CALLS"
                kill -TERM "$PPID"
                exit 143
            fi
            if [ "$NEXT_COUNT" -eq 2 ] &&
                [ "${MOCK_CADDY_VALIDATE_SIGNAL:-}" = KILL ]; then
                printf 'caddy-validate signal=KILL\n' >> "$MOCK_CALLS"
                kill -KILL "$PPID"
                exit 137
            fi
            if [ "$NEXT_COUNT" -eq 2 ] && [ "$NEXT_STATUS" -ne 0 ]; then
                inject_concurrent_mutation
            fi
            exit "$NEXT_STATUS"
        fi
        if [[ "$joined" == *' kvs-caddy caddy reload '* ]]; then
            next_status MOCK_CADDY_RELOAD_RESULTS caddy-reload-count
            printf 'caddy-reload count=%s status=%s\n' \
                "$NEXT_COUNT" "$NEXT_STATUS" >> "$MOCK_CALLS"
            if [[ "$joined" != *' caddy reload --force --config '* ]]; then
                printf 'caddy-reload force=false\n' >> "$MOCK_CALLS"
                exit 85
            fi
            printf 'caddy-reload force=true\n' >> "$MOCK_CALLS"
            exit "$NEXT_STATUS"
        fi
        if [[ "$joined" == *' KVS_ACME_DOMAIN='*' kvs-acme sh -c '* ]]; then
            if [ -f "${MOCK_STATE:?}/acme-api" ]; then
                cat "$MOCK_STATE/acme-api"
            else
                printf '%s\n' __KVS_ABSENT__
            fi
            exit "${MOCK_ACME_INSPECT_STATUS:-0}"
        fi
        # What acme.sh 3.1.8 and later do.
        if [[ "$joined" == *' acme.sh --issue '*' --keylength ec-256 '* && "$joined" != *' --force '* ]]; then
            printf '%s\n' '--keylength ec-256 is no longer recommended'
            exit 1
        fi
        if [[ "$joined" == *' kvs-acme acme.sh --issue '* ]]; then
            printf '%s\n' "${MOCK_ISSUE_OUTPUT:-Certificate issued}"
            if { [ "${MOCK_ISSUE_STATUS:-0}" -eq 0 ] ||
                [ "${MOCK_MUTATE_ACME_API_ON_FAILURE:-false}" = true ]; } &&
                [ "${MOCK_PERSIST_ACME_API:-true}" = true ]; then
                if [[ "$joined" == *' --server zerossl '* ]]; then
                    printf '%s\n' 'https://acme.zerossl.com/v2/DV90' > \
                        "${MOCK_STATE:?}/acme-api"
                else
                    printf '%s\n' 'https://acme-v02.api.letsencrypt.org/directory' > \
                        "${MOCK_STATE:?}/acme-api"
                fi
            fi
            exit "${MOCK_ISSUE_STATUS:-0}"
        fi
        if [[ "$joined" == *' kvs-acme acme.sh --install-cert '* ]]; then
            exit "${MOCK_INSTALL_STATUS:-0}"
        fi
        if [[ "$joined" == *' KVS_CERT_PROVIDER='*' kvs-nginx sh -c '* ]]; then
            next_status MOCK_CERT_RESULTS certificate-check-count
            exit "$NEXT_STATUS"
        fi
        if [[ "$joined" == *' kvs-nginx nginx -t '* ]]; then
            next_status MOCK_NGINX_TEST_RESULTS nginx-test-count
            exit "$NEXT_STATUS"
        fi
        if [[ "$joined" == *' kvs-nginx nginx -s reload '* ]]; then
            next_status MOCK_NGINX_RELOAD_RESULTS nginx-reload-count
            exit "$NEXT_STATUS"
        fi
        if [[ "$joined" == *' kvs-php sh -c '* &&
            "$joined" == *'IFS= read -r MYSQL_PWD'* &&
            "$joined" == *'exec mariadb "$@"'* ]]; then
            # What the 11.8 client of the image answers to a server without TLS.
            if [ "${MOCK_DB_WITHOUT_TLS:-false}" = true ] &&
                [[ "$joined" != *' --skip-ssl-verify-server-cert '* ]]; then
                printf '%s\n' 'ERROR 2026 (HY000): TLS/SSL error: SSL is required, but the server does not support it' >&2
                exit 1
            fi
            submitted_password=''
            IFS= read -r submitted_password || exit 92
            sql=$(cat)
            [ "$submitted_password" = "${MOCK_MARIADB_PASSWORD:?}" ] || exit 91
            query_bytes=${#sql}
            printf 'mariadb-argv' >> "$MOCK_STATE/mariadb.argv"
            printf ' %q' "$@" >> "$MOCK_STATE/mariadb.argv"
            printf '\n' >> "$MOCK_STATE/mariadb.argv"

            if [[ "$sql" == *"LOCK TABLES ${MOCK_TABLES_PREFIX:-ktvs_}admin_servers WRITE"* &&
                "$sql" == *'@kvs_guard_ok'* ]]; then
                if [[ "$sql" == *"SET UPDATE ${MOCK_TABLES_PREFIX:-ktvs_}admin_servers"* ||
                    "$sql" == *'WHERE ;'* ]]; then
                    exit 89
                fi
                guard_result=${MOCK_APPLICATION_GUARD_RESULT:-1}
                if [[ "$sql" == *'streaming_skip_ssl_check = IF(urls REGEXP '* ]]; then
                    record_query_kind tls-skip-1-guarded "$query_bytes"
                    if [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ] &&
                        [ "$guard_result" = 1 ]; then
                        set_expected_database_skip
                    fi
                    [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ] ||
                        exit "$MOCK_TLS_DB_STATUS"
                elif [[ "$sql" == *'streaming_skip_ssl_check = 0'* ]]; then
                    record_query_kind tls-skip-0-guarded "$query_bytes"
                    if [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ] &&
                        [ "$guard_result" = 1 ]; then
                        set_expected_database_skip
                    fi
                    [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ] ||
                        exit "$MOCK_TLS_DB_STATUS"
                elif [[ "$sql" == *'REGEXP_REPLACE'* ]]; then
                    record_query_kind update-url-guarded "$query_bytes"
                    if [ "${MOCK_URL_DB_STATUS:-0}" -eq 0 ] &&
                        [ "$guard_result" = 1 ]; then
                        set_expected_database_url
                    fi
                    [ "${MOCK_URL_DB_STATUS:-0}" -eq 0 ] ||
                        exit "$MOCK_URL_DB_STATUS"
                else
                    exit 88
                fi
                printf '%s\n' "$guard_result"
                cat "$MOCK_STATE/db-current"
                if [ "${MOCK_DB_MUTATION_AFTER_UNLOCK:-false}" = true ]; then
                    cp "$MOCK_STATE/db-conflict" "$MOCK_STATE/db-current"
                    printf 'database-mutation-after-unlock\n' >> "$MOCK_CALLS"
                fi
                exit 0
            fi
            if [[ "$sql" == *'SELECT CONCAT('* ]]; then
                record_query_kind snapshot "$query_bytes"
                cat "${MOCK_STATE:?}/db-current"
                exit "${MOCK_SNAPSHOT_STATUS:-0}"
            fi
            if [[ "$sql" == *"UPDATE ${MOCK_TABLES_PREFIX:-ktvs_}admin_servers AS target"* &&
                "$sql" == *'guard.total_count='* ]]; then
                if [ -n "${MOCK_REQUIRE_ROLLBACK_QUERY_BYTES:-}" ] &&
                    [ "$query_bytes" -le "$MOCK_REQUIRE_ROLLBACK_QUERY_BYTES" ]; then
                    exit 90
                fi
                if [[ "$sql" == *'BINARY urls <=> BINARY '* ]]; then
                    record_query_kind rollback-binary "$query_bytes"
                else
                    record_query_kind rollback-collated "$query_bytes"
                fi
                printf 'database-rollback-attempt\n' >> "$MOCK_CALLS"
                if [ "${MOCK_DB_CASE_MUTATION_AT_GUARD:-false}" = true ]; then
                    cp "$MOCK_STATE/db-case-conflict" "$MOCK_STATE/db-current"
                    printf 'database-case-mutation-at-guard\n' >> "$MOCK_CALLS"
                fi
                if cmp -s "$MOCK_STATE/db-current" \
                    "$MOCK_STATE/db-expected-current"; then
                    cp "$MOCK_STATE/db-before" "$MOCK_STATE/db-current"
                elif [ "${MOCK_DB_CASE_MUTATION_AT_GUARD:-false}" = true ] &&
                    [[ "$sql" != *'BINARY urls <=> BINARY '* ]]; then
                    # Model a case-insensitive utf8mb4_unicode_ci comparison.
                    cp "$MOCK_STATE/db-before" "$MOCK_STATE/db-current"
                fi
                exit "${MOCK_DB_RESTORE_STATUS:-0}"
            fi
            if [[ "$sql" == *'SELECT COUNT(*) FROM '*" urls NOT REGEXP '(?m)^https?://"* ]]; then
                record_query_kind verify-external-url "$query_bytes"
                printf '%s\n' "${MOCK_EXTERNAL_COUNT:-0}"
                exit "${MOCK_SCALAR_STATUS:-0}"
            fi
            if [[ "$sql" == *'SELECT COUNT(*) FROM '*" urls REGEXP '(?m)^https://"* ]]; then
                record_query_kind verify-matching-url "$query_bytes"
                if [ "${MOCK_EMPTY_MATCHING_COUNT:-false}" != true ]; then
                    if [ -n "${MOCK_MATCHING_COUNT+x}" ]; then
                        printf '%s\n' "$MOCK_MATCHING_COUNT"
                    elif cmp -s "$MOCK_STATE/db-current" "$MOCK_STATE/db-after"; then
                        printf '1\n'
                    else
                        printf '0\n'
                    fi
                fi
                exit "${MOCK_SCALAR_STATUS:-0}"
            fi
            if [[ "$sql" == *'SELECT COUNT(*) FROM '*' urls REGEXP '* && "$sql" != *'COALESCE('* ]]; then
                record_query_kind verify-stale-url "$query_bytes"
                if [ "${MOCK_EMPTY_STALE_COUNT:-false}" != true ]; then
                    if [ -n "${MOCK_STALE_COUNT+x}" ]; then
                        printf '%s\n' "$MOCK_STALE_COUNT"
                    elif cmp -s "$MOCK_STATE/db-current" "$MOCK_STATE/db-after"; then
                        printf '0\n'
                    else
                        printf '1\n'
                    fi
                fi
                exit "${MOCK_SCALAR_STATUS:-0}"
            fi
            if [[ "$sql" == *'SELECT COUNT(*) FROM '*' COALESCE'* ]]; then
                record_query_kind verify-tls "$query_bytes"
                if [ "${MOCK_EMPTY_SSL_MISMATCH_COUNT:-false}" != true ]; then
                    if [ -n "${MOCK_SSL_MISMATCH_COUNT+x}" ]; then
                        printf '%s\n' "$MOCK_SSL_MISMATCH_COUNT"
                    elif cmp -s "$MOCK_STATE/db-current" "$MOCK_STATE/db-after"; then
                        printf '0\n'
                    else
                        printf '1\n'
                    fi
                fi
                exit "${MOCK_SCALAR_STATUS:-0}"
            fi
            if [[ "$sql" == *'SELECT server_id'* ]]; then
                record_query_kind final-state "$query_bytes"
                printf '%s\n' "${MOCK_FINAL_QUERY_OUTPUT:-1 https://7.0.2.example.org/contents/ 0}"
                exit "${MOCK_FINAL_QUERY_STATUS:-0}"
            fi
            if [[ "$sql" == *'streaming_skip_ssl_check = IF(urls REGEXP '* ]]; then
                record_query_kind tls-skip-1 "$query_bytes"
                if [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ]; then
                    set_expected_database_skip
                fi
                exit "${MOCK_TLS_DB_STATUS:-0}"
            fi
            if [[ "$sql" == *'streaming_skip_ssl_check = 0'* ]]; then
                record_query_kind tls-skip-0 "$query_bytes"
                if [ "${MOCK_TLS_DB_STATUS:-0}" -eq 0 ]; then
                    set_expected_database_skip
                fi
                exit "${MOCK_TLS_DB_STATUS:-0}"
            fi
            if [[ "$sql" == *'REGEXP_REPLACE'* ]]; then
                record_query_kind update-url "$query_bytes"
                if [ "${MOCK_URL_DB_STATUS:-0}" -eq 0 ]; then
                    set_expected_database_url
                fi
                exit "${MOCK_URL_DB_STATUS:-0}"
            fi
            record_query_kind other "$query_bytes"
            exit 0
        fi
        # Run the PHP code for real on a copy of the site files.
        if [ -n "${MOCK_SITE_ROOT:-}" ] && [[ "$joined" == *' kvs-php php -r '* ]]; then
            variables=()
            while [ "$1" != kvs-php ]; do
                [ "$1" != -e ] || variables+=("${2//\/var\/www\/kvs/$MOCK_SITE_ROOT}")
                shift
            done
            exec env "${variables[@]}" php -r "${4//\/var\/www\/kvs/$MOCK_SITE_ROOT}"
        fi
        if [[ "$joined" == *' KVS_SNAPSHOT_PATH='*' kvs-php php -r '* ]]; then
            if [[ "$joined" == *'/admin/include/setup.php'* ]]; then
                cat "${MOCK_STATE:?}/setup-current"
            elif [[ "$joined" == *'/plugins/external_search/data.dat'* ]]; then
                cat "${MOCK_STATE:?}/plugin-current"
            else
                exit 96
            fi
            exit "${MOCK_FILE_SNAPSHOT_STATUS:-0}"
        fi
        if [[ "$joined" == *' KVS_ROLLBACK_PATH='*' kvs-php php -r '* ]]; then
            mapfile -t rollback_states
            [ "${#rollback_states[@]}" -eq 2 ] || exit 95
            if [[ "$joined" == *'/admin/include/setup.php'* ]]; then
                state_file="$MOCK_STATE/setup-current"
            elif [[ "$joined" == *'/plugins/external_search/data.dat'* ]]; then
                state_file="$MOCK_STATE/plugin-current"
            else
                exit 94
            fi
            printf 'file-rollback-attempt %s\n' "$state_file" >> "$MOCK_CALLS"
            [ "$(<"$state_file")" = "${rollback_states[0]}" ] || exit 3
            printf '%s\n' "${rollback_states[1]}" > "$state_file"
            exit 0
        fi
        if [[ "$joined" == *' KVS_GUARDED_PATH='* &&
            "$joined" == *' KVS_GUARDED_UPDATE='*' kvs-php php -r '* ]]; then
            mapfile -t guarded_states
            [ "${#guarded_states[@]}" -eq 1 ] || exit 87
            if [[ "$joined" == *' KVS_GUARDED_UPDATE=setup '* ]]; then
                update_kind=setup
                state_file="$MOCK_STATE/setup-current"
                target_file="$MOCK_STATE/setup-after"
                update_status=${MOCK_SETUP_WRITE_STATUS:-0}
                if [ "${MOCK_SETUP_CONCURRENT_BEFORE_GUARD:-false}" = true ]; then
                    cp "$MOCK_STATE/setup-conflict" "$state_file"
                    printf 'guarded-file-concurrent kind=setup\n' >> "$MOCK_CALLS"
                fi
            elif [[ "$joined" == *' KVS_GUARDED_UPDATE=plugin '* ]]; then
                update_kind=plugin
                state_file="$MOCK_STATE/plugin-current"
                target_file="$MOCK_STATE/plugin-after"
                update_status=${MOCK_PLUGIN_STATUS:-0}
                if [ "${MOCK_PLUGIN_CONCURRENT_BEFORE_GUARD:-false}" = true ]; then
                    cp "$MOCK_STATE/plugin-conflict" "$state_file"
                    printf 'guarded-file-concurrent kind=plugin\n' >> "$MOCK_CALLS"
                fi
            else
                exit 86
            fi
            printf 'guarded-file-update kind=%s\n' "$update_kind" >> "$MOCK_CALLS"
            [ "$(<"$state_file")" = "${guarded_states[0]}" ] || exit 3
            [ "$update_status" -eq 0 ] || exit "$update_status"
            cp "$target_file" "$state_file"
            cat "$state_file"
            exit 0
        fi
        if [[ "$joined" == *' kvs-php php -r '*'/admin/include/setup.php'* ]]; then
            if [ "${MOCK_SETUP_VERIFY_STATUS:-0}" -eq 0 ] &&
                ! cmp -s "${MOCK_STATE:?}/setup-current" "$MOCK_STATE/setup-after"; then
                exit 93
            fi
            exit "${MOCK_SETUP_VERIFY_STATUS:-0}"
        fi
        exit 0
        ;;
esac

exit 0
EOF
    chmod +x "$fixture/bin/docker"

    cat > "$fixture/bin/rm" <<'EOF'
#!/bin/bash
set -u

printf 'rm' >> "${MOCK_CALLS:?}"
printf ' %q' "$@" >> "$MOCK_CALLS"
printf '\n' >> "$MOCK_CALLS"
target="${!#}"
if [ "${MOCK_CADDY_BACKUP_SIGNAL_AFTER_COMMIT:-false}" = true ] &&
    [ "${1:-}" = -rf ] && [ -d "$target" ] &&
    { [ -e "$target/route" ] || [ -e "$target/reservation" ]; } &&
    [ ! -e "${MOCK_STATE:?}/backup-signal-sent" ]; then
    : > "$MOCK_STATE/backup-signal-sent"
    printf 'caddy-backup-cleanup signal=TERM\n' >> "$MOCK_CALLS"
    kill -TERM "$PPID"
    exit 143
fi
if [ "${MOCK_CADDY_BACKUP_RM_STATUS:-0}" -ne 0 ] &&
    [ "${1:-}" = -rf ] && [ -d "$target" ] &&
    { [ -e "$target/route" ] || [ -e "$target/reservation" ]; }; then
    exit "$MOCK_CADDY_BACKUP_RM_STATUS"
fi
exec /usr/bin/rm "$@"
EOF
    chmod +x "$fixture/bin/rm"
}

run_case() {
    local name="$1"
    local assignment
    local db_password
    local long_db_rows=0
    shift

    LAST_DIR="$TEST_ROOT/$name"
    mkdir -p "$LAST_DIR/state"
    : > "$LAST_DIR/docker.calls"
    rm -f "$LAST_DIR/state"/*
    for assignment in "$@"; do
        if [ "$assignment" = MOCK_ACME_PRESENT=true ]; then
            : > "$LAST_DIR/state/acme-present"
        elif [[ "$assignment" == MOCK_ACME_API=* ]]; then
            printf '%s\n' "${assignment#MOCK_ACME_API=}" > "$LAST_DIR/state/acme-api"
        elif [[ "$assignment" == MOCK_LONG_DB_ROWS=* ]]; then
            long_db_rows=${assignment#MOCK_LONG_DB_ROWS=}
        fi
    done
    initialize_application_state "$LAST_DIR"
    if [ "$long_db_rows" -gt 0 ]; then
        initialize_long_database_state "$LAST_DIR" "$long_db_rows"
    fi
    db_password=$(fixture_env_value "$LAST_DIR" MARIADB_PASSWORD)

    set +e
    {
        (
            cd "$LAST_DIR"
            env \
                PATH="$LAST_DIR/bin:/usr/bin:/bin" \
                TMPDIR="$LAST_DIR/state" \
                MOCK_CALLS="$LAST_DIR/docker.calls" \
                MOCK_STATE="$LAST_DIR/state" \
                MOCK_MARIADB_PASSWORD="$db_password" \
                MOCK_RUNNING_NAMES=kvs-php \
                "$@" \
                ./reconfigure.sh
        ) > "$LAST_DIR/output.log" 2>&1
        LAST_STATUS=$?
    } 2>/dev/null
    set -e
}

# Invalid or unsupported Cloudflare settings stop before any Docker call.
for name in cloudflare-invalid cloudflare-multi; do
    create_fixture "$name"
    if [ "$name" = cloudflare-invalid ]; then
        set_env_value "$TEST_ROOT/$name" CLOUDFLARE_ENABLED invalid
    else
        set_env_value "$TEST_ROOT/$name" CLOUDFLARE_ENABLED true
        set_env_value "$TEST_ROOT/$name" MODE multi
    fi
    run_case "$name"
    assert_failure "$name"
    assert_contains "$LAST_DIR/output.log" 'ERROR: CLOUDFLARE_ENABLED' "the setting was not explained"
    assert_eq '' "$(cat "$LAST_DIR/docker.calls")" "invalid Cloudflare settings reached Docker"
done

# R4: DOMAIN decides the webroot mount, the Nginx host and certificate, and
# the MariaDB user and database. Edited in .env, it must be refused before
# anything changes, not half-applied: no recreation, no certificate.
for name in r4-domain-edited r4-domain-edited-php r4-domain-unknown \
    r4-domain-edited-multi; do
    create_fixture "$name"
done
set_env_value "$TEST_ROOT/r4-domain-edited-multi" MODE multi
set_env_value "$TEST_ROOT/r4-domain-edited-multi" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/r4-domain-edited-multi/multi-site/caddy/sites/old.example.org.caddy"
cp "$TEST_ROOT/r4-domain-edited/.env" "$TEST_ROOT/r4-domain-edited.env.before"
run_case r4-domain-edited \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx' \
    MOCK_INITIAL_ENV_nginx=$'DOMAIN=old.example.org\nUSE_WWW=false'
assert_failure "R4: edited DOMAIN"
assert_contains "$LAST_DIR/output.log" \
    'DOMAIN in .env is 7.0.2.example.org, but the running site serves old.example.org' \
    "R4: the domain mismatch was not explained"
assert_contains "$LAST_DIR/output.log" 'setup.sh' \
    "R4: the refusal did not point to setup.sh"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R4: a container was recreated for the edited domain"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh' \
    "R4: a certificate was requested for the edited domain"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb' \
    "R4: the database was queried for the edited domain"
assert_eq "$(<"$TEST_ROOT/r4-domain-edited.env.before")" "$(<"$LAST_DIR/.env")" \
    "R4: the refusal changed .env"

# Nginx is not running: the PHP-FPM container tells the installed domain.
run_case r4-domain-edited-php \
    MOCK_RUNNING_NAMES='kvs-php' \
    MOCK_INITIAL_ENV_php_fpm=$'DOMAIN=old.example.org\nSSL_PROVIDER=letsencrypt'
assert_failure "R4: edited DOMAIN seen from PHP-FPM"
assert_contains "$LAST_DIR/output.log" 'the running site serves old.example.org' \
    "R4: the PHP-FPM domain was not compared"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R4: a container was recreated after the PHP-FPM domain mismatch"

# No running container tells its domain: refuse rather than guess.
run_case r4-domain-unknown \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx' \
    MOCK_INITIAL_ENV_nginx=$'USE_WWW=false' \
    MOCK_INITIAL_ENV_php_fpm=$'SSL_PROVIDER=letsencrypt'
assert_failure "R4: unknown installed domain"
assert_contains "$LAST_DIR/output.log" \
    'Could not tell which domain the running site serves' \
    "R4: an unknown installed domain was not refused"
assert_contains "$LAST_DIR/output.log" \
    'Start the Nginx container of the site (docker compose start nginx), then run reconfigure.sh again. Nothing was changed.' \
    "R4: the refusal did not say how to let the script tell the domain"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R4: a container was recreated without knowing the installed domain"

# Multi mode is refused by the same check, before the application snapshot
# and the Caddy route.
run_case r4-domain-edited-multi \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-caddy' \
    MOCK_INITIAL_ENV_nginx=$'DOMAIN=old.example.org\nMODE=multi'
assert_failure "R4: edited DOMAIN in multi mode"
assert_contains "$LAST_DIR/output.log" 'the running site serves old.example.org' \
    "R4: the multi-mode domain mismatch was not explained"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R4: a container was recreated for the edited multi-mode domain"
assert_not_contains "$LAST_DIR/docker.calls" 'KVS_SNAPSHOT_PATH=' \
    "R4: the application was snapshotted for the edited multi-mode domain"
assert_not_contains "$LAST_DIR/docker.calls" 'caddy reload' \
    "R4: Caddy was reloaded for the edited multi-mode domain"
[ ! -e "$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy" ] ||
    fail "R4: a Caddy route was written for the edited multi-mode domain"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/old.example.org.caddy")" \
    "R4: the installed Caddy route changed"

# --manticore enable and disable run kvs-init with DOMAIN: the site
# directory and the database user of an edited one. They are refused the
# same way, while status, which changes nothing, still runs.
# r4_manticore_case <case> <action> [ASSIGNMENTS...]
r4_manticore_case() {
    local name="$1"
    local action="$2"
    shift 2

    LAST_DIR="$TEST_ROOT/$name"
    mkdir -p "$LAST_DIR/lib" "$LAST_DIR/state"
    : > "$LAST_DIR/docker.calls"
    # shellcheck disable=SC2016
    printf '%s\n' 'manticore_manage() { echo "manticore_manage $1"; }' > \
        "$LAST_DIR/lib/manticore.sh"
    set +e
    (
        cd "$LAST_DIR" &&
            env PATH="$LAST_DIR/bin:/usr/bin:/bin" \
                MOCK_CALLS="$LAST_DIR/docker.calls" MOCK_STATE="$LAST_DIR/state" \
                "$@" ./reconfigure.sh --manticore "$action"
    ) > "$LAST_DIR/output.log" 2>&1
    LAST_STATUS=$?
    set -e
}
for action in enable disable status; do
    create_fixture "r4-manticore-${action}"
    cp "$TEST_ROOT/r4-manticore-${action}/.env" \
        "$TEST_ROOT/r4-manticore-${action}.env.before"
    r4_manticore_case "r4-manticore-${action}" "$action" \
        MOCK_RUNNING_NAMES='kvs-php kvs-nginx' \
        MOCK_INITIAL_ENV_nginx=$'DOMAIN=old.example.org\nUSE_WWW=false'
    if [ "$action" = status ]; then
        assert_success "R4: --manticore status with an edited DOMAIN"
        assert_contains "$LAST_DIR/output.log" 'manticore_manage status' \
            "R4: the status of search did not run with an edited DOMAIN"
        continue
    fi
    assert_failure "R4: --manticore ${action} with an edited DOMAIN"
    assert_contains "$LAST_DIR/output.log" \
        'DOMAIN in .env is 7.0.2.example.org, but the running site serves old.example.org' \
        "R4: --manticore ${action} did not refuse the edited DOMAIN"
    assert_not_contains "$LAST_DIR/output.log" 'manticore_manage' \
        "R4: --manticore ${action} ran for the edited DOMAIN"
    assert_not_contains "$LAST_DIR/docker.calls" 'compose' \
        "R4: --manticore ${action} called Compose for the edited DOMAIN"
    assert_eq "$(<"$TEST_ROOT/r4-manticore-${action}.env.before")" \
        "$(<"$LAST_DIR/.env")" "R4: --manticore ${action} changed .env"
done

# The help says the domain does not change here.
r4_help=$(bash "$ROOT_DIR/docker/reconfigure.sh" --help)
assert_contains <(printf '%s\n' "$r4_help") \
    'a DOMAIN other than the one the running' \
    "R4: --help does not say an edited DOMAIN is refused"

# Reconfiguration must preserve a saved choice and ignore an older shell.
create_fixture cloudflare-enabled
set_env_value "$TEST_ROOT/cloudflare-enabled" CLOUDFLARE_ENABLED true
run_case cloudflare-enabled CLOUDFLARE_ENABLED=invalid
assert_success "saved Cloudflare setting"
assert_contains "$LAST_DIR/.env" 'CLOUDFLARE_ENABLED=true' "Cloudflare choice was lost"
assert_contains "$LAST_DIR/docker.calls" 'compose up -d --force-recreate --no-deps nginx acme' "Nginx was not recreated"

# Public direct TLS, exact SANs, profiles, stopped Nginx/ACME, runtime services,
# plugin safety, persisted port, and the final verified success marker.
create_fixture public-success
set_env_value "$TEST_ROOT/public-success" COMPOSE_PROFILES \
    'dragonfly,direct-tls,dragonfly'
set_env_value "$TEST_ROOT/public-success" HTTPS_PORT '127.0.0.1:18443'
run_case public-success
assert_success "public reconfiguration"
assert_eq 'dragonfly,direct-tls' \
    "$(sed -n 's/^COMPOSE_PROFILES=//p' "$LAST_DIR/.env")" \
    "direct TLS profile synchronization"
assert_count 1 "$LAST_DIR/.env" 'PROJECT_HTTPS_PORT=18443' \
    "persisted HTTPS port"
assert_contains "$LAST_DIR/docker.calls" \
    'docker compose up -d --force-recreate --no-deps nginx acme' \
    "stopped Nginx and ACME were not started"
assert_contains "$LAST_DIR/docker.calls" \
    'acme.sh --issue -d 7.0.2.example.org' \
    "the actual KVS subdomain was not issued"
assert_not_contains "$LAST_DIR/docker.calls" 'www.7.0.2.example.org' \
    "the KVS subdomain unexpectedly received a nested www SAN"
assert_contains "$LAST_DIR/docker.calls" \
    '--accountemail admin@example.com --server letsencrypt' \
    "Let's Encrypt did not receive the selected account and server"
assert_before "$LAST_DIR/docker.calls" 'acme.sh --install-cert' 'kvs-nginx nginx -s reload' \
    "Nginx must reload after the public certificate is installed"
assert_before "$LAST_DIR/docker.calls" 'kvs-nginx nginx -s reload' \
    'kvs-nginx sh /usr/local/lib/kvs-tls/internal-trust.sh publish' \
    "reconfiguration must refresh internal trust after Nginx reloads the issued certificate"
assert_contains "$LAST_DIR/docker.calls" \
    'compose up -d --force-recreate --no-deps php-fpm cron dragonfly' \
    "PHP, cron, and the active cache were not recreated"
assert_contains "$LAST_DIR/docker.calls" '--user 1000:1000' \
    "project files were not updated as the KVS owner"
assert_contains "$LAST_DIR/docker.calls" 'tempnam' \
    "the plugin update did not use a same-directory temporary file"
assert_contains "$LAST_DIR/docker.calls" \
    'PROJECT_URL=https://7.0.2.example.org:18443' \
    "the effective HTTPS port was not propagated to project files"
assert_contains "$LAST_DIR/output.log" '=== Reconfiguration Complete ===' \
    "verified public reconfiguration did not report completion"
assert_contains "$LAST_DIR/state/mariadb.argv" \
    'mariadb-argv exec -i kvs-php sh -c' \
    "MariaDB was not invoked through the stdin wrapper"
assert_not_contains "$LAST_DIR/state/mariadb.argv" '-ptest-password' \
    "the database password appeared in MariaDB process arguments"
assert_not_contains "$LAST_DIR/state/mariadb.argv" 'test-password' \
    "the database password appeared in the captured Docker arguments"
assert_not_contains "$LAST_DIR/state/mariadb.argv" ' -e ' \
    "MariaDB SQL was passed with the legacy -e argument"
assert_not_contains "$LAST_DIR/state/mariadb.argv" \
    'UPDATE ktvs_admin_servers' \
    "an UPDATE statement appeared in MariaDB process arguments"
assert_not_contains "$LAST_DIR/docker.calls" 'test-password' \
    "the database password was written to the mock call log"

# Profile edits must use the effective .env value, preserving the cache when
# adding or removing direct TLS regardless of quoting, comments or export.
for provider in letsencrypt selfsigned; do
    for form in plain double single commented exported reference; do
        name="profiles-${provider}-${form}"
        create_fixture "$name"
        fixture="$TEST_ROOT/$name"
        set_env_value "$fixture" SSL_PROVIDER "$provider"
        profiles=dragonfly
        expected=dragonfly,direct-tls
        if [ "$provider" = selfsigned ]; then
            profiles=dragonfly,direct-tls
            expected=dragonfly
        fi
        sed -i '/^COMPOSE_PROFILES=/d' "$fixture/.env"
        case "$form" in
            plain) printf 'COMPOSE_PROFILES=%s\n' "$profiles" >> "$fixture/.env" ;;
            double) printf 'COMPOSE_PROFILES="%s"\n' "$profiles" >> "$fixture/.env" ;;
            single) printf "COMPOSE_PROFILES='%s'\n" "$profiles" >> "$fixture/.env" ;;
            commented) printf 'COMPOSE_PROFILES=%s # active services\n' "$profiles" >> "$fixture/.env" ;;
            exported) printf 'export COMPOSE_PROFILES=%s\n' "$profiles" >> "$fixture/.env" ;;
            reference)
                # shellcheck disable=SC2016  # Expand the reference when .env is sourced.
                printf 'SAVED_PROFILES=%s\nCOMPOSE_PROFILES=${SAVED_PROFILES}\n' \
                    "$profiles" >> "$fixture/.env"
                ;;
        esac
        run_case "$name" COMPOSE_PROFILES=memcached
        assert_success "$name"
        assert_contains "$LAST_DIR/docker.calls" \
            'docker-text compose up -d --force-recreate --no-deps php-fpm cron dragonfly' \
            "$name lost the configured cache during recreation"
        assert_eq "$expected" \
            "$(bash -c 'source "$1"; printf "%s" "$COMPOSE_PROFILES"' _ "$LAST_DIR/.env")" \
            "$name did not persist the effective profile list"
    done
done

# Several editors save .env without a final newline. The settings the script
# writes back must not be glued to the last line.
create_fixture env-no-final-newline
printf '%s' "$(<"$TEST_ROOT/env-no-final-newline/.env")" > \
    "$TEST_ROOT/env-no-final-newline/.env.edited"
mv "$TEST_ROOT/env-no-final-newline/.env.edited" "$TEST_ROOT/env-no-final-newline/.env"
run_case env-no-final-newline
assert_success ".env without a final newline: $(tail -n 3 "$LAST_DIR/output.log")"
assert_eq single "$(fixture_env_value "$LAST_DIR" MODE)" \
    "the last setting of .env was changed"
assert_eq 443 "$(fixture_env_value "$LAST_DIR" PROJECT_HTTPS_PORT)" \
    "a setting was not written on its own line"
assert_eq '' "$(grep -vE '^[A-Z_]+=' "$LAST_DIR/.env" || true)" \
    "writing .env added a line without a setting"

# An unrelated exported profile must not enable a service absent from .env.
create_fixture profiles-absent
sed -i '/^COMPOSE_PROFILES=/d' "$TEST_ROOT/profiles-absent/.env"
run_case profiles-absent COMPOSE_PROFILES=memcached
assert_success 'absent Compose profiles'
assert_eq direct-tls "$(fixture_env_value "$LAST_DIR" COMPOSE_PROFILES)" \
    'profiles absent from .env inherited a shell profile'
assert_not_contains "$LAST_DIR/docker.calls" '--no-deps php-fpm cron memcached' \
    'an inherited cache profile was recreated'

# If profiles cannot be persisted, keep ACME and the application untouched.
for provider in letsencrypt selfsigned; do
    name="profiles-write-failure-${provider}"
    create_fixture "$name"
    fixture="$TEST_ROOT/$name"
    set_env_value "$fixture" SSL_PROVIDER "$provider"
    set_env_value "$fixture" COMPOSE_PROFILES dragonfly,direct-tls
    before_env=$(sha256sum "$fixture/.env")
    cat > "$fixture/bin/mktemp" <<'EOF'
#!/bin/bash
echo 'mktemp: cannot create .env temporary file' >&2
exit 73
EOF
    chmod +x "$fixture/bin/mktemp"
    run_case "$name" MOCK_ACME_PRESENT=true
    assert_failure "$name"
    assert_eq "$before_env" "$(sha256sum "$fixture/.env")" \
        "$name changed the persisted configuration"
    assert_not_contains "$LAST_DIR/docker.calls" 'docker-text stop ' \
        "$name stopped a container after the profile write failed"
    assert_not_contains "$LAST_DIR/docker.calls" 'docker-text rm ' \
        "$name removed a container after the profile write failed"
    assert_not_contains "$LAST_DIR/docker.calls" 'compose up ' \
        "$name recreated services after the profile write failed"
    assert_not_contains "$LAST_DIR/docker.calls" 'docker-text exec ' \
        "$name reached the application after the profile write failed"
    assert_not_contains "$LAST_DIR/output.log" '=== Reconfiguration Complete ===' \
        "$name reported successful reconfiguration"
done

# The table prefix of the site comes from .env: with another prefix the
# same statements run against that prefix (the mock only recognizes the
# prefix it is told), and a prefix that is not an identifier stops the run
# before anything is touched.
create_fixture prefix-kvs7
set_env_value "$TEST_ROOT/prefix-kvs7" COMPOSE_PROFILES \
    'dragonfly,direct-tls,dragonfly'
set_env_value "$TEST_ROOT/prefix-kvs7" HTTPS_PORT '127.0.0.1:18443'
printf 'TABLES_PREFIX=kvs7_\n' >> "$TEST_ROOT/prefix-kvs7/.env"
run_case prefix-kvs7 MOCK_TABLES_PREFIX=kvs7_
assert_success "reconfiguration of a site with the kvs7_ table prefix"
prefixed_queries=$(grep -c '^mariadb-query' "$LAST_DIR/docker.calls" || true)
default_queries=$(grep -c '^mariadb-query' "$TEST_ROOT/public-success/docker.calls" || true)
assert_gt 0 "$prefixed_queries" "no statement reached the database with the kvs7_ prefix"
assert_eq "$default_queries" "$prefixed_queries" \
    "the kvs7_ prefix changed the statements sent to the database"
create_fixture prefix-invalid
printf 'TABLES_PREFIX=kt-vs\n' >> "$TEST_ROOT/prefix-invalid/.env"
run_case prefix-invalid
assert_failure "reconfiguration with a table prefix that is not an identifier"
assert_contains "$LAST_DIR/output.log" \
    'TABLES_PREFIX in .env must be 1 to 32 identifier characters' \
    "the invalid prefix was not explained"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb-query' \
    "an invalid prefix still reached the database"

# Atomic .env replacement must not depend on append permission on the old
# inode. This reproduces the former partial-write path with a mode-0444 file.
create_fixture readonly-env
chmod 0444 "$TEST_ROOT/readonly-env/.env"
run_case readonly-env
assert_success "atomic persistence over a read-only .env inode"
assert_eq 'dragonfly,direct-tls' \
    "$(sed -n 's/^COMPOSE_PROFILES=//p' "$LAST_DIR/.env")" \
    "profile persistence over a read-only .env inode"
assert_eq 600 "$(stat -c '%a' "$LAST_DIR/.env")" \
    "atomically replaced .env permissions"
assert_not_contains "$LAST_DIR/output.log" 'Permission denied' \
    "atomic .env persistence emitted a permission failure"

# Apex domains intentionally receive both requested SANs.
create_fixture apex-sans
set_env_value "$TEST_ROOT/apex-sans" DOMAIN example.com
run_case apex-sans
assert_success "apex public reconfiguration"
assert_contains "$LAST_DIR/docker.calls" \
    'acme.sh --issue -d example.com --webroot /var/www/_letsencrypt --keylength ec-384 --accountemail admin@example.com -d www.example.com --server letsencrypt' \
    "the apex issuance did not request the exact domain and www SANs"

# ZeroSSL is explicit, receives the email, and a provider transition is forced.
create_fixture zerossl-transition
set_env_value "$TEST_ROOT/zerossl-transition" SSL_PROVIDER zerossl
run_case zerossl-transition \
    MOCK_ACME_API=https://acme-v02.api.letsencrypt.org/directory
assert_success "ZeroSSL provider transition"
assert_contains "$LAST_DIR/docker.calls" \
    '--accountemail admin@example.com --server zerossl --force' \
    "a Let's Encrypt to ZeroSSL transition was not forced explicitly"

# acme.sh can persist the requested Le_API before a forced issuance fails.
# The next run must trust the installed certificate issuer instead of that
# partially mutated state and must never report the stale certificate as valid.
create_fixture zerossl-partial-mutation
set_env_value "$TEST_ROOT/zerossl-partial-mutation" SSL_PROVIDER zerossl
run_case zerossl-partial-mutation \
    MOCK_ACME_API=https://acme-v02.api.letsencrypt.org/directory \
    MOCK_CERT_RESULTS=1 \
    MOCK_ISSUE_STATUS=61 \
    MOCK_MUTATE_ACME_API_ON_FAILURE=true \
    'MOCK_ISSUE_OUTPUT=forced provider transition failed'
assert_failure "forced provider transition failure"
assert_eq 'https://acme.zerossl.com/v2/DV90' \
    "$(<"$LAST_DIR/state/acme-api")" \
    "the ACME mutation fixture did not reproduce the partial Le_API write"

run_case zerossl-partial-mutation \
    MOCK_ACME_API=https://acme.zerossl.com/v2/DV90 \
    MOCK_CERT_RESULTS=1,1 \
    MOCK_ISSUE_STATUS=2 \
    'MOCK_ISSUE_OUTPUT=Domains not changed. Skipping. Next renewal time is later.'
assert_failure "stale Let's Encrypt certificate after a partial ZeroSSL transition"
assert_contains "$LAST_DIR/docker.calls" '--server zerossl --force' \
    "an issuer mismatch did not force the retry despite a matching Le_API"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "a stale certificate from the wrong provider reported success"

# ACME renewal skips are accepted only for the exact status and markers.
# A certificate the script could not look at is not a missing one: forcing an
# issuance on every retry would use up the limits of the authority.
create_fixture nginx-restarting
run_case nginx-restarting MOCK_NGINX_RESTARTING=true \
    MOCK_ACME_API='https://acme-v02.api.letsencrypt.org/directory'
assert_failure "Nginx that keeps restarting"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh --issue' \
    "a certificate was requested although Nginx could not be checked"
assert_contains "$LAST_DIR/output.log" 'docker logs kvs-nginx' \
    "the Nginx failure was not explained"

create_fixture acme-skip
run_case acme-skip \
    MOCK_ACME_API=https://acme-v02.api.letsencrypt.org/directory \
    MOCK_ISSUE_STATUS=2 \
    'MOCK_ISSUE_OUTPUT=Domains not changed. Skipping. Next renewal time is later.'
assert_success "valid ACME renewal skip"
assert_contains "$LAST_DIR/docker.calls" 'acme.sh --install-cert' \
    "an existing skipped certificate was not reinstalled"

create_fixture acme-bad-skip
run_case acme-bad-skip \
    MOCK_ACME_API=https://acme-v02.api.letsencrypt.org/directory \
    MOCK_ISSUE_STATUS=2 \
    'MOCK_ISSUE_OUTPUT=Domains not changed.'
assert_failure "ACME status 2 without both skip markers"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh --install-cert' \
    "installation ran after an ambiguous ACME status 2"

create_fixture acme-other-failure
run_case acme-other-failure \
    MOCK_ACME_API=https://acme-v02.api.letsencrypt.org/directory \
    MOCK_ISSUE_STATUS=42 \
    'MOCK_ISSUE_OUTPUT=Domains not changed. Skipping.'
assert_failure "non-skip ACME status"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh --install-cert' \
    "installation ran after a certificate issuance failure"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb-query tls-skip-0' \
    "strict SSL was persisted after a certificate issuance failure"

# Every public certificate stage must fail closed.
create_fixture install-failure
run_case install-failure MOCK_INSTALL_STATUS=43
assert_failure "certificate installation failure"
assert_not_contains "$LAST_DIR/docker.calls" 'KVS_CERT_PROVIDER=public' \
    "certificate validation ran after installation failed"

create_fixture validation-failure
run_case validation-failure MOCK_CERT_RESULTS=44
assert_failure "public certificate validation failure"
assert_not_contains "$LAST_DIR/docker.calls" 'kvs-nginx nginx -t' \
    "Nginx tested an invalid public certificate"

create_fixture nginx-test-failure
run_case nginx-test-failure MOCK_NGINX_TEST_RESULTS=45
assert_failure "Nginx certificate configuration test failure"
assert_not_contains "$LAST_DIR/docker.calls" 'kvs-nginx nginx -s reload' \
    "Nginx reloaded after rejecting the installed certificate"

create_fixture nginx-reload-failure
run_case nginx-reload-failure MOCK_NGINX_RELOAD_RESULTS=46
assert_failure "Nginx certificate reload failure"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb-query tls-skip-0' \
    "strict SSL was persisted after Nginx reload failed"

create_fixture compose-failure
run_case compose-failure MOCK_COMPOSE_STATUS=47
assert_failure "Nginx and ACME compose failure"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh --issue' \
    "certificate issuance ran when Nginx and ACME did not start"

# A self-signed transition removes ACME and regenerates an exact SAN cert.
create_fixture selfsigned
set_env_value "$TEST_ROOT/selfsigned" SSL_PROVIDER selfsigned
set_env_value "$TEST_ROOT/selfsigned" COMPOSE_PROFILES \
    'dragonfly,direct-tls,direct-tls'
run_case selfsigned MOCK_ACME_PRESENT=true MOCK_CERT_RESULTS=0
assert_success "self-signed transition"
assert_eq dragonfly "$(sed -n 's/^COMPOSE_PROFILES=//p' "$LAST_DIR/.env")" \
    "direct TLS profile removal"
assert_contains "$LAST_DIR/docker.calls" 'docker stop kvs-acme' \
    "the ACME container was not stopped"
assert_contains "$LAST_DIR/docker.calls" 'docker rm kvs-acme' \
    "the ACME container was not removed"
assert_contains "$LAST_DIR/docker.calls" \
    'KVS_CERT_SAN=DNS:7.0.2.example.org' \
    "the self-signed certificate did not receive the exact SAN"
assert_not_contains "$LAST_DIR/docker.calls" \
    'KVS_CERT_SAN=DNS:7.0.2.example.org,DNS:www.7.0.2.example.org' \
    "the self-signed subdomain received an unwanted www SAN"
assert_contains "$LAST_DIR/docker.calls" 'mariadb-query tls-skip-0' \
    "self-signed TLS did not enable certificate verification"
assert_contains "$LAST_DIR/docker.calls" 'kvs-cron php -r' \
    "cron TLS trust was not checked"

create_fixture selfsigned-staging-failure
set_env_value "$TEST_ROOT/selfsigned-staging-failure" SSL_PROVIDER selfsigned
run_case selfsigned-staging-failure MOCK_GENERATE_STATUS=1
assert_failure "staging must finish before nginx starts"
assert_not_contains "$LAST_DIR/docker.calls" 'docker compose up -d --force-recreate --no-deps nginx' \
    "nginx could replace the existing files after staging failed"

create_fixture selfsigned-untrusted
set_env_value "$TEST_ROOT/selfsigned-untrusted" SSL_PROVIDER selfsigned
run_case selfsigned-untrusted MOCK_TLS_VERIFY_STATUS=60
assert_failure "self-signed trust failure"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb-query tls-skip-0' \
    "strict storage checks were persisted before internal trust worked"

create_fixture selfsigned-publish-failure
set_env_value "$TEST_ROOT/selfsigned-publish-failure" SSL_PROVIDER selfsigned
run_case selfsigned-publish-failure MOCK_TLS_PUBLISH_STATUS=1
assert_failure "self-signed trust publication failure"
assert_not_contains "$LAST_DIR/docker.calls" 'mariadb-query tls-skip-0' \
    "strict storage checks were persisted after publication failed"

create_fixture acme-stop-failure
set_env_value "$TEST_ROOT/acme-stop-failure" SSL_PROVIDER selfsigned
set_env_value "$TEST_ROOT/acme-stop-failure" COMPOSE_PROFILES direct-tls
run_case acme-stop-failure MOCK_ACME_PRESENT=true MOCK_STOP_STATUS=48
assert_failure "ACME stop failure"
assert_not_contains "$LAST_DIR/docker.calls" 'docker rm kvs-acme' \
    "ACME removal ran after stop failed"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "ACME stop failure reported success"

create_fixture acme-remove-failure
set_env_value "$TEST_ROOT/acme-remove-failure" SSL_PROVIDER selfsigned
run_case acme-remove-failure MOCK_ACME_PRESENT=true MOCK_RM_STATUS=49
assert_failure "ACME removal failure"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "ACME removal failure reported success"

create_fixture acme-inspect-failure
set_env_value "$TEST_ROOT/acme-inspect-failure" SSL_PROVIDER selfsigned
run_case acme-inspect-failure MOCK_PS_ALL_STATUS=50
assert_failure "ACME inspection failure"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "reconfiguration continued after ACME inspection failed"

create_fixture running-inspect-failure
run_case running-inspect-failure MOCK_PS_STATUS=51
assert_failure "running container inspection failure"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "reconfiguration continued after running container inspection failed"

# Runtime recreation and the mandatory post-PHP Nginx reload fail closed.
create_fixture runtime-failure
run_case runtime-failure MOCK_RUNTIME_STATUS=52
assert_failure "application service recreation failure"
assert_not_contains "$LAST_DIR/output.log" 'Configuring server URLs' \
    "URL updates ran after PHP recreation failed"

create_fixture backend-reload-failure
run_case backend-reload-failure MOCK_NGINX_RELOAD_RESULTS=0,53
assert_failure "post-PHP Nginx reload failure"
assert_not_contains "$LAST_DIR/output.log" 'Configuring server URLs' \
    "URL updates ran after the post-PHP reload failed"

# setup.php and plugin updates are owner-scoped, verified, and fail closed.
create_fixture setup-verify-failure
run_case setup-verify-failure MOCK_SETUP_VERIFY_STATUS=54
assert_failure "setup.php verification failure"
assert_not_contains "$LAST_DIR/docker.calls" '/plugins/external_search/' \
    "the plugin update ran after setup.php verification failed"

create_fixture plugin-failure
run_case plugin-failure MOCK_PLUGIN_STATUS=55
assert_failure "plugin update failure"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "plugin update failure reported success"

# The final database counters, query, and banner are a verified transaction.
create_fixture database-mismatch
run_case database-mismatch MOCK_SSL_MISMATCH_COUNT=1
assert_failure "database state mismatch"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "a database mismatch reported success"

# A MariaDB 10.x volume kept from an earlier install serves no TLS.
create_fixture database-without-tls
run_case database-without-tls MOCK_DB_WITHOUT_TLS=true
assert_success "database without TLS: $(tail -n 2 "$LAST_DIR/output.log")"

# The init accepts either quote and spaces in the setup.php of an imported
# site and keeps the spaces: the project URL must still be found and updated.
create_fixture setup-php-forms
mkdir -p "$TEST_ROOT/setup-php-forms/site/admin/include"
setup_php="$TEST_ROOT/setup-php-forms/site/admin/include/setup.php"
for assignment in \
    "\$config['project_url']=\"https://old.example.org\";" \
    "\$config['project_url'] = \"https://old.example.org\";" \
    "\$config[\"project_url\"]	= 'https://old.example.org' ;"; do
    printf '%s\n' '<?php' "\$config['project_title'] = 'Site';" "$assignment" \
        "\$config['project_url_scheme'] = 'https';" > "$setup_php"
    run_case setup-php-forms MOCK_SITE_ROOT="$TEST_ROOT/setup-php-forms/site"
    assert_success "setup.php line ${assignment}: $(tail -n 2 "$LAST_DIR/output.log")"
    # shellcheck disable=SC2016  # The dollar sign is part of the PHP text.
    assert_eq 'https://7.0.2.example.org|Site|https' \
        "$(php -r 'require $argv[1]; echo implode("|", [$config["project_url"], $config["project_title"], $config["project_url_scheme"]]);' "$setup_php")" \
        "setup.php line ${assignment} was not updated alone"
done
# A value the script cannot rewrite is refused and left as it is.
printf '%s\n' '<?php' "\$config['project_url'] = getenv('SITE_URL');" > "$setup_php"
cp "$setup_php" "$TEST_ROOT/setup-php-computed"
run_case setup-php-forms MOCK_SITE_ROOT="$TEST_ROOT/setup-php-forms/site"
assert_failure "computed project_url"
assert_eq "$(<"$TEST_ROOT/setup-php-computed")" "$(<"$setup_php")" \
    "a computed project_url was changed"

# An imported site may keep all its storage on other hosts (a CDN, a separate
# storage server), which the init accepts: no storage URL names this site.
create_fixture external-storage
run_case external-storage MOCK_MATCHING_COUNT=0 MOCK_STALE_COUNT=0 \
    MOCK_SSL_MISMATCH_COUNT=0 MOCK_EXTERNAL_COUNT=2
assert_success "storage on external hosts only: $(tail -n 3 "$LAST_DIR/output.log")"
assert_contains "$LAST_DIR/output.log" \
    'Storage servers use external hosts (2), their URLs are left as they are' \
    "the external storage was not reported"
create_fixture external-storage-multi
set_env_value "$TEST_ROOT/external-storage-multi" MODE multi
set_env_value "$TEST_ROOT/external-storage-multi" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case external-storage-multi MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_MATCHING_COUNT=0 MOCK_STALE_COUNT=0 MOCK_SSL_MISMATCH_COUNT=0 \
    MOCK_EXTERNAL_COUNT=1
assert_success "storage on external hosts only in multi mode: $(tail -n 3 "$LAST_DIR/output.log")"
# Neither this site's canonical URL nor an external host: still a mismatch.
create_fixture unmatched-storage
run_case unmatched-storage MOCK_MATCHING_COUNT=0 MOCK_STALE_COUNT=0 \
    MOCK_SSL_MISMATCH_COUNT=0 MOCK_EXTERNAL_COUNT=0
assert_failure "storage URLs that match neither this site nor an external host"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "unmatched storage URLs reported success"

create_fixture empty-database-counters
run_case empty-database-counters \
    MOCK_EMPTY_STALE_COUNT=true \
    MOCK_EMPTY_SSL_MISMATCH_COUNT=true
assert_failure "empty database verification counters"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "empty database counters reported success"
assert_contains "$LAST_DIR/output.log" \
    'Database verification returned invalid counters' \
    "empty database counters did not produce an explicit validation error"

create_fixture final-query-failure
run_case final-query-failure MOCK_FINAL_QUERY_STATUS=56
assert_failure "final database query failure"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "the completion banner preceded a failing final query"

# Multi-site changes are delayed until every prior check passes. A final Caddy
# failure restores the route, reservation, database, setup.php, and plugin to
# their exact pre-run snapshots.
create_fixture caddy-internal
set_env_value "$TEST_ROOT/caddy-internal" MODE multi
set_env_value "$TEST_ROOT/caddy-internal" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
set_env_value "$TEST_ROOT/caddy-internal" SSL_PROVIDER selfsigned
set_env_value "$TEST_ROOT/caddy-internal" USE_WWW true
set_env_value "$TEST_ROOT/caddy-internal" COMPOSE_PROFILES \
    'dragonfly,direct-tls'
run_case caddy-internal MOCK_RUNNING_NAMES='kvs-php kvs-caddy'
assert_success "multi-site internal TLS transition"
assert_contains "$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy" \
    'tls=internal www=true' \
    "Caddy did not receive internal TLS and USE_WWW=true"
assert_eq dragonfly "$(sed -n 's/^COMPOSE_PROFILES=//p' "$LAST_DIR/.env")" \
    "multi-site direct TLS profile removal"
assert_count 1 "$LAST_DIR/docker.calls" 'caddy-reload force=true' \
    "successful Caddy route activation was not forced"
assert_not_contains "$LAST_DIR/docker.calls" 'caddy-reload force=false' \
    "successful Caddy route activation used an unforced reload"

# Use the real route manager for the contact checks and the transaction.
for scenario in stale replacement good internal secondary dev-mailbox reserved-mailbox; do
    name=caddy-contact-$scenario
    create_fixture "$name"
    fixture=$TEST_ROOT/$name
    set_env_value "$fixture" MODE multi
    set_env_value "$fixture" EMAIL ops@sub.example.com
    set_env_value "$fixture" COMPOSE_FILE docker-compose.yml:docker-compose.multi.yml
    mkdir -p "$fixture/lib"
    cp "$ROOT_DIR/docker/lib/host-validation.sh" "$fixture/lib/"
    cp "$ROOT_DIR/docker/multi-site/site-manager.sh" "$fixture/multi-site/"
    domain=7.0.2.example.org
    route=$fixture/multi-site/caddy/sites/$domain.caddy
    live=admin@example.com
    next=$live
    case $scenario in
        good) live=ops@sub.example.com; next=$live ;;
        replacement) live=ops@sub.example.com ;;
        dev-mailbox) set_env_value "$fixture" EMAIL dev@localhost.local ;;
        reserved-mailbox)
            set_env_value "$fixture" EMAIL ops@example.org
            live=ops@sub.example.com; next=$live ;;
        internal|secondary) set_env_value "$fixture" SSL_PROVIDER selfsigned ;;
    esac
    if [[ $scenario == internal || $scenario == secondary ]]; then
        "$fixture/multi-site/site-manager.sh" primary-config "$domain" kvs public false >/dev/null
    else
        "$fixture/multi-site/site-manager.sh" primary-config "$domain" kvs internal false >/dev/null
    fi
    if [[ $scenario == secondary ]]; then
        printf 'secondary.example {\n    respond ok\n}\n' > "$fixture/multi-site/caddy/sites/secondary.caddy"
    fi
    if [[ $scenario == *-mailbox ]]; then
        # The current internal route allows caddy-start to keep its example
        # contact. Telling the operator to run it here would loop on retry.
        "$fixture/multi-site/site-manager.sh" caddy-acme-check >/dev/null
    fi
    contact_snapshot=$(sha256sum "$fixture/.env" "$route" "$fixture/multi-site/sites/.primary.env")
    run_case "$name" MOCK_RUNNING_NAMES='kvs-php kvs-caddy' MOCK_LIVE_CONTACT="$live" MOCK_NEXT_CONTACT="$next"
    case $scenario in
        good|internal)
            assert_success "$name"
            assert_contains "$LAST_DIR/docker.calls" 'caddy-reload force=true' "$name reload" ;;
        *)
            assert_failure "$name"
            if [[ $scenario == *-mailbox ]]; then
                assert_contains "$LAST_DIR/output.log" "Set a valid EMAIL in $fixture/.env" "$name editable contact"
                assert_not_contains "$LAST_DIR/output.log" 'caddy-start' "$name circular recovery hint"
            else
                assert_contains "$LAST_DIR/output.log" \
                    'The running Caddy still uses the example contact. Run site-manager.sh caddy-start, then retry.' "$name diagnostic"
            fi
            assert_not_contains "$LAST_DIR/docker.calls" 'caddy-reload force=true' "$name refused reload"
            if [[ $scenario != replacement ]]; then
                assert_eq "$contact_snapshot" "$(sha256sum "$fixture/.env" "$route" "$fixture/multi-site/sites/.primary.env")" "$name preserved files"
                assert_not_contains "$LAST_DIR/docker.calls" 'compose up ' "$name preserved runtime"
                assert_not_contains "$LAST_DIR/docker.calls" 'UPDATE ' "$name preserved application"
            fi ;;
    esac
done

# Recreating an upstream can change its Docker IP without changing one byte of
# Caddy route text. The unchanged route must still receive a forced reload.
create_fixture caddy-unchanged-route
set_env_value "$TEST_ROOT/caddy-unchanged-route" MODE multi
set_env_value "$TEST_ROOT/caddy-unchanged-route" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' \
    'domain=7.0.2.example.org prefix=kvs tls=public www=false' > \
    "$TEST_ROOT/caddy-unchanged-route/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' 'DOMAIN=7.0.2.example.org' 'SITE_PREFIX=kvs' > \
    "$TEST_ROOT/caddy-unchanged-route/multi-site/sites/.primary.env"
unchanged_route_hash=$(sha256sum \
    "$TEST_ROOT/caddy-unchanged-route/multi-site/caddy/sites/7.0.2.example.org.caddy")
run_case caddy-unchanged-route MOCK_RUNNING_NAMES='kvs-php kvs-caddy'
assert_success "unchanged Caddy route with a recreated upstream"
assert_eq "$unchanged_route_hash" \
    "$(sha256sum "$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "unchanged-route fixture unexpectedly changed its route text"
assert_contains "$LAST_DIR/docker.calls" \
    'compose up -d --force-recreate --no-deps php-fpm cron dragonfly' \
    "unchanged-route fixture did not recreate the application upstream"
assert_count 1 "$LAST_DIR/docker.calls" 'caddy-reload force=true' \
    "unchanged route did not force Caddy upstream reprovisioning"
assert_before "$LAST_DIR/docker.calls" \
    'compose up -d --force-recreate --no-deps php-fpm cron dragonfly' \
    'caddy-reload force=true' \
    "Caddy reloaded before the upstream was recreated"

# The armed EXIT trap compensates failures before Caddy activation. Rolling
# post-mutation snapshots let it restore even commands that changed state and
# then returned an error.
create_fixture multi-runtime-rollback
set_env_value "$TEST_ROOT/multi-runtime-rollback" MODE multi
set_env_value "$TEST_ROOT/multi-runtime-rollback" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
set_env_value "$TEST_ROOT/multi-runtime-rollback" SSL_PROVIDER selfsigned
# The recreation of the application services fails; the one the rollback
# makes to give them back their previous environment succeeds.
run_case multi-runtime-rollback \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_RUNTIME_STATUS=52,0
assert_failure "multi-site runtime failure rollback"
assert_count 2 "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps php-fpm' \
    "runtime failure rollback did not create php-fpm again"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "runtime failure did not restore the database"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "runtime failure did not preserve setup.php"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "runtime failure did not preserve plugin data"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "runtime failure did not trigger the armed rollback trap"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran after a runtime failure"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "multi-site runtime failure reported success"

# The locked query returns its snapshot before UNLOCK. A mutation injected
# immediately afterwards must be detected by the second snapshot and preserved
# instead of being mistaken for state owned by this reconfiguration.
create_fixture multi-database-after-unlock-conflict
set_env_value "$TEST_ROOT/multi-database-after-unlock-conflict" MODE multi
set_env_value "$TEST_ROOT/multi-database-after-unlock-conflict" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
set_env_value "$TEST_ROOT/multi-database-after-unlock-conflict" SSL_PROVIDER \
    selfsigned
run_case multi-database-after-unlock-conflict \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_DB_MUTATION_AFTER_UNLOCK=true
assert_failure "database mutation after UNLOCK"
assert_eq "$(<"$LAST_DIR/state/db-conflict")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "post-UNLOCK database mutation was overwritten"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "post-UNLOCK conflict changed setup.php"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "post-UNLOCK conflict changed plugin data"
assert_contains "$LAST_DIR/docker.calls" 'database-mutation-after-unlock' \
    "post-UNLOCK mutation was not injected"
assert_contains "$LAST_DIR/output.log" \
    'Database state changed concurrently after update' \
    "post-UNLOCK mutation was not detected"
assert_contains "$LAST_DIR/output.log" \
    'Application state changed concurrently; rollback was not attempted' \
    "post-UNLOCK mutation did not block rollback"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback ran after a post-UNLOCK mutation"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file rollback ran after a post-UNLOCK mutation"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran after a post-UNLOCK mutation"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "post-UNLOCK database conflict reported success"

create_fixture multi-setup-guarded-failure
set_env_value "$TEST_ROOT/multi-setup-guarded-failure" MODE multi
set_env_value "$TEST_ROOT/multi-setup-guarded-failure" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case multi-setup-guarded-failure \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_SETUP_WRITE_STATUS=54
assert_failure "multi-site guarded setup.php failure rollback"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "setup.php failure did not restore the database"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "guarded setup.php failure changed the file"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "setup.php failure did not preserve plugin data"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "guarded setup.php failure did not trigger rollback"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran after setup.php failed"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "multi-site setup.php failure reported success"

create_fixture multi-plugin-guarded-failure
set_env_value "$TEST_ROOT/multi-plugin-guarded-failure" MODE multi
set_env_value "$TEST_ROOT/multi-plugin-guarded-failure" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case multi-plugin-guarded-failure \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_PLUGIN_STATUS=55
assert_failure "multi-site guarded plugin failure rollback"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "plugin failure did not restore the database"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "plugin failure did not restore setup.php"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "guarded plugin failure changed plugin data"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "guarded plugin failure did not trigger rollback"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran after plugin data failed"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "multi-site plugin failure reported success"

# Reproduce the former capture/write race inside the guarded setup update. A
# concurrent mutation immediately before the compare-and-swap must be rejected,
# preserved exactly, and must block rollback of all application components.
create_fixture multi-setup-cas-conflict
set_env_value "$TEST_ROOT/multi-setup-cas-conflict" MODE multi
set_env_value "$TEST_ROOT/multi-setup-cas-conflict" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case multi-setup-cas-conflict \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_SETUP_CONCURRENT_BEFORE_GUARD=true
assert_failure "guarded setup.php compare-and-swap conflict"
assert_eq "$(<"$LAST_DIR/state/db-after")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "setup.php CAS conflict unexpectedly rolled back the database"
assert_eq "$(<"$LAST_DIR/state/setup-conflict")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "concurrent setup.php mutation was overwritten"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "setup.php CAS conflict changed plugin data"
assert_contains "$LAST_DIR/docker.calls" \
    'guarded-file-concurrent kind=setup' \
    "setup.php CAS mutation was not injected"
assert_contains "$LAST_DIR/output.log" \
    'Failed to update the KVS project URL' \
    "setup.php CAS conflict was not rejected"
assert_contains "$LAST_DIR/output.log" \
    'Application state changed concurrently; rollback was not attempted' \
    "setup.php CAS conflict did not block rollback"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback ran after a setup.php CAS conflict"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file rollback ran after a setup.php CAS conflict"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran after a setup.php CAS conflict"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "setup.php CAS conflict reported success"

# Once Caddy has accepted and reloaded the new route, failure to delete the
# rollback directory is only a cleanup warning. The committed route and the
# matching application state must remain active.
create_fixture caddy-backup-cleanup-warning
set_env_value "$TEST_ROOT/caddy-backup-cleanup-warning" MODE multi
set_env_value "$TEST_ROOT/caddy-backup-cleanup-warning" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-backup-cleanup-warning/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-backup-cleanup-warning/multi-site/sites/.primary.env"
run_case caddy-backup-cleanup-warning \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_BACKUP_RM_STATUS=60
assert_success "Caddy backup cleanup warning"
assert_contains "$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy" \
    'tls=public www=false' \
    "the accepted Caddy route was rolled back after cleanup failed"
assert_eq "$(<"$LAST_DIR/state/db-after")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "database state was rolled back after Caddy committed the route"
assert_eq "$(<"$LAST_DIR/state/setup-after")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "setup.php was rolled back after Caddy committed the route"
assert_eq "$(<"$LAST_DIR/state/plugin-after")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "plugin data was rolled back after Caddy committed the route"
assert_contains "$LAST_DIR/output.log" \
    'WARNING: Caddy was updated, but' \
    "Caddy backup cleanup failure did not emit a warning"
assert_contains "$LAST_DIR/output.log" '=== Reconfiguration Complete ===' \
    "committed Caddy route with a cleanup warning did not report success"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback ran after Caddy had committed the route"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file rollback ran after Caddy had committed the route"

create_fixture caddy-validation-rollback
set_env_value "$TEST_ROOT/caddy-validation-rollback" MODE multi
set_env_value "$TEST_ROOT/caddy-validation-rollback" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-validation-rollback/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-validation-rollback/multi-site/sites/.primary.env"
run_case caddy-validation-rollback \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0
assert_failure "Caddy validation failure"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "Caddy route rollback"
assert_eq old-reservation \
    "$(<"$LAST_DIR/multi-site/sites/.primary.env")" \
    "Caddy reservation rollback"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "database rollback after final Caddy validation failure"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "setup.php rollback after final Caddy validation failure"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "plugin rollback after final Caddy validation failure"
assert_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback was not attempted after the final Caddy failure"
assert_count 2 "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "both application files were not rolled back"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "successful application rollback was not confirmed"
assert_before "$LAST_DIR/docker.calls" 'caddy-reload count=1 status=0' \
    'file-rollback-attempt' \
    "application rollback ran before the old Caddy route was reloaded"
assert_count 1 "$LAST_DIR/docker.calls" 'caddy-reload force=true' \
    "restored Caddy route was not force-reloaded"
assert_not_contains "$LAST_DIR/docker.calls" 'caddy-reload force=false' \
    "Caddy restoration used an unforced reload"
assert_contains "$LAST_DIR/docker.calls" \
    'site-manager primary-config 7.0.2.example.org kvs public false' \
    "Caddy did not receive public TLS and USE_WWW=false"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "Caddy validation failure reported success"

# R3: Nginx, PHP-FPM, cron and the cache are recreated from the edited .env
# before the commit point. A later failure must create them again with the
# environment they ran with before, not only restore Caddy and the database:
# with USE_WWW edited from true to false, the old route sends www to an Nginx
# that would now answer it 444.
r3_compose_file() {
    cat > "$1/docker-compose.yml" <<'EOF'
services:
  nginx:
    environment:
      - DOMAIN=${DOMAIN}
      - MODE=${MODE:-single}
      - USE_WWW=${USE_WWW:-false}
      - SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
  php-fpm:
    environment:
      - DOMAIN=${DOMAIN}
      - SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
EOF
}
r3_old_nginx_env=$'DOMAIN=7.0.2.example.org\nMODE=multi\nUSE_WWW=true\nSSL_PROVIDER=none\nNGINX_VERSION=1.29.0'
for name in r3-restore-environment r3-restore-environment-failure \
    r3-restore-environment-mismatch; do
    create_fixture "$name"
    set_env_value "$TEST_ROOT/$name" MODE multi
    set_env_value "$TEST_ROOT/$name" COMPOSE_FILE \
        'docker-compose.yml:docker-compose.multi.yml'
    r3_compose_file "$TEST_ROOT/$name"
    printf '%s\n' old-route > \
        "$TEST_ROOT/$name/multi-site/caddy/sites/7.0.2.example.org.caddy"
    printf '%s\n' old-reservation > \
        "$TEST_ROOT/$name/multi-site/sites/.primary.env"
done
run_case r3-restore-environment \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0
assert_failure "R3: Caddy validation failure after the recreation"
assert_contains "$LAST_DIR/state/env-nginx" 'USE_WWW=true' \
    "R3: Nginx kept the edited USE_WWW after the rollback"
# The forward recreations run the same commands: only the lines after the
# failing validation are the rollback's.
r3_failure='caddy-validate count=2 status=57'
assert_line_after "$LAST_DIR/docker.calls" "$r3_failure" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: the rollback did not create Nginx again"
assert_before "$LAST_DIR/docker.calls" "$r3_failure" \
    'compose-environment nginx DOMAIN=7.0.2.example.org USE_WWW=true' \
    "R3: Nginx did not get its previous USE_WWW back after the failure"
assert_lines_ordered_after "$LAST_DIR/docker.calls" "$r3_failure" \
    'docker-text compose up -d --force-recreate --no-deps php-fpm' \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: Nginx was created again before the application services it resolves"
for r3_service in php-fpm cron dragonfly; do
    assert_line_after "$LAST_DIR/docker.calls" "$r3_failure" \
        "docker-text compose up -d --force-recreate --no-deps ${r3_service}" \
        "R3: the rollback did not create ${r3_service} again"
done
assert_not_contains "$LAST_DIR/docker.calls" 'compose-saw-image-variable' \
    "R3: a variable of the image, not of the Compose file, was passed back"
assert_contains "$LAST_DIR/output.log" \
    'Recreated with the configuration they ran with: kvs-php, kvs-cron, kvs-dragonfly, kvs-nginx' \
    "R3: the restored containers were not named"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "R3: a complete rollback was not confirmed"

# The Nginx recreation of the rollback fails: the message must not claim a
# restored application.
run_case r3-restore-environment-failure \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_COMPOSE_STATUS=0,61
assert_failure "R3: failed rollback recreation"
assert_contains "$LAST_DIR/state/env-nginx" 'USE_WWW=false' \
    "R3: the failed recreation fixture did not keep the edited Nginx"
assert_contains "$LAST_DIR/output.log" \
    'kvs-nginx could not be created again as it ran' \
    "R3: the container left on the edited .env was not named"
assert_contains "$LAST_DIR/output.log" \
    'Application rollback failed and requires manual recovery' \
    "R3: a partial rollback was not reported as such"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "R3: a partial rollback claimed a restored application"

# Compose succeeds but the container did not take its previous values back:
# the rollback must check the container, not only the exit status.
run_case r3-restore-environment-mismatch \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_COMPOSE_IGNORES_SHELL=true
assert_failure "R3: unverified rollback recreation"
assert_contains "$LAST_DIR/output.log" \
    'kvs-nginx could not be created again as it ran' \
    "R3: a container that kept the edited values was not detected"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "R3: an unverified rollback claimed a restored application"

# The cache takes CACHE_MEMORY on its command line, not in its environment:
# no exported value can bring the old one back. The configuration hash
# Compose labels it with tells, and the rollback must not claim it.
for name in r3-cache-command r3-no-passthrough-names r3-concurrent-left \
    r3-caddy-skip-left r3-profile-added; do
    create_fixture "$name"
    set_env_value "$TEST_ROOT/$name" MODE multi
    set_env_value "$TEST_ROOT/$name" COMPOSE_FILE \
        'docker-compose.yml:docker-compose.multi.yml'
    printf '%s\n' old-route > \
        "$TEST_ROOT/$name/multi-site/caddy/sites/7.0.2.example.org.caddy"
    printf '%s\n' old-reservation > \
        "$TEST_ROOT/$name/multi-site/sites/.primary.env"
done
set_env_value "$TEST_ROOT/r3-cache-command" CACHE_MEMORY 4096
run_case r3-cache-command \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_CACHE_MEMORY_dragonfly=512 \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0
assert_failure "R3: cache recreated with an edited command"
assert_contains "$LAST_DIR/output.log" \
    'kvs-dragonfly could not be created again as it ran; its configuration keeps values of the edited .env' \
    "R3: a cache left on the edited CACHE_MEMORY was not detected"
assert_contains "$LAST_DIR/output.log" \
    'Recreated with the configuration they ran with: kvs-php, kvs-cron, kvs-nginx' \
    "R3: the containers that did run as before were not named apart"
assert_contains "$LAST_DIR/output.log" \
    'Application rollback failed and requires manual recovery' \
    "R3: the cache left on the edited .env did not fail the rollback"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "R3: a cache on the edited .env was reported restored"

# A failure before the application services are recreated: the rollback
# creates Nginx again, from its record even when its own recreation failed,
# and leaves PHP-FPM, cron and the cache as they ran. The cache would
# otherwise lose its data and come back on the edited CACHE_MEMORY.
for name in r3-untouched-left-alone r3-untouched-after-update; do
    create_fixture "$name"
    set_env_value "$TEST_ROOT/$name" MODE multi
    set_env_value "$TEST_ROOT/$name" COMPOSE_FILE \
        'docker-compose.yml:docker-compose.multi.yml'
    set_env_value "$TEST_ROOT/$name" CACHE_MEMORY 4096
    printf '%s\n' old-route > \
        "$TEST_ROOT/$name/multi-site/caddy/sites/7.0.2.example.org.caddy"
    printf '%s\n' old-reservation > \
        "$TEST_ROOT/$name/multi-site/sites/.primary.env"
done
run_case r3-untouched-left-alone \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_CACHE_MEMORY_dragonfly=512 \
    MOCK_COMPOSE_STATUS=47,0
assert_failure "R3: forward Nginx recreation failure"
assert_count 2 "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: the rollback did not create Nginx again after its failed recreation"
run_case r3-untouched-after-update \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_CACHE_MEMORY_dragonfly=512 \
    MOCK_TLS_DB_STATUS=1
assert_failure "R3: update failure after the Nginx recreation"
assert_count 2 "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: the rollback did not create Nginx again after the failed update"
for name in r3-untouched-left-alone r3-untouched-after-update; do
    LAST_DIR="$TEST_ROOT/$name"
    for r3_service in php-fpm cron dragonfly; do
        assert_not_contains "$LAST_DIR/docker.calls" \
            "--force-recreate --no-deps ${r3_service}" \
            "R3: the rollback recreated ${r3_service}, which this run never touched (${name})"
    done
    assert_contains "$LAST_DIR/output.log" \
        'Recreated with the configuration they ran with: kvs-nginx' \
        "R3: Nginx alone was not named as created again (${name})"
    assert_contains "$LAST_DIR/output.log" \
        'Application state restored after the reconfiguration failure' \
        "R3: a rollback of Nginx alone was not reported complete (${name})"
done

# Killed before its rollback, the run leaves nothing on disk that holds the
# environments of the containers, passwords included.
create_fixture r3-no-secret-on-disk
set_env_value "$TEST_ROOT/r3-no-secret-on-disk" MODE multi
set_env_value "$TEST_ROOT/r3-no-secret-on-disk" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case r3-no-secret-on-disk \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_php_fpm=$'DOMAIN=7.0.2.example.org\nSSL_PROVIDER=letsencrypt\nMARIADB_PASSWORD=r3-marker-not-on-disk' \
    MOCK_CADDY_VALIDATE_SIGNAL=KILL
assert_eq 137 "$LAST_STATUS" "R3: the fixture did not kill the run"
assert_eq '' "$(grep -rl 'r3-marker-not-on-disk' "$LAST_DIR/state" || true)" \
    "R3: a container environment, password included, was left on disk"
# Bash writes a here-string to a file under TMPDIR, any of them before 5.1
# and one larger than a pipe since: the functions that read the recorded
# environments do without.
for r3_function in recorded_passthrough_lines restore_runtime_environment; do
    awk -v sig="${r3_function}() {" \
        '$0 == sig { c = 1 } c { print } c && /^}$/ { exit }' \
        "$ROOT_DIR/docker/reconfigure.sh" > "$TEST_ROOT/${r3_function}.body"
    assert_contains "$TEST_ROOT/${r3_function}.body" "${r3_function}() {" \
        "R3: ${r3_function} was not found in reconfigure.sh"
    assert_not_contains "$TEST_ROOT/${r3_function}.body" '<<<' \
        "R3: ${r3_function} reads a recorded environment through a here-string"
done

# A container without the configuration hash cannot be checked after a
# rollback: multi mode must stop before it changes anything.
create_fixture r3-no-config-hash
set_env_value "$TEST_ROOT/r3-no-config-hash" MODE multi
set_env_value "$TEST_ROOT/r3-no-config-hash" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
run_case r3-no-config-hash \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_NO_CONFIG_HASH=kvs-cron
assert_failure "R3: container without a configuration hash"
assert_contains "$LAST_DIR/output.log" \
    'Could not read the Compose configuration hash of kvs-cron; nothing was changed' \
    "R3: a container without a configuration hash was not refused"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R3: a container was recreated though the rollback could not check it"

# No Compose file lists a passed-through variable: nothing could be passed
# back, so no recreation can be checked. The rollback must say so and name
# the containers left on the edited .env, not pass every check trivially.
: > "$TEST_ROOT/r3-no-passthrough-names/docker-compose.yml"
run_case r3-no-passthrough-names \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0
assert_failure "R3: no variable to pass back"
assert_contains "$LAST_DIR/output.log" \
    'The Compose files list no variable a container takes from .env; no container was created again' \
    "R3: an empty list of passed-through variables was not refused"
assert_contains "$LAST_DIR/output.log" \
    'Recreated from the edited .env and left on it: kvs-nginx, kvs-php, kvs-cron, kvs-dragonfly' \
    "R3: the containers left on the edited .env were not named"
assert_no_line_after "$LAST_DIR/docker.calls" "$r3_failure" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: Nginx was recreated with nothing to pass back"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "R3: a rollback with nothing passed back was reported restored"

# The rollback stops before the containers: the ones this run recreated from
# the edited .env must be named.
run_case r3-concurrent-left \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_CONCURRENT_MUTATION_TARGET=setup
assert_failure "R3: concurrent change before the rollback"
assert_contains "$LAST_DIR/output.log" \
    'Application state changed concurrently; rollback was not attempted' \
    "R3: the concurrent change fixture did not stop the rollback"
assert_contains "$LAST_DIR/output.log" \
    'Recreated from the edited .env and left on it: kvs-nginx, kvs-php, kvs-cron, kvs-dragonfly' \
    "R3: the containers a stopped rollback left were not named"
run_case r3-caddy-skip-left \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,58
assert_failure "R3: Caddy not restored"
assert_contains "$LAST_DIR/output.log" \
    'Application rollback was skipped because Caddy could not be restored' \
    "R3: the Caddy failure fixture did not skip the rollback"
assert_contains "$LAST_DIR/output.log" \
    'Recreated from the edited .env and left on it: kvs-nginx, kvs-php, kvs-cron, kvs-dragonfly' \
    "R3: the containers a skipped rollback left were not named"

# The edited .env added a profile: its service did not run before, so there
# is nothing to create it again from, and it must be named.
set_env_value "$TEST_ROOT/r3-profile-added" COMPOSE_PROFILES dragonfly,memcached
run_case r3-profile-added \
    MOCK_RUNNING_NAMES='kvs-php kvs-nginx kvs-cron kvs-dragonfly kvs-caddy' \
    MOCK_INITIAL_ENV_nginx="$r3_old_nginx_env" \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0
assert_failure "R3: rollback after a profile was added"
assert_contains "$LAST_DIR/output.log" \
    'Not running before this run, left as the edited .env created them: kvs-memcached' \
    "R3: a service the edited .env added was not named"
assert_contains "$LAST_DIR/output.log" \
    'Recreated with the configuration they ran with: kvs-php, kvs-cron, kvs-dragonfly, kvs-nginx' \
    "R3: the recorded containers were not created again"

# --no-deps does not start a stopped MariaDB, which the queries need: the run
# must stop before it recreates anything or requests a certificate.
create_fixture r3-mariadb-stopped
run_case r3-mariadb-stopped MOCK_RUNNING_NAMES='kvs-php kvs-nginx' \
    MOCK_MARIADB_STOPPED=true
assert_failure "R3: stopped MariaDB"
assert_contains "$LAST_DIR/output.log" \
    'kvs-mariadb not running: start it (docker compose start mariadb, or docker compose up -d --no-deps mariadb if it was removed); nothing was changed' \
    "R3: a stopped MariaDB was not refused"
assert_not_contains "$LAST_DIR/docker.calls" 'compose up' \
    "R3: a container was recreated while MariaDB was stopped"
assert_not_contains "$LAST_DIR/docker.calls" 'acme.sh' \
    "R3: a certificate was requested while MariaDB was stopped"

# Nginx and acme are recreated with --no-deps in every mode: without it
# Compose brings their dependencies up to date, and an edited
# MARIADB_VERSION would recreate MariaDB on another image.
for name in r3-no-deps-public r3-no-deps-selfsigned r3-no-deps-multi; do
    create_fixture "$name"
    set_env_value "$TEST_ROOT/$name" MARIADB_VERSION 12.3
done
set_env_value "$TEST_ROOT/r3-no-deps-selfsigned" SSL_PROVIDER selfsigned
set_env_value "$TEST_ROOT/r3-no-deps-multi" MODE multi
set_env_value "$TEST_ROOT/r3-no-deps-multi" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
set_env_value "$TEST_ROOT/r3-no-deps-multi" SSL_PROVIDER selfsigned
run_case r3-no-deps-public MOCK_INITIAL_MARIADB_VERSION=11.8
assert_success "R3: public reconfiguration with an edited MARIADB_VERSION"
assert_contains "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps nginx acme' \
    "R3: Nginx and acme were recreated without --no-deps"
assert_not_contains "$LAST_DIR/docker.calls" 'compose-recreated-dependency' \
    "R3: the public Nginx recreation recreated MariaDB"
run_case r3-no-deps-selfsigned MOCK_INITIAL_MARIADB_VERSION=11.8
assert_success "R3: self-signed reconfiguration with an edited MARIADB_VERSION"
assert_contains "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: the self-signed Nginx was recreated without --no-deps"
assert_not_contains "$LAST_DIR/docker.calls" 'compose-recreated-dependency' \
    "R3: the self-signed Nginx recreation recreated MariaDB"
run_case r3-no-deps-multi MOCK_INITIAL_MARIADB_VERSION=11.8 \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy'
assert_success "R3: multi reconfiguration with an edited MARIADB_VERSION"
assert_contains "$LAST_DIR/docker.calls" \
    'docker-text compose up -d --force-recreate --no-deps nginx' \
    "R3: the multi-mode Nginx was recreated without --no-deps"
assert_not_contains "$LAST_DIR/docker.calls" 'compose-recreated-dependency' \
    "R3: the multi-mode Nginx recreation recreated MariaDB"

# TERM while validating the generated route occurs before the commit point.
# The EXIT trap must restore and reload Caddy before rolling back application
# state, while preserving the signal exit status.
create_fixture caddy-precommit-sigterm
set_env_value "$TEST_ROOT/caddy-precommit-sigterm" MODE multi
set_env_value "$TEST_ROOT/caddy-precommit-sigterm" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-precommit-sigterm/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-precommit-sigterm/multi-site/sites/.primary.env"
run_case caddy-precommit-sigterm \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_SIGNAL=TERM
assert_eq 143 "$LAST_STATUS" "pre-commit Caddy SIGTERM status"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "pre-commit SIGTERM did not restore the Caddy route"
assert_eq old-reservation \
    "$(<"$LAST_DIR/multi-site/sites/.primary.env")" \
    "pre-commit SIGTERM did not restore the Caddy reservation"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "pre-commit SIGTERM did not restore the database"
assert_eq "$(<"$LAST_DIR/state/setup-before")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "pre-commit SIGTERM did not restore setup.php"
assert_eq "$(<"$LAST_DIR/state/plugin-before")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "pre-commit SIGTERM did not restore plugin data"
assert_contains "$LAST_DIR/docker.calls" 'caddy-validate signal=TERM' \
    "pre-commit SIGTERM was not injected during Caddy validation"
assert_contains "$LAST_DIR/output.log" \
    'Caddy route restored after the reconfiguration failure' \
    "pre-commit SIGTERM did not confirm Caddy restoration"
assert_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "pre-commit SIGTERM did not confirm application restoration"
assert_before "$LAST_DIR/docker.calls" 'caddy-reload count=1 status=0' \
    'file-rollback-attempt' \
    "pre-commit SIGTERM rolled back the application before Caddy"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "pre-commit SIGTERM reported success"

# If the old Caddy route cannot be validated after its files are restored, the
# application must remain in its new state to avoid routing old application
# URLs through an unconfirmed proxy configuration.
create_fixture caddy-restore-failure-preserves-application
set_env_value "$TEST_ROOT/caddy-restore-failure-preserves-application" MODE multi
set_env_value "$TEST_ROOT/caddy-restore-failure-preserves-application" \
    COMPOSE_FILE 'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-restore-failure-preserves-application/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-restore-failure-preserves-application/multi-site/sites/.primary.env"
run_case caddy-restore-failure-preserves-application \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,58
assert_failure "restored Caddy validation failure"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "failed Caddy restoration did not put back the route file"
assert_eq old-reservation \
    "$(<"$LAST_DIR/multi-site/sites/.primary.env")" \
    "failed Caddy restoration did not put back the reservation file"
assert_eq "$(<"$LAST_DIR/state/db-after")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "application database was rolled back after Caddy restoration failed"
assert_eq "$(<"$LAST_DIR/state/setup-after")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "setup.php was rolled back after Caddy restoration failed"
assert_eq "$(<"$LAST_DIR/state/plugin-after")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "plugin data was rolled back after Caddy restoration failed"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback ran after Caddy restoration failed"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file rollback ran after Caddy restoration failed"
assert_contains "$LAST_DIR/output.log" \
    'Restored Caddy configuration could not be reloaded' \
    "failed restored Caddy validation did not report an error"
assert_contains "$LAST_DIR/output.log" \
    'Application rollback was skipped because Caddy could not be restored' \
    "application preservation after Caddy restoration failure was not reported"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "failed Caddy restoration reported success"

# TERM during rollback-directory cleanup happens after the explicit Caddy
# commit point. Both new states must remain and the EXIT trap may only clean up.
create_fixture caddy-postcommit-sigterm
set_env_value "$TEST_ROOT/caddy-postcommit-sigterm" MODE multi
set_env_value "$TEST_ROOT/caddy-postcommit-sigterm" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-postcommit-sigterm/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-postcommit-sigterm/multi-site/sites/.primary.env"
run_case caddy-postcommit-sigterm \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_BACKUP_SIGNAL_AFTER_COMMIT=true
assert_eq 143 "$LAST_STATUS" "post-commit Caddy SIGTERM status"
assert_contains "$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy" \
    'tls=public www=false' \
    "post-commit SIGTERM rolled back the accepted Caddy route"
assert_eq "$(<"$LAST_DIR/state/db-after")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "post-commit SIGTERM rolled back the database"
assert_eq "$(<"$LAST_DIR/state/setup-after")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "post-commit SIGTERM rolled back setup.php"
assert_eq "$(<"$LAST_DIR/state/plugin-after")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "post-commit SIGTERM rolled back plugin data"
assert_contains "$LAST_DIR/docker.calls" \
    'caddy-backup-cleanup signal=TERM' \
    "post-commit SIGTERM was not injected during backup cleanup"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database rollback ran after the Caddy commit point"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file rollback ran after the Caddy commit point"
assert_not_contains "$LAST_DIR/output.log" \
    'Caddy route restored after the reconfiguration failure' \
    "post-commit SIGTERM restored the old Caddy route"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "post-commit SIGTERM restored old application state"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "post-commit SIGTERM reported normal completion"

# A rollback query larger than Linux MAX_ARG_STRLEN must still reach MariaDB
# intact because SQL is streamed over stdin instead of placed in one argv item.
create_fixture caddy-large-sql-rollback
set_env_value "$TEST_ROOT/caddy-large-sql-rollback" MODE multi
set_env_value "$TEST_ROOT/caddy-large-sql-rollback" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-large-sql-rollback/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-large-sql-rollback/multi-site/sites/.primary.env"
run_case caddy-large-sql-rollback \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_LONG_DB_ROWS=800 \
    MOCK_REQUIRE_ROLLBACK_QUERY_BYTES=131072
assert_failure "large SQL Caddy rollback"
assert_gt 131072 "$(<"$LAST_DIR/state/max-query-bytes")" \
    "rollback SQL did not exceed MAX_ARG_STRLEN"
assert_eq "$(<"$LAST_DIR/state/db-before")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "large streamed rollback SQL did not restore the database"
assert_contains "$LAST_DIR/docker.calls" 'mariadb-query rollback-binary' \
    "large rollback SQL did not reach the stdin-aware mock"
assert_not_contains "$LAST_DIR/state/mariadb.argv" \
    'UPDATE ktvs_admin_servers AS target' \
    "large rollback SQL leaked into process arguments"
assert_not_contains "$LAST_DIR/state/mariadb.argv" '-ptest-password' \
    "database password leaked into large-query process arguments"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "a failing Caddy route with large rollback SQL reported success"

# A concurrent database mutation after the post-update snapshot must trip the
# compare-and-swap guard. No application component may be overwritten.
create_fixture caddy-cas-conflict
set_env_value "$TEST_ROOT/caddy-cas-conflict" MODE multi
set_env_value "$TEST_ROOT/caddy-cas-conflict" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-cas-conflict/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-cas-conflict/multi-site/sites/.primary.env"
run_case caddy-cas-conflict \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_CONCURRENT_MUTATION_TARGET=db
assert_failure "Caddy rollback compare-and-swap conflict"
assert_eq "$(<"$LAST_DIR/state/db-conflict")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "concurrent database state was overwritten"
assert_eq "$(<"$LAST_DIR/state/setup-after")" \
    "$(<"$LAST_DIR/state/setup-current")" \
    "setup.php was overwritten despite the CAS conflict"
assert_eq "$(<"$LAST_DIR/state/plugin-after")" \
    "$(<"$LAST_DIR/state/plugin-current")" \
    "plugin data was overwritten despite the CAS conflict"
assert_not_contains "$LAST_DIR/docker.calls" 'database-rollback-attempt' \
    "database restoration ran despite a concurrent mutation"
assert_not_contains "$LAST_DIR/docker.calls" 'file-rollback-attempt' \
    "file restoration ran despite a concurrent mutation"
assert_contains "$LAST_DIR/output.log" \
    'Application state changed concurrently; rollback was not attempted' \
    "the CAS conflict did not produce the explicit safety error"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "a Caddy rollback CAS conflict reported success"

# Reproduce a concurrent URL update that differs only by case after the first
# snapshot comparison and immediately before the guarded SQL UPDATE. Under a
# case-insensitive collation, the guard must still reject the rollback.
create_fixture caddy-cas-case-conflict
set_env_value "$TEST_ROOT/caddy-cas-case-conflict" MODE multi
set_env_value "$TEST_ROOT/caddy-cas-case-conflict" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-cas-case-conflict/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-cas-case-conflict/multi-site/sites/.primary.env"
run_case caddy-cas-case-conflict \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,57,0 \
    MOCK_DB_CASE_MUTATION_AT_GUARD=true
assert_failure "case-only database compare-and-swap conflict"
assert_eq 'https://7.0.2.example.org/contents/' \
    "$(database_snapshot_url "$LAST_DIR/state/db-after")" \
    "expected database snapshot URL"
assert_eq 'https://7.0.2.example.org/Contents/' \
    "$(database_snapshot_url "$LAST_DIR/state/db-case-conflict")" \
    "case-only concurrent database snapshot URL"
assert_eq "$(<"$LAST_DIR/state/db-case-conflict")" \
    "$(<"$LAST_DIR/state/db-current")" \
    "case-only concurrent database state was overwritten"
assert_contains "$LAST_DIR/docker.calls" \
    'database-case-mutation-at-guard' \
    "case-only mutation was not injected at the SQL guard"
assert_contains "$LAST_DIR/docker.calls" \
    'mariadb-query rollback-binary' \
    "the exercised SQL guard did not use bytewise URL comparison"
assert_contains "$LAST_DIR/output.log" \
    'Application rollback failed and requires manual recovery' \
    "the rejected case-only CAS rollback did not fail explicitly"
assert_not_contains "$LAST_DIR/output.log" \
    'Application state restored after the reconfiguration failure' \
    "a rejected case-only CAS rollback was reported as restored"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "a case-only Caddy rollback CAS conflict reported success"

create_fixture caddy-reload-rollback
set_env_value "$TEST_ROOT/caddy-reload-rollback" MODE multi
set_env_value "$TEST_ROOT/caddy-reload-rollback" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-reload-rollback/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-reload-rollback/multi-site/sites/.primary.env"
run_case caddy-reload-rollback \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_CADDY_VALIDATE_RESULTS=0,0,0 \
    MOCK_CADDY_RELOAD_RESULTS=59,0
assert_failure "Caddy reload failure"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "Caddy route rollback after reload failure"
assert_eq old-reservation \
    "$(<"$LAST_DIR/multi-site/sites/.primary.env")" \
    "Caddy reservation rollback after reload failure"
assert_count 2 "$LAST_DIR/docker.calls" 'caddy-reload force=true' \
    "failed activation and restored route were not both force-reloaded"
assert_not_contains "$LAST_DIR/docker.calls" 'caddy-reload force=false' \
    "reload failure recovery used an unforced Caddy reload"
assert_not_contains "$LAST_DIR/output.log" 'Reconfiguration Complete' \
    "Caddy reload failure reported success"

create_fixture caddy-deferred
set_env_value "$TEST_ROOT/caddy-deferred" MODE multi
set_env_value "$TEST_ROOT/caddy-deferred" COMPOSE_FILE \
    'docker-compose.yml:docker-compose.multi.yml'
printf '%s\n' old-route > \
    "$TEST_ROOT/caddy-deferred/multi-site/caddy/sites/7.0.2.example.org.caddy"
printf '%s\n' old-reservation > \
    "$TEST_ROOT/caddy-deferred/multi-site/sites/.primary.env"
run_case caddy-deferred \
    MOCK_RUNNING_NAMES='kvs-php kvs-caddy' \
    MOCK_PLUGIN_STATUS=58
assert_failure "pre-Caddy plugin failure"
assert_eq old-route \
    "$(<"$LAST_DIR/multi-site/caddy/sites/7.0.2.example.org.caddy")" \
    "Caddy route changed before all application checks passed"
assert_eq old-reservation \
    "$(<"$LAST_DIR/multi-site/sites/.primary.env")" \
    "Caddy reservation changed before all application checks passed"
assert_not_contains "$LAST_DIR/docker.calls" 'site-manager primary-config' \
    "Caddy activation ran before the plugin check completed"

# kvsctl backup and kvsctl restore run on any installation, and every kvsctl
# run that changes one holds kvsctl/lock, beside the docker directory; one
# that did not finish leaves kvsctl/journal.json for kvsctl recover. No
# reconfiguration changes the stack meanwhile: it stops before any docker
# command and names the reason, for the journal with the way out when
# recover leaves the run to be finished by hand, and a run that holds the
# lock while its journal is there is running, not interrupted. A check that
# cannot take the lock (flock fails) cannot tell, and stops too; a lock held
# shared, as kvsctl status holds it while it reads, is no run. The status
# options only read and run anyway, here through stand-ins for
# lib/manticore.sh, lib/database.sh and lib/import.sh. Each case has an
# installation root of its own.
kvsctl_case() {
    local name="$1"
    local files="$2"
    local root="$TEST_ROOT/$name"

    create_fixture "$name/docker"
    mkdir -p "$root/kvsctl" "$root/docker/lib" "$root/docker/state"
    : > "$root/kvsctl/lock"
    case "$files" in
        both | interrupted) printf '{"action":"upgrade"}\n' > "$root/kvsctl/journal.json" ;;
        unknown)
            # A flock that fails other than on a held lock: it cannot open the file.
            printf '#!/bin/bash\necho "flock: cannot open lock file" >&2\nexit 66\n' > "$root/docker/bin/flock"
            chmod +x "$root/docker/bin/flock"
            ;;
    esac
    # shellcheck disable=SC2016
    printf '%s\n' 'manticore_manage() { echo "manticore_manage $1"; }' > "$root/docker/lib/manticore.sh"
    # shellcheck disable=SC2016
    printf '%s\n' 'database_wait_ready() { echo "database_wait_ready once=$2"; }' > "$root/docker/lib/database.sh"
    # shellcheck disable=SC2016
    printf '%s\n' 'import_writeback_check() { echo "import_writeback_check $2"; }' > "$root/docker/lib/import.sh"
    cp "$root/docker/.env" "$root/env.before"
}

# kvsctl_reconfigure <case> <kvsctl files> [arguments]
kvsctl_reconfigure() {
    local name="$1"
    local files="$2"
    shift 2

    LAST_DIR="$TEST_ROOT/$name/docker"
    : > "$LAST_DIR/docker.calls"
    set +e
    (
        case "$files" in
            # Held as kvsctl holds it, on a descriptor of its own.
            running | both) exec 9< "$TEST_ROOT/$name/kvsctl/lock" && flock --exclusive 9 ;;
            # Held as kvsctl status holds it while it reads.
            watched) exec 9< "$TEST_ROOT/$name/kvsctl/lock" && flock --shared 9 ;;
        esac
        cd "$LAST_DIR" &&
            env PATH="$LAST_DIR/bin:/usr/bin:/bin" MOCK_CALLS="$LAST_DIR/docker.calls" \
                MOCK_STATE="$LAST_DIR/state" ./reconfigure.sh "$@"
    ) > "$LAST_DIR/output.log" 2>&1
    LAST_STATUS=$?
    set -e
}

for files in running both interrupted unknown; do
    for action in '' 'enable' 'disable'; do
        name="kvsctl-${files}-${action:-apply}"
        kvsctl_case "$name" "$files"
        if [ -n "$action" ]; then
            kvsctl_reconfigure "$name" "$files" --manticore "$action"
        else
            kvsctl_reconfigure "$name" "$files"
        fi
        assert_failure "reconfigure.sh ${action:+--manticore $action }beside a $files kvsctl run"
        if [ "$files" = interrupted ]; then
            assert_contains "$LAST_DIR/output.log" \
                "ERROR: an interrupted kvsctl run left $TEST_ROOT/$name/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes reconfigure.sh, remove that file, then run reconfigure.sh again. Nothing was changed." \
                "reconfigure.sh ${action:+--manticore $action }does not name the interrupted kvsctl run: $(cat "$LAST_DIR/output.log")"
        elif [ "$files" = unknown ]; then
            assert_contains "$LAST_DIR/output.log" \
                "ERROR: could not tell whether kvsctl is running: flock $TEST_ROOT/$name/kvsctl/lock failed with status 66. Nothing was changed." \
                "reconfigure.sh ${action:+--manticore $action }does not say it could not tell whether kvsctl runs: $(cat "$LAST_DIR/output.log")"
        else
            assert_contains "$LAST_DIR/output.log" \
                "ERROR: kvsctl is running on this installation (it holds $TEST_ROOT/$name/kvsctl/lock): wait until it is done; 'kvsctl status' shows what it does. Nothing was changed." \
                "reconfigure.sh ${action:+--manticore $action }does not say kvsctl is running ($files): $(cat "$LAST_DIR/output.log")"
        fi
        assert_eq '' "$(cat "$LAST_DIR/docker.calls")" \
            "reconfigure.sh ${action:+--manticore $action }ran docker beside a $files kvsctl run"
        assert_not_contains "$LAST_DIR/output.log" 'manticore_manage' \
            "reconfigure.sh --manticore $action ran beside a $files kvsctl run"
        assert_eq "$(cat "$TEST_ROOT/$name/env.before")" "$(cat "$LAST_DIR/.env")" \
            "reconfigure.sh ${action:+--manticore $action }changed .env beside a $files kvsctl run"
    done
    name="kvsctl-${files}-status"
    kvsctl_case "$name" "$files"
    kvsctl_reconfigure "$name" "$files" --manticore status
    assert_success "reconfigure.sh --manticore status beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
    assert_contains "$LAST_DIR/output.log" 'manticore_manage status' \
        "the status of Manticore did not run beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
    assert_not_contains "$LAST_DIR/output.log" 'ERROR' \
        "the status of Manticore was refused beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
    for option in import-status writeback-status; do
        case "$option" in
            import-status) ran='database_wait_ready once=yes' ;;
            writeback-status) ran='import_writeback_check 5' ;;
        esac
        name="kvsctl-${files}-${option}"
        kvsctl_case "$name" "$files"
        kvsctl_reconfigure "$name" "$files" "--$option"
        assert_success "reconfigure.sh --$option beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
        assert_contains "$LAST_DIR/output.log" "$ran" \
            "reconfigure.sh --$option did not run beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
        assert_not_contains "$LAST_DIR/output.log" 'ERROR' \
            "reconfigure.sh --$option was refused beside a $files kvsctl run: $(cat "$LAST_DIR/output.log")"
    done
done
for action in enable disable; do
    name="kvsctl-watched-${action}"
    kvsctl_case "$name" watched
    kvsctl_reconfigure "$name" watched --manticore "$action"
    assert_success "reconfigure.sh --manticore $action beside a shared hold of the kvsctl lock: $(cat "$LAST_DIR/output.log")"
    assert_contains "$LAST_DIR/output.log" "manticore_manage $action" \
        "reconfigure.sh --manticore $action did not run beside a shared hold of the kvsctl lock: $(cat "$LAST_DIR/output.log")"
    assert_not_contains "$LAST_DIR/output.log" 'kvsctl' \
        "reconfigure.sh --manticore $action took a shared hold of the kvsctl lock for a run: $(cat "$LAST_DIR/output.log")"
done

# A reconfiguration that goes on holds the lock shared until it ends, so a
# kvsctl run started meanwhile, which takes it exclusive, is refused: the
# stand-in for lib/manticore.sh asks for it as kvsctl does while the run is
# at it. On an installation kvsctl never ran on, the lock file is made as
# kvsctl makes it, and the hold ends with the run.
for files in idle none; do
    name="kvsctl-held-${files}"
    kvsctl_case "$name" "$files"
    lock="$TEST_ROOT/$name/kvsctl/lock"
    [ "$files" != none ] || rm -rf "${lock%/lock}"
    printf 'manticore_manage() { if /usr/bin/flock --exclusive --nonblock %q true; then echo "kvsctl-lock free"; else echo "kvsctl-lock held"; fi; }\n' \
        "$lock" > "$TEST_ROOT/$name/docker/lib/manticore.sh"
    kvsctl_reconfigure "$name" "$files" --manticore enable
    assert_success "reconfigure.sh --manticore enable with an idle kvsctl lock ($files): $(cat "$LAST_DIR/output.log")"
    assert_contains "$LAST_DIR/output.log" 'kvsctl-lock held' \
        "a kvsctl run could take the lock while reconfigure.sh ran ($files): $(cat "$LAST_DIR/output.log")"
    assert_not_contains "$LAST_DIR/output.log" 'kvsctl-lock free' \
        "a kvsctl run could take the lock while reconfigure.sh ran ($files): $(cat "$LAST_DIR/output.log")"
    /usr/bin/flock --exclusive --nonblock "$lock" true ||
        fail "reconfigure.sh kept the kvsctl lock after it ended ($files)"
    if [ "$files" = none ]; then
        assert_eq '750 600 ' "$(stat -c %a "${lock%/lock}" "$lock" | tr '\n' ' ')" \
            "reconfigure.sh made the kvsctl lock with other modes than kvsctl"
    fi
done

# An update of kvs-install.sh stopped outright leaves the kvsctl/ of the
# installation in <install dir>.kvsctl.XXXXXX, and moves it back on its
# next run only into an installation with no kvsctl/ or an empty one:
# beside such a kvsctl/ set aside, reconfigure.sh stops before it makes the
# lock and names the move that puts it back (aside, and aside-empty with an
# empty kvsctl/ of the installation). Beside a kvsctl/ the installation has
# of its own, nothing it makes keeps it out, and it goes on (aside-own, and
# aside-dot where it holds only a dotfile).
for files in aside aside-empty aside-own aside-dot; do
    for action in '' enable; do
        name="kvsctl-${files}-${action:-apply}"
        kvsctl_case "$name" idle
        case_dir="$TEST_ROOT/$name"
        rm -rf "$case_dir/kvsctl"
        case "$files" in
            aside-empty) mkdir "$case_dir/kvsctl" ;;
            aside-own) mkdir "$case_dir/kvsctl" && : > "$case_dir/kvsctl/lock" ;;
            aside-dot) mkdir "$case_dir/kvsctl" && : > "$case_dir/kvsctl/.keep" ;;
        esac
        mkdir -p "$case_dir.kvsctl.Ab12Cd/kvsctl/logs"
        printf 'backup\n' > "$case_dir.kvsctl.Ab12Cd/kvsctl/logs/20261007-010000-backup.log"
        if [ -n "$action" ]; then
            kvsctl_reconfigure "$name" idle --manticore "$action"
        else
            kvsctl_reconfigure "$name" idle
        fi
        if [ "$files" = aside-own ] || [ "$files" = aside-dot ]; then
            if [ -n "$action" ]; then
                assert_success "reconfigure.sh --manticore $action beside a kvsctl/ of the installation's own: $(cat "$LAST_DIR/output.log")"
                assert_contains "$LAST_DIR/output.log" "manticore_manage $action" \
                    "reconfigure.sh --manticore $action did not run beside a kvsctl/ of the installation's own: $(cat "$LAST_DIR/output.log")"
            fi
            assert_not_contains "$LAST_DIR/output.log" 'kvs-install.sh set aside' \
                "reconfigure.sh ${action:+--manticore $action }was refused beside a kvsctl/ of the installation's own: $(cat "$LAST_DIR/output.log")"
            continue
        fi
        assert_failure "reconfigure.sh ${action:+--manticore $action }beside the kvsctl/ an update set aside ($files)"
        assert_contains "$LAST_DIR/output.log" \
            "ERROR: $case_dir.kvsctl.Ab12Cd/kvsctl holds the files of kvsctl that kvs-install.sh set aside for an update and has not moved back to $case_dir/kvsctl: the update still runs, was stopped before it could, or could not move them, and the lock this script makes there would keep them out. Once no update runs, run kvs-install.sh again, which moves them back first, or move them back yourself: mv -T -- $case_dir.kvsctl.Ab12Cd/kvsctl $case_dir/kvsctl. Then run reconfigure.sh again. Nothing was changed." \
            "reconfigure.sh ${action:+--manticore $action }does not name the kvsctl/ an update set aside ($files): $(cat "$LAST_DIR/output.log")"
        assert_eq '' "$(cat "$LAST_DIR/docker.calls")" \
            "reconfigure.sh ${action:+--manticore $action }ran docker beside the kvsctl/ an update set aside ($files)"
        assert_not_contains "$LAST_DIR/output.log" 'manticore_manage' \
            "reconfigure.sh ${action:+--manticore $action }ran beside the kvsctl/ an update set aside ($files)"
        assert_eq "$(cat "$case_dir/env.before")" "$(cat "$LAST_DIR/.env")" \
            "reconfigure.sh ${action:+--manticore $action }changed .env beside the kvsctl/ an update set aside ($files)"
        if [ "$files" = aside ]; then
            [ ! -e "$case_dir/kvsctl" ] && [ ! -L "$case_dir/kvsctl" ] ||
                fail "reconfigure.sh ${action:+--manticore $action }made $case_dir/kvsctl beside the kvsctl/ an update set aside"
        else
            assert_eq '' "$(ls -A "$case_dir/kvsctl")" \
                "reconfigure.sh ${action:+--manticore $action }wrote into the empty kvsctl/ beside the kvsctl/ an update set aside"
        fi
    done
done

# F1: setup.sh and reconfigure.sh rewrite .env from what they read when they
# started, so two runs at once lost each other's changes: a second
# reconfigure.sh during the Manticore wait of "--manticore enable" saved
# COMPOSE_PROFILES with direct-tls, and the first then wrote its own list
# back, without it. A run holds .kvs-scripts.lock exclusive until it ends,
# and another run that changes the stack is refused meanwhile, before any
# docker command or change of .env; the status options still run. Here the
# first run waits in its stand-in for lib/manticore.sh on a FIFO, as
# manticore_wait_ready waits for the index.
name=scripts-lock
kvsctl_case "$name" idle
scripts_dir="$TEST_ROOT/$name/docker"
scripts_lock="$scripts_dir/.kvs-scripts.lock"
mkfifo "$TEST_ROOT/$name/release"
# shellcheck disable=SC2016
printf 'manticore_manage() { if [ "$1" = enable ]; then : > %q; exec 3<> %q; read -r -t 120 _ <&3; fi; echo "manticore_manage $1"; }\n' \
    "$TEST_ROOT/$name/waiting" "$TEST_ROOT/$name/release" > "$scripts_dir/lib/manticore.sh"
(
    cd "$scripts_dir" &&
        exec env PATH="$scripts_dir/bin:/usr/bin:/bin" MOCK_CALLS="$TEST_ROOT/$name/first.calls" \
            MOCK_STATE="$scripts_dir/state" ./reconfigure.sh --manticore enable
) > "$TEST_ROOT/$name/first.log" 2>&1 &
first_run=$!
# A failure below must not leave the first run waiting.
trap 'kill "$first_run" 2> /dev/null || true; cleanup' EXIT
for _ in $(seq 200); do
    [ ! -e "$TEST_ROOT/$name/waiting" ] || break
    sleep 0.05
done
[ -e "$TEST_ROOT/$name/waiting" ] || fail "the first reconfigure.sh never reached its Manticore wait: $(cat "$TEST_ROOT/$name/first.log")"
for action in apply disable; do
    if [ "$action" = apply ]; then
        kvsctl_reconfigure "$name" idle
    else
        kvsctl_reconfigure "$name" idle --manticore "$action"
    fi
    assert_failure "a second reconfigure.sh ($action) ran beside the first"
    assert_contains "$LAST_DIR/output.log" \
        "ERROR: another setup.sh, reconfigure.sh or site-manager.sh run is changing this installation (it holds $scripts_lock): wait until it is done. Nothing was changed." \
        "the second reconfigure.sh ($action) does not say why it stops: $(cat "$LAST_DIR/output.log")"
    assert_eq '' "$(cat "$LAST_DIR/docker.calls")" "the second reconfigure.sh ($action) ran docker beside the first"
    assert_not_contains "$LAST_DIR/output.log" 'manticore_manage' \
        "the second reconfigure.sh ($action) went on beside the first"
    assert_eq "$(cat "$TEST_ROOT/$name/env.before")" "$(cat "$LAST_DIR/.env")" \
        "the second reconfigure.sh ($action) changed .env beside the first"
done
kvsctl_reconfigure "$name" idle --manticore status
assert_success "reconfigure.sh --manticore status beside a run: $(cat "$LAST_DIR/output.log")"
assert_contains "$LAST_DIR/output.log" 'manticore_manage status' "the status of Manticore did not run beside a run"
for option in import-status writeback-status; do
    kvsctl_reconfigure "$name" idle "--$option"
    assert_success "reconfigure.sh --$option beside a run: $(cat "$LAST_DIR/output.log")"
    assert_not_contains "$LAST_DIR/output.log" 'ERROR' "reconfigure.sh --$option was refused beside a run"
done
echo release > "$TEST_ROOT/$name/release"
LAST_STATUS=0
wait "$first_run" || LAST_STATUS=$?
trap cleanup EXIT
assert_success "the first reconfigure.sh failed: $(cat "$TEST_ROOT/$name/first.log")"
assert_contains "$TEST_ROOT/$name/first.log" 'manticore_manage enable' "the first reconfigure.sh did not finish its run"
/usr/bin/flock --exclusive --nonblock "$scripts_lock" true ||
    fail "reconfigure.sh kept .kvs-scripts.lock after it ended"
assert_eq 600 "$(stat -c %a "$scripts_lock")" "reconfigure.sh made .kvs-scripts.lock readable by others"
# Held as setup.sh holds it, and a flock that cannot tell.
kvsctl_case scripts-lock-setup idle
LAST_DIR="$TEST_ROOT/scripts-lock-setup/docker"
: > "$LAST_DIR/.kvs-scripts.lock"
: > "$LAST_DIR/docker.calls"
set +e
(
    exec 8< "$LAST_DIR/.kvs-scripts.lock" && flock --exclusive 8
    cd "$LAST_DIR" &&
        env PATH="$LAST_DIR/bin:/usr/bin:/bin" MOCK_CALLS="$LAST_DIR/docker.calls" MOCK_STATE="$LAST_DIR/state" ./reconfigure.sh
) > "$LAST_DIR/output.log" 2>&1
LAST_STATUS=$?
set -e
assert_failure "reconfigure.sh ran beside a setup.sh run"
assert_contains "$LAST_DIR/output.log" "it holds $LAST_DIR/.kvs-scripts.lock" \
    "reconfigure.sh does not say a setup.sh run holds the lock: $(cat "$LAST_DIR/output.log")"
assert_eq '' "$(cat "$LAST_DIR/docker.calls")" "reconfigure.sh ran docker beside a setup.sh run"
kvsctl_case scripts-lock-unknown idle
LAST_DIR="$TEST_ROOT/scripts-lock-unknown/docker"
# A flock that answers the probe of the kvsctl lock and fails on this one.
# shellcheck disable=SC2016  # The stand-in reads its own arguments.
printf '#!/bin/bash\nif [ "$1" = --exclusive ]; then echo "flock: cannot lock" >&2; exit 66; fi\nexec /usr/bin/flock "$@"\n' > "$LAST_DIR/bin/flock"
chmod +x "$LAST_DIR/bin/flock"
kvsctl_reconfigure scripts-lock-unknown idle
assert_failure "reconfigure.sh went on when flock failed on .kvs-scripts.lock"
assert_contains "$LAST_DIR/output.log" \
    "ERROR: could not tell whether setup.sh, reconfigure.sh or site-manager.sh runs: flock $LAST_DIR/.kvs-scripts.lock failed with status 66. Nothing was changed." \
    "reconfigure.sh does not say it could not tell: $(cat "$LAST_DIR/output.log")"
assert_eq '' "$(cat "$LAST_DIR/docker.calls")" "reconfigure.sh ran docker when flock failed"

# Static checks retain the cryptographic and atomic-update invariants exercised
# through the full-script mocks above.
# shellcheck disable=SC2016
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    '[ "$actual_dns_names" = "$expected_dns_names" ]' \
    "certificate validation does not enforce the exact DNS SAN set"
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    'openssl verify -purpose sslserver' \
    "public certificate trust validation is missing"
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    'openssl verify -check_ss_sig' \
    "self-signed certificate signature validation is missing"
# shellcheck disable=SC2016
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    'private_public_key=$(openssl pkey' \
    "certificate/private-key pair validation is missing"
# shellcheck disable=SC2016
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    'BINARY urls <=> BINARY ${expected_url_expression}' \
    "database rollback CAS does not force a bytewise URL comparison"
assert_contains "$ROOT_DIR/docker/reconfigure.sh" \
    $'chown($temporary, (int) $uid) &&\n                chgrp($temporary, (int) $gid) &&\n                chmod($temporary, octdec($mode)) &&' \
    "file rollback does not restore ownership before special mode bits"
reconfigure_reload_count=$(grep -Fc \
    'docker exec kvs-caddy caddy reload' "$ROOT_DIR/docker/reconfigure.sh")
reconfigure_forced_reload_count=$(grep -Fc \
    'docker exec kvs-caddy caddy reload --force' \
    "$ROOT_DIR/docker/reconfigure.sh")
assert_eq "$reconfigure_reload_count" "$reconfigure_forced_reload_count" \
    "reconfigure.sh contains an unforced Caddy reload path"
[ "$reconfigure_reload_count" -gt 0 ] ||
    fail "reconfigure.sh no longer contains a Caddy reload path"

echo "PASS: Reconfigure hardening (${ASSERTIONS} assertions)"
