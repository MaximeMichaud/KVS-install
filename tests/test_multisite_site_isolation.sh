#!/bin/bash
# A command on one site must not reach the data, containers or webroot of another.
# shellcheck disable=SC2016  # Compose expands the literal fixture settings.
set -euo pipefail
export CADDY_TLS_MODE=internal
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/docker"
(cd "$root/docker" && cp --parents images.lock bin/resolve-bases.sh lib/host-validation.sh lib/kvs-php.sh init/lib/kvs-archive.sh \
    multi-site/site-manager.sh multi-site/docker-compose.site.yml.template "$work/docker")
cd "$work/docker"
manager=$PWD/multi-site/site-manager.sh
sites=$PWD/multi-site/sites
routes=$PWD/multi-site/caddy/sites
real_docker=$(type -P docker)
export work real_docker KVS_WEBROOT_BASE="$work/www"
mkdir -p kvs-archive "$sites" "$routes"
python3 "$root/tests/fixtures/kvs-prefix-archive.py" kvs-archive/KVS_media.zip
fail() { echo "FAIL: $*" >&2; [[ ! -s $work/out ]] || cat "$work/out" >&2; exit 1; }
# shellcheck disable=SC2329  # Used by the manager.
chown() { :; }
# Compose renders each configuration itself. The engine is two state files:
# containers holds "project<TAB>working directory", volumes "project<TAB>name".
# shellcheck disable=SC2329  # Used by the manager.
docker() {
    local project rest
    printf '%s\n' "$*" >> "$work/calls"
    project=$*
    project=${project##*label=com.docker.compose.project=}
    project=${project%% *}
    case "$*" in
        'ps --format {{.Names}}') echo kvs-caddy ;;
        'inspect --format '*ACME_EMAIL*' kvs-caddy') echo ACME_EMAIL=admin@example.com ;;
        'ps -a --filter '*working_dir*) awk -F '\t' -v p="$project" '$1 == p { print $2 }' "$work/containers" ;;
        'ps -a --filter '*) awk -F '\t' -v p="$project" '$1 == p { print NR }' "$work/containers" ;;
        'ps -a --format '*) cat "$work/containers" ;;
        'volume ls '*) awk -F '\t' -v p="$project" '$1 == p { print $2 }' "$work/volumes" ;;
        'compose config'|'compose --profile setup config --format json kvs-init') "$real_docker" "$@" ;;
        'compose -p '*' down -v --remove-orphans')
            project=$3
            for rest in containers volumes; do
                awk -F '\t' -v p="$project" '$1 != p' "$work/$rest" > "$work/$rest.new"
                mv "$work/$rest.new" "$work/$rest"
            done ;;
        'compose down')
            project=$("$real_docker" compose config | sed -n 's/^name: //p')
            awk -F '\t' -v p="$project" '$1 != p' "$work/containers" > "$work/containers.new"
            mv "$work/containers.new" "$work/containers" ;;
        'compose ps '*|'compose stop cron'|'compose exec '*|'compose start cron') return 0 ;;
        'compose --profile setup run '*' phpmyadmin-init') return 0 ;;
        'compose up -d mariadb'|'compose up -d'|'compose --profile setup run '*' kvs-init')
            "$real_docker" compose --profile setup config --format json >> "$work/models" ;;
        'exec kvs-caddy caddy reload '*) return 0 ;;
        *) echo "Unexpected Docker call: $*" >&2; return 90 ;;
    esac
}
export -f docker chown
reset() {
    rm -rf "$sites" "$routes" "$work/www" .env docker-compose.yml
    mkdir -p "$sites" "$routes" "$work/www"
    : > "$work/calls"; : > "$work/containers"; : > "$work/volumes"; : > "$work/models"; : > "$work/out"
}
# The .env add wrote before it recorded COMPOSE_PROJECT_NAME: the project is
# the one Compose derives from the directory, the domain without its dots.
legacy_site() {
    mkdir -p "$sites/$1"
    printf 'DOMAIN=%s\nSITE_PREFIX=kvs-%s\nMARIADB_ROOT_PASSWORD=root\nMARIADB_PASSWORD=user\n' "$1" "${1//./-}" > "$sites/$1/.env"
    cp multi-site/docker-compose.site.yml.template "$sites/$1/docker-compose.yml"
    printf 'route of %s\n' "$1" > "$routes/$1.caddy"
}

# DOMAIN is a documented setting of the installer. Left exported, Compose
# preferred it to the site's .env and mounted the other site's webroot.
reset
for domain in one.example two.example; do
    bash "$manager" add "$domain" > "$work/out" 2>&1 || fail "add $domain"
done
DOMAIN=one.example SITE_PREFIX=kvs-one-example PHP_VERSION=9.9 KVS_ADMIN_PASSWORD=fixture \
    bash "$manager" start two.example > "$work/out" 2>&1 || fail "start with another site's exported settings"
jq -se 'length == 3 and all(.[];
        ([.services[].volumes[]?.source | select(startswith("/var/www/"))] | unique) == ["/var/www/two.example"]
        and .services.mariadb.container_name == "kvs-two-example-mariadb"
        and .services["php-fpm"].build.args.PHP_VERSION != "9.9")' "$work/models" > "$work/verdict" ||
    fail "start two.example ran on the settings exported for one.example: $(jq -c '[.services["kvs-init"] | .container_name, .volumes[0].source]' "$work/models" | sort -u)"
# The admin password is meant to come from the environment.
jq -se '[.[] | .services["kvs-init"].environment.KVS_ADMIN_PASSWORD] | index("fixture")' "$work/models" >/dev/null ||
    fail "start lost KVS_ADMIN_PASSWORD"

echo "Multi-site isolation tests passed"
