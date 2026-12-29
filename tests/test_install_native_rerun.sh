#!/bin/bash
# shellcheck disable=SC1091,SC2034,SC2154,SC2329
# The second run of the native installer, over a site that is in place or
# after a first run that was cut short: it finishes what is missing and loses
# nothing the owner has. Each case sources the installer in its own shell.
set -u

cd "$(dirname "$0")/.." || exit 1
readonly REPO=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; exit 1; }

run_case() {
  local title="$1" name="$2"
  if (
    case_dir="$work/$name"
    mkdir "$case_dir" || exit 1
    # shellcheck source=/dev/null
    source "$REPO/kvs-install.sh"
    "$name"
  ); then
    echo "ok - $title"
  else
    echo "not ok - $title" >&2
    failures=$((failures + 1))
  fi
}

# setup_db.php comes early in the KVS archives, and its presence is what tells
# a later run that the site is installed: an extraction stopped after it left
# a site without its blocks, theme and languages that no run ever completed.
interrupted_extraction_is_finished() {
  local src="$case_dir/src" root="$case_dir/root" site="$case_dir/www"
  mkdir -p "$src/_INSTALL" "$src/admin/include" "$src/template" "$root"
  echo rewrites >"$src/_INSTALL/nginx_config.txt"
  echo "define('DB_PASS','pass');" >"$src/admin/include/setup_db.php"
  head -c 3000000 /dev/zero >"$src/template/big.tpl"
  (cd "$src" && zip -q "$root/KVS_7.0.2_[example.com].zip" _INSTALL/nginx_config.txt \
    admin/include/setup_db.php template/big.tpl) || fail "could not make the archive"

  # A file size limit stops the real unzip in the last member, as a full
  # disk does.
  if (ulimit -c 0; ulimit -f 1000; extract_kvs_archive "$site" "$root") </dev/null >/dev/null 2>&1; then
    fail "an extraction cut short passed"
  fi
  extract_kvs_archive "$site" "$root" </dev/null >"$case_dir/log" 2>&1 || fail "the next run did not extract: $(cat "$case_dir/log")"
  cmp -s "$src/template/big.tpl" "$site/template/big.tpl" ||
    fail "the next run took the partial site for an installed one"
  cmp -s "$src/admin/include/setup_db.php" "$site/admin/include/setup_db.php" ||
    fail "setup_db.php was not extracted"
}

# What the owner's site needs around install_KVS: an archive to find, the
# rewrites in place, a database that answers and a chown the test may run.
installed_site() {
  DOMAIN=example.com URL=example.com PHP=8.3
  KVS_WWW_ROOT="$case_dir/www" KVS_NGINX_DIR="$case_dir/nginx" KVS_ARCHIVE_DIR="$case_dir/upload"
  site="$KVS_WWW_ROOT/$DOMAIN"
  mkdir -p "$site/admin/include" "$KVS_NGINX_DIR/globals" "$KVS_ARCHIVE_DIR" "$case_dir/bin"
  echo '# rewrites' >"$KVS_NGINX_DIR/globals/kvs.conf"
  printf '%s\n' '<?php' "\$config['project_url']=\"https://example.com\";" >"$site/admin/include/setup.php"
  printf '%s\n' '<?php' "define('DB_LOGIN','example.com');" "define('DB_PASS','S3cret');" \
    "define('DB_DEVICE','example.com');" >"$site/admin/include/setup_db.php"
  printf '#!/bin/sh\nexit 0\n' >"$case_dir/bin/chown"
  chmod +x "$case_dir/bin/chown"
  PATH="$case_dir/bin:$PATH"
  mariadb() {
    case "$*" in
      "") cat >>"$case_dir/sql" ;;
      *information_schema.tables*) echo 180 ;;
      *INITIAL_VERSION*) echo 7.0.2 ;;
      *"SELECT User FROM mysql.user"*) printf 'User\nexample.com\n' ;;
    esac
  }
}

# The installer gives the database user the password setup_db.php holds. One
# it could not read there got a new random password in MariaDB only, and the
# site no longer reached its database.
hand_edited_database_password_is_kept() {
  local line sql
  installed_site
  while IFS='|' read -r line sql; do
    printf '%s\n' '<?php' "define('DB_LOGIN','example.com');" "// define('DB_PASS','pass');" "$line" \
      "define('DB_DEVICE','example.com');" >"$site/admin/include/setup_db.php"
    rm -f "$case_dir/sql"
    install_KVS >"$case_dir/log" 2>&1 || fail "the re-run refused $line: $(cat "$case_dir/log")"
    grep -Fxq "ALTER USER \`example.com\`@localhost IDENTIFIED BY '$sql';" "$case_dir/sql" ||
      fail "the database user lost the password of $line: $(cat "$case_dir/sql")"
  done <<'LINES'
define('DB_PASS','S3cret'); // was 'old'|S3cret
define( 'DB_PASS', 'S3cret' );|S3cret
define("DB_PASS", "a\$b\"c\x41");|a$b"cA
DEFINE ('DB_PASS' , 'it\'s \\ ok');|it\'s \\ ok
LINES

  # A password only PHP can compute: the step stops before MariaDB changes.
  for line in "define('DB_PASS', getenv('KVS_DB_PASS'));" "const DB_PASS = 'S3cret';" "require '/etc/kvs-db.php';"; do # pragma: allowlist secret
    printf '%s\n' '<?php' "$line" >"$site/admin/include/setup_db.php"
    rm -f "$case_dir/sql"
    if install_KVS >"$case_dir/log" 2>&1; then fail "an unreadable database password was accepted: $line"; fi
    [[ ! -e "$case_dir/sql" ]] || fail "the database user changed for $line: $(cat "$case_dir/sql")"
    grep -q 'cannot read the database password' "$case_dir/log" || fail "the refusal gives no reason: $line"
  done
}

