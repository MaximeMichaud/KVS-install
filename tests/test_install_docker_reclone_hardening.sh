#!/bin/bash
# shellcheck disable=SC1091,SC2034,SC2154,SC2329
# A second run of kvs-install.sh over a working Docker site pulls the
# repository in /opt/kvs. When the pull fails on a branch rewritten
# upstream, the copy moves to the branch as the repository has it and keeps
# the files the setup wrote there; only a copy that cannot fetch at all is
# cloned again. The old copy must only go once the new clone exists: with
# GitHub unreachable the pull, the fetch and the clone fail, and the site
# keeps its Compose files, its .env and its staged import instead of
# losing the whole directory.

set -o pipefail

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly TEST_DIR
REPO_DIR=$(cd "$TEST_DIR/.." && pwd)
readonly REPO_DIR
readonly INSTALLER="$REPO_DIR/kvs-install.sh"

# shellcheck source=../kvs-install.sh
source "$INSTALLER"

fail() {
  echo "FAIL: $*" >&2
  return 1
}

# The host tools are not under test here.
ensure_docker_prerequisites() { :; }
docker() { return 0; }

# A working installation: a clone with its Compose file, the .env holding
# the generated passwords, the archive and an import staged for the second
# pass of a migration.
seed_installation() {
  local install_dir="$1"

  mkdir -p "$install_dir/.git" "$install_dir/docker/kvs-archive" "$install_dir/docker/import"
  printf 'services: {}\n' >"$install_dir/docker/docker-compose.yml"
  printf 'MARIADB_PASSWORD=secret\n' >"$install_dir/docker/.env"
  # A real zip: the installer checks a staged archive before it uses it.
  python3 -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.writestr("index.php", "archive\n"); z.close()' \
    "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
  printf 'staged\n' >"$install_dir/docker/import/site.tar"
  touch "$install_dir/kvs-install.sh" "$install_dir/docker/setup.sh"
}

# Enter a second installer while the first clone has files in staging.
test_concurrent_installers_leave_the_active_clone_alone() {
  local temp_dir target
  temp_dir=$(mktemp -d)
  trap '[[ ! -s "$temp_dir/child" ]] || kill "$(cat "$temp_dir/child")" 2>/dev/null; rm -rf "$temp_dir"' RETURN
  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  ln -s "$KVS_INSTALL_DIR" "$temp_dir/alias"
  seed_installation "$KVS_INSTALL_DIR"
  rm -rf "$KVS_INSTALL_DIR/.git"

  # An exclusive POSIX lock, as used by flock on NFS, needs write access.
  flock() {
    local fd="${*: -1}"
    if [[ $1 == --exclusive && $fd =~ ^[0-9]+$ ]]; then
      python3 -c 'import fcntl, sys; fcntl.lockf(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "$fd" || return 65
    fi
    command flock "$@"
  }
  git() {
    [[ $1 == clone ]] || return 1
    target=${*: -1}
    mkdir "$target" && touch "$target/in-progress" || return 1
    # Use an independent Bash and bound the wait if the lock regresses.
    # shellcheck disable=SC2016
    KVS_INSTALL_DIR="$temp_dir/alias/" timeout 10 bash -c '
      source "$1"
      marker=$2
      recover_kvsctl_data() { touch "$marker"; exit 71; }
      dockerInstall
    ' _ "$INSTALLER" "$temp_dir/second-recovery" >"$temp_dir/second" 2>&1
    [[ $? == 1 && ! -e "$temp_dir/second-recovery" && -e "$target/in-progress" ]] || return 1
    grep -Fq "it holds $KVS_INSTALL_DIR.kvs-install.lock" "$temp_dir/second" || return 1
    # A helper started by Git outlives the installer.
    sleep 60 &
    echo "$!" >"$temp_dir/child"
    git_that_clones_only "$@" || return 1
    cat >"$target/docker/setup.sh" <<'EOF'
#!/bin/bash
! flock --shared --nonblock "$KVS_INSTALL_DIR.kvs-install.lock" true
EOF
  }

  (dockerInstall) >"$temp_dir/out" 2>&1 ||
    fail "overlapping install was not refused through setup: $(cat "$temp_dir/out" "$temp_dir/second")" || return 1
  kill -0 "$(cat "$temp_dir/child")" || fail "the helper exited early" || return 1
  flock --exclusive --nonblock "$KVS_INSTALL_DIR.kvs-install.lock" true ||
    fail "installer lock still held after setup" || return 1
}

test_install_directory_on_a_mount() {
  local temp_dir physical dir method status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  physical="$temp_dir/disk/site"
  mkdir -p "$physical"
  ln -s "$physical" "$temp_dir/link"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  git() { return 71; }
  mountpoint() {
    [[ ${*: -1} == "$physical" ]] && return 0
    return 32
  }
  for dir in "$physical" "$temp_dir/link/"; do
    export KVS_INSTALL_DIR="$dir"
    (dockerInstall) >"$temp_dir/out" 2>&1
    [[ $? == 1 ]] && grep -Fq "$physical is a mount point" "$temp_dir/out" ||
      fail "installer did not refuse the mounted directory: $(cat "$temp_dir/out")" || return 1
    [[ -z "$(ls -A "$physical")" && ! -e "$physical.kvs-install.lock" && ! -e "$KVS_BACKUP_DIR" ]] ||
      fail "mounted directory was refused after the install began" || return 1
  done

  seed_installation "$physical"
  printf '#!/bin/bash\necho setup-ran\n' >"$physical/docker/setup.sh"
  for method in pull reset fallback; do
    git() {
      echo "$1" >>"$temp_dir/git-calls"
      case $1 in
        pull) [[ $method == pull ]] ;;
        fetch | checkout | diff) [[ $method == reset ]] ;;
        *) return 71 ;;
      esac
    }
    : >"$temp_dir/git-calls"
    (
      if [[ $method == fallback ]]; then
        unset KVS_BACKUP_DIR
        mktemp() { touch "$temp_dir/allocated"; return 71; }
      fi
      dockerInstall
    ) >"$temp_dir/out" 2>&1
    status=$?
    if [[ $method == fallback ]]; then
      [[ $status == 1 && ! -e "$temp_dir/allocated" && ! -e "$KVS_BACKUP_DIR" && ! -e "$physical.clone" ]] &&
        grep -Fq 'a new clone cannot replace it because it is a mount point' "$temp_dir/out" &&
        ! grep -Fxq clone "$temp_dir/git-calls" ||
        fail "mounted checkout reached the re-clone: $(cat "$temp_dir/out")" || return 1
    else
      [[ $status == 0 ]] && grep -Fxq setup-ran "$temp_dir/out" ||
        fail "mounted checkout did not update by $method: $(cat "$temp_dir/out")" || return 1
    fi
  done

  mountpoint() { return 1; }
  (dockerInstall) >"$temp_dir/out" 2>&1
  [[ $? == 1 ]] && grep -Fq 'could not check whether' "$temp_dir/out" ||
    fail "installer ignored the mountpoint error: $(cat "$temp_dir/out")" || return 1

  # A link to an ordinary directory can be re-cloned.
  unset -f mountpoint
  git() { git_that_clones_only "$@"; }
  (dockerInstall) >"$temp_dir/out" 2>&1 ||
    fail "install through a directory link failed: $(cat "$temp_dir/out")" || return 1
  [[ -L "$temp_dir/link" && -f "$physical.kvs-install.lock" ]] &&
    grep -Fxq fresh "$physical/docker/docker-compose.yml" ||
    fail "re-clone through the link did not replace its target" || return 1

  # Catch an unsafe path at the boundary, before any installer operation.
  refuse_during_kvsctl_run() { return 79; }
  ln -s / "$temp_dir/root"
  touch "$temp_dir/file"
  for dir in "$temp_dir/root" "$temp_dir/file"; do
    (KVS_INSTALL_DIR="$dir" dockerInstall) >"$temp_dir/out" 2>&1
    [[ $? == 1 ]] && grep -Fq 'must be a directory below the filesystem root' "$temp_dir/out" ||
      fail "unsafe install path reached the installer: $(cat "$temp_dir/out")" || return 1
  done
}

test_install_directory_contents() {
  local temp_dir dir layout marker
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export KVS_BACKUP_DIR="$temp_dir/backup"
  git() { echo "$*" >>"$temp_dir/git-calls"; return 71; }
  for layout in plain hidden missing-installer missing-setup; do
    dir="$temp_dir/$layout"
    mkdir -p "$dir"
    case $layout in
      plain) marker=other-app ;;
      hidden) marker=.unrelated ;;
      missing-installer)
        mkdir -p "$dir/.git" "$dir/docker"
        touch "$dir/docker/setup.sh"
        marker=kvs-install.sh
        ;;
      missing-setup)
        mkdir -p "$dir/.git"
        touch "$dir/kvs-install.sh"
        marker=docker/setup.sh
        ;;
    esac
    if [[ $layout == plain || $layout == hidden ]]; then
      printf 'keep\n' >"$dir/$marker"
    fi
    printf 'keep\n' >"$dir/README.md"
    (KVS_INSTALL_DIR="$dir" dockerInstall) >"$temp_dir/out" 2>&1
    [[ $? == 1 && ! -e "$temp_dir/git-calls" && ! -e "$dir/kvsctl" && ! -e "$dir.kvs-install.lock" &&
      ! -e "$KVS_BACKUP_DIR" && ! -e "$dir.clone" ]] &&
      grep -Fq "$marker" "$temp_dir/out" && grep -Fq 'Choose a new or empty directory' "$temp_dir/out" &&
      grep -Fxq keep "$dir/README.md" ||
      fail "unexpected install directory was not refused intact ($layout): $(cat "$temp_dir/out")" || return 1
    if [[ $layout == plain || $layout == hidden ]]; then
      grep -Fxq keep "$dir/$marker" || fail "unrelated file lost ($layout)" || return 1
    fi
  done

  # A release archive has the tracked top-level names and no .git.
  dir="$temp_dir/release"
  mkdir -p "$dir"/{backups,kvsctl,logs}
  command git -C "$REPO_DIR" ls-tree -z --name-only HEAD >"$temp_dir/names" || return 1
  while IFS= read -r -d '' marker; do
    touch "$dir/$marker" || return 1
  done <"$temp_dir/names"
  validate_install_contents "$dir" || fail "the allowlist omits a shipped or runtime name"
}

test_unreachable_remote_keeps_the_installed_copy() {
  local temp_dir
  local status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  seed_installation "$KVS_INSTALL_DIR"

  # GitHub unreachable: no pull, no fetch and no fresh clone can succeed.
  git() {
    case ${1:-} in
      pull | fetch) return 1 ;;
      clone) return 128 ;;
    esac
    return 0
  }

  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?

  [[ $status -ne 0 ]] || fail "dockerInstall reported success without a repository" || return 1
  [[ -f "$KVS_INSTALL_DIR/docker/docker-compose.yml" ]] ||
    fail "a failed re-clone deleted the Compose files of the running site" || return 1
  [[ -f "$KVS_INSTALL_DIR/docker/.env" ]] || fail "a failed re-clone deleted .env" || return 1
  [[ -f "$KVS_INSTALL_DIR/docker/import/site.tar" ]] ||
    fail "a failed re-clone deleted the staged import" || return 1
  [[ ! -e "$KVS_INSTALL_DIR.clone" ]] || fail "a failed clone left its staging directory behind" || return 1
}

