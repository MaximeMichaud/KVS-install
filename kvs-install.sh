#!/bin/bash
# [Automatic installation on Linux for Kernel Video Sharing]
#
# GitHub : https://github.com/MaximeMichaud/KVS-install
# URL : https://www.kernel-video-sharing.com
#
# This script is intended for a quick and easy installation :
# bash <(curl -s https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/kvs-install.sh)
#
# A branch of the repository, to try a change before it is merged, with the
# kvs-install.sh of that branch:
# KVS_INSTALL_BRANCH=<branch> bash <(curl -s https://raw.githubusercontent.com/MaximeMichaud/KVS-install/<branch>/kvs-install.sh)
#
# KVS-install Copyright (c) 2020-2025 Maxime Michaud
# Licensed under GNU General Public License v3.0
#################################################################
# shellcheck disable=SC1091
#################################################################

# Everything below is bash. Another shell (sh kvs-install.sh on Debian and
# Ubuntu runs dash) would stop on a syntax error further down instead.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "kvs-install.sh needs bash: run it as 'bash kvs-install.sh'." >&2
  exit 1
fi

# The clone of the repository and the files written below are read inside
# the containers by other users than root; a stricter umask on the host
# (027 on a hardened one) would hide them. docker/setup.sh sets it too.
umask 022

SETUP_ARGS=()
# The arguments the installer was started with, for the copy the update of
# the menu runs in its place.
INSTALLER_ARGS=()
installer_usage() {
    cat <<'EOF'
Usage: bash kvs-install.sh [--dev] [-h | --help]

  -h, --help  Show this help and exit.
  --dev       Pass development mode to Docker setup. This mode deletes the
              database volume of an existing Docker installation.
EOF
}

parse_arguments() {
    SETUP_ARGS=()
    INSTALLER_HELP_REQUESTED=false
    local argument
    for argument in "$@"; do
        case "$argument" in
            --dev) SETUP_ARGS+=("$argument") ;;
            -h|--help) INSTALLER_HELP_REQUESTED=true ;;
            *)
                printf 'Unknown argument: %s\n' "$argument" >&2
                installer_usage >&2
                return 2
                ;;
        esac
    done
}

#################################################################
# Script constants
readonly SCRIPT_VERSION="3.0.0"
readonly LOG_FILE="/root/kvs-install.log"
readonly PHPMYADMIN_INSTALL_DIR="/usr/share/phpmyadmin"
readonly PHPMYADMIN_DOWNLOAD_PAGE="https://www.phpmyadmin.net/downloads/"
#################################################################
# Runtime output is initialized from main so sourcing this file is side-effect free.
red=""
green=""
yellow=""
cyan=""
white=""
normal=""
on_red=""
alert=""
# The log the output goes to, once initialize_runtime_output has run.
RUNTIME_LOG_FILE=""

# Everything the installer prints also goes to the log, LOG_FILE unless
# another file is given (the tests). Ctrl-C reaches the tee as well, and
# bash 5.2 leaves it at its default in a coprocess, where 5.3 ignores it:
# the tee ignores it itself (-i), so what the installer prints once
# interrupted, before it stops, still reaches the screen and the log.
# That output includes passwords (the database password of a native
# install, the one-time admin password docker/setup.sh shows): the log is
# made readable by root only before the first line, also when an older run
# left it with the mode of the umask. Only a regular file is tightened:
# chmod follows a symbolic link, and a log path an operator pointed
# elsewhere (at /dev/null, at a log of their own) keeps the mode of its
# target. A file the log creates through a link is still created 600.
#
# The copy the update of the menu runs in place of this one (update) is
# the same process, and its output still goes through the tee of the first
# run, which outlives the exec. A second tee would truncate the log while
# the first one goes on writing at its own offset, and would itself write
# into the first one's pipe: KVS_INSTALL_LOG_PID, set to the process that
# runs the new copy, tells that copy to keep the tee it inherits.
initialize_runtime_output() {
  local log_file="${1:-$LOG_FILE}"

  (umask 077 && : >>"$log_file") && [[ -f $log_file && ! -L $log_file ]] && chmod 600 "$log_file"
  RUNTIME_LOG_FILE=$log_file
  if [[ "${KVS_INSTALL_LOG_PID:-}" != "$$" ]]; then
    exec 3<&1
    coproc mytee { tee -i "$log_file" >&3; }
    exec >&"${mytee[1]}" 2>&1
  fi
  unset KVS_INSTALL_LOG_PID

  red=$(tput setaf 1)
  green=$(tput setaf 2)
  yellow=$(tput setaf 3)
  cyan=$(tput setaf 6)
  white=$(tput setaf 7)
  normal=$(tput sgr0)
  on_red=$(tput setab 1)
  alert=${white}${on_red}
}

initialize_runtime_input() {
  # Use the controlling terminal for interactive input when run through a
  # pipe. A detached run (nohup, cron, CI) has no controlling terminal: the
  # /dev/tty node exists but cannot be opened, so probe it before redirecting
  # stdin instead of printing "No such device or address".
  if [[ ! -t 0 ]] && { : < /dev/tty; } 2>/dev/null; then
    exec < /dev/tty
  fi
}

# read for a question the installer asks again until the answer is valid.
# At the end of its input (answers piped in that ran out, a detached run)
# the question has no answer, and asking it again would never end.
prompt_read() {
  read -r "$@" && return 0
  echo ""
  echo "${red}ERROR: no answer left on standard input for the question above. Run the installer from a terminal, or set HEADLESS=y with the variables the README lists.${normal}" >&2
  exit 1
}
#################################################################
# Progress Tracking (gum-based with fallback)
#################################################################
PROGRESS_TOTAL_STEPS=19
PROGRESS_CURRENT_STEP=0
PROGRESS_GUM_AVAILABLE=false

# apt-get waits for no one: while unattended-upgrades, apt-daily or
# cloud-init holds the dpkg or lists lock, which a fresh Ubuntu or Debian
# host does for its first minutes, it fails at once with "Could not get
# lock". Every apt-get of this script goes through here: a run that meets
# the lock waits for it (KVS_APT_LOCK_ATTEMPTS pauses of KVS_APT_LOCK_PAUSE
# seconds, five minutes in all) and says so; any other failure comes back
# as it is. apt's own messages are shown once the command ends.
apt_get() {
  local attempt=1 status errors
  local attempts="${KVS_APT_LOCK_ATTEMPTS:-30}" pause="${KVS_APT_LOCK_PAUSE:-10}"

  while :; do
    status=0
    { errors=$(apt-get "$@" 2>&1 >&3) || status=$?; } 3>&1
    [[ -z "$errors" ]] || printf '%s\n' "$errors" >&2
    if [[ $status -eq 0 || $attempt -ge $attempts ]]; then
      return "$status"
    fi
    case $errors in
      *"Could not get lock"* | *"Unable to acquire the dpkg frontend lock"* | *"Unable to lock"*) ;;
      *) return "$status" ;;
    esac
    echo "Another package manager holds the apt lock (unattended-upgrades or cloud-init on a fresh host): waiting ${pause}s, attempt $attempt of $attempts"
    sleep "$pause"
    attempt=$((attempt + 1))
  done
}

# gum only draws the progress. Its repository enters the apt sources once
# its key is in place, and leaves with the key when gum does not install: a
# list whose key is missing (no gpg on the host, or the key could not be
# fetched) made every later "apt-get update" fail with "is not signed", the
# one the Docker install runs among them.
install_gum() {
  local keyrings_dir="${APT_KEYRINGS_DIR:-/etc/apt/keyrings}"
  local sources_dir="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
  local keyring="$keyrings_dir/charm.gpg"
  local list="$sources_dir/charm.list"

  if command -v gum &> /dev/null; then
    PROGRESS_GUM_AVAILABLE=true
    return 0
  fi
  command -v apt-get &> /dev/null || return 0
  if ! command -v gpg &> /dev/null; then
    echo "gum not installed (gpg is missing): plain progress output"
    return 0
  fi
  echo "Installing gum for progress display..."
  mkdir -p "$keyrings_dir"
  if ! curl -fsSL https://repo.charm.sh/apt/gpg.key | gpg --yes --dearmor -o "$keyring" 2>/dev/null ||
    [[ ! -s "$keyring" ]]; then
    rm -f "$keyring"
    echo "gum not installed (its repository key could not be fetched): plain progress output"
    return 0
  fi
  echo "deb [signed-by=$keyring] https://repo.charm.sh/apt/ * *" > "$list"
  if apt_get update -qq && apt_install -qq gum; then
    PROGRESS_GUM_AVAILABLE=true
    return 0
  fi
  rm -f "$list" "$keyring"
  echo "gum not installed: plain progress output"
  return 0
}

progress_step() {
  local title="$1"
  local pct filled empty bar i
  PROGRESS_CURRENT_STEP=$((PROGRESS_CURRENT_STEP + 1))
  pct=$((PROGRESS_CURRENT_STEP * 100 / PROGRESS_TOTAL_STEPS))
  filled=$((pct / 5))
  empty=$((20 - filled))
  bar=""
  for ((i=0; i<filled; i++)); do
    bar+="█"
  done
  for ((i=0; i<empty; i++)); do
    bar+="░"
  done

  echo ""
  if [[ "$PROGRESS_GUM_AVAILABLE" == "true" ]]; then
    gum style --foreground 212 --border-foreground 99 --border rounded --width 50 --padding "0 1" \
      "[$bar] $pct% ($PROGRESS_CURRENT_STEP/$PROGRESS_TOTAL_STEPS)" "→ $title"
  else
    echo "${cyan}[$bar] $pct% ($PROGRESS_CURRENT_STEP/$PROGRESS_TOTAL_STEPS)${normal}"
    echo "${cyan}→ $title${normal}"
  fi
}

progress_done() {
  local title="$1"
  if [[ "$PROGRESS_GUM_AVAILABLE" == "true" ]]; then
    gum log --level info "✓ $title"
  else
    echo "${green}✓ $title${normal}"
  fi
}

progress_header() {
  local title="$1"
  local subtitle="${2:-}"
  echo ""
  if [[ "$PROGRESS_GUM_AVAILABLE" == "true" ]]; then
    if [[ -n "$subtitle" ]]; then
      gum style --foreground 212 --border-foreground 99 --border double --align center --width 60 --margin "1 2" --padding "1 2" "$title" "$subtitle"
    else
      gum style --foreground 212 --border-foreground 99 --border double --align center --width 60 --margin "1 2" --padding "1 2" "$title"
    fi
  else
    echo "========================================"
    echo "  $title"
    [[ -n "$subtitle" ]] && echo "  $subtitle"
    echo "========================================"
  fi
}

progress_success() {
  local msg="${1:-Installation Complete!}"
  echo ""
  if [[ "$PROGRESS_GUM_AVAILABLE" == "true" ]]; then
    gum style --foreground 82 --border-foreground 82 --border double --align center --width 50 --padding "1 2" \
      "✓ $msg" "All $PROGRESS_TOTAL_STEPS steps finished"
  else
    echo "${green}========================================"
    echo "  ✓ $msg"
    echo "  All $PROGRESS_TOTAL_STEPS steps finished"
    echo "========================================${normal}"
  fi
}
#################################################################
# The MariaDB series an earlier standalone run took its packages from.
configured_mariadb_series() {
  sed -n 's|^deb .*//dlm\.mariadb\.com/repo/mariadb-server/\([0-9][0-9]*\.[0-9][0-9]*\)/repo/.*|\1|p' \
    "${APT_SOURCES_DIR:-/etc/apt/sources.list.d}/mariadb.list" 2>/dev/null | head -n 1
}

initialize_runtime_defaults() {
  local series
  export DEBIAN_FRONTEND=noninteractive
  webserver=nginx

  # Define installation parameters for headless installs when unspecified.
  if [[ $HEADLESS == "y" ]]; then
    INSTALL_TYPE=${INSTALL_TYPE:-1}  # 1=Docker (default), 2=Standalone
    MENU_OPTION=${MENU_OPTION:-1}    # 1=Restart install, 2=Add site, 3=Update PMA, 4=Update script, 5=Quit
    # A server keeps its series: apt moves the databases to a newer one at
    # once, and there is no way back.
    series=$(configured_mariadb_series)
    database_ver=${database_ver:-${DATABASE_VER:-${series:-12.3}}}
    IONCUBE=${IONCUBE:-YES}
    AUTOPACKAGEUPDATE=${AUTOPACKAGEUPDATE:-YES}
    SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}  # letsencrypt, zerossl, or selfsigned
    USE_WWW=${USE_WWW:-false}  # true or false
  fi
}
#################################################################
function isRoot() {
  if [[ "$EUID" -ne 0 ]]; then
    return 1
  fi
}

function initialCheck() {
  echo "${cyan}KVS-install v${SCRIPT_VERSION}${normal}"
  if ! isRoot; then
    echo "Sorry, you need to run this as root"
    exit 1
  fi
  checkOS
}

# Debian offers both installations; every other distribution, Ubuntu among
# them, gets the Docker one. The distribution id of os-release decides, not
# /etc/debian_version: Ubuntu ships that file too, so an Ubuntu host went
# through the Debian release check with its own VERSION_ID and stopped on
# "Debian 24.04 is not supported".
function checkOS() {
  local os_release="${OS_RELEASE_FILE:-/etc/os-release}"

  IS_DEBIAN=false
  OS="unknown"
  if [[ -e $os_release ]]; then
    # shellcheck source=/dev/null
    source "$os_release"
    OS="${ID:-unknown}"
  fi
  if [[ $OS == debian ]]; then
    IS_DEBIAN=true
    # Only the Debian releases still maintained are supported; an older one
    # (11 ended on 2026-08-31) stops here instead of failing later in apt.
    if [[ ! ${VERSION_ID:-} =~ ^(12|13)$ ]]; then
      echo ""
      echo "⚠️ ${alert}Debian ${VERSION_ID:-unknown} is not supported by KVS-install.${normal}"
      echo "Use Debian 12 (bookworm) or Debian 13 (trixie)."
      echo ""
      exit 1
    fi
  else
    echo "${cyan}Detected: $OS${normal}"
    echo "Standalone installation requires Debian. Docker installation is available."
  fi
}

report_install_step_failure() {
  echo "${red}Installation step failed: $1 (exit status $2)${normal}" >&2
}

run_install_step() {
  local title="$1"
  local completed_title="$2"
  local status
  shift 2

  progress_step "$title"
  "$@"
  status=$?
  if ((status != 0)); then
    report_install_step_failure "$title" "$status"
    return "$status"
  fi

  progress_done "$completed_title" || true
  return 0
}

function script() {
  # Install gum for progress display (optional, has fallback)
  install_gum || true

  # Configuration questions (not counted in progress)
  installQuestions || return $?

  # Show installation header
  progress_header "KVS-install v${SCRIPT_VERSION}" "Standalone Installation"

  run_install_step "Updating package lists" "Package lists updated" aptupdate || return $?
  run_install_step "Installing base packages" "Base packages installed" aptinstall || return $?
  run_install_step "Configuring domain" "Domain configured" whatisdomain || return $?
  select_php_for_installed_site || return $?
  # Refuse an unusable renewal hook while the existing nginx vhost is live.
  local acme=/root/.acme.sh/acme.sh status
  if [[ ${SSL_PROVIDER:-} != selfsigned ]] && command -v "$acme" >/dev/null; then
    acme_reload_command "$acme" "$(acme_domain_conf "$acme")" >/dev/null || {
      status=$?
      echo "The nginx configuration and saved certificate settings are unchanged." >&2
      report_install_step_failure "Checking the saved certificate reload hook" "$status"
      return "$status"
    }
  fi
  run_install_step "Checking DNS configuration" "DNS configuration verified" check_dns_configuration || return $?
  run_install_step "Installing yt-dlp" "yt-dlp installed" install_yt-dlp || return $?
  run_install_step "Installing PHP" "PHP installed" aptinstall_php || return $?
  run_install_step "Installing Memcached" "Memcached installed" aptinstall_memcached || return $?
  run_install_step "Installing NGINX" "NGINX installed" aptinstall_nginx || return $?
  run_install_step "Installing MariaDB" "MariaDB installed" aptinstall_mariadb || return $?
  run_install_step "Installing phpMyAdmin" "phpMyAdmin installed" aptinstall_phpmyadmin || return $?
  run_install_step "Installing KVS" "KVS installed" install_KVS || return $?
  run_install_step "Configuring KVS system settings" "KVS system settings configured" configure_kvs_system_settings || return $?
  # Before the cron: KVS works with the storage servers from its first run.
  # Their TLS check stays off until the certificate step says what the site
  # really serves.
  run_install_step "Configuring KVS servers" "KVS servers configured" configure_kvs_servers || return $?
  run_install_step "Installing IonCube" "IonCube configured" install_ioncube || return $?
  run_install_step "Setting up cron jobs" "Cron jobs configured" insert_cronjob || return $?
  run_install_step "Installing acme.sh" "SSL certificates configured" install_acme.sh || return $?
  run_install_step "Configuring the storage TLS check" "Storage TLS check configured" configure_kvs_servers_tls || return $?
  run_install_step "Configuring PHP-FPM" "PHP-FPM optimized" configure_dynamic_php_fpm || return $?
  run_install_step "Configuring auto-updates" "Auto-updates configured" autoUpdate || return $?

  progress_success "KVS Installation Complete!"
  setupdone
}

find_kvs_archive() {
  local archive_dir="${1:-/root}"
  local candidate
  local -a archives=()

  for candidate in "$archive_dir"/KVS_*.zip; do
    [[ -f "$candidate" ]] && archives+=("$candidate")
  done

  if ((${#archives[@]} == 0)); then
    echo "Error: No KVS archive found in $archive_dir" >&2
    return 1
  fi
  if ((${#archives[@]} > 1)); then
    echo "Error: Multiple KVS archives found in $archive_dir; keep exactly one archive" >&2
    return 1
  fi

  printf '%s\n' "${archives[0]}"
}

# A KVS archive is a large zip. scp and sftp create it at its final name and
# then grow it, so a copy started too early captures a truncated file. unzip -t
# reads the central directory and every entry's CRC, so it fails on a
# half-written or corrupt archive and passes only on a complete one. Quiet: the
# caller decides what to report.
archive_is_valid() {
  local file=$1
  [[ -f "$file" ]] && unzip -tq "$file" > /dev/null 2>&1
}

# Print the path of the one complete KVS archive in a directory, waiting for an
# upload in progress to finish first: unzip must accept the file and its size
# must hold still across the check, so one still being written is never used.
# A file whose size has not changed for KVS_ARCHIVE_SETTLE_SECONDS (60 by
# default) and that unzip still refuses is not an upload in progress but a
# broken file, and ends the wait. This upload step expects one file to copy.
# Messages go to standard error, keeping the path alone on standard output for
# capture; the caller's CTRL + C ends the wait.
wait_for_complete_kvs_archive() {
  local dir="${1:-/root}" settle="${KVS_ARCHIVE_SETTLE_SECONDS:-60}"
  local candidate file size recheck last_size="" stable_since=$SECONDS announced=0
  local -a archives

  if ! command -v unzip > /dev/null 2>&1; then
    echo "Error: unzip is required to check the KVS archive in $dir" >&2
    return 1
  fi
  while :; do
    archives=()
    for candidate in "$dir"/KVS_*.zip; do
      [[ -f "$candidate" ]] && archives+=("$candidate")
    done
    if ((${#archives[@]} > 1)); then
      echo "Error: Multiple KVS archives found in $dir; keep exactly one archive:" >&2
      printf '  %s\n' "${archives[@]}" >&2
      return 1
    fi
    if ((${#archives[@]} == 1)); then
      file=${archives[0]}
      size=$(stat -c %s "$file" 2> /dev/null || echo 0)
      if [[ "$size" != "$last_size" ]]; then
        last_size=$size
        stable_since=$SECONDS
      fi
      if [[ "$size" -gt 0 ]] && archive_is_valid "$file"; then
        sleep 1
        recheck=$(stat -c %s "$file" 2> /dev/null || echo 0)
        if [[ "$size" == "$recheck" ]] && archive_is_valid "$file"; then
          printf '%s\n' "$file"
          return 0
        fi
      elif ((SECONDS - stable_since >= settle)); then
        echo "Error: $file is not a complete zip archive: unzip cannot read it and its size has not changed for ${settle}s. Upload it again." >&2
        return 1
      fi
    fi
    if ((announced == 0)); then
      echo "Waiting for a complete KVS .ZIP upload in $dir..." >&2
      echo "Press CTRL + C to exit" >&2
      announced=1
    fi
    sleep "${KVS_ARCHIVE_POLL_SECONDS:-2}"
  done
}

# Copy the one complete KVS archive from a source directory into a destination,
# waiting for its upload to finish. The copy is written under a name the
# KVS_*.zip globs do not match and takes the archive's name only once it is
# checked, so a copy cut short (a full disk) is never staged where later runs
# would prefer and keep failing on it.
copy_complete_archive() {
  local src=$1 dest=$2 file base partial
  file=$(wait_for_complete_kvs_archive "$src") || return 1
  base=${file##*/}
  partial="$dest/.partial.$base"
  rm -f "$partial"
  if ! cp "$file" "$partial" || ! archive_is_valid "$partial" || ! mv -f "$partial" "$dest/$base"; then
    rm -f "$partial"
    return 1
  fi
  printf '%s\n' "$dest/$base"
}

# unzip checks an uploaded archive before the installer uses it. A minimal
# Debian ships without it, and the attended upload wait comes before the base
# packages are installed, so it is installed first when it is missing.
ensure_unzip() {
  command -v unzip > /dev/null 2>&1 && return 0
  if ! command -v apt-get > /dev/null 2>&1; then
    echo "${red}unzip is required to check the KVS archive; install it and run the installer again${normal}" >&2
    return 1
  fi
  echo "Installing unzip to check the KVS archive..."
  apt_get update -qq && apt_install -qq unzip
}

# PHP releases the standalone installer can set up from the Sury repository.
SUPPORTED_PHP_VERSIONS="7.4 8.1 8.2 8.3 8.4"

php_version_is_supported() {
  local version

  for version in $SUPPORTED_PHP_VERSIONS; do
    [[ "$1" == "$version" ]] && return 0
  done
  return 1
}

# Extension directory of a PHP release, where the IonCube loader is placed.
php_extension_dir() {
  case "$1" in
  7.4) echo "/usr/lib/php/20190902" ;;
  8.1) echo "/usr/lib/php/20210902" ;;
  8.2) echo "/usr/lib/php/20220829" ;;
  8.3) echo "/usr/lib/php/20230831" ;;
  8.4) echo "/usr/lib/php/20240924" ;;
  *) return 1 ;;
  esac
}

# Apply the recommended PHP runtime for this KVS release. IonCube encoding
# can support several PHP versions, so an explicit override remains possible
# with a compatibility warning. Unencoded archives also offer a prompt.
select_php_version_for_archive() {
  local documented="$1"
  local kvs_version="$2"
  local requested="${KVS_PHP_VERSION:-}"
  local choice

  if [[ -n "$requested" ]] && ! php_version_is_supported "$requested"; then
    echo "Error: Unsupported PHP version: $requested (supported: $SUPPORTED_PHP_VERSIONS)" >&2
    return 1
  fi

  if [[ "${IONCUBE:-YES}" == "YES" ]]; then
    if [[ -n "$requested" && "$requested" != "$documented" ]]; then
      echo "Warning: the archive is IonCube encoded. PHP $documented is recommended; PHP $requested must be compatible with its encoding and ionCube Loader." >&2
      echo "Proceeding because KVS_PHP_VERSION was set explicitly." >&2
      PHP="$requested"
    else
      PHP="$documented"
    fi
  else
    choice="$requested"
    if [[ -z "$choice" && "${HEADLESS:-}" != "y" ]]; then
      echo "The default for KVS $kvs_version is PHP $documented."
      echo "The archive is not IonCube encoded, so you can choose another supported PHP release."
      until php_version_is_supported "$choice"; do
        read -rp "PHP version to install [$SUPPORTED_PHP_VERSIONS] (default: $documented): " choice
        choice=${choice:-$documented}
      done
    fi
    choice=${choice:-$documented}
    if ! php_version_is_supported "$choice"; then
      echo "Error: Unsupported PHP version: $choice (supported: $SUPPORTED_PHP_VERSIONS)" >&2
      return 1
    fi
    PHP="$choice"
  fi
  php_path=$(php_extension_dir "$PHP") || return 1
}

# documented_php_version <major> <minor> <patch>: the PHP series of a KVS release.
documented_php_version() {
  local version_major="$1" version_minor="$2" version_patch="$3" documented

  documented="7.4"
  # KVS 7.0.3 archives can target the PHP 8.2 Encoder, incompatible with
  # PHP 8.1. PHP 8.3 runs those files and is recommended by Kernel Team.
  if ((version_major > 7 ||
       (version_major == 7 && (version_minor > 0 || version_patch >= 3)))); then
    documented="8.3"
  elif ((version_major > 6 ||
       (version_major == 6 && version_minor > 2) ||
       (version_major == 6 && version_minor == 2 && version_patch >= 1))); then
    documented="8.1"
  fi
  echo "$documented"
}

# A site in place keeps its files, so its own release decides, not the
# archive's: KVS updates itself from its admin panel while the archive stays
# the old one, and the PHP of that one refuses the encoded files of the
# update. A series given or answered for this run stays.
select_php_for_installed_site() {
  local include="${KVS_WWW_ROOT:-/var/www}/${DOMAIN:-}/admin/include" installed documented
  local pattern="s/^[[:space:]]*[\$]config\\[['\"]project_version['\"]\\][[:space:]]*=[[:space:]]*['\"]\([0-9.]*\)['\"].*/\1/p"

  [[ -n "${PHP:-}" && -z "${KVS_PHP_VERSION:-}" && -f "$include/setup_db.php" ]] || return 0
  [[ "${IONCUBE:-YES}" == YES || "${HEADLESS:-}" == y ]] || return 0
  installed=$(sed -n "$pattern" "$include/version.php" 2>/dev/null | head -n 1)
  [[ "$installed" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 0
  documented=$(documented_php_version "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))")
  [[ "$documented" != "$PHP" ]] || return 0
  echo "KVS $installed is installed for $DOMAIN: PHP $documented instead of the archive's PHP $PHP"
  PHP="$documented"
  php_path=$(php_extension_dir "$PHP")
}

configure_php_for_kvs_archive() {
  local archive="$1"
  local archive_name="${archive##*/}"
  local version_major
  local version_minor
  local version_patch
  local documented

  if [[ ! -f "$archive" ]]; then
    echo "Error: KVS archive does not exist: $archive" >&2
    return 1
  fi
  if [[ ! "$archive_name" =~ KVS_([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    echo "Error: Cannot determine the KVS version from archive: $archive_name" >&2
    return 1
  fi

  version_major=$((10#${BASH_REMATCH[1]}))
  version_minor=$((10#${BASH_REMATCH[2]}))
  version_patch=$((10#${BASH_REMATCH[3]}))
  documented=$(documented_php_version "$version_major" "$version_minor" "$version_patch")
  select_php_version_for_archive "$documented" \
    "${version_major}.${version_minor}.${version_patch}" || return $?
}

# The headless answers in the spelling the steps compare with. "yes" for
# "YES" left ionCube or the automatic updates out without a word, and an
# unknown certificate provider meant acme.sh's own default.
normalize_headless_answers() {
  local name value yes no

  for name in IONCUBE AUTOPACKAGEUPDATE USE_WWW; do
    yes=YES no=NO
    [[ "$name" != USE_WWW ]] || yes=true no=false
    value=${!name:-}
    case "${value,,}" in
      "") ;;
      yes|true|1|on) printf -v "$name" '%s' "$yes" ;;
      no|false|0|off) printf -v "$name" '%s' "$no" ;;
      *)
        echo "Error: $name=$value is not an answer: use $yes or $no" >&2
        return 1
        ;;
    esac
  done
  SSL_PROVIDER=${SSL_PROVIDER:-letsencrypt}
  SSL_PROVIDER=${SSL_PROVIDER,,}
  if [[ ! "$SSL_PROVIDER" =~ ^(letsencrypt|zerossl|selfsigned)$ ]]; then
    echo "Error: unknown SSL_PROVIDER=$SSL_PROVIDER: use letsencrypt, zerossl or selfsigned" >&2
    return 1
  fi
}

function installQuestions() {
  local series_choice

  if [[ $HEADLESS != "y" ]]; then
    yes '' | sed 20q
    echo "${cyan}Welcome to KVS-install !"
    echo "https://github.com/MaximeMichaud/KVS-install"
    echo "I need to ask some questions before starting the configuration."
    echo "You can leave the default options and just press Enter if that's right for you."
    echo ""
    echo "Note: This script should be run on a fresh installation of a tested distribution."
    echo "Otherwise, it may not function correctly."
    echo ""
    echo "Do you want to enable automatic updates (All Packages) (Recommended) ?"
    echo "   1) Yes"
    echo "   2) No"
    until [[ "$AUTOPACKAGEUPDATE" =~ ^[1-2]$ ]]; do
      prompt_read -p "[1-2]: " -e -i 1 AUTOPACKAGEUPDATE
    done
    case $AUTOPACKAGEUPDATE in
    1)
      AUTOPACKAGEUPDATE="YES"
      ;;
    2)
      AUTOPACKAGEUPDATE="NO"
      ;;
    esac
    echo "Do you want to install and enable IonCube? (Recommended)"
    echo "No, only if you have a license with the source code."
    echo "If unsure, choose Yes."
    echo "If some files are encoded with IonCube along with open-source code, it may result in unknown behavior (Really bad)."
    echo "   1) Yes"
    echo "   2) No"
    until [[ "$IONCUBE" =~ ^[1-2]$ ]]; do
      prompt_read -p "[1-2]: " -e -i 1 IONCUBE
    done
    case $IONCUBE in
    1)
      IONCUBE="YES"
      ;;
    2)
      IONCUBE="NO"
      ;;
    esac
    #    echo "Which branch of NGINX ?"
    #    echo "   1) Mainline"
    #    echo "   2) Stable"
    #    until [[ "$NGINX_BRANCH" =~ ^[1-2]$ ]]; do
    #      read -rp "Version [1-2]: " -e -i 1 NGINX_BRANCH
    #    done
    #    case $NGINX_BRANCH in
    #    1)
    #      nginx_branch="mainline"
    #      ;;
    #    2)
    #      nginx_branch="stable"
    #      ;;
    #    esac
    echo "Which version of MariaDB ? https://endoflife.date/mariadb"
    echo "${green}   1) MariaDB 12.3 (Stable) (LTS) (Default)${normal}"
    echo "${green}   2) MariaDB 11.8 (Stable) (LTS)${normal}"
    echo "${green}   3) MariaDB 11.4 (Stable) (LTS)${normal}"
    echo "Please note: We only recommend LTS versions, despite other versions being available."
    echo "Regardless of the version, KVS has a specific way of storing MYSQL data."
    echo "As long as the MYISAM engine is not removed from MariaDB, you should always choose the latest LTS version recommended by the script."
    echo "Even if this was the case, tables can be migrated from MYISAM to InnoDB."
    echo "Some have done so, but the end result was never studied thoroughly."
    echo "The risk taken is probably not worth the performance difference if the case."
    case "$(configured_mariadb_series)" in
    11.8) series_choice=2 ;;
    11.4) series_choice=3 ;;
    *) series_choice=1 ;;
    esac
    until [[ "$DATABASE_VER" =~ ^[1-3]$ ]]; do
      prompt_read -p "Version [1-3]: " -e -i "$series_choice" DATABASE_VER
    done
    case $DATABASE_VER in
    1)
      database_ver="12.3"
      ;;
    2)
      database_ver="11.8"
      ;;
    3)
      database_ver="11.4"
      ;;
    esac

    echo ""
    echo "SSL Certificate Provider"
    echo "   1) Let's Encrypt (recommended)"
    echo "   2) ZeroSSL"
    echo "   3) Self-signed (dev/testing or behind reverse proxy)"
    until [[ "$SSL_CHOICE" =~ ^[1-3]$ ]]; do
      prompt_read -p "Select [1-3]: " -e -i 1 SSL_CHOICE
    done
    case $SSL_CHOICE in
    1)
      SSL_PROVIDER="letsencrypt"
      ;;
    2)
      SSL_PROVIDER="zerossl"
      ;;
    3)
      SSL_PROVIDER="selfsigned"
      ;;
    esac

    if [[ "$SSL_PROVIDER" != "selfsigned" ]]; then
      echo ""
      echo "Email for SSL ($SSL_PROVIDER)"
      echo "Required for certificate notifications."
      while true; do
        prompt_read -p "Email: " EMAIL
        if email_is_valid "$EMAIL"; then
          break
        else
          echo "Please enter a valid email address."
        fi
      done
    fi

    echo ""
    echo "Use www prefix?"
    echo "   1) No - https://domain.com (recommended)"
    echo "   2) Yes - https://www.domain.com"
    until [[ "$WWW_CHOICE" =~ ^[1-2]$ ]]; do
      prompt_read -p "Select [1-2]: " -e -i 1 WWW_CHOICE
    done
    case $WWW_CHOICE in
    1)
      USE_WWW="false"
      ;;
    2)
      USE_WWW="true"
      ;;
    esac
    echo "Upload KVS Archive File in ${KVS_ARCHIVE_DIR:-/root}"
    echo "Ex : KVS_X.X.X_[domain.tld].zip"
    ensure_unzip || return $?
    file=$(wait_for_complete_kvs_archive "${KVS_ARCHIVE_DIR:-/root}") || return $?
    ls -l "$file"
    configure_php_for_kvs_archive "$file" || return $?

    echo "We are ready to start the installation !"
    APPROVE_INSTALL=${APPROVE_INSTALL:-n}
    if [[ $APPROVE_INSTALL =~ n ]]; then
      read -n1 -r -p "Press any key to continue..."
    fi
  else
    normalize_headless_answers || return $?
    file=$(find_kvs_archive "${KVS_ARCHIVE_DIR:-/root}") || return $?
    configure_php_for_kvs_archive "$file" || return $?
  fi
}