# setup.php names the programs KVS runs. The stock archives name
# /usr/bin/magick, which Debian 12 lacks, or /usr/local/bin; every run also
# moved /usr/local/bin to /usr/bin, undoing the owner's own ffmpeg.
setup_php_programs_exist_on_the_server() {
  local got bin
  installed_site
  KVS_HOST_ROOT="$case_dir/host"
  mkdir -p "$KVS_HOST_ROOT/usr/bin" "$KVS_HOST_ROOT/usr/local/bin"
  for bin in ffmpeg convert mariadb-dump; do
    install -m 755 /dev/null "$KVS_HOST_ROOT/usr/bin/$bin"
  done
  programs() {
    printf '%s\r\n' '<?php' "\$config['project_url']=\"https://example.com\";" \
      "\$config['php_path']=\"$1/php\";" "\$config['ffmpeg_path']=\"$1/ffmpeg\";" \
      "\$config['image_magick_path']=\"$1/$2\";" "\$config['mysqldump_path']=\"$1/mysqldump\";" \
      >"$site/admin/include/setup.php"
    install_KVS >"$case_dir/log" 2>&1 || fail "install_KVS failed: $(cat "$case_dir/log")"
    got=$(sed -n 's/.*_path.*="\(.*\)";\r$/\1/p' "$site/admin/include/setup.php" | paste -sd' ')
    [[ "$got" == "$3" ]] || fail "programs under $1: got '$got', expected '$3'"
  }
  # Debian 12 (ImageMagick 6), with a current and an older archive.
  programs /usr/bin magick "/usr/bin/php8.3 /usr/bin/ffmpeg /usr/bin/convert /usr/bin/mariadb-dump"
  programs /usr/local/bin convert "/usr/bin/php8.3 /usr/bin/ffmpeg /usr/bin/convert /usr/bin/mariadb-dump"
  # Debian 13 has magick, and mysqldump where the package gives the link.
  install -m 755 /dev/null "$KVS_HOST_ROOT/usr/bin/magick"
  install -m 755 /dev/null "$KVS_HOST_ROOT/usr/bin/mysqldump"
  programs /usr/bin magick "/usr/bin/php8.3 /usr/bin/ffmpeg /usr/bin/magick /usr/bin/mysqldump"
  # The owner's own ffmpeg stays.
  install -m 755 /dev/null "$KVS_HOST_ROOT/usr/local/bin/ffmpeg"
  programs /usr/local/bin convert "/usr/bin/php8.3 /usr/local/bin/ffmpeg /usr/bin/magick /usr/bin/mysqldump"
}

# The nginx step over the site of installed_site, with a package manager and
# an nginx that say yes; NGINX_RC makes nginx reject the configuration.
nginx_step() {
  VERSION_ID=13 OS=debian USE_WWW=false APT_SOURCES_DIR="$case_dir" NGINX_RC=0
  NGINX_MIME_TYPES="$case_dir/mime.types"
  echo 'text/css css; application/javascript js;' >"$NGINX_MIME_TYPES"
  set_site_hostnames
  check_ports() { :; }
  curl() { :; }
  gpg() { :; }
  lsb_release() { echo trixie; }
  apt-get() { :; }
  openssl() { [[ "$1" != dhparam ]] || : >"$3"; }
  nginx() { return "$NGINX_RC"; }
  service() { echo "$*" >>"$case_dir/services"; }
}

# conf.d is written again on every run, with the site disabled until the
# certificate step. Over a live site any failure in between (a download, the
# database, a full disk) left it down for good.
live_site_stays_enabled_through_the_run() {
  local conf
  installed_site
  nginx_step
  conf="$KVS_NGINX_DIR/conf.d"
  mkdir -p "$conf" "$KVS_NGINX_DIR/ssl/$DOMAIN"
  echo '# live' >"$conf/$DOMAIN.conf"
  echo certificate >"$KVS_NGINX_DIR/ssl/$DOMAIN/cert.pem"
  echo key >"$KVS_NGINX_DIR/ssl/$DOMAIN/key.pem"

  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "the nginx step failed: $(cat "$case_dir/log")"
  grep -qs 'listen  *443' "$conf/$DOMAIN.conf" || fail "the live site is off after the nginx step: $(ls "$conf")"
  [[ ! -e "$conf/sslgen.conf" && ! -e "$conf/$DOMAIN.conf.disabled" ]] ||
    fail "the challenge server hides the live site: $(ls "$conf")"
  grep -q 'letsencrypt.conf' "$conf/$DOMAIN.conf" || fail "the site does not answer the ACME challenge"

  # The certificate step finds it enabled: a check, a restart, no change.
  : >"$case_dir/services"
  enable_site_vhost >"$case_dir/log" 2>&1 || fail "the certificate step refused the enabled site: $(cat "$case_dir/log")"
  [[ "$(cat "$case_dir/services")" == "nginx restart" ]] || fail "nginx was not restarted for the certificate"
  NGINX_RC=1
  if enable_site_vhost >/dev/null 2>&1; then fail "a configuration nginx rejects passed"; fi
  [[ -f "$conf/$DOMAIN.conf" ]] || fail "a rejected configuration turned the site off"

  # Without a certificate or without a site, the challenge server comes first.
  NGINX_RC=0
  rm "$KVS_NGINX_DIR/ssl/$DOMAIN/key.pem"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "a run without a certificate failed: $(cat "$case_dir/log")"
  [[ -f "$conf/sslgen.conf" && -f "$conf/$DOMAIN.conf.disabled" && ! -e "$conf/$DOMAIN.conf" ]] ||
    fail "a site without a certificate was enabled: $(ls "$conf")"
}