test_successful_reclone_replaces_the_copy_and_restores_user_data() {
  local temp_dir
  local status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  seed_installation "$KVS_INSTALL_DIR"

  # A copy whose repository no longer fetches (a damaged .git, an origin
  # that moved) while GitHub answers: a fresh clone works.
  git() {
    local target="${*: -1}"

    case ${1:-} in
      pull | fetch) return 1 ;;
      clone)
        mkdir -p "$target/.git" "$target/docker"
        printf 'fresh\n' >"$target/docker/docker-compose.yml"
        printf 'DOMAIN=example.com\n' >"$target/docker/.env.example"
        printf '#!/bin/bash\necho setup-ran\n' >"$target/docker/setup.sh"
        ;;
    esac
    return 0
  }

  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?

  [[ $status -eq 0 ]] || fail "dockerInstall failed after a successful re-clone (status $status)" || return 1
  [[ "$(cat "$KVS_INSTALL_DIR/docker/docker-compose.yml")" == "fresh" ]] ||
    fail "the re-clone did not replace the installed copy" || return 1
  grep -q 'MARIADB_PASSWORD=secret' "$KVS_INSTALL_DIR/docker/.env" ||
    fail "the re-clone lost the .env of the site" || return 1
  [[ -f "$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip" ]] ||
    fail "the re-clone lost the KVS archive" || return 1
  grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run after the re-clone" || return 1
  [[ ! -e "$KVS_INSTALL_DIR.clone" ]] || fail "the staging directory was left behind" || return 1
  [[ ! -e "$KVS_BACKUP_DIR" ]] || fail "the temporary backup was not removed after the restore" || return 1
}

# An installation right below / is cloned again too: bash 5.3 refuses the
# empty name the directory above it used to be reduced to. A user namespace
# gives the test a root directory of its own, where the host allows one.
test_reclone_right_below_the_root_directory() {
  local temp_dir dir
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  unshare -rm true 2>/dev/null || { echo "skip: no user namespace here"; return 0; }
  mkdir "$temp_dir"/{usr,dev,etc,proc,tmp,repo}
  for dir in /bin /lib /lib64 /sbin; do
    [[ ! -e "$dir" ]] || ln -s "usr$dir" "$temp_dir$dir"
  done
  {
    echo 'source /repo/kvs-install.sh'
    # Bash before 5.3 stays where it is instead.
    declare -f docker ensure_docker_prerequisites seed_installation git_that_clones_only
    cat <<'EOF'
cd() { [[ $# -eq 0 || -n $1 ]] && builtin cd "$@"; }
git() { git_that_clones_only "$@"; }
seed_installation /kvs
KVS_INSTALL_DIR=/kvs KVS_BACKUP_DIR=/saves dockerInstall
EOF
  } >"$temp_dir/run.sh"
  # shellcheck disable=SC2016
  unshare -rm bash -c '
    for dir in /usr /dev /etc /proc; do mount --rbind "$dir" "$1$dir" || exit 75; done
    mount --bind "$2" "$1/repo" || exit 75
    exec chroot "$1" /usr/bin/bash /run.sh
  ' _ "$temp_dir" "$REPO_DIR" >"$temp_dir/out" 2>&1
  case $? in
    0) grep -q setup-ran "$temp_dir/out" && grep -qx fresh "$temp_dir/kvs/docker/docker-compose.yml" ;;
    75) echo "skip: no private root directory here" ;;
    *) false ;;
  esac || fail "the installation in /kvs was not cloned again: $(cat "$temp_dir/out")"
}

# KVS_BACKUP_DIR may name a directory of the operator: its other files and its
# mode stay. A relative one is taken from where the installer was started,
# not from the copy the new clone replaces. An archive saved there by a run
# that failed does not come back beside the one that replaced it since.
test_backup_directory_of_the_operator() {
  local temp_dir archive
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export KVS_INSTALL_DIR="$temp_dir/install"
  archive="$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
  seed_installation "$KVS_INSTALL_DIR"
  mkdir "$temp_dir/saves"
  chmod 755 "$temp_dir/saves"
  printf 'mine\n' >"$temp_dir/saves/other.tar"

  git() { return 1; }
  (cd "$temp_dir" && KVS_BACKUP_DIR=saves dockerInstall) >"$temp_dir/out" 2>&1 &&
    fail "dockerInstall reported success without a repository" && return 1
  grep -qx 'MARIADB_PASSWORD=secret' "$temp_dir/saves/.env" ||
    fail "the backup is not where the installer was started: $(find "$temp_dir" -name .env)" || return 1
  mv "$archive" "${archive/7.0.2/7.0.3}"

  git() { git_that_clones_only "$@"; }
  (cd "$temp_dir" && KVS_BACKUP_DIR=saves dockerInstall) >"$temp_dir/out" 2>&1 ||
    fail "the re-clone failed: $(cat "$temp_dir/out")" || return 1
  grep -qx 'MARIADB_PASSWORD=secret' "$KVS_INSTALL_DIR/docker/.env" || fail "the re-clone lost the .env" || return 1
  [[ "$(ls "$KVS_INSTALL_DIR/docker/kvs-archive")" == "KVS_7.0.3_[example.com].zip" ]] ||
    fail "the archive is not the installed one: $(ls "$KVS_INSTALL_DIR/docker/kvs-archive")" || return 1
  [[ "$(ls -A "$temp_dir/saves")" == other.tar && "$(stat -c %a "$temp_dir/saves")" == 755 ]] ||
    fail "the directory of the operator changed: $(ls -lA "$temp_dir/saves")" || return 1
}

# The staged archive is preferred over /root, so a broken one (cut short by an
# older installer) failed every run in the init container until it was found
# and deleted by hand. It is checked and named before the setup runs.
test_a_broken_staged_archive_is_refused() {
  local temp_dir
  local status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  command -v unzip >/dev/null 2>&1 || { echo "skip: unzip is not installed here"; return 0; }
  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  seed_installation "$KVS_INSTALL_DIR"
  head -c 30 "$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip" >"$temp_dir/cut"
  mv "$temp_dir/cut" "$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
  git() { git_that_clones_only "$@"; }

  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?

  [[ $status -ne 0 ]] || fail "a broken staged archive must stop the install" || return 1
  grep -q 'not a complete zip archive' "$temp_dir/out" ||
    fail "the broken staged archive must be named: $(tail -n 3 "$temp_dir/out")" || return 1
  ! grep -q 'setup-ran' "$temp_dir/out" || fail "the setup must not run over a broken archive" || return 1
}

# kvsctl backup and kvsctl restore need no adoption: on a stack kvsctl does
# not manage, they leave the archives in backups/ and the logs and the lock
# in kvsctl/, and no state. The installer updates such a stack like any
# other.
seed_kvsctl_data() {
  local install_dir="$1"

  mkdir -p "$install_dir/backups" "$install_dir/kvsctl/logs"
  printf 'dump\n' >"$install_dir/backups/backup-unknown-20261007-010000.tar"
  printf 'backup\n' >"$install_dir/kvsctl/logs/20261007-010000-backup.log"
  : >"$install_dir/kvsctl/lock"
}

# The identity of each file kvsctl wrote, inode and content: a file moved
# keeps its inode, a copy gets a new one.
kvsctl_data_identity() {
  local install_dir="$1"
  local file

  for file in backups/backup-unknown-20261007-010000.tar kvsctl/logs/20261007-010000-backup.log kvsctl/lock; do
    [[ -f "$install_dir/$file" ]] || return 1
    printf '%s %s %s\n' "$file" "$(stat -c %i "$install_dir/$file")" "$(cksum <"$install_dir/$file")"
  done
}

# script_lock_step <script> <install dir>: the check of kvsctl that
# <script> (docker/setup.sh or docker/reconfigure.sh of this repository)
# makes before it changes anything, run from the docker directory of the
# installation as the script runs it. A check that goes on holds the lock
# until the subshell ends.
script_lock_step() {
  local script="$1"
  local install_dir="$2"

  (
    eval "$(sed -n '/^refuse_during_kvsctl_run() {/,/^}/p' "$script" | sed 's/^refuse_during_kvsctl_run/script_refuse_during_kvsctl_run/')"
    cd "$install_dir/docker" && script_refuse_during_kvsctl_run "$(cd .. && pwd)"
  )
}

# A git that cannot pull or fetch, as for a copy whose repository is
# damaged or that is no checkout at all, and whose clone works.
git_that_clones_only() {
  local target="${*: -1}"

  case ${1:-} in
    pull | fetch) return 1 ;;
    clone)
      mkdir -p "$target/.git" "$target/docker"
      touch "$target/kvs-install.sh"
      printf 'fresh\n' >"$target/docker/docker-compose.yml"
      printf 'DOMAIN=example.com\n' >"$target/docker/.env.example"
      printf '#!/bin/bash\necho setup-ran\n' >"$target/docker/setup.sh"
      ;;
  esac
  return 0
}