function aptupdate() {
apt_get update
}

# Install packages without stopping at a dpkg conffile prompt: headless runs
# have no terminal, and a package whose shipped file was modified on the box
# (nginx mime.types on a pre-provisioned server) otherwise dies with "end of
# file on stdin at conffile prompt". Local changes win, defaults elsewhere.
apt_install() {
  apt_get install -y \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "$@"
}

# nginx is the exception: the installer replaces its whole configuration
# right after the package lands, so the packaged files must win over what a
# previous provisioning left in /etc/nginx. A CDN-trimmed mime.types kept by
# the policy above made nginx serve stylesheets and scripts as octet-stream.
apt_install_pristine() {
  apt_get install -y \
    -o Dpkg::Options::=--force-confnew \
    -o Dpkg::Options::=--force-confmiss \
    "$@"
}

# The types map must cover the stylesheets and scripts KVS serves. apt does
# not reconfigure a package that is already installed, so a trimmed file
# survives a re-run; the copy dpkg kept aside is restored when it exists,
# otherwise the step stops instead of leaving a site browsers refuse.
ensure_nginx_mime_types() {
  local mime="${NGINX_MIME_TYPES:-/etc/nginx/mime.types}"

  if grep -qs 'text/css' "$mime" && grep -qs 'javascript' "$mime"; then
    return 0
  fi
  if grep -qs 'text/css' "$mime.dpkg-dist" && grep -qs 'javascript' "$mime.dpkg-dist"; then
    echo "Restoring the packaged $mime: the existing file does not map CSS or JavaScript"
    cp -f "$mime.dpkg-dist" "$mime" || return $?
    return 0
  fi
  echo "ERROR: $mime does not map CSS or JavaScript and no packaged copy is available; reinstall nginx before running the installer again" >&2
  return 1
}

function aptinstall() {
    packages=(
      ca-certificates
      apt-transport-https
      dirmngr
      zip
      unzip
      lsb-release
      gnupg
      openssl
      curl
      imagemagick
      ffmpeg
      sudo
      git
	  cron
	  dnsutils
	  procps
	  sed
	  mawk
	  grep
	  coreutils
	  findutils
	  tar
	  gzip
	  ncurses-bin
    )
    apt_install "${packages[@]}"
}

yt_dlp_bin_dir() {
    local path="${YT_DLP_BIN_DIR:-/usr/local/bin}" physical
    if [[ "$path" != *$'\n'* && -d "$path" ]] &&
        IFS= read -r -d '' physical < <(realpath -ze -- "$path") && [[ "$physical" != *$'\n'* ]]; then
        printf '%s\n' "$physical"
    else
        echo "yt-dlp requires an existing bin directory with no newline in its path" >&2
        return 1
    fi
}

yt_dlp_reports_version() {
    local version
    local -a runner=()
    if ((EUID == 0)); then
        runner=(setpriv --reuid=www-data --regid=www-data --clear-groups --no-new-privs --)
    fi
    version=$(cd / && "${runner[@]}" "$1" --version) && [[ "$version" =~ ^[0-9]+([.][0-9]+)+$ ]]
}

# Also written into the nightly updater so a standalone run from a pipe
# does not need a checkout or a persistent copy of this installer.
update_yt_dlp() (
    local bin_dir="$1" release temp manifest expected actual
    release=https://github.com/yt-dlp/yt-dlp/releases/latest/download
    temp=$(mktemp "$bin_dir/.yt-dlp.XXXXXX") || return 1
    trap 'rm -f -- "$temp"' EXIT
    curl -fsSL "$release/yt-dlp" -o "$temp" || return 1
    manifest=$(curl -fsSL "$release/SHA2-256SUMS") || return 1
    expected=$(awk '$2 == "yt-dlp" { print $1; exit }' <<< "$manifest")
    actual=$(sha256sum < "$temp") || return 1
    if [[ "$expected" != "${actual%% *}" ]]; then
        echo "yt-dlp failed its release checksum" >&2
        return 1
    fi
    chmod 755 "$temp" || return 1
    yt_dlp_reports_version "$temp" || return 1
    mv -fT -- "$temp" "$bin_dir/yt-dlp"
)

function install_yt-dlp() (
    local bin_dir helper current migrated
    bin_dir=$(yt_dlp_bin_dir) || return 1
    helper=$(mktemp "$bin_dir/.yt-dlp.XXXXXX") || return 1
    trap 'rm -f -- "$helper"' EXIT
    # shellcheck disable=SC2016 # The nightly script expands its own path.
    {
        printf '%s\n' '#!/bin/bash' &&
        declare -f yt_dlp_reports_version update_yt_dlp &&
        printf '%s\n' 'update_yt_dlp "$(dirname -- "$0")"'
    } > "$helper" && chmod 755 "$helper" && mv -fT -- "$helper" "$bin_dir/kvs-update-yt-dlp" || return 1

    # Replace an older direct-download job before attempting today's update.
    # The site's PHP jobs are installed later, after KVS is configured.
    current=$(read_crontab root) || return 1
    if [[ "$current" == *'yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp'* ]]; then
        migrated=$(with_yt_dlp_cronjob "$current") || return 1
        printf '%s\n' "$migrated" | crontab - || return 1
    fi
    if ! update_yt_dlp "$bin_dir"; then
        if [[ ! -f "$bin_dir/yt-dlp" ]] || ! yt_dlp_reports_version "$bin_dir/yt-dlp"; then
            echo "yt-dlp update failed and no usable installed version is available" >&2
            return 1
        fi
        echo "Update failed; keeping the installed yt-dlp" >&2
    fi
    if [[ ! -e "$bin_dir/youtube-dl" ]]; then
        # A link whose target is gone does not exist for -e, but is in the way.
        ln -sfn "$bin_dir/yt-dlp" "$bin_dir/youtube-dl" || return 1
    fi
)