# The same step empties conf.d and replaces nginx.conf: what the owner had
# put there was gone without a copy.
replaced_nginx_files_are_kept() {
  local conf saved
  installed_site
  nginx_step
  conf="$KVS_NGINX_DIR/conf.d"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "the first run failed: $(cat "$case_dir/log")"
  enable_site_vhost >/dev/null 2>&1 || fail "the site was not enabled"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "an unchanged re-run failed: $(cat "$case_dir/log")"
  [[ -z "$(find "$KVS_NGINX_DIR" -name 'replaced-*')" ]] || fail "files nobody changed were set aside"
  enable_site_vhost >/dev/null 2>&1 || fail "the site was not enabled again"

  echo '# my limit' >>"$conf/$DOMAIN.conf"
  echo '# my real IP setting' >>"$KVS_NGINX_DIR/nginx.conf"
  echo 'server { server_name blog.example.net; }' >"$conf/my blog.conf"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "the re-run failed: $(cat "$case_dir/log")"
  saved=$(find "$KVS_NGINX_DIR" -maxdepth 1 -name 'replaced-*')
  [[ -d "$saved" ]] || fail "the owner's nginx files are lost: $(find "$KVS_NGINX_DIR" -type f)"
  grep -Fq "$saved" "$case_dir/log" || fail "the output does not say where the files are"
  if ! grep -Fxq '# my limit' "$saved/conf.d/$DOMAIN.conf" ||
      ! grep -Fxq '# my real IP setting' "$saved/nginx.conf" ||
      ! grep -q blog.example.net "$saved/conf.d/my blog.conf"; then
    fail "a changed file is missing from $saved"
  fi
  [[ "$(find "$saved" -type f | wc -l)" -eq 3 ]] || fail "unchanged files were kept too: $(find "$saved" -type f)"
  [[ -f "$KVS_NGINX_DIR/globals/kvs.conf" ]] || fail "the KVS rewrites are gone"
}

# acme.sh refuses to issue when the domain went behind a proxy, a limit is
# reached or port 80 is closed. The certificate the site had, still valid,
# was then replaced by a self-signed one that browsers refuse.
valid_certificate_survives_a_failed_issue() {
  local ssl_dir name
  DOMAIN=example.com URL=example.com SSL_PROVIDER=letsencrypt EMAIL=admin@example.com
  KVS_NGINX_DIR="$case_dir/nginx"
  ssl_dir="$KVS_NGINX_DIR/ssl/$DOMAIN"
  mkdir -p "$ssl_dir"
  cd "$case_dir" || fail "no case directory"
  cat >acme.sh <<'ACME'
#!/bin/sh
[ "$1" != --issue ]
ACME
  chmod +x acme.sh
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 5 -subj "/CN=Test CA" \
    -keyout ca.key -out ca.crt 2>/dev/null || fail "no test authority"
  # certificate <host> <days>: signed by the test authority.
  certificate() {
    printf 'subjectAltName=DNS:%s\n' "$1" >site.ext
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$1" \
      -keyout "$ssl_dir/key.pem" -out site.csr 2>/dev/null || fail "no test request"
    openssl x509 -req -in site.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days "$2" \
      -extfile site.ext -out "$ssl_dir/cert.pem" 2>/dev/null || fail "no test certificate"
    cat "$ssl_dir/cert.pem" "$ssl_dir/key.pem" >before
  }
  # issue <expected mode> <kept|replaced> <case>
  issue() {
    CERTIFICATE_MODE=""
    issue_site_certificate "$case_dir/acme.sh" --issue -d "$DOMAIN" >log 2>&1 || fail "$3: the step failed: $(cat log)"
    if cat "$ssl_dir/cert.pem" "$ssl_dir/key.pem" | cmp -s - before; then name=kept; else name=replaced; fi
    [[ "$name $CERTIFICATE_MODE" == "$2 $1" ]] || fail "$3: certificate $name, mode $CERTIFICATE_MODE"
  }

  certificate example.com 5
  SSL_CERT_FILE="$case_dir/ca.crt" issue public kept "a certificate the system trusts"
  grep -q 'keeps the one it had' log || fail "the output does not say the certificate is kept"
  ! grep -q 'self-signed' log || fail "the output speaks of a self-signed certificate"
  issue private kept "a certificate of a private authority"
  mariadb() { case "$*" in *COALESCE*) echo 0 ;; *) cat >sql ;; esac; }
  configure_kvs_servers_tls >/dev/null 2>&1 || fail "the storage step refused the kept certificate"
  grep -q 'streaming_skip_ssl_check = 1' sql || fail "the storage check trusts a private authority"

  certificate other.example.net 5
  issue selfsigned replaced "a certificate for another host"
  certificate example.com 5
  openssl ecparam -name prime256v1 -genkey -noout -out "$ssl_dir/key.pem"
  issue selfsigned replaced "a key of another certificate"
  # The self-signed one of that run is made again by the next.
  cat "$ssl_dir/cert.pem" "$ssl_dir/key.pem" >before
  issue selfsigned replaced "a self-signed certificate"
}