# A copy cloned again keeps what kvsctl wrote there, as it keeps the .env
# and the archive. A backup is as large as the database: the files are
# moved, never copied, and nothing is left beside the installation. A path
# given with a trailing slash names the same installation: the new clone
# and the files of kvsctl wait beside it, not inside the directory the clone
# replaces.
test_reclone_keeps_the_backups_and_logs_of_kvsctl() {
  local temp_dir
  local status
  local layout
  local install_dir
  local before
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  for layout in checkout plain slash; do
    install_dir="$temp_dir/$layout/install"
    export KVS_INSTALL_DIR="$install_dir"
    [[ $layout != slash ]] || KVS_INSTALL_DIR="$install_dir/"
    export KVS_BACKUP_DIR="$temp_dir/$layout/backup"
    seed_installation "$install_dir"
    [[ $layout == checkout ]] || rm -rf "$install_dir/.git"
    seed_kvsctl_data "$install_dir"
    before=$(kvsctl_data_identity "$install_dir")

    (
      dockerInstall
      status=$?
      trap -p INT HUP TERM >"$temp_dir/traps"
      exit "$status"
    ) >"$temp_dir/out" 2>&1
    status=$?

    [[ $status -eq 0 ]] || fail "dockerInstall failed ($layout, status $status): $(cat "$temp_dir/out")" || return 1
    [[ "$(cat "$install_dir/docker/docker-compose.yml")" == "fresh" ]] ||
      fail "the copy was not cloned again ($layout)" || return 1
    [[ ! -s "$temp_dir/traps" ]] || fail "the swap left its traps behind ($layout): $(cat "$temp_dir/traps")" || return 1
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
      fail "the new clone lost or copied what kvsctl wrote ($layout): $(find "$install_dir" -path '*/.git' -prune -o -print)" || return 1
    grep -q 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" ||
      fail "the new clone lost the .env of the site ($layout)" || return 1
    grep -Fq 'Kept the files of kvsctl in the new copy' "$temp_dir/out" ||
      fail "the installer did not say it kept the files of kvsctl ($layout): $(cat "$temp_dir/out")" || return 1
    [[ -z "$(find "$temp_dir/$layout" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation ($layout): $(ls -A "$temp_dir/$layout")" || return 1
    [[ -z "$(find "$install_dir" -mindepth 1 -maxdepth 1 -name '.[ck]*')" ]] ||
      fail "something was left inside the installation ($layout): $(ls -A "$install_dir")" || return 1
  done
}

# Once the new copy is in place, what kvsctl wrote and cannot go back into
# it stays in the directory that holds it, which the installer names, and
# the rest goes back. Beside a backups/ left there the update goes on:
# neither the setup nor the site needs it. A kvsctl/ left there would be
# kept out by the lock the setup makes in the new copy, so the installer
# stops before the setup and names the move that puts it back, and the
# setup run by hand meanwhile says the update could not move it; once it
# is moved, the next run goes on.
test_kvsctl_data_that_cannot_move_back_is_named() {
  local temp_dir
  local status
  local install_dir
  local holding
  local backup_inode
  local log_inode
  local stuck
  local move
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  for stuck in backups kvsctl; do
    install_dir="$temp_dir/$stuck/install"
    export KVS_INSTALL_DIR="$install_dir"
    export KVS_BACKUP_DIR="$temp_dir/$stuck/backup"
    seed_installation "$install_dir"
    rm -rf "$install_dir/.git"
    seed_kvsctl_data "$install_dir"
    backup_inode=$(stat -c %i "$install_dir/backups/backup-unknown-20261007-010000.tar")
    log_inode=$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log")
    # One of them does not go back into the new clone.
    mv() {
      [[ ${*: -1} != "$install_dir/$stuck" ]] || return 1
      command mv "$@"
    }

    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    unset -f mv

    [[ "$(cat "$install_dir/docker/docker-compose.yml")" == "fresh" ]] || fail "the copy was not cloned again ($stuck)" || return 1
    grep -q 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" || fail "the new clone lost the .env of the site ($stuck)" || return 1
    holding=$(find "$temp_dir/$stuck" -mindepth 1 -maxdepth 1 -name 'install.kvsctl.*')
    [[ -n "$holding" ]] || fail "nothing was kept beside the installation ($stuck): $(ls -A "$temp_dir/$stuck")" || return 1
    grep -Fq "$holding/$stuck could not go back to $install_dir/$stuck: move it there" "$temp_dir/out" ||
      fail "the directory that holds $stuck/ is not named: $(cat "$temp_dir/out")" || return 1
    ! grep -Fq 'No new copy was installed' "$temp_dir/out" ||
      fail "the installer said no new copy was installed ($stuck): $(cat "$temp_dir/out")" || return 1
    if [[ $stuck == backups ]]; then
      [[ $status -eq 0 ]] || fail "the update stopped beside a backups/ that could not go back (status $status): $(cat "$temp_dir/out")" || return 1
      grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run beside a backups/ that could not go back: $(cat "$temp_dir/out")" || return 1
      [[ "$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
        fail "kvsctl/ did not go back into the new clone: $(find "$temp_dir/$stuck" -path '*/.git' -prune -o -print)" || return 1
      [[ "$(stat -c %i "$holding/backups/backup-unknown-20261007-010000.tar" 2>/dev/null)" == "$backup_inode" ]] ||
        fail "the backups are not kept, moved, beside the installation: $(find "$temp_dir/$stuck" -name '*.tar')" || return 1
      continue
    fi
    [[ $status -eq 1 ]] || fail "the update went on beside a kvsctl/ that could not go back (status $status): $(cat "$temp_dir/out")" || return 1
    ! grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup ran beside a kvsctl/ that could not go back: $(cat "$temp_dir/out")" || return 1
    [[ ! -e "$install_dir/kvsctl" && ! -L "$install_dir/kvsctl" ]] ||
      fail "the installer made $install_dir/kvsctl beside the kvsctl/ that could not go back: $(ls -lA "$install_dir/kvsctl")" || return 1
    [[ "$(stat -c %i "$install_dir/backups/backup-unknown-20261007-010000.tar" 2>/dev/null)" == "$backup_inode" ]] ||
      fail "backups/ did not go back into the new clone: $(find "$temp_dir/$stuck" -path '*/.git' -prune -o -print)" || return 1
    [[ "$(stat -c %i "$holding/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
      fail "the logs of kvsctl are not kept, moved, beside the installation: $(find "$temp_dir/$stuck" -name '*.log')" || return 1
    grep -Fq "The new copy is in place in $install_dir, but $holding/kvsctl, the files of kvsctl this update set aside, could not go back to $install_dir/kvsctl, and the lock the setup makes there would keep them out. Move them back yourself: mv -T -- $holding/kvsctl $install_dir/kvsctl. Then run the installer again; the setup has not run." "$temp_dir/out" ||
      fail "the installer does not name the move that puts kvsctl/ back: $(cat "$temp_dir/out")" || return 1
    status=0
    script_lock_step "$REPO_DIR/docker/setup.sh" "$install_dir" >"$temp_dir/step" 2>&1 || status=$?
    [[ $status -eq 1 ]] && grep -Fq "has not moved back to $install_dir/kvsctl: the update still runs, was stopped before it could, or could not move them," "$temp_dir/step" ||
      fail "setup.sh does not say the update could not move kvsctl/ back (status $status): $(cat "$temp_dir/step")" || return 1
    move=$(sed -n 's/.* Move them back yourself: \(mv -T -- .*\)\. Then run the installer again.*/\1/p' "$temp_dir/out")
    eval "$move" || fail "the move named does not run: $move" || return 1
    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    [[ $status -eq 0 ]] || fail "the next run stopped once kvsctl/ was moved back (status $status): $(cat "$temp_dir/out")" || return 1
    grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run once kvsctl/ was moved back: $(cat "$temp_dir/out")" || return 1
    [[ "$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
      fail "kvsctl/ is not in the installation once moved back: $(find "$temp_dir/$stuck" -path '*/.git' -prune -o -print)" || return 1
    [[ -z "$(find "$temp_dir/$stuck" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation once kvsctl/ was moved back: $(ls -A "$temp_dir/$stuck")" || return 1
  done
}

# What cannot be renamed into the new clone stops the swap before anything
# is removed: a directory on another filesystem (a disk mounted there) would
# be copied, and a rename that fails puts back what already moved.
test_kvsctl_data_that_cannot_move_stops_the_reclone() {
  local temp_dir
  local status
  local kind
  local before
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  for kind in mounted unmovable; do
    export KVS_INSTALL_DIR="$temp_dir/$kind/install"
    export KVS_BACKUP_DIR="$temp_dir/$kind/backup"
    seed_installation "$KVS_INSTALL_DIR"
    rm -rf "$KVS_INSTALL_DIR/.git"
    seed_kvsctl_data "$KVS_INSTALL_DIR"
    before=$(kvsctl_data_identity "$KVS_INSTALL_DIR")
    if [[ $kind == mounted ]]; then
      # backups/ is the mount point of another filesystem.
      stat() {
        if [[ ${*: -1} == "$KVS_INSTALL_DIR/backups" ]]; then
          echo 4242
          return 0
        fi
        command stat "$@"
      }
    else
      mv() {
        [[ ${*: -2:1} != "$KVS_INSTALL_DIR/backups" ]] || return 1
        command mv "$@"
      }
    fi

    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    unset -f stat mv

    [[ $status -ne 0 ]] || fail "dockerInstall swapped the copy although backups/ could not move ($kind)" || return 1
    grep -Fq "$KVS_INSTALL_DIR/backups" "$temp_dir/out" ||
      fail "the refusal does not name backups/ ($kind): $(cat "$temp_dir/out")" || return 1
    [[ "$(cat "$KVS_INSTALL_DIR/docker/docker-compose.yml")" == "services: {}" ]] ||
      fail "the installed copy was replaced ($kind)" || return 1
    [[ "$(kvsctl_data_identity "$KVS_INSTALL_DIR")" == "$before" ]] ||
      fail "the files of kvsctl are not where they were ($kind): $(find "$temp_dir/$kind")" || return 1
    [[ -z "$(find "$temp_dir/$kind" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation ($kind): $(ls -A "$temp_dir/$kind")" || return 1
    [[ $kind != mounted ]] || grep -Fq 'another filesystem' "$temp_dir/out" ||
      fail "the refusal does not say why backups/ cannot move: $(cat "$temp_dir/out")" || return 1
  done
}

# A swap that fails once the files of kvsctl are set aside puts them back
# into the copy it leaves, where they were.
test_failed_swap_puts_the_kvsctl_data_back() {
  local temp_dir
  local status
  local install_dir
  local before
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  install_dir="$temp_dir/install"
  export KVS_INSTALL_DIR="$install_dir"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  seed_installation "$install_dir"
  rm -rf "$install_dir/.git"
  seed_kvsctl_data "$install_dir"
  before=$(kvsctl_data_identity "$install_dir")
  # The installed copy cannot be moved out of the way.
  mv() {
    [[ ${*: -2:1} != "$install_dir" ]] || return 1
    command mv "$@"
  }

  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?
  unset -f mv

  [[ $status -ne 0 ]] || fail "dockerInstall went on although the copy could not be replaced" || return 1
  [[ "$(cat "$install_dir/docker/docker-compose.yml")" == "services: {}" ]] ||
    fail "the installed copy was replaced" || return 1
  [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
    fail "the files of kvsctl did not go back into the installed copy: $(find "$temp_dir" -path '*/.git' -prune -o -print)" || return 1
  [[ -z "$(find "$temp_dir" -mindepth 1 -maxdepth 1 -name 'install.kvsctl.*')" ]] ||
    fail "the files of kvsctl were left beside the installation: $(ls -A "$temp_dir")" || return 1
  grep -Fq 'No new copy was installed' "$temp_dir/out" ||
    fail "the installer did not say no new copy was installed: $(cat "$temp_dir/out")" || return 1
}

# An interrupt between the set-aside and the move back (Ctrl-C, a closed
# terminal, a kill) first moves the files of kvsctl back into whatever copy
# stands there, then stops the installer with the status of the signal:
# the old copy while they move aside (Ctrl-C reaches the subshell that
# moves them too), before it is renamed and once it is (it goes back), the
# new copy once it is in place and while they go back. The .env and the
# archive stay in the installation whatever the moment: the new copy takes
# them before it replaces the old one (an interrupt as they go into it
# leaves the old copy). The installer run again without the backup (under
# /tmp by default, which a reboot may empty) keeps them instead of writing
# a new .env.
test_interrupted_swap_moves_the_kvsctl_data_back() {
  local temp_dir
  local status
  local moment
  local expected
  local install_dir
  local before
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  for moment in restoring moving-aside set-aside removed replaced moving-back; do
    install_dir="$temp_dir/$moment/install"
    export KVS_INSTALL_DIR="$install_dir"
    export KVS_BACKUP_DIR="$temp_dir/$moment/backup"
    seed_installation "$install_dir"
    rm -rf "$install_dir/.git"
    seed_kvsctl_data "$install_dir"
    before=$(kvsctl_data_identity "$install_dir")
    case $moment in
      restoring)
        expected=130
        cp() {
          [[ ${*: -2:1} != "$KVS_BACKUP_DIR/.env" ]] || kill -INT "$installer_pid"
          command cp "$@"
        }
        ;;
      moving-aside)
        expected=130
        mv() {
          command mv "$@" || return
          [[ ${*: -1} != "$install_dir".kvsctl.*/backups ]] || {
            kill -INT "$installer_pid"
            kill -INT "$BASHPID"
          }
        }
        ;;
      set-aside)
        expected=143
        mv() {
          [[ ${*: -2:1} != "$install_dir" ]] || kill -TERM "$installer_pid"
          command mv "$@"
        }
        ;;
      removed)
        expected=129
        mv() {
          command mv "$@" || return
          [[ ${*: -2:1} != "$install_dir" ]] || kill -HUP "$installer_pid"
        }
        ;;
      replaced)
        expected=143
        mv() {
          command mv "$@" || return
          [[ ${*: -1} != "$install_dir" ]] || kill -TERM "$installer_pid"
        }
        ;;
      moving-back)
        expected=130
        mv() {
          command mv "$@" || return
          [[ ${*: -1} != "$install_dir/kvsctl" ]] || kill -INT "$installer_pid"
        }
        ;;
    esac

    (installer_pid=$BASHPID && dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    unset -f mv cp

    [[ $status -eq $expected ]] ||
      fail "the installer did not stop with status $expected ($moment, status $status): $(cat "$temp_dir/out")" || return 1
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
      fail "the files of kvsctl are not back in the installation ($moment): $(find "$temp_dir/$moment" -path '*/.git' -prune -o -print)" || return 1
    [[ -z "$(find "$temp_dir/$moment" -mindepth 1 -maxdepth 1 -name 'install.kvsctl.*')" ]] ||
      fail "the files of kvsctl were left beside the installation ($moment): $(ls -A "$temp_dir/$moment")" || return 1
    [[ ! -e "$install_dir.kvs-install.previous" ]] ||
      fail "the old copy was left beside the installation ($moment): $(ls -A "$temp_dir/$moment")" || return 1
    grep -qx 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" 2>/dev/null ||
      fail "the installation lost its .env ($moment): $(find "$temp_dir/$moment" -path '*/.git' -prune -o -print)" || return 1
    [[ -f "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip" ]] ||
      fail "the installation lost its archive ($moment): $(find "$temp_dir/$moment" -path '*/.git' -prune -o -print)" || return 1
    ! grep -q 'setup-ran' "$temp_dir/out" || fail "the setup ran after the interrupt ($moment)" || return 1
    if [[ $moment != restoring ]]; then
      grep -Fq "Moved the files of kvsctl back into $install_dir from $install_dir.kvsctl." "$temp_dir/out" ||
        fail "the installer did not say it moved them back ($moment): $(cat "$temp_dir/out")" || return 1
      grep -Fq "User data also remains in $KVS_BACKUP_DIR" "$temp_dir/out" ||
        fail "the installer did not name the backup of the .env and the archive ($moment): $(cat "$temp_dir/out")" || return 1
    fi
    ! grep -Fq 'Put back into' "$temp_dir/out" ||
      fail "the installer put back a .env or an archive the installation still had ($moment): $(cat "$temp_dir/out")" || return 1
    case $moment in
      restoring | moving-aside | set-aside | removed)
        [[ "$(cat "$install_dir/docker/docker-compose.yml")" == "services: {}" ]] ||
          fail "the old copy is not what stands in the installation ($moment)" || return 1
        ;;
      replaced | moving-back)
        [[ "$(cat "$install_dir/docker/docker-compose.yml")" == "fresh" ]] ||
          fail "the new copy is not what stands in the installation ($moment)" || return 1
        ;;
    esac

    export KVS_BACKUP_DIR="$temp_dir/$moment/backup-again"
    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    [[ $status -eq 0 ]] ||
      fail "the installer run again failed ($moment, status $status): $(cat "$temp_dir/out")" || return 1
    grep -q 'setup-ran' "$temp_dir/out" || fail "the setup did not run again ($moment): $(cat "$temp_dir/out")" || return 1
    grep -qx 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" ||
      fail "the installer run again lost the .env of the site ($moment): $(cat "$install_dir/docker/.env")" || return 1
    [[ -f "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip" ]] ||
      fail "the installer run again lost the archive ($moment)" || return 1
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
      fail "the installer run again lost the files of kvsctl ($moment): $(find "$temp_dir/$moment" -path '*/.git' -prune -o -print)" || return 1
  done
}

# A kill -9 or a power cut runs no trap. Wherever it falls in the swap, the
# next run finds a whole copy with the .env and the archive of the site,
# without the backup of the run that died (a reboot empties /tmp), and goes
# on. After a power cut Docker starts the containers first, and makes empty
# directories in place of the files it mounts (restarted); what a person put
# there meanwhile is kept, named (occupied).
test_killed_swap_is_finished_by_the_next_run() {
  local temp_dir moment install_dir before status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }

  for moment in removed restarted occupied replaced; do
    install_dir="$temp_dir/$moment/install"
    export KVS_INSTALL_DIR="$install_dir"
    export KVS_BACKUP_DIR="$temp_dir/$moment/backup"
    seed_installation "$install_dir"
    rm -rf "$install_dir/.git"
    seed_kvsctl_data "$install_dir"
    before=$(kvsctl_data_identity "$install_dir")

    # Right after the old copy leaves its place, or after the new one takes it.
    {
      (
        rm() {
          command rm "$@" || return
          [[ $moment == replaced || ${*: -1} != "$install_dir" ]] || kill -KILL "$BASHPID"
        }
        mv() {
          local moved=${*: -2:1}
          [[ $moment != replaced ]] || moved=${*: -1}
          command mv "$@" || return
          [[ $moved != "$install_dir" ]] || kill -KILL "$BASHPID"
        }
        dockerInstall
      ) >"$temp_dir/out" 2>&1
    } 2>/dev/null
    status=$?
    [[ $status -eq 137 ]] || fail "the installer was not killed in the swap ($moment, status $status): $(cat "$temp_dir/out")" || return 1
    case $moment in
      restarted) mkdir -p "$install_dir/docker/nginx/nginx.conf" "$install_dir/conf/nginx/globals" ;;
      occupied)
        mkdir -p "$install_dir/docker"
        printf 'mine\n' >"$install_dir/docker/notes"
        ;;
    esac

    rm -rf "$KVS_BACKUP_DIR"
    (wait_for_complete_kvs_archive() { return 1; }; HEADLESS=y dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    [[ $status -eq 0 ]] || fail "the next run failed ($moment, status $status): $(cat "$temp_dir/out")" || return 1
    grep -q 'setup-ran' "$temp_dir/out" || fail "the setup did not run ($moment): $(cat "$temp_dir/out")" || return 1
    grep -qx 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" ||
      fail "the next run wrote a new .env ($moment): $(cat "$install_dir/docker/.env")" || return 1
    [[ -f "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip" ]] || fail "the archive is lost ($moment)" || return 1
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] || fail "the files of kvsctl are lost ($moment)" || return 1
    if [[ $moment == occupied ]]; then
      grep -qx mine "$install_dir".incomplete.??????/docker/notes || fail "what stood in place of the copy is lost" || return 1
      rm -rf "$install_dir".incomplete.??????
    fi
    [[ -z "$(find "$temp_dir/$moment" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation ($moment): $(ls -A "$temp_dir/$moment")" || return 1
  done
}

# The installer writes through a tee (initialize_runtime_output). Ctrl-C, a
# closed terminal or a kill reaches the whole foreground job, the tee with
# it. The tee ignores Ctrl-C (tee -i), so the files of kvsctl come back and
# the installer says so on the screen and in the log before it stops; a
# closed terminal or a kill ends the tee, and the report of the removal the
# signal stopped then meets a closed pipe: the files still come back. Job
# control gives the run a process group of its own, as a terminal does, and
# the rename of the old copy stays blocked until the signal arrives.
test_a_signal_to_the_whole_run_moves_the_kvsctl_data_back() {
  local temp_dir
  local status
  local signal
  local install_dir
  local before
  local run
  local attempt
  local said
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() { git_that_clones_only "$@"; }
  mv() {
    if [[ ${*: -2:1} == "$KVS_INSTALL_DIR" ]]; then
      : >"$KVS_INSTALL_DIR/../removing"
      # Hold an external child in the foreground, as during an actual rename.
      command sleep 60
      return 1
    fi
    command mv "$@"
  }

  for signal in INT HUP TERM; do
    install_dir="$temp_dir/$signal/install"
    export KVS_INSTALL_DIR="$install_dir"
    export KVS_BACKUP_DIR="$temp_dir/$signal/backup"
    seed_installation "$install_dir"
    rm -rf "$install_dir/.git"
    seed_kvsctl_data "$install_dir"
    before=$(kvsctl_data_identity "$install_dir")

    set -m
    (
      TERM=dumb initialize_runtime_output "$temp_dir/$signal/log"
      dockerInstall
    ) >"$temp_dir/out" 2>&1 &
    run=$!
    set +m
    for ((attempt = 0; attempt < 600; attempt++)); do
      if [[ -e "$temp_dir/$signal/removing" ]] || ! kill -0 "$run" 2>/dev/null; then break; fi
      sleep 0.05
    done
    if [[ ! -e "$temp_dir/$signal/removing" ]]; then
      kill -TERM -- "-$run" 2>/dev/null || true
      wait "$run" 2>/dev/null || true
      fail "$signal: the installer never reached the rename"
      return 1
    fi
    kill -s "$signal" -- "-$run"
    status=0
    wait "$run" 2>/dev/null || status=$?
    rm -f "$temp_dir/$signal/removing"

    [[ $status -eq $((128 + $(kill -l "$signal"))) ]] ||
      fail "$signal did not stop the installer with its status (status $status): $(cat "$temp_dir/$signal/log")" || return 1
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
      fail "the files of kvsctl are not back in the installation ($signal): $(find "$temp_dir/$signal" -path '*/.git' -prune -o -print)" || return 1
    [[ -z "$(find "$temp_dir/$signal" -mindepth 1 -maxdepth 1 -name 'install.kvsctl.*')" ]] ||
      fail "the files of kvsctl were left beside the installation ($signal): $(ls -A "$temp_dir/$signal")" || return 1
    [[ $signal == INT ]] || continue
    # The tee writes what the installer said once its input is closed.
    said="Moved the files of kvsctl back into $install_dir from $install_dir.kvsctl."
    for ((attempt = 0; attempt < 100; attempt++)); do
      grep -Fq "$said" "$temp_dir/$signal/log" && grep -Fq "$said" "$temp_dir/out" && break
      sleep 0.05
    done
    grep -Fq "$said" "$temp_dir/$signal/log" ||
      fail "Ctrl-C kept the installer from saying it moved the files of kvsctl back, in the log: $(cat "$temp_dir/$signal/log")" || return 1
    grep -Fq "$said" "$temp_dir/out" ||
      fail "Ctrl-C kept the installer from saying it moved the files of kvsctl back, on the screen: $(cat "$temp_dir/out")" || return 1
  done
}

# Ctrl-C reaches the tee of the log too. Bash 5.3 starts a coprocess with
# SIGINT ignored, where 5.2 leaves it at its default, and under job control
# neither ignores it: the tee has to ignore it itself, whatever the bash,
# or what the installer prints once interrupted reaches neither the screen
# nor the log. Job control also gives the coprocess a process group of its
# own, which takes the signal alone here.
test_the_log_tee_ignores_ctrl_c() {
  local temp_dir
  local attempt
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  (
    set -m
    TERM=dumb initialize_runtime_output "$temp_dir/log"
    set +m
    echo before
    for ((attempt = 0; attempt < 100; attempt++)); do
      grep -qx before "$temp_dir/log" && break
      sleep 0.05
    done
    kill -INT -- "-$mytee_PID"
    sleep 0.2
    echo after
  ) >"$temp_dir/out" 2>&1
  for ((attempt = 0; attempt < 100; attempt++)); do
    grep -qx after "$temp_dir/log" && grep -qx after "$temp_dir/out" && break
    sleep 0.05
  done
  grep -qx before "$temp_dir/log" || fail "the tee of the log never wrote: $(cat "$temp_dir/log")" || return 1
  grep -qx after "$temp_dir/log" || fail "Ctrl-C ended the tee of the log: $(cat "$temp_dir/log")" || return 1
  grep -qx after "$temp_dir/out" || fail "Ctrl-C ended the tee of the screen: $(cat "$temp_dir/out")" || return 1
}

# The log keeps passwords: the database password of a native install and
# the one-time admin password docker/setup.sh shows. Under the 022 umask
# the installer sets, a new log is 600 all the same, and a log an older run
# left 644 is made 600 before the first line reaches it. A log path that
# is a symbolic link, or no regular file at all, is never passed to chmod,
# which would change what it points at. setup.sh is told where the log is,
# so that it can say where the password is kept.
test_the_log_is_readable_by_root_only() {
  local temp_dir
  local log
  local attempt
  local status
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  printf 'an older run\n' >"$temp_dir/older.log"
  chmod 644 "$temp_dir/older.log"
  # A new log is private from the start, not only once chmod has run.
  chmod() {
    [[ ${*: -1} != "$temp_dir/new.log" ]] || stat -c %a "$temp_dir/new.log" >"$temp_dir/created-mode"
    command chmod "$@"
  }
  for log in new.log older.log; do
    (
      umask 022
      TERM=dumb initialize_runtime_output "$temp_dir/$log"
      echo "Password: written-by-$log"
    ) >"$temp_dir/out" 2>&1
    for ((attempt = 0; attempt < 100; attempt++)); do
      grep -qx "Password: written-by-$log" "$temp_dir/$log" && break
      sleep 0.05
    done
    grep -qx "Password: written-by-$log" "$temp_dir/$log" ||
      fail "the log of $log did not receive the output: $(cat "$temp_dir/$log")" || return 1
    [[ "$(stat -c %a "$temp_dir/$log")" == 600 ]] ||
      fail "the installer log must be readable by root only, $log is $(stat -c %a "$temp_dir/$log")" || return 1
  done
  [[ "$(cat "$temp_dir/created-mode" 2>/dev/null)" == 600 ]] ||
    fail "a new installer log must be created 600, it was $(cat "$temp_dir/created-mode" 2>/dev/null)" || return 1
  unset -f chmod

  # A log path an operator pointed elsewhere: the target keeps its mode, as
  # /dev/null must for every user, and still receives the output. A target
  # that a dangling link makes the log create is created 600.
  printf 'kept elsewhere\n' >"$temp_dir/elsewhere.log"
  chmod 666 "$temp_dir/elsewhere.log"
  ln -s "$temp_dir/elsewhere.log" "$temp_dir/link.log"
  ln -s "$temp_dir/created-through-link.log" "$temp_dir/dangling.log"
  for log in link.log dangling.log; do
    (
      umask 022
      TERM=dumb initialize_runtime_output "$temp_dir/$log"
      echo "Password: written-by-$log"
    ) >"$temp_dir/out" 2>&1
    for ((attempt = 0; attempt < 100; attempt++)); do
      grep -qx "Password: written-by-$log" "$temp_dir/$log" && break
      sleep 0.05
    done
    grep -qx "Password: written-by-$log" "$temp_dir/$log" ||
      fail "the target of $log did not receive the output: $(cat "$temp_dir/$log")" || return 1
    [[ -L $temp_dir/$log ]] || fail "$log must stay a link" || return 1
  done
  [[ "$(stat -c %a "$temp_dir/elsewhere.log")" == 666 ]] ||
    fail "the target of a linked log must keep its mode, it is now $(stat -c %a "$temp_dir/elsewhere.log")" || return 1
  [[ "$(stat -c %a "$temp_dir/created-through-link.log")" == 600 ]] ||
    fail "a log created through a link must be created 600, it is $(stat -c %a "$temp_dir/created-through-link.log")" || return 1
  # Nor is a device such as /dev/null: chmod only records the call here.
  chmod() { printf '%s\n' "$*" >>"$temp_dir/chmod-calls"; }
  (
    TERM=dumb initialize_runtime_output /dev/null
    echo "to a device"
  ) >"$temp_dir/out" 2>&1
  unset -f chmod
  [[ ! -s $temp_dir/chmod-calls ]] || fail "chmod must not run on a device: $(cat "$temp_dir/chmod-calls")" || return 1

  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  seed_installation "$KVS_INSTALL_DIR"
  git() {
    local target="${*: -1}"

    case ${1:-} in
      pull | fetch) return 1 ;;
      clone)
        mkdir -p "$target/.git" "$target/docker"
        printf 'fresh\n' >"$target/docker/docker-compose.yml"
        printf 'DOMAIN=example.com\n' >"$target/docker/.env.example"
        # shellcheck disable=SC2016  # Expanded by the stub setup.sh.
        printf '#!/bin/bash\necho "setup-ran log=${KVS_INSTALL_LOG-unset}"\n' >"$target/docker/setup.sh"
        ;;
    esac
    return 0
  }
  (
    TERM=dumb initialize_runtime_output "$temp_dir/install.log"
    dockerInstall
  ) >"$temp_dir/out" 2>&1
  status=$?
  [[ $status -eq 0 ]] || fail "dockerInstall failed (status $status): $(cat "$temp_dir/out")" || return 1
  # The tee of the log may still be writing once the run has returned.
  for ((attempt = 0; attempt < 100; attempt++)); do
    grep -Fxq "setup-ran log=$temp_dir/install.log" "$temp_dir/out" && break
    sleep 0.05
  done
  grep -Fxq "setup-ran log=$temp_dir/install.log" "$temp_dir/out" ||
    fail "setup.sh was not told where the installer log is: $(cat "$temp_dir/out")" || return 1
}

# An update stopped outright (kill -9, a power cut) runs no trap, and the
# files of kvsctl stay beside the installation, where kvsctl does not look.
# The next run of the installer moves them back before anything else,
# whatever it then does: an update by git, a new clone, a clone where the
# old copy was already removed (its .env and archive waiting in
# KVS_BACKUP_DIR). One the installation has again stays aside, named, and
# the update goes on. A holding directory left empty (the update stopped
# as it made it) goes without a word. docker/setup.sh and
# docker/reconfigure.sh, run meanwhile, would make kvsctl/lock, and the
# kvsctl/ set aside could not go back: they refuse, make nothing, and name
# the move that puts it back, which the operator may run instead (by-hand).
# A kvsctl/ that does not move back (its mv fails) stops the installer
# before it makes the lock there, and the setup does not run (stuck).
test_a_later_run_moves_back_what_an_update_left_aside() {
  local temp_dir
  local status
  local layout
  local install_dir
  local holding
  local before
  local held
  local log_inode
  local script
  local move
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  for layout in checkout plain gone again empty setup by-hand stuck; do
    install_dir="$temp_dir/$layout/install"
    holding="$install_dir.kvsctl.Ab12Cd"
    export KVS_INSTALL_DIR="$install_dir"
    export KVS_BACKUP_DIR="$temp_dir/$layout/backup"
    seed_installation "$install_dir"
    printf '#!/bin/bash\necho setup-ran\n' >"$install_dir/docker/setup.sh"
    seed_kvsctl_data "$install_dir"
    before=$(kvsctl_data_identity "$install_dir")
    log_inode=$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log")
    mkdir "$holding"
    [[ $layout == empty ]] || mv "$install_dir/kvsctl" "$install_dir/backups" "$holding/"
    # The repository answers: a checkout pulls, a plain copy is cloned again.
    git() {
      [[ ${1:-} != clone ]] || git_that_clones_only "$@"
    }
    case $layout in
      plain) rm -rf "$install_dir/.git" ;;
      gone)
        mkdir -p "$KVS_BACKUP_DIR"
        mv "$install_dir/docker/.env" "$install_dir/docker/kvs-archive" "$KVS_BACKUP_DIR/"
        rm -rf "$install_dir"
        ;;
      again)
        held=$(stat -c %i "$holding/backups/backup-unknown-20261007-010000.tar")
        mkdir "$install_dir/backups"
        printf 'newer\n' >"$install_dir/backups/backup-unknown-20261008-010000.tar"
        ;;
      setup | by-hand)
        for script in setup reconfigure; do
          status=0
          script_lock_step "$REPO_DIR/docker/$script.sh" "$install_dir" >"$temp_dir/step" 2>&1 || status=$?
          [[ $status -eq 1 ]] ||
            fail "$script.sh went on beside the kvsctl/ an update set aside (status $status): $(cat "$temp_dir/step")" || return 1
          [[ ! -e "$install_dir/kvsctl" && ! -L "$install_dir/kvsctl" ]] ||
            fail "$script.sh made $install_dir/kvsctl beside the kvsctl/ an update set aside: $(ls -lA "$install_dir/kvsctl")" || return 1
          grep -Fq "ERROR: $holding/kvsctl holds the files of kvsctl that kvs-install.sh set aside for an update and has not moved back to $install_dir/kvsctl:" "$temp_dir/step" ||
            fail "$script.sh does not name the kvsctl/ set aside: $(cat "$temp_dir/step")" || return 1
          grep -Fq "move them back yourself: mv -T -- $holding/kvsctl $install_dir/kvsctl. Then run $script.sh again. Nothing was changed." "$temp_dir/step" ||
            fail "$script.sh does not name the move that puts it back: $(cat "$temp_dir/step")" || return 1
        done
        if [[ $layout == by-hand ]]; then
          move=$(sed -n 's/.* move them back yourself: \(mv -T -- .*\)\. Then run .*/\1/p' "$temp_dir/step")
          eval "$move" || fail "the move named does not run: $move" || return 1
          [[ "$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
            fail "the move named did not put kvsctl/ back: $move" || return 1
          for script in setup reconfigure; do
            status=0
            script_lock_step "$REPO_DIR/docker/$script.sh" "$install_dir" >"$temp_dir/step" 2>&1 || status=$?
            [[ $status -eq 0 ]] || fail "$script.sh was refused once kvsctl/ was back (status $status): $(cat "$temp_dir/step")" || return 1
          done
        fi
        ;;
      stuck)
        mv() {
          if [[ "${*: -2:1}" == "$holding/kvsctl" ]]; then
            echo "mv: cannot move '$holding/kvsctl': Permission denied" >&2
            return 1
          fi
          command mv "$@"
        }
        ;;
    esac

    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    unset -f mv

    if [[ $layout == stuck ]]; then
      [[ $status -eq 1 ]] || fail "dockerInstall went on beside a kvsctl/ that could not go back (status $status): $(cat "$temp_dir/out")" || return 1
      ! grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup ran beside a kvsctl/ that could not go back: $(cat "$temp_dir/out")" || return 1
      [[ ! -e "$install_dir/kvsctl" && ! -L "$install_dir/kvsctl" ]] ||
        fail "the installer made $install_dir/kvsctl beside the kvsctl/ that could not go back: $(ls -lA "$install_dir/kvsctl")" || return 1
      [[ "$(stat -c %i "$holding/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
        fail "the kvsctl/ that could not go back did not stay where it was: $(find "$temp_dir/$layout" -path '*/.git' -prune -o -print)" || return 1
      grep -Fq "$holding/kvsctl holds the files of kvsctl an earlier update set aside, and they could not go back to $install_dir/kvsctl: the lock this installer makes there would keep them out. Move them back yourself: mv -T -- $holding/kvsctl $install_dir/kvsctl. Then run the installer again. Nothing was changed." "$temp_dir/out" ||
        fail "the installer does not name the kvsctl/ that could not go back: $(cat "$temp_dir/out")" || return 1
      continue
    fi
    [[ $status -eq 0 ]] || fail "dockerInstall failed ($layout, status $status): $(cat "$temp_dir/out")" || return 1
    grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run ($layout): $(cat "$temp_dir/out")" || return 1
    grep -q 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" || fail "the update lost the .env of the site ($layout)" || return 1
    if [[ $layout == again ]]; then
      [[ "$(stat -c %i "$install_dir/kvsctl/logs/20261007-010000-backup.log" 2>/dev/null)" == "$log_inode" ]] ||
        fail "kvsctl/ did not come back beside a backups/ that could not: $(find "$temp_dir/$layout" -path '*/.git' -prune -o -print)" || return 1
      [[ "$(ls -A "$install_dir/backups")" == backup-unknown-20261008-010000.tar ]] ||
        fail "the backups/ of the installation changed: $(ls -A "$install_dir/backups")" || return 1
      [[ "$(stat -c %i "$holding/backups/backup-unknown-20261007-010000.tar" 2>/dev/null)" == "$held" ]] ||
        fail "the backups/ set aside did not stay where it was: $(find "$temp_dir/$layout" -path '*/.git' -prune -o -print)" || return 1
      grep -Fq "$holding/backups could not go back: $install_dir/backups exists again" "$temp_dir/out" ||
        fail "the backups/ left aside is not named: $(cat "$temp_dir/out")" || return 1
      continue
    fi
    [[ "$(kvsctl_data_identity "$install_dir")" == "$before" ]] ||
      fail "the files of kvsctl are not back in the installation ($layout): $(find "$temp_dir/$layout" -path '*/.git' -prune -o -print)" || return 1
    [[ -z "$(find "$temp_dir/$layout" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation ($layout): $(ls -A "$temp_dir/$layout")" || return 1
    if [[ $layout == empty ]]; then
      ! grep -Fq 'Moved the files of kvsctl back' "$temp_dir/out" ||
        fail "the installer said it moved back files from an empty directory: $(cat "$temp_dir/out")" || return 1
      continue
    fi
    grep -Fq "Moved the files of kvsctl back into $install_dir from $holding" "$temp_dir/out" ||
      fail "the installer did not say it moved them back ($layout): $(cat "$temp_dir/out")" || return 1
  done
}

# A repository standing in for GitHub, with the ignore rules of this one:
# what the setup writes in the copy is ignored or untracked there as well.
make_upstream() {
  local upstream="$1"
  local branch="$2"

  mkdir -p "$upstream/docker"
  touch "$upstream/kvs-install.sh"
  cp "$REPO_DIR/.gitignore" "$upstream/.gitignore"
  cp "$REPO_DIR/docker/.gitignore" "$upstream/docker/.gitignore"
  printf 'services: {}\n' >"$upstream/docker/docker-compose.yml"
  printf 'DOMAIN=example.com\n' >"$upstream/docker/.env.example"
  printf '#!/bin/bash\necho setup-ran\n' >"$upstream/docker/setup.sh"
  # Executable in the repository, as this one tracks it.
  chmod 0755 "$upstream/docker/setup.sh"
  git -C "$upstream" init -q -b "$branch" &&
    git -C "$upstream" add -A &&
    git -C "$upstream" commit -q -m first
}

# rewritten_branch_case <temp dir> <branch> <KVS_INSTALL_BRANCH>
rewritten_branch_case() {
  local temp_dir="$1"
  local branch="$2"
  local upstream="$temp_dir/upstream"
  local status
  local kept

  export KVS_INSTALL_BRANCH="$3"
  export KVS_INSTALL_DIR="$temp_dir/install"
  export KVS_BACKUP_DIR="$temp_dir/backup"
  make_upstream "$upstream" "$branch" || return 1
  git clone -q --branch "$branch" "$upstream" "$KVS_INSTALL_DIR" || return 1

  # What the first pass of a migration leaves in the copy.
  mkdir -p "$KVS_INSTALL_DIR/docker/kvs-archive" "$KVS_INSTALL_DIR/docker/import" "$KVS_INSTALL_DIR/logs"
  printf 'MARIADB_PASSWORD=secret\n' >"$KVS_INSTALL_DIR/docker/.env"
  python3 -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.writestr("index.php", "archive\n"); z.close()' \
    "$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
  printf 'ssh://root@old.example.com:22/var/www/website\n' >"$KVS_INSTALL_DIR/docker/import/example.com.source"
  printf 'server {}\n' >"$KVS_INSTALL_DIR/docker/import/example.com.old-nginx.conf"
  printf 'rows\n' >"$KVS_INSTALL_DIR/logs/import-rows.txt"
  printf 'services: {}\n' >"$KVS_INSTALL_DIR/docker/docker-compose.override.yml"
  seed_kvsctl_data "$KVS_INSTALL_DIR"
  # And an edit of a tracked file, which the repository version replaces.
  printf 'DOMAIN=edited.example.com\n' >"$KVS_INSTALL_DIR/docker/.env.example"

  # The branch is squashed and force pushed: the copy can no longer pull.
  printf 'services: {kvs: {}}\n' >"$upstream/docker/docker-compose.yml"
  git -C "$upstream" commit -q -a --amend -m squashed || return 1

  # A new clone takes the same repository instead of GitHub.
  git() {
    if [[ ${1:-} == clone ]]; then
      echo clone >>"$temp_dir/clones"
      command git clone -q --branch "$branch" "$upstream" "${*: -1}"
      return
    fi
    command git "$@"
  }

  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?
  unset -f git

  [[ $status -eq 0 ]] || fail "dockerInstall failed on the $branch branch (status $status)" || return 1
  grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run" || return 1
  [[ "$(git -C "$KVS_INSTALL_DIR" rev-parse HEAD)" == "$(git -C "$upstream" rev-parse HEAD)" ]] ||
    fail "the copy is not on the $branch branch as the repository has it" || return 1
  [[ "$(git -C "$KVS_INSTALL_DIR" branch --show-current)" == "$branch" ]] ||
    fail "the copy left the $branch branch" || return 1
  for kept in docker/import/example.com.source docker/import/example.com.old-nginx.conf \
    logs/import-rows.txt docker/docker-compose.override.yml \
    backups/backup-unknown-20261007-010000.tar kvsctl/logs/20261007-010000-backup.log kvsctl/lock; do
    [[ -f "$KVS_INSTALL_DIR/$kept" ]] || fail "the update of the $branch branch lost $kept" || return 1
  done
  grep -q 'MARIADB_PASSWORD=secret' "$KVS_INSTALL_DIR/docker/.env" ||
    fail "the update lost the .env of the site" || return 1
  [[ -f "$KVS_INSTALL_DIR/docker/kvs-archive/KVS_7.0.2_[example.com].zip" ]] ||
    fail "the update lost the KVS archive" || return 1
  grep -q 'DOMAIN=example.com' "$KVS_INSTALL_DIR/docker/.env.example" ||
    fail "the local edit of a tracked file stayed" || return 1
  grep -A1 'Local changes to these files' "$temp_dir/out" | grep 'docker/.env.example' >/dev/null ||
    fail "the edited file was replaced without being named" || return 1
  [[ ! -e "$temp_dir/clones" ]] || fail "the copy was cloned again although the repository answered" || return 1
  [[ ! -e "$KVS_BACKUP_DIR" ]] || fail "the temporary backup was left behind" || return 1
  # Everything the installation keeps there is ignored, the backups and the
  # logs of kvsctl and the logs of the setup included, so git status of the
  # copy names nothing. The rules hold at the top only: cli/cmd/kvsctl/ is
  # code of the repository.
  [[ -z "$(git -C "$KVS_INSTALL_DIR" status --porcelain --untracked-files=all)" ]] ||
    fail "git status of the updated copy is not clean: $(git -C "$KVS_INSTALL_DIR" status --porcelain --untracked-files=all)" || return 1
  ! git -C "$upstream" check-ignore -q --no-index cli/cmd/kvsctl/main.go ||
    fail "the ignore rules of kvsctl also ignore cli/cmd/kvsctl/" || return 1
}

# The branch was rewritten upstream (squashed, force pushed): the pull fails
# although the repository answers. The copy moves to the branch as the
# repository now has it and keeps what the setup wrote there, where a new
# clone kept the .env and the archive only. Without the marker naming where
# the site came from, the second pass of a migration refused the site
# directory as not empty.
test_rewritten_branch_keeps_the_files_the_setup_wrote() {
  local temp_dir
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  mkdir -p "$temp_dir/main" "$temp_dir/branch"
  (rewritten_branch_case "$temp_dir/main" main "") || return 1
  (rewritten_branch_case "$temp_dir/branch" import-without-archive import-without-archive) || return 1
}

# A copy installed from a branch follows it, also when a later run does not
# repeat KVS_INSTALL_BRANCH and cannot pull: a local edit is in the way
# (edited), or the copy is cloned again (locked). It moves to main once the
# branch is gone. An edit committed in the copy is replaced as well: the
# commit that holds it is named, also when a rebase stopped the pull.
test_a_branch_copy_stays_on_its_branch() {
  local temp_dir upstream case_name install_dir expected mine
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
  unset KVS_INSTALL_BRANCH

  # The upstream repository stands in for the one on GitHub.
  git() {
    case ${1:-} in
      clone) command git clone -q --branch "$3" "$upstream" "${*: -1}" ;;
      *) command git "${@/#https:*/$upstream}" ;;
    esac
  }
  for case_name in edited committed rebased locked gone; do
    upstream="$temp_dir/$case_name/upstream"
    install_dir="$temp_dir/$case_name/install"
    export KVS_INSTALL_DIR="$install_dir" KVS_BACKUP_DIR="$temp_dir/$case_name/backup"
    make_upstream "$upstream" main || return 1
    command git -C "$upstream" checkout -q -b trial || return 1
    command git clone -q --branch trial "$upstream" "$install_dir" || return 1
    mkdir "$install_dir/docker/kvs-archive"
    printf 'MARIADB_PASSWORD=secret\n' >"$install_dir/docker/.env"
    python3 -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.writestr("index.php", "archive\n"); z.close()' \
      "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
    printf 'services: {kvs: {}}\n' >"$upstream/docker/docker-compose.yml"
    command git -C "$upstream" commit -q -a -m second || return 1
    expected=trial
    case $case_name in
      edited) printf 'services: {mine: {}}\n' >"$install_dir/docker/docker-compose.yml" ;;
      committed | rebased)
        printf 'services: {mine: {}}\n' >"$install_dir/docker/docker-compose.yml"
        command git -C "$install_dir" commit -q -a -m mine || return 1
        [[ $case_name == committed ]] || command git -C "$install_dir" config pull.rebase true
        mine=$(command git -C "$install_dir" rev-parse HEAD)
        ;;
      locked) touch "$install_dir/.git/index.lock" ;;
      gone)
        expected=main
        command git -C "$upstream" checkout -q main && command git -C "$upstream" branch -q -D trial || return 1
        ;;
    esac
    (dockerInstall) >"$temp_dir/out" 2>&1 || fail "the update failed ($case_name): $(cat "$temp_dir/out")" || return 1
    [[ "$(command git -C "$install_dir" branch --show-current)" == "$expected" &&
      "$(command git -C "$install_dir" rev-parse HEAD)" == "$(command git -C "$upstream" rev-parse "$expected")" ]] ||
      fail "the copy is on $(command git -C "$install_dir" branch --show-current), not on $expected ($case_name): $(cat "$temp_dir/out")" || return 1
    [[ $case_name != committed && $case_name != rebased ]] || grep -Fq "The copy was at commit $mine" "$temp_dir/out" ||
      fail "the commit that held the edit is not named ($case_name): $(cat "$temp_dir/out")" || return 1
  done
}

