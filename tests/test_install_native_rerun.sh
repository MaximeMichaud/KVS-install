#!/bin/bash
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

run_case "an interrupted extraction is finished by the next run" interrupted_extraction_is_finished

((failures == 0)) || { echo "$failures case(s) failed" >&2; exit 1; }
echo "All native re-run cases passed"
