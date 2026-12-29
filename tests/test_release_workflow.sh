#!/bin/bash
# shellcheck disable=SC2016  # The patterns are literal lines of the workflows.
# The release workflow cannot run outside GitHub, so this checks the wiring
# that once went wrong or that a release depends on: nothing is built before
# the tests of the tagged commit pass, and the same tests run on every pull
# request, the release scripts on the coreutils of the runner too, with
# govulncheck for kvsctl, whose tests also run on a change of the stack
# files they read and compare the .env reading of kvsctl with docker
# compose; the signing keys and the manifest the release extends
# are checked before any image is pushed; the bundle pins every image
# by digest, the manifest records the commit, the notes, the highlights and
# the minimums of .github/release.env, a second signing key is optional, the
# previous manifest is checked with the API token and the new one against
# the keys kvsctl ships with, then read by the kvsctl of the release, before
# anything is published, a candidate gets its assets as a draft, two runs
# never publish at once, the matrix builds php-fpm and cron for the same PHP
# series, only linux/amd64 binaries are built, the Go toolchain is exactly
# the one cli/go.mod names, and the lock of the base images is checked every
# week. Every check main requires before a pull request merges starts on
# every pull request, under the name the protection of main asks for, and
# every integration suite of tests/ runs in one of the workflows.
#
# The jobs, steps and triggers are read as YAML, where GitHub reads them, so
# a trigger left in a comment, a condition on a job or a step, or a test
# allowed to fail is caught, not taken for the line it once was. A step the
# release relies on is compared line by line, so a check turned off by an
# "|| true" at the end of a line is caught as well.
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RELEASE="$ROOT_DIR/.github/workflows/release.yml"
TESTS="$ROOT_DIR/.github/workflows/tests.yml"
GO="$ROOT_DIR/.github/workflows/go.yml"
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || fail "jq is required"
python3 -c 'import yaml' 2>/dev/null ||
    fail "python3 with PyYAML (python3-yaml) is required to read the workflows"

has() {
    local file=$1 pattern=$2 why=$3
    grep -Fq -- "$pattern" "$file" || fail "$why: '$pattern' is missing from ${file#"$ROOT_DIR"/}"
}

# A workflow as JSON. PyYAML reads the key "on" as true, a YAML 1.1 boolean,
# so it gets its name back.
workflow_json() {
    python3 -c '
import json
import sys

import yaml

with open(sys.argv[1], encoding="utf-8") as source:
    workflow = yaml.safe_load(source)
if True in workflow:
    workflow["on"] = workflow.pop(True)
json.dump(workflow, sys.stdout)
' "$1"
}
release=$(workflow_json "$RELEASE")
tests=$(workflow_json "$TESTS")
go=$(workflow_json "$GO")

# holds <workflow> <why> <jq filter> [jq option...]: the filter is true.
holds() {
    local json=$1 why=$2 filter=$3
    shift 3
    jq -e "$@" "$filter" <<<"$json" >/dev/null || fail "$why"
}

# A job of the gate runs whatever happened before it and fails the run when
# it fails: no condition, which always() would turn into a job that runs
# after failed tests, and no continue-on-error.
unconditional_job() {
    local json=$1 name=$2 job=$3
    holds "$json" "the $job job of $name must run on no condition and fail when it fails" \
        '.jobs[$job] | (has("if") or has("continue-on-error")) | not' --arg job "$job"
}

# So does every step of a test job, in the default shell, which stops at the
# first command that fails.
unconditional_steps() {
    local json=$1 name=$2 job=$3
    holds "$json" "no step of the $job job of $name may be skipped, allowed to fail or given a shell" \
        '[.jobs[$job].steps[] | select(has("if") or has("continue-on-error") or has("shell"))] == []' \
        --arg job "$job"
}

unconditional_job "$release" release.yml prepare
holds "$release" "prepare must start with the release ref check" \
    '.jobs.prepare | (has("needs") | not) and .steps[0].name == "require a tag"'
guard=$(jq -er '.jobs.prepare.steps[0].run' <<<"$release")
if message=$(GITHUB_REF_TYPE=branch bash -e -c "$guard" 2>&1); then
    fail "prepare accepted a branch"
fi
[[ "$message" == *"A release requires a tag"* ]] || fail "prepare did not explain why a branch was refused"
GITHUB_REF_TYPE=tag bash -e -c "$guard" || fail "prepare refused a tag"
holds "$release" "a release must target the workflow commit" \
    'any(.jobs.publish.steps[]; (.uses // "" | startswith("softprops/action-gh-release@"))
        and .with.target_commitish == "${{ github.sha }}")'
# The tests gate everything that leaves the runner.
holds "$release" "the release must run the kvsctl tests" '.jobs.go.uses == "./.github/workflows/go.yml"'
holds "$release" "the release must run the shell suites" '.jobs.suites.uses == "./.github/workflows/tests.yml"'
for job in go suites; do
    holds "$release" "$job must run independently on tags and propagate failures" \
        '.jobs[$job] | .if == $tag and (has("needs") or has("continue-on-error") | not)' \
        --arg job "$job" --arg tag "github.ref_type == 'tag'"
done
for job in keys images cli publish; do
    unconditional_job "$release" release.yml "$job"
done
for job in prepare keys images cli; do
    unconditional_steps "$release" release.yml "$job"
done
# The publish job too, but for its two steps that are conditional on
# purpose: the keys are removed whatever happened before, and a candidate
# is published by a step of its own.
holds "$release" "no step of the publish job may be skipped, allowed to fail or given a shell, but the removal of the keys and the publication of a candidate" \
    '[.jobs.publish.steps[] | select(has("continue-on-error") or has("shell")
        or (has("if") and ((.if == "always()" and .run == $forget)
            or (.if == $candidate and .run == $publish) | not)))] == []' \
    --arg forget 'rm -f "${RUNNER_TEMP}/release.key" "${RUNNER_TEMP}/release-next.key"' \
    --arg candidate "needs.prepare.outputs.prerelease == 'true'" \
    --arg publish 'gh release edit "$TAG" --repo "$GITHUB_REPOSITORY" --draft=false --latest=false'