# Neither a pull nor a checkout works in a copy whose git was killed (its
# index.lock stays), that belongs to another user, or that is no checkout at
# all (a release archive): it is cloned again. The new copy keeps what the
# setup, site-manager.sh and the operator added to the old one: without the
# .env of an additional site, its database has no known password left. A file
# the installer cannot tell from one of an older release (untracked, not
# ignored, no index to ask) stays in the old copy, which is then kept and
# named. A run killed while they move is finished by the next one.
test_reclone_keeps_the_files_added_to_the_copy() {
  local temp_dir upstream case_name install_dir path status
  local -a added=(docker/multi-site/sites/two.example.com/.env docker/multi-site/caddy/sites/two.example.com.caddy
    docker/docker-compose.override.yml docker/import/example.com.source logs/import-rows.txt)
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  upstream="$temp_dir/upstream"
  make_upstream "$upstream" main || return 1
  mkdir -p "$upstream/docker/multi-site/caddy/sites"
  touch "$upstream/docker/multi-site/caddy/sites/example.com.caddy.template" "$upstream/docker/dropped.sh"
  command git -C "$upstream" add -A && command git -C "$upstream" commit -q -m second || return 1
  for case_name in locked foreign killed archive; do
    command git clone -q "$upstream" "$temp_dir/$case_name/install" || return 1
  done
  command git -C "$upstream" rm -q docker/dropped.sh && command git -C "$upstream" commit -q -m third || return 1
  git() {
    if [[ ${1:-} == clone ]]; then
      command git clone -q "$upstream" "${*: -1}"
    elif [[ $case_name == foreign ]]; then
      GIT_TEST_ASSUME_DIFFERENT_OWNER=1 command git "$@"
    else
      command git "$@"
    fi
  }

  for case_name in locked foreign killed archive; do
    install_dir="$temp_dir/$case_name/install"
    export KVS_INSTALL_DIR="$install_dir" KVS_BACKUP_DIR="$temp_dir/$case_name/backup"
    mkdir -p "$install_dir/docker/kvs-archive"
    printf 'MARIADB_PASSWORD=secret\n' >"$install_dir/docker/.env"
    python3 -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1], "w"); z.writestr("index.php", "archive\n"); z.close()' \
      "$install_dir/docker/kvs-archive/KVS_7.0.2_[example.com].zip"
    for path in "${added[@]}" docker/my-notes; do
      mkdir -p "$install_dir/${path%/*}"
      printf 'added %s\n' "$path" >"$install_dir/$path"
    done
    case $case_name in
      archive) rm -rf "$install_dir/.git" ;;
      foreign)
        # Git ignores the config of another user; the installer must too.
        printf '#!/bin/bash\ntouch %q\n' "$temp_dir/ran" >"$temp_dir/monitor"
        chmod +x "$temp_dir/monitor"
        command git -C "$install_dir" config core.fsmonitor "$temp_dir/monitor"
        ;;
      *) touch "$install_dir/.git/index.lock" ;;
    esac

    if [[ $case_name == killed ]]; then
      {
        (
          mv() {
            command mv "$@" || return
            [[ ${*: -1} != "$install_dir/docker/import" ]] || kill -KILL "$BASHPID"
          }
          dockerInstall
        ) >"$temp_dir/out" 2>&1
      } 2>/dev/null
      status=$?
      [[ $status -eq 137 ]] || fail "the installer was not killed as the files moved (status $status): $(cat "$temp_dir/out")" || return 1
    fi
    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    [[ $status -eq 0 ]] && grep -q setup-ran "$temp_dir/out" ||
      fail "the re-clone failed ($case_name, status $status): $(cat "$temp_dir/out")" || return 1
    [[ "$(command git -C "$install_dir" rev-parse HEAD)" == "$(command git -C "$upstream" rev-parse HEAD)" ]] ||
      fail "the copy was not cloned again ($case_name): $(cat "$temp_dir/out")" || return 1
    grep -qx 'MARIADB_PASSWORD=secret' "$install_dir/docker/.env" || fail "the re-clone lost the .env ($case_name)" || return 1
    for path in "${added[@]}"; do
      grep -qx "added $path" "$install_dir/$path" 2>/dev/null || fail "the re-clone lost $path ($case_name)" || return 1
    done
    [[ ! -e "$temp_dir/ran" ]] || fail "the installer ran a command of the git config of another user" || return 1
    [[ ! -e "$install_dir/docker/dropped.sh" ]] || fail "a file the repository dropped came back ($case_name)" || return 1
    if [[ $case_name == archive ]]; then
      grep -qx 'added docker/my-notes' "$install_dir".previous.??????/docker/my-notes &&
        grep -Fq "The previous copy stays in $install_dir.previous." "$temp_dir/out" && grep -Fxq '  docker/my-notes' "$temp_dir/out" ||
        fail "the file that did not move is lost or not named: $(cat "$temp_dir/out")" || return 1
      rm -rf "$install_dir".previous.??????
    else
      grep -qx 'added docker/my-notes' "$install_dir/docker/my-notes" || fail "the re-clone lost an untracked file ($case_name)" || return 1
    fi
    [[ -z "$(find "$temp_dir/$case_name" -mindepth 1 -maxdepth 1 -name 'install.*' ! -name 'install.kvs-install.lock')" ]] ||
      fail "something was left beside the installation ($case_name): $(ls -A "$temp_dir/$case_name")" || return 1
  done
}