# acme.sh as install_acme.sh meets it: a source tree under /root, the script
# it installed, and what it was asked to issue in the file "issued".
acme_step() {
  DOMAIN=example.com URL=example.com SSL_PROVIDER=letsencrypt EMAIL=admin@example.com SERVER_IP=192.0.2.10
  KVS_NGINX_DIR="$case_dir/nginx"
  command mkdir -p "$case_dir/root/acme.sh"
  printf '#!/bin/sh\ntouch %q\n' "$case_dir/installed" >"$case_dir/root/acme.sh/acme.sh"
  chmod +x "$case_dir/root/acme.sh/acme.sh"
  cd() { builtin cd "${1/#\/root/$case_dir/root}"; }
  mkdir() { command mkdir "${@/#\/var\/www/$case_dir/www}"; }
  ufw() { :; }; chown() { :; }; service() { :; }; dig() { :; }
  enable_site_vhost() { :; }
  /root/.acme.sh/acme.sh() {
    case $1 in
      --info) [[ ! -e "$case_dir/domain.conf" ]] || echo "DOMAIN_CONF=$case_dir/domain.conf" ;;
      --issue) printf '%s\n' "$*" >"$case_dir/issued" ;;
    esac
  }
  issue_site_certificate() { "$@"; }
}

# acme.sh takes another list of names for a new certificate and replaces the
# valid one. A re-run without an answer about www's address, or with a name
# the owner added, asked for fewer names than the site has.
certificate_names_survive_the_rerun() {
  acme_step
  printf '%s\n' "Le_Domain='example.com'" "Le_Alt='www.example.com,media.example.com'" >"$case_dir/domain.conf"
  install_acme.sh >"$case_dir/log" 2>&1 || fail "the certificate step failed: $(cat "$case_dir/log")"
  grep -q -- '^--issue -d example.com -d www.example.com -d media.example.com -w ' "$case_dir/issued" ||
    fail "the certificate loses names: $(cat "$case_dir/issued")"
  # No other name saved, then a www record that points here.
  printf '%s\n' "Le_Domain='example.com'" "Le_Alt='no'" >"$case_dir/domain.conf"
  dig() { echo 192.0.2.10; }
  install_acme.sh >"$case_dir/log" 2>&1 || fail "the certificate step failed: $(cat "$case_dir/log")"
  grep -q -- '^--issue -d example.com -d www.example.com -w ' "$case_dir/issued" ||
    fail "wrong names after a first certificate: $(cat "$case_dir/issued")"
}