for job in images cli publish; do
    holds "$release" "the $job job must wait for the go and suites jobs" \
        '(["go", "suites"] - (.jobs[$job].needs | if type == "string" then [.] else . end)) == []' \
        --arg job "$job"
done
holds "$go" "the release must be able to call the kvsctl tests" '.on | has("workflow_call")'
holds "$tests" "the release must be able to call the shell suites" '.on | has("workflow_call")'
holds "$tests" "the shell suites must run on every pull request, with no filter" \
    '.on | has("pull_request") and .pull_request == null'
holds "$tests" "the shell suites must run on a push to any branch" '.on.push == {"branches": ["**"]}'
unconditional_job "$tests" tests.yml suites
unconditional_steps "$tests" tests.yml suites
unconditional_job "$go" go.yml build
unconditional_steps "$go" go.yml build
# As uid 1000, which the scripts the suites exercise give the site's files
# to, and the runner user is not (tests/test_release_suites_user.sh).
holds "$tests" "the shell suites must run every suite as uid 1000, with CI set" \
    'any(.jobs.suites.steps[]; .run == ".github/scripts/as-uid-1000.sh tests/run.sh"
        and (.env.CI | tostring) == "true")'
holds "$tests" "both exporter suites must run on Bash 4.2" \
    'any(.jobs.suites.steps[]; .run == $run)' \
    --arg run "docker run --rm --network none --user 1000:1000 -v \"\$PWD:/src:ro\" -w /src centos:7.9.2009@sha256:be65f488b7764ad3638f236b7b515b3678369a5124c47b8d32916d6487418ea4 bash -c 'bash tests/test_kvs_export.sh && DURABLE_PUBLISH_KINDS=export bash tests/test_durable_publish.sh'"
holds "$tests" "the Dockerfiles must be checked against the lock" \
    'any(.jobs.suites.steps[]; .run == "./docker/bin/resolve-bases.sh --check-dockerfiles")'
# The integration suites, in a job of their own, the same way.
unconditional_job "$tests" tests.yml integration
unconditional_steps "$tests" tests.yml integration
holds "$tests" "the integration suites must run as uid 1000, with CI set" \
    'any(.jobs.integration.steps[]; .run == ".github/scripts/as-uid-1000.sh tests/run-integration.sh"
        and (.env.CI | tostring) == "true")'
unconditional_job "$tests" tests.yml compatibility
unconditional_steps "$tests" tests.yml compatibility
holds "$tests" "the exporter must run with BusyBox as uid 1000" \
    'any(.jobs.compatibility.steps[]; (.run // "") | test("^docker run --rm --network none --user 1000:1000 .* bash:5\\.2@sha256:[a-f0-9]{64} bash tests/test_kvs_export.sh --busybox /bin/busybox$"))'
holds "$tests" "the parser suite must use the verified PHP 7.4 runtime" \
    'any(.jobs.compatibility.steps[]; .env.PROJECT_URL_PHP_VERSION == "7.4"
         and (.run | contains("php:7.4-cli@sha256:"))
         and (.run | contains("php7.4 -r "+$quote+"exit(PHP_VERSION_ID >= 70400 && PHP_VERSION_ID < 70500 ? 0 : 1);"+$quote))
         and (.run | endswith("tests/test_install_project_url.sh\n")))' --arg quote "'"
# Each one runs from tests/run.sh, from the list of tests/run-integration.sh,
# or from a step of the docker images workflow, on the images it builds: a
# suite added to tests/ and to none of them would never run.
docker=$(workflow_json "$ROOT_DIR/.github/workflows/docker.yml")
listed=$(sed -n '/^suites=($/,/^)$/s/^ *\(integration_[^ ]*\)$/\1/p' "$ROOT_DIR/tests/run-integration.sh")
[ -n "$listed" ] || fail "tests/run-integration.sh lists no suite"
for suite in "$ROOT_DIR"/tests/integration_*; do
    name=${suite##*/}
    grep -Fxq "$name" <<<"$listed" && continue
    grep -Fxq "    \"\$TEST_DIR/$name\"" "$ROOT_DIR/tests/run.sh" && continue
    jq -e --arg run "tests/$name" 'any(.jobs[].steps[]?; (.run // "") | contains($run))' \
        <<<"$docker" >/dev/null && continue
    jq -e --arg run "tests/$name" 'any(.jobs[].steps[]?; (.run // "") | contains($run))' \
        <<<"$tests" >/dev/null && continue
    fail "no workflow runs tests/$name: list it in tests/run-integration.sh"
done
unconditional_job "$tests" tests.yml mysql-dumps
unconditional_steps "$tests" tests.yml mysql-dumps
holds "$tests" "test both source releases with a real dump and required images" \
    '.jobs["mysql-dumps"] | (.strategy.matrix.source_image | map(split("@")[0]) | sort) == ["mysql:5.7.44","mysql:8.4"]
     and any(.steps[]; .env.SOURCE_IMAGE == "${{ matrix.source_image }}"
        and .run == "tests/integration_mysql_dump.sh --pull \"$SOURCE_IMAGE\"")'
# A cleanup error must not hide the start error or skip later removals.
(
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    export removals="$work/removals"
    mkdir "$work/tmp"
    # shellcheck disable=SC2329  # Exported to the integration suite.
    docker() {
        case $1 in
            info|image) return 0 ;;
            create) if [[ "$*" == *MYSQL_DATABASE=* ]]; then echo src; else echo dest; fi ;;
            start) return 37 ;;
            rm) echo "$*" >> "$removals"; [[ $3 != src ]] || return 19 ;;
            *) return 99 ;;
        esac
    }
    export -f docker
    source_image=$(jq -er '.jobs["mysql-dumps"].strategy.matrix.source_image[0]' <<<"$tests")
    status=0
    TMPDIR="$work/tmp" bash "$ROOT_DIR/tests/integration_mysql_dump.sh" "$source_image" || status=$?
    [[ $status == 37 ]] || fail "cleanup changed the start status to $status"
    printf '%s\n' 'rm -fv src' 'rm -fv dest' | cmp - "$removals"
    [[ -z $(ls -A "$work/tmp") ]] || fail 'cleanup left the MySQL dump directory behind'
)
# An integration run must not report success if its pinned database is absent.
if storage_image_log=$(
    # shellcheck disable=SC2329  # Exported to the suite.
    docker() { [[ "$1 $2" = "image inspect" ]] || exit 99; return 1; }
    export -f docker
    CI=true bash "$ROOT_DIR/tests/integration_storage_url_lines.sh" 2>&1
); then
    fail "the storage URL suite skipped its missing image in CI"