# The shared Caddy of multi-site mode keeps the directory it was started with.
# Once the new clone took its place, that one is empty in the container: the
# reload of the setup would drop the route of every site. The container starts
# again with the routes in place, also when a killed run left it to the next
# one. A Caddy that is stopped or mounts another directory is left alone.
test_reclone_restarts_the_shared_caddy() {
  local temp_dir case_name install_dir routes
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() {
    case ${1:-} in
      pull | fetch | clone) git_that_clones_only "$@" ;;
      *) command git "$@" ;;
    esac
  }
  docker() {
    case "$*" in
      'inspect --format '*' kvs-caddy')
        case $case_name in
          mounted | killed) printf '%s\n' "$routes" ;;
          foreign) printf '%s\n' "$temp_dir" ;;
          stopped) echo ;;
          absent) return 1 ;;
        esac ;;
      'restart kvs-caddy') ls "$routes" >>"$temp_dir/$case_name/restarts" ;;
    esac
  }

  for case_name in mounted killed foreign stopped absent; do
    install_dir="$temp_dir/$case_name/install"
    routes="$install_dir/docker/multi-site/caddy/sites"
    export KVS_INSTALL_DIR="$install_dir" KVS_BACKUP_DIR="$temp_dir/$case_name/backup"
    seed_installation "$install_dir"
    command git -C "$install_dir" init -q
    command git -C "$install_dir" -c core.excludesFile= add kvs-install.sh docker/setup.sh docker/docker-compose.yml
    mkdir -p "$routes"
    printf 'route\n' >"$routes/two.example.com.caddy"
    if [[ $case_name == killed ]]; then
      {
        (
          mv() {
            command mv "$@" || return
            [[ ${*: -1} != "$install_dir" ]] || kill -KILL "$BASHPID"
          }
          dockerInstall
        ) >"$temp_dir/out" 2>&1
      } 2>/dev/null
      [[ ! -e "$temp_dir/$case_name/restarts" ]] || fail "Caddy restarted before the routes were in place" || return 1
    fi
    (dockerInstall) >"$temp_dir/out" 2>&1 || fail "the re-clone failed ($case_name): $(cat "$temp_dir/out")" || return 1
    if [[ $case_name == mounted || $case_name == killed ]]; then
      [[ "$(cat "$temp_dir/$case_name/restarts" 2>/dev/null)" == two.example.com.caddy ]] ||
        fail "Caddy kept the directory of the replaced copy ($case_name): $(cat "$temp_dir/out")" || return 1
    else
      [[ ! -e "$temp_dir/$case_name/restarts" ]] || fail "a Caddy that is not on this copy was restarted ($case_name)" || return 1
    fi
  done
}