# The keyring steps with a real gpg over a download that fails, then one
# that works. The installer wrote over the keyring in place either way.
apt_keyrings_survive_a_failed_download() {
  local name
  APT_KEYRINGS_DIR="$case_dir/keyrings" APT_SOURCES_DIR="$case_dir/sources"
  VERSION_ID=13 ID=debian OS=debian PHP=8.3 database_ver=11.8 webserver=nginx
  mkdir -p "$APT_KEYRINGS_DIR" "$APT_SOURCES_DIR" "$case_dir/gnupg"
  chmod 700 "$case_dir/gnupg"
  export GNUPGHOME="$case_dir/gnupg"
  for name in nginx mariadb php.sury.org; do echo "key of $name" >"$APT_KEYRINGS_DIR/$name.gpg"; done
  check_ports() { :; }
  lsb_release() { echo trixie; }
  # The package manager refuses, which ends each step after its keyring.
  apt-get() { return 100; }
  curl() { return 22; }
  steps() { aptinstall_nginx; aptinstall_mariadb; aptinstall_php; }

  steps >"$case_dir/log" 2>&1
  for name in nginx mariadb php.sury.org; do
    [[ "$(cat "$APT_KEYRINGS_DIR/$name.gpg")" == "key of $name" ]] ||
      fail "the $name keyring is lost: $(stat -c '%s bytes' "$APT_KEYRINGS_DIR/$name.gpg")"
    grep -Fq "signed-by=$APT_KEYRINGS_DIR/$name.gpg" "$APT_SOURCES_DIR"/*.list || fail "no source uses the $name keyring"
  done
  [[ "$(find "$APT_KEYRINGS_DIR" -type f | wc -l)" -eq 3 ]] || fail "a partial keyring stays: $(ls "$APT_KEYRINGS_DIR")"

  curl() { printf 'new key' | gpg --enarmor 2>/dev/null; }
  steps >"$case_dir/log" 2>&1
  for name in nginx mariadb php.sury.org; do
    [[ "$(cat "$APT_KEYRINGS_DIR/$name.gpg")" == "new key" ]] || fail "the $name keyring was not refreshed"
    [[ "$(stat -c %a "$APT_KEYRINGS_DIR/$name.gpg")" == 644 ]] || fail "apt cannot read the $name keyring"
  done
}

# The stock "-m 64" was looked for anywhere: an owner's "-m 640" became
# "-m 2560", 2.5 GB that the server may not have.
memcached_size_is_kept() {
  local size
  apt-get() { :; }
  systemctl() { :; }
  sed() { command sed "${@/#\/etc\/memcached.conf/$case_dir/memcached.conf}"; }
  while read -r size; do
    printf '%s\n' '-d' "-m ${size%:*}" '-p 11211' >"$case_dir/memcached.conf"
    aptinstall_memcached >"$case_dir/log" 2>&1 || fail "the memcached step failed: $(cat "$case_dir/log")"
    grep -Fxq -- "-m ${size#*:}" "$case_dir/memcached.conf" ||
      fail "-m ${size%:*} became $(grep -- '^-m' "$case_dir/memcached.conf")"
  done <<<$'640:640\n1024:1024\n64:256\n256:256'
}

# A loader copied over the one PHP uses, on a disk that fills up, left half
# a file: PHP no longer started, the site and the KVS cron were down.
ioncube_loader_survives_a_failed_copy() {
  IONCUBE=YES PHP=8.3 IONCUBE_WORK_DIR="$case_dir/work" KVS_PHP_INI_DIR="$case_dir/php" php_path="$case_dir/ext"
  mkdir -p "$php_path" "$IONCUBE_WORK_DIR" "$case_dir/src/ioncube"
  echo "loader in use" >"$php_path/ioncube_loader_lin_8.3.so"
  head -c 300000 /dev/zero >"$case_dir/src/ioncube/ioncube_loader_lin_8.3.so"
  tar -czf "$case_dir/loaders.tar.gz" -C "$case_dir/src" ioncube
  dpkg() { echo amd64; }
  curl() { cp "$case_dir/loaders.tar.gz" "$4"; }
  systemctl() { :; }
  # The file size limit stands for the full disk, for this copy alone.
  cp() { (
    [[ "$1" != *.so ]] || { trap '' XFSZ; ulimit -f 100; }
    command cp "$@"
  ); }
  if install_ioncube >"$case_dir/log" 2>&1; then fail "a loader cut short was accepted"; fi
  [[ "$(head -c 20 "$php_path/ioncube_loader_lin_8.3.so" | tr -d '\0')" == "loader in use" ]] ||
    fail "the loader PHP uses is now $(stat -c %s "$php_path/ioncube_loader_lin_8.3.so") bytes of 300000"
  [[ "$(ls -A "$php_path")" == ioncube_loader_lin_8.3.so ]] || fail "a partial loader stays: $(ls -A "$php_path")"

  unset -f cp
  install_ioncube >"$case_dir/log" 2>&1 || fail "the ionCube step failed: $(cat "$case_dir/log")"
  [[ "$(stat -c '%s %a' "$php_path/ioncube_loader_lin_8.3.so")" == "300000 644" ]] || fail "the new loader is not in place"
}

# An arm64 server got a source marked amd64: apt found no MariaDB in it and
# installed the distribution's own series, not the one that was chosen.
mariadb_source_matches_the_architecture() {
  local machine
  APT_KEYRINGS_DIR="$case_dir" APT_SOURCES_DIR="$case_dir" ID=debian database_ver=11.8
  curl() { echo key; }
  gpg() { cat >"$4"; }
  lsb_release() { echo trixie; }
  apt-get() { :; }
  systemctl() { :; }
  for machine in arm64 amd64; do
    dpkg() { echo "$machine"; }
    aptinstall_mariadb >"$case_dir/log" 2>&1 || fail "the MariaDB step failed: $(cat "$case_dir/log")"
    grep -q "arch=$machine\] https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian trixie main" "$case_dir/mariadb.list" ||
      fail "wrong source on $machine: $(cat "$case_dir/mariadb.list")"
  done
}

# The README says to size the PHP workers to the site. Every run put its own
# counts back over them.
php_workers_sized_by_hand_are_kept() {
  local pool first
  PHP=8.3 KVS_PHP_INI_DIR="$case_dir/php"
  pool="$KVS_PHP_INI_DIR/8.3/fpm/pool.d/www.conf"
  mkdir -p "${pool%/*}"
  printf '%s\n' '[www]' 'pm = dynamic' 'pm.max_children = 5' 'pm.start_servers = 2' \
    'pm.min_spare_servers = 1' 'pm.max_spare_servers = 3' >"$pool"
  systemctl() { :; }
  grep() { if [[ "$1" == MemTotal ]]; then echo "MemTotal: $memory kB"; else command grep "$@"; fi; }
  # workers <max children, start, min spare, max spare>
  workers() {
    configure_dynamic_php_fpm >"$case_dir/log" 2>&1 || fail "the PHP-FPM step failed: $(cat "$case_dir/log")"
    [[ "$(sed -n 's/^pm\..*= //p' "$pool" | tr '\n' ' ')" == "$1 " ]] ||
      fail "worker counts $(sed -n 's/^pm\..*= //p' "$pool" | tr '\n' ' ')instead of $1"
  }

  memory=8388608
  workers "64 16 8 32"
  first=$(cat "$pool")
  # Another amount of memory: the installer's own counts follow it.
  memory=4194304
  workers "32 8 4 16"
  sed -i 's/max_children = .*/max_children = 40/' "$pool"
  workers "40 8 4 16"
  command grep -q 'set by hand' "$case_dir/log" || fail "the output does not say the counts stay"
  printf '%s\n' "${first/pm = dynamic/pm = static}" | sed 's/max_children = .*/max_children = 20/' >"$pool"
  workers "20 16 8 32"
}

