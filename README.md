# KVS-install

[![ShellCheck](https://github.com/MaximeMichaud/KVS-install/workflows/ShellCheck/badge.svg)](https://github.com/MaximeMichaud/KVS-install/actions?query=workflow%3AShellCheck)
[![Codacy Badge](https://app.codacy.com/project/badge/Grade/183a53d1a8ea49619c49d6fc2514c237)](https://app.codacy.com/gh/MaximeMichaud/KVS-install/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade)
[![made-with-bash](https://img.shields.io/badge/-Made%20with%20Bash-1f425f.svg?logo=image%2Fpng%3Bbase64%2CiVBORw0KGgoAAAANSUhEUgAAABgAAAAYCAYAAADgdz34AAAAGXRFWHRTb2Z0d2FyZQBBZG9iZSBJbWFnZVJlYWR5ccllPAAAAyZpVFh0WE1MOmNvbS5hZG9iZS54bXAAAAAAADw%2FeHBhY2tldCBiZWdpbj0i77u%2FIiBpZD0iVzVNME1wQ2VoaUh6cmVTek5UY3prYzlkIj8%2BIDx4OnhtcG1ldGEgeG1sbnM6eD0iYWRvYmU6bnM6bWV0YS8iIHg6eG1wdGs9IkFkb2JlIFhNUCBDb3JlIDUuNi1jMTExIDc5LjE1ODMyNSwgMjAxNS8wOS8xMC0wMToxMDoyMCAgICAgICAgIj4gPHJkZjpSREYgeG1sbnM6cmRmPSJodHRwOi8vd3d3LnczLm9yZy8xOTk5LzAyLzIyLXJkZi1zeW50YXgtbnMjIj4gPHJkZjpEZXNjcmlwdGlvbiByZGY6YWJvdXQ9IiIgeG1sbnM6eG1wPSJodHRwOi8vbnMuYWRvYmUuY29tL3hhcC8xLjAvIiB4bWxuczp4bXBNTT0iaHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wL21tLyIgeG1sbnM6c3RSZWY9Imh0dHA6Ly9ucy5hZG9iZS5jb20veGFwLzEuMC9zVHlwZS9SZXNvdXJjZVJlZiMiIHhtcDpDcmVhdG9yVG9vbD0iQWRvYmUgUGhvdG9zaG9wIENDIDIwMTUgKFdpbmRvd3MpIiB4bXBNTTpJbnN0YW5jZUlEPSJ4bXAuaWlkOkE3MDg2QTAyQUZCMzExRTVBMkQxRDMzMkJDMUQ4RDk3IiB4bXBNTTpEb2N1bWVudElEPSJ4bXAuZGlkOkE3MDg2QTAzQUZCMzExRTVBMkQxRDMzMkJDMUQ4RDk3Ij4gPHhtcE1NOkRlcml2ZWRGcm9tIHN0UmVmOmluc3RhbmNlSUQ9InhtcC5paWQ6QTcwODZBMDBBRkIzMTFFNUEyRDFEMzMyQkMxRDhEOTciIHN0UmVmOmRvY3VtZW50SUQ9InhtcC5kaWQ6QTcwODZBMDFBRkIzMTFFNUEyRDFEMzMyQkMxRDhEOTciLz4gPC9yZGY6RGVzY3JpcHRpb24%2BIDwvcmRmOlJERj4gPC94OnhtcG1ldGE%2BIDw%2FeHBhY2tldCBlbmQ9InIiPz6lm45hAAADkklEQVR42qyVa0yTVxzGn7d9Wy03MS2ii8s%2BeokYNQSVhCzOjXZOFNF4jx%2BMRmPUMEUEqVG36jo2thizLSQSMd4N8ZoQ8RKjJtooaCpK6ZoCtRXKpRempbTv5ey83bhkAUphz8fznvP8znn%2B%2F3NeEEJgNBoRRSmz0ub%2FfuxEacBg%2FDmYtiCjgo5NG2mBXq%2BH5I1ogMRk9Zbd%2BQU2e1ML6VPLOyf5tvBQ8yT1lG10imxsABm7SLs898GTpyYynEzP60hO3trHDKvMigUwdeaceacqzp7nOI4n0SSIIjl36ao4Z356OV07fSQAk6xJ3XGg%2BLCr1d1OYlVHp4eUHPnerU79ZA%2F1kuv1JQMAg%2BE4O2P23EumF3VkvHprsZKMzKwbRUXFEyTvSIEmTVbrysp%2BWr8wfQHGK6WChVa3bKUmdWou%2BjpArdGkzZ41c1zG%2Fu5uGH4swzd561F%2BuhIT4%2BLnSuPsv9%2BJKIpjNr9dXYOyk7%2FBZrcjIT4eCnoKgedJP4BEqhG77E3NKP31FO7cfQA5K0dSYuLgz2TwCWJSOBzG6crzKK%2BohNfni%2Bx6OMUMMNe%2Fgf7ocbw0v0acKg6J8Ql0q%2BT%2FAXR5PNi5dz9c71upuQqCKFAD%2BYhrZLEAmpodaHO3Qy6TI3NhBpbrshGtOWKOSMYwYGQM8nJzoFJNxP2HjyIQho4PewK6hBktoDcUwtIln4PjOWzflQ%2Be5yl0yCCYgYikTclGlxadio%2BBQCSiW1UXoVGrKYwH4RgMrjU1HAB4vR6LzWYfFUCKxfS8Ftk5qxHoCUQAUkRJaSEokkV6Y%2F%2BJUOC4hn6A39NVXVBYeNP8piH6HeA4fPbpdBQV5KOx0QaL1YppX3Jgk0TwH2Vg6S3u%2BdB91%2B%2FpuNYPYFl5uP5V7ZqvsrX7jxqMXR6ff3gCQSTzFI0a1TX3wIs8ul%2Bq4HuWAAiM39vhOuR1O1fQ2gT%2F26Z8Z5vrl2OHi9OXZn995nLV9aFfS6UC9JeJPfuK0NBohWpCHMSAAsFe74WWP%2BvT25wtP9Bpob6uGqqyDnOtaeumjRu%2ByFu36VntK%2FPA5umTJeUtPWZSU9BCgud661odVp3DZtkc7AnYR33RRC708PrVi1larW7XwZIjLnd7R6SgSqWSNjU1B3F72pz5TZbXmX5vV81Yb7Lg7XT%2FUXriu8XLVqw6c6XqWnBKiiYU%2BMt3wWF7u7i91XlSEITwSAZ%2FCzAAHsJVbwXYFFEAAAAASUVORK5CYII%3D)](https://www.gnu.org/software/bash/)
[![GNU Licence](https://img.shields.io/badge/License-GPLv3-blue.svg)](https://github.com/MaximeMichaud/KVS-install/blob/main/LICENSE)

This script automates the setup and configuration of Kernel Video Sharing (KVS), ensuring **optimal performance** and **security** with minimal dependencies and **stable** LTS packages.

We strongly recommend all users to thoroughly read this README.md to fully understand the features, limitations, and development aspects of the script.


## Usage

Run this command as root.

```bash
curl -fsSL https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/kvs-install.sh -o kvs-install.sh && bash kvs-install.sh
```

The script will prompt you to choose between:

1. **Docker (recommended)** - Containerized installation with Docker Compose
2. **Standalone** - Traditional installation directly on the server

With the default PHP runtime, Docker setup supports KVS 6.2.1 and newer. For older unencoded files,
an explicit `KVS_PHP_VERSION` can select a Docker runtime if the files support it.
Standalone installs PHP 7.4 for KVS 6.2.0 and older. Previous installer tests
included KVS 5.5.1, 6.1.2, 6.2.1, 6.3.2, 6.4.0 and 7.0.2.

### Docker Installation

Docker installation is the recommended method. It provides:

- Isolated environment with all dependencies
- Easy updates and rollbacks
- Consistent configuration across environments
- Dragonfly cache (faster than Memcached)

Requirements:

- Docker with the Compose plugin (both installed by the script when Docker is missing; a Docker without the Compose plugin stops the installer). `setup.sh` needs Docker Compose 2.10.0 or newer, which it checks before it touches the installation: an older one lacks `docker compose up --pull`, which it starts the services with, or lets `.env` override the values it passes to Compose (2.8.0 and 2.9.0). Multi-site mode needs 2.24.4 or newer, an installation on which [kvsctl](#upgrading-the-docker-stack-with-kvsctl-preview) has installed a release 2.19.0 or newer, the first that applies the `build: !reset null` of its release override (2.18 reads it as a build from a directory named `null`), `setup.sh --resume-import` 2.32.2 or newer, the first whose `docker compose run` takes `--pull`, and `reconfigure.sh --manticore enable` or `disable` 2.13.0 or newer, the first whose `docker compose run` takes `--build`, which `reconfigure.sh` checks before it changes anything
- The Docker buildx plugin, when `setup.sh` builds the images (on a source checkout; an installation running the images of a kvsctl release builds none): the PHP-FPM and cron images only build with BuildKit, so `setup.sh` checks for the plugin before it touches the installation and refuses `DOCKER_BUILDKIT=0`. The Docker the installer sets up when Docker is missing (get.docker.com) includes it; a distribution's Docker may need its `docker-buildx` package
- KVS archive file (`KVS_X.X.X_[domain.tld].zip`) in `/root`

The script will:

1. Install Docker if not present
2. Clone the repository to `/opt/kvs`
3. Configure environment variables automatically
4. Generate secure database passwords
5. Start all services via Docker Compose

Database, cache and search ports are bound to host loopback; Nginx rejects requests for unknown hosts instead of disclosing the site. See [network exposure and origin protection](docker/SECURITY.md) for the defaults, Cloudflare requirements and deployment checks.

Rerunning `setup.sh`, performing a stack upgrade or issuing a multi-site start stops cron and interrupts any conversion in progress. Afterwards, check the background tasks list in the KVS admin panel. The panel offers a restart only for a task KVS has marked as failed.

MariaDB gets ten minutes to shut down (`MARIADB_STOP_GRACE_PERIOD` in `.env`, a duration with its unit, such as `600s` or `15m`), where Docker kills a container 10 seconds after asking it to stop: `docker compose stop`, `down` and `restart` and `docker stop` wait up to that long, so a server with a large buffer pool flushes its changed pages instead of leaving a crash recovery to the next start. A container keeps the value it was created with until `docker compose up -d` recreates it. A stop during the first start of an import, while MariaDB still loads the dump, ends the load at once instead; run the import again with `VOLUME_CHOICE=1` to replace the partial database. A reboot or a power-off can allow less. `dockerd` stops every container with its own grace period and waits for the longest one plus 5 seconds (or its `--shutdown-timeout`, 15 seconds, when that is longer), but systemd only gives `docker.service` its stop timeout, `DefaultTimeoutStopSec` (90 seconds unless the distribution changes it: the unit Docker ships sets none), then kills `dockerd`; what still runs gets a last SIGTERM at the end of the shutdown and SIGKILL after the same timeout. With `"live-restore": true` in `/etc/docker/daemon.json`, `dockerd` stops without stopping the containers, and MariaDB only gets that last SIGTERM. Before rebooting a busy server, stop the stack with `docker compose stop` in the `docker` directory and start it again with `docker compose start` once the server is back (the restart policy leaves the containers stopped by hand stopped at boot), or, without live-restore, let systemd wait for Docker longer than the grace period:

```bash
mkdir -p /etc/systemd/system/docker.service.d
printf '[Service]\nTimeoutStopSec=11min\n' > /etc/systemd/system/docker.service.d/stop-timeout.conf
systemctl daemon-reload
```

#### Logs

Each container, the one-shot `kvs-init` and `phpmyadmin-init` included, keeps what it prints (`docker compose logs <service>`) in at most `DOCKER_LOG_MAX_FILE` json-file logs of `DOCKER_LOG_MAX_SIZE` each, 3 files of `10m` by default. These containers use json-file even where `/etc/docker/daemon.json` sets another `log-driver`, such as `journald` or a driver that ships the logs to a collector: to keep it, give each service its own `logging` in `docker-compose.override.yml`, which then replaces the cap.

Nginx writes the requests and errors of the site to `<domain>.access.log` and `<domain>.error.log` in `/var/log/nginx` and rotates them itself, in single-site and multi-site, without the host's `logrotate`: a log that reaches `NGINX_LOG_MAX_SIZE` (default `100M`, a `k`, `M` or `G` suffix counting in powers of 1024, checked every `NGINX_LOG_CHECK_INTERVAL` seconds, default `60`) is renamed and Nginx reopens its logs, so no line is lost. The renamed log is gzip-compressed once Nginx no longer writes to it, and the `NGINX_LOG_KEEP` newest generations are kept (default `20`, `<domain>.access.log.1.gz` being the newest). The history kept follows the size of the logs, not their age: a busy site keeps more of it with a larger `NGINX_LOG_KEEP`, and each compressed generation takes a fraction of `NGINX_LOG_MAX_SIZE`. `NGINX_LOG_MAX_SIZE=0` turns the rotation off.

The busiest logs of the other containers have a bound as well: PHP-FPM hands PHP errors to its container output, Manticore sends its query log there, and the cron container keeps what the KVS cron task prints in `/var/log/cron.log`, which becomes `cron.log.1` once past 10 MiB, replacing the previous one.

Set these variables in `docker/.env`, or in the `.env` of an additional multi-site site; the multi-site Caddy proxy keeps the defaults. Docker applies logging options when it creates a container, so an existing installation rebuilds its images, which carry these rotations, and recreates its containers from its `docker` directory:

```bash
docker compose build
docker compose up -d
```

Once kvsctl has installed a release, the services run the images of that release, and neither `docker compose build` nor `setup.sh` builds any of them (`setup.sh` says `its image is pinned, nothing to build`): the rotations come with the images of a release, which `kvsctl upgrade` installs, and `docker compose up -d` alone applies a changed cap.

In multi-site, the Caddy proxy belongs to a Compose project of its own, which these commands leave as it is: `./multi-site/site-manager.sh caddy-start`, run from the same directory, recreates it with the cap. An additional site runs the `docker-compose.yml` copied from `multi-site/docker-compose.site.yml.template` when it was added: copy the template over it again, carrying over any local change, then run the same commands in `multi-site/sites/<domain>`. Its site logs then live in a volume, as those of the main site do; the ones it wrote before stay in the replaced container and go with it.

Troubleshooting: the requests of the site are in `<domain>.access.log` (`docker compose exec nginx tail -F /var/log/nginx/example.com.access.log`, which keeps following the log across a rotation), not in `access.log`, which is the container output shown by `docker compose logs nginx`.

#### Cloudflare visitor IPs

For Docker single-site connections directly from Cloudflare, set `CLOUDFLARE_ENABLED=true` in `docker/.env`, then run `./reconfigure.sh` from `docker/`. Install a release whose Nginx image supports the option first (`kvsctl upgrade`), or rebuild Nginx on a source checkout. `kvsctl update-cli` alone does not update Nginx.

The setting activates the supplied Cloudflare ranges and `CF-Connecting-IP` through a generated fragment inside the container. The main `nginx.conf` stays read-only, and the fragment is not stored in a persistent volume. Upgrades keep your `.env` choice; a rollback restores its matching configuration. The default is `false`; absent or empty also means `false`. Recreate the container after editing `.env`: reload and restart alone keep its previous environment.

Keep a single Real IP configuration: existing manual directives are preserved and can conflict with the automatic activation. This option does not configure HAProxy and is not supported in Caddy multi-site mode. See [Cloudflare behavior and migration](docker/SECURITY.md#sites-behind-cloudflare).

#### Cache connections

New Docker installations connect PHP and cron directly to `cache:11211` on
that site's private network. The service alias selects the enabled
Dragonfly or Memcached backend. The loopback relay remains available for
components that still require `127.0.0.1:11211`; normal configured cache
operations bypass it.

Rerunning `setup.sh` preserves the cache host and port when `setup.php` already
uses the container's project path, including custom loopback relays configured
only in the PHP and cron services. Imports already using that path are preserved
as well; fresh archives and imports from another path adopt the direct route.

For an existing single-site installation managed by `kvsctl`, install a
signed release that enables the direct cache migration:

```bash
kvsctl update-cli
kvsctl check
kvsctl upgrade
```

Updating the CLI alone does not migrate the site. During the stack upgrade,
`kvsctl` verifies direct cache access, migrates only an unambiguous literal
loopback host using port 11211, and journals the old host. A failed upgrade,
`kvsctl recover`, or `kvsctl rollback` restores it. Disabled caches, custom
hosts, ports and computed PHP settings stay unchanged. KVS-install manages
this migration through `kvsctl`.

#### Upload request buffering

Docker single-site and multi-site Nginx use `client_body_buffer_size 10m` in
`docker/nginx/nginx.conf`. This holds the default 9 MiB KVS upload chunk and
its multipart fields in memory, avoiding an extra Nginx temporary-file write
for each chunk. The previous implicit Nginx default was 8 or 16 KiB.

This is a per-request buffer, not a video size limit. Larger request bodies
can still spill to disk; a `client request body is buffered to a temporary
file` warning alone does not mean the upload failed. The existing
`client_max_body_size 2048M` still limits each HTTP request, not a video
assembled from smaller chunks. Custom KVS chunk sizes may need a different
buffer. Budget roughly 10 MiB per simultaneously buffered upload request;
PHP can still write its own upload temporary files.

For an existing source checkout, update `docker/nginx/nginx.conf`, then run
`docker compose up -d --no-deps --force-recreate nginx` from `docker/` (or the
additional site's directory). No image rebuild is needed: the file is bind
mounted. Recreation also picks up a file replaced by Git, which a reload can
miss when the old inode remains mounted. Schedule recreation outside active
uploads because it closes the existing Nginx connections. Verify with
`docker compose exec -T nginx nginx -T` and inspect `client_body_buffer_size`.
For a release-managed stack, use `kvsctl upgrade` once a signed stack release
contains this configuration; updating the CLI alone does not install it.

#### PHP-FPM capacity

The Docker PHP-FPM image sizes the web pool at each start, using the smaller
of total host RAM and the visible cgroup v1/v2 memory limits. It uses capacity,
not free RAM, so an unchanged machine gets the same pool after a restart.
`PHP_FPM_MEMORY_PERCENT=25` budgets a quarter of that capacity for PHP workers,
leaving room for MariaDB, cache, search and the OS. With the default estimate
`PHP_FPM_PROCESS_MEMORY_MB=64`, a 16 GiB budget source gives 64 workers, with
16 started, 8 minimum spare and 32 maximum spare. These are estimates, not
memory reservations: adjust the worker estimate to observed memory use.
`PHP_MEMORY_LIMIT` is a per-request ceiling, not this worker estimate.

A busy worker can hold a database connection, so the automatic worker count
is capped at `PHP_FPM_MAX_CHILDREN_CAP=128`, below MariaDB's default of 151
connections; a 64 GiB host gets 128 workers rather than 256. Raise the cap
together with MariaDB's `max_connections`. An explicit
`PHP_FPM_MAX_CHILDREN` is never capped, and an explicit start or spare value
above the cap raises the automatic count to it, within the memory budget.

Set `PHP_FPM_MAX_CHILDREN`, `PHP_FPM_START_SERVERS`,
`PHP_FPM_MIN_SPARE_SERVERS` and `PHP_FPM_MAX_SPARE_SERVERS` in `docker/.env`
(or the site's `.env` in multi-site mode) to positive integers to override
the calculation; `auto` or empty selects automatic values. The entrypoint
rejects inconsistent values before starting PHP. On a host with multiple
sites, divide the memory percentage between them or give each PHP container
a memory limit; automatic sizing cannot discover other sites' budgets.

The startup log reports the capacity and all four values. After editing the
environment, recreate PHP with `docker compose up -d --no-deps php-fpm`;
`docker compose restart` does not load changed environment variables.
Verify the configuration actually loaded by FPM with
`docker compose exec -T php-fpm php-fpm -tt`.

Existing installations need a PHP-FPM image containing this change. For a
source-built stack, build it with `docker compose build php-fpm` before
recreating PHP. Release-pinned stacks need a stack release containing the
change through `kvsctl upgrade`. Existing additional multi-site sites also
need the updated Compose template to forward settings from their `.env`;
carry over local changes when updating that file. Older Compose files still
get automatic sizing from the new image's defaults.

#### IonCube

The ionCube loader ships in every PHP-FPM and cron image, and `IONCUBE` in `docker/.env` decides whether it runs. The containers read it when they start, so a change takes `docker compose up -d`, not a rebuild. `yes`, `true`, `1` and `on`, in any case, enable the loader, and so does an empty value; anything else disables it, and a value other than `no`, `false`, `0`, `off` and `disabled` is reported as a warning in the container log. `setup.sh` sets it from the encoding of the site's files: IonCube encoded files need the loader.

With the loader disabled, the PHP-FPM entrypoint turns on opcache JIT on PHP 8 and newer (the loader and JIT do not run together), which `setup.sh` used to append to `docker/php/php.ini`.

Both installers select **PHP 8.3 for KVS 7.0.3 and newer**. These archives can contain files encoded for PHP 8.2, which cannot run on PHP 8.1. With a compatible loader, that encoding [runs on PHP 8.3](https://blog.ioncube.com/2026/06/08/ioncube-loader-running-existing-encoded-files-on-future-php-versions/), the runtime [KVS recommends for 7.0.3](https://www.kernel-video-sharing.com/en/news/148/). KVS 6.2.1 through 7.0.2 keeps PHP 8.1. `KVS_PHP_VERSION` remains an explicit override; the installer warns that the chosen runtime must support the archive's encoding.

For an existing installation managed by `kvsctl`, `setup.sh` preserves the current PHP series and reports the upgrade needed. Set `PHP_VERSION=8.3` in `docker/.env` and run `kvsctl upgrade` to install matching PHP-FPM and cron images. Updating the CLI alone does not change the PHP runtime.

An additional site added with `docker/multi-site/site-manager.sh add <domain>` follows the same rules, from the archive the site's init installs: the PHP series of its release, `IONCUBE` from its files, `KVS_PHP_VERSION` as an override, and a refusal of KVS 6.2.0 and older. A webroot that an earlier `remove` kept decides first, since the site's init runs the KVS it holds: its `admin/include/version.php` gives the PHP series and its `admin/include/functions_base.php` gives `IONCUBE`. With one regular `KVS_*.zip` in `docker/kvs-archive/`, its name may differ from the domain. With several, the Docker installer, setup and add select the unique filename ending in `[domain].zip`, ignoring domain case. Each new site records the resolved file in its `archive.zip` symlink, including when add uses `KVS_ARCHIVE_DIR`. Its init mounts only that file, read-only, as `/kvs-archive/KVS_site.zip`. A symbolic link named `KVS_*.zip` in the shared directory must be replaced with the regular archive. If the host archive moves, repair the site link. Before stopping cron, start inspects the effective Compose bind with jq. An older site with a directory bind and several archives is refused with the expected file and the steps to change only that volume. Set these variables on the add command line only, as in `KVS_PHP_VERSION=8.3 IONCUBE=NO ./site-manager.sh add example.com`: add writes them to the site's `.env`, which `start` uses, and the other commands ignore an exported `IONCUBE`. `start`, `stop` and `remove` also ignore any exported variable that the site's `.env` sets, such as a `DOMAIN` left over from the installation of another site.

Before publishing a route, the multi-site manager checks for hostnames already served by generated site blocks and by supported top-level file and snippet imports in `docker/multi-site/caddy/sites/`, including positional arguments. When adding custom routes, check the main Caddyfile, addresses built from environment placeholders, variadic or block import arguments, and absolute imports outside `/etc/caddy/sites/` separately. These forms are outside the collision check.
Hand-written routes for localhost, IP literals or a nested `tls { issuer internal }` block still need a usable contact unless they use a recognized exemption such as `tls internal`.

Mutating manager commands hold `kvsctl/lock` shared. Commands that change the proxy also hold `docker/.kvs-scripts.lock` exclusively, even on different domains. A second proxy change is refused immediately. A long `site-manager.sh start` holds both installation locks while it runs, so setup, reconfiguration and mutating kvsctl commands must wait until it finishes and then retry.

#### Media processing security

The PHP-FPM and cron images rebuild Debian's FFmpeg packages with the
MagicYUV and TDSC decoders disabled in `libavcodec`. This also protects
`ffprobe` and direct calls to `/usr/bin/ffmpeg`; changing command-line
options cannot re-enable those decoders. H.264, HEVC and AV1 remain
supported. ImageMagick additionally rejects PostScript, EPS, PDF and XPS,
including documents renamed as ordinary images, while preserving the
distribution's resource limits and JPEG, PNG, WebP and AVIF support.

Install a stack release containing these protections with `kvsctl upgrade`,
or rebuild **both** `php-fpm` and `cron` and recreate them on a source
installation. Updating only the host packages or the CLI does not update
these containers. From the site's Compose directory, verify each image:

```sh
docker compose exec -T -u www-data php-fpm kvs-media-security-check
docker compose exec -T -u www-data cron kvs-media-security-check
```

The check uses synthetic media and runs during every image build as well.
Apply the [official KVS media security patch](https://kernel-scripts.com/updates/media-security-6.3.0-7.0.3_patch.zip)
to the CMS separately; this image update does not overwrite site files.
Standalone installations and remote conversion servers need their own
updates or mitigations. See the [release procedure](docs/releasing.md#media-security-builds)
for how the media packages and policies are built and checked.

#### yt-dlp

KVS runs yt-dlp in the PHP-FPM container (the Grabbers plugin page) and in the cron container (the imports). Both images carry the yt-dlp release their Dockerfiles pin, checked against the sha256 the release publishes: the build yt-dlp makes for Linux on the server's architecture, which brings its own Python and the optional libraries yt-dlp uses, browser impersonation (`curl_cffi`) included. Sites change what yt-dlp parses, and an old release stops downloading from them, so the cron container looks for a newer release when it starts and every Sunday at 04:00 UTC, and installs it in the `yt-dlp` volume once its sha256 is the one the release publishes in `SHA2-256SUMS` and it runs as `www-data`, the user PHP-FPM and the KVS task run it as (the update itself runs as root). Both containers mount that volume and run the newer of its release and the one of their image: they run the same yt-dlp, an update outlives a recreated container, and a newer image is never held back by an older release left in the volume. The cron container logs the updates in `/var/log/yt-dlp-update.log` (`docker compose exec cron cat /var/log/yt-dlp-update.log`).

`YT_DLP_AUTO_UPDATE=no` in `docker/.env`, or in the `.env` of an additional multi-site site, stops the updates (also `false`, `0`, `off` or `disabled`), and both containers run the release of their image, the one the Dockerfiles pin. `yes`, `true`, `1`, `on` and an empty value keep them; any other value is reported in the container log and counts as `no`. The containers read it when they start, so a change takes `docker compose up -d`.

The updates need the `yt-dlp` volume, which a `docker-compose.yml` older than it does not mount: the containers of such a stack keep the release of their image and say so in their log, rather than leave an update in the cron container, where PHP-FPM would not run it and a recreated container would lose it. An additional multi-site site runs the `docker-compose.yml` copied from `multi-site/docker-compose.site.yml.template` when it was added, so a site added before the volume gets it the way it gets the log caps (see [Logs](#logs)): copy the template over its `docker-compose.yml` again, carrying over any local change, then run `docker compose build` and `docker compose up -d` in `multi-site/sites/<domain>`.

#### PHP sessions

The PHP sessions, which hold who is logged in to the site and to the admin panel, are kept in the `php-sessions` volume, so a recreated PHP-FPM container, which `kvsctl upgrade` brings whenever the release changes its image, logs nobody out. They used to be in `/tmp` of the container and went with it: the upgrade that brings the volume logs everyone out one last time, except the members KVS remembers through its "remember me" login option. A `docker-compose.yml` older than the volume keeps them in `/tmp`, and the PHP-FPM log says so; an additional multi-site site gets the volume the way it gets the `yt-dlp` one (see [yt-dlp](#yt-dlp)). A `session.save_path` set in `docker/php/php.ini` still takes precedence.

#### KVS administration and backups

The site Nginx configuration denies web access to phpMyAdmin by default.
Use the MariaDB client on the host or in the database container. Docker
still isolates phpMyAdmin in a separate PHP-FPM pool for existing installations.

Set `KVS_ADMIN_ALLOWLIST` in the single-site Docker configuration to restrict
the panel to stable client IP addresses. The KVS backup plugin uses a private
per-site Docker volume for its default backup folder. Keep this volume with
the plugin settings when you back up or restore the site.

From 26.12.0, a managed single-site upgrade moves the archives after the
new stack passes its health checks. The site is unavailable during the copy.
Run `kvsctl private-backups --check` afterwards. Source installations and
additional Docker sites need a separate migration step. Read the
[upgrade and backup instructions](docker/SECURITY.md#move-existing-docker-backups)
before updating an existing site, moving a site or removing any volumes.

### Standalone Installation

For traditional bare-metal installation on Debian systems.

The PHP settings KVS needs (`upload_max_filesize` and `post_max_size` 2048M, `memory_limit` 512M, `max_input_vars` 10000, `max_execution_time` 300, `max_input_time` 360, `opcache.interned_strings_buffer` 16) go to `/etc/php/<version>/fpm/conf.d/99-kvs.ini`, which PHP-FPM reads after `php.ini`. Its values win over the same settings in `php.ini`, and every run of the installer, "Restart the installation" included, writes the file again. Values of your own go in a file that sorts after it, such as `99-local.ini` in the same directory.

Every run also writes the nginx configuration again: `nginx.conf`, the site vhost and `globals/` (your `globals/kvs.conf` rules stay), and it empties `conf.d`. The files it replaces or removes that differ from the new ones are kept in `/etc/nginx/replaced-<date>`, which the run names, so your own changes and other vhosts can be put back.

### Headless Usage

Headless mode enables fully automated installations without interactive prompts. Ideal for scripted deployments, CI/CD pipelines, and mass installations.

#### Docker Headless (Recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/kvs-install.sh -o kvs-install.sh
chmod +x kvs-install.sh

# Minimal (uses smart defaults)
HEADLESS=y \
KVS_EMAIL=admin@yourdomain.com \
./kvs-install.sh

# Full control
HEADLESS=y \
INSTALL_TYPE=1 \
MENU_OPTION=1 \
KVS_EMAIL=admin@yourdomain.com \
PREFIX_CHOICE=1 \
SSL_CHOICE=1 \
DB_CHOICE=1 \
IONCUBE_CHOICE=1 \
CACHE_CHOICE=1 \
MODE_CHOICE=1 \
./kvs-install.sh
```

| Variable | Values | Default | Description |
| -------- | ------ | ------- | ----------- |
| `HEADLESS` | `y` | - | Enable headless mode (required) |
| `PREFLIGHT_BYPASS` | `y` | - | Continue past the pre-flight warnings (no internet connection, under 10 GB free). Without it a headless run stops at such a warning, and an interactive run asks |
| `INSTALL_TYPE` | `1`/`2` | `1` | 1=Docker, 2=Standalone |
| `MENU_OPTION` | `1-5` | `1` | 1=Install, 2=Add site (work in progress, not working yet; refused when a Docker install is found, which adds sites with docker/multi-site/site-manager.sh), 3=Update PMA, 4=Update script, 5=Quit |
| `KVS_EMAIL` | email | - | Email for SSL certificates (required for Let's Encrypt/ZeroSSL) |
| `DOMAIN` | domain | the archive name, then the domain saved in `docker/.env` | Domain of the site. The archive name gives it while `docker/.env` saves none; a later run keeps the saved one (a KVS package also runs under the subdomains of its licensed domain), and `DOMAIN` switches to another |
| `PREFIX_CHOICE` | `1-3` | `1` | 1=Auto (kvs-domain), 2=Legacy (kvs), 3=Custom. Used only when a prefix is chosen (first install, import under a new domain); an installed site keeps its prefix |
| `SSL_CHOICE` | `1-3` | `1`, or the saved provider on a re-run | 1=Let's Encrypt, 2=ZeroSSL, 3=Self-signed |
| `DB_CHOICE` | `1-3` | `1` | MariaDB version (1=12.3, 2=11.8, 3=11.4) |
| `IONCUBE_CHOICE` | `1`/`2` | `1` | 1=Yes, 2=No |
| `CACHE_CHOICE` | `1`/`2` | `1`, or the saved cache on a re-run | 1=Dragonfly, 2=Memcached |
| `MODE_CHOICE` | `1`/`2` | `1` | 1=Single site, 2=Multi site |
| `MANTICORE_CHOICE` | `1`/`2` | `2` | 1=Manticore Search (the External Search plugin is pointed at it), 2=KVS search |
| `STOP_EXISTING` | `Y`/`n` | `Y` | Stop existing KVS containers |
| `VOLUME_CHOICE` | `1-3` | `2` | A database volume left by an earlier installation: 1=delete it, 2=keep it, 3=exit. Moving it to another MariaDB series in place needs `VOLUME_CHOICE=2` set explicitly, after a backup, and goes one offered series at a time (11.4, then 11.8, then 12.3, each with `KEEP_VERSION=n` and its `DB_CHOICE`); an older series moves as a dump. A run that stops there instead leaves `MARIADB_VERSION` in `.env` on the series of the database |
| `DNS_CHOICE` | `1-3` | `2` | DNS check: 1=Retry (10 times, 30 s apart, then stop; `DNS_RETRY_ATTEMPTS` and `DNS_RETRY_DELAY`, whole numbers, change both), 2=Continue anyway, 3=Exit. Any other value stops the setup before it changes anything |
| `MARIADB_HOST_PORT`, `CACHE_HOST_PORT`, `MANTICORE_MYSQL_HOST_PORT`, `MANTICORE_HTTP_HOST_PORT` | port | `3306`, `11211`, `9306`, `9308` | Loopback ports the stack publishes for the host's tools (MariaDB, cache, Manticore); move one when a service of the host already listens there |
| `DISABLE_KVS_SUPPORT_ACCESS` | `true`/`false` | `false` | Turn off KVS support access (Kernel Team login with kvs_support); the admin dashboard re-enables it |
| `KVS_PHP_VERSION` | `8.1`-`8.4` | detected | PHP runtime override; encoded archives use the recommended default unless explicitly overridden, with a compatibility warning. KVS 6.2.0 and older needs PHP 7.4, which the Docker installation does not build: `setup.sh` stops on such an archive unless this names a release for its unencoded files. A re-run of `setup.sh` on a site in place keeps the series an earlier run selected and saved in `.env` (`PHP_VERSION` with the `PHP_FPM_BASE` of that series) unless this is set or, for unencoded files, the prompt names another; for encoded files a newer recommended series still replaces it |
| `KVS_INSTALL_BRANCH` | branch | `main` | Branch of this repository installed into `/opt/kvs`, to try a change before it is merged (run the `kvs-install.sh` of that branch); works outside headless mode too. The standalone installation takes its nginx files from that branch too when `kvs-install.sh` runs alone, and from the checkout next to it when it runs from one |

`docker/setup.sh` stops on a `*_CHOICE` outside its values; none falls back to a default.

#### Standalone Headless (Legacy)

```bash
HEADLESS=y \
INSTALL_TYPE=2 \
database_ver=12.3 \
IONCUBE=YES \
AUTOPACKAGEUPDATE=YES \
SSL_PROVIDER=zerossl \
EMAIL=admin@example.com \
./kvs-install.sh
```

The default is `SSL_PROVIDER=letsencrypt`. Set `EMAIL` to your ACME account email address. The installer passes it to acme.sh during setup and selects the requested CA when issuing the certificate. If acme.sh skips issuance and the saved renewal authority differs, the installer reports that authority and prints the command to switch. After issuance or a skip, it checks the cached key against the first certificate in the full chain before deploying the pair and recording the nginx reload command. ZeroSSL requires an account email. To use a self-signed certificate, set `SSL_PROVIDER=selfsigned` and omit `EMAIL`.

Without `database_ver`, a new server gets MariaDB 12.3 and one that an earlier standalone run installed keeps its series: apt moves the databases to a newer series at once, with no way back. `IONCUBE`, `AUTOPACKAGEUPDATE` and `USE_WWW` take yes or no in the usual spellings; another value, or an unknown `SSL_PROVIDER`, stops the run before it changes anything.

With `IONCUBE=NO` the archive is treated as unencoded and `KVS_PHP_VERSION` picks the PHP release to install (7.4, 8.1, 8.2, 8.3 or 8.4); interactive runs ask instead. An IonCube encoded archive uses the recommended default unless `KVS_PHP_VERSION` explicitly overrides it, with a compatibility warning.

### Importing an existing site (Docker, experimental)

Archive exports and SSH tar imports always exclude transient directories (tmp and compiled templates). They require GNU tar or BusyBox tar first on PATH, or GNU tar installed as `gtar`. SSH imports can also use rsync on the old server.

An existing KVS site moves into the Docker stack from two inputs: its files and a dump of its database. KVS keeps everything else (videos, members, categories, settings) in that database, so the files alone cannot rebuild a site. The setup takes both from one of three sources:

- **An archive on the new server**, made by `kvs-export.sh` on the old server or by hand: a zip, 7z, tar, tar.gz, tar.zst, tar.xz or tar.bz2 that holds the site directory (the one with `admin/include/setup.php`, at the top or nested) and one dump (`.sql`, `.sql.gz`, `.sql.xz` or `.sql.zst`) next to it, nothing else. The tool the archive needs (`unzip`, `7zip`, `zstd`, `xz-utils` or `bzip2`) is installed when missing, and only that one.
- **A directory and a dump on the new server**, copied there by any means.
- **The old server over SSH**: the setup pipes `kvs-export.sh` to it, shows what it found (KVS version, domain, paths, database name, host and user with the password masked, table count, sizes), then streams the dump and mirrors the files with rsync (a tar stream when the old server has no rsync). The transfer is counted first, a dry run of rsync, and shown against that count: bytes and files done out of the whole, the rates of the last twenty seconds and the time left that follows the slower of the two, since the tail of a site is many small files where the bytes hardly move (rsync's own percentage and estimate are relative to the files its scan has found so far, and grow with it). The detection and dump share one SSH connection, so an interactive password is typed once, on ssh's own prompt; a run nobody attends hands it over with `IMPORT_REMOTE_PASSWORD` instead (to `sshpass`, installed when missing, through its environment). No software is installed or server configuration changed on the old server; native database exports use private temporary files that are removed on exit. Its credentials are never stored on the new server.

Migration inspection and package compatibility are owned by KVS-install. KVS CLI keeps application diagnostics (`system:check`, `system:status`, `system:stats`); its former `migrate:*` commands are retired.

Inspect the source without creating an export:

```bash
bash kvs-export.sh detect /srv/site --database-format=sql --json > inspection.json
```

The versioned JSON report includes catalogue totals and status counts, database and storage diagnostics, and an archive size estimate. Missing optional tables are reported as `null` with a warning; SQL and filesystem failures return a nonzero exit status. `ready` requires successful database checks and a complete storage measurement. It describes inspection readiness, not a guaranteed migration. `--no-size` and timed-out measurements keep unavailable sizes and estimates explicit. The estimate adds the uncompressed site files to a heuristic database dump size (30% of the database size); it is not a disk-space guarantee. The JSON report omits database passwords but still contains private site paths and identifiers.

`--compression N` selects zstd level 1 through 19 for database exports (default 3), including `--dump-only`. An explicit level requires zstd and cannot be combined with `--gzip`. Without an explicit level, gzip remains the fallback when zstd is unavailable. The outer site archive remains an uncompressed `.tar`.

Preview the selected import from the `docker` directory:

```bash
DOMAIN=example.test SSL_CHOICE=3 IMPORT_ARCHIVE=/srv/backups/site.tar ./setup.sh --dry-run
```

The preview validates local source metadata and, for a directory source, the SQL dump. It creates temporary inspection files only, does not require root, installs nothing and leaves source files, setup configuration and services unchanged. An SSH preview opens no connection and explicitly leaves source credentials and data unverified. Existing-site replacement checks and full import validation still run during actual setup. `IMPORT_FILES_ONLY` and `IMPORT_REUSE_DUMP` are reflected in the plan. `--resume-import` cannot be combined with `--dry-run`.

Legacy KVS CLI `.tar.zst` packages containing `metadata.json`, `database.sql.zst` and optional `content/` are also accepted through `IMPORT_ARCHIVE`. Put exactly one matching `KVS_*.zip` in `docker/kvs-archive/` first: the actual application version must match the package metadata. These packages contain data only; custom PHP files, templates and application configuration are not recovered from them. The importer reconstructs the application from the supplied ZIP, preserves the package table prefix and uses the normal Docker initialization path. The importer requires Python 3 and the `zstd` command with its shared library (`libzstd.so.1`). It reads the package and the SQL dump in chunks. Setup installs missing tools. A preview reports missing tools without installing them. Links, unsafe archive paths, inconsistent metadata, corrupted payloads and source paths containing quotes, backslashes or control characters are rejected. Package metadata and SQL stay outside the webroot. Prefer the native full-site exporter for new migrations.

Procedure:

1. No KVS archive is needed: the site brings its version (`admin/include/version.php`, which picks the PHP release), its encoding (`admin/include/functions_base.php`, IonCube or plain PHP, which sets [`IONCUBE`](#ioncube)) and its nginx rewrite rules (see below). An archive in `docker/kvs-archive/` is only a fallback for the rewrites and must then be of the site's version.
2. For the archive source, run the exporter on the old server. It finds the site, checks the database access with the credentials of `admin/include/setup_db.php`, dumps the database (zstd when installed, gzip otherwise) and writes one tar with the files, the dump and a manifest. Each setting of `setup_db.php` must be a plain value there: when PHP computes one or takes it from another file, the exporter says which and dumps nothing. The dump carries the stored routines and events of a customised database along with its tables, views and triggers; a routine another database account defined, whose body the account of `setup_db.php` may not read, stops the export with the grants that would let it. Routines or events the old server cannot list (a `mysql.proc` or `mysql.event` older than the server, an event scheduler started `DISABLED`, an account without the `EVENT` privilege) stay behind with a warning that says how to carry them. Imported events exist but do not run: the MariaDB of the stack keeps its event scheduler off, the server's default, and the setup says so when the database holds enabled events. `SET GLOBAL event_scheduler=ON` as the MariaDB root turns it on until MariaDB restarts; a `command` for the `mariadb` service in `docker-compose.override.yml` that repeats the stock arguments and adds `--event-scheduler=ON` keeps it on. Copy the result to the new server. The site size is measured first, a few entries at a time with a progress line every ten seconds; `--size-timeout SECONDS` bounds that and `--no-size` skips it, since millions of files take long to count. The summary lists every directory at the root, under `contents/` and the few under `admin/` that grow on their own, with its size and whether it travels: temporary files and compiled templates KVS rebuilds (`tmp`, `admin/data/tmp`, `admin/smarty/*`) travel as empty directories, hidden entries, network mounts (a storage server's content, on a KVS server) and the query logs of the KVS debug switch (`admin/logs/debug_sql_*.txt`, gigabytes on a busy site) stay behind, anything else at the root that is not KVS is reported as such; `--exclude PATH` leaves a directory behind (`contents/videos_sources`, an old `backup`), `--include PATH` takes a hidden entry or a mount along, and when a path is under one of each, the closest of the two decides. tar follows the symbolic links that lead out of the site and archives what they point to, so the exporter looks for them first, through every directory they lead to: `contents` itself, or an entry right under it, linked to a directory owned by the site's owner or by the owner of the site's own real `contents`, `admin/data` or `tmp` directory (not root, not a system directory) from which no further link leads out, is followed as the usual layout of a `contents` directory on another disk; the archive stops on any other link with its list, until `--exclude PATH` leaves it behind or `--follow-external-links` follows it once checked, and on a link to a device, a FIFO or a socket in any case; a link to nothing stops it too, unless `--exclude PATH` leaves it behind. The links are listed once, before tar runs: one added while the archive is written is followed without being listed. The storage servers of the site are listed too: a local one outside the site directory is not carried and its path is not rewritten, a remote one stays where it is. So is a folder of the KVS backup plugin out of the site, such as the `kvs-backups` volume of this Docker stack: its archives do not travel, copy them yourself to keep them.

   ```bash
   curl -fsSL https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/kvs-export.sh -o kvs-export.sh
   sudo bash kvs-export.sh                  # archive in the current directory
   sudo bash kvs-export.sh --dump-only      # the compressed dump alone
   ```

   With `--dump-only --output PATH`, a name ending in `.gz` gets gzip and one ending in `.sql.gz` or `.sql.zst` gets SQL rather than a native bundle, because the setup reads what a dump is from its name. A name that cannot match (an explicit `--compression`, a missing zstd, a bare `.sql`) gets a warning with the ending to rename it to. The `dump` command always writes on stdout and refuses an output file.

3. Run the installer on the new server. Interactive runs ask whether to import and from where, show what was found and ask for confirmation. Headless runs set one source:

   ```bash
   IMPORT_ARCHIVE=/root/example.com-kvs-export-20260923-1200.tar \
     HEADLESS=y DOMAIN=example.com EMAIL=admin@example.com SSL_CHOICE=3 VOLUME_CHOICE=1 ./setup.sh

   IMPORT_SITE_DIR=/var/www/example.com IMPORT_DB_DUMP=/root/example.sql.zst \
     HEADLESS=y DOMAIN=example.com EMAIL=admin@example.com SSL_CHOICE=3 VOLUME_CHOICE=1 ./setup.sh

   IMPORT_REMOTE_HOST=old.example.com IMPORT_SSH_KEY=/root/.ssh/id_ed25519 \
     HEADLESS=y DOMAIN=example.com EMAIL=admin@example.com SSL_CHOICE=3 VOLUME_CHOICE=1 ./setup.sh
   ```

For an old SSH server that offers only `ssh-rsa` host keys, set `IMPORT_SSH_LEGACY_ALGORITHMS=yes` for the import to allow RSA/SHA-1 alongside the client's usual algorithms. Setup prints the RSA retry hint only after SSH fails to negotiate a host key with `ssh-rsa` in the offer. An explicit `IMPORT_SSH_LEGACY_ALGORITHMS` (including `no`) takes precedence over `.env`. A manually saved value applies only to the host and port saved with it, using port 22 by default. Password login needs only a compatible host key. For key login, use `IMPORT_SSH_KEY` with an RSA identity authorized on the source if the server cannot use your modern key.

`IMPORT_REMOTE_USER` (root), `IMPORT_REMOTE_PORT` (22) and `IMPORT_REMOTE_DIR` (searched for when empty) complete the remote source; `IMPORT_SSH_KEY` names the key and `IMPORT_REMOTE_PASSWORD` the password when there is no key (it reaches `sshpass` through its environment and is written nowhere). With a supplied password, SSH refuses an unknown host key without prompting. On refusal, setup asks you to verify the host key and record it in `known_hosts` for the displayed host and port, or set `IMPORT_SSH_ACCEPT_NEW=y` for this run. An explicit `IMPORT_SSH_ACCEPT_NEW` (including `n`) takes precedence. A value entered manually in `.env` applies only to the `IMPORT_REMOTE_HOST` and `IMPORT_REMOTE_PORT` saved there (port 22 by default). Setup does not save the opt-in. Headless runs need a key or password. When entering a password interactively, confirm an unknown host key at SSH's prompt and type the password once for the shared connection. `IMPORT_SIZE_TIMEOUT` (300) is how many seconds the old server spends measuring the site size; past that the setup goes on with what was counted and the space used on the old server's filesystem as the upper bound, and only warns when even that bound may not fit. 0 measures the whole site. `IMPORT_EXCLUDE` (space separated paths relative to the site directory) leaves directories behind and `IMPORT_INCLUDE` takes a hidden entry or a network mount along, on top of what the exporter leaves behind on its own; the summary shows every directory with its size and what happens to it, interactive runs then ask for more paths to leave behind, and the choice is kept in `.env` so the second pass repeats it. The SSH user is root, or a user with passwordless sudo, which the setup detects and uses for the detection, the dump and the files; any other user only gets what it can read, and `setup_db.php` is root only on most installations. Start with a self-signed certificate (`SSL_CHOICE=3`) when the DNS still points at the old server, then run the setup again with `SSL_CHOICE=1` (Let's Encrypt) after the switch: a re-run without it keeps the saved provider.

`IMPORT_TRANSFER_JOBS` controls concurrent file transfers (default 1, a single stream; range 1-32). The rsync dry run lists every file to copy, with the same exclusions and in the order of the scan, and cuts that list into chunks of at most `IMPORT_TRANSFER_CHUNK` files (default 20000, range 1-1000000) and 1 GB of data; toward the end the chunks shrink, so the workers finish together. Each worker copies one chunk after the other, taking the next one nobody has taken, with one rsync per chunk: rsync builds the whole file list of its chunk before it copies anything, so copying starts with the first chunk instead of after the list of every file, and the memory of each rsync stays bounded. The chunk lists travel to a temporary directory of the old server in one stream and are removed from it at the end, also when the import is interrupted. A remote `TMPDIR` with spaces, quotes or a relative path uses the local list relay without creating a directory on the source. They only go there when that directory keeps 1 GB free once they are stored, since the old server still runs the live site. Otherwise, or when they cannot be stored there, rsync relays each list from the new server instead, a delay that grows with the square of the list, so the chunks are cut to 5000 files at most. On the new server the lists take about 55 bytes per file (0.6 GB for ten million files), on disk under `$TMPDIR` (`/var/tmp` by default) rather than in a RAM-backed `/tmp`. Parallel planning always finishes the whole scan before workers start, independently of `IMPORT_SIZE_TIMEOUT`, and reports the files and bytes discovered for copying. This initial scan can take time on a site with millions of files. Workers use separate SSH connections when the key, agent or supplied password permits unattended authentication, one connection per worker that all its chunks share, so a worker authenticates once however many chunks it copies; otherwise they reuse the authenticated connection (up to 8 workers). Independent SSH connections authenticate one at a time before the next worker starts, so even 32 transfers do not flood the server with unauthenticated connections (`MaxStartups`); established transfers run concurrently. Worker progress is aggregated across chunks and never goes back. Files that disappear between planning and worker startup are skipped by the workers; other transfer errors still stop the import. A final ordinary rsync pass catches changes made during the copy, restores directory times and links, and applies deletions only after all workers have succeeded. Every file arrives owned by `1000:1000`, the owner the init gives the whole site and the user every KVS process of the stack runs as, and the files already copied keep their modes; a new file takes its mode on the old server whole. A later pass therefore rewrites neither the owner nor the mode of a file that did not change. The import requests mode 0700 for the site root until init checks `setup_db.php`. If storage acknowledges `chmod 600` but leaves another mode, init warns and continues. If nginx cannot traverse the site root, init stops and reports its path and mode. Grant nginx (UID 101) directory search permission through the mode or an ACL, then rerun init. Directory imports also copy top-level names beginning with `#` or `;`. The init does not force the 666 and 777 of KVS's `install_permissions.sh`, which only matter when the files and PHP belong to different accounts: it adds read and write for the owner and read for nginx (644 on a file, 755 on a directory) where a bit is missing, so a site copied with those modes, or with the 666 and 777 KVS gives what it creates, gets no write from it. It runs the `install_permissions.sh` of a site only when it extracted that site from the KVS archive, never the copy an imported site kept in `_INSTALL`, which sets the mode of every file whatever it is. A failed parallel plan stops the import before copying or deleting files; it never silently moves the undiscovered part of the site through one final stream. `IMPORT_SIZE_TIMEOUT` still bounds the initial source-size measurement and the optional count for a single-stream transfer. A chunk whose connection to the old server drops (rsync status 5, 10, 12, 30, 35 or 255) starts again on its worker after a pause of 15 s that doubles up to 5 minutes, at most `IMPORT_TRANSFER_RETRIES` more times (default 8, about 20 minutes of pauses), while the other workers go on. A worker failing otherwise, or past its attempts, stops the import, and the same command resumes it. The planning scan and the final rsync pass get the same attempts after a lost connection: the scan starts over with an empty plan, the pass goes on from what already arrived. This parallelizes file copying, not the database dump or its replay. More workers can improve throughput when one rsync or SSH process is limiting it on a source on SSD, but on hard disks they make the heads seek from one stream to the other: with many small files, one stream reads faster than four, and much faster than 32. Raise it only after a rehearsal shows a gain.

For a single worker, set `IMPORT_TRANSFER_ORDER=disk` to copy regular files in disk order from a rotational disk into an empty site directory. The source needs Perl, GNU tar and FIEMAP support. Each chunk holds at most `IMPORT_TRANSFER_CHUNK` files or 1 GiB, with a single larger file sent on its own. A retry resumes after the last complete chunk. A final rsync pass checks the whole tree, including links, changes and deletions. If disk order is unavailable the transfer continues with rsync. The default, `IMPORT_TRANSFER_ORDER=name`, uses rsync alone.

A failed file transfer reports its exit status and keeps private rsync error and status files in `logs/import-transfer.<id>/`; setup prints the exact directory. These diagnostics survive temporary worker cleanup and later retries. Successful attempts remove their own diagnostics directory while preserving previous failures.

While the files travel, the progress shows what was copied, the entries rsync has checked (files, directories and links, each name of a hard-linked file as one entry), the rates of the last twenty seconds, the time elapsed and the time left at the pace of the last five minutes, in lines that fit an 80 column terminal. Every complete scan of the site (the count, the parallel plan or the final rsync pass) is saved with its date next to the source marker in `import/`. When the count of a later pass from the same source runs out of `IMPORT_SIZE_TIMEOUT`, the checks are measured against the entries of that earlier scan, shown as an estimate with its date; without one the time left reads unknown, until the final pass has listed the whole site. Once a count has run out of time, the later single-stream passes into the filled directory do not count at all as long as a scan of the site is saved: the same scan over the same disks would run out of time again, so they measure against the saved one right away (`IMPORT_SIZE_TIMEOUT=0` counts anyway). `IMPORT_DISKSTATS_INTERVAL` (default 30 seconds, 0 for none) adds how busy each disk of the old server was over the last interval, read from `/proc/diskstats` over the open SSH connection, nothing written there. A spinning disk near 100% busy is what sets the pace of the transfer; an SSD can show that and still take more.

Database export uses `--database-format=auto` by default. When the source has a recent MariaDB dump client, a local database with supported tables (including generated columns and foreign keys within that database), `FILE` access and a private directory shared with the database server, the exporter creates a native `.mariadb.tar.gz` or `.mariadb.tar.zst` bundle. Otherwise it explains the reason and uses SQL. Force either path with `./kvs-export.sh --database-format=sql` or `--database-format=directory`; the latter fails if its prerequisites are unavailable. Remote setup accepts the same choice through `IMPORT_DATABASE_FORMAT`. Native staging uses a private directory under `secure_file_priv`, or under `@@datadir` when no directory is restricted; it does not rely on a shared `/tmp`. If the site account cannot write native files and the exporter runs as OS root, it can use the existing passwordless root login over the source Unix socket after verifying matching server and schema metadata. The probe and dump use that same identity; unavailable authentication, filesystem errors and mismatched metadata stop forced directory exports with a diagnostic. No database grants or server configuration are changed automatically.

System-versioned tables are refused before any dump or archive is written: ordinary SQL exports omit their history, and historical timestamps are not portable across every MariaDB series. Use a history-aware backup with a compatible restore target, or a physical backup, for those databases.

Native bundles contain table definitions, binary-safe tab-separated data and SHA-256 checksums. The exporter reads the staged export once: the checksums are computed from the archive as it streams and close it, so no separate checksum or verification pass reads the export from the source disks before the transfer starts (this needs GNU tar and GNU coreutils on the source; without them auto mode keeps SQL). The source needs temporary space for the uncompressed export and bundle; the destination needs space for the extracted bundle as well as its database. Staging space is checked before extraction. The destination requires MariaDB 11.8 or newer and uses its own `mariadb-import`, with parallel `LOAD DATA INFILE` and secondary indexes built after loading. No MyLoader dependency is needed. `IMPORT_DATABASE_JOBS=auto` chooses up to 8 loading connections using available CPU, memory and Compose limits; set an integer from 1 to 32 to override it. For example, `IMPORT_DATABASE_JOBS=16` requests 16 database loading connections, independently of SSH file transfers. Parallelism is across tables, not chunks of a single large table. The source export uses one database connection to preserve a consistent snapshot; MyISAM and Aria keep their existing table-lock behavior.

Native format 2 supports stored and virtual generated columns and foreign keys within the exported database. Ordinary tables load in parallel with deferred secondary indexes. Tables with generated columns, or AUTO_INCREMENT columns that are not the first column of the primary key, use bounded parallel server-side loading with their original indexes and foreign keys retained. This avoids removing an index required by AUTO_INCREMENT and avoids a drop/recreate cycle that MariaDB can reject for constraints involving stored expressions. Their explicit column mappings consume exported generated values without assigning them so MariaDB recomputes them. All table definitions are created before loading to allow cyclic references. The importer verifies that column definitions, indexes and foreign keys were preserved, then checks every foreign key for orphaned rows before writing the completion marker. Re-enabling foreign key checks alone would not validate previously loaded rows. Views, triggers, routines, events, invisible columns, cross-database foreign keys and unsupported table engines still require SQL; the exporter reports which kinds were found. Older importers reject format 2 bundles, while the updated importer also accepts format 1.

Native restore verifies bundle completeness and checksums before loading, rejects unsupported schema mappings, and refuses completion on loader errors, skipped rows or warnings. SQL exports explicitly enable multi-row INSERTs, a 1 MiB statement buffer and transaction grouping, so inherited source settings cannot silently select slow single-row output. Existing SQL dumps remain supported; their statements and transaction boundaries are preserved. A repeated setup scan of an unchanged SQL file is reused instead of decompressing it again.

A site that stays live during the transfer keeps changing, so a migration is two passes: the first one while the old site runs (the dump is taken first, then the files, so whatever the site creates meanwhile exists as files the database does not know yet, which is harmless), then writes on the old site are frozen (including uploads, cron jobs and other background writers, not just public HTTP traffic) and the same command runs again with `VOLUME_CHOICE=1`: rsync carries only the changes, a fresh dump replaces the database, and the DNS switches. Run an incremental rehearsal while the old site is still live to measure the remaining scan, dump and database replay time before scheduling maintenance; reusing existing files saves copying but still requires metadata scans, and neither a fast link nor a larger worker count guarantees a one-hour cutover. The exporter dumps InnoDB tables in one transaction without blocking the site; MyISAM or Aria tables (older installations) are locked for the duration of the dump instead, and both the exporter and the setup say so; the views, which hold no rows, are then dumped after the tables without that lock, so a view whose `DEFINER` no longer exists cannot stop the export. The old server writes the body of such a view with its columns qualified by the old database name, which the setup drops (unless the body also takes that name as a table alias), so the view works in the database named after the domain.

On a large site, copy the files apart from the database, so that the last pass, the frozen one, finds little left. `IMPORT_FILES_ONLY=yes` turns a pass into a pass of the files alone: the setup inspects the old server and copies the site files as for any pass, then stops, with no dump, no database load, no image built and no container started or stopped. With rsync, files deleted on the old server are removed here. With tar, files deleted or renamed on the old server remain here under their old names. The files-only setting is never kept in `.env`, and the site directory must be empty or hold an earlier pass from the same old server. The cutover then goes:

1. While the site is live, copy its files with `IMPORT_FILES_ONLY=yes`. The same command run again after an interruption goes on from what arrived, and no such pass waits for a database export.
2. Still live, rehearse with the full command (without `IMPORT_FILES_ONLY`): it builds the images and shows how long the dump, the scans of the transfer and the database load take, about what they take in the frozen window.
3. Right before the freeze, catch up with `IMPORT_FILES_ONLY=yes` again, so that the last pass only finds the changes of the minutes in between.
4. Freeze the writes on the old site, run the full command with `VOLUME_CHOICE=1`, then switch the DNS.

A pass into a directory that holds an earlier pass from the same old server does not measure the site size, which would cost up to `IMPORT_SIZE_TIMEOUT` seconds of the old server's disk on every pass, the frozen one included. What the frozen window still holds is the last pass: the dump, one scan of the whole tree on the old server by the final rsync (a parallel transfer adds the scan of its plan, and the count of a single stream comes first until it has run out of `IMPORT_SIZE_TIMEOUT` once), the files changed since the catch-up, the database load, the permission pass of the init (a read of every file, a change only where the owner differs or a mode lacks a bit PHP or nginx needs) and the start, after stopping the stack of the rehearsal if it still runs (`docker compose down` in the `docker` directory before the freeze spares that). In a lab run on SSD with warm caches (a site of about 45,000 files with a 250 MB database), the catch-up copied 4,090 files (570 MB) in 4 s and the last pass took 153 s: 19 s to stop the stack of the rehearsal, 4 s for the dump, 1 s for the files, 101 s for the database load and its check, 10 s for the init and 6 s for the start. The scans and the permission pass grow with the number of files, the dump and the load with the database. A catch-up after a full pass brings back the old server's `setup.php` and `setup_db.php` until the last pass sets them up again: a stack still running on those files serves a broken site in between (the setup warns), so never run one once the site is live on the new server.

The site can be tried under another domain first, a development subdomain the KVS license accepts (`DOMAIN=dev.example.com`, with the DNS of that name pointing at the new server so Let's Encrypt works from the first pass): the setup says that the site is configured for another domain, the init rewrites the project URL and the storage URLs on the old domain to the new one (URLs on other hosts, such as a CDN, stay), and the domain the site came from is kept in `.env` as `IMPORT_SOURCE_DOMAIN`. The copy holds the production database with its mail settings, remote storage servers and queues, so stop its cron container (`docker compose stop cron`) unless those are meant to run twice. When the real domain's turn comes on the same server, run the import again with the real `DOMAIN` and `IMPORT_REUSE_SITE_DIR=/var/www/dev.example.com`: the development stack's containers are removed (the two cannot share the ports), the container prefix follows the new domain, after confirmation and compatibility checks the site directory and its source marker move into place at the start of the transfer (both site paths must be on the same filesystem), rsync carries the changes only and a fresh dump replaces the development database in a new volume; the development stack's volumes stay until removed (`docker volume ls --filter name=<its prefix>_`). Use a normal copy import for separate mounts. A pass into a directory that already holds the files of an earlier pass from the same source checks the database space first. Setup estimates the raw dump, replay copy and MariaDB volume separately, sums the needs sharing each filesystem with a 10% margin, and counts the raw dump only when a new export is pending. A files-only pass reserves room for the following full import. A database-space refusal names the affected filesystem. If setup cannot identify the local volume storage, it warns and reserves the MariaDB share on the site filesystem. The transfer checks the files still missing on the site filesystem. For tar or an unusable rsync count, setup subtracts matching local bytes from a saved count for the same source and exclusions, or from an exact source size if available. Without either, it applies the inspection's check against the old server's filesystem usage, which warns when that bound does not fit or is unknown. Files renamed on the source since the earlier pass still count as present.

The setup extracts an archive in a private directory next to `/var/www/<domain>` and moves the site in (the dump leaves the webroot before anything starts) or mirrors the remote site there, then checks the site (table prefix `ktvs_`, version against the archive, dump complete, symbolic links), prepares the dump for the container (database statements dropped, `INITIAL_VERSION` recorded when the old site never did, storage and conversion server paths moved from the old project path to `/var/www/kvs`, `DEFINER` clauses of views, triggers, routines and events dropped, the old database name dropped from the view bodies the old server qualified with it, completion marker at the end), deletes the database volume of an earlier installation right before MariaDB starts (`VOLUME_CHOICE=1` gives the consent, interactive runs ask) and refuses to continue if the replay stopped part way. The init then adopts the site as it does for a fresh one: connection settings, project URL, server URLs on the site domain (URLs on other hosts, such as a CDN, stay), permissions, server type nginx. The admin password is kept unless it is still the KVS default. After the run, `logs/import-rows.txt` lists the rows of every table for a comparison with the old server, and `KVS_IMPORT_COMPLETED` in `.env` turns later runs of the same command into ordinary re-runs, unless `VOLUME_CHOICE=1` asks to replace the database and import again. A transfer or extraction that failed can be repeated with the same command: the site directory remembers its source and refuses any other. A site imported where it already lives, in `/var/www/<domain>`, can be imported again too: the old project path and domain are kept in `docker/import/<domain>.site-origin`, since the init replaced them in its `setup.php`. Repeated over SSH, it exports the database again before the files; with `IMPORT_REUSE_DUMP=yes` it takes the dump the interrupted run received instead, once it has checked that the dump comes from the same old server and is whole. The last pass, on the frozen site, always needs a fresh dump. An import interrupted after MariaDB started replaying the dump leaves the staged dump in place and clears the completion marker, so an ordinary run refuses the partial database until the import runs again with `VOLUME_CHOICE=1`. The container mounts the site directory alone, so a symbolic link that leaves it (a `contents` directory on another disk) is copied with its target by the remote and directory sources, and refused with the list of links when it comes out of an archive or points nowhere. Its target is read as root on the source and lands as files PHP owns here, so the setup lists these links first, with the links inside the directories they lead to, however deep. The usual layout of a `contents` directory on another disk goes on without a question: `contents` itself, or an entry right under it such as `contents/videos_sources`, linked to a directory owned by the owner of the site or of its own real `contents`, `admin/data` or `tmp` directory (not root, not a system directory) from which no further link leads out. Any other link is asked about before the copy, and a headless run stops on it unless `IMPORT_EXTERNAL_LINKS=copy`. The set agreed to is kept in `.env` as `IMPORT_EXTERNAL_LINKS_ACCEPTED`, so a later pass, the last one included, searches again and asks only when the links changed; `IMPORT_EXTERNAL_LINKS` itself is not kept. The copy follows the links when it meets them, hours after the list on a large site: once the files are in, the setup searches the source again with the same exclusions and compares the links it finds with the list it showed, by kind and target. A link that appeared or changed in between stops the import before the init hands the files to PHP, and what it brought into `/var/www/<domain>` is removed, or named for you to remove when its path cannot be named for certain (a control character in it, a directory on the way that leads out). Not seen by that comparison: a link that came and went between the two searches, a new link to a target the list already held, and what changed inside a file or a directory the list showed. A link to a device, a FIFO or a socket stops the import. rsync, which the transfer and the copy of a site directory use, skips devices, FIFOs and sockets; where rsync is missing here, the copy of a site directory installs it when it finds one of those in the directory before the copy, and uses `cp -a` otherwise. The tar stream of a transfer from an old server without rsync brings FIFOs and device files along as they are (tar leaves sockets out). Over SSH, `IMPORT_EXCLUDE` leaves a link behind instead. Rsync and GNU tar tolerate files that vanish during a live transfer. BusyBox tar stops the pass if a file vanishes while it reads the site. Files the SSH user cannot read stop rsync with its list of errors. Password protected archives are refused: extract them yourself and use the directory source.

The nginx configuration of the old server travels with the detection (`nginx -T`, or the files under `/etc/nginx` when the binary cannot print it) and is saved privately as `docker/import/<domain>.old-nginx.conf`. Custom vhost settings still need adaptation in `conf/nginx/templates/kvs.conf.tpl`.

On a **fresh destination importing over SSH**, add `IMPORT_NGINX_REWRITES=source` to the import command to recover routing from the source configuration already collected over that SSH connection. No prepared file or previously repaired server is needed. This mode keeps complete server-context routing fragments referenced by `include`, including their nested conditions, sibling handlers and access controls. Included dependencies are expanded from the collected configuration; local PHP-FPM sockets and loopback port 9000 are changed to `php-fpm:9000`. Global rewrite and error-page rules are retained, and the generated fragment is saved for later runs.

Authorization through `auth_request` is preserved together with `auth_request_set`, its exact internal endpoint, FastCGI parameters and included PHP backend settings. The endpoint must be present in the imported fragments for the same virtual host; missing endpoints, dynamic authorization URIs and unsupported backends stop recovery. This prevents an omitted authorization endpoint from falling through to the destination front controller.

When the source report identifies the original domain, recovery selects that domain and its `www` alias together with the site root. CDN and development virtual hosts sharing the directory are excluded. Unsupported routing reports the source file, line and directive category without printing directive arguments; it still leaves existing rewrite files untouched.

Source routing is checked during SSH detection, before transferring the database or site files. Unsupported dependencies (for example an external filesystem path, an unknown upstream, a missing include or conflicting virtual hosts) stop the import without replacing saved rules. This mode targets portable included routing fragments, not arbitrary vhost migration. A prepared file remains available for configurations requiring additional adaptation. To name a local file literally called `source`, use `./source` or its absolute path.

For a headless import with a prepared routing file, add `IMPORT_NGINX_REWRITES=/root/import-nginx.conf` to the existing import command. This must be a readable, non-empty **server-context fragment ready for Docker**, without an enclosing `server` or `http` block. Keep complete `location` and `if` blocks and their access controls; adapt filesystem paths, includes and upstreams to the destination. The file is copied unchanged. Keep it outside the mirrored site directory so the transfer cannot overwrite it.

The explicit file takes priority over all automatic sources, including on re-runs. Its saved copy in `docker/import/<domain>.nginx_config.txt` takes priority on subsequent passes, including after another transfer, a domain take-over or volume recreation, even if the site or archive contains stock rules. An invalid explicit file stops the setup instead of silently choosing another source. Without an explicit or saved copy, the setup uses the site's `_INSTALL/nginx_config.txt`, then an available KVS archive, then automatic recovery from the old nginx configuration.

Automatic recovery accepts server-level rewrites from matching server blocks and their dumped includes. Nested rewrites, control-flow dependencies, unresolved includes or syntax that cannot be parsed safely stop recovery without writing a partial fragment; provide `IMPORT_NGINX_REWRITES` to continue. Recovery does not migrate an arbitrary nginx vhost. Review any saved fragment generated by an older installer before reusing it. The chosen rules are restored to `_INSTALL/nginx_config.txt` after the transfer and kept outside the webroot for later runs.

A site whose search ran through the KVS External Search plugin (Sphinx or Manticore on the old server) is announced: with Manticore enabled (`MANTICORE_CHOICE=1`) the init points the plugin at the stack's own Manticore (used always and replacing the internal search, as the plugin form advises for Manticore, the internal fallback kept for when Manticore is down), which builds its indexes from the imported database before it answers (the setup asks for that build whenever it imports a database or starts a fresh one, as the indexes its volume kept were built from another, and when it switches search on again over the database it keeps; a setup run that stops before Manticore starts leaves that request to the next one), serves the indexes its volume kept at once on any other start, a restart or an upgrade, while it rebuilds them in the background, and rebuilds them every hour (a build of a start that fails on some tables turns the container unhealthy and is reported by `./reconfigure.sh --manticore status` while searchd answers with the tables it has: until a start builds them all when the build before it answers failed, until a later rebuild succeeds when the one in the background failed; an hourly rebuild that fails is only written to `/var/log/manticore/indexer-cron.log`), its three search scripts kept outside the KVS tree in the `manticore-api` volume shared by nginx, php-fpm and the init (the KVS audit plugin reports every file or directory it does not know inside the site as suspicious); without it the init removes the plugin configuration and KVS falls back to its MySQL search. A reindex by hand runs as the container's own user and takes the lock the start-up rebuild and the hourly job take (`docker compose exec -u manticore manticore flock /var/run/manticore/indexer.lock indexer --rotate --all`): run as root it leaves rotation files searchd cannot read, which the hourly job clears before indexing.

After installation or import, run these commands from the installation's `docker` directory:

```bash
./reconfigure.sh --manticore enable
./reconfigure.sh --manticore status
./reconfigure.sh --manticore disable
```

Enable builds the search service, or, on an installation where kvsctl has installed a release, runs the manticore image the release pins and builds nothing, and starts it with every index built from the current database before it answers, since the volume may keep indexes from before search was disabled or from another database, waits for the videos, albums and searches indexes, then configures the KVS plugin and verifies its saved configuration through PHP. It does not rerun the database import or the full installation. Disable restores KVS built-in search and stops Manticore while keeping its index volume. Both choices persist in `.env`; later setup runs keep enabled search unless `MANTICORE_CHOICE=2` explicitly disables it, and a setup run that enables it again builds the indexes from the current database the same way. Indexing reports activity while waiting (up to `MANTICORE_WAIT_SECONDS`, default 3600 seconds). When the wait runs out first, the build goes on: run enable again and it waits for that build instead of starting it over. A failed start or index build, one that fails on a single table included, leaves the KVS search configuration unchanged. Status also fails, and prints why, when the build of a start failed, before searchd answers or behind it.

During MariaDB initialization, setup reports its state immediately and keeps a five-second status heartbeat visible while readiness or activity probes are pending. Activity samples include elapsed time, tables created, the actual InnoDB buffer pool size and the current SQL operation. An already-ready server proceeds directly to completion verification without another activity scan. Where the reader is available, it also reports the dump bytes read, including compressed input. This percentage measures input consumed, not SQL committed: 100% read can still mean MariaDB is executing or committing statements. TCP readiness and the dump's unique final marker are checked before declaring the import complete. Inspect an ongoing import without restarting it:

```bash
./reconfigure.sh --import-status
./reconfigure.sh --import-status --watch
```

Imports wait without a deadline by default (`MARIADB_WAIT_SECONDS=0`). Set a positive value to limit the wait, for example `MARIADB_WAIT_SECONDS=7200` for two hours. Connection attempts remain bounded, and stopped or restarted containers are reported. Each Docker query gives up after 30 seconds (`DOCKER_QUERY_TIMEOUT_SECONDS`): a daemon that no longer answers stops the setup, a busy one only delays the next check. A timeout stops the installer, not the database container. Do not restart MariaDB or repeat the original installation command over an active replay.

After an import wait times out, update the installer files and resume from the existing `docker` directory:

```bash
./setup.sh --resume-import
```

Resume uses the saved configuration and the existing container, volume, site files and staged dump. It waits for the ongoing replay, checks the dump's unique final marker, then completes site initialization and service startup without recreating MariaDB or transferring the source again. It preserves the staged dump and marker if finalization fails, so the same resume command can be retried. Once the import is recorded as complete (`KVS_IMPORT_COMPLETED` in `.env`), a run that stopped later is finished by an ordinary `./setup.sh`, and resume says so. It cannot be combined with `--dev`, and it needs Docker Compose 2.32.2 or newer, which it checks before anything else.

For older compressed SQL dumps, verifying the expected marker requires reading the compressed dump once after MariaDB is ready; this does not replay SQL. This verification reports its elapsed time immediately and every three seconds until the check finishes. A missing or mismatched marker stops recovery without replacing the database. Older installers could lose the final marker if a dump left autocommit disabled, so a missing marker requires investigation rather than an automatic fresh import.

On first setup, `MARIADB_BUFFER_POOL_SIZE` uses 50% of available host memory, reduced by remaining cgroup memory and MariaDB Compose memory limits, rounded down in 128 MiB steps. There is no fixed 4 GiB cap. Automatic sizing requires at least 256 MiB available and keeps a minimum pool of 128 MiB. For example, 1 GiB available gives a 512 MiB pool; 24 GiB available gives 12 GiB. This uses available memory, not the machine's advertised RAM, and reserves the other half for MariaDB overhead, PHP, search and the OS. It is a starting budget, not a workload-specific performance guarantee.

`MARIADB_REDO_LOG_SIZE` is selected separately: half the selected pool, rounded down in 64 MiB steps and bounded to 128 MiB..2 GiB. A 512 MiB pool therefore gets 256 MiB of redo; a 12 GiB pool gets 2 GiB. Redo is disk space, not an equivalent RAM allocation. Larger redo reduces checkpoint pressure but needs more disk space and can lengthen crash recovery. The installer does not reduce transaction durability or change per-connection buffers.

Both values are saved in `.env` and passed to MariaDB before its initial SQL import and on subsequent container restarts/recreations. Set `MARIADB_BUFFER_POOL_SIZE=12G MARIADB_REDO_LOG_SIZE=2G` when running setup to choose explicit sizes. Explicit and saved values take precedence; `auto` requests a new calculation during setup. An existing saved `4G` pool is preserved because older files do not record whether it was chosen manually. Invalid sizes or a pool leaving insufficient headroom within host/cgroup/Compose capacity are rejected before persistence and volume replacement. A saved pool is checked against capacity rather than the free RAM left after it has already been allocated.

Setup checks the rendered Compose command before replacing a volume, then reads both actual sizes from a new SQL connection after startup. A custom MariaDB command override must retain both resource arguments. Changes to `.env` do not resize a running server by themselves; live `SET GLOBAL` changes do not update `.env`. Neither `--resume-import` nor `reconfigure.sh --import-status` changes these settings or restarts an active import. Secondary sites created with `site-manager.sh` use their own explicit `.env` budgets and conservative 128 MiB fallbacks, rather than each automatically claiming half of the same host.

New exports also use `--no-autocommit` to group INSERT statements per table during replay; newer dump clients may already do this by default. Existing dumps are not rewritten to change their transactions.

The table prefix comes from the site's `setup.php` (`ktvs_` for every archive KVS ships, whatever the old server used for an imported site) and reaches every script that names a table, the Manticore indexer included, through `TABLES_PREFIX` in `.env`.

The debug switches of the old server's `setup.php` are turned off on import: `enable_debug`, and `sql_debug`, the query log KVS support turns on by hand, which writes every query into `admin/logs/debug_sql_get.txt` and `debug_sql_post.txt` for as long as it stays on.

Not covered: a domain the KVS license does not accept (it needs a new archive from KVS), custom web server rules from the old vhost, and the standalone installer.

#### After the last pass of a large site

Watch the new server for a while after the last pass of a site of millions of files. Right after one, a server stalled: a load far above its number of CPUs, most of the CPU time in the kernel (`sy` in `top` or `vmstat 5`), and MariaDB and SSH barely running. The kernel was moving the cached inodes attached to a removed cgroup (a container that ended, a session that closed) to a cgroup that lives on, while the memory reclaim spun on the locks of the same writeback lists. Its signs are kernel workers named `kworker/...+inode_switch_wbs` (`ps -eo pid,pcpu,args | grep '[+]inode_switch_wbs'`) and removed cgroups that stay counted in `/sys/fs/cgroup/cgroup.stat` (`nr_dying_subsys_memory`, `nr_dying_descendants` on older kernels). The setup looks for them for five seconds once the site runs and says what to do; `./reconfigure.sh --writeback-status`, from the `docker` directory, looks again at any time and changes nothing. After closing the session that ran the passes (SSH, tmux, screen), look again from a new one: that session is a cgroup too, and the inodes its transfers wrote can be attached to it. Start no other pass and no reindex meanwhile.

Linux 7.2.9 fixes two defects of that move, upstream commits f6988c90671e and 407a5d205179, which 7.3-rc5, 6.18.55, 6.12.112 and 6.6.158 carry too: each batch of the move scanned again the inodes still waiting, so once the move fell behind its time grew with the square of their number, and on a kernel with full or lazy preemption its loop never let a Tasks-RCU grace period end, which made a BPF or ftrace detach wait for the whole move. The move and its locks remain on a fixed kernel, so watch the server there too. Before an import, the setup warns when the running kernel belongs to one of those series and lacks them (other runs get a plain line): upgrade it before the last pass. Other series, and kernels numbered by their distribution (Ubuntu, Debian 12, RHEL 8, whose 4.18 has the move), are not known either way.

Never write 2 or 3 to `/proc/sys/vm/drop_caches` during the move: freeing inodes takes the locks the move holds, so it only adds to the contention. Writing 1 frees the page cache alone, which leaves more memory and fewer tasks reclaiming and eases the CPUs, but the move goes on: the reboot is what ends it.

When the server stays saturated, stop the stack and reboot: a clean reboot ended that stall. Stop the web, search and background services first, with the default timeout of ten seconds (none of them needs longer), then MariaDB with up to ten minutes to flush its changed pages and shut down cleanly (`-t 600` also holds for a container created before its stop grace period, which Docker would kill after ten seconds, leaving a crash recovery to the next start):

```bash
cd /opt/kvs/docker
docker compose stop cron manticore nginx php-fpm
docker compose stop -t 600 mariadb
systemctl reboot
```

Once the server is back, start the containers stopped by hand: their restart policy (`unless-stopped`) leaves them stopped at boot, while the others started on their own.

```bash
cd /opt/kvs/docker
docker compose start
```

### Upgrading the Docker stack with kvsctl (preview)

`kvsctl`, in `cli/`, upgrades a single-site Docker installation from the
signed releases of this repository: it backs up the database, pulls the
images of the release, installs its files, restarts the stack, checks the
containers and the site, and rolls back by itself when the new version does
not come up. [cli/README.md](cli/README.md) describes the commands, and
[docs/releasing.md](docs/releasing.md) how a release is made.

For `kvsctl upgrade`, the current release minimum is KVS 7.0.0.
Each target release declares its own minimum in `kvs_min`.

An installation kvsctl manages, from `kvsctl adopt` on (its record is
`kvsctl/state.json`), is upgraded with `kvsctl upgrade` only:
`kvs-install.sh` refuses to update it, and `setup.sh` keeps its MariaDB
series (`kvsctl upgrade --mariadb-series` changes it, after a backup) and
its PHP series: a new `PHP_VERSION` set in `docker/.env` reaches the site
with `kvsctl upgrade`, which installs the images of that series. Until the
first `kvsctl upgrade`, an adopted installation still builds its images with
`setup.sh` and `docker compose build`; once kvsctl has installed a release,
`docker/docker-compose.release.yml` pins its images, and neither
`docker compose build` nor `setup.sh` builds any of its services (`setup.sh`
says `its image is pinned, nothing to build`).

An installation where kvsctl only took or replayed backups (`kvsctl backup`
and `kvsctl restore` need no adoption) is not managed: `kvs-install.sh`
updates it. When the update has to clone the repository again, it moves
`backups/` and `kvsctl/` into the new copy, renamed through
`<install dir>.kvsctl.XXXXXX` beside the installation, never copied; one of
them on another filesystem than the directory above the installation stops
the update, with nothing changed. An update interrupted while it moves them
(Ctrl-C, a closed terminal, SIGTERM) puts them back before it stops. One
killed outright (`kill -9`, a power cut) leaves them in
`<install dir>.kvsctl.XXXXXX`, and the next run of `kvs-install.sh` moves
them back before anything else; one the installation holds again by then,
a newer `backups/` for instance, stays there, named.
The installed copy itself waits in `<install dir>.kvs-install.previous`
while the new one takes its place: the next run puts it back with its
`.env` and its KVS archive, or retires it when the new copy is in place.
The new copy also receives the files the repository does not track: the
additional sites of `docker/multi-site/sites`, a
`docker-compose.override.yml`, the import markers, the logs. A file the
installer cannot tell from one of an older release keeps the old copy in
`<install dir>.previous.XXXXXX`, named at the end of the update.
Until `kvsctl/` is back, `docker/setup.sh` and `docker/reconfigure.sh`
refuse to start on an installation that has no `kvsctl/` of its own, or
an empty one, since the lock they would make there would keep it out;
they name the `mv` that puts it back by hand. So does `kvs-install.sh`
when it could not move it back itself, and it then stops before the
setup.

On any installation, managed or not, `kvs-install.sh`, `docker/setup.sh`
and `docker/reconfigure.sh` change nothing while a kvsctl run holds
`kvsctl/lock`, since the containers they would change meanwhile are not
the ones kvsctl expects. Nor do they after a run that did not finish left
`kvsctl/journal.json`, until `kvsctl recover` has finished or undone that
run; where recover says to finish by hand, remove `kvsctl/journal.json`
before running them for it. Once past that check they hold
`kvsctl/lock` shared for as long as they run, so a kvsctl run started
meanwhile is refused (exit 6) instead of changing the stack beside them.
`reconfigure.sh --import-status`, `--writeback-status` and
`--manticore status` still run, and `kvsctl status`, which only reads the
lock, stops none of them.

`docker/setup.sh` and `docker/reconfigure.sh` (including the run of
`setup.sh` that `kvs-install.sh` starts) also hold `docker/.kvs-scripts.lock`
for as long as they run, and one started while another holds it stops
before it changes anything: both rewrite `.env` from what they read when
they started, so two at once would lose each other's changes. The status
options of `reconfigure.sh` take no such lock.

The mutating commands of `docker/multi-site/site-manager.sh` follow the
same rules: they refuse during a kvsctl run, after an unfinished one and
while `kvsctl/` is set aside, hold `kvsctl/lock` shared, and all but
`stop` hold `docker/.kvs-scripts.lock` too. `list`, `status`,
`caddy-acme-check` and `caddy-live-check` take no lock.

## Compatibility

The latest versions are more stable and we recommend using Debian 13 for the best support.

This script supports the following Linux distributions:

| Operating System | Support |
| --- | --- |
| Debian 12 | ✅ |
| Debian 13 | ✅ |

At present, non-Debian-based distros are not a priority. We recommend using the latest stable version of Debian as it was the development platform for this script. If you wish to use another distro, please open an issue on GitHub with a valid reason for consideration. Your case will be studied, and may provide support through Docker to achieve similar results.

### CPU architectures

The Docker stack builds and runs on amd64 (x86-64) and arm64 (aarch64) servers. Every image it builds on or runs is published for both, and the ionCube loader and yt-dlp the PHP-FPM and cron images download are the builds of the architecture being built, each checked against a sha256 pinned for that architecture. The CI builds the PHP-FPM and cron images, for every PHP series, on both architectures, and the nginx, init and Manticore images on amd64 only. The images and binaries a [kvsctl](#upgrading-the-docker-stack-with-kvsctl-preview) release publishes are linux/amd64 only, so kvsctl manages amd64 servers only, and an arm64 server builds its images from the Dockerfiles with `setup.sh`. The standalone installation takes the MariaDB packages and the ionCube loader of the server's architecture, amd64 or arm64.


### Hardware Recommendations

This script does not have specific minimum requirements, but we recommend using an SSD for KVS and an HDD for mass storage.

Additionally, certain configurations may need to be modified based on your site's needs, such as the number of PHP workers.

However, in general, you should be fine even with a site experiencing a high amount of traffic, unless you have specific usage patterns or inefficient code. This is why SSDs are important, or other measures may need to be implemented to improve performance if it becomes problematic.

### Tested Environment

**Development**: The script has been tested on a system with at least 1 vCPU, 2GB of RAM, and a 10GB SSD, proving sufficient for basic setup and testing.

**Production**: For production environments, we recommend a server configuration with more cores, increased RAM, and significantly more storage. KVS runs efficiently with an optimal configuration; however, performance heavily depends on the SSD speed, KVS theme, and custom plugins. Typically, the database is the most resource-intensive component. Configuring Sphinx can mitigate CPU load if necessary.

**Disk layout (Docker)**: the site files live in `/var/www/<domain>` (bind mount) and the volumes and build cache under the Docker data directory. Docker 29 stores images through containerd, under `/var/lib/containerd` rather than the Docker `data-root`, so moving only `data-root` leaves the images on the system disk. On a host with a small system disk and a large data disk, point `"data-root"` in `/etc/docker/daemon.json` and `root = "..."` in `/etc/containerd/config.toml` at the data disk, and create `/var/www/<domain>` as a symlink or mount on that disk before running the setup. The pre-flight check reports the tightest of these locations.

In a 2023 test, a standard installation left 6.3GB free out of 10GB. Watch demo 6 May 2023: [Demo Video](https://www.youtube.com/watch?v=WIa3xobMBR4).

## Features

- **Docker Support (Recommended)**: Full Docker Compose setup with NGINX, PHP-FPM, MariaDB, Dragonfly cache, and automatic SSL via ACME. The site files stay on the host in `/var/www/<domain>`, for direct access with kvs-cli.
- **Automated KVS Setup**: Installs all necessary dependencies, sets up the database, configures cron jobs, and prepares the webserver. Tailored to meet the [KVS requirements](https://www.kernel-video-sharing.com/en/requirements/).
- **Optimized Web Server Configuration**: Configures NGINX with the latest performance and security enhancements including HTTP/2 with ALPN, 0-RTT support for TLS 1.3, and x25519 support. Configurations are aligned with [Qualys SSL Labs](https://www.ssllabs.com/ssltest/) and Mozilla Foundation security standards, ensuring broad compatibility without compromising on security.
- **SSL Configuration via ACME.sh**: Automatically handles SSL certificate issuance and renewal using ACME.sh with ECDSA support for enhanced security.
- **PHP-FPM pool sizing**: The standalone installer sizes worker limits from host RAM and keeps the configured pool mode; a later run keeps limits you changed in `pool.d/www.conf`. Docker uses a dynamic web pool sized as described in [PHP-FPM capacity](#php-fpm-capacity).
- **Extended PHP Support**: Uses Sury's repository to provide extended PHP version support, incorporating security updates from [Freexian's Debian LTS project](https://www.freexian.com/lts/debian/).
- **Memcached Configuration**: Sets Memcached memory allocation to a level suited for high traffic websites, optimizing cache performance.
- **Automated Updates**: Enables automatic updates for all installed packages and added repositories to keep the server secure and up-to-date.
- **Domain Configuration**: Automatically configures the server domain based on the uploaded CMS license, ensuring correct system operation. DNS zone configuration is still required. The Docker installation takes the domain from the archive name (`KVS_X.X.X_[domain.tld].zip`) only while `docker/.env` saves none: a later run keeps the saved domain, which can be a subdomain the license accepts, and says so when the archive name differs; `DOMAIN=<domain>` switches it.
- **MariaDB Latest LTS**: Installs the latest LTS version of MariaDB, offering more up-to-date solutions than standard repository versions with options to select preferred LTS versions.
- **Optional IonCube Installation**: Provides the option to install or skip IonCube depending on licensing needs.
- **YT-DLP Installation**: Installs yt-dlp, a fork of youtube-dl, and keeps it current. The standalone installation fetches the latest release and replaces it every night; the Docker images carry a checked release and install each newer one once it is checked (see [yt-dlp](#yt-dlp)).

## To-Do

Features are continuously being developed to enhance the script, ensuring it remains comprehensive and up-to-date. For a detailed view of ongoing and planned improvements, visit the [project page](https://github.com/users/MaximeMichaud/projects/2).

If you have suggestions or questions, please feel free to open an issue on GitHub with the 'enhancement' or 'question' label.

Current priorities include increasing SSL flexibility to support configurations such as Cloudflare, improving NGINX configurations (e.g., handling `CF-Connecting-IP`), and integrating Cloudflare settings via API. We are also focused on enhancing testing protocols to identify bugs more efficiently and verifying that the installation is functional and optimized across all script components after completion.

Your input is valuable: if you believe certain enhancements should be prioritized, please let us know.

## Supports

The PHP default depends on the KVS release and its ionCube encoding. Older encoded releases keep their compatible runtime; KVS 7.0.3 and newer defaults to PHP 8.3.

- NGINX mainline: the image `docker/images.lock` pins for Docker, the nginx.org mainline packages for the standalone installation
- MariaDB 11.4 LTS, 11.8 LTS or 12.3 LTS (Default)
- PHP 8.3 for KVS 7.0.3 and newer; PHP 8.1 for KVS 6.2.1 through 7.0.2; PHP 7.4 for older KVS, with the standalone installation only (the Docker installation builds 8.1 to 8.4)
- phpMyAdmin 5.2.3 (or newer)

## Customization and Limitations

While this script is designed for a straightforward deployment on systems that do not already have a web server setup, it may require adjustments based on your server's specific setup and traffic needs. Here are a few points to consider:

- **Existing LEMP Stacks**: If you already have a LEMP stack installed and are familiar with its configuration, you may opt to use the NGINX configuration provided in this repository. This allows you to leverage the optimizations without running the script.
- **Server Configuration Understanding**: It is beneficial to review the functions within the script to understand the recommended configurations for NGINX, PHP-FPM, and Memcached. Specifically, the script adjusts NGINX to align with PHP-FPM settings and increases Memcached's default memory allocation, which is typically insufficient in default distribution installations.
- **Web Server Compatibility**: The script is optimized for NGINX and does not support other web servers such as Apache2, LiteSpeed, or Caddy. If your environment uses these or other web servers, manual configuration adjustments will be necessary.
- **Distro Compatibility**: This script is primarily designed for use with Debian-based distributions.

These points should help you tailor the installation to your needs, providing a deeper understanding of the Kernel Video Sharing platform configuration requirements and ensuring optimal performance.

## Contributing

Contributions to the script are welcome! If you have improvements or bug fixes, please fork the repository and submit a pull request.