# An installation kvsctl adopted or upgraded runs the files and the images
# of a release. The installer must refuse it before anything changes: no
# git command, no Docker install, no backup, the files, the state and the
# backups of kvsctl in place, and the way to upgrade named. A copy that is
# not a git checkout (which the installer would clone again) is refused the
# same way. Either file of kvsctl marks it, as for docker/setup.sh: the
# state alone (adopted, no release installed yet) or the release override
# alone.
test_kvsctl_managed_install_is_refused() {
  local temp_dir
  local status
  local layout
  local files
  local marker
  temp_dir=$(mktemp -d)
  trap 'rm -rf "$temp_dir"' RETURN

  git() {
    echo "git $*" >>"$temp_dir/calls"
    return 0
  }
  curl() {
    echo "curl $*" >>"$temp_dir/calls"
    return 0
  }

  for layout in checkout plain; do
    for files in release adopted override; do
      export KVS_INSTALL_DIR="$temp_dir/$layout-$files/install"
      export KVS_BACKUP_DIR="$temp_dir/$layout-$files/backup"
      seed_installation "$KVS_INSTALL_DIR"
      [[ $layout == checkout ]] || rm -rf "$KVS_INSTALL_DIR/.git"
      mkdir -p "$KVS_INSTALL_DIR/kvsctl" "$KVS_INSTALL_DIR/backups"
      printf 'backup\n' >"$KVS_INSTALL_DIR/backups/kvs-26.10.0.tar"
      if [[ $files != override ]]; then
        printf '{"current":"26.10.0"}\n' >"$KVS_INSTALL_DIR/kvsctl/state.json"
      fi
      if [[ $files != adopted ]]; then
        printf 'services: {}\n' >"$KVS_INSTALL_DIR/docker/docker-compose.release.yml"
      fi

      (dockerInstall) >"$temp_dir/out" 2>&1
      status=$?

      [[ $status -ne 0 ]] || fail "dockerInstall accepted an installation kvsctl manages ($layout, $files)" || return 1
      grep -Fq "kvsctl manages the installation in $KVS_INSTALL_DIR" "$temp_dir/out" ||
        fail "the refusal does not say why ($layout, $files): $(cat "$temp_dir/out")" || return 1
      if [[ $files == override ]]; then
        marker="$KVS_INSTALL_DIR/docker/docker-compose.release.yml"
      else
        marker="$KVS_INSTALL_DIR/kvsctl/state.json"
      fi
      grep -Fq "($marker)" "$temp_dir/out" ||
        fail "the refusal does not name the file of kvsctl it found ($layout, $files): $(cat "$temp_dir/out")" || return 1
      grep -Fq 'kvsctl upgrade' "$temp_dir/out" || fail "the refusal does not point at kvsctl upgrade ($layout, $files)" || return 1
      [[ ! -e "$temp_dir/calls" ]] || fail "the refused update still ran: $(cat "$temp_dir/calls")" || return 1
      [[ ! -e "$KVS_BACKUP_DIR" ]] || fail "the refused update backed up the user data ($layout, $files)" || return 1
      [[ -f "$KVS_INSTALL_DIR/backups/kvs-26.10.0.tar" && -f "$KVS_INSTALL_DIR/docker/.env" ]] ||
        fail "the refused update touched the backups of kvsctl or the .env ($layout, $files)" || return 1
      [[ $files == override || -f "$KVS_INSTALL_DIR/kvsctl/state.json" ]] ||
        fail "the refused update touched the state of kvsctl ($layout, $files)" || return 1
      [[ $files == adopted || -f "$KVS_INSTALL_DIR/docker/docker-compose.release.yml" ]] ||
        fail "the refused update touched the files of the release ($layout, $files)" || return 1
    done
  done
}