# The default series moved from 11.8 to 12.3: the same command, run again
# later, upgraded the database server for good without a word.
mariadb_series_is_kept() {
  local asked
  APT_SOURCES_DIR="$case_dir"
  # defaults [variable=value...]: the series a headless run selects.
  defaults() (
    unset database_ver DATABASE_VER
    HEADLESS=y INSTALL_TYPE=2
    [[ -z "${1:-}" ]] || declare "$1"
    initialize_runtime_defaults
    echo "$database_ver"
  )
  # offered: the answer the menu suggests.
  offered() (
    DATABASE_VER="" AUTOPACKAGEUPDATE="" IONCUBE=""
    HEADLESS=n
    prompt_read() {
      [[ "${!#}" != DATABASE_VER ]] || { echo "$5" >"$case_dir/offered"; exit 0; }
      printf -v "${!#}" '%s' "$5"
    }
    installQuestions >/dev/null 2>&1
  )

  [[ "$(defaults)" == 12.3 ]] || fail "a new server gets $(defaults)"
  echo "deb [signed-by=/usr/share/keyrings/mariadb.gpg arch=amd64] https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/debian trixie main" \
    >"$case_dir/mariadb.list"
  [[ "$(defaults)" == 11.8 ]] || fail "a re-run moves a server from MariaDB 11.8 to $(defaults)"
  [[ "$(defaults database_ver=12.3)" == 12.3 ]] || fail "an explicit series is ignored"
  offered
  asked=$(cat "$case_dir/offered")
  [[ "$asked" == 2 ]] || fail "the menu suggests $asked on a server with MariaDB 11.8"
}

# The crontabs of the test: one file per user.
crontabs() {
  crontab() {
    local user=root
    if [[ "$1" == -u ]]; then user=$2; shift 2; fi
    if [[ "$1" == -l ]]; then cat "$case_dir/$user"; else cat >"$case_dir/$user"; fi
  }
  DOMAIN=example.com PHP=8.3
}

# Everything between two markers was the installer's. A job the owner put
# there, or an end marker lost while editing, and root's crontab lost its
# own jobs: backups, renewals.
owner_cron_jobs_survive() {
  local job
  crontabs
  cat >"$case_dir/root" <<'CRON'
MAILTO=admin@example.com
# BEGIN KVS CRON: example.com
* * * * * cd /var/www/example.com/admin/include && /usr/bin/php8.3 cron.php > /dev/null 2>&1
5 1 * * * /usr/local/bin/inside-kvs-block
# END KVS CRON: example.com
# BEGIN KVS YT-DLP UPDATE
0 0 * * * '/usr/local/bin/kvs-update-yt-dlp' > /dev/null 2>&1
# my own jobs
0 3 * * * /usr/local/bin/nightly-backup
12 4 * * * "/root/.acme.sh"/acme.sh --cron --home "/root/.acme.sh" > /dev/null
CRON
  : >"$case_dir/www-data"
  insert_cronjob >"$case_dir/log" 2>&1 || fail "the cron step failed: $(cat "$case_dir/log")"
  for job in MAILTO=admin@example.com inside-kvs-block '# my own jobs' nightly-backup 'acme.sh --cron'; do
    grep -Fq -- "$job" "$case_dir/root" || fail "root's crontab lost $job"
  done
  [[ "$(grep -c kvs-update-yt-dlp "$case_dir/root")" -eq 1 && "$(grep -c 'KVS YT-DLP' "$case_dir/root")" -eq 2 ]] ||
    fail "wrong yt-dlp block: $(cat "$case_dir/root")"
  ! grep -q 'cron.php\|KVS CRON' "$case_dir/root" || fail "the KVS job still runs as root"

  # The next run changes nothing.
  cp "$case_dir/root" "$case_dir/before"
  insert_cronjob >/dev/null 2>&1 || fail "the cron step failed again"
  cmp -s "$case_dir/root" "$case_dir/before" || fail "each run changes root's crontab: $(diff "$case_dir/before" "$case_dir/root")"
}

