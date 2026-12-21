#!/bin/bash
# The PHP-FPM and cron images: what their builds download is pinned and
# checked before use, for each architecture they build on, both entrypoints
# read IONCUBE and YT_DLP_AUTO_UPDATE the same way and update yt-dlp only
# through the yt-dlp volume, opcache JIT follows the ionCube loader,
# setup.sh takes back the JIT block it used to append to the tracked php.ini,
# both build the ftp extension the official bases dropped in PHP 8.2, and
# PHP-FPM keeps its sessions in the php-sessions volume when it is mounted.
# shellcheck disable=SC2016  # Patterns hold the literal ${...} of the Dockerfiles.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d /tmp/kvs-php-images.XXXXXX)
TESTS_RUN=0
DOWNLOAD_SERVER_PID=""

cleanup() {
    [ -z "$DOWNLOAD_SERVER_PID" ] || kill "$DOWNLOAD_SERVER_PID" 2>/dev/null || true
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

fail() {
    echo "not ok - $1" >&2
    exit 1
}

pass() {
    TESTS_RUN=$((TESTS_RUN + 1))
    echo "ok $TESTS_RUN - $1"
}

PHP_DOCKERFILE="$ROOT_DIR/docker/php/Dockerfile"
CRON_DOCKERFILE="$ROOT_DIR/docker/cron/Dockerfile"
PHP_ENTRYPOINT="$ROOT_DIR/docker/php/docker-entrypoint.sh"
CRON_ENTRYPOINT="$ROOT_DIR/docker/cron/docker-entrypoint.sh"

# The block setup.sh appended to php/php.ini when IONCUBE was NO, written by
# the same heredoc so the bytes are the ones installs have on disk.
append_old_jit_block() {
    cat >> "$1" << 'EOF'

; JIT Configuration (PHP 8.0+ without IonCube)
; Note: JIT is incompatible with IonCube Loader
opcache.jit_buffer_size = 256M
opcache.jit = 1255
EOF
}

# Prints the default value of a build argument.
arg_default() {
    local file="$1"
    local name="$2"

    sed -n "s/^ARG ${name}=//p" "$file"
}

# Prints every instruction of a Dockerfile that contains the text, one per
# line: continuation lines are joined with a single space, without their
# indentation, and the spacing inside a line is kept.
dockerfile_instructions_with() {
    local file="$1"
    local text="$2"

    awk -v text="$text" '
        !continued && /^[[:space:]]*#/ { next }
        {
            line = $0
            if (continued) sub(/^[[:space:]]+/, "", line)
            continued = sub(/[[:space:]]*\\$/, "", line)
            instruction = instruction (instruction == "" ? "" : " ") line
            if (!continued) {
                if (index(instruction, text)) print instruction
                instruction = ""
            }
        }
    ' "$file"
}

# Prints a shell function of a file, from its opening line to the first line
# that is a lone closing brace.
extract_function() {
    local file="$1"
    local name="$2"

    awk -v signature="${name}() {" '
        $0 == signature { capture = 1 }
        capture { print }
        capture && /^}$/ { exit }
    ' "$file"
}

assert_sha256() {
    local value="$1"
    local what="$2"

    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || fail "$what is not a sha256: '$value'"
}

# Prints the one instruction of a Dockerfile that contains the text, and
# fails unless there is exactly one.
one_instruction_with() {
    local file="$1"
    local text="$2"
    local found

    found=$(dockerfile_instructions_with "$file" "$text")
    [ -n "$found" ] && [ "$(grep -c . <<< "$found")" = 1 ] ||
        fail "$file must have exactly one instruction with '$text'"
    printf '%s\n' "$found"
}