# kvsctl backup and kvsctl restore run on any installation, and every kvsctl
# run that changes one holds the lock in kvsctl/lock; one that did not
# finish leaves kvsctl/journal.json for kvsctl recover. The installer must
# change nothing while either holds: no git command, no Docker install, no
# backup, nothing moved, what an earlier update left aside included, and
# the reason named, for the journal with the way out when recover leaves the
# run to be finished by hand. A run that holds the lock while its journal is
# there is running, not interrupted. A check that cannot take the lock
# (flock fails) cannot tell, and stops too. A lock no run holds stops
# nothing (the other cases of this suite run with one), nor one held shared,
# as kvsctl status holds it while it reads. An update that goes on holds the
# lock shared until it ends, the setup it runs included, so a kvsctl run
# started meanwhile, which takes it exclusive, is refused; on an
# installation kvsctl never ran on the lock file is made as kvsctl makes it.
test_a_kvsctl_run_is_refused() {
  local temp_dir
  local status
  local layout
  local state
  local before
  local expected
  temp_dir=$(mktemp -d)
  trap 'exec 9<&-; rm -rf "$temp_dir"' RETURN

  git() {
    echo "git $*" >>"$temp_dir/calls"
    return 0
  }
  curl() {
    echo "curl $*" >>"$temp_dir/calls"
    return 0
  }

  for layout in checkout plain; do
    for state in running interrupted both; do
      export KVS_INSTALL_DIR="$temp_dir/$layout-$state/install"
      export KVS_BACKUP_DIR="$temp_dir/$layout-$state/backup"
      seed_installation "$KVS_INSTALL_DIR"
      [[ $layout == checkout ]] || rm -rf "$KVS_INSTALL_DIR/.git"
      seed_kvsctl_data "$KVS_INSTALL_DIR"
      [[ $state == running ]] || printf '{"action":"restore"}\n' >"$KVS_INSTALL_DIR/kvsctl/journal.json"
      # The backups an update killed outright left aside stay there too.
      mkdir "$KVS_INSTALL_DIR.kvsctl.Ab12Cd"
      mv "$KVS_INSTALL_DIR/backups" "$KVS_INSTALL_DIR.kvsctl.Ab12Cd/"
      before=$(find "$temp_dir/$layout-$state" -printf '%p %i %s\n' | sort)
      if [[ $state == interrupted ]]; then
        expected="An interrupted kvsctl run left $KVS_INSTALL_DIR/kvsctl/journal.json: run 'kvsctl recover' first. Where recover says to finish by hand and that takes this installer, remove that file, then run the installer again. Nothing was changed."
      else
        expected="kvsctl is running on the installation in $KVS_INSTALL_DIR (it holds $KVS_INSTALL_DIR/kvsctl/lock): wait until it is done; 'kvsctl status' shows what it does. Nothing was changed."
        # Held as kvsctl holds it, on a descriptor of its own.
        exec 9<"$KVS_INSTALL_DIR/kvsctl/lock"
        flock --exclusive 9 || fail "the lock could not be taken" || return 1
      fi

      (dockerInstall) >"$temp_dir/out" 2>&1
      status=$?
      exec 9<&-

      [[ $status -ne 0 ]] || fail "dockerInstall went on beside kvsctl ($layout, $state)" || return 1
      grep -Fq "$expected" "$temp_dir/out" ||
        fail "the refusal does not say why ($layout, $state): $(cat "$temp_dir/out")" || return 1
      [[ ! -e "$temp_dir/calls" ]] || fail "the refused update still ran ($layout, $state): $(cat "$temp_dir/calls")" || return 1
      [[ "$(find "$temp_dir/$layout-$state" -printf '%p %i %s\n' | sort)" == "$before" ]] ||
        fail "the refused update changed the installation ($layout, $state): $(find "$temp_dir/$layout-$state")" || return 1
    done
  done

  # An update killed while it had the files of kvsctl aside kept the
  # journal there: they come back first, and the journal stops the update.
  export KVS_INSTALL_DIR="$temp_dir/aside/install"
  export KVS_BACKUP_DIR="$temp_dir/aside/backup"
  seed_installation "$KVS_INSTALL_DIR"
  seed_kvsctl_data "$KVS_INSTALL_DIR"
  printf '{"action":"restore"}\n' >"$KVS_INSTALL_DIR/kvsctl/journal.json"
  mkdir "$KVS_INSTALL_DIR.kvsctl.Ef34Gh"
  mv "$KVS_INSTALL_DIR/backups" "$KVS_INSTALL_DIR/kvsctl" "$KVS_INSTALL_DIR.kvsctl.Ef34Gh/"
  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?
  [[ $status -ne 0 ]] || fail "dockerInstall went on after it brought back the journal of a kvsctl run" || return 1
  grep -Fq "An interrupted kvsctl run left $KVS_INSTALL_DIR/kvsctl/journal.json: run 'kvsctl recover' first." "$temp_dir/out" ||
    fail "the journal brought back does not stop the update: $(cat "$temp_dir/out")" || return 1
  [[ -f "$KVS_INSTALL_DIR/kvsctl/journal.json" && -f "$KVS_INSTALL_DIR/backups/backup-unknown-20261007-010000.tar" &&
    ! -e "$KVS_INSTALL_DIR.kvsctl.Ef34Gh" ]] ||
    fail "the files of kvsctl did not come back: $(find "$temp_dir/aside")" || return 1
  [[ ! -e "$temp_dir/calls" && ! -e "$KVS_BACKUP_DIR" ]] ||
    fail "the update went on after the journal came back: $(cat "$temp_dir/calls" 2>/dev/null)" || return 1

  # A flock that fails other than on a held lock, as when it cannot open the
  # file: the update stops and says why.
  export KVS_INSTALL_DIR="$temp_dir/unknown/install"
  export KVS_BACKUP_DIR="$temp_dir/unknown/backup"
  seed_installation "$KVS_INSTALL_DIR"
  seed_kvsctl_data "$KVS_INSTALL_DIR"
  before=$(find "$temp_dir/unknown" -printf '%p %i %s\n' | sort)
  flock() { return 66; }
  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?
  unset -f flock
  [[ $status -ne 0 ]] || fail "dockerInstall went on although it could not tell whether kvsctl runs" || return 1
  grep -Fq "Could not tell whether kvsctl is running: flock $KVS_INSTALL_DIR/kvsctl/lock failed with status 66. Nothing was changed." "$temp_dir/out" ||
    fail "the refusal does not say the check could not tell: $(cat "$temp_dir/out")" || return 1
  [[ ! -e "$temp_dir/calls" ]] || fail "the update went on although it could not tell whether kvsctl runs: $(cat "$temp_dir/calls")" || return 1
  [[ "$(find "$temp_dir/unknown" -printf '%p %i %s\n' | sort)" == "$before" ]] ||
    fail "the refused update changed the installation (unknown): $(find "$temp_dir/unknown")" || return 1

  # Held shared, as kvsctl status holds it while it reads: no run, and the
  # update goes on.
  export KVS_INSTALL_DIR="$temp_dir/watched/install"
  export KVS_BACKUP_DIR="$temp_dir/watched/backup"
  seed_installation "$KVS_INSTALL_DIR"
  seed_kvsctl_data "$KVS_INSTALL_DIR"
  printf '#!/bin/bash\necho setup-ran\n' >"$KVS_INSTALL_DIR/docker/setup.sh"
  exec 9<"$KVS_INSTALL_DIR/kvsctl/lock"
  flock --shared 9 || fail "the lock could not be taken shared" || return 1
  (dockerInstall) >"$temp_dir/out" 2>&1
  status=$?
  exec 9<&-
  [[ $status -eq 0 ]] || fail "dockerInstall stopped beside a shared hold of the kvsctl lock (status $status): $(cat "$temp_dir/out")" || return 1
  grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run beside a shared hold of the kvsctl lock: $(cat "$temp_dir/out")" || return 1
  rm -f "$temp_dir/calls"

  # Without kvsctl the update goes on, as before kvsctl, and so does one
  # with a lock no run holds; both hold the lock while the setup runs, and
  # let it go when they end.
  for state in none idle; do
    export KVS_INSTALL_DIR="$temp_dir/$state/install"
    export KVS_BACKUP_DIR="$temp_dir/$state/backup"
    seed_installation "$KVS_INSTALL_DIR"
    [[ $state == none ]] || seed_kvsctl_data "$KVS_INSTALL_DIR"
    printf '#!/bin/bash\necho setup-ran\nif [[ ! -e %q ]]; then echo kvsctl-lock-missing\nelif /usr/bin/flock --exclusive --nonblock %q true; then echo kvsctl-lock-free\nelse echo kvsctl-lock-held\nfi\n' \
      "$KVS_INSTALL_DIR/kvsctl/lock" "$KVS_INSTALL_DIR/kvsctl/lock" >"$KVS_INSTALL_DIR/docker/setup.sh"
    (dockerInstall) >"$temp_dir/out" 2>&1
    status=$?
    [[ $status -eq 0 ]] || fail "dockerInstall failed on an installation kvsctl does not run on ($state, status $status): $(cat "$temp_dir/out")" || return 1
    grep -q 'setup-ran' "$temp_dir/out" || fail "the Docker setup did not run ($state): $(cat "$temp_dir/out")" || return 1
    grep -Fxq 'kvsctl-lock-held' "$temp_dir/out" ||
      fail "a kvsctl run could take the lock while the installer ran ($state): $(cat "$temp_dir/out")" || return 1
    /usr/bin/flock --exclusive --nonblock "$KVS_INSTALL_DIR/kvsctl/lock" true ||
      fail "the installer kept the kvsctl lock after it ended ($state)" || return 1
    if [[ $state == none && "$(stat -c %a "$KVS_INSTALL_DIR/kvsctl" "$KVS_INSTALL_DIR/kvsctl/lock" | tr '\n' ' ')" != '750 600 ' ]]; then
      fail "the installer made the kvsctl lock with other modes than kvsctl: $(stat -c %a "$KVS_INSTALL_DIR/kvsctl" "$KVS_INSTALL_DIR/kvsctl/lock" | tr '\n' ' ')" || return 1
    fi
    rm -f "$temp_dir/calls"
  done
}