# The job of the site was written anew: a log file the owner sends its
# output to, or another schedule, was back to the default after each run.
site_cron_schedule_is_kept() {
  local jobs
  crontabs
  : >"$case_dir/root"
  cat >"$case_dir/www-data" <<'CRON'
# BEGIN KVS CRON: example.com
*/2 * * * * cd /var/www/example.com/admin/include && /usr/bin/php8.1 cron.php >> /var/log/kvs/cron.log 2>&1
# END KVS CRON: example.com
CRON
  insert_cronjob >"$case_dir/log" 2>&1 || fail "the cron step failed: $(cat "$case_dir/log")"
  jobs=$(grep cron.php "$case_dir/www-data")
  [[ "$jobs" == '*/2 * * * * cd /var/www/example.com/admin/include && /usr/bin/php8.3 cron.php >> /var/log/kvs/cron.log 2>&1' ]] ||
    fail "the cron job of the site became: $jobs"
  # A server without the job gets the default one.
  : >"$case_dir/www-data"
  insert_cronjob >"$case_dir/log" 2>&1 || fail "the cron step failed: $(cat "$case_dir/log")"
  grep -Fxq '* * * * * cd /var/www/example.com/admin/include && /usr/bin/php8.3 cron.php > /dev/null 2>&1' "$case_dir/www-data" ||
    fail "no default job: $(cat "$case_dir/www-data")"
}

# git keeps the directory of a clone whose checkout failed, with the part of
# the script that was written, or none of it. The next runs
# took it for acme.sh, could not run it and fell back to a self-signed
# certificate each time.
incomplete_acme_clone_is_made_again() {
  acme_step
  rm "$case_dir/root/acme.sh/acme.sh"
  echo config >"$case_dir/root/acme.sh/leftover"
  git() {
    [[ "$1" == clone && ! -e acme.sh ]] || return 128
    command mkdir acme.sh
    printf '#!/bin/sh\ntouch %q\n' "$case_dir/installed" >acme.sh/acme.sh
    chmod +x acme.sh/acme.sh
  }
  install_acme.sh >"$case_dir/log" 2>&1 || fail "the certificate step failed: $(cat "$case_dir/log")"
  [[ -e "$case_dir/installed" ]] || fail "acme.sh was not installed: $(cat "$case_dir/log")"
  [[ -n "$(find "$case_dir/root" -name leftover)" ]] || fail "the directory in the way was deleted"
  # The script itself was cut short.
  rm "$case_dir/installed"
  printf '#!/bin/sh\n_info() {\n  echo' >"$case_dir/root/acme.sh/acme.sh"
  install_acme.sh >"$case_dir/log" 2>&1 || fail "the certificate step failed: $(cat "$case_dir/log")"
  [[ -e "$case_dir/installed" ]] || fail "a partial acme.sh was used: $(cat "$case_dir/log")"
  # The complete clone serves the next run.
  git() { fail "cloned again"; }
  install_acme.sh >"$case_dir/log" 2>&1 || fail "the certificate step failed: $(cat "$case_dir/log")"

  # Without a clone the step fails and says so.
  rm "$case_dir/root/acme.sh/acme.sh"
  git() { return 128; }
  if (install_acme.sh) >"$case_dir/log" 2>&1; then fail "a failed clone passed"; fi
  grep -q 'Could not download acme.sh' "$case_dir/log" || fail "a failed clone says nothing"
}

# KVS updates itself from its admin panel, the archive in /root stays the old
# one. PHP went back to the series of that archive, which cannot run the
# encoded files of the update: the site was down.
php_follows_the_installed_release() {
  local step
  installed_site
  unset PHP
  HEADLESS=y IONCUBE=YES SSL_PROVIDER=selfsigned USE_WWW=false KVS_PHP_VERSION="" php_path=""
  (cd "$case_dir" && mkdir -p src/admin/include &&
    echo "\$config['project_licence_domain']=\"example.com\";" >src/admin/include/setup.php &&
    cd src && python3 -m zipfile -c "$KVS_ARCHIVE_DIR/KVS_7.0.2_[example.com].zip" admin) || fail "no test archive"
  for step in $(declare -f script | grep -o 'run_install_step "[^"]*" "[^"]*" [^ ;]*' | sed 's/.* //'); do
    [[ "$step" == whatisdomain ]] || eval "$step() { :; }"
  done
  setupdone() { :; }
  aptinstall_php() { echo "$PHP $php_path" >"$case_dir/php-installed"; }
  # php_for <installed version>
  php_for() {
    printf '%s\n' '<?php' "\$config['project_version'] = \"$1\";" >"$site/admin/include/version.php"
    script >"$case_dir/log" 2>&1 || fail "the run failed: $(tail -5 "$case_dir/log")"
    cat "$case_dir/php-installed"
  }

  [[ "$(php_for 7.0.3)" == "8.3 /usr/lib/php/20230831" ]] || fail "KVS 7.0.3 gets PHP $(cat "$case_dir/php-installed")"
  [[ "$(php_for 7.0.2)" == "8.1 /usr/lib/php/20210902" ]] || fail "KVS 7.0.2 gets PHP $(cat "$case_dir/php-installed")"
  KVS_PHP_VERSION=8.2
  [[ "$(php_for 7.0.3)" == "8.2 "* ]] || fail "an explicit PHP is ignored"
  # No site yet: the archive decides.
  KVS_PHP_VERSION=""
  php_for 7.0.3 >/dev/null
  rm "$site/admin/include/setup_db.php"
  [[ "$(php_for 7.0.3)" == "8.1 "* ]] || fail "a first run does not follow the archive"
}