fi
grep -Fq 'require the pinned MariaDB 11.4 image' <<< "$storage_image_log" ||
    fail "the storage URL suite did not explain its missing image"
echo "PASS: every integration suite runs in CI"
holds "$go" "the kvsctl tests must run, with the race detector" \
    'any(.jobs.build.steps[]; .run == "go test -race ./...")'
holds "$go" "govulncheck must check kvsctl, in a version of its own" \
    'any(.jobs.build.steps[]; .run // "" | test("^go run golang.org/x/vuln/cmd/govulncheck@v[0-9]+\\.[0-9]+\\.[0-9]+ \\./\\.\\.\\.$"))'
# The kvsctl tests read these files of the repository: the dump and replay
# tests run the MariaDB of the lock, the .env tests read the example, which
# they compare with docker compose, and the entrypoints, and a test runs the
# publish check on the compose file, the lock and release.env through
# release-images.sh. The backup tests run the real PHP migration from init.
# A push that changes one of them runs the kvsctl tests
# too. A pull request runs them whatever it changes: main requires their
# check before a pull request merges, and a check that never starts would
# hold it forever.
holds "$go" "the kvsctl tests must run on a push that changes kvsctl or a file of the repository they read" \
    '($read - .on.push.paths) == []' \
    --argjson read '["cli/**", "docker/images.lock", "docker/docker-compose.yml", "docker/.env.example", "docker/php/docker-entrypoint.sh", "docker/cron/docker-entrypoint.sh", "docker/init/lib/private-backups.php", ".github/release.env", ".github/scripts/release-images.sh"]'
