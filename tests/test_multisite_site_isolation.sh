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
        'ps -a --filter '*service=dragonfly*) if [[ -e $work/dragonfly ]]; then echo old-cache; fi ;;
        'ps -a --filter '*service=memcached*) if [[ -e $work/memcached ]]; then echo new-cache; fi ;;
        'rm -f old-cache') rm "$work/dragonfly" ;;
        'rm -f new-cache') rm "$work/memcached" ;;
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

# The single-mode primary owns its domain and webroot, whatever its prefix.
# setup.sh names it without the TLD, so no project or route clashes with add.
primary() {
    printf 'DOMAIN=%s\nSITE_PREFIX=kvs-main\nCOMPOSE_PROJECT_NAME=kvs-main\n' "$1" > .env
    printf 'services: {}\n' > docker-compose.yml
    mkdir -p "$work/www/main.example"
    echo 'primary data' > "$work/www/main.example/video"
    printf 'kvs-main\tkvs-main_mariadb-data\n' >> "$work/volumes"
}
for saved in main.example '"Main.Example"'; do
    reset
    primary "$saved"
    if bash "$manager" add main.example > "$work/out" 2>&1; then fail "add took the domain of the single-mode primary ($saved)"; fi
    grep -Fq 'used by the primary site' "$work/out" || fail "add gave no reason for refusing the primary's domain"
    [[ ! -e $sites/main.example && ! -e $routes/main.example.caddy ]] || fail "refused add left files"
    bash "$manager" add other.example > "$work/out" 2>&1 || fail "add next to a single-mode primary"
done
# A site an earlier add put on that domain can go, without the webroot.
reset
bash "$manager" add main.example > "$work/out" 2>&1 || fail "add before the primary"
primary main.example
printf 'yes\ny\n' | bash "$manager" remove main.example > "$work/out" 2>&1 || fail "remove of a site on the primary's domain"
[[ $(cat "$work/www/main.example/video") == 'primary data' ]] || fail "remove deleted the webroot of the primary"
[[ ! -e $sites/main.example ]] || fail "remove kept the site directory"
# docker/.env can name a domain that no primary uses, or no longer.
reset
primary main.example
: > "$work/volumes"
bash "$manager" add main.example > "$work/out" 2>&1 || fail "add on the domain of a primary that is gone"
# Its own webroot still goes on request.
reset
primary main.example
bash "$manager" add other.example > "$work/out" 2>&1 || fail "add other.example"
printf 'yes\ny\n' | bash "$manager" remove other.example > "$work/out" 2>&1 || fail "remove other.example"
[[ ! -e $work/www/other.example ]] || fail "remove kept a webroot it was told to delete"

# Compose drops the dots of the directory name, so the sites ab.example and
# a.b.example that an earlier add created both derive the project abexample.
reset
legacy_site ab.example
legacy_site a.b.example
printf 'abexample\tabexample_mariadb-data\n' > "$work/volumes"
if printf 'yes\n' | bash "$manager" remove a.b.example > "$work/out" 2>&1; then
    fail "remove a.b.example deleted the project it shares with ab.example"
fi
[[ -s $work/volumes ]] || fail "remove a.b.example deleted the volumes of the stopped ab.example"
[[ -s $sites/a.b.example/.env && -s $routes/a.b.example.caddy ]] || fail "refused remove deleted files"
grep -Fq 'ab.example' "$work/out" || fail "remove did not name the site it protects"
printf 'abexample\t%s\n' "$sites/ab.example" > "$work/containers"
for action in stop start; do
    : > "$work/calls"
    if KVS_ADMIN_PASSWORD=fixture bash "$manager" "$action" a.b.example > "$work/out" 2>&1; then
        fail "$action a.b.example acted on the containers of ab.example"
    fi
    if grep -E '^compose (down|stop|up|--profile setup run)' "$work/calls"; then fail "$action reached the shared project"; fi