validate_kvs_domain() {
  local LC_ALL=C
  local domain="${1,,}"
  local label
  local -a labels

  if [[ -z "$domain" || ${#domain} -gt 64 ]] ||
     [[ ! "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.([a-z]{2,}|xn--[a-z0-9-]*[a-z0-9])$ ]]; then
    return 1
  fi

  IFS='.' read -r -a labels <<< "$domain"
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 ]] || return 1
  done
  return 0
}

# An address for the certificate notices. Its domain ends with a letter TLD or
# a punycode one (xn--p1ai), in either case: domain names are case-insensitive.
email_is_valid() {
  [[ "$1" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.([a-zA-Z]{2,}|[xX][nN]--[a-zA-Z0-9-]*[a-zA-Z0-9])$ ]]
}

# The domain carried by a KVS archive file name, KVS_X.X.X_[domain.tld].zip,
# lowercased, or empty when the name has no [...] part. A renamed archive
# (KVS_7.0.3.zip) has none, and must not be read as the whole file name.
archive_domain_from_name() {
  local LC_ALL=C
  local name="$1" domain
  [[ "$name" == *'['*']'* ]] || return 0
  domain=${name#*[}
  domain=${domain%]*}
  printf '%s\n' "${domain,,}"
}

# The domain a Docker .env saves for the site, read the way docker/setup.sh
# reads it (it sources the file, so an exported or quoted DOMAIN counts and
# the last one wins), lowercased. Empty when the file saves none yet: no
# DOMAIN, an empty one, or the example.com placeholder of .env.example.
saved_site_domain() {
  local env_file="$1" domain
  domain=$(
    unset DOMAIN
    # shellcheck source=/dev/null
    source "$env_file" >/dev/null 2>&1
    printf '%s' "${DOMAIN:-}"
  )
  domain=${domain,,}
  [[ $domain == example.com ]] || printf '%s\n' "$domain"
}

# URL, the host the site answers on, and REDIRECT_SERVER_NAME, the server_name
# of the vhost that sends every other host of the domain to it: the apex, or
# www.<domain> with USE_WWW=true.
set_site_hostnames() {
  if [[ "$USE_WWW" == "true" ]]; then
    URL="www.$DOMAIN"
    REDIRECT_SERVER_NAME=".$DOMAIN"
  else
    URL="$DOMAIN"
    REDIRECT_SERVER_NAME="*.$DOMAIN"
  fi
}

# Fills in the placeholders of a conf/nginx/conf.d template for the site.
render_nginx_site_config() {
  local file="$1"

  sed -i -e "s/domain.tld/$DOMAIN/g" \
    -e "s/project_url/$URL/g" \
    -e "s/redirect_server_name/$REDIRECT_SERVER_NAME/g" \
    -e "s|fastcgi_pass unix:/var/run/php/phpX.X-fpm.sock;|fastcgi_pass unix:/var/run/php/php$PHP-fpm.sock;|" \
    "$file"
}

function whatisdomain() {
  local LC_ALL=C
  local archive setup name_pattern='_\[([^][]+)\]\.zip$'
  archive=$(find_kvs_archive "${KVS_ARCHIVE_DIR:-/root}") || return $?

  # Read the licence domain straight from the archive's setup.php. unzip -p
  # streams that one member to standard output, so nothing is written to disk:
  # the old code unzipped the whole archive into a fixed /root/tmp and then
  # removed it, which destroyed anything a user already kept there and depended
  # on the current directory holding the archive.
  setup=$(unzip -p "$archive" admin/include/setup.php 2> /dev/null)
  if [[ -n "$setup" ]]; then
    # shellcheck disable=SC2016
    DOMAIN=$(printf '%s\n' "$setup" | grep -P -i '\$config\['"'"'project_licence_domain'"'"']=' | head -1)
    # Extract value between quotes
    DOMAIN=${DOMAIN#*=\"}
    DOMAIN=${DOMAIN%\"*}
  fi

  # Fallback: extract domain from the archive name, KVS_X.X.X_[domain.com].zip
  if [[ -z "$DOMAIN" ]]; then
    if [[ ${archive##*/} =~ $name_pattern ]]; then
      DOMAIN=${BASH_REMATCH[1]}
    else
      echo "No licence domain in setup.php. Rename the archive to KVS_<version>_[<domain>].zip and retry." >&2
      exit 1
    fi
  fi

  DOMAIN=${DOMAIN,,}
  # Validate both DNS syntax and the MariaDB identifier length.
  if ! validate_kvs_domain "$DOMAIN"; then
    echo "Error: Invalid or empty domain extracted: '$DOMAIN'"
    exit 1
  fi
  set_site_hostnames
  echo "Domain extracted: $DOMAIN"
  echo "Project URL: $URL"
}

function check_dns_configuration() {
  if [[ -z "$DOMAIN" ]]; then
    echo "Error: DOMAIN variable is empty. Cannot check DNS configuration."
    return 1
  fi
  echo "Checking DNS configuration for $DOMAIN..."

  # Get server's public IP
  SERVER_IP=$(curl -s https://api.ipify.org)
  SERVER_IPV6=$(curl -s https://api64.ipify.org)

  # Check if we got the server IP successfully
  if [[ -z "$SERVER_IP" ]]; then
    echo "${red}Warning: Could not determine server IP address${normal}"
    echo "Continuing anyway..."
    return
  fi

  # Function to check DNS IPv4 for a specific domain
  check_single_domain() {
    local domain=$1
    local domain_ip
    domain_ip=$(
      dig +short "$domain" A \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
      | head -n1
    )

    if [[ -z "$domain_ip" ]]; then
      echo "  $domain (A): No record found"
      return 1
    elif [[ "$domain_ip" = "$SERVER_IP" ]]; then
      echo "  $domain (A): ${green}OK${normal} -> $domain_ip"
      return 0
    else
      echo "  $domain (A): ${red}MISMATCH${normal} -> $domain_ip (expected: $SERVER_IP)"
      return 1
    fi
  }

  # Function to check DNS IPv6 for a specific domain
  check_single_domain_ipv6() {
    local domain=$1
    local domain_ipv6
    domain_ipv6=$(
      dig +short "$domain" AAAA \
      | grep -E '^[0-9a-fA-F:]+$' \
      | head -n1
    )

    if [[ -z "$domain_ipv6" ]]; then
      echo "  $domain (AAAA): No record found (optional)"
      return 0  # IPv6 is optional, don't fail
    elif [[ "$domain_ipv6" = "$SERVER_IPV6" ]]; then
      echo "  $domain (AAAA): ${green}OK${normal} -> $domain_ipv6"
      return 0
    else
      echo "  $domain (AAAA): ${red}MISMATCH${normal} -> $domain_ipv6 (expected: $SERVER_IPV6)"
      return 1
    fi
  }

  # Check both domain and www subdomain
  dns_ok=true
  echo "DNS Resolution Status (IPv4):"
  if ! check_single_domain "$DOMAIN"; then
    dns_ok=false
  fi
  if ! check_single_domain "www.$DOMAIN"; then
    dns_ok=false
  fi

  # Check IPv6 if server has IPv6 connectivity
  if [[ -n "$SERVER_IPV6" ]]; then
    echo ""
    echo "DNS Resolution Status (IPv6):"
    if ! check_single_domain_ipv6 "$DOMAIN"; then
      dns_ok=false
    fi
    if ! check_single_domain_ipv6 "www.$DOMAIN"; then
      dns_ok=false
    fi
  fi

  # If DNS is not properly configured
  if [[ "$dns_ok" = false ]]; then
    echo ""
    echo "${red}DNS configuration issue detected!${normal}"
    echo "The domain does not point to this server's IP ($SERVER_IP)"
    echo ""

    if [[ $HEADLESS == "y" ]]; then
      echo "Running in headless mode - continuing despite DNS issues"
      echo "SSL certificate generation will likely fail"
    else
      echo "Options:"
      echo "  1) Continue anyway (SSL certificate will likely fail)"
      echo "  2) Wait 60 seconds and check again"
      echo "  3) Exit to configure DNS first (recommended)"

      # Clear any earlier choice before prompting: option 2 re-enters this
      # function after the wait, and a lingering DNS_ACTION=2 would satisfy
      # the loop condition, skip the prompt, and wait again without ever
      # asking, so a still-wrong domain could only be escaped with Ctrl-C.
      DNS_ACTION=""
      until [[ "$DNS_ACTION" =~ ^[1-3]$ ]]; do
        prompt_read -p "Select [1-3]: " DNS_ACTION
      done

      case $DNS_ACTION in
        1)
          echo "Continuing installation despite DNS issues..."
          ;;
        2)
          echo "Waiting 60 seconds for DNS propagation..."
          sleep 60
          check_dns_configuration
          ;;
        3)
          echo ""
          echo "Please configure your DNS records:"
          echo "  - Add A record for $DOMAIN pointing to $SERVER_IP"
          echo "  - Add A record for www.$DOMAIN pointing to $SERVER_IP"
          echo ""
          echo "Then run this script again."
          exit 1
          ;;
      esac
    fi
  else
    echo ""
    echo "${green}DNS configuration verified successfully!${normal}"

    # Optional: Check DNS propagation across multiple nameservers
    echo "Checking DNS propagation..."
    for ns in 8.8.8.8 1.1.1.1 9.9.9.9; do
      ns_result=$(
        dig @$ns +short "$DOMAIN" A 2>/dev/null \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
        | head -n1
      )
      if [[ -n "$ns_result" ]]; then
        if [[ "$ns_result" = "$SERVER_IP" ]]; then
          echo "  NS $ns: OK"
        else
          echo "  NS $ns: Points to $ns_result (propagating...)"
        fi
      fi
    done
  fi

  echo ""
}

function check_ports() {
    local listeners

    echo "Checking if ports 80 and 443 are available..."
    listeners=$(ss -tlnp 2>/dev/null | grep -E ':(80|443)\s')
    if [ -z "$listeners" ]; then
        echo "Ports 80 and 443 are available."
        return 0
    fi
    # nginx from a previous run of this installer keeps the ports; the step
    # restarts it with the refreshed configuration.
    if ! printf '%s\n' "$listeners" | grep -qv 'users:(("nginx"'; then
        echo "Ports 80/443 are held by nginx from a previous run, continuing."
        return 0
    fi
    echo "${red}WARNING: Ports 80/443 are already in use${normal}"
    printf '%s\n' "$listeners"
    echo ""
        read -rp "Continue anyway? [y/N]: " CONTINUE
        if [[ ! "$CONTINUE" =~ ^[Yy]$ ]]; then
            echo "Aborting installation."
            exit 1
        fi
}

reset_nginx_configuration_dirs() {
    local conf_dir="${1:-/etc/nginx/conf.d}"
    local globals_dir="${2:-/etc/nginx/globals}"

    rm -rf "$conf_dir" || return $?
    mkdir -p "$conf_dir" "$globals_dir"
}

# The nginx files come from the checkout the script runs from, when it runs
# from one, so a branch or a release installs the files that go with it. A
# script that came alone (bash <(curl ...)) has none next to it and
# downloads them from the branch KVS_INSTALL_BRANCH names, main by default.
# A script bash reads from a pipe is no file: its BASH_SOURCE is "bash",
# which must not pick the conf/nginx of the current directory. KVS_INSTALL_SELF
# names the script for the tests, as in update().
nginx_conf_source_dir() {
  local script dir

  script=${KVS_INSTALL_SELF:-$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null)}
  [[ -n "$script" && -f "$script" ]] || return 1
  dir="$(dirname -- "$script")/conf/nginx"
  [[ -f "$dir/nginx.conf" ]] || return 1
  printf '%s\n' "$dir"
}

# install_nginx_conf_file <file under conf/nginx> <destination> [checkout dir]
# The destination is replaced only by a complete copy: a file that does not
# come is named, and the one that was there stays.
install_nginx_conf_file() {
  local file="$1" dest="$2" source_dir="${3:-}" status=0
  local url="https://raw.githubusercontent.com/MaximeMichaud/KVS-install/${KVS_INSTALL_BRANCH:-main}/conf/nginx/$file"

  if [[ -n "$source_dir" ]]; then
    cp -f -- "$source_dir/$file" "$dest.tmp" || status=$?
  else
    curl -fsSL "$url" -o "$dest.tmp" || status=$?
  fi
  if ((status == 0)) && mv -f -- "$dest.tmp" "$dest"; then
    return 0
  fi
  rm -f -- "$dest.tmp"
  echo "ERROR: could not get the nginx file $file from ${source_dir:-$url}" >&2
  return 1
}

# stage_nginx_files <staging dir> [checkout dir]
# The files the nginx step installs, at their place under the nginx
# directory: nginx.conf, the globals, the DH parameters, the site vhost
# (disabled during SSL setup and enabled after) and the sslgen server of the
# ACME challenge, rendered for the site.
stage_nginx_files() {
  local staging="$1" source_dir="${2:-}" file

  mkdir -p "$staging/globals" "$staging/conf.d" || return $?
  install_nginx_conf_file nginx.conf "$staging/nginx.conf" "$source_dir" || return $?
  for file in general security php_fastcgi letsencrypt cloudflare-ip-list; do
    install_nginx_conf_file globals/"$file".conf "$staging/globals/$file.conf" "$source_dir" || return $?
  done
  openssl dhparam -out "$staging/dhparam.pem" 2048 || return $?
  install_nginx_conf_file conf.d/domain.conf "$staging/conf.d/$DOMAIN.conf.disabled" "$source_dir" || return $?
  render_nginx_site_config "$staging/conf.d/$DOMAIN.conf.disabled" || return $?
  install_nginx_conf_file conf.d/sslgen.conf "$staging/conf.d/sslgen.conf" "$source_dir" || return $?
  render_nginx_site_config "$staging/conf.d/sslgen.conf" || return $?
  # The DNS check accepts an AAAA record of this server, so nginx answers on
  # IPv6 too, and refuses unknown hosts there as nginx.conf does on IPv4. A
  # kernel without IPv6 has no such file and refuses the address.
  [[ -e "${KVS_HOST_ROOT:-}/proc/net/if_inet6" ]] || return 0
  sed -i -E 's/^([[:space:]]*listen[[:space:]]+)([0-9]+.*)$/&\n\1[::]:\2/' \
    "$staging/conf.d/$DOMAIN.conf.disabled" "$staging/conf.d/sslgen.conf" || return $?
  cat >"$staging/conf.d/ipv6-default.conf" <<'NGINX'
# Unknown hosts over IPv6, see the default servers of nginx.conf.
server {
    listen [::]:80 default_server;
    server_name _;
    return 444;
}
server {
    listen [::]:443 ssl default_server;
    ssl_reject_handshake on;
    server_name _;
    return 444;
}
NGINX
}

# save_replaced_nginx_files <staging dir> <nginx dir>
# The step empties conf.d and writes nginx.conf and its globals again: the
# files it is about to replace or remove that differ from the new ones (a
# vhost the owner edited, the vhost of another site) go to a directory of
# their own first, named in the output.
save_replaced_nginx_files() {
  local staging="$1" nginx_dir="$2" file new saved=""

  while IFS= read -r -d '' file; do
    file=${file#./}
    new="$staging/$file"
    [[ "$file" != "conf.d/$DOMAIN.conf" ]] || new="$new.disabled"
    # A file of globals that no new one replaces is not touched.
    [[ -e "$new" || "$file" == conf.d/* ]] || continue
    ! cmp -s -- "$nginx_dir/$file" "$new" || continue
    if [[ -z "$saved" ]]; then
      saved=$(mktemp -d "$nginx_dir/replaced-$(date +%Y%m%d-%H%M%S).XXXXXX") || return 1
    fi
    (cd "$nginx_dir" && cp -a --parents -- "$file" "$saved/") || return 1
  done < <(cd "$nginx_dir" && find ./nginx.conf ./conf.d ./globals \( -type f -o -type l \) -print0 2>/dev/null)
  [[ -z "$saved" ]] ||
    echo "${yellow}The nginx files this run replaces or removes are kept in $saved; put your own changes back from there.${normal}"
}

# place_staged_nginx_files <staging dir> <nginx dir>
place_staged_nginx_files() {
  local staging="$1" nginx_dir="$2" file

  while IFS= read -r file; do
    mv -f -- "$staging/$file" "$nginx_dir/$file" || return $?
  done < <(cd "$staging" && find . -type f | sed 's|^\./||')
}

# fetch_apt_keyring <key URL> <keyring>: the signing key of an apt repository.
# The keyring in place is replaced by a complete one only: gpg empties its
# output file first, and a download that failed left an empty keyring with
# which apt refuses every later update of that repository.
fetch_apt_keyring() {
  local url="$1" keyring="$2" stage

  if stage=$(mktemp "$keyring.XXXXXX"); then
    curl -fsSL "$url" | gpg --yes --dearmor -o "$stage"
    if [[ "${PIPESTATUS[*]}" == "0 0" && -s "$stage" ]] &&
      chmod 644 "$stage" && mv -f -- "$stage" "$keyring"; then
      return 0
    fi
    rm -f -- "$stage"
  fi
  echo "${yellow}Could not fetch the repository key $url; $keyring is left as it was${normal}" >&2
}

function aptinstall_nginx() {
    local sources_dir="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
    local nginx_dir="${KVS_NGINX_DIR:-/etc/nginx}"
    local keyring="${APT_KEYRINGS_DIR:-/usr/share/keyrings}/nginx.gpg"
    local conf_source staging

    check_ports
    echo "NGINX Installation"
    fetch_apt_keyring https://nginx.org/keys/nginx_signing.key "$keyring"
    if [[ "$VERSION_ID" =~ (11|12|13|22.04|24.04) ]]; then
      echo "deb [signed-by=$keyring] https://nginx.org/packages/mainline/$OS/ $(lsb_release -sc) nginx" >"$sources_dir/nginx.list"
      echo "deb-src [signed-by=$keyring] https://nginx.org/packages/mainline/$OS/ $(lsb_release -sc) nginx" >>"$sources_dir/nginx.list"
      # Stop here when the package cannot be installed or cannot serve the
      # site: the configuration directory below must not be reset for a web
      # server that is not there.
      apt_get update && apt_install_pristine nginx || return $?
      ensure_nginx_mime_types || return $?
      conf_source=$(nginx_conf_source_dir) || conf_source=""
      echo "nginx configuration from ${conf_source:-branch ${KVS_INSTALL_BRANCH:-main} of the repository}"
      # Every file comes into a staging directory first. On a re-run over a
      # live site, a file that does not come then leaves its configuration
      # as it was, where resetting conf.d first left it empty.
      staging=$(mktemp -d "$nginx_dir/.kvs-install.XXXXXX") || return $?
      if ! stage_nginx_files "$staging" "$conf_source" ||
          ! save_replaced_nginx_files "$staging" "$nginx_dir" ||
          ! reset_nginx_configuration_dirs "$nginx_dir/conf.d" "$nginx_dir/globals" ||
          ! place_staged_nginx_files "$staging" "$nginx_dir"; then
        rm -rf -- "$staging"
        return 1
      fi
      rm -rf -- "$staging"
	  # Custom KVS NGINX conf
      #curl -fsSL https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/conf/nginx/kvs.conf -o /etc/nginx/globals/kvs.conf
      # An installed site that has its certificate goes back online here:
      # left to the certificate step, it would answer nothing while the
      # steps in between run, and stay down when one of them fails. Its
      # port 80 server answers the ACME challenge as sslgen.conf does.
      if [[ -f "${KVS_WWW_ROOT:-/var/www}/$DOMAIN/admin/include/setup_db.php" &&
          -s "$nginx_dir/ssl/$DOMAIN/cert.pem" && -s "$nginx_dir/ssl/$DOMAIN/key.pem" ]] &&
          enable_site_vhost; then
        return 0
      fi
      # A restart with a configuration nginx rejects would stop it.
      nginx -t -q || return $?
      service nginx restart
      #update CF IPV4/V6 if CF is used
      #curl -fsSL https://raw.githubusercontent.com/MaximeMichaud/KVS-install/main/conf/nginx/update-cloudflare-ip-list.sh -o /usr/bin/update-cloudflare-ip-list.sh
    fi
}

function aptinstall_mariadb() {
  local keyring="${APT_KEYRINGS_DIR:-/usr/share/keyrings}/mariadb.gpg" arch

  # With the architecture of another machine, apt finds nothing there and
  # installs the MariaDB series of the distribution instead of $database_ver.
  arch=$(dpkg --print-architecture 2>/dev/null)
  echo "MariaDB Installation"
    fetch_apt_keyring https://mariadb.org/mariadb_release_signing_key.asc "$keyring"
    echo "deb [signed-by=$keyring arch=${arch:-amd64}] https://dlm.mariadb.com/repo/mariadb-server/$database_ver/repo/$ID $(lsb_release -sc) main" >"${APT_SOURCES_DIR:-/etc/apt/sources.list.d}/mariadb.list"
    apt_get update && apt_install mariadb-server || return $?
    systemctl enable mariadb && systemctl start mariadb
}

function aptinstall_php() {
    local sources_dir="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
    local keyring="${APT_KEYRINGS_DIR:-/usr/share/keyrings}/php.sury.org.gpg"

    echo "PHP Installation"
    fetch_apt_keyring https://packages.sury.org/php/apt.gpg "$keyring"
    if [[ "$webserver" =~ (nginx) ]]; then
      # A box provisioned with the Sury repository already (deb822 or list
      # file) must not get a second entry, which apt reports on every run.
      if [[ "$VERSION_ID" =~ (11|12|13) ]] &&
         ! grep -rqs 'packages.sury.org/php' /etc/apt/sources.list "$sources_dir/"; then
        echo "deb [signed-by=$keyring] https://packages.sury.org/php/ $(lsb_release -sc) main" | tee "$sources_dir/php.list"
      fi
      if [[ "$VERSION_ID" =~ (22.04|24.04) ]]; then
        add-apt-repository -y ppa:ondrej/php
      fi
    fi
    apt_get update && apt_install php"$PHP"{,-bcmath,-mbstring,-common,-xml,-curl,-gd,-zip,-mysql,-fpm,-imagick,-memcached} || return $?
    write_php_fpm_settings || return $?
    systemctl restart php"$PHP"-fpm
}

# The KVS PHP settings, the values docker/php/php.ini gives the Docker image,
# as a conf.d file PHP-FPM reads after php.ini. Editing php.ini with sed
# depended on how each line is written there: stock php.ini-production has
# max_execution_time = 30 and max_input_time = 60 uncommented, which the old
# patterns never matched. The file wins over the same settings in php.ini and
# every run writes it again, "Restart the installation" included: values of
# the administrator's own go in a file that sorts after it, which PHP reads
# later.
write_php_fpm_settings() {
  local conf_dir="${KVS_PHP_INI_DIR:-/etc/php}/$PHP/fpm/conf.d"
  local file="$conf_dir/99-kvs.ini"

  mkdir -p "$conf_dir" || return $?
  if ! cat >"$file.tmp" <<'INI' || ! mv -f "$file.tmp" "$file"; then
; Written by kvs-install.sh; every run of it writes this file again.
; Local values go in a file that sorts after this one, such as 99-local.ini
; in this directory: PHP reads it later, so its settings win.
upload_max_filesize = 2048M
post_max_size = 2048M
memory_limit = 512M
max_input_vars = 10000
max_execution_time = 300
max_input_time = 360
opcache.interned_strings_buffer = 16
INI
    rm -f "$file.tmp"
    echo "Could not write $file" >&2
    return 1
  fi
  echo "PHP settings written to $file; local values go in a later file such as $conf_dir/99-local.ini"
}

# Walk the config path as the kernel does. Resolving only the final file
# would allow tar to replace an intermediate file or directory symlink.
phpmyadmin_config_excludes() {
    local -n patterns=$2
    local work_dir=$3
    local root directory remaining=config.inc.php part path relative link hops=0
    IFS= read -r -d '' root < <(realpath -ze -- "$1") || return 1
    root=${root%/}
    directory=$root
    while [[ -n "$remaining" ]]; do
        part=${remaining%%/*}
        if [[ "$remaining" == */* ]]; then remaining=${remaining#*/}; else remaining=""; fi
        case "$part" in
            ''|.) continue ;;
            ..) directory=${directory%/*}; continue ;;
        esac
        path="$directory/$part"
        if [[ "$path" == "$root"/* && ( -L "$path" || -z "$remaining" ) ]]; then
            relative=${path#"$root"/}
            # Escape literal names in the anchored tar exclusion pattern.
            relative=${relative//\\/\\\\}
            relative=${relative//\*/\\*}
            relative=${relative//\?/\\?}
            relative=${relative//\[/\\[}
            if [[ -L "$path" && -d "$path" ]]; then
                # Let tar match the same literal path it will exclude during
                # extraction. A directory entry alone hides no shipped files.
                if [[ ! -f "$work_dir/members" ]]; then
                    tar tzf "$work_dir/phpmyadmin.tar.gz" > "$work_dir/members" || return 1
                fi
                tar tzf "$work_dir/phpmyadmin.tar.gz" --anchored --no-wildcards-match-slash \
                    --exclude="*/$relative/?*" > "$work_dir/other-members" || return 1
                if ! cmp -s "$work_dir/members" "$work_dir/other-members"; then
                    printf 'Archive entries would be skipped under the configuration directory link %s. Replace it with a real directory preserving your settings, then retry.\n' "$path" >&2
                    return 1
                fi
            fi
            patterns+=("--exclude=*/$relative")
        fi
        if [[ -L "$path" ]]; then
            ((++hops <= 40)) && IFS= read -r -d '' link < <(readlink -z -- "$path") || return 1
            [[ "$link" != /* ]] || directory=""
            remaining="$link${remaining:+/$remaining}"
        else
            directory=$path
        fi
    done
}

function aptinstall_phpmyadmin() (
    local install_dir="${1:-$PHPMYADMIN_INSTALL_DIR}"
    local download_page="${2:-$PHPMYADMIN_DOWNLOAD_PAGE}"
    local work_dir page archive_url
    echo "phpMyAdmin Installation"
    work_dir=$(mktemp -d) || return 1
    trap 'rm -rf -- "$work_dir"' EXIT
    page=$(curl -fsSL "$download_page") || return 1
    archive_url=$(grep -oP 'https://files.phpmyadmin.net/phpMyAdmin/[^"]+-all-languages.tar.gz' <<< "$page" | head -n 1)
    if [[ -z "$archive_url" ]] || ! curl -fsSL "$archive_url" -o "$work_dir/phpmyadmin.tar.gz"; then
        echo "phpMyAdmin installation failed: cannot download the archive" >&2
        return 1
    fi
    mkdir -p "$install_dir" || return 1
    local config="$install_dir/config.inc.php"
    local -a excludes=('--exclude=*/config.inc.php')
    if [[ -L "$config" ]]; then
        if [[ ! -f "$config" || ! -s "$config" ]]; then
            echo "phpMyAdmin installation failed: check the configuration at $config" >&2
            return 1
        fi
        phpmyadmin_config_excludes "$install_dir" excludes "$work_dir" || return 1
    fi
    tar xzf "$work_dir/phpmyadmin.tar.gz" --strip-components=1 --anchored --no-wildcards-match-slash \
        "${excludes[@]}" -C "$install_dir" || return $?
    mkdir -p "$install_dir/tmp" && chown www-data:www-data "$install_dir/tmp" &&
        chmod 700 "$install_dir/tmp" || return 1

    if [[ ! -f "$config" || ! -s "$config" ]]; then
        if [[ -L "$config" || ( -e "$config" && ! -f "$config" ) ]]; then
            echo "phpMyAdmin installation failed: check the configuration at $config" >&2
            return 1
        fi
        write_phpmyadmin_config "$install_dir" || return 1
    fi
    if [[ "$webserver" =~ (nginx) ]]; then
        apt_get update && apt_install php"$PHP"{,-bcmath,-mbstring,-common,-xml,-curl,-gd,-zip,-mysql,-fpm} || return $?
        service nginx restart
    fi
)

# Use the same member check before full extraction and targeted reads.
kvs_rewrite_member() {
  local members member
  members=$(unzip -Z1 "$1" '*_INSTALL/nginx_config.txt') || return 1
  member=$(awk '$0 == "_INSTALL/nginx_config.txt" || $0 == "./_INSTALL/nginx_config.txt"' <<< "$members")
  case "$member" in
    _INSTALL/nginx_config.txt|./_INSTALL/nginx_config.txt) printf '%s\n' "$member" ;;
    *) echo "Expected exactly one nginx rewrite member in $1" >&2; return 1 ;;
  esac
}

# The archive is extracted once. A later run over an installed site must not
# overwrite admin/data (page configuration, login fingerprints), the theme or
# the language files with the stock copies: KVS updates itself from its panel.
extract_kvs_archive() {
  local kvs_path="$1"
  local archive_dir="${2:-/root}"

  if [ -f "$kvs_path/admin/include/setup_db.php" ]; then
    echo "Existing KVS installation found in $kvs_path, the archive in $archive_dir is left untouched"
    return 0
  fi
  local archive
  archive=$(find_kvs_archive "$archive_dir") && kvs_rewrite_member "$archive" >/dev/null || return 1
  mkdir -p "$kvs_path" || return $?
  # setup_db.php is what the check above reads as an installed site: it goes
  # in last, once everything else is there, so a run after an extraction cut
  # short (Ctrl-C, a full disk) extracts again instead of keeping half a site.
  local db_setup=admin/include/setup_db.php
  unzip -o "$archive" -x "$db_setup" -d "$kvs_path" || return $?
  if unzip -Z1 "$archive" "$db_setup" >/dev/null 2>&1; then
    mkdir -p "$kvs_path/${db_setup%/*}" &&
      unzip -p "$archive" "$db_setup" >"$kvs_path/$db_setup.tmp" &&
      mv -f -- "$kvs_path/$db_setup.tmp" "$kvs_path/$db_setup" || return 1
  fi
  if [[ -n ${3:-} ]]; then
    # Return the exact upload to the caller for removal after publication.
    printf -v "$3" '%s' "$archive"
  else
    rm -- "$archive"
  fi
}

# The stock admin/include/setup_db.php carries the placeholders login, pass
# and base; a configured file keeps the password KVS already connects with.
# PHP's tokenizer reads a file edited by hand, however it is written (spaces,
# double quotes, a commented line above). A configured file whose password
# cannot be read fails: a new one, given to the database user alone, would
# cut the site off from its database.
read_kvs_database_password() {
  local file="$1" php_cli="php${PHP:-}" plain="^define\('DB_PASS','\K[^'\\\\]+(?='\);)"

  [ -f "$file" ] || return 0
  # The line as KVS and this installer write it, the only one naming it.
  if [ "$(grep -c DB_PASS "$file")" -eq 1 ]; then
    grep -q "define('DB_PASS','pass')" "$file" && return 0
    grep -oP "$plain" "$file" && return 0
  fi
  command -v "$php_cli" >/dev/null || php_cli=php
  "$php_cli" -- "$file" <<'PHP'
<?php
$source = file_get_contents($argv[1]);
if ($source === false) exit(1);
if (strpos($source, '<?') === false) $source = '<?php ' . $source;
$tokens = [];
foreach (token_get_all($source) as $token) {
    if (!is_array($token)) $token = [null, $token];
    if (!in_array($token[0], [T_WHITESPACE, T_COMMENT, T_DOC_COMMENT], true)) $tokens[] = $token;
}
function literal($token) {
    if (($token[0] ?? null) !== T_CONSTANT_ENCAPSED_STRING) return null;
    $body = substr($token[1], 1, -1);
    if ($token[1][0] === "'") return strtr($body, ['\\\\' => '\\', "\\'" => "'"]);
    if ($token[1][0] !== '"') return null;
    return preg_replace_callback('~\\\\([\\\\$"nrtvef]|[0-7]{1,3}|x[\da-fA-F]{1,2}|u\{[\da-fA-F]+\})~', function ($m) {
        return $m[1] === '$' || $m[1] === '"' ? $m[1] : json_decode('"' . (
            ctype_digit($m[1]) ? sprintf('\u%04x', octdec($m[1]) & 255) : (
            $m[1][0] === 'x' ? sprintf('\u%04x', hexdec(substr($m[1], 1))) : (
            strlen($m[1]) > 1 ? sprintf('\u%04x', hexdec(substr($m[1], 2, -1))) :
            strtr($m[0], ['\v' => '\u000b', '\e' => '\u001b'])))) . '"');
    }, $body);
}
$passwords = [];
$elsewhere = false;
foreach ($tokens as $i => $token) {
    if (in_array($token[0], [T_INCLUDE, T_INCLUDE_ONCE, T_REQUIRE, T_REQUIRE_ONCE], true) ||
        trim($token[1], '\'"') === 'DB_PASS') $elsewhere = true;
    if (strtolower(ltrim($token[1], '\\')) !== 'define' || ($tokens[$i+1][1] ?? '') !== '(' ||
        literal($tokens[$i+2] ?? null) !== 'DB_PASS' || ($tokens[$i+3][1] ?? '') !== ',') continue;
    $end = $tokens[$i+5][1] ?? '';
    $passwords[] = $end === ')' || $end === ',' ? literal($tokens[$i+4]) : null;
}
// A file without any password (an empty one) has none to keep.
if (!$passwords && !$elsewhere) exit;
if (count($passwords) !== 1 || (string) $passwords[0] === '') {
    fwrite(STDERR, "ERROR: cannot read the database password from $argv[1]: expected one define('DB_PASS', '...') with a plain string\n");
    exit(1);
}
echo $passwords[0], "\n";
PHP
}

# PHP's tokenizer distinguishes quoted literals from interpolation and ignores
# comments. Parse the site's text as data, including when checking its scope.
kvs_project_url_literal() {
    local php_cli="php${PHP:-}"
    command -v "$php_cli" >/dev/null || php_cli=php
    "$php_cli" -- "$@" <<'PHP'
<?php
list(, $mode, $file, $target, $displayPath) = $argv;
function refuse($reason) {
    global $displayPath;
    file_put_contents('php://stderr', "ERROR: project_url in $displayPath: $reason\n");
    exit(1);
}

// Only numeric escapes in a double-quoted key can spell letters or underscores.
// Preserve all other escapes so that a different key cannot become project_url.
function isProjectUrlKey($token) {
    if ($token[0] !== T_CONSTANT_ENCAPSED_STRING) return false;
    $quoted = ltrim($token[1], 'bB');
    $key = substr($quoted, 1, -1);
    if ($quoted[0] === '"' && strpos($key, '\\') !== false) {
        $key = preg_replace_callback('~\\\\(?:[0-7]{1,3}|[xX][\da-fA-F]{1,2}|u\{[\da-fA-F]+\}|.)~s', function ($m) {
            $escape = substr($m[0], 1);
            if ($escape[0] === 'u' && strlen($escape) > 1) {
                $code = hexdec(substr($escape, 2, -1));
                return $code < 128 ? chr($code) : $m[0];
            }
            if (strlen($escape) > 1 && in_array($escape[0], ['x', 'X'], true)) return chr(hexdec(substr($escape, 1)));
            if ($escape[0] >= '0' && $escape[0] <= '7') return chr(octdec($escape) & 255);
            return $m[0];
        }, $key);
    }
    return $key === 'project_url';
}

function parses($source) {
    try {
        token_get_all($source, TOKEN_PARSE);
        return true;
    } catch (ParseError $error) {
        return false;
    }
}

// A prefix ending at a statement boundary can be followed by a file-scope
// declaration. Keeping only the prefix also rules out unclosed outer blocks.
function atFileScope($prefix) {
    return parses($prefix . 'const KVS_SCOPE_PROBE = 0;');
}

function inIfBody($source, $tokens, $at) {
    for ($head = $at - 1; $head >= 0; --$head) {
        $kind = $tokens[$head][0];
        if (!in_array($kind, [T_IF, T_ELSEIF, T_ELSE], true)) continue;
        $body = $head + 1;
        if ($kind !== T_ELSE) {
            // Skip the balanced condition, including any nested expressions.
            $depth = 0;
            do {
                list($type, $text) = $tokens[$body++];
                if ($type === null && $text === '(') ++$depth;
                if ($type === null && $text === ')') --$depth;
            } while ($depth && $body <= $at);
            if ($depth) continue;
        }
        // The prefix of a braced or alternative body must be a complete
        // statement list. An unbraced body starts at the candidate itself.
        $opener = $tokens[$body][1];
        if ($opener === '{' || $opener === ':') {
            $from = $tokens[$body][2] + 1;
            if ($body >= $at || !atFileScope('<?php ' . substr($source, $from, $tokens[$at][2] - $from))) continue;
        } elseif ($body !== $at) {
            continue;
        }
        if ($kind !== T_IF) {
            // The nearest if that parses with this else owns the branch,
            // including PHP's dangling else in nested unbraced statements.
            $end = $tokens[$head][2];
            $tail = $opener === ':' ? 'else: endif;' : 'else {}';
            do {
                --$head;
                if ($head < 0) return false;
                $start = $tokens[$head][2];
            } while ($tokens[$head][0] !== T_IF ||
                !parses('<?php ' . substr($source, $start, $end - $start) . $tail));
        }
        return atFileScope(substr($source, 0, $tokens[$head][2])) || inIfBody($source, $tokens, $head);
    }
    return false;
}

// True when the element at tokens $from..$to is written without an assignment
// operator of its own: as an entry of a list() or [] destructuring, nested or
// not, or as the key or value target of a foreach.
function isWriteTarget($tokens, $from, $to) {
    $depth = 0;
    $as = false;
    for ($open = $from - 1; $open >= 0; --$open) {
        list($type, $text) = $tokens[$open];
        if ($type === T_AS && !$depth) $as = true;
        if (in_array($type, [T_CURLY_OPEN, T_DOLLAR_OPEN_CURLY_BRACES], true)) $text = '{';
        elseif (defined('T_ATTRIBUTE') && $type === T_ATTRIBUTE) $text = '[';
        elseif ($type !== null) continue;
        if (in_array($text, [')', ']', '}'], true)) ++$depth;
        elseif (in_array($text, ['(', '[', '{'], true) && --$depth < 0) break;
    }
    if ($open < 1 || $tokens[$open][0] !== null) return false;
    list($type, $before) = $tokens[$open - 1];
    if ($tokens[$open][1] === '(') {
        if ($type === T_FOREACH) return $as;
        if ($type === T_UNSET && in_array($tokens[$from-1][1], ['(', ','], true) &&
                in_array($tokens[$to+1][1], [')', ','], true)) return 'unset';
        if ($type !== T_LIST) return false;
        --$open;
    } elseif ($tokens[$open][1] !== '[' || $before === ']' || in_array($type, [T_VARIABLE, T_STRING], true)) {
        // A block, or the subscript of a variable, property or constant.
        return false;
    }
    $depth = 0;
    for ($close = $to + 1; $close < count($tokens); ++$close) {
        if ($tokens[$close][0] !== null) continue;
        if (in_array($tokens[$close][1], ['(', '['], true)) ++$depth;
        elseif (in_array($tokens[$close][1], [')', ']'], true) && --$depth < 0) break;
    }
    if (($tokens[$close + 1][1] ?? '') === '=') return true;
    return isWriteTarget($tokens, $open, $close);
}

$source = file_get_contents($file);
if ($source === false) refuse('could not read the configuration');
try {
    $parsed = token_get_all($source, TOKEN_PARSE);
} catch (ParseError $error) {
    refuse('could not parse the configuration');
}
$tokens = [];
$offset = 0;
foreach ($parsed as $token) {
    list($kind, $text) = is_array($token) ? $token : [null, $token];
    if (!in_array($kind, [T_WHITESPACE, T_COMMENT, T_DOC_COMMENT], true)) {
        $tokens[] = [$kind, $text, $offset];
    }
    $offset += strlen($text);
}

$main = [];
$assignments = 0;
$compound = [T_CONCAT_EQUAL, T_PLUS_EQUAL, T_MINUS_EQUAL, T_MUL_EQUAL, T_DIV_EQUAL,
    T_MOD_EQUAL, T_POW_EQUAL, T_AND_EQUAL, T_OR_EQUAL, T_XOR_EQUAL, T_SL_EQUAL, T_SR_EQUAL, T_COALESCE_EQUAL];
foreach ($tokens as $i => $token) {
    if ($token[0] !== T_VARIABLE || $token[1] !== '$config') continue;
    $start = $end = $i;
    while (($tokens[$start-1][1] ?? '') === '(' && ($tokens[$end+1][1] ?? '') === ')') {
        --$start;
        ++$end;
    }
    if (($tokens[$end+1][1] ?? '') !== '[') continue;
    $key = $end + 2;
    while (($tokens[$key][1] ?? '') === '(') ++$key;
    if (!isProjectUrlKey($tokens[$key])) continue;
    $close = $key + 1;
    while (($tokens[$close][1] ?? '') === ')') ++$close;
    if (($tokens[$close][1] ?? '') !== ']') continue;
    // An offset of the known field can itself be assigned, unset or updated.
    // Skip balanced offset expressions without treating their contents as writes.
    $from = $start;
    $last = $close;
    while (true) {
        $left = $from;
        $right = $last;
        while (($tokens[$left-1][1] ?? '') === '(' && ($tokens[$right+1][1] ?? '') === ')') {
            --$left;
            ++$right;
        }
        // PHP 7.4 also accepts braces around a string offset.
        if (!in_array($tokens[$right+1][1] ?? '', ['[', '{'], true)) break;
        // (field)[0] writes the field. f(field)[0] writes the call result.
        if ($left !== $from && !parses(substr_replace($source, ' $config ', $tokens[$left][2],
                $tokens[$right][2] + 1 - $tokens[$left][2]))) break;
        $from = $left;
        $last = $right;
        $depth = 0;
        do {
            list($kind, $text) = $tokens[++$last];
            if (($kind === null && in_array($text, ['[', '{'], true)) ||
                    in_array($kind, [T_CURLY_OPEN, T_DOLLAR_OPEN_CURLY_BRACES], true) ||
                    (defined('T_ATTRIBUTE') && $kind === T_ATTRIBUTE)) ++$depth;
            if ($kind === null && in_array($text, [']', '}'], true)) --$depth;
        } while ($depth);
    }
    $operator = $tokens[$last+1][1] ?? '';
    $kind = $tokens[$last+1][0] ?? null;
    $assigned = $operator === '=' || in_array($kind, $compound, true);
    $updated = in_array($kind, [T_INC, T_DEC], true) ||
        (in_array($tokens[$from-1][0] ?? null, [T_INC, T_DEC], true) &&
            !in_array($operator, ['->', '?->', '::', '('], true));
    $targetKind = (!$assigned && !$updated) ? isWriteTarget($tokens, $from, $last) : false;
    if (!$assigned && !$updated && !$targetKind) continue;
    if ($start !== $i) {
        // Grouping parentheses can be removed. Function-call parentheses cannot.
        if (!parses(substr_replace($source, ' $config ', $tokens[$start][2],
                $tokens[$end][2] + 1 - $tokens[$start][2]))) continue;
    }
    if ($updated || $targetKind === 'unset' || ($assigned && $last !== $close)) {
        refuse('computed assignment (increment, decrement, offset write or unset)');
    }
    if (!$assigned) refuse('ambiguous destructuring or foreach target');
    if ($operator !== '=') refuse('computed assignment (compound operator ' . $operator . ')');
    ++$assignments;
    if (!atFileScope(substr($source, 0, $tokens[$start][2]))) {
        if (!inIfBody($source, $tokens, $start)) refuse('ambiguous assignment (expected a standalone if, elseif or else override)');
        // Stop at the end of this statement, including when its RHS contains a closure.
        $braces = $groups = 0;
        for ($rhs = $close + 2; $rhs < count($tokens); ++$rhs) {
            list($type, $text) = $tokens[$rhs];
            if (($type === null && $text === '{') || $type === T_CURLY_OPEN || $type === T_DOLLAR_OPEN_CURLY_BRACES) ++$braces;
            if ($type === null && $text === '}') --$braces;
            if (!$braces && (($type === null && $text === ';') || $type === T_CLOSE_TAG)) break;
            if ($type === null && ($text === '(' || $text === '[')) ++$groups;
            if ($type === null && ($text === ')' || $text === ']')) --$groups;
            // and, or and xor bind less tightly than =: the assignment is their operand.
            if (!$braces && !$groups && in_array($type, [T_LOGICAL_AND, T_LOGICAL_OR, T_LOGICAL_XOR], true)) {
                refuse('ambiguous assignment (operand of ' . $text . ')');
            }
            if (($type === null && $text === '=') || in_array($type, $compound, true)) {
                refuse('ambiguous chained assignment');
            }
        }
        continue;
    }
    $main[] = $close + 2;
}
if (count($main) > 1 || (!$main && $assignments > 1)) refuse('ambiguous main assignment');
if (!$main) refuse('missing main assignment');
$i = $main[0];
list($kind, $literal, $offset) = $tokens[$i];
$end = $tokens[$i+1];
if ($kind !== T_CONSTANT_ENCAPSED_STRING || ($end[1] !== ';' && $end[0] !== T_CLOSE_TAG)) {
    refuse('computed main assignment');
}
$expected = var_export($target, true);
if ($mode === 'verify') {
    if ($literal !== $expected) refuse('verification failed');
    exit;
}

// Address the literal's line and retain its exact prefix, even if the same
// quoted value occurs earlier on that line. N also handles multiline literals.
$before = substr($source, 0, $offset);
$line = substr_count($before, "\n") + 1;
$prefix = substr(strrchr("\n" . $before, "\n"), 1);
function sedPattern($text) {
    $escapes = ["\n" => '\n'];
    foreach (str_split('.[]{}()*+?^$|\\~') as $char) $escapes[$char] = '\\' . $char;
    return strtr($text, $escapes);
}
$replacement = strtr($expected, ['\\' => '\\\\', '&' => '\\&', '~' => '\\~']);
echo $line, "{\n", str_repeat("N\n", substr_count($literal, "\n")),
    's~^(', sedPattern($prefix), ')', sedPattern($literal), '~\1', $replacement, "~\n}\n";
// Only the stock title assignment gets the domain. Token line numbers keep
// identical text inside comments out of the edit script.
if (($argv[5] ?? '') !== '') {
    $lines = explode("\n", $source);
    foreach ($parsed as $token) {
        if (!is_array($token) || $token[0] !== T_VARIABLE || $token[1] !== '$config') continue;
        $line = $token[2];
        if (preg_match('~^\h*\$config\[([\x22\x27])project_title\1\]\h*=\h*([\x22\x27])KVS\2\h*;\h*(?://[^\r\n]*)?\r?$~D', $lines[$line-1])) {
            echo $line, 's~KVS~', $argv[5], "~\n";
        }
    }
}
PHP
}

# sed expressions, one per line, for the programs setup.php names that this
# host does not have there: KVS 6.4.0 and newer name /usr/bin/magick, which
# Debian 12 does not ship (ImageMagick 6 has convert), older archives name
# /usr/local/bin. A program that is in place stays, an ffmpeg the owner built
# in /usr/local/bin above all. KVS_HOST_ROOT is the host's root for the tests.
kvs_binary_path_edits() {
    local file=$1 root=${KVS_HOST_ROOT:-} entry key pattern current name found
    for entry in "ffmpeg_path ffmpeg" "image_magick_path magick convert" "mysqldump_path mysqldump mariadb-dump"; do
        key=${entry%% *}
        pattern="^([[:space:]]*\\\$config[[:space:]]*\\[[[:space:]]*['\"]${key}['\"][[:space:]]*\\][[:space:]]*=[[:space:]]*['\"])(/[^'\"]*)"
        current=$(LC_ALL=C sed -n -E "s#$pattern.*#\\2#p" "$file" | head -n 1)
        [[ -n $current && ! -x $root$current ]] || continue
        found=""
        for name in ${entry#* }; do
            if [[ -x $root/usr/bin/$name ]]; then found=$name; break; fi
        done
        [[ -n $found ]] || continue
        echo "$key: $current is not on this server, set to /usr/bin/$found" >&2
        printf 's#%s#\\1/usr/bin/%s#\n' "$pattern" "$found"
    done
}

set_kvs_project_url() (
    local file=$1 target=$2 stage
    local -a edits
    if [[ ! -f $file ]]; then
        echo "ERROR: project_url in $file: missing setup.php" >&2
        return 1
    fi
    stage=$(mktemp -d) || return $?
    trap 'rm -rf -- "$stage"' EXIT
    kvs_project_url_literal script "$file" "$target" "$file" "${3:+$DOMAIN}" >"$stage/edit.sed" || return $?
    edits=(-E -f "$stage/edit.sed")
    if [[ -n ${3:-} ]]; then
        kvs_binary_path_edits "$file" >>"$stage/edit.sed" || return $?
        edits+=(-e "s|/PATH|$3|" -e 's|/usr/local/bin/php|/usr/bin/php|'
            -e "s|/usr/bin/php[0-9.]*|/usr/bin/php$PHP|")
    fi
    LC_ALL=C sed "${edits[@]}" -- "$file" >"$stage/setup.php" || return $?
    kvs_project_url_literal verify "$stage/setup.php" "$target" "$file" || return $?
    LC_ALL=C sed -i --follow-symlinks "${edits[@]}" -- "$file" || return $?
    kvs_project_url_literal verify "$file" "$target" "$file"
)

configure_kvs_database_file() {
  local file="$1"
  local domain="$2"
  local password="$3"

  grep -q "define('DB_LOGIN','login')" "$file" || return 0
  sed -i -f - "$file" <<EOS
s|'DB_LOGIN','login'|'DB_LOGIN','$domain'|
s|'DB_PASS','pass'|'DB_PASS','$password'|
s|'DB_DEVICE','base'|'DB_DEVICE','$domain'|
EOS
}

# setup_db.php holds DB_PASS in clear. The blanket chmod of the tree, and an
# unzip under umask 022, both leave it readable by every local account. Keep it
# readable by the PHP user only (the tree stays owned by www-data so KVS can
# update itself from its panel), as the Docker init does (60-permissions.sh),
# on every run.
restrict_setup_db_file() {
  local file="$1"

  [ -f "$file" ] || return 0
  chmod 600 "$file"
}

# Print the INITIAL_VERSION row KVS writes last in install_db.sql, from the
# options table of the given prefix (sys_options for old releases). Fails when
# neither table holds a valid one: the import never completed.
kvs_database_initial_version() {
    local domain="$1" prefix="$2" table version

    for table in "${prefix}options" sys_options; do
        if version=$(mariadb -N -B -e "SELECT value FROM \`$domain\`.\`$table\` WHERE variable='INITIAL_VERSION' LIMIT 1;" 2>/dev/null); then
            version=${version%$'\r'}
            if [[ "$version" =~ ^[0-9]+([.][0-9]+)+([._+-][A-Za-z0-9]+)*$ ]]; then
                printf '%s\n' "$version"
                return 0
            fi
        fi
    done
    return 1
}

# Create the database and user for an installed KVS, import the initial
# structure into an empty database, and remove the _INSTALL payload only once
# the database is known to be complete. Every mariadb step is checked, so a
# failure stops the install and keeps _INSTALL/ for a retry. A database with
# tables counts as complete only when it holds the INITIAL_VERSION row that
# install_db.sql ends with, as in the Docker init (30-import-database.sh): an
# import cut part way leaves some tables without it, and importing again over
# them would collide, so the install stops and says so instead.
provision_kvs_database() {
    local kvs_path="$1" domain="$2" password="$3" table_count prefix version sql_password

    # The password as an SQL string: one an owner chose may hold a quote.
    sql_password=${password//\\/\\\\}
    sql_password=${sql_password//\'/\\\'}
    prefix=$(KVS_PATH="$kvs_path" kvs_tables_prefix) || return 1
    if ! mariadb -e "USE \`$domain\`" 2>/dev/null; then
        echo "Creating database $domain..."
        if ! mariadb -e "CREATE DATABASE \`$domain\`;"; then
            echo "${red}Could not create database $domain${normal}" >&2
            return 1
        fi
    else
        echo "Database $domain already exists..."
    fi

    if ! mariadb -e "SELECT User FROM mysql.user WHERE User='$domain' AND Host='localhost'" | grep -q "$domain"; then
        echo "Creating user $domain..."
        if ! mariadb <<<"CREATE USER \`$domain\`@localhost IDENTIFIED BY '${sql_password}';"; then
            echo "${red}Could not create the database user${normal}" >&2
            return 1
        fi
    else
        echo "User $domain already exists, updating password..."
        if ! mariadb <<<"ALTER USER \`$domain\`@localhost IDENTIFIED BY '${sql_password}';"; then
            echo "${red}Could not update the database user${normal}" >&2
            return 1
        fi
    fi

    if ! mariadb -e "GRANT ALL PRIVILEGES ON \`$domain\`.* TO \`$domain\`@'localhost';" ||
        ! mariadb -e "FLUSH PRIVILEGES;"; then
        echo "${red}Could not grant privileges to the database user${normal}" >&2
        return 1
    fi

    if ! table_count=$(mariadb -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$domain';") ||
        [[ ! "$table_count" =~ ^[0-9]+$ ]]; then
        echo "${red}Could not count the tables of database $domain; _INSTALL/ is kept${normal}" >&2
        return 1
    fi
    if [[ "$table_count" -gt 0 ]]; then
        if ! version=$(kvs_database_initial_version "$domain" "$prefix"); then
            echo "${red}Database $domain has $table_count tables but no INITIAL_VERSION row in ${prefix}options:" \
                "a previous import stopped part way. _INSTALL/ is kept; drop the database and run the install again${normal}" >&2
            return 1
        fi
        echo "Database $domain is already imported (INITIAL_VERSION $version)"
    else
        if [[ ! -f "$kvs_path"/_INSTALL/install_db.sql ]]; then
            echo "${red}Database $domain is empty and $kvs_path/_INSTALL/install_db.sql is missing${normal}" >&2
            return 1
        fi
        echo "Importing initial database structure..."
        if ! MYSQL_PWD="$password" mariadb -u "$domain" "$domain" <"$kvs_path"/_INSTALL/install_db.sql; then
            echo "${red}The database import failed; _INSTALL/ is kept so the install can be retried${normal}" >&2
            return 1
        fi
        if ! version=$(kvs_database_initial_version "$domain" "$prefix"); then
            echo "${red}The database import ended without the INITIAL_VERSION row of install_db.sql; _INSTALL/ is kept${normal}" >&2
            return 1
        fi
    fi

    # Remove the anonymous user, then the installation files now that the
    # database is known to be complete.
    mariadb -e "DELETE FROM mysql.user WHERE User='';" 2>/dev/null || true
    if [ -d "$kvs_path"/_INSTALL/ ] && ! rm -rf "$kvs_path"/_INSTALL/; then
        echo "${red}Could not remove $kvs_path/_INSTALL/${normal}" >&2
        return 1
    fi
    return 0
}

# The initial extraction supplies the rewrites in _INSTALL. For a copied
# site, read only that member of the uploaded archive.
install_kvs_rewrites() (
    local source="$1/_INSTALL/nginx_config.txt" archive_dir="$2"
    local target="${KVS_NGINX_DIR:-/etc/nginx}/globals/kvs.conf" archive="" temp
    local from_archive=false digest current_digest="" member
    local pending="$target.sha256.pending" stamp=""
    local -a uploads=("$archive_dir"/KVS_*.zip)

    # Serialize publication and recovery in the shared nginx directory.
    exec 9<"${target%/*}" && flock -x 9 || return 1
    if [[ -f "$target" ]]; then
        digest=$(sha256sum < "$target") || return 1
        current_digest=${digest%% *}
        if [[ ! -L "$target" && -f "$pending" && $(<"$pending") == "$current_digest" ]]; then
            mv -fT -- "$pending" "$target.sha256" || return 1
        fi
        if [[ -L "$target" || ! -f "$target.sha256" || $(<"$target.sha256") != "$current_digest" ]]; then
            rm -f -- "$pending" || return 1
            echo "Keeping existing nginx rewrites in $target (local or untracked rules)"
            return 0
        fi
    fi
    if [[ -e "${uploads[0]:-}" || ! -f "$source" ]]; then
        if [[ ! -e "${uploads[0]:-}" && -f "$target" && -s "$target" ]]; then
            return 0
        fi
        archive=$(find_kvs_archive "$archive_dir") || return 1
    fi

    temp=$(mktemp "${target}.XXXXXX") || return 1
    trap 'rm -f -- "$temp" ${stamp:+"$stamp"}' EXIT
    if [[ -n "$archive" ]]; then
        member=$(kvs_rewrite_member "$archive") || return 1
        unzip -p "$archive" "$member" > "$temp" || return 1
        from_archive=true
    fi
    # An extracted local override still wins. Only the ZIP can establish
    # provenance when resuming without a published or pending digest.
    if [[ -f "$source" ]] && { [[ "$from_archive" == false ]] || ! cmp -s -- "$source" "$temp"; }; then
        cat "$source" > "$temp" || return 1
        from_archive=false
    fi
    if [[ ! -s "$temp" ]]; then
        echo "Cannot install empty KVS nginx rewrites" >&2
        return 1
    fi
    digest=$(sha256sum < "$temp") || return 1
    digest=${digest%% *}
    if [[ "$digest" == "$current_digest" ]]; then
        rm -f -- "$pending"
        return $?
    fi
    chmod 644 "$temp" || return 1
    if [[ "$from_archive" == true || ( -f "$pending" && $(<"$pending") == "$digest" ) ]]; then
        # Record the intended bytes before publishing them. On interruption
        # the old digest still identifies the old rules and the pending
        # digest identifies the new rules, whichever rename completed.
        stamp=$(mktemp "${target}.XXXXXX") || return 1
        printf '%s\n' "$digest" > "$stamp" && mv -fT -- "$stamp" "$pending" || return 1
        mv -fT -- "$temp" "$target" && mv -fT -- "$pending" "$target.sha256"
    else
        mv -fT -- "$temp" "$target" && rm -f -- "$target.sha256" "$pending"
    fi
)

function install_KVS() {
    KVS_PATH="${KVS_WWW_ROOT:-/var/www}/$DOMAIN"
    local archive_dir="${KVS_ARCHIVE_DIR:-/root}" fresh_archive=""
    local setup="$KVS_PATH/admin/include/setup.php" db_setup="$KVS_PATH/admin/include/setup_db.php"
    local -a keep_setup=()
    if [[ -f "$db_setup" && -f "$setup" ]]; then
        keep_setup=('!' -samefile "$(realpath -e -- "$setup")")
    fi
    extract_kvs_archive "$KVS_PATH" "$archive_dir" fresh_archive || return $?
    restrict_setup_db_file "$db_setup" || return $?
    set_kvs_project_url "$setup" "https://$URL" "$KVS_PATH" || return $?
    # An installed site's setup.php retains its owner and mode across a re-run.
    find -H "$KVS_PATH" "${keep_setup[@]}" -exec chown -h www-data:www-data {} + || return $?
    # Keep the database password restricted even if a later chmod fails.
    if [[ -f "$db_setup" ]]; then
        keep_setup+=('!' -samefile "$(realpath -e -- "$db_setup")")
    fi
    find -H "$KVS_PATH" ! -type l "${keep_setup[@]}" -exec chmod 755 {} + || return $?

    # The stock _INSTALL/install_permissions.sh is not run: the ownership and
    # the modes set above are the ones a native site runs with.
    install_kvs_rewrites "$KVS_PATH" "$archive_dir" || return $?
    if [[ -n "$fresh_archive" ]]; then rm -- "$fresh_archive" || return 1; fi
    # An installed site keeps the password KVS already connects with.
    existing_password=$(read_kvs_database_password "$KVS_PATH/admin/include/setup_db.php") || return $?
    if [[ -n "$existing_password" ]]; then
        databasepassword="$existing_password"
        echo "Using existing database password from setup_db.php"
    else
        databasepassword="$(openssl rand -base64 12)"
    fi

    provision_kvs_database "$KVS_PATH" "$DOMAIN" "$databasepassword" || return $?

    configure_kvs_database_file "$KVS_PATH/admin/include/setup_db.php" "$DOMAIN" "$databasepassword"
    restrict_setup_db_file "$KVS_PATH/admin/include/setup_db.php"
}

function aptinstall_memcached() {
    echo "Installing Memcached..."
    apt_install memcached || return $?
    echo "Configuring Memcached to use 256 MB of RAM..."
    # Debian's own value only: "-m 640" is the owner's.
    sed -i 's/^-m 64[[:space:]]*$/-m 256/' /etc/memcached.conf
    systemctl restart memcached

  echo "Memcached installation and configuration complete."
}

function generate_selfsigned_cert() (
    local nginx_dir="${KVS_NGINX_DIR:-/etc/nginx}" dir ssl_dir stage dest mode owner key_pub cert_pub
    local saved=false keep=false had_key=false pair_state
    ssl_dir="$nginx_dir/ssl/$DOMAIN"
    if [[ $(realpath -ms -- "$ssl_dir") != "$(realpath -m -- "$ssl_dir")" ]]; then
        echo "Refusing a symbolic link in the certificate directory path: $ssl_dir" >&2
        return 1
    fi
    for dir in "$nginx_dir" "$nginx_dir/ssl" "$ssl_dir"; do
        if [[ -d $dir ]]; then
            read -r owner mode < <(stat -c '%u %a' -- "$dir") || return 1
            if (( (owner != 0 && owner != EUID) || (8#$mode & 022) )); then
                echo "Refusing unsafe ownership or permissions on $dir" >&2
                return 1
            fi
        fi
    done
    umask 077
    mkdir -p "$ssl_dir" || return $?
    exec 9<"$ssl_dir" && flock -x 9 || return 1
    stage=$(mktemp -d "$ssl_dir/.selfsigned.XXXXXX") || return 1
    trap 'trap "" HUP INT TERM PIPE
    case $keep in
        false) rm -rf -- "$stage" ;;
        pending)
            pair_state="The previous certificate and key entries are in place."
            if [[ -e $stage/new.crt && ! -e $stage/new.key ]]; then
                if [[ -e $stage/previous-key || -L $stage/previous-key ]]; then
                    if ln -P -- "$stage/previous-key" "$stage/restore-key" &&
                        mv -fT -- "$stage/restore-key" "$ssl_dir/key.pem"; then
                        pair_state="Restored the previous key at $ssl_dir/key.pem."
                    else
                        pair_state="Could not restore $ssl_dir/key.pem from $stage/previous-key."
                    fi
                elif [[ $had_key == false ]]; then
                    if rm -f -- "$ssl_dir/key.pem"; then
                        pair_state="Removed the new key; there was no previous key."
                    else
                        pair_state="Could not remove the new key at $ssl_dir/key.pem."
                    fi
                fi
            elif [[ ! -e $stage/new.crt ]]; then
                pair_state="The new matching certificate and key are in place."
            fi
            echo "Interrupted while replacing the pair. Certificate staging directory: $stage" >&2 || :
            echo "$pair_state" >&2 || :
            if [[ -e $stage/previous-key || -L $stage/previous-key ]]; then
                echo "Previous key entry: $stage/previous-key" >&2 || :
            fi
            if [[ $saved == true ]]; then echo "Previous certificate and key saved in $stage" >&2 || :; fi
            ;;
    esac' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for dest in "$ssl_dir/key.pem" "$ssl_dir/cert.pem"; do
        if [[ -e $dest && ! -f $dest ]]; then
            echo "Certificate destination is not a regular file: $dest" >&2
            return 1
        fi
    done
    openssl req -x509 -nodes -days 365 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "$stage/new.key" -out "$stage/new.crt" -subj "/CN=$DOMAIN" || return $?
    if ! key_pub=$(openssl pkey -in "$stage/new.key" -passin pass: -pubout) ||
        ! cert_pub=$(openssl x509 -in "$stage/new.crt" -pubkey -noout) ||
        [[ -z $key_pub || $key_pub != "$cert_pub" ]] ||
        ! openssl verify -CAfile "$stage/new.crt" -verify_hostname "$DOMAIN" "$stage/new.crt" >/dev/null; then
        echo "Could not verify the new self-signed certificate for $DOMAIN" >&2
        return 1
    fi
    if [[ ${SSL_PROVIDER:-} == selfsigned && -f $ssl_dir/key.pem && -f $ssl_dir/cert.pem ]]; then
        cp -L -- "$ssl_dir/key.pem" "$stage/key.pem" && cp -L -- "$ssl_dir/cert.pem" "$stage/cert.pem" || return 1
        saved=true
    fi
    if [[ -e $ssl_dir/key.pem || -L $ssl_dir/key.pem ]]; then
        ln -P -- "$ssl_dir/key.pem" "$stage/previous-key" || return 1
        had_key=true
    fi
    keep=pending
    if ! mv -fT -- "$stage/new.key" "$ssl_dir/key.pem"; then
        keep=false
        return 1
    fi
    if ! mv -fT -- "$stage/new.crt" "$ssl_dir/cert.pem"; then
        if [[ -e $stage/previous-key || -L $stage/previous-key ]]; then
            if mv -fT -- "$stage/previous-key" "$ssl_dir/key.pem"; then
                keep=false
            else
                keep=true
                echo "Could not restore $ssl_dir/key.pem. Its previous entry is at $stage/previous-key." >&2
            fi
        else
            rm -f -- "$ssl_dir/key.pem" || return 1
            keep=false
        fi
        return 1
    fi
    if [[ $saved == true ]]; then
        rm -f -- "$stage/previous-key" || return 1
        echo "Previous certificate and key saved in $stage"
    fi
    keep=$saved
    echo "Self-signed certificate generated for $DOMAIN"
)

# True when the A record of the given name points at this server.
dns_record_points_here() {
  local record_ip

  [[ -n "${SERVER_IP:-}" ]] || return 1
  record_ip=$(
    dig +short "$1" A 2>/dev/null \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
    | head -n1
  )
  [[ -n "$record_ip" && "$record_ip" == "$SERVER_IP" ]]
}

# Names to put on the certificate: the apex always, www only when the site
# uses it or when its record already points here. A www record hosted
# elsewhere would otherwise fail its challenge and sink the whole issuance.
# The names acme.sh already renews stay (its path is the argument): with one
# less, it replaces a certificate that is still valid by one without it.
certificate_domain_names() {
  local names="-d $DOMAIN" saved name

  saved=$(acme_saved_setting "$(acme_domain_conf "${1:-}")" Le_Alt)
  [[ "$saved" != no ]] || saved=""
  for name in ${saved//,/ }; do
    names="$names -d $name"
  done
  if [[ " $names " != *" www.$DOMAIN "* ]] &&
     { [[ "${USE_WWW:-false}" == "true" ]] || dns_record_points_here "www.$DOMAIN"; }; then
    names="$names -d www.$DOMAIN"
  fi
  printf '%s\n' "$names"
}

# Prints one setting of an acme.sh domain configuration file. acme.sh stores
# each as NAME='value' and wraps the reload command in base64.
acme_saved_setting() {
    local value
    [[ -r "$1" ]] || return 0
    value=$(sed -n "s/^$2='\(.*\)'\$/\1/p" "$1" | tail -n 1)
    if [[ "$value" == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
        value=${value#__ACME_BASE64__START_}
        base64 -d <<< "${value%__ACME_BASE64__END_}" 2>/dev/null
    else
        printf '%s' "$value"
    fi
}

acme_domain_conf() {
    "$1" --info -d "$DOMAIN" --ecc 2>/dev/null | sed -n 's/^DOMAIN_CONF=//p'
}

acme_reload_command() {
    local acme="$1" conf="$2" reload="service nginx force-reload" saved name dest
    local -a repair=()
    saved=$(acme_saved_setting "$conf" Le_ReloadCmd)
    if [[ "$saved" == "$reload"* ]]; then
        # The installer's own command, or one it already joined.
        reload=$saved
    elif [[ -n "$saved" ]]; then
        reload=$reload$' && {\n'"$saved"$'\n}'
    fi
    if [[ -n $saved ]] && ! sh -n <<< "$reload"; then
        printf 'Cannot run the saved acme.sh reload command with sh after the nginx reload:\n%s\n' "$saved" >&2
        for name in Key:--key-file FullChain:--fullchain-file Cert:--cert-file CACert:--ca-file; do
            dest=$(acme_saved_setting "$conf" "Le_Real${name%%:*}Path")
            [[ -z $dest ]] || repair+=("${name#*:}" "$dest")
        done
        repair+=(--reloadcmd 'service nginx force-reload')
        echo "To keep the saved destinations and replace the hook with the nginx reload, run:" >&2
        printf '  %q --install-cert --ecc -d %q%s\n' "$acme" "$DOMAIN" "$(printf ' %q' "${repair[@]}")" >&2
        return 1
    fi
    printf '%s' "$reload"
}

# acme.sh replaces all saved destinations on --install-cert, including
# omitted ones. Preserve the operator's certificate and CA destinations.
ACME_DEPLOY_ARGS=()
ACME_CACHE_DIR=""
acme_deploy_settings() {
    local acme="$1" ssl_dir="$2" reload conf saved name
    conf=$(acme_domain_conf "$acme")
    ACME_CACHE_DIR=${conf%/*}
    reload=$(acme_reload_command "$acme" "$conf") || return $?
    ACME_DEPLOY_ARGS=(--key-file "$ssl_dir/key.pem" --fullchain-file "$ssl_dir/cert.pem" --reloadcmd "$reload")
    for name in Cert:--cert-file CACert:--ca-file; do
        saved=$(acme_saved_setting "$conf" "Le_Real${name%%:*}Path")
        [[ -z "$saved" ]] || ACME_DEPLOY_ARGS+=("${name#*:}" "$saved")
    done
    for name in Key:key.pem FullChain:cert.pem; do
        saved=$(acme_saved_setting "$conf" "Le_Real${name%%:*}Path")
        if [[ -n "$saved" && "$saved" != "$ssl_dir/${name#*:}" ]]; then
            printf 'Deploying to %s replaces %s in the acme.sh settings, which hold one destination of this kind per certificate.\n' \
                "$ssl_dir/${name#*:}" "$saved" >&2
        fi
    done
}

check_acme_certificate() {
    local acme="$1" status="$2" ssl_dir="$3" info current expected="" conf key chain key_pub cert_pub dest source linked=0 i
    local -a copies=() dests=()
    info=$("$acme" --info -d "$DOMAIN" --ecc) || return 1
    conf=$(sed -n 's/^DOMAIN_CONF=//p' <<< "$info")
    if [[ "$conf" != /* ]]; then
        echo "Cannot locate the cached acme.sh certificate and key for $DOMAIN" >&2
        return 1
    fi
    key="${conf%/*}/$DOMAIN.key"
    chain="${conf%/*}/fullchain.cer"
    if ! key_pub=$(openssl pkey -in "$key" -passin pass: -pubout) ||
       ! cert_pub=$(openssl x509 -in "$chain" -pubkey -noout) || [[ "$key_pub" != "$cert_pub" ]]; then
        printf 'Cannot verify a matching public key in %s and %s. Repair the cached pair before deployment.\n' "$key" "$chain" >&2
        return 1
    fi
    # acme.sh deploys with "cat source > destination": a destination that is
    # one of its own cached files, through a link, is emptied before it is read.
    dests=("$ssl_dir/key.pem" "$ssl_dir/cert.pem")
    for ((i = 0; i < ${#ACME_DEPLOY_ARGS[@]}; i += 2)); do
        case "${ACME_DEPLOY_ARGS[i]}" in
            --cert-file|--ca-file) dests+=("${ACME_DEPLOY_ARGS[i + 1]}") ;;
        esac
    done
    for dest in "${dests[@]}"; do
        for source in "$key" "$chain" "${conf%/*}/$DOMAIN.cer" "${conf%/*}/ca.cer"; do
            [[ "$dest" -ef "$source" ]] || continue
            if ((linked == 0)); then
                echo "acme.sh would overwrite its own cached files while deploying the certificate of $DOMAIN, and can empty them:" >&2
            fi
            linked=1
            printf '%s is the same file as %s\n' "$dest" "$source" >&2
            copies+=("$(printf '  cp --remove-destination %q %q' "$source" "$dest")")
        done
    done
    if ((linked)); then
        echo "The certificate was not deployed. Replace each link with a copy, then run the installer again:" >&2
        printf '%s\n' "${copies[@]}" >&2
        return 1
    fi
    if ((status == 2)); then
        echo "Certificate still valid, reusing it"
        case "${SSL_PROVIDER:-}" in
            zerossl) expected="https://acme.$SSL_PROVIDER.com/v2/DV90" ;;
            letsencrypt) expected="https://acme-v02.api.$SSL_PROVIDER.org/directory" ;;
        esac
        if [[ -n "$expected" ]]; then
            current=$(sed -n 's/^Le_API=//p' <<< "$info")
            if [[ "$current" != "$expected" ]]; then
                printf 'The certificate is valid. Its renewal authority is %s. To switch to %s, run:\n' \
                    "${current:-unknown}" "$SSL_PROVIDER" >&2
                printf '  %q --renew -d %q --ecc --server %q --force &&\n' "$acme" "$DOMAIN" "$SSL_PROVIDER" >&2
                printf '  %q --install-cert --ecc -d %q%s\n' "$acme" "$DOMAIN" "$(printf ' %q' "${ACME_DEPLOY_ARGS[@]}")" >&2
            fi
        fi
    fi
}

# Prints what the pair already in place is worth when no new certificate
# comes: "public" when this system trusts it for the site, "private" for one
# another authority signed (a Cloudflare origin certificate). Fails when
# there is none, it is self-signed, expired or for another host, or the key
# is not its own.
usable_site_certificate() {
    local ssl_dir="$1" host="${URL:-$DOMAIN}" key_pub cert_pub names
    [[ -s "$ssl_dir/cert.pem" && -s "$ssl_dir/key.pem" ]] || return 1
    openssl x509 -in "$ssl_dir/cert.pem" -noout -checkend 0 >/dev/null 2>&1 || return 1
    openssl x509 -in "$ssl_dir/cert.pem" -noout -checkhost "$host" 2>/dev/null | grep -q 'does match' || return 1
    names=$(openssl x509 -in "$ssl_dir/cert.pem" -noout -subject -issuer) || return 1
    names=${names//subject=/}
    [[ "${names%%$'\n'*}" != "${names#*issuer=}" ]] || return 1
    key_pub=$(openssl pkey -in "$ssl_dir/key.pem" -passin pass: -pubout 2>/dev/null) &&
        cert_pub=$(openssl x509 -in "$ssl_dir/cert.pem" -pubkey -noout) &&
        [[ -n "$key_pub" && "$key_pub" == "$cert_pub" ]] || return 1
    if openssl verify -untrusted "$ssl_dir/cert.pem" "$ssl_dir/cert.pem" >/dev/null 2>&1; then
        echo public
    else
        echo private
    fi
}

# The certificate the site serves once install_acme.sh has run: "public" when
# the CA issued it and acme.sh installed it, "selfsigned" otherwise, asked for
# or fallen back to, or what usable_site_certificate says of the one kept
# because no new one came. configure_kvs_servers_tls sets the storage servers'
# TLS check from it, not from the SSL_PROVIDER that was asked for.
CERTIFICATE_MODE=""

# Issues the certificate with acme.sh (given as the first argument, the issue
# options after it) and installs it. When that fails, a certificate already in
# place that browsers accept stays; otherwise it falls back to a self-signed
# one and says so loudly: the site then works over HTTPS only for clients that
# accept any certificate. acme.sh's own cron installs a certificate only at a
# renewal, and only once an --install-cert has recorded where it goes, so
# the warning gives the commands to run, one after the other.
issue_site_certificate() {
    local acme="$1"
    local ssl_dir="${KVS_NGINX_DIR:-/etc/nginx}/ssl/$DOMAIN" status=0 kept
    shift

    acme_deploy_settings "$acme" "$ssl_dir" || return $?
    "$acme" "$@" || status=$?
    if ((status == 0 || status == 2)); then
        check_acme_certificate "$acme" "$status" "$ssl_dir" || return 1
        if "$acme" --install-cert --ecc -d "$DOMAIN" "${ACME_DEPLOY_ARGS[@]}"; then
            CERTIFICATE_MODE=public
            echo "SSL certificate installed"
            return 0
        fi
        # A kept destination or reload command is not the site's: its
        # failure never replaces the pair nginx serves with a self-signed one.
        if [[ "${ACME_DEPLOY_ARGS[*]}" != "--key-file $ssl_dir/key.pem --fullchain-file $ssl_dir/cert.pem --reloadcmd service nginx force-reload" ]]; then
            kept=$(printf ' %q' "${ACME_DEPLOY_ARGS[@]:4}")
            local i option dest
            local -a repair=()
            for ((i = 0; i < ${#ACME_DEPLOY_ARGS[@]}; i += 2)); do
                option=${ACME_DEPLOY_ARGS[i]}
                dest=${ACME_DEPLOY_ARGS[i+1]}
                if [[ $option == --cert-file || $option == --ca-file ]] && [[ ! -d $(dirname -- "$dest") ]]; then
                    continue
                fi
                repair+=("$option" "$dest")
            done
            if ((${#repair[@]} < ${#ACME_DEPLOY_ARGS[@]})); then
                echo "To remove the destinations whose directories are missing and deploy the certificate, run:" >&2
                printf '  %q --install-cert --ecc -d %q%s\n' "$acme" "$DOMAIN" "$(printf ' %q' "${repair[@]}")" >&2
            fi
            if cmp -s -- "$ACME_CACHE_DIR/$DOMAIN.key" "$ssl_dir/key.pem" &&
               cmp -s -- "$ACME_CACHE_DIR/fullchain.cer" "$ssl_dir/cert.pem"; then
                # acme.sh does not say which part failed: nginx itself must reload.
                if ! service nginx force-reload; then
                    if ((status == 2)); then
                        echo "Could not deploy the still-valid certificate for $DOMAIN" >&2
                    else
                        echo "Could not deploy the certificate for $DOMAIN: the nginx reload failed" >&2
                    fi
                    return 1
                fi
                CERTIFICATE_MODE=public
                echo "${red}WARNING: the certificate of $DOMAIN is in place for nginx, but acme.sh reported a failure. Check the destinations and the reload command kept from its settings:${normal}$kept" >&2
                return 0
            fi
            echo "Could not deploy the certificate of $DOMAIN: nginx keeps the pair it had. Check the destinations and the reload command kept from the acme.sh settings:$kept" >&2
            return 1
        fi
        if ((status == 2)); then
            echo "Could not deploy the still-valid certificate for $DOMAIN" >&2
            return 1
        fi
    fi

    if CERTIFICATE_MODE=$(usable_site_certificate "$ssl_dir"); then
        kept=$(openssl x509 -in "$ssl_dir/cert.pem" -noout -enddate)
    else
        kept=""
        generate_selfsigned_cert || return $?
        CERTIFICATE_MODE=selfsigned
    fi
    {
      if [[ -n "$kept" ]]; then
        echo "${red}WARNING: no new ${SSL_PROVIDER} certificate for ${DOMAIN}: the site keeps the one it had,${normal}"
        echo "${red}valid until ${kept#*=}. The commands below put a new one in place.${normal}"
      else
        echo "${red}WARNING: no ${SSL_PROVIDER} certificate for ${DOMAIN}: the site now uses a self-signed${normal}"
        echo "${red}certificate, which browsers refuse. The commands below put the real one in place;${normal}"
        echo "${red}acme.sh's own cron may not do it before a renewal, if ever.${normal}"
      fi
      echo "Check that the domain points at this server and that port 80 is reachable, then run these commands one after the other:"
      # ZeroSSL issues nothing to an account without an email.
      if [[ "$SSL_PROVIDER" == "zerossl" && -z "${EMAIL:-}" ]]; then
        echo "  $acme --register-account -m <your email> --server zerossl"
      fi
      echo "  $acme $*"
      echo "  $acme --install-cert --ecc -d $DOMAIN$(printf ' %q' "${ACME_DEPLOY_ARGS[@]}")"
      if [[ "$SSL_PROVIDER" == "zerossl" && -z "${EMAIL:-}" ]]; then
        echo "ZeroSSL needs an email for the account: put yours in place of <your email>."
      fi
      echo "The --issue command exits with status 2 when the certificate is already issued and still valid: run the --install-cert command all the same."
      [[ "$CERTIFICATE_MODE" == public ]] ||
        echo "Local KVS storage servers skip the TLS check until then. Turn it back on for those servers in the KVS admin panel once the certificate is in place."
    } >&2
}

# Turn the site vhost on in place of the challenge server, once nginx
# accepts the result: a vhost it rejects goes back to .disabled with the
# challenge server, and nginx keeps running, where a restart would stop it.
enable_site_vhost() {
    local conf_dir="${KVS_NGINX_DIR:-/etc/nginx}/conf.d"
    local site="$conf_dir/$DOMAIN.conf"

    if [[ -e "$site" && ! -e "$site.disabled" ]]; then
        # The nginx step turned it on already, over an installed site.
        if ! nginx -t -q; then
            echo "${red}ERROR: nginx rejects its configuration and was not restarted; it keeps running with the previous one${normal}" >&2
            return 1
        fi
        service nginx restart
        return
    fi
    mv -f -- "$site.disabled" "$site" || return $?
    if [[ -e "$conf_dir/sslgen.conf" ]]; then
        mv -f -- "$conf_dir/sslgen.conf" "$conf_dir/sslgen.conf.off" || return $?
    fi
    if ! nginx -t -q; then
        mv -f -- "$site" "$site.disabled"
        if [[ -e "$conf_dir/sslgen.conf.off" ]]; then
            mv -f -- "$conf_dir/sslgen.conf.off" "$conf_dir/sslgen.conf"
        fi
        echo "${red}ERROR: nginx rejects the configuration of $DOMAIN; it stays in $site.disabled and nginx was not restarted${normal}" >&2
        return 1
    fi
    rm -f -- "$conf_dir/sslgen.conf.off"
    service nginx restart
}

function install_acme.sh() {
    # Self-signed: skip acme.sh entirely
    if [[ "$SSL_PROVIDER" == "selfsigned" ]]; then
        generate_selfsigned_cert || return $?
        CERTIFICATE_MODE=selfsigned
        enable_site_vhost
        return
    fi

    mkdir -p "${KVS_NGINX_DIR:-/etc/nginx}/ssl/$DOMAIN" || return $?

    # Ensure ports 80 and 443 are open for validation
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null 2>&1
        ufw allow 443/tcp >/dev/null 2>&1
    fi

    cd /root || exit
    # A whole script tells a complete clone: one stopped by a full disk leaves
    # its directory, without the script or with a part of it, and every later
    # run then ended on a self-signed certificate.
    if [[ ! -s acme.sh/acme.sh ]] || ! sh -n acme.sh/acme.sh 2>/dev/null; then
        if [[ -e acme.sh ]]; then
            mv -- acme.sh "$(mktemp -d acme.sh.incomplete.XXXXXX)/" || return 1
        fi
        if ! git clone https://github.com/acmesh-official/acme.sh.git; then
            echo "${red}Could not download acme.sh${normal}" >&2
            return 1
        fi
    fi
    cd ./acme.sh || exit
    local -a server_args=()
    case "$SSL_PROVIDER" in
        letsencrypt|zerossl) server_args=(--server "$SSL_PROVIDER") ;;
    esac
    ./acme.sh --install -m "$EMAIL" "${server_args[@]}"
    mkdir -p /var/www/_letsencrypt && chown www-data /var/www/_letsencrypt
    service nginx restart

    # Build acme.sh command based on provider. The clone above is the current
    # acme.sh, which refuses an ec-256 key without --force since 3.1.8; every
    # version takes ec-384. A certificate that is still valid is kept as it is.
    ACME_ARGS="--issue $(certificate_domain_names /root/.acme.sh/acme.sh) -w /var/www/_letsencrypt --keylength ec-384"

    # shellcheck disable=SC2086  # Intentional word splitting for multiple flags
    issue_site_certificate /root/.acme.sh/acme.sh $ACME_ARGS "${server_args[@]}" || return $?

    enable_site_vhost
}

# fpm_pool_sized_by_owner <pool file>: true when its process counts are not
# the ones a run of this installer derives from a number of children. The
# copy in <pool file>.bak tells a first run, whose stock counts are not
# the owner's.
fpm_pool_sized_by_owner() {
  local pool="$1" max start min spare name
  local -a counts=()

  [[ -e "$pool.bak" ]] && ! cmp -s -- "$pool" "$pool.bak" || return 1
  for name in max_children start_servers min_spare_servers max_spare_servers; do
    counts+=("$(sed -n "s/^[[:space:]]*pm\.${name}[[:space:]]*=[[:space:]]*\([1-9][0-9]\{0,5\}\)[[:space:]]*\$/\1/p" "$pool" | tail -n 1)")
  done
  max=${counts[0]} start=${counts[1]} min=${counts[2]} spare=${counts[3]}
  [[ -n "$max" && -n "$start" && -n "$min" && -n "$spare" ]] || return 0
  ((start != (max / 4 < 2 ? 2 : max / 4) || min != (start / 2 < 1 ? 1 : start / 2) || spare != start * 2))
}

configure_dynamic_php_fpm() {
  # Retrieve the total memory in KB and convert it to MB
  total_memory_kb=$(grep MemTotal /proc/meminfo | awk '{print $2}')
  total_memory_mb=$((total_memory_kb / 1024))

  # Use half of the total memory for PHP-FPM
  allocated_memory_mb=$((total_memory_mb / 2))

  # Average memory per PHP script (adjust as needed)
  average_memory_per_script=64

  # Calculate FPM settings
  max_children=$((allocated_memory_mb / average_memory_per_script))
  # Ensure minimum values to prevent errors
  [ $max_children -lt 5 ] && max_children=5
  start_servers=$((max_children / 4))
  [ $start_servers -lt 2 ] && start_servers=2
  min_spare_servers=$((start_servers / 2))
  [ $min_spare_servers -lt 1 ] && min_spare_servers=1
  max_spare_servers=$((start_servers * 2))
  [ $max_spare_servers -lt $start_servers ] && max_spare_servers=$((start_servers + 1))

  # Path to PHP-FPM configuration file for www pool
  php_fpm_conf="${KVS_PHP_INI_DIR:-/etc/php}/$PHP/fpm/pool.d/www.conf"

  if fpm_pool_sized_by_owner "$php_fpm_conf"; then
    echo "${yellow}The process counts of $php_fpm_conf were set by hand and stay; the ones computed for this server are $max_children, $start_servers, $min_spare_servers and $max_spare_servers.${normal}"
    systemctl restart php"$PHP"-fpm
    return
  fi

  # Back up the file as it was before the installer first changed it, and
  # only then: a re-run ("Restart the installation") would otherwise replace
  # that copy with the file the first run already changed.
  [[ -e "${php_fpm_conf}.bak" ]] || cp "$php_fpm_conf" "${php_fpm_conf}.bak"

  # Update PHP-FPM configuration with new calculated values
  sed -i -e "s/pm.max_children =.*/pm.max_children = $max_children/" \
    -e "s/pm.start_servers =.*/pm.start_servers = $start_servers/" \
    -e "s/pm.min_spare_servers =.*/pm.min_spare_servers = $min_spare_servers/" \
    -e "s/pm.max_spare_servers =.*/pm.max_spare_servers = $max_spare_servers/" "$php_fpm_conf"

  # Restart PHP-FPM to apply changes
  systemctl restart php"$PHP"-fpm

  # Optionally, display the new settings for confirmation/debugging purposes
  # echo "PHP-FPM has been configured with the following settings:"
  # echo "Max Children: $max_children"
  # echo "Start Servers: $start_servers"
  # echo "Min Spare Servers: $min_spare_servers"
  # echo "Max Spare Servers: $max_spare_servers"
}

read_crontab() {
  local user="$1"
  local error_file
  local output
  local status

  error_file=$(mktemp) || return $?
  if [[ "$user" == root ]]; then
    output=$(LC_ALL=C crontab -l 2>"$error_file")
  else
    output=$(LC_ALL=C crontab -u "$user" -l 2>"$error_file")
  fi
  status=$?

  if ((status == 0)); then
    rm -f "$error_file"
    printf '%s\n' "$output"
    return 0
  fi

  if ((status == 1)) && grep -Fq "no crontab for ${user}" "$error_file"; then
    rm -f "$error_file"
    return 0
  fi

  cat "$error_file" >&2
  rm -f "$error_file"
  return "$status"
}

# Render the updater separately so a migration does not start PHP jobs early.
# Only the updater's own lines go: a job the owner wrote between the markers,
# or anywhere after one whose end marker is gone, stays.
with_yt_dlp_cronjob() {
  local current="$1" bin_dir helper
  bin_dir=$(yt_dlp_bin_dir) || return 1
  helper="$bin_dir/kvs-update-yt-dlp"
  # Single-quote the path for /bin/sh. Escape percent outside the quotes
  # so both cron and a shell running the command directly treat it literally.
  helper=${helper//\'/\'\\\'\'}
  helper=${helper//%/\'\\%\'}
  awk '
    $0 == "# BEGIN KVS YT-DLP UPDATE" { block = 1; next }
    $0 == "# END KVS YT-DLP UPDATE" { block = 0; next }
    block && /^[^#].*kvs-update-yt-dlp/ { block = 0; next }
    $0 == "#yt-dlp Automatic Update" { next }
    /^0 0 [*] [*] [*] / && index($0, "yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp") { next }
    { print }
  ' <<< "$current" || return 1
  printf '%s\n' "# BEGIN KVS YT-DLP UPDATE" \
    "0 0 * * * '$helper' > /dev/null 2>&1" "# END KVS YT-DLP UPDATE"
}

insert_cronjob() {
  local original_root_crontab
  local original_www_data_crontab
  local new_root_crontab
  local new_www_data_crontab
  local rollback_status
  local status

  echo "* Installing cron jobs..."

  original_root_crontab=$(read_crontab root) || return $?
  original_www_data_crontab=$(read_crontab www-data) || return $?

  # Keep the privileged binary updater in root's crontab, but remove every
  # historical KVS PHP job, regardless of domain. Those jobs are migrated to
  # www-data below before root's crontab is changed. The markers around them
  # go too, not what the owner wrote there: one missing end marker would
  # take every job after it.
  new_root_crontab=$(printf '%s\n' "$original_root_crontab" | awk '
    function kvs_domain(line, offset, remainder, suffix, tail, domain) {
      if (line ~ /^[[:space:]]*#/) return ""
      if (match(line, /cd[[:space:]]+\/var\/www\//) == 0) return ""
      offset = RSTART + RLENGTH
      remainder = substr(line, offset)
      suffix = index(remainder, "/admin/include")
      if (suffix <= 1) return ""
      domain = substr(remainder, 1, suffix - 1)
      if (domain !~ /^[A-Za-z0-9.-]+$/) return ""
      tail = substr(remainder, suffix)
      if (tail !~ /^\/admin\/include[[:space:]]+&&[[:space:]]+\/usr\/bin\/php[0-9.]*[[:space:]]+cron\.php([[:space:]]|$)/) return ""
      return tolower(domain)
    }

    $0 == "#KVS" || $0 ~ /^# (BEGIN|END) KVS CRON(: |$)/ { next }
    kvs_domain($0) != "" { next }
    { print }
  ')

  # Normalize and merge KVS jobs by domain. Existing www-data entries take
  # precedence over migrated root entries. The current domain's entry gets the
  # PHP version selected by this installation and keeps its schedule and its
  # output; without one, it is written.
  new_www_data_crontab=$({
    printf '%s\n' "$original_www_data_crontab"
    printf '%s\n' '__KVS_ROOT_CRONTAB__'
    printf '%s\n' "$original_root_crontab"
  } | awk \
    -v current_domain="${DOMAIN,,}" \
    -v current_dir="/var/www/$DOMAIN/admin/include " \
    -v current_php="/usr/bin/php$PHP cron.php" \
    -v current_job="* * * * * cd /var/www/$DOMAIN/admin/include && /usr/bin/php$PHP cron.php > /dev/null 2>&1" '
    function kvs_domain(line, offset, remainder, suffix, tail, domain) {
      if (line ~ /^[[:space:]]*#/) return ""
      if (match(line, /cd[[:space:]]+\/var\/www\//) == 0) return ""
      offset = RSTART + RLENGTH
      remainder = substr(line, offset)
      suffix = index(remainder, "/admin/include")
      if (suffix <= 1) return ""
      domain = substr(remainder, 1, suffix - 1)
      if (domain !~ /^[A-Za-z0-9.-]+$/) return ""
      tail = substr(remainder, suffix)
      if (tail !~ /^\/admin\/include[[:space:]]+&&[[:space:]]+\/usr\/bin\/php[0-9.]*[[:space:]]+cron\.php([[:space:]]|$)/) return ""
      return tolower(domain)
    }

    $0 == "__KVS_ROOT_CRONTAB__" { root_source = 1; next }
    {
      domain = kvs_domain($0)
      if (root_source) {
        if (domain != "" && domain != current_domain &&
            !(domain in seen) && !(domain in root_jobs)) {
          root_jobs[domain] = $0
          root_order[++root_count] = domain
        }
        next
      }

      if ($0 == "#KVS" || $0 == "# BEGIN KVS CRON" || $0 == "# END KVS CRON" ||
          $0 ~ /^# BEGIN KVS CRON: / || $0 ~ /^# END KVS CRON: /) next

      if (domain != "") {
        if (domain == current_domain) {
          if (!current_emitted) {
            print "# BEGIN KVS CRON: " current_domain
            if (index($0, current_dir)) sub(/\/usr\/bin\/php[0-9.]*[[:space:]]+cron\.php/, current_php)
            else $0 = current_job
            print
            print "# END KVS CRON: " current_domain
            current_emitted = 1
          }
        } else if (!(domain in seen)) {
            seen[domain] = 1
            print "# BEGIN KVS CRON: " domain
            print $0
            print "# END KVS CRON: " domain
        }
        next
      }

      print
    }

    END {
      for (i = 1; i <= root_count; i++) {
        domain = root_order[i]
        print "# BEGIN KVS CRON: " domain
        print root_jobs[domain]
        print "# END KVS CRON: " domain
      }
      if (!current_emitted) {
        print "# BEGIN KVS CRON: " current_domain
        print current_job
        print "# END KVS CRON: " current_domain
      }
    }
  ')

  new_root_crontab=$(with_yt_dlp_cronjob "$new_root_crontab") || return 1

  # Install the unprivileged jobs first. If updating root fails, restore the
  # previous www-data snapshot so the migration is not left half-applied.
  printf '%s\n' "$new_www_data_crontab" | crontab -u www-data -
  status=$?
  [ "$status" -eq 0 ] || return "$status"

  printf '%s\n' "$new_root_crontab" | crontab -
  status=$?
  if ((status != 0)); then
    printf '%s\n' "$original_www_data_crontab" | crontab -u www-data - \
      >/dev/null 2>&1
    rollback_status=$?
    if ((rollback_status != 0)); then
      echo "ERROR: Failed to restore www-data crontab after root crontab update failure" >&2
      echo "Restore the saved crontab state manually before retrying." >&2
      return "$rollback_status"
    fi
    return "$status"
  fi

  echo "* Cron jobs installed!"
}

# KVS decides how local files are served from its own "Server type" system
# setting. The seeded row says "other", which streams every video through PHP
# instead of the internal nginx locations of the site configuration, and caps
# uploads below the limits configured for PHP and nginx above. Mirrors the
# Docker init step (70-system-settings.sh) for the standalone install.
# The table prefix of the installed site, as KVS wrote it in setup.php
# (ktvs_ for every archive KVS ships). It lands inside SQL, so only
# identifier characters pass; anything else falls back to ktvs_.
kvs_tables_prefix() {
  local setup="${KVS_PATH:-/var/www/$DOMAIN}/admin/include/setup.php"
  local pattern prefix

  pattern="s/^[[:space:]]*\\\$config\\[[[:space:]]*['\"]tables_prefix['\"][[:space:]]*\\][[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\\1/p"
  prefix=$(sed -n -E "$pattern" "$setup" 2>/dev/null | head -n 1)
  if [[ ! "$prefix" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]{1,32}$ ]]; then
    if LC_ALL=C.UTF-8 expr + "$prefix" : '[[:alnum:]_]\{1,32\}$' >/dev/null; then
      echo "WARNING: keeping non-ASCII TABLES_PREFIX '$prefix' only because this site already uses it. To migrate, rename the database tables and update tables_prefix in setup.php and TABLES_PREFIX in .env together." >&2
    elif LC_ALL=C grep -aq '[^[:print:]]' <<< "$prefix"; then
        echo "ERROR: cannot use table prefix '$prefix'. Check the installed tables, setup.php and .env together." >&2
        return 1
    else
      prefix=ktvs_
    fi
  fi
  printf '%s\n' "$prefix"
}

configure_kvs_system_settings() {
  local db="${1:-$DOMAIN}"
  local server_type
  local prefix

  prefix=$(kvs_tables_prefix) || return 1
  # The heredoc expands the prefix only: a JSON path such as $.server_type
  # has no variable to expand.
  mariadb "$db" <<EOSQL || return $?
INSERT INTO ${prefix}settings (section, satellite_prefix, value, added_date, version_control)
VALUES (
    'system',
    '',
    JSON_OBJECT(
        'server_type', 'nginx',
        'cpu_priority', '0',
        'timezone', 'UTC',
        'memory_limit_default', 256,
        'memory_limit_admin', 512,
        'memory_limit_background', 1024,
        'file_upload_disk', 'members',
        'file_upload_url', 'admins',
        'default_timeout', 20,
        'download_timeout', 1800,
        'geoip_info', '',
        'geoip_database', '',
        'file_upload_max_size', 2048,
        'file_download_speed_limit', 0,
        'custom_user_agent', '',
        'custom_ip', '',
        'enable_debug_get_file', false,
        'enable_debug_get_image', false
    ),
    NOW(),
    1
)
ON DUPLICATE KEY UPDATE
    value = JSON_SET(
        value,
        '$.server_type', 'nginx'
    ),
    version_control = version_control + 1;
EOSQL
  server_type=$(mariadb -N "$db" -e "SELECT JSON_UNQUOTE(JSON_EXTRACT(value, '$.server_type')) FROM ${prefix}settings WHERE section='system' AND satellite_prefix=''") || return $?
  if [ "$server_type" != "nginx" ]; then
    echo "ERROR: KVS server type reads '${server_type}' after the update, expected nginx" >&2
    return 1
  fi
  echo "KVS server type set to nginx"
}

# Share the optional decimal port (1 through 65535) across all storage origins.
kvs_storage_port_pattern() {
  printf '%s' '(:0*([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?'
}

kvs_local_storage_origin() {
  printf '^https?://(www[.])?%s[.]?%s' "${DOMAIN//./[.]}" "$(kvs_storage_port_pattern)"
}

# The seeded storage servers point at https://www.<domain>/contents/... with
# %PROJECT_PATH% in their paths. Both must follow the installed site, the URL
# the installer chose (with or without www), as the Docker init step
# 40-configure-database.sh does, before the cron gives KVS its first run. The
# TLS check stays off here, the safe default while the certificate is not
# known; configure_kvs_servers_tls turns it on after the certificate step.
configure_kvs_servers() {
  local db="${1:-$DOMAIN}"
  local kvs_path="${KVS_PATH:-/var/www/$DOMAIN}"
  local project_url="https://$URL"
  local matching stale external label host_end local_origin local_host contents_pattern canonical_prefix
  # Every line of the field is one endpoint: rewrite and check each of them.
  local_origin=$(kvs_local_storage_origin)
  local_host=${local_origin#^}
  contents_pattern="(?m)^${local_host}/contents/"
  canonical_prefix="${project_url//./[.]}/contents/"
  local prefix

  prefix=$(kvs_tables_prefix) || return 1
  mariadb "$db" <<EOSQL || return $?
UPDATE ${prefix}admin_servers SET path = REPLACE(path, '%PROJECT_PATH%', '$kvs_path') WHERE path LIKE '%PROJECT_PATH%';
UPDATE ${prefix}admin_conversion_servers SET path = REPLACE(path, '%PROJECT_PATH%', '$kvs_path') WHERE path LIKE '%PROJECT_PATH%';
UPDATE ${prefix}admin_servers
    SET urls = REGEXP_REPLACE(urls, '$contents_pattern', '${project_url}/contents/')
    WHERE urls REGEXP '$contents_pattern';
EOSQL
  matching=$(mariadb -N "$db" -e "SELECT COUNT(*) FROM ${prefix}admin_servers WHERE urls REGEXP '(?m)^${local_host}([/?#]|$)'") || return $?
  stale=$(mariadb -N "$db" -e "SELECT COUNT(*) FROM ${prefix}admin_servers WHERE urls REGEXP '(?m)^(?!${canonical_prefix})${local_host}/contents/'") || return $?
  if [[ ! "$matching" =~ ^[0-9]+$ || "$stale" != 0 ]]; then
    echo "ERROR: KVS storage server URLs do not match ${project_url}/contents/ (matching=${matching}, stale=${stale})" >&2
    return 1
  fi
  if [[ "$matching" == 0 ]]; then
    # With no local rows, count HTTP(S) origins with a hostname or IPv6 literal.
    label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
    host_end="$(kvs_storage_port_pattern)([/?#]|$)"
    external=$(mariadb -N "$db" -e "SELECT COUNT(*) FROM ${prefix}admin_servers
        WHERE urls REGEXP '^https?://${label}([.]${label})*[.]?${host_end}'
           OR (urls REGEXP '^https?://[[][a-fA-F0-9:.]+[]]${host_end}'
               AND IS_IPV6(SUBSTRING_INDEX(SUBSTRING_INDEX(urls, ']', 1), '[', -1)))") || return $?
    if [[ ! "$external" =~ ^[1-9][0-9]*$ ]]; then
      echo "ERROR: No matching local or external KVS storage URLs" >&2
      return 1
    fi
    echo "WARNING: KVS storage uses external hosts. Their URLs and TLS settings are preserved." >&2
  else
    echo "KVS local storage configured for ${project_url}"
  fi
  set_kvs_local_storage_tls "$db" "$prefix" 1
}

set_kvs_local_storage_tls() {
  local db="$1" prefix="$2" ssl_skip="$3" mismatch
  local local_server
  local_server="urls REGEXP '(?m)$(kvs_local_storage_origin)([/?#]|$)'"

  mariadb "$db" <<EOSQL || return $?
UPDATE ${prefix}admin_servers SET streaming_skip_ssl_check = ${ssl_skip} WHERE ${local_server};
EOSQL
  mismatch=$(mariadb -N "$db" -e "SELECT COUNT(*) FROM ${prefix}admin_servers WHERE ${local_server} AND COALESCE(streaming_skip_ssl_check,-1)<>${ssl_skip}") || return $?
  if [[ ! "$mismatch" =~ ^0$ ]]; then
    echo "ERROR: Local KVS storage servers do not follow the TLS setting (streaming_skip_ssl_check=${ssl_skip})" >&2
    return 1
  fi
}

# After the certificate step: the storage servers verify TLS only when the
# site serves a certificate this system trusts, not the self-signed one it was
# asked for or fell back to.
configure_kvs_servers_tls() {
  local db="${1:-$DOMAIN}"
  local ssl_skip prefix

  case "${CERTIFICATE_MODE:-}" in
    public) ssl_skip=0 ;;
    selfsigned|private) ssl_skip=1 ;;
    *)
      echo "ERROR: the storage TLS check follows the certificate step, which has not run" >&2
      return 1
      ;;
  esac
  prefix=$(kvs_tables_prefix) || return 1
  set_kvs_local_storage_tls "$db" "$prefix" "$ssl_skip" || return $?
  echo "Local KVS storage servers: TLS verification $([ "$ssl_skip" -eq 1 ] && echo "left off for the ${CERTIFICATE_MODE/selfsigned/self-signed} certificate" || echo "enabled")"
}

function install_ioncube() {
  if [[ ! "$IONCUBE" =~ (YES) ]]; then
    return 0
  fi

  local work_dir="${IONCUBE_WORK_DIR:-/root}"
  local php_ini_dir="${KVS_PHP_INI_DIR:-/etc/php}"
  local arch loaders archive
  local extract_dir="$work_dir/ioncube"
  local loader="$extract_dir/ioncube_loader_lin_$PHP.so"
  local line="zend_extension=$php_path/ioncube_loader_lin_$PHP.so"
  local status=0 ini conf configured

  # ionCube ships one loader tarball per CPU architecture, named the way the
  # Docker images pick theirs: an aarch64 server must not get the x86-64
  # loaders, which PHP cannot load.
  arch=$(dpkg --print-architecture 2>/dev/null)
  case "$arch" in
    amd64) loaders=x86-64 ;;
    arm64) loaders=aarch64 ;;
    *)
      echo "${red}No ionCube loader is available for the ${arch:-unknown} architecture${normal}" >&2
      return 1
      ;;
  esac
  archive="$work_dir/ioncube_loaders_lin_${loaders}.tar.gz"

  # Each step stops on failure, the download and extraction do not leave a
  # half-installed loader behind, and the shell never moves into a directory
  # that is deleted at the end, so a later step keeps a valid working
  # directory.
  rm -rf "$archive" "$extract_dir"
  if ! curl -fsSL "https://downloads.ioncube.com/loader_downloads/ioncube_loaders_lin_${loaders}.tar.gz" -o "$archive"; then
    echo "${red}Could not download the ionCube loaders${normal}" >&2
    rm -rf "$archive" "$extract_dir"
    return 1
  fi
  if ! tar -xzf "$archive" -C "$work_dir"; then
    echo "${red}Could not extract the ionCube loaders${normal}" >&2
    rm -rf "$archive" "$extract_dir"
    return 1
  fi
  if [ ! -f "$loader" ]; then
    echo "${red}The ionCube loader for PHP $PHP is not in the archive${normal}" >&2
    rm -rf "$archive" "$extract_dir"
    return 1
  fi
  # Under a temporary name first: PHP runs with the loader in place, and a
  # copy over it that a full disk cuts short would stop every PHP start.
  if ! cp "$loader" "$php_path/.ioncube_loader.tmp" ||
    ! mv -f "$php_path/.ioncube_loader.tmp" "$php_path/${loader##*/}"; then
    echo "${red}Could not copy the ionCube loader into $php_path${normal}" >&2
    rm -rf "$archive" "$extract_dir" "$php_path/.ioncube_loader.tmp"
    return 1
  fi

  # Add the loader to the FPM and CLI php.ini only when an active line is not
  # already there, so a re-run does not load it twice (a warning on every PHP
  # start). The line counts in php.ini or in an .ini of the same SAPI's
  # conf.d, with or without spaces around the =; a commented ;zend_extension
  # line does not.
  for ini in "$php_ini_dir/$PHP/fpm/php.ini" "$php_ini_dir/$PHP/cli/php.ini"; do
    if [ ! -f "$ini" ]; then
      echo "${yellow}$ini not found: the ionCube loader is not enabled there${normal}" >&2
      continue
    fi
    configured=false
    for conf in "$ini" "${ini%/php.ini}"/conf.d/*.ini; do
      if [ -f "$conf" ] && grep -Eq '^[[:space:]]*zend_extension[[:space:]]*=.*ioncube' "$conf"; then
        configured=true
        break
      fi
    done
    if ! $configured && ! echo "$line" >> "$ini"; then
      echo "${red}Could not enable the ionCube loader in $ini${normal}" >&2
      rm -rf "$archive" "$extract_dir"
      return 1
    fi
  done

  systemctl restart php"$PHP"-fpm || status=$?
  rm -rf "$archive" "$extract_dir"
  return "$status"
}

function autoUpdate() {
  local apt_conf_dir="${APT_CONF_DIR:-/etc/apt/apt.conf.d}"

  if [[ "$AUTOPACKAGEUPDATE" =~ (YES) ]]; then
    apt_install unattended-upgrades || return $?
    sed -i 's|APT::Periodic::Update-Package-Lists "0";|APT::Periodic::Update-Package-Lists "1";|' "$apt_conf_dir/20auto-upgrades"
    sed -i 's|APT::Periodic::Unattended-Upgrade "0";|APT::Periodic::Unattended-Upgrade "1";|' "$apt_conf_dir/20auto-upgrades"
    # The stock policy only follows the distribution security suite. nginx,
    # PHP and MariaDB come from their upstream repositories, so their
    # security releases have to be allowed too or they never apply.
    cat >"$apt_conf_dir/52kvs-upstream-origins" <<'EOF'
// Written by kvs-install. The web server, PHP and MariaDB come from their
// upstream repositories; without these patterns unattended-upgrades only
// applies the distribution security suite and leaves them unpatched.
Unattended-Upgrade::Origins-Pattern {
        "origin=nginx,codename=${distro_codename}";
        "origin=deb.sury.org,codename=${distro_codename}";
        "origin=LP-PPA-ondrej-php,codename=${distro_codename}";
        "origin=MariaDB,codename=${distro_codename}";
};
EOF
  fi
}

function setupdone() {
  IPV4=$(curl 'https://api.ipify.org')
  IPV6=$(curl 'https://api64.ipify.org')
  echo "${cyan}It done!"
  echo "IPV4 : $IPV4"
  if [[ "$IPV4" == "$IPV6" ]]; then
    echo "${red}IPV6 : None${normal}"
  else
    echo "IPV6 : $IPV6"
  fi
  echo "${cyan}Website: ${green}https://$URL"
  if [[ "$CERTIFICATE_MODE" == "selfsigned" && "$SSL_PROVIDER" != "selfsigned" ]]; then
    echo "${red}The ${SSL_PROVIDER} certificate could not be issued or installed: the site uses a self-signed one for now,${normal}"
    echo "${red}and the local KVS storage servers skip the TLS check until the real one is in place (see the warning of the acme.sh step in /root/kvs-install.log).${normal}"
  fi
  echo "${cyan}phpMyAdmin: ${green}Web access disabled by default"
  echo "${cyan}Database: ${green}$DOMAIN"
  echo "${cyan}User: ${green}$DOMAIN"
  echo "${cyan}Password: ${green}$databasepassword"
  echo "${cyan}You will need to execute ${normal}${on_red}${white}mysql_secure_installation${normal}${cyan} for setting the root password."
  echo "${cyan}IPV6 is not ENABLED on the webserver configuration, KVS doesn't support IPV6 at 100%"
  echo "${cyan}If you wish to analyze the logs later, you can execute the following command : cat /root/kvs-install.log"
  if [[ "$AUTOPACKAGEUPDATE" =~ (YES) ]]; then
    echo "${green}Automatic updates enabled${normal}"
  fi
}

function chooseInstallationType() {
  echo ""

  # Non-Debian: Docker only
  if [[ "$IS_DEBIAN" == false ]]; then
    echo "Docker installation will be used (standalone requires Debian)."
    echo ""
    dockerInstall
    return
  fi

  # Debian: offer choice (skip prompt if already set via headless mode)
  if [[ ! "$INSTALL_TYPE" =~ ^[1-2]$ ]]; then
    echo "Choose installation type:"
    echo "   1) Docker (recommended)"
    echo "   2) Standalone (legacy - will be deprecated)"
    until [[ "$INSTALL_TYPE" =~ ^[1-2]$ ]]; do
      prompt_read -p "Select an option [1-2] : " -e -i 1 INSTALL_TYPE
    done
  fi
  case $INSTALL_TYPE in
  1)
    dockerInstall
    ;;
  2)
    script
    ;;
  esac
}

# kvsctl writes beside docker/: its backups in backups/, its logs and its
# lock in kvsctl/. kvsctl backup and kvsctl restore need no adoption, so a
# stack this installer updates can hold them too, and a new clone has
# neither: they move from the copy it replaces into the new one, as the .env
# and the archive do. A backup is as large as the database, so they are
# renamed, never copied, through a directory beside the installation that
# nothing else removes, <install dir>.kvsctl.XXXXXX, where kvsctl does not
# look: an interrupted update moves them back before it stops, and the next
# run moves back what one stopped outright left there.
KVSCTL_DATA_DIRS=(kvsctl backups)

# set_aside_kvsctl_data <install dir>: moves the directories of kvsctl out
# of the installation and prints the directory that holds them, or nothing
# when there are none. One on another filesystem than that directory (a disk
# mounted there) would be copied: it stops the swap, with the installation
# as it was.
set_aside_kvsctl_data() {
  local install_dir="$1"
  local holding
  local name
  local back
  local -a found=()
  local -a moved=()

  for name in "${KVSCTL_DATA_DIRS[@]}"; do
    if [[ -e "$install_dir/$name" || -L "$install_dir/$name" ]]; then
      found+=("$name")
    fi
  done
  ((${#found[@]} > 0)) || return 0
  holding=$(mktemp -d "${install_dir}.kvsctl.XXXXXX") || return 1
  for name in "${found[@]}"; do
    if [[ "$(stat -c %d -- "$install_dir/$name")" != "$(stat -c %d -- "$holding")" ]]; then
      echo "${red}$install_dir/$name is on another filesystem than $(dirname -- "$install_dir"), so a new clone could only copy it. Move it out of $install_dir, run the installer again, then move it back.${normal}" >&2
      rmdir "$holding"
      return 1
    fi
  done
  for name in "${found[@]}"; do
    if ! mv -- "$install_dir/$name" "$holding/$name"; then
      echo "${red}$install_dir/$name could not be moved aside for the new clone${normal}" >&2
      for back in "${moved[@]}"; do
        mv -T -- "$holding/$back" "$install_dir/$back" ||
          echo "${red}$holding/$back could not go back to $install_dir/$back: move it there${normal}" >&2
      done
      rmdir "$holding" 2>/dev/null
      return 1
    fi
    moved+=("$name")
  done
  printf '%s\n' "$holding"
}

# bring_back_kvsctl_data <holding directory> <install dir>: moves them into
# the new clone, or back into the copy a swap that failed left. One that
# does not move, or that the installation has again, stays where it is,
# named, and the others still go.
bring_back_kvsctl_data() {
  local holding="$1"
  local install_dir="$2"
  local name
  local status=0

  for name in "${KVSCTL_DATA_DIRS[@]}"; do
    [[ -e "$holding/$name" || -L "$holding/$name" ]] || continue
    # An empty directory there goes, as it would under a rename.
    if [[ -d "$install_dir/$name" && ! -L "$install_dir/$name" ]]; then
      rmdir -- "$install_dir/$name" 2>/dev/null
    fi
    if [[ -e "$install_dir/$name" || -L "$install_dir/$name" ]]; then
      echo "${red}$holding/$name could not go back: $install_dir/$name exists again. Keep what you need of both, then remove $holding/$name${normal}" >&2
      status=1
    elif ! mv -T -- "$holding/$name" "$install_dir/$name"; then
      echo "${red}$holding/$name could not go back to $install_dir/$name: move it there${normal}" >&2
      status=1
    fi
  done
  ((status == 0)) || return 1
  rmdir "$holding"
}

# recover_kvsctl_data <install dir>: moves back what an update that did not
# finish left in <install dir>.kvsctl.XXXXXX, into whatever copy stands
# there: the old one, part of it, the new one, or none yet.
recover_kvsctl_data() {
  local install_dir="$1"
  local holding

  for holding in "$install_dir".kvsctl.??????; do
    [[ -d "$holding" && ! -L "$holding" ]] || continue
    # Empty: the update stopped before it set anything aside.
    if rmdir -- "$holding" 2>/dev/null; then
      continue
    fi
    if mkdir -p -- "$install_dir" && bring_back_kvsctl_data "$holding" "$install_dir"; then
      echo "${cyan}Moved the files of kvsctl back into $install_dir from $holding, where an update that did not finish had set them aside${normal}"
    fi
  done
}

# kvsctl_data_left_aside <install dir>: prints the kvsctl/ an update set
# aside beside the installation and did not move back, while the
# installation has none (bring_back_kvsctl_data removes an empty one before
# its move): the lock file the installer or the setup makes there would
# keep it out. Prints nothing otherwise.
kvsctl_data_left_aside() {
  local install_dir="$1"
  local holding

  [[ ! -e "$install_dir/kvsctl" && ! -L "$install_dir/kvsctl" ]] || return 0
  for holding in "$install_dir".kvsctl.??????; do
    [[ -d "$holding" && ! -L "$holding" ]] || continue
    [[ -e "$holding/kvsctl" || -L "$holding/kvsctl" ]] || continue
    printf '%s\n' "$holding/kvsctl"
    return 0
  done
}

# The new clone replaces the installed copy by two renames, so neither ever
# stands there in part: the installed copy goes to
# <install dir>.kvs-install.previous and is retired once the new one is in
# its place.
#
# recover_previous_copy <install dir>: finishes a swap cut short between
# them, a kill -9 or a power cut included. Without a new copy, the installed
# one goes back, with its .env and its archive: the next run would otherwise
# write a new .env, whose passwords the database does not know. Docker, which
# starts the containers again after a power cut, makes empty directories for
# the bind mounts it misses; they are no copy, and anything else found in
# their place is kept beside it, named.
recover_previous_copy() {
  local install_dir="$1"
  local previous="$1.kvs-install.previous"
  local aside

  [[ -d "$previous" && ! -L "$previous" ]] || return 0
  if [[ -d "$install_dir" && ! -e "$install_dir/docker/setup.sh" ]]; then
    find "$install_dir" -depth -type d -empty -delete
    if [[ -e "$install_dir" ]]; then
      if ! aside=$(mktemp -d "$install_dir.incomplete.XXXXXX") || ! mv -T -- "$install_dir" "$aside"; then
        echo "${red}$previous is the installation an update that did not finish had set aside, and $install_dir is in its place. Move $install_dir away, then: mv -T -- $previous $install_dir${normal}" >&2
        return 1
      fi
      echo "${yellow}$install_dir was no complete copy: what it held is in $aside${normal}" >&2
    fi
  fi
  if [[ ! -e "$install_dir" ]]; then
    if ! mv -T -- "$previous" "$install_dir"; then
      echo "${red}The installation an update that did not finish had set aside could not go back: mv -T -- $previous $install_dir${normal}" >&2
      return 1
    fi
    echo "${cyan}Put the installed copy back into $install_dir: an update that did not finish had set it aside${normal}"
    return 0
  fi
  retire_previous_copy "$install_dir"
}

# retire_previous_copy <install dir>: once the new copy is in place, moves
# into it what the previous one holds and the repository does not track, as
# an update by git leaves it there: the additional sites with their
# passwords, a Compose override, the import markers, a GeoIP database, the
# logs. Then the previous copy goes. The index of its own repository tells
# these files; without one (a release archive, a damaged .git) only the
# ignore rules do, and a file they do not name may as well come from an
# older release. Such a file, or one whose place is taken, keeps the previous
# copy beside the new one, named. Nothing is copied, so a run cut short here
# is finished by the next one. A disk mounted in the copy is left alone.
retire_previous_copy() {
  local install_dir="$1"
  local previous="$1.kvs-install.previous"
  # The copy may belong to another user: run no command its git config names.
  local -a list=(git -C "$previous" -c core.fsmonitor=false --work-tree="$previous")
  local -a left=()
  local path kept=0 complete=no

  [[ -d "$previous" ]] || return 0
  if [[ -s "$previous/.git/index" ]] && git -c core.fsmonitor=false --git-dir="$previous/.git" ls-files >/dev/null 2>&1; then
    list+=(--git-dir="$previous/.git" ls-files -z --others)
  else
    list+=(--git-dir="$install_dir/.git" ls-files -z --others --exclude-standard)
    while IFS= read -r -d '' path; do
      left+=("$path")
    done < <("${list[@]}" 2>/dev/null)
    list+=(--ignored)
  fi
  # An empty record says the list is whole.
  while IFS= read -r -d '' path; do
    if [[ -z "$path" ]]; then
      complete=yes
      continue
    fi
    path=${path%/}
    if [[ -d "$install_dir/$path" && ! -L "$install_dir/$path" ]]; then
      rmdir -- "$install_dir/$path" 2>/dev/null
    fi
    if [[ -e "$install_dir/$path" || -L "$install_dir/$path" ]]; then
      # The new copy got these two before it took its place.
      [[ "$path" == docker/.env || "$path" == docker/kvs-archive ]] || left+=("$path")
    elif mkdir -p -- "$(dirname -- "$install_dir/$path")" && mv -T -- "$previous/$path" "$install_dir/$path"; then
      kept=$((kept + 1))
    else
      left+=("$path")
    fi
  done < <("${list[@]}" --directory 2>/dev/null && printf '\0')
  if ((kept > 0)); then
    echo "${cyan}Kept in the new copy the files the setup and you had added to the previous one${normal}"
  fi
  restart_shared_caddy "$install_dir"
  if [[ $complete == yes ]] && ((${#left[@]} == 0)); then
    rm -rf --one-file-system -- "$previous" && return 0
  fi
  if path=$(mktemp -d "$install_dir.previous.XXXXXX") && mv -T -- "$previous" "$path"; then
    previous=$path
  fi
  echo "${yellow}The previous copy stays in $previous: take what you need from it, then remove it.${normal}" >&2
  if ((${#left[@]} > 0)); then
    echo "${yellow}These files were not moved into the new copy:${normal}" >&2
    printf '  %s\n' "${left[@]:0:20}" >&2
    ((${#left[@]} <= 20)) || echo "  and $((${#left[@]} - 20)) more" >&2
  fi
  return 0
}

# restart_shared_caddy <install dir>: a running container keeps the directory
# it was started with. The one the shared Caddy of multi-site mode reads its
# routes from is empty once they moved into the new copy, and the next reload
# would drop every site: a restart mounts the new one.
restart_shared_caddy() {
  local routes="$1/docker/multi-site/caddy/sites"
  local mounted

  # shellcheck disable=SC2016  # A Docker template, not a shell expansion.
  mounted=$(docker inspect --format '{{if .State.Running}}{{range .Mounts}}{{if eq .Destination "/etc/caddy/sites"}}{{.Source}}{{end}}{{end}}{{end}}' \
    kvs-caddy 2>/dev/null) || return 0
  [[ -n "$mounted" && "$mounted" -ef "$routes" ]] || return 0
  docker restart kvs-caddy >/dev/null ||
    echo "${yellow}The shared Caddy still reads the routes of the replaced copy: run docker restart kvs-caddy${normal}" >&2
}

# recover_user_data <install dir> <backup dir>: puts back the .env and the
# archive an interrupted swap would leave the installation without. Their
# backup is under /tmp unless KVS_BACKUP_DIR names another place, which a
# reboot can empty and the next run does not know: that run would write a
# new .env. What the copy that stands there
# lacks goes back into it, where the next run backs it up again; the backup
# stays, named.
recover_user_data() {
  local install_dir="$1"
  local backup_dir="$2"
  local saved
  local target
  local -a back=()

  [[ -n "$backup_dir" && -d "$backup_dir" ]] || return 0
  for saved in "$backup_dir/.env" "$backup_dir"/kvs-archive/*; do
    [[ -e "$saved" || -L "$saved" ]] || continue
    target="$install_dir/docker/${saved#"$backup_dir"/}"
    [[ ! -e "$target" && ! -L "$target" ]] || continue
    if mkdir -p -- "${target%/*}" && cp -R -- "$saved" "$target"; then
      back+=("${saved#"$backup_dir"/}")
    else
      echo "${red}$saved could not go back to $target: copy it there before you run the installer again${normal}" >&2
    fi
  done
  if ((${#back[@]} > 0)); then
    echo "${cyan}Put back into $install_dir/docker what the update had saved in $backup_dir: ${back[*]}${normal}"
  fi
  echo "${yellow}User data also remains in $backup_dir${normal}"
}

# swap_interrupted <install dir> <backup dir> <status>, the trap of the
# swap: the installed copy when no new one replaced it, what was set aside,
# and the .env and the archive the installation lost, go back before the
# installer stops, and a second signal does not cut that short.
swap_interrupted() {
  trap '' INT HUP TERM
  recover_previous_copy "$1"
  recover_kvsctl_data "$1"
  recover_user_data "$1" "$2"
  exit "$3"
}

# swap_kvs_install <install dir> <staging>: replaces the installation with
# the new clone, the files of kvsctl moved across. A rename that fails
# leaves the installed copy whole.
swap_kvs_install() {
  local install_dir="$1"
  local staging="$2"
  local previous="$1.kvs-install.previous"
  local holding

  if ! holding=$(set_aside_kvsctl_data "$install_dir"); then
    rm -rf "$staging"
    return 1
  fi
  if [[ -e "$install_dir" ]] && ! mv -T -- "$install_dir" "$previous"; then
    [[ -z "$holding" ]] || bring_back_kvsctl_data "$holding" "$install_dir" || :
    rm -rf "$staging"
    return 1
  fi
  if ! mv -T -- "$staging" "$install_dir"; then
    recover_previous_copy "$install_dir"
    [[ -z "$holding" ]] || bring_back_kvsctl_data "$holding" "$install_dir" || :
    rm -rf "$staging"
    return 1
  fi
  # The new copy is in place: what kvsctl wrote and cannot go back into it
  # is named. The update goes on beside backups/, which nothing it runs
  # needs; it stops before the setup when kvsctl/ stayed aside, since the
  # lock the setup makes there would keep it out (dockerInstall).
  if [[ -n "$holding" ]] && bring_back_kvsctl_data "$holding" "$install_dir"; then
    echo "${cyan}Kept the files of kvsctl in the new copy${normal}"
  fi
  retire_previous_copy "$install_dir"
  return 0
}

# branch_to_install <install dir> <remote>: prints the branch KVS_INSTALL_BRANCH
# names, or else the one the copy is on, which a pull would have followed: a
# run that does not repeat the variable must not move a site to other files.
# It is main when the copy has none or when the remote does not have it, a
# branch merged and deleted since.
branch_to_install() {
  local branch="${KVS_INSTALL_BRANCH:-}"
  local status=0

  if [[ -z "$branch" ]]; then
    branch=$(git --git-dir="$1/.git" symbolic-ref --quiet --short HEAD 2>/dev/null)
    if [[ -n "$branch" && "$branch" != main ]]; then
      git -C "$1" ls-remote --exit-code --heads "$2" "refs/heads/$branch" >/dev/null || status=$?
      ((status != 2)) || branch=main
    fi
  fi
  printf '%s\n' "${branch:-main}"
}

# Clone the repository next to the installation directory and swap it in
# only once the clone succeeded. A failed pull followed by a failed clone
# (GitHub unreachable) must leave the Compose files of a running site in
# place instead of deleting the directory first. The branch is the one of
# the copy it replaces (branch_to_install). The .env and the archive saved in
# the backup directory, when one is given, go into the new copy before it
# replaces the old one: a new copy never stands without them.
# shellcheck disable=SC2064  # Each trap holds the paths of this run, quoted.
clone_kvs_install() {
  local install_dir="$1"
  local backup_dir="${2:-}"
  local staging="${install_dir}.clone"
  local repository=https://github.com/MaximeMichaud/KVS-install.git
  local branch
  local quoted
  local status

  rm -rf "$staging" || return $?
  branch=$(branch_to_install "$install_dir" "$repository")
  git clone --branch "$branch" "$repository" "$staging"
  status=$?
  if ((status != 0)); then
    rm -rf "$staging"
    return "$status"
  fi
  if [[ -n "$backup_dir" ]] && ! restore_user_data "$staging" "$backup_dir"; then
    rm -rf "$staging"
    return 1
  fi
  # From the set-aside of the files of kvsctl until they are back, an
  # interrupt, a closed terminal or a kill moves them back first, and puts
  # back the .env and the archive the installation lost. SIGPIPE is ignored
  # meanwhile: a closed terminal or a kill of the whole process group ends
  # the tee of the log too, and the report of the command the signal stopped
  # would otherwise end the installer before its trap runs.
  printf -v quoted '%q %q' "$install_dir" "$backup_dir"
  trap "swap_interrupted $quoted 130" INT
  trap "swap_interrupted $quoted 129" HUP
  trap "swap_interrupted $quoted 143" TERM
  trap '' PIPE
  swap_kvs_install "$install_dir" "$staging"
  status=$?
  trap - INT HUP TERM PIPE
  return "$status"
}

# Bring an installed copy to the latest commit of its branch, or of the
# branch KVS_INSTALL_BRANCH names: a change tried before it is merged.
update_kvs_install() {
  local branch="${KVS_INSTALL_BRANCH:-}"

  if [[ -z "$branch" ]]; then
    git pull
    return $?
  fi
  git fetch origin "$branch" || return $?
  git checkout "$branch" || return $?
  git pull --ff-only origin "$branch"
}

# A pull fails when the history of the branch was rewritten upstream or a
# local edit is in the way. Put the copy on the branch as the repository
# has it instead of cloning it again: the files git does not track stay
# (the .env, the archive, the import markers and nginx rules kept for the
# next pass, a staged dump, the DH parameters, a Compose override, the
# logs) without a move. Local edits of tracked files go, as with a new
# clone; they are named first, and so is the commit the copy was on when the
# branch does not hold it: edits committed there can still be read from it.
reset_kvs_install() {
  local branch
  local -a edited

  # The pull may have stopped in a rebase (pull.rebase), off the branch.
  git rebase --abort >/dev/null 2>&1 || true
  branch=$(branch_to_install "$PWD" origin)
  git fetch origin "$branch" || return $?
  mapfile -t edited < <(git diff --name-only HEAD 2>/dev/null)
  if ((${#edited[@]} > 0)); then
    echo "${yellow}Local changes to these files are replaced by the repository version:${normal}"
    printf '  %s\n' "${edited[@]}"
  fi
  if ! git merge-base --is-ancestor HEAD FETCH_HEAD; then
    echo "${yellow}The copy was at commit $(git rev-parse HEAD), which the repository version does not hold. An edit you committed there is replaced too: git -C $PWD log $(git rev-parse --short FETCH_HEAD)..$(git rev-parse --short HEAD)${normal}"
  fi
  git checkout --force -B "$branch" FETCH_HEAD
}

# kvsctl keeps its state in <install dir>/kvsctl/state.json from the moment
# it adopts an installation, which it then upgrades from releases: their
# files replace those under docker/ and conf/, and their images are pinned
# by docker-compose.release.yml and .env. The update below would put the
# files of the branch back while the release images stay pinned. Such an
# installation is refused before anything changes. Either file marks it,
# the test kvsctl_manages_stack of docker/setup.sh makes too. A stack kvsctl
# only backed up or restored has neither: it is updated, and a new clone
# keeps what kvsctl wrote there (set_aside_kvsctl_data).
refuse_kvsctl_managed_install() {
  local install_dir="$1"
  local marker

  for marker in "$install_dir/kvsctl/state.json" "$install_dir/docker/docker-compose.release.yml"; do
    [[ -e "$marker" ]] || continue
    echo "${red}kvsctl manages the installation in $install_dir ($marker); this installer does not update it.${normal}" >&2
    echo "Upgrade it with: kvsctl upgrade" >&2
    return 1
  done
  return 0
}

# kvsctl changes an installation under its lock, <install dir>/kvsctl/lock,
# kvsctl backup and kvsctl restore included, and a run of it that did not
# finish leaves kvsctl/journal.json, from which kvsctl recover finishes or
# undoes that run. The update would change the files under it, and the
# setup the containers. Both are refused before anything moves. When
# recover cannot finish a run, it leaves the run to be finished by hand and
# the journal to be removed: the refusal says so, or the installer and
# recover would each send the operator to the other.
# refuse_during_kvsctl_run <install dir> [hold]: with hold, the installer
# then holds that lock shared until it ends, on a descriptor of its own: a
# kvsctl run takes it exclusive, so one started meanwhile is refused (exit
# 6) instead of changing the installation beside the update and the setup,
# while kvsctl status, which reads it shared, still answers. The setup it
# runs holds it too. The lock file is made the way kvsctl makes it when the
# installation has none; a directory that is not there yet holds no
# installation, so nothing is made or held there. Without hold, the lock is
# only probed and nothing is made: the first check comes before the files
# of kvsctl an interrupted update set aside are moved back, and a kvsctl
# directory made there would keep them out. For the same reason, a hold
# that would make the lock file is refused while a kvsctl/ set aside could
# not be moved back and the installation has none of its own. docker/setup.sh
# and docker/reconfigure.sh do the same.
refuse_during_kvsctl_run() {
  local install_dir="$1"
  local mode="${2:-probe}"
  local lock="$1/kvsctl/lock"
  local status=0
  local aside
  local move

  if [[ "$mode" == hold && -d "$install_dir" && ! -e "$lock" ]]; then
    # A kvsctl/ recover_kvsctl_data could not move back (its mv failed)
    # goes back only while the installation has none: the lock made here
    # would keep it out.
    aside=$(kvsctl_data_left_aside "$install_dir")
    if [[ -n "$aside" ]]; then
      printf -v move 'mv -T -- %q %q' "$aside" "$install_dir/kvsctl"
      echo "${red}$aside holds the files of kvsctl an earlier update set aside, and they could not go back to $install_dir/kvsctl: the lock this installer makes there would keep them out. Move them back yourself: $move. Then run the installer again. Nothing was changed.${normal}" >&2
      return 1
    fi
    if ! { [ -d "$install_dir/kvsctl" ] || mkdir -m 0750 "$install_dir/kvsctl"; } || ! (umask 077 && : >>"$lock"); then
      echo "${red}Could not create $lock, the lock kvsctl and this installer share. Nothing was changed.${normal}" >&2
      return 1
    fi
  fi
  # A shared lock is refused exactly while a kvsctl run holds its own.
  if [[ -e "$lock" ]]; then
    if [[ "$mode" == hold ]]; then
      if ! exec {KVSCTL_LOCK_FD}<"$lock"; then
        echo "${red}Could not open $lock, the lock kvsctl and this installer share. Nothing was changed.${normal}" >&2
        return 1
      fi
      flock --shared --nonblock "$KVSCTL_LOCK_FD" || status=$?
    else
      flock --shared --nonblock "$lock" true || status=$?
    fi
    if ((status == 1)); then
      echo "${red}kvsctl is running on the installation in $install_dir (it holds $lock): wait until it is done; 'kvsctl status' shows what it does. Nothing was changed.${normal}" >&2
      return 1
    elif ((status != 0)); then
      echo "${red}Could not tell whether kvsctl is running: flock $lock failed with status $status. Nothing was changed.${normal}" >&2
      return 1
    fi
  fi
  if [[ -e "$install_dir/kvsctl/journal.json" ]]; then
    echo "${red}An interrupted kvsctl run left $install_dir/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes this installer, remove that file, then run the installer again. Nothing was changed.${normal}" >&2
    return 1
  fi
  return 0
}

# user_data_backup_dir: prints where the .env and the archive are saved while
# the copy is cloned again: KVS_BACKUP_DIR when it is set, taken from the
# directory the installer was started in, or a new directory under /tmp.
user_data_backup_dir() {
  if [[ -n "${KVS_BACKUP_DIR:-}" ]]; then
    (cd "$STARTED_IN" 2>/dev/null; realpath -m -- "$KVS_BACKUP_DIR")
  else
    mktemp -d /tmp/kvs-backup.XXXXXX
  fi
}

# A directory KVS_BACKUP_DIR names may exist and hold other files: its mode
# stays, and only what is saved here is ever replaced or removed in it. An
# archive a run that failed had saved there gives way to the installed one.
backup_user_data() {
  local install_dir="$1"
  local backup_dir="$2"

  if [[ ! -f "$install_dir/docker/.env" ]] && [[ ! -d "$install_dir/docker/kvs-archive" ]]; then
    return 0
  fi

  if [[ ! -d "$backup_dir" ]]; then
    mkdir -p "$backup_dir" || return $?
    chmod 700 "$backup_dir" || return $?
  fi
  if [[ -f "$install_dir/docker/.env" ]]; then
    cp "$install_dir/docker/.env" "$backup_dir/" || return $?
    chmod 600 "$backup_dir/.env" || return $?
  fi
  if [[ -d "$install_dir/docker/kvs-archive" ]]; then
    if [[ -n "$(ls -A "$install_dir/docker/kvs-archive")" ]]; then
      rm -rf "$backup_dir/kvs-archive" || return $?
    fi
    cp -R "$install_dir/docker/kvs-archive" "$backup_dir/" || return $?
  fi
  echo "${cyan}Backed up .env and kvs-archive${normal}"
}

# restore_user_data <copy> <backup dir>: puts the .env and the archive saved
# in <backup dir> into the docker directory of <copy>, the new clone before
# it replaces the installation. The backup stays until it has.
restore_user_data() {
  local install_dir="$1"
  local backup_dir="$2"

  [[ -d "$backup_dir" ]] || return 0
  if [[ ! -d "$install_dir/docker" ]]; then
    echo "${red}Cannot restore user data: $install_dir/docker does not exist${normal}" >&2
    return 1
  fi

  if [[ -f "$backup_dir/.env" ]]; then
    cp "$backup_dir/.env" "$install_dir/docker/" || return $?
  fi
  if [[ -d "$backup_dir/kvs-archive" ]]; then
    cp -R "$backup_dir/kvs-archive" "$install_dir/docker/" || return $?
  fi
}

# drop_user_data_backup <backup dir>: once the new copy that holds them is
# in place, the saved .env and archive go, named only when there were any.
drop_user_data_backup() {
  local backup_dir="$1"

  [[ -d "$backup_dir" ]] || return 0
  if [[ -e "$backup_dir/.env" || -e "$backup_dir/kvs-archive" ]]; then
    echo "${green}Restored .env and kvs-archive${normal}"
  fi
  rm -rf "$backup_dir/.env" "$backup_dir/kvs-archive" || return $?
  rmdir "$backup_dir" 2>/dev/null || true
}

# A minimal Debian or Ubuntu ships neither git, which the clone below needs,
# nor unzip, which the setup preflight requires. Install what is missing
# before the clone instead of stopping on "git: command not found".
ensure_docker_prerequisites() {
  local -a missing=()
  local cmd

  for cmd in git unzip; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if ((${#missing[@]} == 0)); then
    return 0
  fi
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "${red}Missing commands: ${missing[*]}. Install them and run the installer again.${normal}" >&2
    return 1
  fi
  echo "Installing ${missing[*]}..."
  apt_get update -qq && apt_install -qq "${missing[@]}"
}

# An import source named in the environment: the setup then takes the
# site's version, its encoding and its nginx rewrites from the site
# itself, and needs no KVS archive.
import_source_given() {
  [[ -n "${IMPORT_REMOTE_HOST:-}${IMPORT_ARCHIVE:-}${IMPORT_SITE_DIR:-}" ]] ||
    [[ "${IMPORT_CHOICE:-}" =~ ^[2-4]$ ]]
}

# Without an archive, an attended run may be an import: the setup's own
# questions then choose the source.
import_wanted_instead_of_archive() {
  local answer

  read -rp "Import an existing KVS site instead (no archive needed)? [y/N]: " answer
  [[ "$answer" =~ ^[Yy]$ ]]
}

# Check the destination before creating locks or recovering a previous swap.
validate_install_contents() (
  local dir="$1" entry
  local hint="Choose a new or empty directory, or the directory of an existing KVS installation."

  if [[ -d "$dir/.git" || -f "$dir/.git" ]]; then
    for entry in kvs-install.sh docker/setup.sh; do
      [[ -f "$dir/$entry" ]] && continue
      echo "ERROR: $dir contains .git but is missing the KVS installer file $entry. $hint" >&2
      return 1
    done
    return 0
  fi

  if [[ ! -r $dir || ! -x $dir ]]; then
    echo "ERROR: cannot inspect the contents of $dir. $hint" >&2
    return 1
  fi
  unset GLOBIGNORE
  set +f
  shopt -u nocasematch
  shopt -s dotglob nullglob
  for entry in "$dir"/*; do
    case ${entry##*/} in
      .github | .gitignore | .hadolint.yaml | .markdownlint.yaml | .pre-commit-config.yaml | .secrets.baseline | \
        LICENSE | README.md | cli | cliff.toml | conf | docker | docs | kvs-export.sh | kvs-install.sh | renovate.json | tests) ;;
      backups | kvsctl | logs) ;; # Runtime data at the installation root.
      *)
        echo "ERROR: $dir contains an unexpected entry: ${entry##*/}. $hint" >&2
        return 1
        ;;
    esac
  done
)

function dockerInstall() {
  local INSTALL_DIR
  local lock status=0 install_on_mount=no

  echo ""
  echo "${cyan}=== Docker Installation ===${normal}"

  INSTALL_DIR=$(realpath -m -- "${KVS_INSTALL_DIR:-/opt/kvs}") || return 1
  if [[ $INSTALL_DIR == / || ( ( -e $INSTALL_DIR || -L $INSTALL_DIR ) && ! -d $INSTALL_DIR ) ]]; then
    echo "ERROR: $INSTALL_DIR must be a directory below the filesystem root." >&2
    return 1
  fi
  if [[ -d "$INSTALL_DIR" ]]; then
    validate_install_contents "$INSTALL_DIR" || return 1
    local mount_status=0
    mountpoint -q -- "$INSTALL_DIR" || mount_status=$?
    case $mount_status in
      0)
        if [[ ! -e "$INSTALL_DIR/.git" ]]; then
          echo "ERROR: $INSTALL_DIR is a mount point. Set KVS_INSTALL_DIR to a directory below the mount so the installer can replace it." >&2
          return 1
        fi
        install_on_mount=yes
        ;;
      32) ;; # util-linux: the directory is not a mount point.
      *)
        echo "ERROR: could not check whether $INSTALL_DIR is a mount point (mountpoint status $mount_status)." >&2
        return 1
        ;;
    esac
  fi
  refuse_during_kvsctl_run "$INSTALL_DIR" || return $?
  lock="$INSTALL_DIR.kvs-install.lock"
  mkdir -p -- "$(dirname -- "$lock")" || return 1
  (umask 077 && : >>"$lock") || return 1
  {
    # The clone replaces INSTALL_DIR, so keep this inode beside it.
    flock --exclusive --nonblock 8 || status=$?
    if ((status == 1)); then
      echo "ERROR: another kvs-install.sh run is changing $INSTALL_DIR (it holds $lock): wait until it is done." >&2
      return 1
    elif ((status != 0)); then
      echo "ERROR: could not lock $INSTALL_DIR.kvs-install.lock (flock status $status)." >&2
      return 1
    fi
    # Bash keeps the lock for the function call and closes it on exec in
    # its children, including helpers that outlive Git or Docker setup.
    docker_install_locked "$INSTALL_DIR" "$install_on_mount" 8<&-
  } 8<>"$lock"
}

docker_install_locked() {
  local INSTALL_DIR="$1" install_on_mount="$2"
  local BACKUP_DIR STARTED_IN=$PWD
  local clone_status
  local staged_archive="" archive_domain saved_domain
  local kvsctl_aside
  local kvsctl_move

  # What an earlier update set aside and did not move back comes back
  # first, where kvsctl looks for it, whatever this run does next. The
  # journal of a kvsctl run may be among it.
  recover_previous_copy "$INSTALL_DIR" || return $?
  recover_kvsctl_data "$INSTALL_DIR"
  refuse_during_kvsctl_run "$INSTALL_DIR" hold || return $?
  refuse_kvsctl_managed_install "$INSTALL_DIR" || return $?

  # Check if Docker is installed
  if ! command -v docker &> /dev/null; then
    echo "Docker is not installed. Installing Docker..."
    # The script of get.docker.com runs apt-get itself and stops on a busy
    # lock, so the lock a fresh host's unattended-upgrades holds is waited
    # for here first (apt_get). The script stops on a distribution it does
    # not support or on a package error, and when get.docker.com is out of
    # reach sh has nothing to run and succeeds: the docker command, not
    # the pipeline, says whether Docker is there.
    if command -v apt-get &> /dev/null; then
      apt_get update -qq || true
    fi
    curl -fsSL https://get.docker.com | sh
    if ! command -v docker &> /dev/null; then
      echo "${red}Docker was not installed: see the output of its installation script above.${normal}"
      echo "Install Docker Engine with its Compose plugin (https://docs.docker.com/engine/install/), then run this script again."
      return 1
    fi
    systemctl enable docker
    systemctl start docker
    echo "${green}Docker installed successfully${normal}"
  else
    echo "${green}Docker is already installed${normal}"
  fi

  # Check if Docker Compose is available
  if ! docker compose version &> /dev/null; then
    echo "${red}Docker Compose plugin not found. Please install it.${normal}"
    exit 1
  fi
  echo "${green}Docker Compose is available${normal}"

  ensure_docker_prerequisites || return $?

  # Clone or update KVS-install repo
  if [[ -e "$INSTALL_DIR/.git" ]]; then
    echo "Updating existing installation${KVS_INSTALL_BRANCH:+ (branch $KVS_INSTALL_BRANCH)}..."
    if cd "$INSTALL_DIR" && update_kvs_install; then
      echo "${green}Updated successfully${normal}"
    elif cd "$INSTALL_DIR" && reset_kvs_install; then
      echo "${green}Updated to the repository version of the branch; the files the setup created are kept${normal}"
    elif [[ $install_on_mount == yes ]]; then
      echo "ERROR: Git could not update $INSTALL_DIR in place, and a new clone cannot replace it because it is a mount point. Repair the checkout there, or set KVS_INSTALL_DIR to a directory below the mount." >&2
      return 1
    else
      echo "${red}Git pull failed, re-cloning...${normal}"
      BACKUP_DIR=$(user_data_backup_dir) || return $?
      backup_user_data "$INSTALL_DIR" "$BACKUP_DIR" || return $?
      cd "$(dirname -- "$INSTALL_DIR")" || return $?
      clone_kvs_install "$INSTALL_DIR" "$BACKUP_DIR"
      clone_status=$?
      if ((clone_status != 0)); then
        echo "${red}No new copy was installed; the installed copy in $INSTALL_DIR is left untouched${normal}" >&2
        [[ -d "$BACKUP_DIR" ]] && echo "${yellow}User data also remains in $BACKUP_DIR${normal}" >&2
        return "$clone_status"
      fi
      drop_user_data_backup "$BACKUP_DIR" || return $?
    fi
  else
    # Directory doesn't exist or is not a git repo
    BACKUP_DIR=$(user_data_backup_dir) || return $?
    backup_user_data "$INSTALL_DIR" "$BACKUP_DIR" || return $?
    echo "Cloning KVS-install${KVS_INSTALL_BRANCH:+ (branch $KVS_INSTALL_BRANCH)}..."
    clone_kvs_install "$INSTALL_DIR" "$BACKUP_DIR"
    clone_status=$?
    if ((clone_status != 0)); then
      [[ -d "$BACKUP_DIR" ]] && echo "${yellow}No new copy was installed; user data remains in $BACKUP_DIR${normal}" >&2
      return "$clone_status"
    fi
    drop_user_data_backup "$BACKUP_DIR" || return $?
  fi

  # A kvsctl/ the swap could not move into the new copy (its mv failed)
  # stays aside, and the lock the setup makes in the copy would keep it
  # out: the installer stops before the setup and names the move.
  kvsctl_aside=$(kvsctl_data_left_aside "$INSTALL_DIR")
  if [[ -n "$kvsctl_aside" ]]; then
    printf -v kvsctl_move 'mv -T -- %q %q' "$kvsctl_aside" "$INSTALL_DIR/kvsctl"
    echo "${red}The new copy is in place in $INSTALL_DIR, but $kvsctl_aside, the files of kvsctl this update set aside, could not go back to $INSTALL_DIR/kvsctl, and the lock the setup makes there would keep them out. Move them back yourself: $kvsctl_move. Then run the installer again; the setup has not run.${normal}" >&2
    return 1
  fi

  cd "$INSTALL_DIR/docker" || { echo "${red}Failed to enter docker directory${normal}"; exit 1; }

  # Check for KVS archive in /root or current docker directory
  echo ""
  echo "Checking for KVS archive..."
  mkdir -p kvs-archive

  # First check if archive already exists in kvs-archive. It is preferred over
  # /root, so a broken one (cut short by an older installer, or uploaded there
  # by hand) would fail every run in the init container: check it here.
  saved_domain=$(saved_site_domain ./.env)
  if ls kvs-archive/KVS_*.zip 1>/dev/null 2>&1; then
    if [[ -f ./init/lib/kvs-archive.sh ]]; then
      # shellcheck source=/dev/null
      source ./init/lib/kvs-archive.sh || return 1
      staged_archive=$(select_kvs_archive kvs-archive "${DOMAIN:-$saved_domain}") || return 1
    else
      # An older checkout has no shared selector.
      staged_archive=$(find_kvs_archive kvs-archive) || return 1
    fi
    if [[ -z "$staged_archive" ]]; then
      echo "No regular KVS archive found in $INSTALL_DIR/docker/kvs-archive/" >&2
      return 1
    fi
    if ! archive_is_valid "$staged_archive"; then
      echo "${red}$INSTALL_DIR/docker/$staged_archive is not a complete zip archive (unzip cannot read it).${normal}" >&2
      echo "${red}Remove it and run the installer again; an archive in /root is then staged in its place.${normal}" >&2
      return 1
    fi
    echo "${green}KVS archive found in kvs-archive/${normal}"
  # Then check /root
  elif ls /root/KVS_*.zip 1>/dev/null 2>&1; then
    echo "Found KVS archive in /root, copying to kvs-archive/..."
    staged_archive=$(copy_complete_archive /root kvs-archive) || {
      echo "${red}The KVS archive in /root is incomplete or could not be copied${normal}" >&2
      return 1
    }
    echo "${green}KVS archive copied${normal}"
  elif import_source_given; then
    echo "No KVS archive found; none is needed to import an existing site (its version, its encoding and its nginx rewrites come from the site)"
  elif [[ "${HEADLESS:-}" != "y" ]] && import_wanted_instead_of_archive; then
    echo "The setup asks where the site comes from"
  else
    echo "${red}No KVS archive found${normal}"
    echo "Please upload your KVS_X.X.X_[domain.tld].zip file to /root"
    staged_archive=$(copy_complete_archive /root kvs-archive) || {
      echo "${red}The KVS archive in /root is incomplete or could not be copied${normal}" >&2
      return 1
    }
    echo "${green}KVS archive copied${normal}"
  fi

  # Extract the domain from the archive file name (KVS_X.X.X_[domain].zip).
  archive_domain=$(archive_domain_from_name "${staged_archive##*/}")

  # Setup .env file
  if [ ! -f .env ]; then
    cp .env.example .env
    echo "${green}Created .env from .env.example${normal}"
  fi
  chmod 600 .env

  # An explicit DOMAIN from the environment wins: setup.sh applies it through
  # KVS_DOMAIN_OVERRIDE and saves it itself. Neither it nor the domain of the
  # archive name is written into .env here: setup.sh compares the domain it
  # is given with the one .env holds to notice a change (a site imported
  # again under a new name, whose completed import and prefix belong to the
  # old one), and would find none. A DOMAIN that fails the check here still
  # goes to setup.sh as it is, which checks it too.
  #
  # The archive name only seeds the domain of a site whose .env saves none
  # yet, and reaches setup.sh the same way. A KVS package also runs under
  # the subdomains of the domain it is licensed for, so the name is not
  # always the site's domain: a domain .env already saves is kept, and a
  # different archive name is a warning that says how to switch. A name that
  # is renamed, bracket-less or invalid is a warning, not a failure, so it
  # never aborts an install whose domain is otherwise known.
  if [[ -n "${DOMAIN:-}" ]]; then
    if validate_kvs_domain "$DOMAIN"; then
      DOMAIN=$(LC_ALL=C; printf '%s' "${DOMAIN,,}")
      if [[ -n "$archive_domain" && "$DOMAIN" != "$archive_domain" ]]; then
        echo "${yellow}Archive name domain '$archive_domain' differs from DOMAIN='$DOMAIN'; keeping DOMAIN${normal}" >&2
      fi
      export DOMAIN
      echo "Domain: ${green}${DOMAIN}${normal}"
    fi
  elif [[ -n "$saved_domain" ]]; then
    if [[ -n "$archive_domain" && "$archive_domain" != "$saved_domain" ]] && validate_kvs_domain "$archive_domain"; then
      echo "${yellow}The archive name is for $archive_domain; keeping $saved_domain, the domain saved in .env. Run again with DOMAIN=$archive_domain to switch to it.${normal}" >&2
    fi
    echo "Domain: ${green}${saved_domain}${normal}"
  elif [[ -n "$archive_domain" ]] && validate_kvs_domain "$archive_domain"; then
    export DOMAIN="$archive_domain"
    echo "Domain set to: ${green}$archive_domain${normal}"
  elif [[ -n "$archive_domain" ]]; then
    echo "${yellow}Archive name domain '$archive_domain' is not a valid domain; setup will ask or use .env${normal}" >&2
  fi

  # Email, SSL provider, and password prompts are handled by setup.sh

  # Run Docker setup (pass any flags like --dev). It is told where its
  # output is kept, which it says when it shows the admin password.
  chmod +x setup.sh
  KVS_INSTALL_LOG="$RUNTIME_LOG_FILE" ./setup.sh "${SETUP_ARGS[@]}"
}

# Keep the configured spelling for menu lookups, without trailing slashes.
# dockerInstall resolves its physical target before locking or changing it.
function resolve_install_dir() {
  local install_dir="${KVS_INSTALL_DIR:-/opt/kvs}"
  while [[ $install_dir == ?*/ ]]; do
    install_dir=${install_dir%/}
  done
  printf '%s\n' "$install_dir"
}

# A Docker installation keeps its Compose project under that directory. Menu
# option 2 runs the native install_KVS, which re-owns /var/www away from the
# container user, loosens the site's setup_db.php and rewrites its setup.php
# paths: on a Docker host it silently breaks the running stack. Detect that
# layout so the menu can refuse and point at the Docker multi-site tool, and
# print the docker directory found.
#
# A later run that does not repeat the KVS_INSTALL_DIR given at install time
# looks at the default directory only, so the stack's containers are asked
# too: Compose labels each one with the directory it was started from, the
# docker directory itself or a site under its multi-site/sites.
function docker_install_dir() {
  local docker_dir working_dir
  docker_dir="$(resolve_install_dir)/docker"
  if [[ -f "$docker_dir/docker-compose.yml" ]]; then
    printf '%s\n' "$docker_dir"
    return 0
  fi
  command -v docker >/dev/null 2>&1 || return 1
  while IFS= read -r working_dir; do
    [[ $working_dir == */multi-site/sites/* ]] && working_dir=${working_dir%%/multi-site/sites/*}
    if [[ -n $working_dir && -f $working_dir/setup.sh && -f $working_dir/multi-site/site-manager.sh ]]; then
      printf '%s\n' "$working_dir"
      return 0
    fi
  done < <(docker ps -a --filter label=com.docker.compose.project.working_dir \
    --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null)
  return 1
}

function manageMenu() {
  # Skip menu display if already set via headless mode
  if [[ ! "$MENU_OPTION" =~ ^[1-5]$ ]]; then
    clear
    echo "Welcome to KVS-install !"
    echo "https://github.com/MaximeMichaud/KVS-install"
    echo ""
    echo "It seems that the Script has already been used in the past."
    echo ""
    echo "What do you want to do ?"
    echo "   1) Restart the installation"
    echo "   2) Add another KVS website (work in progress, not working)"
    echo "   3) Update phpMyAdmin"
    echo "   4) Update the Script"
    echo "   5) Quit"
    until [[ "$MENU_OPTION" =~ ^[1-5]$ ]]; do
      prompt_read -p "Select an option [1-5] : " MENU_OPTION
    done
  fi
  case $MENU_OPTION in
  1)
    chooseInstallationType
    ;;
  2)
    local docker_dir
    if docker_dir=$(docker_install_dir); then
      echo "${red}This host runs KVS with Docker.${normal}"
      echo "Adding a site with the native installer would re-own the web root,"
      echo "loosen the database password file and rewrite the running site's paths."
      echo "Add a Docker site with the multi-site tool instead:"
      echo "  $docker_dir/multi-site/site-manager.sh add <domain>"
      exit 1
    fi
    whatisdomain || return $?
    install_KVS
    ;;
  3)
    updatephpMyAdmin
    ;;
  4)
    update
    ;;
  5)
    exit 0
    ;;
  esac
}

# The update of the menu: the copy that runs is replaced in place once a
# complete script arrived, then run again; a failed download leaves it as
# it is. It used to download into the current directory, whatever copy was
# running, and run what was there even when curl brought nothing. A run
# through a pipe has no file to replace: the download then lands in the
# current directory. The script comes from the branch KVS_INSTALL_BRANCH
# names, like the files it installs. KVS_INSTALL_SELF names the copy for the
# tests.
function update() {
  local script temp

  script=${KVS_INSTALL_SELF:-$(readlink -f -- "${BASH_SOURCE[0]}" 2> /dev/null)}
  [[ -n "$script" && -f "$script" ]] || script="$PWD/kvs-install.sh"
  if ! temp=$(mktemp "${script}.XXXXXX"); then
    echo "${red}Cannot write next to $script; the copy is unchanged.${normal}" >&2
    return 1
  fi
  if ! curl -fsSL "https://raw.githubusercontent.com/MaximeMichaud/KVS-install/${KVS_INSTALL_BRANCH:-main}/kvs-install.sh" -o "$temp"; then
    rm -f "$temp"
    echo "${red}The update could not be downloaded; the copy at $script is unchanged.${normal}" >&2
    return 1
  fi
  if ! bash -n "$temp" 2> /dev/null; then
    rm -f "$temp"
    echo "${red}The downloaded file is not a complete script; the copy at $script is unchanged.${normal}" >&2
    return 1
  fi
  if ! chmod +x "$temp" || ! mv -f "$temp" "$script"; then
    rm -f "$temp"
    echo "${red}The update could not replace $script.${normal}" >&2
    return 1
  fi
  echo ""
  echo "Update Done."
  # A headless run asked for the update alone, with MENU_OPTION=4 in its
  # environment: the new copy would inherit it and update again, without
  # end. It ends here.
  if [[ "${HEADLESS:-}" == "y" ]]; then
    return 0
  fi
  # The new copy runs with the arguments of this run and in this process,
  # so it keeps writing to the log through the tee of this run. It starts
  # at its menu: a MENU_OPTION=4 of the environment would update again.
  unset MENU_OPTION
  export KVS_INSTALL_LOG_PID=$BASHPID
  exec bash "$script" "${INSTALLER_ARGS[@]}"
}

# Publish the cookie key only after its owner and permissions are set.
write_phpmyadmin_config() {
  local dir="$1" secret tmp
  secret=$(openssl rand -base64 22) || return $?
  [[ -n "$secret" ]] || return 1
  tmp=$(mktemp "$dir/.config.inc.php.XXXXXX") || return $?
  if sed -f - "$dir/config.sample.inc.php" >"$tmp" <<<"s|cfg\['blowfish_secret'\] = ''|cfg['blowfish_secret'] = '$secret'|" &&
      grep -Fq -f - "$tmp" <<<"cfg['blowfish_secret'] = '$secret'" &&
      chown root:www-data "$tmp" && chmod 640 "$tmp" &&
      mv -fT "$tmp" "$dir/config.inc.php"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

function updatephpMyAdmin() {
    local install_dir="${1:-$PHPMYADMIN_INSTALL_DIR}"
    local download_page="${2:-$PHPMYADMIN_DOWNLOAD_PAGE}"
    local install_parent
    local work_dir
    local new_dir
    local old_dir
    local archive
    local download_page_content
    local phpmyadmin_url
    local install_metadata
    local install_mode
    local install_uid
    local install_gid
    local status
    local old_moved=false backup
    local config="$install_dir/config.inc.php"
    local keep_config=false
    local install_root link_path link_target link_hops=0

    install_parent=$(dirname "$install_dir") || return $?
    mkdir -p "$install_parent" || return $?
    # An update stopped between its two renames left no installation, and the
    # settings in the one it had set aside, still beside the new files.
    if [[ ! -e "$install_dir" && ! -L "$install_dir" ]]; then
      for work_dir in "$install_dir".previous.??????; do
        [[ -d "$work_dir/new" && -d "$work_dir/old" ]] || continue
        mv -T -- "$work_dir/old" "$install_dir" || return $?
        rm -rf -- "$work_dir"
        echo "Put back the phpMyAdmin installation an update that did not finish had set aside"
        break
      done
    fi
    if [[ -e "$install_dir" || -L "$install_dir" ]]; then
      if [[ ! -d "$install_dir" ]]; then
        echo "phpMyAdmin update failed: installation path is not a directory" >&2
        return 1
      fi
      install_metadata=$(stat -Lc '%a %u %g' "$install_dir") || return $?
      read -r install_mode install_uid install_gid <<< "$install_metadata"
      # Nonempty local settings are kept, as the installation keeps them. An
      # empty regular file is generated again; anything else is not a
      # configuration this update can carry over.
      if [[ -f "$config" && -s "$config" ]]; then
        keep_config=true
        # A link that passes through the tree about to be replaced would
        # dangle afterwards: follow it hop by hop before any download.
        install_root=$(realpath -e -- "$install_dir") || return $?
        link_path="$install_root/config.inc.php"
        while [[ -L "$link_path" ]]; do
          link_target=$(readlink -- "$link_path") || return $?
          [[ "$link_target" == /* ]] || link_target="${link_path%/*}/$link_target"
          link_path=$(realpath -ms -- "$link_target") || return $?
          if ((++link_hops > 40)) || [[ "$link_path" == "$install_root"/* ]]; then
            link_path="$install_root/inside"
            break
          fi
        done
        if [[ "$link_path" == "$install_root/inside" || ( -L "$config" && "$(realpath -e -- "$config")" == "$install_root"/* ) ]]; then
          echo "phpMyAdmin update failed: $config is a link into the installation itself. Replace it with a regular file holding your settings, then retry." >&2
          return 1
        fi
      elif [[ -L "$config" || ( -e "$config" && ! -f "$config" ) ]]; then
        echo "phpMyAdmin update failed: check the configuration at $config" >&2
        return 1
      fi
    else
      install_metadata=$(stat -Lc '%u %g' "$install_parent") || return $?
      read -r install_uid install_gid <<< "$install_metadata"
      install_mode=755
    fi

    work_dir=$(mktemp -d "${install_dir}.previous.XXXXXX") || return $?
    new_dir="$work_dir/new"
    old_dir="$work_dir/old"
    backup="$old_dir"
    archive="$work_dir/phpmyadmin.tar.gz"

    download_page_content=$(curl -fsSL "$download_page")
    status=$?
    if ((status != 0)); then
      echo "phpMyAdmin update failed: cannot fetch the download page" >&2
      rm -rf "$work_dir"
      return "$status"
    fi

    phpmyadmin_url=$(printf '%s\n' "$download_page_content" | grep -oP 'https://files.phpmyadmin.net/phpMyAdmin/[^"]+-all-languages.tar.gz' | head -n 1)
    if [[ -z "$phpmyadmin_url" ]]; then
      echo "phpMyAdmin update failed: no download URL found" >&2
      rm -rf "$work_dir"
      return 1
    fi

    curl -fsSL "$phpmyadmin_url" -o "$archive"
    status=$?
    if ((status != 0)); then
      echo "phpMyAdmin update failed: archive download failed" >&2
      rm -rf "$work_dir"
      return "$status"
    fi

    mkdir -p "$new_dir" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }
    tar xzf "$archive" --strip-components=1 -C "$new_dir"
    status=$?
    if ((status != 0)); then
      echo "phpMyAdmin update failed: invalid archive" >&2
      rm -rf "$work_dir"
      return "$status"
    fi
    if [[ ! -f "$new_dir/config.sample.inc.php" ]]; then
      echo "phpMyAdmin update failed: config.sample.inc.php is missing" >&2
      rm -rf "$work_dir"
      return 1
    fi

    mkdir -p "$new_dir/tmp" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }
    chown www-data:www-data "$new_dir/tmp" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }
    chmod 700 "$new_dir/tmp" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }
    if [[ "$keep_config" == true ]]; then
      # The entry itself, a link included, with its owner and mode.
      cp -a -- "$config" "$new_dir/config.inc.php"
    else
      write_phpmyadmin_config "$new_dir"
    fi
    status=$?
    if ((status != 0)); then
      echo "phpMyAdmin update failed: cannot prepare config.inc.php" >&2
      rm -rf "$work_dir"
      return "$status"
    fi

    chown "$install_uid:$install_gid" "$new_dir" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }
    chmod "$install_mode" "$new_dir" || {
      status=$?
      rm -rf "$work_dir"
      return "$status"
    }

    if [[ -e "$install_dir" || -L "$install_dir" ]]; then
      if [[ -L $install_dir ]]; then
        # A relative directory link changes meaning when moved into the backup.
        # Keep the original entry for rollback and copy the tree it reaches.
        backup="$work_dir/site"
        cp -a -- "$install_dir/." "$backup" || { rm -rf "$work_dir"; return 1; }
      fi
      mv "$install_dir" "$old_dir"
      status=$?
      if ((status != 0)); then
        rm -rf "$work_dir"
        return "$status"
      fi
      old_moved=true
    fi

    mv "$new_dir" "$install_dir"
    status=$?
    if ((status != 0)); then
      if [[ "$old_moved" == true ]]; then
        if ! mv "$old_dir" "$install_dir"; then
          echo "phpMyAdmin rollback failed; previous files remain in $old_dir" >&2
          return "$status"
        fi
      fi
      rm -rf "$work_dir"
      return "$status"
    fi

    # Backstop for a link the walk above cannot see, one that crosses the
    # replaced tree through a directory link outside it: put the old tree back.
    if [[ "$keep_config" == true && ( ! -f "$config" || ! -s "$config" ) ]]; then
      if mv "$install_dir" "$new_dir" && mv "$old_dir" "$install_dir"; then
        rm -rf "$work_dir"
        echo "phpMyAdmin update failed: $config no longer reaches your settings once the installation is replaced; the previous installation was put back. Replace the link with a regular file holding your settings, then retry." >&2
      else
        echo "phpMyAdmin rollback failed; previous files remain in $old_dir" >&2
      fi
      return 1
    fi

    if [[ $old_moved == true ]]; then
      echo "Previous phpMyAdmin installation kept at $backup"
      echo "Once the new version works, you can remove the backup directory $work_dir"
      rm -f -- "$archive" || return $?
      if [[ $backup != "$old_dir" ]]; then rm -f -- "$old_dir" || return $?; fi
    else
      rm -rf -- "$work_dir"
    fi
}

main() {
  INSTALLER_ARGS=("$@")
  parse_arguments "$@" || return $?
  if [[ "$INSTALLER_HELP_REQUESTED" == true ]]; then
    installer_usage
    return 0
  fi
  initialize_runtime_defaults
  initialize_runtime_output
  initialize_runtime_input
  initialCheck

  # A new host is offered the installation alone, unless MENU_OPTION asks for
  # something else: the update of phpMyAdmin or of the script, or nothing.
  if [[ -e /var/www || "${MENU_OPTION:-}" =~ ^[3-5]$ ]]; then
    manageMenu
  else
    chooseInstallationType
  fi
}

if [[ -z ${BASH_SOURCE[0]:-} ]]; then
  echo "kvs-install.sh: save the script to a file and run 'bash kvs-install.sh' as root." >&2
  exit 1
fi

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