holds "$go" "the kvsctl tests need a PHP CLI with fsync for backup migration" \
    '.jobs.build.steps
        | (map((.run // "") | contains("php -n -r") and contains("function_exists(\"fsync\")")) | index(true)) as $php
        | (map(.run == "go test -race ./...") | index(true)) as $test
        | $php != null and $test != null and $php < $test'
holds "$go" "the kvsctl tests must run on every pull request, with no filter" \
    '.on | has("pull_request") and .pull_request == null'
# The test that reads the example runs only with KVSCTL_COMPOSE_PARITY=1,
# and skips where there is no docker compose, which a step before the tests
# has to find instead.
holds "$go" "the kvsctl tests must run with KVSCTL_COMPOSE_PARITY=1, after a step that wants docker compose" \
    '.jobs.build.steps
        | (map(.run == "docker compose version") | index(true)) as $compose
        | (map(.run == "go test -race ./..." and ((.env.KVSCTL_COMPOSE_PARITY // "") | tostring) == "1")
            | index(true)) as $test
        | $compose != null and $test != null and $compose < $test'
dotenv_test="$ROOT_DIR/cli/internal/dotenv/dotenv_test.go"
if ! grep -Fq 'os.Getenv("KVSCTL_COMPOSE_PARITY") != "1"' "$dotenv_test" ||
    ! grep -Fq 'filepath.Join("..", "..", "..", "docker", ".env.example")' "$dotenv_test"; then
    fail "${dotenv_test#"$ROOT_DIR"/} must read docker/.env.example when KVSCTL_COMPOSE_PARITY is 1, which the kvsctl workflow sets"
fi
# The release jobs run the scripts on the coreutils of the runner, uutils
# from Ubuntu 26.04 on, which the suites job replaces with GNU coreutils.
unconditional_job "$tests" tests.yml release-scripts
unconditional_steps "$tests" tests.yml release-scripts
holds "$tests" "the release script suites must run on the coreutils of the runner, with CI set" \
    '(.jobs["release-scripts"].steps | any(.run // "" | contains("coreutils")) | not)
        and any(.jobs["release-scripts"].steps[]; (.run // "" | contains("for suite in tests/test_release_*.sh; do"))
            and (.env.CI | tostring) == "true")'
echo "PASS: the tests of the tagged commit gate the images, the binaries and the release"

# The signing keys are checked in the release environment, and the manifest
# the release extends in the prepare job, before any image is pushed.
holds "$release" "the keys job must read both signing keys in the release environment, after prepare" \
    '.jobs.keys.environment == "release" and .jobs.keys.needs == "prepare"
        and any(.jobs.keys.steps[]; .run == "./.github/scripts/release-signing-keys.sh"
            and .env.KVSCTL_RELEASE_KEY == "${{ secrets.KVSCTL_RELEASE_KEY }}"
            and .env.KVSCTL_RELEASE_KEY_NEXT == "${{ secrets.KVSCTL_RELEASE_KEY_NEXT }}")'
holds "$release" "Go must be set up before the keys job reads the secrets with kvsctl-release" \
    '.jobs.keys.steps | (map(.uses // "" | startswith("actions/setup-go@")) | index(true)) as $go
        | (map(.run == "./.github/scripts/release-signing-keys.sh") | index(true)) as $keys
        | $go != null and $keys != null and $go < $keys'
holds "$release" "the images job must wait for the signing keys" '.jobs.images.needs | index("keys") != null'
holds "$release" "the prepare job must check the manifest the release extends, with the API token" \
    'any(.jobs.prepare.steps[]; .name == "the previous manifest" and .env.GH_TOKEN == "${{ secrets.GITHUB_TOKEN }}"
        and .run == $run)' \
    --arg run './.github/scripts/verify-manifest.sh \
  "https://github.com/${GITHUB_REPOSITORY}/releases/latest/download" \
  "${RUNNER_TEMP}/previous.json"
./.github/scripts/release-previous.sh "${RUNNER_TEMP}/previous.json"
'
holds "$release" "Go must be set up before the prepare job verifies the previous manifest" \
    '.jobs.prepare.steps | (map(.uses // "" | startswith("actions/setup-go@")) | index(true)) as $go
        | (map(.name == "the previous manifest") | index(true)) as $previous
        | $go != null and $previous != null and $go < $previous'
holds "$release" "the prepare job must validate the cache migration minimum after reading the previous manifest" \
    '.jobs.prepare.steps | (map(.name == "the previous manifest") | index(true)) as $previous
        | (map(.name == "check the cache migration minimum" and .run == $run
            and .["working-directory"] == "cli" and .env.VERSION == "${{ steps.version.outputs.version }}") | index(true)) as $cache
        | $previous != null and $cache != null and $previous < $cache' \
    --arg run '. ../.github/release.env
arguments=(--version "$VERSION" --cache-routing "${CACHE_ROUTING:-}" --kvsctl-min "${KVSCTL_MIN:-}")
if [ -f "${RUNNER_TEMP}/previous.json" ]; then
  arguments+=(--previous "${RUNNER_TEMP}/previous.json")
fi
go run ./cmd/kvsctl-release check-cache-routing "${arguments[@]}"
'
holds "$release" "the images job must wait for the cache migration preflight" '.jobs.images.needs | index("prepare") != null'
echo "PASS: the signing keys and the previous manifest are checked before any image is pushed"

has "$RELEASE" './.github/scripts/release-env.sh "$VERSION"' "the prepare job must check release.env"
has "$RELEASE" '--images "$images" --digests "$digests" --out "$bundle"' "the bundle must pin every image by digest"
has "$RELEASE" 'commit=$(git rev-parse --verify "refs/tags/${TAG}^{commit}")' "the commit must be read on a line of its own"
has "$RELEASE" '--repo .. --ref "refs/tags/$TAG" --version "$VERSION"' "the bundle must come from the release tag"
has "$RELEASE" '--commit "$commit"' "the manifest must record the commit"
has "$RELEASE" '--notes "$NOTES"' "the manifest must carry NOTES"
for knob in MIN_FROM DATABASE ONE_WAY KVS_MIN KVSCTL_MIN COMPOSE_MIN ANNOUNCE_KEY HIGHLIGHT_1 HIGHLIGHT_2 HIGHLIGHT_3; do
    has "$RELEASE" "\"\$${knob}\"" "the publish job must read $knob"
done
has "$RELEASE" 'arguments+=(--kvsctl-min "$KVSCTL_MIN")' "the manifest must carry KVSCTL_MIN"
has "$RELEASE" 'arguments+=(--highlight "$highlight")' "the manifest must carry the highlights"
has "$RELEASE" 'KVSCTL_RELEASE_KEY_NEXT: ${{ secrets.KVSCTL_RELEASE_KEY_NEXT }}' "the second signing key must be read"
has "$RELEASE" 'arguments+=(--key "${RUNNER_TEMP}/release-next.key")' "the second signing key must sign"
# Byte for byte, the way the keys job reads them.
has "$RELEASE" 'printf '"'"'%s'"'"' "$KVSCTL_RELEASE_KEY" > "${RUNNER_TEMP}/release.key"' "the signing key must be written as the secret holds it"
has "$RELEASE" 'printf '"'"'%s'"'"' "$KVSCTL_RELEASE_KEY_NEXT" > "${RUNNER_TEMP}/release-next.key"' "the second signing key must be written as the secret holds it"
has "$RELEASE" 'keys=$(../.github/scripts/release-public-keys.sh)' "the new manifest must be checked against the embedded keys"
has "$RELEASE" 'go run ./cmd/kvsctl-release verify --all' "every signature must match a key kvsctl ships with"
has "$RELEASE" 'rm -f "${RUNNER_TEMP}/release.key" "${RUNNER_TEMP}/release-next.key"' "both keys must be removed"
holds "$release" "all tags must share a queue separate from branches and let active runs finish" \
    '.concurrency.group == "${{ github.ref_type == '"'"'tag'"'"' && '"'"'release'"'"' || '"'"'release-branch'"'"' }}" and .concurrency["cancel-in-progress"] == false'
has "$RELEASE" '--ignore-tags . --strip header' "the notes must be one section"
holds "$release" "the notes must start at the previous published release, read from the verified manifest" \
    '.jobs.prepare.steps | (map(.name == "the previous manifest") | index(true)) as $previous
        | (map(.id == "range" and .run == $run) | index(true)) as $range
        | $previous != null and $range != null and $previous < $range' \
    --arg run './.github/scripts/release-notes-range.sh "$TAG" "${RUNNER_TEMP}/previous.json" >> "$GITHUB_OUTPUT"'
# The earlier action fetched its binary before reviewed notes could be selected.
holds "$release" "only the verified fallback may install git-cliff" \
    'all(.jobs.prepare.steps[]; (.uses // "" | startswith("orhun/git-cliff-action@") | not))'
notes_step=$(jq -er '.jobs.prepare.steps[] | select(.name == "release notes"
    and .env.TAG == "${{ steps.version.outputs.tag }}" and .env.RANGE == "${{ steps.range.outputs.value }}") | .run' <<<"$release")
notes_dir=$(mktemp -d "${TMPDIR:-/var/tmp}/kvs-release-notes.XXXXXX")
trap 'rm -rf "$notes_dir"' EXIT
(
    cd "$notes_dir"
    mkdir -p .github/release-notes bin package/git-cliff-2.14.2
    export GITHUB_SERVER_URL=https://release.test RUNNER_TEMP="$PWD" TAG=26.10.2 RANGE='refs/tags/26.10.1..refs/tags/26.10.2'
    export PATH="$PWD/bin:$PATH"
    cat > bin/curl <<'STUB'
#!/bin/bash
set -eu
echo download >> downloads
[[ $# = 4 && $1 = -fsSL && $2 = -o && $4 = "$GITHUB_SERVER_URL/orhun/git-cliff/releases/download/v2.14.2/git-cliff-2.14.2-x86_64-unknown-linux-gnu.tar.gz" ]]
cp fixture.tar.gz "$3"
STUB
    cat > package/git-cliff-2.14.2/git-cliff <<'STUB'
#!/bin/bash
printf '%s\n' "$@"
STUB
    chmod +x bin/curl package/git-cliff-2.14.2/git-cliff
    tar -czf fixture.tar.gz -C package git-cliff-2.14.2
    real_tar=$(command -v tar)
    printf '#!/bin/sh\necho extract >> extractions\nexec "%s" "$@"\n' "$real_tar" > bin/tar
    chmod +x bin/tar
    printf 'Reviewed operator notes\n' > ".github/release-notes/$TAG.md"
    bash -e -c "$notes_step"
    cmp ".github/release-notes/$TAG.md" RELEASE_NOTES.md
    : > ".github/release-notes/$TAG.md"
    if bash -e -c "$notes_step"; then fail 'empty reviewed notes were accepted'; fi
    [ ! -e downloads ] || fail 'reviewed notes caused a download'
    rm ".github/release-notes/$TAG.md" RELEASE_NOTES.md
    if bash -e -c "$notes_step" >log 2>&1; then fail 'incorrect git-cliff checksum was accepted'; fi
    grep -Fq 'git-cliff archive checksum mismatch' log || fail 'missing checksum diagnostic'
    [ ! -e extractions ] || fail 'unchecked archive was extracted'
    # Substitute only the fixture archive's digest, leaving the verifier intact.
    expected=24f397c733add5390fdceee3a2088588ab0d5f944ce00d34cb7029b888cf2db4
    fixture=$(sha256sum fixture.tar.gz)
    checked_step=${notes_step/"$expected"/${fixture%% *}}
    for range in "$RANGE" ''; do
        RANGE=$range bash -e -c "$checked_step"
        {
            if [ -n "$range" ]; then echo "$range"; fi
            printf '%s\n' --config cliff.toml --tag "$TAG" --ignore-tags . --strip header
        } | cmp - RELEASE_NOTES.md
    done
    [ "$(wc -l < downloads)" -eq 3 ] && [ "$(wc -l < extractions)" -eq 2 ] || fail 'unexpected download or extraction count'
)
echo "PASS: reviewed notes avoid the download and generated notes require the checked archive"

# The generated notes put breaking changes first. The first parser that
# matches a commit gives its group, and git-cliff takes the footers out of
# the body, so a BREAKING CHANGE footer needs a parser of its own ahead of
# the types.
python3 - "$ROOT_DIR/cliff.toml" <<'PYTHON' || fail "cliff.toml must list a commit with a BREAKING CHANGE footer as a breaking change"
import re
import sys
import tomllib

with open(sys.argv[1], "rb") as config:
    parsers = tomllib.load(config)["git"]["commit_parsers"]
types = next(i for i, p in enumerate(parsers) if p.get("message") == "^feat")
breaking = [p for p in parsers[:types] if p["group"].endswith("Breaking changes")]
for footer in ("BREAKING CHANGE: the old flag is gone", "BREAKING-CHANGE: the old flag is gone"):
    if not any("footer" in p and re.search(p["footer"], footer) for p in breaking):
        sys.exit(f"no breaking change parser reads the footer {footer!r}")
PYTHON
echo "PASS: the generated notes list a BREAKING CHANGE footer as a breaking change"

if grep -n -e '--notes-file' -e 'mariadb-from' "$RELEASE"; then
    fail "the publish job still passes a flag kvsctl-release no longer uses this way"
fi

# The previous manifest is checked with the API token, which tells a first
# release from a latest release that is not a stack release.
holds "$release" "the previous manifest must be checked with the API token" \
    'any(.jobs.publish.steps[]; .name == "the previous manifest" and .env.GH_TOKEN == "${{ secrets.GITHUB_TOKEN }}")'
holds "$release" "the tag must be checked against the existing releases with the API token" \
    'any(.jobs.prepare.steps[]; .name == "validate the tag" and .env.GH_TOKEN == "${{ secrets.GITHUB_TOKEN }}")'

# The publish job signs, checks the new manifest, has the kvsctl of the
# release read it, uploads every asset to a draft, and publishes a candidate
# last, in that order.
order=$(jq -r '.jobs.publish.steps | to_entries
    | [ (.[] | select(.value.run // "" | contains("go run ./cmd/kvsctl-release manifest")) | .key),
        (.[] | select(.value.run // "" | contains("go run ./cmd/kvsctl-release verify --all")) | .key),
        (.[] | select(.value.run // "" | contains("TestShippedRelease")) | .key),
        (.[] | select(.value.uses // "" | startswith("softprops/action-gh-release@")) | .key),
        (.[] | select(.value.name == "publish the candidate") | .key) ]
    | map(tostring) | join(" ")' <<<"$release")
read -r sign check shipped assets candidate extra <<<"$order"
[ -n "$candidate" ] && [ -z "${extra:-}" ] ||
    fail "the publish job must sign, check, try, upload and publish a candidate once each, steps found: $order"
[ "$sign" -lt "$check" ] && [ "$check" -lt "$shipped" ] && [ "$shipped" -lt "$assets" ] ||
    fail "the manifest must be checked (step $check) and read by the kvsctl of the release (step $shipped) between signing (step $sign) and the upload (step $assets)"

# The kvsctl of the release reads the manifest with the keys it embeds
# alone, and the test that picks the images of every series has to pass,
# which a skip would not show. Each line is a whole line of the step, with
# pipefail set first and the check of the PASS line last, so nothing after
# it decides how the step ends.
shipped_run=$(jq -r --argjson step "$shipped" '.jobs.publish.steps[$step].run' <<<"$release")
shipped_lines=$(awk '{ sub(/^ +/, ""); print }' <<<"$shipped_run")
for line in 'set -o pipefail' 'unset KVSCTL_RELEASE_KEY' \
    '"$kvsctl" releases --json --manifest "file://${dist}/manifest.json" > "${RUNNER_TEMP}/releases.json"' \
    'if ! jq -e --arg version "$VERSION" '"'"'any(.[]; .version == $version)'"'"' "${RUNNER_TEMP}/releases.json" > /dev/null; then' \
    'keys=$(../.github/scripts/release-public-keys.sh)' \
    "KVSCTL_SHIPPED_DIR=\"\$dist\" KVSCTL_SHIPPED_VERSION=\"\$VERSION\" KVSCTL_SHIPPED_KEYS=\"\$keys\" \\" \
    "go test -count=1 -run '^TestShippedRelease\$' -v ./cmd/kvsctl-release | tee \"\${RUNNER_TEMP}/shipped.log\"" \
    "grep -q '^--- PASS: TestShippedRelease ' \"\${RUNNER_TEMP}/shipped.log\""; do
    grep -Fqx -- "$line" <<<"$shipped_lines" || fail "the kvsctl of the release must be tried on its manifest: the line '$line' is missing"
done
[ "$(sed -n 1p <<<"$shipped_lines")" = 'set -o pipefail' ] ||
    fail "the step that tries the kvsctl of the release must set pipefail first"
[ "$(sed '/^$/d' <<<"$shipped_lines" | tail -n 1)" = "grep -q '^--- PASS: TestShippedRelease ' \"\${RUNNER_TEMP}/shipped.log\"" ] ||
    fail "the step that tries the kvsctl of the release must end with the check of the PASS line"
if grep -n '^set +' <<<"$shipped_lines"; then
    fail "the step that tries the kvsctl of the release must stop at the first command that fails"
fi
holds "$release" "the kvsctl of the release must be tried where the binaries were built" \
    '.jobs.publish.steps[$step]["working-directory"] == "cli"' --argjson step "$shipped"
# The check of the signatures ends with kvsctl-release verify, whose status
# is the status of the step.
holds "$release" "the step that checks the manifest against the keys kvsctl ships with must end with kvsctl-release verify --all" \
    '.jobs.publish.steps[$step] | .["working-directory"] == "cli" and (.run | endswith($verify))' \
    --argjson step "$check" \
    --arg verify 'go run ./cmd/kvsctl-release verify --all \
  --manifest ../dist/manifest.json \
  --signature ../dist/manifest.json.sig \
  "${pub_args[@]}"
'
grep -q '^func TestShippedRelease(t \*testing.T) {$' "$ROOT_DIR/cli/cmd/kvsctl-release/shipped_test.go" ||
    fail "cli/cmd/kvsctl-release/shipped_test.go must hold the TestShippedRelease the publish job runs"
echo "PASS: the publish job pins, records, signs and checks the release, and tries it with its kvsctl"

# Assets reach a draft only, which immutable releases require: the action
# drafts a stable release itself, a candidate is drafted explicitly and
# published once its assets are up.
holds "$release" "a candidate must be created as a draft" \
    'any(.jobs.publish.steps[]; (.uses // "" | startswith("softprops/action-gh-release@"))
        and .with.draft == "${{ needs.prepare.outputs.prerelease }}")'
holds "$release" "only a candidate is published by its own step, never as the latest release, with the API token" \
    'any(.jobs.publish.steps[]; .name == "publish the candidate" and .if == $condition and .run == $command
        and .env.GH_TOKEN == "${{ secrets.GITHUB_TOKEN }}" and .env.TAG == "${{ needs.prepare.outputs.tag }}")' \
    --arg condition "needs.prepare.outputs.prerelease == 'true'" \
    --arg command 'gh release edit "$TAG" --repo "$GITHUB_REPOSITORY" --draft=false --latest=false'
[ "$assets" -lt "$candidate" ] ||
    fail "the candidate must be published after its assets are uploaded (step $assets), not at step $candidate"
echo "PASS: every asset is uploaded to a draft that is published last"

for event in push pull_request; do
    holds "$docker" "a change to image-build-args.sh must trigger an image build on $event" \
        '.on[$event].paths | index(".github/scripts/image-build-args.sh") != null' --arg event "$event"
done

# Exercise the inputs passed to Buildx on first and subsequent attempts.
for job in build images; do
    json=$release
    scope='${{ matrix.service }}${{ matrix.php }}'
    if [ "$job" = build ]; then json=$docker; scope+='${{ matrix.arch }}'; fi
    holds "$json" "$job must pass the cache outputs to its image build" \
        '.jobs[$job].steps | any(.[]; .id == "cache" and .env.SCOPE == $scope)
         and any(.[]; (.uses // "" | startswith("docker/build-push-action@"))
             and .with["cache-from"] == "${{ steps.cache.outputs.from }}"
             and .with["cache-to"] == "${{ steps.cache.outputs.to }}")' --arg job "$job" --arg scope "$scope"
    cache_step=$(jq -er --arg job "$job" '.jobs[$job].steps[] | select(.id == "cache") | .run' <<<"$json")
    for attempt in 1 2 3; do
        : > "$notes_dir/cache"
        SCOPE=php8.3 GITHUB_RUN_ATTEMPT=$attempt GITHUB_OUTPUT="$notes_dir/cache" bash -e -c "$cache_step"
        if [ "$attempt" = 1 ]; then
            printf '%s\n' 'from=type=gha,scope=php8.3' 'to=type=gha,mode=max,scope=php8.3' | cmp - "$notes_dir/cache"
        else
            [ ! -s "$notes_dir/cache" ] || fail "$job used the cache on attempt $attempt"
        fi
    done
done

# Run each build-argument step without starting a builder.
(
    cd "$notes_dir"
    mkdir -p docker/bin .github
    ln -s "$ROOT_DIR/.github/scripts" .github/scripts
    cat > docker/bin/resolve-bases.sh <<'STUB'
#!/bin/bash
[ "$#" = 3 ] && [ "$1" = --get ] || exit 2
if [ "$2" = debian ] && [ "$3" = - ]; then printf '%s\n' "$DEBIAN_VALUE"; exit 0; fi
[ "$2" = php-cli ] && [ "$3" = 8.3 ] || exit 2
printf '%s\n' "$LOCK_VALUE"
exit "$LOCK_STATUS"
STUB
    chmod +x docker/bin/resolve-bases.sh
    export BASE_NAME=php-cli PHP_SERIES=8.3 GITHUB_OUTPUT="$notes_dir/args" LOCK_VALUE LOCK_STATUS DEBIAN_VALUE
    pin="php:8.3-cli@sha256:$(printf '%064d' 1)"
    debian_pin="debian:trixie-slim@sha256:$(printf '%064d' 2)"
    DEBIAN_VALUE=$debian_pin
    for job in images build; do
        json=$release
        [ "$job" != build ] || json=$docker
        holds "$json" "$job must pass the matrix PHP series and base to the argument step" \
            'any(.jobs[$job].steps[]; .id == "args" and .env.PHP_SERIES == "${{ matrix.php }}"
                and .env.BASE_NAME == "${{ matrix.base }}")' --arg job "$job"
        holds "$json" "$job must pass the resolved arguments to the image builder" \
            '.jobs[$job].steps | (map(.id) | index("args")) as $args
                | [to_entries[] | select(.value.uses // "" | startswith("docker/build-push-action@"))]
                | length > 0 and all(.[]; .key > $args and .value.with["build-args"] == "${{ steps.args.outputs.value }}")' \
            --arg job "$job"
        step=$(jq -er --arg job "$job" '.jobs[$job].steps[] | select(.id == "args") | .run' <<<"$json")
        for bad in missing failed-with-output empty floating short missing-name multiline; do
            LOCK_STATUS=0
            case "$bad" in
                missing) LOCK_VALUE=; LOCK_STATUS=1 ;;
                failed-with-output) LOCK_VALUE=$pin; LOCK_STATUS=1 ;;
                empty) LOCK_VALUE= ;;
                floating) LOCK_VALUE=php:8.3-cli ;;
                short) LOCK_VALUE=php:8.3-cli@sha256:a ;;
                missing-name) LOCK_VALUE=@${pin#*@} ;;
                multiline) LOCK_VALUE=$'other\n'"$pin" ;;
            esac
            : > "$GITHUB_OUTPUT"
            if bash -e -c "$step"; then fail "$job accepted $bad PHP base"; fi
            [ ! -s "$GITHUB_OUTPUT" ] || fail "$job wrote arguments for a $bad PHP base"
        done
        LOCK_VALUE=$pin
        DEBIAN_VALUE=debian:trixie-slim
        : > "$GITHUB_OUTPUT"
        if bash -e -c "$step"; then fail "$job accepted a floating FFmpeg base"; fi
        [ ! -s "$GITHUB_OUTPUT" ] || fail "$job wrote arguments for a floating FFmpeg base"
        DEBIAN_VALUE=$debian_pin
        : > "$GITHUB_OUTPUT"
        bash -e -c "$step"
        printf 'value<<ARGS_EOF\nPHP_VERSION=8.3\nPHP_BASE=%s\nDEBIAN_BASE=%s\nARGS_EOF\n' "$pin" "$debian_pin" > expected
        cmp expected "$GITHUB_OUTPUT" || fail "$job lost the pinned build arguments"
        : > "$GITHUB_OUTPUT"
        PHP_SERIES='' BASE_NAME='' bash -e -c "$step"
        printf 'value<<ARGS_EOF\nARGS_EOF\n' > expected
        cmp expected "$GITHUB_OUTPUT" || fail "$job wrote PHP arguments for a non-PHP image"
    done
)
echo "PASS: both image builds require a successful lookup of a pinned PHP base"

# The images job pushes php-fpm and cron for each PHP series of its matrix.
# A series with only one of them, or without a base in the lock, would fail
# after the other images were pushed under the version.
matrix_series() {
    jq -r --arg service "$1" '.jobs.images.strategy.matrix.include[] | select(.service == $service) | .php' \
        <<<"$release" | sort
}
php_series=$(matrix_series php)
cron_series=$(matrix_series cron)
[ -n "$php_series" ] || fail "no PHP series read from the matrix of release.yml"
[ "$php_series" = "$cron_series" ] ||
    fail "release.yml builds php for $(paste -sd' ' <<<"$php_series") and cron for $(paste -sd' ' <<<"$cron_series")"
for series in $php_series; do
    for base in php-fpm php-cli; do
        "$ROOT_DIR/docker/bin/resolve-bases.sh" --get "$base" "$series" >/dev/null 2>&1 ||
            fail "release.yml builds PHP $series, which docker/images.lock gives no $base base"
    done
done
echo "PASS: the matrix builds php-fpm and cron, on a locked base, for the same PHP series"

# Exercise the actual arguments the Buildx action receives for each matrix entry.
for job in build images; do
    if [ "$job" = build ]; then json=$docker; else json=$release; fi
    holds "$json" "the $job job must pass the matrix entry to the build argument script and its output to Buildx" \
        '.jobs[$job].steps | any(.[]; .id == "args" and .run == ".github/scripts/image-build-args.sh"
            and .env.BASE_NAME == "${{ matrix.base }}" and .env.PHP_SERIES == "${{ matrix.php }}")
        and any(.[]; (.uses // "" | startswith("docker/build-push-action@"))
            and .with["build-args"] == "${{ steps.args.outputs.value }}")' --arg job "$job"
    while IFS='|' read -r service series base; do
        output="$notes_dir/build-args"
        : > "$output"
        (cd "$ROOT_DIR" && PHP_SERIES=$series BASE_NAME=$base GITHUB_OUTPUT=$output .github/scripts/image-build-args.sh)
        {
            echo 'value<<ARGS_EOF'
            case "$service" in
                php|cron)
                    if [ "$service" = php ]; then name=php-fpm; else name=php-cli; fi
                    echo "PHP_VERSION=$series"
                    echo "PHP_BASE=$("$ROOT_DIR/docker/bin/resolve-bases.sh" --get "$name" "$series")"
                    echo "DEBIAN_BASE=$("$ROOT_DIR/docker/bin/resolve-bases.sh" --get debian -)"
                    ;;
            esac
            echo 'ARGS_EOF'
        } > "$notes_dir/expected"
        diff -u "$notes_dir/expected" "$output" || fail "$job passes incorrect arguments for $service $series"
    done < <(jq -r --arg job "$job" '.jobs[$job].strategy.matrix.include[] | [.service, .php, .base] | join("|")' <<<"$json")
done
# If the Debian pin is missing, fail before emitting an incomplete build request.
grep -v '^debian[[:space:]]' "$ROOT_DIR/docker/images.lock" > "$notes_dir/no-debian.lock"
: > "$output"
if (cd "$ROOT_DIR" && IMAGES_LOCK="$notes_dir/no-debian.lock" PHP_SERIES=8.1 BASE_NAME=php-cli \
    GITHUB_OUTPUT=$output .github/scripts/image-build-args.sh) 2> "$notes_dir/error"; then
    fail "a workflow could build without the FFmpeg base in the lock"
fi
if [ -s "$output" ] || ! grep -Fq 'no entry for debian -' "$notes_dir/error"; then
    fail "a missing FFmpeg base must name the missing entry and leave the output empty"
fi
echo "PASS: both image workflows supply the locked PHP and FFmpeg build bases"

for workflow in "$RELEASE" "$ROOT_DIR/.github/workflows/go.yml"; do
    # Outside comments: one says why the images are amd64 only.
    if grep -nE '^[^#]*arm64' "$workflow"; then
        fail "${workflow#"$ROOT_DIR"/} still builds for arm64, whose images are never published"
    fi
done
has "$RELEASE" 'CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath' "the binaries are built for linux/amd64"
has "$RELEASE" 'dist="${RUNNER_TEMP}/dist"' "the binaries must be built outside the checkout"
has "$RELEASE" '-o "${dist}/${command}-linux-amd64" "./cmd/${command}"' "the binaries must be written outside the checkout"
has "$RELEASE" '! grep -Fq "vcs.modified=false" <<<"$stamp"; then' "every binary must say it was built from unmodified sources"
has "$RELEASE" '--cli "linux-amd64=${base}/kvsctl-linux-amd64"' "the manifest lists the linux/amd64 binary"
for workflow in "$RELEASE" "$ROOT_DIR/.github/workflows/go.yml"; do
    has "$workflow" 'go-version-file: cli/go.mod' "setup-go must read cli/go.mod"
    has "$workflow" 'want=$(go mod edit -json | jq -r '"'"'.Toolchain // ("go" + .Go)'"'"')' "the toolchain must be checked"
done
grep -Eq '^go [0-9]+\.[0-9]+\.[0-9]+$' "$ROOT_DIR/cli/go.mod" ||
    fail "cli/go.mod must name a Go patch release, which setup-go then installs exactly"
echo "PASS: linux/amd64 binaries, built with the Go release cli/go.mod names"

DOCKER="$ROOT_DIR/.github/workflows/docker.yml"
has "$DOCKER" 'schedule:' "the lock must be checked on a schedule"
has "$DOCKER" 'run: ./docker/bin/resolve-bases.sh --check' "the scheduled job must check the lock"
has "$DOCKER" "if: github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'" "only the lock job runs on the schedule"
[ "$(grep -c "if: github.event_name == 'push' || github.event_name == 'pull_request'" "$DOCKER")" -eq 2 ] ||
    fail "hadolint and the image builds must keep running on push and pull requests only"
echo "PASS: images.lock is checked against the registries every week"

# Main requires these checks before a pull request merges, the ones Renovate
# opens and merges by itself included, and a check that never starts holds
# its pull request forever: the workflow of each starts on every pull
# request, with no filter, and its job keeps the name the protection of main
# asks for. A job renamed here is renamed in that protection too.
for required in "go.yml:build:build" "tests.yml:suites:shell suites" \
    "tests.yml:release-scripts:release scripts, runner coreutils" \
    "push.yml:shellcheck:shellcheck" "markdown-lint.yml:markdownlint:markdownlint" \
    "pre-commit.yml:pre-commit:pre-commit"; do
    IFS=: read -r file job name <<<"$required"
    json=$(workflow_json "$ROOT_DIR/.github/workflows/$file")
    holds "$json" "$file must start on every pull request, with no filter: main requires its $name check" \
        '.on | if type == "array" then index("pull_request") != null
            elif type == "object" then has("pull_request") and .pull_request == null
            else . == "pull_request" end'
    holds "$json" "the $job job of $file must keep the name main requires, $name" \
        '.jobs | has($job) and (.[$job].name // $job) == $name' --arg job "$job" --arg name "$name"
done
echo "PASS: every check main requires starts on every pull request, under the name it requires"
