# Network exposure and origin protection

## Default service exposure

The standard Docker Compose configuration publishes these ports:

| Service | Host binding | Container port |
| --- | --- | --- |
| Nginx, single-site mode | All host addresses, unless `HTTP_PORT` / `HTTPS_PORT` select an address | TCP 80 / 443 |
| MariaDB | `127.0.0.1` | TCP 3306 |
| Memcached or Dragonfly's Memcached interface | `127.0.0.1` | TCP 11211 |
| Manticore, when enabled | `127.0.0.1` | TCP 9306 / 9308 |
| PHP-FPM, Dragonfly's Redis interface, internal Manticore HTTP endpoint | Not published | TCP 9000 / 6379 / 8080 |

In multi-site mode, the primary Nginx has no published ports. Additional sites
do not publish database or cache ports either. Caddy publishes HTTP, HTTPS and
HTTP/3 on ports 80/TCP, 443/TCP and 443/UDP; its administration API stays inside
its container.

The loopback binding is on the **Docker host**. Database and cache services
must remain reachable over their private Docker network by PHP and other
authorized services. Setting MariaDB's internal `bind-address` to `127.0.0.1`
would prevent those containers from connecting. Containers on the same Docker
network can reach each other's listening ports, including unpublished ports.

These are the repository defaults. Compose overrides, other containers, Docker
daemon networking options and host firewall rules can change the result.
Docker documents a localhost-publication limitation for Engine versions before
28.0.0 affecting peers on the same L2 network. See
[Docker port publishing](https://docs.docker.com/engine/network/port-publishing/).

## KVS administration and backups

Follow the KVS [December alert](https://forum.kernel-video-sharing.com/topic/8111-%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F-critical-security-alert-please-act-immediately-%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F/)
and [December 24 update](https://forum.kernel-video-sharing.com/topic/8116-%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F%E2%9D%97%EF%B8%8F-kvs-security-status-as-of-dec-24/).
Keep the video and screenshot rotators off in **Settings → Content settings**
until KVS recommends otherwise. Install the [media patch](../README.md#media-processing-security)
and keep KVS, the host and the processing images up to date. Open the panel
from a bookmark. Avoid following admin links received in messages or email.

The site templates deny requests to phpMyAdmin, plugin settings and private
KVS directories before site rewrites. The file and PHP handlers check the
destination again after a rewrite. Plugin assets and the two KVS upload
endpoints remain available to the panel. Apply the site rules on satellites
too. Standalone media storage servers have different routing requirements.

Docker adds the destination checks to each location it newly renders in
`IMPORT_NGINX_REWRITES=source` mode. Deploy the matching site template with
these rules. Existing fragments and explicit files are preserved. In custom
file or PHP locations, including nested handlers and `^~` prefixes, place
the following checks before rewrites and content handlers. Use the first
line alone on a native site. The second loads the optional Docker panel policy.

```nginx
if ($kvs_private_path) { return 403; }
include /run/kvs-nginx/admin/*.conf;
```

Review custom aliases separately. The policy checks the URI, so an alias
must never map a public path to a private directory.

A 403 confirms a denial at the time of the request. To assess prior exposure,
review historical access logs, backup downloads, administrators and login
events. If credentials could have been disclosed, restrict access first, then
rotate the affected credentials and update every dependent service.

### Restrict the administration panel

For single-site Docker, set `KVS_ADMIN_ALLOWLIST=192.0.2.10,2001:db8::10`
in `.env`, replacing both example addresses with your stable client addresses.
Use individual IPv4 or IPv6 addresses separated by commas without spaces.
Recreate Nginx. An empty value leaves the panel under the existing login
policy. No vendor IP is added automatically. The rule covers `/admin` and
its children except `/admin/billings/`, `/admin/feeds/` and `/admin/api/`,
which keep their own access controls.

Check the address recorded in the Nginx access log before enabling the rule.
Never allow a shared proxy address. With Cloudflare, first verify
[Real IP](#sites-behind-cloudflare) and restrict direct access to the origin.
With Caddy multi-site, apply the restriction at the external proxy and leave
this variable empty. Keep a console available to correct a wrong address.

### Move existing Docker backups

The `kvs-init` step moves the default backup folder to a random directory
in the site's `kvs-backups` volume. It preserves the schedule and custom
paths. Check any custom path manually. It should be outside the web root and
mounted in both PHP and cron. The Nginx container has no backup volume.

Before setup or migration, make a separate, verified copy of the archives
and of `admin/data/plugins/backup/data.dat`. Allow space for the second
copy. Stop backup jobs and put the site in maintenance during the move.

#### Single-site Docker managed by kvsctl

If the site still runs a source checkout, either use the source procedure
below or [adopt the installation](../cli/README.md#taking-over-a-stack)
once before the upgrade. A site already managed by `kvsctl` must stay on
the signed upgrade path.

For an upgrade to 26.12.0, run `kvsctl update-cli` first, then review
`kvsctl check`. When ready, run `kvsctl upgrade`. After the new stack
passes its health checks, the upgrade stops Nginx, PHP-FPM and cron while
it copies and verifies the default archives. A large folder can extend
the outage. The upgrade can finish with a warning if the move fails.

Run `kvsctl private-backups --check` to check the folder from PHP-FPM and
cron, then `kvsctl doctor`. If a custom path points into the web root,
choose private storage in the plugin and move the files separately.
If the automatic move is incomplete, fix the reported
problem and run `kvsctl private-backups`, then repeat both checks. If
the services could not restart and the journal is still open, follow
the instructions from `kvsctl recover` first.

A manual rollback to an older stack without the volume can put the
archives back in `admin/data/backup`. Before confirming, ensure that
the old configuration also blocks HTTP access to that directory. Keep
the separate copy until you have verified the archives after rollback.

#### Docker from source and multi-site Docker

Update the Compose file and images together. For each additional site,
merge `docker/multi-site/docker-compose.site.yml.template` into its own
Compose file, keeping its project name, volumes and local overrides.
Check that `kvs-init`, `php-fpm` and `cron` mount the same volume at
`/var/lib/kvs-backups` within each project. Never share it between sites.

For an existing site, run the following in its Compose directory. Repeat
for the primary site and every additional site. A full setup runs the
migration automatically.

```bash
(
  set -e
  docker compose --profile setup config --quiet
  docker compose --profile setup build nginx php-fpm cron kvs-init
  docker compose stop cron nginx php-fpm
  docker compose --profile setup run --rm --no-deps \
    --entrypoint /init/docker-entrypoint.d/65-private-backups.sh kvs-init
  docker compose up -d --no-deps --force-recreate php-fpm cron nginx
)
```

If migration fails, leave the services stopped and resolve the reported
problem before repeating the step. The step waits up to ten minutes for a
backup that is still being written, then stops without moving anything. It
checks SHA-256 hashes before changing the settings and removing the old
files. Conflicting copies are retained.
Verify the archive list and create a test backup under **Plugins → Backup**.
For a move, restore or rollback, keep the volume together with the plugin
settings. A web root copy alone no longer includes the archives. When a site
from another server starts on an empty volume, the step creates its folder
empty. Copy the archives of the old volume into that folder. Removing
the volume with `docker compose down -v` destroys them.

## Requests to the IP address or an unknown domain

New installations reject these requests by default:

- Nginx closes HTTP connections with its `444` behavior. It sends no HTTP status,
  site content or canonical-domain redirect; curl normally reports an empty reply.
- With missing or unknown TLS SNI, Nginx rejects the TLS handshake before
  presenting a site certificate. This requires Nginx 1.19.4 or later.
- A valid SNI with an unknown or missing HTTP Host is also rejected.
- Caddy closes HTTP connections for unmatched domains. It only proxies configured
  site names, and active upstream health checks send the configured Host header.

Configured domain names keep their normal site routing, canonical redirects and
HTTP ACME challenge endpoint. The bare-metal installer also installs default
HTTP and TLS rejection servers.

The Docker entrypoint regenerates the Nginx configuration from the template at
startup. Existing deployments must update the repository and rebuild/recreate
Nginx to use the changed entrypoint and templates. Existing Caddy site files must
also be regenerated by `site-manager.sh` so their active health checks carry the
Host header. Existing additional-site Compose files must also use the updated
Nginx health check from `docker-compose.site.yml.template`, which sends the domain
as Host. Editing only a generated `kvs.conf` is not persistent across recreation.

## Sites behind Cloudflare

For Docker single-site installations reached directly from Cloudflare, set
`CLOUDFLARE_ENABLED=true` in `docker/.env`, then run `./reconfigure.sh` from
`docker/`. This requires an image and `nginx.conf` that support the option:
upgrade the stack with `kvsctl upgrade`, or rebuild Nginx on a source checkout,
before enabling it. `kvsctl update-cli` only updates the CLI binary.

The entrypoint generates `/run/kvs-nginx/cloudflare-realip.conf`, included by
the read-only main configuration. It trusts only the shipped Cloudflare IPv4
and IPv6 ranges and reads `CF-Connecting-IP`. No runtime download, DNS change,
TLS change or firewall change is performed. The default, an absent or empty
setting, and `false` generate no Cloudflare configuration; other values are
rejected. Change `.env` and recreate Nginx to apply a new value: reload and
restart alone retain the environment the container was created with.

The generated fragment is not in a persistent volume. Upgrades keep an
explicit `.env` choice, rollbacks restore their main configuration, and a
recreated container cannot inherit a fragment from the newer image. Restoring
an archived `.env` restores its Cloudflare choice. An upgrade on the same
version is not a general reconfiguration command; use `reconfigure.sh` to
apply a changed setting.

Manual Real IP directives in `nginx.conf` or `conf.d` are not migrated or
removed automatically. Before enabling the option, move only the equivalent
manual Cloudflare activation to `.env` and preserve any other custom settings.
Conflicting directives stop startup with the Nginx diagnostic. A locally
edited release file also blocks `kvsctl upgrade` unless its replacement is
explicitly allowed; `.env` does not automatically migrate those edits.

This option does not configure an intermediate HAProxy or Caddy. Nginx must
see a Cloudflare address as its peer for the supplied trust list to apply.
`CLOUDFLARE_ENABLED=true` is refused in Caddy multi-site mode. The standalone
installation keeps its existing manual configuration.

Rejecting unknown names prevents a basic IP scan from revealing the site's
domain. It does **not** require requests to come through Cloudflare. A client
that already knows the domain can send the correct Host and TLS SNI directly to
the origin. Nginx `set_real_ip_from` directives only identify trusted forwarding
proxies; they are not an access allowlist.

For an origin that must accept public web traffic only through Cloudflare:

- Restrict inbound web ports to Cloudflare's published IPv4 and IPv6 ranges at
  the provider firewall/security group or at the Docker-aware host firewall.
  Keep the ranges current and scope the rules to web traffic so management
  access and container-to-container traffic remain usable.
- Account for all public endpoints, including Caddy's UDP 443 if enabled, and
  any extra host bindings or load balancers.
- Plan ACME certificate issuance and renewal before restricting traffic.
  HTTP validation must still reach its challenge through the configured route;
  DNS validation is another option.
- Consider Authenticated Origin Pulls with a certificate specific to the zone
  or hostname for origin authentication. Cloudflare's shared AOP certificate
  establishes Cloudflare network membership, not an exclusive account identity.

The installer does not install Cloudflare-only firewall rules automatically:
it also supports sites without Cloudflare and origins behind other proxies.
Docker-published traffic can bypass ordinary UFW `INPUT` rules. The correct
enforcement point depends on Docker's iptables or nftables backend; do not flush
Docker's generated rules. See [Docker firewall behavior](https://docs.docker.com/engine/network/packet-filtering-firewalls/),
[Cloudflare origin IP restrictions](https://developers.cloudflare.com/fundamentals/concepts/cloudflare-ip-addresses/)
and [Authenticated Origin Pulls](https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/explanation/).

HTTP rejection and a host firewall do not stop a volumetric attack from filling
the origin's upstream connection. Provider-side filtering and DDoS protection
are needed for that threat. An origin IP may also already be discoverable from
DNS history, other services or past records.

## Verification

From the deployment's `docker` directory, inspect the effective bindings without
printing the database credentials stored in the environment:

```bash
docker compose ps -q | xargs -r docker inspect \
    --format '{{.Name}} {{json .HostConfig.PortBindings}}'
```

Check exposure from a separate machine as well as locally. A bare-IP HTTP request
should close without a redirect; HTTPS with unknown SNI should fail its handshake.
For a Cloudflare-only deployment, a direct connection with the **correct** Host
and SNI must also fail, while requests through Cloudflare and certificate renewals
must continue working.

Repository validation uses synthetic sites and disposable containers:

```bash
bash tests/test_origin_security.sh
bash tests/integration_origin_security.sh
```

The integration test runs the nginx `docker/images.lock` pins and the Caddy
image of the multi-site front end; `tests/run-integration.sh` pulls them and
runs it, as CI does. It checks real HTTP/TLS behavior, configured domains, ACME,
configuration regeneration, container restart and Caddy health checks. It does
not alter a running deployment or its host firewall.

## Internal HTTPS with self-signed certificates

In single-site mode, the site's domain resolves to NGINX inside the Docker
network. Native KVS storage checks first request the site's protected URL,
so that certificate must be trusted even when the storage server itself uses
a publicly trusted certificate.

With `SSL_PROVIDER=selfsigned`, NGINX publishes its public certificate in the
`internal-tls` volume. PHP and cron mount this volume read-only, install the
certificate in their system trust store before starting, and refresh it when
it changes. The private key stays in `acme-certs`, which application containers
do not mount. Trust comes from the local installation, never from an unverified
HTTPS connection. The `docker/tls` directory must accompany the Compose files.

New storage servers can keep **Skip SSL certificate verification** unchecked.
KVS still checks certificate validity and hostnames, including after redirects.
Recreating the containers preserves trust. NGINX renews its self-signed
certificate within the last seven days of validity; its certificate monitor
checks every five minutes, and application trust refreshes every two seconds.
A replacement can briefly fail verification while the consumers refresh.
Missing or invalid trust never falls back to disabling verification.
Only a certificate that cannot sign others becomes trust: a self-signed
certificate must say `CA:FALSE` in its basic constraints. One marked as a CA
(`CA:TRUE`, the `openssl req -x509` default), or one without basic
constraints, which OpenSSL accepts as the issuer of other certificates when
its key usage allows certificate signing and GnuTLS (the `wget` of the PHP-FPM
and cron images) accepts in any case, is refused, since whoever holds its key
could then issue a certificate for any host. NGINX replaces such a
self-signed pair, which installations before 26.10.0 generated, with a new one
when it starts, and keeps the old one next to it as `cert.pem.replaced-<time>`
and `key.pem.replaced-<time>`. An NGINX image older than the `docker/tls`
directory does not replace it: it publishes no trust and says so, and PHP and
cron start without the internal trust (after waiting two minutes when the old
publication is still there) until NGINX runs an image of the same release.

When `reconfigure.sh` explicitly switches a direct site to self-signed TLS,
it validates the replacement before saving the previous files in a private
`replaced.XXXXXX` directory beside the live pair. It prints that directory
inside the NGINX container so the operator can recover the files.

If direct ACME issuance is pending, PHP and cron can start before NGINX
publishes its fallback leaf. They install that leaf when it passes the same
checks and remove its trust when NGINX publishes the issued certificate.

At startup NGINX uses a certificate issued by a CA only when it is valid,
matches its key and names exactly the site: `example.com` and
`www.example.com`, or the single name of a subdomain. It keeps any other one,
such as a wildcard, next to the self-signed pair it generates, under the same
`.replaced-<time>` names, and says so in its log.

A retained CA-issued certificate keeps using the normal CA store. To use a
private development CA, explicitly mount its public `.crt` file under
`/usr/local/share/ca-certificates/` in both PHP and cron; startup loads it as
well. Never mount its private key. Public ACME certificates and Caddy's
multi-site certificate handling remain separate; this change does not install
or distribute Caddy's internal CA.

For an existing single-site installation, update the installer checkout, then
rebuild and recreate the three services from its `docker` directory, retaining
the installation's usual Compose files and environment:

```bash
docker compose build nginx php-fpm cron
docker compose up -d --no-deps --force-recreate php-fpm cron nginx
```

This installs internal trust without changing storage records. To also apply
the current `.env` configuration and re-enable verification on every existing
storage row, `./reconfigure.sh` now checks actual TLS from both PHP and cron
before clearing the old self-signed exception. Reconfiguration has its usual
broader effects on URLs and services; review the current `.env` first. Custom
web-server images or entrypoints must retain the publication and reload hooks.

The regression test uses an internal Docker network, synthetic media, and
disposable volumes. Build the NGINX test image and supply existing PHP images
with PHP/cURL, OpenSSL and `update-ca-certificates` installed:

```bash
docker build -t kvs-internal-tls-nginx-test:local docker/nginx
KVS_TLS_TEST_PHP_IMAGE=your-php-image \
KVS_TLS_TEST_CRON_IMAGE=your-cron-image \
    python3 tests/integration_internal_tls.py
```

It checks strict PHP CLI and FPM transfers, fresh startup, restarts, recreation,
certificate replacement and renewal, CA-issued certificate retention, missing
or corrupt publications, and rejection of unknown, expired or wrong-host
certificates. It also proves that the same PHP runtime fails with cURL 60 when
the trust bootstrap is omitted.