# A curl at the start of a RUN or after a shell operator must name an
# output file. The next command must check the digest of that same file.
test_build_downloads_are_checked() {
    local file instructions
    for file in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        instructions=$(dockerfile_instructions_with "$file" curl)
        python3 - "$file" "$instructions" <<'PY'
import re
import shlex
import sys

filename, instructions = sys.argv[1:]
OPERATOR = re.compile(r"[;&|()]+")
for line in instructions.splitlines():
    if not line.startswith("RUN "):
        continue
    lexer = shlex.shlex(line[4:], posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    words = list(lexer)
    for i, word in enumerate(words):
        # A package named curl in an apt-get list is not a command.
        if word != "curl" or (i > 0 and not OPERATOR.fullmatch(words[i - 1])):
            continue
        end = i + 1
        while end < len(words) and not OPERATOR.fullmatch(words[end]):
            end += 1
        args = words[i + 1:end]
        path = None
        for j, arg in enumerate(args[:-1]):
            if arg in ("-o", "--output") or re.fullmatch(r"-[A-Za-z]*o", arg):
                path = args[j + 1]
                break
        if path is None:
            sys.exit(f"{filename}: a curl download names no output file: {' '.join(args)}")
        check = words[end:end + 7]
        if not (len(check) == 7 and check[0] in (";", "&&") and check[1] == "echo"
                and re.fullmatch(r"\S+ [ *]" + re.escape(path), check[2])
                and check[3:] == ["|", "sha256sum", "-c", "-"]
                and (end + 7 == len(words) or words[end + 7] in (";", "&&"))):
            sys.exit(f"{filename}: missing SHA-256 check immediately after downloading {path}")
PY
    done
    pass "each curl output in the PHP-FPM and cron builds is checked before use"
}

# Every download of the two builds (the PHP 8.1 security patch, the PECL
# tarballs, the ionCube loaders and yt-dlp) is one curl command, and a build
# has no other chance than that command: a 503 of the server, or a
# connection it drops, once failed a whole image. The options each command
# has, taken from the Dockerfile, are given to the real curl against a local
# server that answers 503 twice, or drops the first connection, before it
# serves the file, and that asks on another path to come back much later.
test_build_downloads_are_retried() {
    local server="$TEST_DIR/flaky-server.py"
    local port_file="$TEST_DIR/flaky-server.port"
    local dockerfile commands command options port path attempt status
    local -A seen=()

    command -v curl > /dev/null 2>&1 || fail "curl is required to run the download options of the builds"
    cat > "$server" << 'PY'
import http.server
import sys

requests = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        count = requests[self.path] = requests.get(self.path, 0) + 1
        if self.path.startswith("/unavailable/") and count <= 2:
            self.send_error(503)
        elif self.path.startswith("/dropped/") and count <= 1:
            self.close_connection = True
        elif self.path.startswith("/later/"):
            self.send_response(503)
            self.send_header("Retry-After", "600")
            self.send_header("Content-Length", "0")
            self.end_headers()
        else:
            body = f"{self.path} served at request {count}\n".encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w", encoding="utf-8") as port_file:
    port_file.write(f"{server.server_address[1]}\n")
server.serve_forever()
PY
    python3 "$server" "$port_file" &
    DOWNLOAD_SERVER_PID=$!
    for ((attempt = 0; attempt < 100; attempt++)); do
        [ ! -s "$port_file" ] || break
        sleep 0.1
    done
    [ -s "$port_file" ] || fail "the local download server did not start"
    port=$(cat "$port_file")

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        # The commands of the instructions, one per line.
        commands=$(dockerfile_instructions_with "$dockerfile" 'curl ' | sed 's/; /\n/g' | grep -E '^(RUN )?curl ' || true)
        [ "$(grep -c . <<< "$commands")" = 5 ] ||
            fail "$dockerfile must download five files with curl: $commands"
        while IFS= read -r command; do
            [[ "$command" =~ ^curl\ (.*)\ -o\ [^\ ]+\ \"https://[^\"]+\"$ ]] ||
                fail "$dockerfile: a download this test cannot read: $command"
            options=${BASH_REMATCH[1]}
            [ -z "${seen[$options]:-}" ] || continue
            seen[$options]=1
            for path in unavailable dropped; do
                # The options are the words of the Dockerfile's command.
                # shellcheck disable=SC2086
                if ! no_proxy=127.0.0.1 curl $options -o "$TEST_DIR/download" \
                    "http://127.0.0.1:${port}/${path}/${#seen[@]}" 2> "$TEST_DIR/download.err"; then
                    fail "$dockerfile: 'curl $options' gave up on a server that was $path at first: $(cat "$TEST_DIR/download.err")"
                fi
            done
            [ "$(cat "$TEST_DIR/download")" = "/dropped/${#seen[@]} served at request 2" ] ||
                fail "$dockerfile: 'curl $options' did not keep the file of its last attempt"
            # A server that asks to come back in ten minutes does not hold
            # the build that long: curl gives up by itself and reports the
            # 503, well before the 30 seconds it is given here. Its exit
            # status is not read: the checksum that follows every download
            # is what refuses a file that did not arrive.
            status=0
            # shellcheck disable=SC2086
            no_proxy=127.0.0.1 timeout 30 curl $options -o "$TEST_DIR/download" \
                "http://127.0.0.1:${port}/later/${#seen[@]}" 2> "$TEST_DIR/download.err" || status=$?
            if [ "$status" -eq 124 ] || ! grep -Fq 'error: 503' "$TEST_DIR/download.err"; then
                fail "$dockerfile: 'curl $options' waited as long as the server asked (status $status)"
            fi
        done <<< "$commands"
    done
    kill "$DOWNLOAD_SERVER_PID"
    wait "$DOWNLOAD_SERVER_PID" 2>/dev/null || true
    DOWNLOAD_SERVER_PID=""
    pass "every download of the two builds is tried again after a 503 and after a dropped connection, within a time limit"
}

# The ionCube loader and yt-dlp are native code: each architecture an image
# builds for has its own download, pinned by its own sha256, and the build
# picks the one of the architecture it builds (TARGETARCH, or dpkg for the
# legacy builder, which builds for the machine it runs on).
test_both_images_pin_a_download_per_architecture() {
    local dockerfile
    local workflow="$ROOT_DIR/.github/workflows/docker.yml"
    local service
    local base
    local series

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        grep -Fxq 'ARG TARGETARCH' "$dockerfile" || fail "$dockerfile does not read the architecture it builds"
        [ "$(grep -Fc 'arch="${TARGETARCH:-$(dpkg --print-architecture)}";' "$dockerfile")" = 2 ] ||
            fail "$dockerfile must pick both the ionCube loader and yt-dlp by the architecture it builds"
    done

    # The CI builds every series of both images for arm64 as well, on an
    # arm64 runner: the build runs the loader and yt-dlp it installs.
    for service in php cron; do
        base=php-fpm
        [ "$service" = php ] || base=php-cli
        for series in 8.1 8.2 8.3 8.4; do
            grep -Eq "^ +- \{ service: ${service}, context: docker/${service}, base: ${base}, php: \"${series//./\\.}\", arch: arm64, runner: ubuntu-[0-9.]+-arm \}$" "$workflow" ||
                fail "the CI does not build the $service image of PHP $series for arm64 on an arm64 runner"
        done
    done
    grep -Fq "runs-on: \${{ matrix.runner || 'ubuntu-latest' }}" "$workflow" ||
        fail "the image builds must run on the runner their entry names"
    grep -Fq "platforms: linux/\${{ matrix.arch || 'amd64' }}" "$workflow" ||
        fail "the image builds must build the platform of their entry"
    pass "both images pick their native downloads by the architecture they build, and the CI builds amd64 and arm64"
}

test_ioncube_loader_is_pinned_and_checked() {
    local dockerfile
    local run
    local name
    local before_extract
    local -a runs=()

    for name in IONCUBE_VERSION IONCUBE_SHA256_AMD64 IONCUBE_SHA256_ARM64; do
        [ -n "$(arg_default "$PHP_DOCKERFILE" "$name")" ] ||
            fail "the PHP-FPM image has no default for $name"
        [ "$(arg_default "$PHP_DOCKERFILE" "$name")" = "$(arg_default "$CRON_DOCKERFILE" "$name")" ] ||
            fail "the PHP-FPM and cron images pin a different $name"
    done
    [[ "$(arg_default "$PHP_DOCKERFILE" IONCUBE_VERSION)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        fail "IONCUBE_VERSION must name a release, so the download is the versioned tarball"
    assert_sha256 "$(arg_default "$PHP_DOCKERFILE" IONCUBE_SHA256_AMD64)" "IONCUBE_SHA256_AMD64"
    assert_sha256 "$(arg_default "$PHP_DOCKERFILE" IONCUBE_SHA256_ARM64)" "IONCUBE_SHA256_ARM64"
    [ "$(arg_default "$PHP_DOCKERFILE" IONCUBE_SHA256_AMD64)" != "$(arg_default "$PHP_DOCKERFILE" IONCUBE_SHA256_ARM64)" ] ||
        fail "the x86-64 and aarch64 loaders are different tarballs, with different sha256"

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        run=$(one_instruction_with "$dockerfile" 'downloads.ioncube.com')
        runs+=("$run")
        [[ "$run" == *'amd64) loaders=x86-64; sha256="${IONCUBE_SHA256_AMD64}" ;;'* ]] ||
            fail "$dockerfile does not take the x86-64 loaders, checked by IONCUBE_SHA256_AMD64, on amd64"
        [[ "$run" == *'arm64) loaders=aarch64; sha256="${IONCUBE_SHA256_ARM64}" ;;'* ]] ||
            fail "$dockerfile does not take the aarch64 loaders, checked by IONCUBE_SHA256_ARM64, on arm64"
        [[ "$run" == *'*) echo "no ionCube loader is pinned for ${arch}" >&2; exit 1 ;;'* ]] ||
            fail "$dockerfile must refuse an architecture it pins no loader for"
        [[ "$run" == *'curl -fsSL --retry 5 --retry-all-errors --retry-max-time 120 -o /tmp/ioncube.tar.gz "https://downloads.ioncube.com/loader_downloads/ioncube_loaders_lin_${loaders}_${IONCUBE_VERSION}.tar.gz";'* ]] ||
            fail "$dockerfile does not download the versioned ionCube tarball of its architecture"
        # The download is checked before anything reads it.
        before_extract=${run%%tar -xzf*}
        [[ "$before_extract" == *'echo "${sha256}  /tmp/ioncube.tar.gz" | sha256sum -c -;'* ]] ||
            fail "$dockerfile does not check the ionCube tarball before extracting it"
        # The build ends by loading the loader, in the architecture it builds,
        # with no pipe: PHP exits 255 when a reader closes its stdout early.
        [[ "$run" == *"; php -r 'extension_loaded(\"ionCube Loader\") || exit(1);'" ]] ||
            fail "$dockerfile must end the ionCube step by loading the loader"
        [[ "$run" != *"php -m |"* ]] ||
            fail "$dockerfile must not pipe php -m into a reader that may exit first"
    done
    [ "${runs[0]}" = "${runs[1]}" ] || fail "the PHP-FPM and cron images must install the loader the same way"
    pass "the ionCube loader is the versioned tarball of the architecture, checked by its sha256, then loaded"
}

test_both_images_install_the_same_yt_dlp() {
    local dockerfile
    local run
    local name
    local before_unzip
    local -a runs=()

    for name in YT_DLP_VERSION YT_DLP_SHA256_AMD64 YT_DLP_SHA256_ARM64; do
        [ -n "$(arg_default "$PHP_DOCKERFILE" "$name")" ] ||
            fail "the PHP-FPM image has no default for $name"
        [ "$(arg_default "$PHP_DOCKERFILE" "$name")" = "$(arg_default "$CRON_DOCKERFILE" "$name")" ] ||
            fail "the PHP-FPM and cron images pin a different $name"
    done
    assert_sha256 "$(arg_default "$PHP_DOCKERFILE" YT_DLP_SHA256_AMD64)" "YT_DLP_SHA256_AMD64"
    assert_sha256 "$(arg_default "$PHP_DOCKERFILE" YT_DLP_SHA256_ARM64)" "YT_DLP_SHA256_ARM64"

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        # The python3 of these images comes with the -dev packages; yt-dlp
        # does not depend on it.
        if grep -Eiq 'no python3|python3 is not|without python3' "$dockerfile"; then
            fail "$dockerfile still says the images have no python3"
        fi
        run=$(one_instruction_with "$dockerfile" 'yt-dlp/releases/download')
        runs+=("$run")
        # The directory builds: their own Python and optional libraries, and
        # no unpacking into /tmp at every run as the single-file build does.
        [[ "$run" == *'amd64) asset=yt-dlp_linux.zip; sha256="${YT_DLP_SHA256_AMD64}" ;;'* ]] ||
            fail "$dockerfile does not install yt-dlp_linux.zip, checked by YT_DLP_SHA256_AMD64, on amd64"
        [[ "$run" == *'arm64) asset=yt-dlp_linux_aarch64.zip; sha256="${YT_DLP_SHA256_ARM64}" ;;'* ]] ||
            fail "$dockerfile does not install yt-dlp_linux_aarch64.zip, checked by YT_DLP_SHA256_ARM64, on arm64"
        [[ "$run" == *'*) echo "no yt-dlp build is pinned for ${arch}" >&2; exit 1 ;;'* ]] ||
            fail "$dockerfile must refuse an architecture it pins no yt-dlp for"
        [[ "$run" == *'"https://github.com/yt-dlp/yt-dlp/releases/download/${YT_DLP_VERSION}/${asset}"'* ]] ||
            fail "$dockerfile does not download the pinned yt-dlp release asset"
        before_unzip=${run%%unzip*}
        [[ "$before_unzip" == *'echo "${sha256}  /tmp/yt-dlp.zip" | sha256sum -c -;'* ]] ||
            fail "$dockerfile does not check the sha256 of yt-dlp before unpacking it"
        for name in 'ln -s "${YT_DLP_VERSION}" /usr/local/lib/yt-dlp/current;' \
            'ln -s /var/lib/yt-dlp /usr/local/lib/yt-dlp/updates;' \
            'echo "${asset}" > /usr/local/lib/yt-dlp/asset;'; do
            [[ "$run" == *"$name"* ]] || fail "$dockerfile does not lay yt-dlp out for its command: '$name' is missing"
        done
        grep -Fxq 'COPY yt-dlp.sh /usr/local/bin/yt-dlp' "$dockerfile" ||
            fail "$dockerfile does not install the yt-dlp command"
        run=$(one_instruction_with "$dockerfile" 'ln -s yt-dlp /usr/local/bin/youtube-dl')
        [[ "$run" == *'[ "$(yt-dlp --version)" = "${YT_DLP_VERSION}" ]' ]] ||
            fail "$dockerfile must check that its yt-dlp command runs the pinned release"
    done
    [ "${runs[0]}" = "${runs[1]}" ] || fail "the PHP-FPM and cron images must install yt-dlp the same way"
    cmp -s "$ROOT_DIR/docker/php/yt-dlp.sh" "$ROOT_DIR/docker/cron/yt-dlp.sh" ||
        fail "the PHP-FPM and cron images must carry the same yt-dlp command"
    # yt-dlp-update unpacks the release it fetches.
    sed -n '/apt-get install/,/rm -rf \/var\/lib\/apt\/lists/p' "$CRON_DOCKERFILE" | grep -E '^[[:space:]]+unzip \\$' >/dev/null ||
        fail "the cron image must install unzip, which yt-dlp-update needs"
    pass "both images install the same checked yt-dlp release, the directory build of their architecture"
}

check_media_copies() {
    python3 "$ROOT_DIR/tests/check_media_copies.py" "$1" "$2"
}

test_media_files_match_in_both_build_contexts() {
    check_media_copies "$ROOT_DIR/docker/php" "$ROOT_DIR/docker/cron"
    pass "both images copy identical files to their shared destinations"
}

test_media_copy_fixtures() {
    local php_context="$TEST_DIR/media/php" cron_context="$TEST_DIR/media/cron"
    local dest=/usr/local/share/media-security-policy.xml
    local context

    mkdir -p "$php_context" "$cron_context"
    printf 'policy A\n' > "$php_context/media-security-policy.xml"
    cp "$php_context/media-security-policy.xml" "$cron_context/"
    printf 'COPY --chmod=0644 ["media-security-policy.xml", "%s/"]\n' "${dest%/*}" > "$php_context/Dockerfile"
    printf 'COPY renamed.xml %s\n' "$dest" > "$cron_context/Dockerfile"
    echo 'COPY --chown=0:0 --from=ffmpeg-build /source/ /archive/' >> "$cron_context/Dockerfile"
    cp "$cron_context/media-security-policy.xml" "$cron_context/renamed.xml"
    check_media_copies "$php_context" "$cron_context" || fail "identical policies with different names must match"

    printf 'policy B\n' > "$cron_context/renamed.xml"
    if check_media_copies "$php_context" "$cron_context" > "$TEST_DIR/error" 2>&1; then
        fail "accepted a divergent renamed policy"
    fi
    grep -Fq "$dest" "$TEST_DIR/error" || fail "missing destination in the policy mismatch"
    cp "$cron_context/media-security-policy.xml" "$cron_context/renamed.xml"

    for context in "$php_context" "$cron_context"; do
        cp "$context/Dockerfile" "$context/original"
        echo 'COPY media-security-policy.xml /usr/local/share/extra-policy.xml' >> "$context/Dockerfile"
        if check_media_copies "$php_context" "$cron_context" > "$TEST_DIR/error" 2>&1; then
            fail "accepted a media file copied only by ${context##*/}"
        fi
        grep -Fq '/usr/local/share/extra-policy.xml' "$TEST_DIR/error" || fail "missing one-sided destination"
        mv "$context/original" "$context/Dockerfile"
    done
    pass "the parity check rejects a changed renamed policy and a one-sided COPY"
}

test_pecl_extensions_are_built_from_checked_tarballs() {
    local dockerfile
    local run
    local extension
    local upper
    local name
    local check
    local before_build

    for extension in memcached imagick; do
        upper=${extension^^}
        for name in "PECL_${upper}_VERSION" "PECL_${upper}_SHA256"; do
            [ -n "$(arg_default "$PHP_DOCKERFILE" "$name")" ] ||
                fail "the PHP-FPM image has no default for $name"
            [ "$(arg_default "$PHP_DOCKERFILE" "$name")" = "$(arg_default "$CRON_DOCKERFILE" "$name")" ] ||
                fail "the PHP-FPM and cron images pin a different $name"
        done
        assert_sha256 "$(arg_default "$PHP_DOCKERFILE" "PECL_${upper}_SHA256")" "PECL_${upper}_SHA256"
    done

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        # pecl install given a name fetches whatever the channel serves, and
        # given a tarball it rebuilt an imagick header with a PHP-Parser it
        # downloaded unchecked.
        [ -z "$(dockerfile_instructions_with "$dockerfile" 'pecl ')" ] ||
            fail "$dockerfile still runs pecl"
        run=$(dockerfile_instructions_with "$dockerfile" 'docker-php-ext-install -j"$(nproc)" memcached imagick')
        [ "$(grep -c . <<< "$run")" = 1 ] || fail "$dockerfile must build the PECL extensions in one step"
        # Both tarballs are downloaded and checked before anything extracts them.
        before_build=${run%%tar -xzf*}
        for extension in memcached imagick; do
            upper=${extension^^}
            [[ "$before_build" == *"curl -fsSL --retry 5 --retry-all-errors --retry-max-time 120 -o /tmp/${extension}.tgz \"https://pecl.php.net/get/${extension}-\${PECL_${upper}_VERSION}.tgz\""* ]] ||
                fail "$dockerfile does not download the $extension release tarball"
            check="echo \"\${PECL_${upper}_SHA256}  /tmp/${extension}.tgz\" | sha256sum -c -"
            [[ "$before_build" == *"$check"* ]] ||
                fail "$dockerfile does not check the $extension tarball before extracting it"
        done
        [[ "$run" == *'tar -xzf "/tmp/${extension}.tgz" -C "/usr/src/php/ext/${extension}" --strip-components 1;'* ]] ||
            fail "$dockerfile does not extract the checked tarballs with their timestamps"
        [[ "${run%%docker-php-ext-install*}" == *"-name '*_arginfo.h' -exec touch {} +"* ]] ||
            fail "$dockerfile could let make rebuild a shipped arginfo header, which downloads PHP-Parser"
        [[ "$run" == *'docker-php-source delete;'* ]] ||
            fail "$dockerfile leaves the PHP sources in the image"
    done
    pass "the PECL extensions are built offline from tarballs whose sha256 is checked first"
}

test_both_images_build_the_ftp_extension() {
    local dockerfile
    local run
    local -a runs=()

    for dockerfile in "$PHP_DOCKERFILE" "$CRON_DOCKERFILE"; do
        run=$(one_instruction_with "$dockerfile" 'docker-php-ext-install -j"$(nproc)" ftp')
        runs+=("$run")
        # The PHP 8.1 bases have it built in, where a second copy would load
        # twice; the 8.2 and newer bases lack it, and KVS then refuses the
        # conversion tasks that copy files to the storage servers.
        [[ "$run" == *"if ! php -r 'exit(extension_loaded(\"ftp\") ? 0 : 1);'; then"* ]] ||
            fail "$dockerfile must build ftp exactly when its base lacks it"
        [[ "$run" == *'8.2|8.3) ftp_ssl=--with-openssl-dir=/usr ;;'* && "$run" == *'*) ftp_ssl=--with-ftp-ssl ;;'* ]] ||
            fail "$dockerfile must pass the FTP over SSL option each PHP series names"
        [[ "$run" == *'docker-php-ext-configure ftp "$ftp_ssl";'* ]] ||
            fail "$dockerfile must configure ftp with its SSL support"
        [[ "$run" == *"; php -r 'exit(function_exists(\"ftp_ssl_connect\") ? 0 : 1);'" ]] ||
            fail "$dockerfile must end the ftp step by checking ftp_ssl_connect()"
    done
    [ "${runs[0]}" = "${runs[1]}" ] || fail "the PHP-FPM and cron images must build ftp the same way"
    pass "both images build the ftp extension with SSL when their base lacks it, then check it"
}

# Writes the mount table of a sandbox, in the format of /proc/self/mountinfo,
# where the fifth field is the mount point: the root and /proc of a
# container, and either the yt-dlp volume mounted on $sandbox/volume
# (with-volume), as the Compose files mount it, or nothing mounted there
# (without-volume), as in a container whose compose file is older than the
# volume. The latter still names that directory, as the source of a bind
# mount elsewhere: only the mount point may count. The php-sessions volume is
# mounted on $sandbox/sessions as well, unless the third argument is
# without-sessions.
write_mountinfo() {
    local sandbox="$1"
    local volume="$2"
    local sessions="${3:-with-sessions}"

    {
        echo '1601 1500 0:85 / / rw,relatime master:1 - overlay overlay rw'
        echo '1602 1601 0:88 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw'
        if [ "$volume" = with-volume ]; then
            echo "1622 1601 259:2 /var/lib/docker/volumes/kvs_yt-dlp/_data ${sandbox}/volume rw,relatime master:1 - ext4 /dev/nvme0n1p2 rw"
        else
            echo "1622 1601 259:2 ${sandbox}/volume /var/www/kvs rw,relatime master:1 - ext4 /dev/nvme0n1p2 rw"
        fi
        if [ "$sessions" = with-sessions ]; then
            echo "1623 1601 259:2 /var/lib/docker/volumes/kvs_php-sessions/_data ${sandbox}/sessions rw,relatime master:1 - ext4 /dev/nvme0n1p2 rw"
        fi
    } > "$sandbox/mountinfo"
}

# Copies an entrypoint to $sandbox/docker-entrypoint.sh, with its paths moved
# into the sandbox, whose conf.d starts with the loader enabled, whose
# yt-dlp links to the volume, mounted, and whose sessions directory is the
# php-sessions volume, as the image and the Compose files build them.
make_entrypoint_sandbox() {
    local entrypoint="$1"
    local sandbox="$2"

    rm -rf "$sandbox"
    mkdir -p "$sandbox/conf.d" "$sandbox/cron.d" "$sandbox/bin" "$sandbox/lib/yt-dlp" "$sandbox/volume" \
        "$sandbox/sessions"
    echo 'zend_extension=ioncube_loader_lin_8.1.so' > "$sandbox/conf.d/00-ioncube.ini"
    : > "$sandbox/cron.d/yt-dlp-update"
    ln -s "$sandbox/volume" "$sandbox/lib/yt-dlp/updates"
    write_mountinfo "$sandbox" with-volume
    sed -e "s|/usr/local/etc/php/conf.d|${sandbox}/conf.d|g" \
        -e "s|/etc/cron.d|${sandbox}/cron.d|g" \
        -e "s|/usr/local/lib/yt-dlp|${sandbox}/lib/yt-dlp|g" \
        -e "s|/var/lib/yt-dlp|${sandbox}/volume|g" \
        -e "s|/var/lib/php/sessions|${sandbox}/sessions|g" \
        -e "s|/usr/local/bin/yt-dlp-update|${sandbox}/bin/yt-dlp-update|g" \
        -e "s|/var/log/yt-dlp-update.log|${sandbox}/yt-dlp-update.log|g" \
        -e "s|/proc/self/mountinfo|${sandbox}/mountinfo|g" \
        "$entrypoint" > "$sandbox/docker-entrypoint.sh"
    # The PHP-FPM entrypoint asks php which major version it runs.
    cat > "$sandbox/bin/php" << 'EOF'
#!/bin/sh
[ "${TEST_PHP_MAJOR:-8}" -ge 8 ]
EOF
    chmod +x "$sandbox/bin/php"
    # It gives the sessions directory to www-data, which takes root: the stub
    # records the call, and fails when TEST_CHOWN_FAILS is set.
    cat > "$sandbox/bin/chown" << EOF
#!/bin/sh
echo "\$*" >> "${sandbox}/chown-calls"
[ -z "\${TEST_CHOWN_FAILS:-}" ]
EOF
    chmod +x "$sandbox/bin/chown"
}

# Runs a sandboxed entrypoint with "true" as the command, given the sandbox
# and the IONCUBE value, or "unset" to leave IONCUBE out of the environment.
# Leaves the output in $sandbox/stdout and $sandbox/stderr.
run_entrypoint() {
    local sandbox="$1"
    local ioncube="$2"
    local -a environment=(
        "PATH=${sandbox}/bin:/usr/bin:/bin"
        "KVS_MEMCACHE_LOOPBACK=false"
        "TEST_PHP_MAJOR=${TEST_PHP_MAJOR:-8}"
        "TEST_CHOWN_FAILS=${TEST_CHOWN_FAILS:-}"
    )

    if [ "$ioncube" != unset ]; then
        environment+=("IONCUBE=${ioncube}")
    fi
    env -i "${environment[@]}" bash "$sandbox/docker-entrypoint.sh" true \
        > "$sandbox/stdout" 2> "$sandbox/stderr" ||
        fail "the entrypoint failed with IONCUBE=${ioncube}: $(cat "$sandbox/stderr")"
}

assert_loader_enabled() {
    local sandbox="$1"
    local what="$2"

    [ -f "$sandbox/conf.d/00-ioncube.ini" ] && [ ! -e "$sandbox/conf.d/00-ioncube.ini.disabled" ] ||
        fail "$what must keep the ionCube loader enabled"
}

assert_loader_disabled() {
    local sandbox="$1"
    local what="$2"

    [ ! -e "$sandbox/conf.d/00-ioncube.ini" ] && [ -f "$sandbox/conf.d/00-ioncube.ini.disabled" ] ||
        fail "$what must disable the ionCube loader"
    grep -Fq 'IonCube loader disabled' "$sandbox/stdout" ||
        fail "$what disabled the loader without saying so"
}

test_ioncube_words_are_strict_and_predictable() {
    local entrypoint
    local sandbox
    local value

    for entrypoint in "$PHP_ENTRYPOINT" "$CRON_ENTRYPOINT"; do
        sandbox="$TEST_DIR/ioncube-$(basename "$(dirname "$entrypoint")")"

        for value in unset '' yes YES True 1 on ON; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            run_entrypoint "$sandbox" "$value"
            assert_loader_enabled "$sandbox" "IONCUBE=${value} in $entrypoint"
            [ ! -s "$sandbox/stderr" ] ||
                fail "IONCUBE=${value} in $entrypoint printed: $(cat "$sandbox/stderr")"
        done

        for value in no NO False 0 off OFF Disabled; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            run_entrypoint "$sandbox" "$value"
            assert_loader_disabled "$sandbox" "IONCUBE=${value} in $entrypoint"
            [ ! -s "$sandbox/stderr" ] ||
                fail "IONCUBE=${value} is a known word, yet $entrypoint printed: $(cat "$sandbox/stderr")"
        done

        # An unknown word leaves the loader off, and says so on stderr.
        for value in maybe enabled y 'yes '; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            run_entrypoint "$sandbox" "$value"
            assert_loader_disabled "$sandbox" "IONCUBE='${value}' in $entrypoint"
            grep -Fq "WARNING: IONCUBE='${value}' is not one of" "$sandbox/stderr" ||
                fail "IONCUBE='${value}' in $entrypoint gave no warning on stderr"
            if grep -Fq WARNING "$sandbox/stdout"; then
                fail "$entrypoint printed its warning on stdout"
            fi
        done

        # A restart with another value moves the same files back and forth.
        make_entrypoint_sandbox "$entrypoint" "$sandbox"
        run_entrypoint "$sandbox" NO
        run_entrypoint "$sandbox" NO
        assert_loader_disabled "$sandbox" "a second start with IONCUBE=NO in $entrypoint"
        run_entrypoint "$sandbox" YES
        assert_loader_enabled "$sandbox" "IONCUBE=YES after NO in $entrypoint"
    done

    diff <(extract_function "$PHP_ENTRYPOINT" apply_ioncube_setting) \
        <(extract_function "$CRON_ENTRYPOINT" apply_ioncube_setting) ||
        fail "the PHP-FPM and cron entrypoints must read IONCUBE with the same function"
    [ -n "$(extract_function "$PHP_ENTRYPOINT" apply_ioncube_setting)" ] ||
        fail "apply_ioncube_setting was not found in the PHP-FPM entrypoint"
    pass "IONCUBE keeps the loader for yes, true, 1, on or nothing, and warns about unknown words"
}

# Runs a sandboxed entrypoint with the YT_DLP_AUTO_UPDATE value, or "unset"
# to leave it out of the environment, and the command that follows. Leaves
# the output in $sandbox/stdout and $sandbox/stderr.
run_entrypoint_yt_dlp() {
    local sandbox="$1"
    local value="$2"
    shift 2
    local -a environment=(
        "PATH=${sandbox}/bin:/usr/bin:/bin"
        "KVS_MEMCACHE_LOOPBACK=false"
    )

    if [ "$value" != unset ]; then
        environment+=("YT_DLP_AUTO_UPDATE=${value}")
    fi
    env -i "${environment[@]}" bash "$sandbox/docker-entrypoint.sh" "$@" \
        > "$sandbox/stdout" 2> "$sandbox/stderr" ||
        fail "the entrypoint failed with YT_DLP_AUTO_UPDATE=${value}: $(cat "$sandbox/stderr")"
}

# The commands the cron entrypoint may start: cron itself, and the update.
# The update stands for a slow one: it waits up to ten seconds for cron to
# start, and cron writes whether the update had finished by then, which only
# an update run in the foreground, holding cron back, would have.
add_cron_stubs() {
    local sandbox="$1"

    cat > "$sandbox/bin/cron" << EOF
#!/bin/sh
if [ -e "$sandbox/update-ran" ]; then
    echo 'after the update' > "$sandbox/cron-started"
else
    echo 'before the update' > "$sandbox/cron-started"
fi
EOF
    cat > "$sandbox/bin/yt-dlp-update" << EOF
#!/bin/sh
: > "$sandbox/update-started"
tries=0
while [ ! -e "$sandbox/cron-started" ] && [ "\$tries" -lt 100 ]; do
    sleep 0.1
    tries=\$((tries + 1))
done
echo "update ran"
: > "$sandbox/update-ran"
EOF
    chmod +x "$sandbox/bin/cron" "$sandbox/bin/yt-dlp-update"
}

# Waits up to ten seconds for a file a background job writes.
wait_for_file() {
    local file="$1"
    local tries=0

    while [ ! -e "$file" ] && [ "$tries" -lt 100 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    [ -e "$file" ]
}

# YT_DLP_AUTO_UPDATE decides which yt-dlp both containers run: the newer one
# the cron container keeps in the volume, through the updates link, or the
# one of the image. It reaches cron jobs only through the crontab, and only
# documented words turn updates on.
test_yt_dlp_auto_update_is_read_strictly_by_both_entrypoints() {
    local entrypoint
    local sandbox
    local value
    local -a quiet=()

    for entrypoint in "$PHP_ENTRYPOINT" "$CRON_ENTRYPOINT"; do
        sandbox="$TEST_DIR/yt-dlp-$(basename "$(dirname "$entrypoint")")"

        for value in unset '' yes YES True 1 on ON; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            run_entrypoint_yt_dlp "$sandbox" "$value" true
            [ "$(readlink "$sandbox/lib/yt-dlp/updates")" = "$sandbox/volume" ] ||
                fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint must keep yt-dlp on the volume"
            [ -e "$sandbox/cron.d/yt-dlp-update" ] ||
                fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint removed the weekly update"
            [ ! -s "$sandbox/stderr" ] ||
                fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint printed: $(cat "$sandbox/stderr")"
        done

        for value in no NO False 0 off OFF Disabled maybe n never 'yes '; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            run_entrypoint_yt_dlp "$sandbox" "$value" true
            [ ! -e "$sandbox/lib/yt-dlp/updates" ] && [ ! -L "$sandbox/lib/yt-dlp/updates" ] ||
                fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint must keep yt-dlp on the release of the image"
            grep -Fq "yt-dlp updates disabled (YT_DLP_AUTO_UPDATE=${value})" "$sandbox/stdout" ||
                fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint turned the updates off without saying so"
            if [ "$entrypoint" = "$CRON_ENTRYPOINT" ] && [ -e "$sandbox/cron.d/yt-dlp-update" ]; then
                fail "YT_DLP_AUTO_UPDATE='${value}' left the weekly update in place"
            fi
            case "${value,,}" in
                no | false | 0 | off | disabled)
                    [ ! -s "$sandbox/stderr" ] ||
                        fail "YT_DLP_AUTO_UPDATE='${value}' is a known word, yet $entrypoint printed: $(cat "$sandbox/stderr")"
                    ;;
                *)
                    grep -Fq "WARNING: YT_DLP_AUTO_UPDATE='${value}' is not one of" "$sandbox/stderr" ||
                        fail "YT_DLP_AUTO_UPDATE='${value}' in $entrypoint gave no warning on stderr"
                    ;;
            esac
        done

        # A restart with another value moves the link back.
        make_entrypoint_sandbox "$entrypoint" "$sandbox"
        run_entrypoint_yt_dlp "$sandbox" no true
        run_entrypoint_yt_dlp "$sandbox" yes true
        [ "$(readlink "$sandbox/lib/yt-dlp/updates")" = "$sandbox/volume" ] ||
            fail "YT_DLP_AUTO_UPDATE=yes after no in $entrypoint must link the volume again"
    done

    diff <(extract_function "$PHP_ENTRYPOINT" apply_yt_dlp_auto_update) \
        <(extract_function "$CRON_ENTRYPOINT" apply_yt_dlp_auto_update) ||
        fail "the PHP-FPM and cron entrypoints must read YT_DLP_AUTO_UPDATE with the same function"
    [ -n "$(extract_function "$PHP_ENTRYPOINT" apply_yt_dlp_auto_update)" ] ||
        fail "apply_yt_dlp_auto_update was not found in the PHP-FPM entrypoint"

    # A cron container with updates on looks for a newer release as it
    # starts, in the background, so cron starts at once, and logs to the
    # updater's log; one with updates off, or a one-off command in the image,
    # does not.
    sandbox="$TEST_DIR/yt-dlp-start"
    make_entrypoint_sandbox "$CRON_ENTRYPOINT" "$sandbox"
    add_cron_stubs "$sandbox"
    run_entrypoint_yt_dlp "$sandbox" unset cron -f
    [ "$(cat "$sandbox/cron-started" 2> /dev/null)" = 'before the update' ] ||
        fail "the update at start must run in the background, yet cron started $(cat "$sandbox/cron-started" 2> /dev/null || echo never)"
    wait_for_file "$sandbox/update-ran" || fail "a cron container must look for a newer yt-dlp when it starts"
    grep -Fq 'looking for a newer release' "$sandbox/stdout" || fail "the start of the update must be logged"
    grep -Fq 'update ran' "$sandbox/yt-dlp-update.log" || fail "the update at start must write to its log"
    for value in no php; do
        sandbox="$TEST_DIR/yt-dlp-start-$value"
        quiet+=("$sandbox")
        make_entrypoint_sandbox "$CRON_ENTRYPOINT" "$sandbox"
        add_cron_stubs "$sandbox"
        if [ "$value" = no ]; then
            run_entrypoint_yt_dlp "$sandbox" no cron -f
        else
            run_entrypoint_yt_dlp "$sandbox" yes php -v
        fi
    done
    sleep 1
    for sandbox in "${quiet[@]}"; do
        [ ! -e "$sandbox/update-started" ] || fail "${sandbox##*/}: no update may start"
    done
    pass "YT_DLP_AUTO_UPDATE turns the yt-dlp updates on only for yes, true, 1, on or nothing, in both containers"
}

# The updates live in the yt-dlp volume. Without it, as in a stack whose
# compose file is older than the volume (an additional multi-site site keeps
# the copy of the template it was given), cron would keep each update in its
# own layer: out of reach of PHP-FPM, gone with the next recreate and fetched
# again at every start. Both entrypoints keep the release of the image
# instead and say why, and cron neither schedules nor starts an update.
test_yt_dlp_updates_need_the_volume() {
    local entrypoint
    local sandbox
    local value

    for entrypoint in "$PHP_ENTRYPOINT" "$CRON_ENTRYPOINT"; do
        sandbox="$TEST_DIR/yt-dlp-no-volume-$(basename "$(dirname "$entrypoint")")"

        for value in unset yes ON; do
            make_entrypoint_sandbox "$entrypoint" "$sandbox"
            write_mountinfo "$sandbox" without-volume
            run_entrypoint_yt_dlp "$sandbox" "$value" true
            [ ! -e "$sandbox/lib/yt-dlp/updates" ] && [ ! -L "$sandbox/lib/yt-dlp/updates" ] ||
                fail "without the yt-dlp volume, YT_DLP_AUTO_UPDATE='${value}' in $entrypoint must keep yt-dlp on the release of the image"
            grep -Fq "WARNING: no volume is mounted on ${sandbox}/volume, so yt-dlp is not updated" "$sandbox/stderr" ||
                fail "$entrypoint must say on stderr that the yt-dlp volume is missing: $(cat "$sandbox/stderr")"
            grep -Fq 'copy multi-site/docker-compose.site.yml.template over it again' "$sandbox/stderr" ||
                fail "$entrypoint must say how an additional multi-site site gets the yt-dlp volume"
            grep -Fxq 'yt-dlp updates disabled (no yt-dlp volume): yt-dlp stays at the release of the image' "$sandbox/stdout" ||
                fail "$entrypoint must log that the updates are off: $(cat "$sandbox/stdout")"
            if [ "$entrypoint" = "$CRON_ENTRYPOINT" ] && [ -e "$sandbox/cron.d/yt-dlp-update" ]; then
                fail "without the yt-dlp volume, YT_DLP_AUTO_UPDATE='${value}' left the weekly update in place"
            fi
        done

        # With the updates off the volume is not needed, and nothing is reported.
        make_entrypoint_sandbox "$entrypoint" "$sandbox"
        write_mountinfo "$sandbox" without-volume
        run_entrypoint_yt_dlp "$sandbox" no true
        [ ! -s "$sandbox/stderr" ] ||
            fail "YT_DLP_AUTO_UPDATE=no needs no yt-dlp volume, yet $entrypoint printed: $(cat "$sandbox/stderr")"
    done

    # Nor does a cron container without the volume look for a newer release
    # when it starts.
    sandbox="$TEST_DIR/yt-dlp-no-volume-start"
    make_entrypoint_sandbox "$CRON_ENTRYPOINT" "$sandbox"
    write_mountinfo "$sandbox" without-volume
    add_cron_stubs "$sandbox"
    run_entrypoint_yt_dlp "$sandbox" unset cron -f
    [ -e "$sandbox/cron-started" ] || fail "the cron entrypoint without the yt-dlp volume did not start cron"
    sleep 1
    [ ! -e "$sandbox/update-started" ] ||
        fail "a cron container without the yt-dlp volume must not look for a newer release when it starts"
    pass "without the yt-dlp volume both containers keep the release of their image, and say why"
}

test_opcache_jit_follows_the_loader() {
    local sandbox="$TEST_DIR/jit-php"
    local jit_ini="$sandbox/conf.d/10-opcache-jit.ini"
    local compose_file
    local mounted

    make_entrypoint_sandbox "$PHP_ENTRYPOINT" "$sandbox"
    run_entrypoint "$sandbox" YES
    [ ! -e "$jit_ini" ] || fail "JIT must stay off while the ionCube loader is enabled"

    run_entrypoint "$sandbox" NO
    [ -f "$jit_ini" ] || fail "JIT must be turned on when the ionCube loader is disabled"
    [ "$(grep -v '^;' "$jit_ini")" = $'opcache.jit_buffer_size = 256M\nopcache.jit = 1255' ] ||
        fail "the JIT ini must hold the two settings setup.sh used to append: $(cat "$jit_ini")"
    grep -Fq 'Opcache JIT enabled' "$sandbox/stdout" || fail "JIT was turned on without saying so"

    run_entrypoint "$sandbox" YES
    [ ! -e "$jit_ini" ] || fail "enabling the loader again must remove the JIT ini"

    run_entrypoint "$sandbox" maybe
    [ -f "$jit_ini" ] || fail "an unknown IONCUBE word disables the loader, so JIT must be on"

    # JIT arrived with PHP 8.0: a 7.4 image gets no JIT ini, and a stale one
    # is removed.
    TEST_PHP_MAJOR=7 run_entrypoint "$sandbox" NO
    [ ! -e "$jit_ini" ] || fail "a PHP 7 image must get no JIT ini"

    # The cron image has no opcache and never mounted php.ini, which held the
    # JIT block, so its entrypoint writes no JIT ini.
    sandbox="$TEST_DIR/jit-cron"
    make_entrypoint_sandbox "$CRON_ENTRYPOINT" "$sandbox"
    run_entrypoint "$sandbox" NO
    [ ! -e "$sandbox/conf.d/10-opcache-jit.ini" ] || fail "the cron entrypoint must not write a JIT ini"

    # The stack mounts php.ini into conf.d. The JIT ini loads before it, so a
    # JIT setting an operator writes in php.ini still wins, and after the
    # loader's ini.
    for compose_file in "$ROOT_DIR/docker/docker-compose.yml" \
        "$ROOT_DIR/docker/multi-site/docker-compose.site.yml.template"; do
        mounted=$(sed -n 's|.*php/php\.ini:/usr/local/etc/php/conf\.d/\([^:]*\):ro$|\1|p' "$compose_file")
        [ -n "$mounted" ] || fail "$compose_file no longer mounts php.ini into conf.d"
        [ "$(printf '%s\n' "$mounted" 10-opcache-jit.ini 00-ioncube.ini | LC_ALL=C sort | tr '\n' ' ')" = \
            "00-ioncube.ini 10-opcache-jit.ini ${mounted} " ] ||
            fail "the JIT ini must load after 00-ioncube.ini and before ${mounted}"
    done
    pass "opcache JIT is on exactly when the ionCube loader is off, and php.ini can still override it"
}

# The sessions outlive a recreated container in the php-sessions volume. The
# entrypoint sends them there only when it is mounted: an additional
# multi-site site keeps the compose file it was added with, which may be
# older than the volume, and its sessions then stay in /tmp, as before.
test_php_sessions_use_the_volume() {
    local sandbox="$TEST_DIR/sessions-php"
    local session_ini="$sandbox/conf.d/10-sessions.ini"
    local env_file="$TEST_DIR/sessions.env"
    local json="$TEST_DIR/sessions.json"
    local compose_file
    local mounted
    local run

    make_entrypoint_sandbox "$PHP_ENTRYPOINT" "$sandbox"
    chmod 0755 "$sandbox/sessions"
    run_entrypoint "$sandbox" unset
    [ "$(grep -v '^;' "$session_ini")" = "session.save_path = \"${sandbox}/sessions\"" ] ||
        fail "with the php-sessions volume mounted, the sessions must be kept there: $(cat "$session_ini" 2>&1)"
    [ "$(cat "$sandbox/chown-calls")" = "www-data:www-data ${sandbox}/sessions" ] ||
        fail "the entrypoint must give the sessions volume to www-data: $(cat "$sandbox/chown-calls" 2>&1)"
    [ "$(stat -c %a "$sandbox/sessions")" = 700 ] || fail "only www-data may read the sessions"
    grep -Fxq "PHP sessions kept in the php-sessions volume (${sandbox}/sessions)" "$sandbox/stdout" ||
        fail "the entrypoint must log where the sessions are kept: $(cat "$sandbox/stdout")"
    [ ! -s "$sandbox/stderr" ] || fail "the sessions volume must not be warned about: $(cat "$sandbox/stderr")"

    # Without the volume, the ini of the previous start goes, PHP keeps the
    # sessions in /tmp, and the log says why and what to do.
    write_mountinfo "$sandbox" with-volume without-sessions
    run_entrypoint "$sandbox" unset
    [ ! -e "$session_ini" ] || fail "without the php-sessions volume, the sessions must stay in /tmp"
    grep -Fq "WARNING: no volume is mounted on ${sandbox}/sessions, so the PHP sessions stay in /tmp" "$sandbox/stderr" ||
        fail "the entrypoint must say on stderr that the php-sessions volume is missing: $(cat "$sandbox/stderr")"
    grep -Fq 'copy multi-site/docker-compose.site.yml.template over it again' "$sandbox/stderr" ||
        fail "the entrypoint must say how an additional multi-site site gets the php-sessions volume"

    # A volume that cannot be given to www-data keeps them in /tmp too.
    write_mountinfo "$sandbox" with-volume
    TEST_CHOWN_FAILS=1 run_entrypoint "$sandbox" unset
    [ ! -e "$session_ini" ] || fail "the sessions must not go to a directory www-data may not own"
    grep -Fq "WARNING: cannot give ${sandbox}/sessions to www-data, so the PHP sessions stay in /tmp" "$sandbox/stderr" ||
        fail "the entrypoint must say why the sessions stay in /tmp: $(cat "$sandbox/stderr")"

    # The cron container serves no session and never mounted php.ini.
    sandbox="$TEST_DIR/sessions-cron"
    make_entrypoint_sandbox "$CRON_ENTRYPOINT" "$sandbox"
    run_entrypoint "$sandbox" unset
    [ ! -e "$sandbox/conf.d/10-sessions.ini" ] || fail "the cron entrypoint must not write a sessions ini"

    # php.ini names no save path, which would win over the volume, and the
    # sessions stay files.
    ! grep -Eq '^[[:space:]]*session\.save_path' "$ROOT_DIR/docker/php/php.ini" ||
        fail "docker/php/php.ini must leave session.save_path to the entrypoint"
    grep -Fxq 'session.save_handler = files' "$ROOT_DIR/docker/php/php.ini" ||
        fail "docker/php/php.ini must keep the sessions in files"

    # The image owns the mount point, whose owner and mode Docker gives a
    # new volume: the www-data of UID 1000, the user of the FPM workers.
    run=$(one_instruction_with "$PHP_DOCKERFILE" 'install -d -o www-data -g www-data -m 0700 /var/lib/php/sessions')
    [[ "$run" == *'usermod -u 1000 www-data && groupmod -g 1000 www-data && install -d '* ]] ||
        fail "the sessions directory must be created once www-data has UID 1000"

    printf 'DOMAIN=sessions.fixture.test\nSITE_PREFIX=kvs-sessions\nMARIADB_PASSWORD=fixture\nMARIADB_ROOT_PASSWORD=fixture\n' \
        > "$env_file"
    for compose_file in "$ROOT_DIR/docker/docker-compose.yml" \
        "$ROOT_DIR/docker/multi-site/docker-compose.site.yml.template"; do
        # The ini loads before the php.ini the stack mounts, so a save path
        # an operator writes there still wins.
        mounted=$(sed -n 's|.*php/php\.ini:/usr/local/etc/php/conf\.d/\([^:]*\):ro$|\1|p' "$compose_file")
        [ -n "$mounted" ] || fail "$compose_file no longer mounts php.ini into conf.d"
        [ "$(printf '%s\n' "$mounted" 10-sessions.ini | LC_ALL=C sort | head -n 1)" = 10-sessions.ini ] ||
            fail "the sessions ini must load before ${mounted}"
        env -u COMPOSE_FILE -u COMPOSE_PROFILES -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES \
            docker compose --env-file "$env_file" -f "$compose_file" config --format json > "$json" ||
            fail "docker compose rejected $compose_file"
        jq -e '
            .volumes["php-sessions"] != null and (.volumes["php-sessions"].external // false) == false and
            ([.services["php-fpm"].volumes[] | select(.target == "/var/lib/php/sessions")] ==
                [{"type": "volume", "source": "php-sessions", "target": "/var/lib/php/sessions", "volume": {}}]) and
            ([.services | to_entries[] | select(.key != "php-fpm") |
                select(any(.value.volumes[]?; .source == "php-sessions"))] == [])' "$json" > /dev/null ||
            fail "$compose_file must mount the php-sessions volume, writable, in php-fpm alone"
    done
    pass "PHP-FPM keeps its sessions in the php-sessions volume when it is mounted, in /tmp otherwise, and says so"
}

# Runs the function setup.sh uses, from a directory laid out like docker/.
run_jit_block_removal() {
    local workdir="$1"

    (
        cd "$workdir"
        # shellcheck disable=SC2034  # The colors are read by the extracted function.
        GREEN='' YELLOW='' NC=''
        # shellcheck source=/dev/null
        source "$TEST_DIR/remove_appended_jit_block.sh"
        remove_appended_jit_block
    ) > "$workdir/out" 2>&1 || fail "removing the JIT block failed: $(cat "$workdir/out")"
}

test_setup_takes_back_the_jit_block_it_appended() {
    local workdir="$TEST_DIR/setup-jit"
    local ini="$workdir/php/php.ini"
    local inode
    local before

    if grep -Eq '>>[[:space:]]*"?php/php\.ini' "$ROOT_DIR/docker/setup.sh"; then
        fail "setup.sh still appends to the tracked php.ini"
    fi
    extract_function "$ROOT_DIR/docker/setup.sh" remove_appended_jit_block \
        > "$TEST_DIR/remove_appended_jit_block.sh"
    [ -s "$TEST_DIR/remove_appended_jit_block.sh" ] ||
        fail "remove_appended_jit_block was not found in setup.sh"
    grep -Fxq 'remove_appended_jit_block' "$ROOT_DIR/docker/setup.sh" ||
        fail "setup.sh never calls remove_appended_jit_block"

    mkdir -p "$workdir/php"
    cp "$ROOT_DIR/docker/php/php.ini" "$ini"
    chmod 644 "$ini"
    append_old_jit_block "$ini"
    inode=$(stat -c %i "$ini")
    run_jit_block_removal "$workdir"
    cmp -s "$ini" "$ROOT_DIR/docker/php/php.ini" ||
        fail "removing the JIT block must give back the tracked php.ini: $(diff "$ROOT_DIR/docker/php/php.ini" "$ini")"
    [ "$(stat -c %i "$ini")" = "$inode" ] ||
        fail "php.ini must be changed in place: the php-fpm container mounts its inode"
    [ "$(stat -c %a "$ini")" = 644 ] || fail "php.ini lost its mode"
    grep -Fq 'the PHP-FPM entrypoint now enables JIT' "$workdir/out" ||
        fail "the setup must say the entrypoint handles JIT now: $(cat "$workdir/out")"

    run_jit_block_removal "$workdir"
    cmp -s "$ini" "$ROOT_DIR/docker/php/php.ini" || fail "a second run changed php.ini"
    [ ! -s "$workdir/out" ] || fail "a second run had nothing to say, yet printed: $(cat "$workdir/out")"

    # Anything but the block exactly as appended, at the end of the file, is
    # the operator's and stays.
    cp "$ROOT_DIR/docker/php/php.ini" "$ini"
    append_old_jit_block "$ini"
    echo 'memory_limit = 1G' >> "$ini"
    before=$(cat "$ini")
    run_jit_block_removal "$workdir"
    [ "$(cat "$ini")" = "$before" ] || fail "a block followed by the operator's settings must stay"

    cp "$ROOT_DIR/docker/php/php.ini" "$ini"
    append_old_jit_block "$ini"
    sed -i 's/^opcache.jit = 1255$/opcache.jit = tracing/' "$ini"
    before=$(cat "$ini")
    run_jit_block_removal "$workdir"
    [ "$(cat "$ini")" = "$before" ] || fail "a JIT block the operator edited must stay"
    [ ! -s "$workdir/out" ] || fail "an edited block was reported as removed"

    rm -f "$ini"
    run_jit_block_removal "$workdir"
    [ ! -e "$ini" ] || fail "a missing php.ini must not be created"
    pass "setup.sh restores php.ini when it ends with the JIT block it appended, and only then"
}

test_media_files_match_in_both_build_contexts
test_media_copy_fixtures
test_both_images_pin_a_download_per_architecture
test_build_downloads_are_checked
test_build_downloads_are_retried
test_ioncube_loader_is_pinned_and_checked
test_both_images_build_the_ftp_extension
test_both_images_install_the_same_yt_dlp
test_pecl_extensions_are_built_from_checked_tarballs
test_ioncube_words_are_strict_and_predictable
test_yt_dlp_auto_update_is_read_strictly_by_both_entrypoints
test_yt_dlp_updates_need_the_volume
test_opcache_jit_follows_the_loader
test_php_sessions_use_the_volume
test_setup_takes_back_the_jit_block_it_appended

echo "1..$TESTS_RUN"