run_test() {
  local name="$1"
  local function_name="$2"

  if ("$function_name"); then
    echo "PASS: $name"
    return 0
  fi
  echo "FAIL: $name" >&2
  return 1
}

failures=0
run_test "only recognized install directories are accepted" test_install_directory_contents || failures=$((failures + 1))
run_test "install directory on a mount" test_install_directory_on_a_mount || failures=$((failures + 1))
run_test "concurrent installers leave the active clone alone" test_concurrent_installers_leave_the_active_clone_alone || failures=$((failures + 1))
run_test "unreachable remote keeps the installed copy" test_unreachable_remote_keeps_the_installed_copy || failures=$((failures + 1))
run_test "successful re-clone replaces the copy and restores user data" test_successful_reclone_replaces_the_copy_and_restores_user_data || failures=$((failures + 1))
run_test "rewritten branch keeps the files the setup wrote" test_rewritten_branch_keeps_the_files_the_setup_wrote || failures=$((failures + 1))
run_test "a copy of a branch stays on it" test_a_branch_copy_stays_on_its_branch || failures=$((failures + 1))
run_test "a new clone keeps the files added to the copy" test_reclone_keeps_the_files_added_to_the_copy || failures=$((failures + 1))
run_test "a new clone restarts the shared Caddy" test_reclone_restarts_the_shared_caddy || failures=$((failures + 1))
run_test "an installation right below / is cloned again" test_reclone_right_below_the_root_directory || failures=$((failures + 1))
run_test "the backup directory of the operator is left as it was" test_backup_directory_of_the_operator || failures=$((failures + 1))
run_test "a broken staged archive is refused" test_a_broken_staged_archive_is_refused || failures=$((failures + 1))
run_test "an installation kvsctl manages is refused" test_kvsctl_managed_install_is_refused || failures=$((failures + 1))
run_test "a kvsctl run in progress or cut short is refused" test_a_kvsctl_run_is_refused || failures=$((failures + 1))
run_test "a new clone keeps the backups and the logs of kvsctl" test_reclone_keeps_the_backups_and_logs_of_kvsctl || failures=$((failures + 1))
run_test "files of kvsctl that cannot move stop the new clone" test_kvsctl_data_that_cannot_move_stops_the_reclone || failures=$((failures + 1))
run_test "files of kvsctl that cannot move back are named" test_kvsctl_data_that_cannot_move_back_is_named || failures=$((failures + 1))
run_test "a failed swap puts the files of kvsctl back" test_failed_swap_puts_the_kvsctl_data_back || failures=$((failures + 1))
run_test "an interrupted swap moves the files of kvsctl back" test_interrupted_swap_moves_the_kvsctl_data_back || failures=$((failures + 1))
run_test "a killed swap is finished by the next run" test_killed_swap_is_finished_by_the_next_run || failures=$((failures + 1))
run_test "a signal to the whole run moves the files of kvsctl back" test_a_signal_to_the_whole_run_moves_the_kvsctl_data_back || failures=$((failures + 1))
run_test "the tee of the log ignores Ctrl-C" test_the_log_tee_ignores_ctrl_c || failures=$((failures + 1))
run_test "the log is readable by root only" test_the_log_is_readable_by_root_only || failures=$((failures + 1))
run_test "a later run moves back what an update left aside" test_a_later_run_moves_back_what_an_update_left_aside || failures=$((failures + 1))

if ((failures != 0)); then
  echo "$failures test(s) failed" >&2
  exit 1
fi

echo "All Docker re-clone tests passed"