# The DNS check says OK for an AAAA record of the server, but nginx listened
# on IPv4 alone: visitors with IPv6 only were refused.
site_answers_on_ipv6() {
  local file
  installed_site
  nginx_step
  KVS_HOST_ROOT="$case_dir/host"
  mkdir -p "$KVS_NGINX_DIR/conf.d" "$KVS_HOST_ROOT/proc/net"
  # listeners <address prefix, as an expression> <file>: port and options of each.
  listeners() { sed -n -E "s/^ *listen +$1([0-9]+.*);/\1/p" "$2"; }

  : >"$KVS_HOST_ROOT/proc/net/if_inet6"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "the nginx step failed: $(cat "$case_dir/log")"
  for file in "$DOMAIN.conf.disabled" sslgen.conf; do
    file="$KVS_NGINX_DIR/conf.d/$file"
    [[ -n "$(listeners '' "$file")" && "$(listeners '' "$file")" == "$(listeners '\[::\]:' "$file")" ]] ||
      fail "${file##*/} listens on IPv4 only: $(grep listen "$file")"
  done
  # Unknown hosts are refused there as on IPv4, by the same two servers.
  [[ "$(listeners '' "$KVS_NGINX_DIR/nginx.conf")" == "$(listeners '\[::\]:' "$KVS_NGINX_DIR/conf.d/ipv6-default.conf")" ]] ||
    fail "unknown hosts reach the site over IPv6"

  # nginx does not start on an address the kernel does not have.
  rm "$KVS_HOST_ROOT/proc/net/if_inet6"
  aptinstall_nginx >"$case_dir/log" 2>&1 || fail "the nginx step failed: $(cat "$case_dir/log")"
  ! grep -Fr 'listen' "$KVS_NGINX_DIR/nginx.conf" "$KVS_NGINX_DIR/conf.d" | grep -F '[::]' ||
    fail "IPv6 is asked for on a server without it"
}

# "yes" or "true", which the Docker installation takes, were read as no:
# encoded files without their loader, no automatic updates, and nothing said.
headless_answers_in_any_spelling() {
  local answers expected
  KVS_ARCHIVE_DIR="$case_dir" KVS_PHP_VERSION=""
  touch "$case_dir/KVS_7.0.3_[example.com].zip"
  while IFS='|' read -r answers expected; do
    read -r IONCUBE AUTOPACKAGEUPDATE USE_WWW SSL_PROVIDER <<<"$answers"
    HEADLESS=y
    installQuestions >"$case_dir/log" 2>&1 || fail "$answers refused: $(cat "$case_dir/log")"
    [[ "$IONCUBE $AUTOPACKAGEUPDATE $USE_WWW $SSL_PROVIDER" == "$expected" ]] ||
      fail "$answers read as $IONCUBE $AUTOPACKAGEUPDATE $USE_WWW $SSL_PROVIDER"
  done <<'ANSWERS'
yes true yes LetsEncrypt|YES YES true letsencrypt
YES YES false zerossl|YES YES false zerossl
no off 0 selfsigned|NO NO false selfsigned
ANSWERS
  for answers in "maybe YES false zerossl" "YES YES www zerossl" "YES YES true lets-encrypt"; do
    read -r IONCUBE AUTOPACKAGEUPDATE USE_WWW SSL_PROVIDER <<<"$answers"
    if installQuestions >"$case_dir/log" 2>&1; then fail "$answers was accepted"; fi
  done
}

run_case "an interrupted extraction is finished by the next run" interrupted_extraction_is_finished
run_case "a hand-edited database password is kept" hand_edited_database_password_is_kept
run_case "the programs setup.php names exist on the server" setup_php_programs_exist_on_the_server
run_case "a live site stays enabled through the run" live_site_stays_enabled_through_the_run
run_case "the nginx files a run replaces are kept" replaced_nginx_files_are_kept
run_case "a valid certificate survives a failed issue" valid_certificate_survives_a_failed_issue
run_case "the names of the certificate survive the run" certificate_names_survive_the_rerun
run_case "a failed key download keeps the apt keyrings" apt_keyrings_survive_a_failed_download
run_case "the owner's memcached size is kept" memcached_size_is_kept
run_case "a failed copy keeps the ionCube loader" ioncube_loader_survives_a_failed_copy
run_case "MariaDB comes from the repository of the server's architecture" mariadb_source_matches_the_architecture
run_case "PHP workers sized by hand are kept" php_workers_sized_by_hand_are_kept
run_case "a run without database_ver keeps the MariaDB series" mariadb_series_is_kept
run_case "the owner's cron jobs survive a damaged KVS block" owner_cron_jobs_survive
run_case "the schedule of the site's cron job is kept" site_cron_schedule_is_kept
run_case "an incomplete acme.sh clone is made again" incomplete_acme_clone_is_made_again
run_case "PHP follows the KVS release that is installed" php_follows_the_installed_release
run_case "the site answers on IPv6" site_answers_on_ipv6
run_case "headless answers count in any usual spelling" headless_answers_in_any_spelling

((failures == 0)) || { echo "$failures case(s) failed" >&2; exit 1; }
echo "All native re-run cases passed"