done
[[ -s $work/containers ]] || fail "stop a.b.example took down ab.example"
bash "$manager" stop ab.example > "$work/out" 2>&1 || fail "stop of the site that owns the containers"
[[ ! -s $work/containers ]] || fail "stop left the containers of ab.example"
# Naming the project of each site settles it.
printf 'COMPOSE_PROJECT_NAME=%s\n' kvs-a-b-example >> "$sites/a.b.example/.env"
printf 'yes\n' | bash "$manager" remove a.b.example > "$work/out" 2>&1 || fail "remove after naming the project"
[[ -s $work/volumes ]] || fail "remove of the renamed project deleted the volumes of ab.example"
printf 'yes\n' | bash "$manager" remove ab.example > "$work/out" 2>&1 || fail "remove of the remaining site"
[[ ! -s $work/volumes ]] || fail "remove left the site's own volumes"

# An installation reached under a former path keeps its labels: still its own.
reset
bash "$manager" add one.example > "$work/out" 2>&1 || fail "add one.example"
printf 'kvs-one-example\t%s\n' "$work/former/one.example" > "$work/containers"
bash "$manager" stop one.example > "$work/out" 2>&1 || fail "stop after the installation moved"

# A webroot can be a link to another disk: only the link goes, and remove says
# where the files it did not delete are.
reset
mkdir -p "$work/disk/one.example"
echo 'site data' > "$work/disk/one.example/video"
ln -s "$work/disk/one.example" "$work/www/one.example"
bash "$manager" add one.example > "$work/out" 2>&1 || fail "add on a linked webroot"
printf 'yes\ny\n' | bash "$manager" remove one.example > "$work/out" 2>&1 || fail "remove with a linked webroot"
[[ ! -L $work/www/one.example && -s $work/disk/one.example/video ]] || fail "remove followed the webroot link"
grep -Fq "$work/disk/one.example" "$work/out" || fail "remove reported a linked webroot as deleted and kept its files"

# Compose neither stops nor removes the container of a profile switched off, and
# both caches answer to the name "cache" on the site's network.
reset
bash "$manager" add one.example > "$work/out" 2>&1 || fail "add one.example"
sed -i 's/^COMPOSE_PROFILES=dragonfly$/COMPOSE_PROFILES=memcached/' "$sites/one.example/.env"
for action in start stop; do
    touch "$work/dragonfly" "$work/memcached"
    KVS_ADMIN_PASSWORD=fixture bash "$manager" "$action" one.example > "$work/out" 2>&1 || fail "$action after a cache change"
    [[ ! -e $work/dragonfly ]] || fail "$action left the former cache of the site running"
    [[ -e $work/memcached ]] || fail "$action removed the selected cache itself"
done
rm "$work/memcached"

# USE_WWW in .env decides the site's own address, the route the redirect.
reset
bash "$manager" add one.example > "$work/out" 2>&1 || fail "add one.example"
KVS_ADMIN_PASSWORD=fixture bash "$manager" start one.example > "$work/out" 2>&1 || fail "start"
if grep -Fq proxy-config "$work/out"; then fail "start warned about a route that agrees"; fi
sed -i 's/^USE_WWW=false$/USE_WWW=true/' "$sites/one.example/.env"
KVS_ADMIN_PASSWORD=fixture bash "$manager" start one.example > "$work/out" 2>&1 || fail "start with USE_WWW=true"
grep -Fq 'proxy-config one.example internal true' "$work/out" ||
    fail "start did not say that the route redirects www, the site's address, to the other name"
bash "$manager" proxy-config one.example internal true > "$work/out" 2>&1 || fail "proxy-config"
KVS_ADMIN_PASSWORD=fixture bash "$manager" start one.example > "$work/out" 2>&1 || fail "start"
if grep -Fq proxy-config "$work/out"; then fail "start warned after proxy-config"; fi
grep -Fq 'https://www.one.example/admin/' "$work/out" || fail "start printed another address than the site's"

echo "Multi-site isolation tests passed"
