#!/bin/bash
# Transfer timing, diagnostics and exit codes, using synthetic local data.
# Put a different awk on PATH to run the same checks with Debian mawk.
# shellcheck disable=SC2034,SC2329,SC2030,SC2031
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/kvs-transfer-reporting.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/import.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

# Exercise real elapsed time, not an assumed random-seed representation.
out=$(
    {
        printf ' 0 0%% 0.00B/s 0:00:00 (xfr#0)\n'
        sleep 2
        printf ' 4194304 100%% 2.00MB/s 0:00:02 (xfr#150)\n'
    } | import_rsync_progress 0 0 no
)
[[ "$out" =~ in\ ([0-9]+):([0-9]{2}):([0-9]{2}) ]] || fail "missing elapsed time: $out"
elapsed=$((10#${BASH_REMATCH[1]} * 3600 + 10#${BASH_REMATCH[2]} * 60 + 10#${BASH_REMATCH[3]}))
[ "$elapsed" -ge 1 ] && [ "$elapsed" -le 30 ] || fail "two seconds became $elapsed seconds"
grep -Eq '^  Transferred 150 files, 4.0 MB in ' <<< "$out" || fail "incorrect summary: $out"
grep -Eq '^  Average [1-9][0-9.]* (MB|kB|B)/s, [1-9][0-9,]* files/s$' <<< "$out" || fail "incorrect rates: $out"
echo 'PASS: real elapsed seconds and nonzero byte/file rates'

# A carriage-return record must appear while the producer is still busy,
# even when stdout is a log file and the input pipe has not filled up.
{
    printf ' 0 0%% 0.00B/s 0:00:00 (xfr#0)\r'
    sleep 2
    printf ' 1024 100%% 1.00kB/s 0:00:02 (xfr#1)\n'
} | import_rsync_progress 0 0 no > "$TEST_DIR/live" &
progress_pid=$!
live=no
for ((attempt = 0; attempt < 20; attempt++)); do
    if [ -s "$TEST_DIR/live" ]; then live=yes; break; fi
    sleep 0.05
done
wait "$progress_pid"
[ "$live" = yes ] || fail 'progress waited for a full input buffer or EOF'
echo 'PASS: progress is displayed before the next record or EOF'

# uutils stdbuf, the coreutils of Ubuntu 26.04, makes a directory in TMPDIR
# for the library it preloads and leaves it there at every run. A stand-in
# does the same: the progress must leave TMPDIR as it found it, after a
# transfer and after one that was interrupted.
mkdir -p "$TEST_DIR/uutils" "$TEST_DIR/progress-tmp"
cat > "$TEST_DIR/uutils/stdbuf" <<'EOF'
#!/bin/bash
mktemp -d "${TMPDIR:-/tmp}/.tmpXXXXXX" > /dev/null || exit 125
while [ "$#" -gt 0 ]; do
    case "$1" in
        -*) shift ;;
        *) break ;;
    esac
done
exec "$@"
EOF
chmod +x "$TEST_DIR/uutils/stdbuf"
out=$(printf ' 1024 100%% 1.00kB/s 0:00:01 (xfr#1)\n' |
    PATH="$TEST_DIR/uutils:$PATH" TMPDIR="$TEST_DIR/progress-tmp" import_rsync_progress 0 0 no) ||
    fail "the progress failed with the stdbuf of uutils: $out"
grep -Fq '  Transferred 1 files, 1 kB in ' <<< "$out" || fail "the progress lost its summary with the stdbuf of uutils: $out"
[ -z "$(ls -A "$TEST_DIR/progress-tmp")" ] ||
    fail "the progress left $(ls -A "$TEST_DIR/progress-tmp") in TMPDIR with the stdbuf of uutils"
# Ctrl-C, a closed terminal or a kill reaches the whole pipe through its
# process group. Job control gives the pipe one of its own, and INT at its
# default, where a background job of a script ignores it. The pipe ends by
# itself after ten seconds when the signal does not end it.
# A shell started with SIGINT ignored, as an asynchronous command of a
# non-interactive shell is ("tests/run.sh &" in a script), passes that on
# to the pipe, which job control cannot undo: the INT case would see the
# pipe run to its end. Say why instead.
[ "$(trap -p INT)" != "trap -- '' SIGINT" ] ||
    fail 'SIGINT is ignored in this shell, so the INT case cannot stop the progress: run the suite in the foreground'
for signal in INT HUP TERM; do
    set -m
    # shellcheck disable=SC2016  # The inner shell expands $1.
    PATH="$TEST_DIR/uutils:$PATH" TMPDIR="$TEST_DIR/progress-tmp" bash -c '
        source "$1"
        sleep 10 | import_rsync_progress 0 0 no > /dev/null
    ' _ "$ROOT_DIR/docker/lib/import.sh" &
    progress_pid=$!
    set +m
    for ((attempt = 0; attempt < 100; attempt++)); do
        [ -z "$(find "$TEST_DIR/progress-tmp" -name '.tmp*' -print -quit)" ] || break
        sleep 0.05
    done
    [ -n "$(find "$TEST_DIR/progress-tmp" -name '.tmp*' -print -quit)" ] || {
        kill -KILL -- "-$progress_pid"
        fail "the stand-in for stdbuf did not run ($signal)"
    }
    kill -s "$signal" -- "-$progress_pid"
    status=0
    wait "$progress_pid" 2> /dev/null || status=$?
    [ "$status" -eq $((128 + $(kill -l "$signal"))) ] || fail "$signal did not stop the progress (status $status)"
    [ -z "$(ls -A "$TEST_DIR/progress-tmp")" ] ||
        fail "the progress stopped by $signal left $(ls -A "$TEST_DIR/progress-tmp") in TMPDIR with the stdbuf of uutils"
done
echo 'PASS: the progress leaves nothing in TMPDIR, even with the stdbuf of uutils'

# An unchanged mirror can check thousands of entries without copying data.
# Growing incremental totals are discovered entries, not a whole-site total.
out=$(
    {
        printf ' 0 0%% 0.00B/s 0:00:00 (xfr#0, ir-chk=1000/2000)\r'
        sleep 2
        printf ' 0 0%% 0.00B/s 0:00:02 (xfr#0, ir-chk=1000/42000)\r'
        sleep 1
        printf ' 0 0%% 0.00B/s 0:00:03 (xfr#0, to-chk=0/43000)\n'
    } | import_rsync_progress 0 0 yes
)
grep -Eq 'Checked: 41,000 of 42,000 entries found so far, scan running' <<< "$out" ||
    fail "a progressing scan must count the entries it discovered: $out"
grep -Eq 'Rates:   0 B/s, 0 files/s copied, [1-9][0-9,]* entries/s checked' <<< "$out" ||
    fail "a progressing scan with no copies must report its own rate: $out"
grep -Eq 'Average .*; 43,000 entries checked' <<< "$out" ||
    fail "a scan-only final summary must retain the checked-entry count: $out"
echo 'PASS: scan throughput and completion remain visible without copying files'

out=$(printf 'Number of files: 5000000000\nNumber of regular files transferred: 4000000000\nTotal file size: 12000000000 bytes\nTotal transferred file size: 11000000000 bytes\n' | import_rsync_stats_totals)
[ "$out" = $'4000000000\t11000000000\t5000000000\t12000000000\t5000000000' ] || fail "large totals overflowed: $out"
echo 'PASS: totals above 32-bit integer limits'

mkdir -p "$TEST_DIR/bin" "$TEST_DIR/logs" "$TEST_DIR/destination"
cat > "$TEST_DIR/bin/rsync" <<'RSYNC'
#!/bin/bash
for arg in "$@"; do
    if [ "$arg" = --dry-run ]; then
        printf 'Number of regular files transferred: 1\nTotal transferred file size: 1024 bytes\n'
        exit 0
    fi
done
if [ -n "${FIXTURE_LOG_READY:-}" ]; then
    while [ ! -f "$FIXTURE_LOG_READY" ]; do sleep 0.01; done
    printf 'KVS_IMPORT_SSH_READY\n' >&2
fi
if [ -n "${FIXTURE_FINISHED_SAMPLER:-}" ]; then
    for ((attempt = 0; attempt < 500; attempt++)); do
        if [ -s "$FIXTURE_FINISHED_SAMPLER" ]; then
            read -r sampler < "$FIXTURE_FINISHED_SAMPLER"
            kill -0 "$sampler" 2>/dev/null || break
        fi
        sleep 0.01
    done
    [ "$attempt" -lt 500 ] || exit 99
fi
printf ' 1024 100%% 1.00kB/s 0:00:01 (xfr#1)\n'
if [ "${FIXTURE_RSYNC_STATUS:-0}" -ne 0 ]; then
    echo 'rsync: fixture connection unexpectedly closed' >&2
fi
exit "${FIXTURE_RSYNC_STATUS:-0}"
RSYNC
chmod +x "$TEST_DIR/bin/rsync"
(
    PATH="$TEST_DIR/bin:$PATH"
    # The rsync pass alone: an ordered copy would run the real ssh first.
    IMPORT_TRANSFER_JOBS=1 IMPORT_REMOTE_SUDO=no IMPORT_SIZE_TIMEOUT=1 IMPORT_TRANSFER_RETRIES=0 IMPORT_TRANSFER_ORDER=name
    IMPORT_SSH_TARGET=root@source.test IMPORT_TRANSFER_LOG_DIR="$TEST_DIR/logs"
    import_ssh_rsh() { printf unused; }
    export FIXTURE_RSYNC_STATUS=12
    status=0
    import_remote_files /srv/example "$TEST_DIR/destination" yes > "$TEST_DIR/output" 2>&1 || status=$?
    [ "$status" -eq 12 ] || fail "rsync status 12 became $status"
    grep -q 'final rsync synchronization failed (status 12)' "$TEST_DIR/output" || fail 'missing rsync exit code'
    grep -q 'fixture connection unexpectedly closed' "$TEST_DIR/logs/final-rsync.err" || fail 'missing durable rsync error'
    grep -Fxq 'rsync=12 progress=0' "$TEST_DIR/logs/final.status" || fail 'missing pipeline exit codes'
    # A renderer failure must not turn a successful rsync into setup success.
    import_rsync_progress() { cat >/dev/null; return 7; }
    export FIXTURE_RSYNC_STATUS=0
    status=0
    import_remote_files /srv/example "$TEST_DIR/destination" yes > "$TEST_DIR/output" 2>&1 || status=$?
    [ "$status" -eq 7 ] || fail "renderer status 7 became $status"
    grep -Fxq 'rsync=0 progress=7' "$TEST_DIR/logs/final.status" || fail 'missing renderer exit code'
) || exit 1
echo 'PASS: rsync and progress failures retain distinct exit codes and diagnostics'

# A statistics sampler that already ended is no longer a process to kill.
# Its shutdown status must not replace the result of the file transfer.
(
    PATH="$TEST_DIR/bin:$PATH"
    IMPORT_TRANSFER_JOBS=1 IMPORT_REMOTE_SUDO=no IMPORT_TRANSFER_RETRIES=0 IMPORT_DISKSTATS_INTERVAL=1
    IMPORT_SSH_TARGET=root@source.test IMPORT_TRANSFER_LOG_DIR="$TEST_DIR/logs"
    import_ssh_rsh() { printf unused; }
    export FIXTURE_FINISHED_SAMPLER="$TEST_DIR/finished-sampler"
    export TMPDIR="$TEST_DIR/sampler-cleanup-tmp"
    mkdir "$TMPDIR"
    import_disk_sampler() {
        printf '%s\n' "$BASHPID" > "$FIXTURE_FINISHED_SAMPLER"
        return "$FIXTURE_SAMPLER_STATUS"
    }
    for sampler_status in 0 42; do
        for rsync_status in 0 12; do
            rm -f "$FIXTURE_FINISHED_SAMPLER"
            status=0
            FIXTURE_SAMPLER_STATUS=$sampler_status FIXTURE_RSYNC_STATUS=$rsync_status \
                import_remote_files /srv/example "$TEST_DIR/destination" yes > "$TEST_DIR/sampler-output" 2>&1 || status=$?
            [ "$status" -eq "$rsync_status" ] ||
                fail "sampler status $sampler_status changed rsync status $rsync_status to $status"
            [ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ] || fail 'sampler cleanup left transfer staging behind'
        done
    done
) || exit 1
echo 'PASS: an ended statistics sampler preserves transfer status and staging cleanup'

# The final rsync, the whole transfer with one worker, ended the import on
# a lost connection. It now starts again after a pause and counts against
# what is left; a pass that keeps failing, or another status, still stops.
mkdir -p "$TEST_DIR/drop-bin" "$TEST_DIR/drop-logs" "$TEST_DIR/drop-destination"
cat > "$TEST_DIR/drop-bin/rsync" <<'RSYNC'
#!/bin/bash
for arg in "$@"; do
    if [ "$arg" = --dry-run ]; then
        printf 'Number of regular files transferred: 2\nTotal transferred file size: 2048 bytes\n'
        exit 0
    fi
done
echo run >> "$FIXTURE_RUNS"
printf ' 1024 50%% 1.00kB/s 0:00:01 (xfr#1, to-chk=1/2)\n'
if [ "$(wc -l < "$FIXTURE_RUNS")" -le "$FIXTURE_DROPS" ]; then
    echo 'rsync: connection unexpectedly closed (1024 bytes received so far) [receiver]' >&2
    exit "$FIXTURE_DROP_STATUS"
fi
RSYNC
chmod +x "$TEST_DIR/drop-bin/rsync"
(
    PATH="$TEST_DIR/drop-bin:$PATH"
    IMPORT_TRANSFER_JOBS=1 IMPORT_REMOTE_SUDO=no IMPORT_SIZE_TIMEOUT=1 IMPORT_TRANSFER_RETRY_PAUSE=0 IMPORT_TRANSFER_ORDER=name
    IMPORT_SSH_TARGET=root@source.test IMPORT_TRANSFER_LOG_DIR="$TEST_DIR/drop-logs"
    import_ssh_rsh() { printf unused; }
    export FIXTURE_RUNS="$TEST_DIR/drop-runs"
    : > "$FIXTURE_RUNS"
    status=0
    FIXTURE_DROPS=1 FIXTURE_DROP_STATUS=12 import_remote_files /srv/example "$TEST_DIR/drop-destination" yes > "$TEST_DIR/drop-output" 2>&1 || status=$?
    [ "$status" -eq 0 ] || fail "a final rsync that lost its connection must start again, status $status: $(cat "$TEST_DIR/drop-output")"
    [ "$(wc -l < "$FIXTURE_RUNS")" -eq 2 ] || fail "the final rsync must run twice"
    grep -q '^  The final rsync lost its connection to the old server (rsync status 12); attempt 2 of 9 in 0 s, from what already arrived\.$' "$TEST_DIR/drop-output" ||
        fail "the new attempt must be announced: $(cat "$TEST_DIR/drop-output")"
    grep -q '^  Copied:  1 kB of 2 kB (50%), 1 of 2 files' "$TEST_DIR/drop-output" || fail "the first attempt must count the whole: $(cat "$TEST_DIR/drop-output")"
    grep -q '^  Copied:  1 kB of 1 kB (100%), 1 of 1 files' "$TEST_DIR/drop-output" || fail "the new attempt must count what is left: $(cat "$TEST_DIR/drop-output")"
    grep -Fxq 'rsync=0 progress=0' "$TEST_DIR/drop-logs/final.status" || fail 'the last attempt must be saved'
    : > "$FIXTURE_RUNS"
    status=0
    FIXTURE_DROPS=99 FIXTURE_DROP_STATUS=255 IMPORT_TRANSFER_RETRIES=2 import_remote_files /srv/example "$TEST_DIR/drop-destination" yes > "$TEST_DIR/drop-output" 2>&1 || status=$?
    [ "$status" -eq 255 ] || fail "a final rsync that keeps failing must stop with its status, got $status"
    [ "$(wc -l < "$FIXTURE_RUNS")" -eq 3 ] || fail "the final rsync must run three times"
    grep -q '^ERROR: final rsync synchronization failed (status 255) after 3 attempts; see the errors above$' "$TEST_DIR/drop-output" ||
        fail "the attempts must be counted in the error: $(cat "$TEST_DIR/drop-output")"
    : > "$FIXTURE_RUNS"
    status=0
    FIXTURE_DROPS=1 FIXTURE_DROP_STATUS=23 import_remote_files /srv/example "$TEST_DIR/drop-destination" yes > "$TEST_DIR/drop-output" 2>&1 || status=$?
    [ "$status" -eq 23 ] && [ "$(wc -l < "$FIXTURE_RUNS")" -eq 1 ] || fail "status 23 must stop at once, got $status"
    # The setup takes a number from 0 to 100, a leading zero included.
    : > "$FIXTURE_RUNS"
    status=0
    FIXTURE_DROPS=1 FIXTURE_DROP_STATUS=12 IMPORT_TRANSFER_RETRIES=08 import_remote_files /srv/example "$TEST_DIR/drop-destination" yes > "$TEST_DIR/drop-output" 2>&1 || status=$?
    [ "$status" -eq 0 ] && grep -q 'attempt 2 of 9 in 0 s' "$TEST_DIR/drop-output" ||
        fail "IMPORT_TRANSFER_RETRIES=08 must give eight new attempts, status $status: $(cat "$TEST_DIR/drop-output")"
) || exit 1
echo 'PASS: a final rsync that lost its connection starts again from what is left'

mkdir -p "$TEST_DIR/plan" "$TEST_DIR/worker-logs"
printf 'file\0' > "$TEST_DIR/plan/1.list"
status=0
PATH="$TEST_DIR/bin:$PATH" FIXTURE_RSYNC_STATUS=12 IMPORT_TRANSFER_LOG_DIR="$TEST_DIR/worker-logs" IMPORT_TRANSFER_RETRIES=0 \
    import_rsync_workers "$TEST_DIR/plan" 1 unused > "$TEST_DIR/worker-output" 2>&1 || status=$?
[ "$status" -eq 12 ] || fail "worker status 12 became $status"
rm -rf "$TEST_DIR/plan"
grep -q 'fixture connection unexpectedly closed' "$TEST_DIR/worker-logs/1.err" || fail 'worker cleanup lost its diagnostics'
grep -Fxq 12 "$TEST_DIR/worker-logs/1.status" || fail 'worker exit code was not saved'
echo 'PASS: worker diagnostics survive temporary file-list cleanup'

# Delay opening a worker's stdout, before its stderr redirection can run.
# This makes the child-startup race deterministic: readiness must never try
# to read a diagnostics file that the parent has not opened yet.
mkdir -p "$TEST_DIR/startup-plan" "$TEST_DIR/startup-logs"
printf 'file\0' > "$TEST_DIR/startup-plan/1.list"
mkfifo "$TEST_DIR/startup-plan/1.log"
(
    sleep 0.25
    exec 3< "$TEST_DIR/startup-plan/1.log"
    rm "$TEST_DIR/startup-plan/1.log"
    : > "$TEST_DIR/startup-plan/1.log"
    : > "$TEST_DIR/startup-plan/reader-ready"
    cat <&3 >> "$TEST_DIR/startup-plan/1.log"
) &
reader_pid=$!
status=0
LC_ALL=C PATH="$TEST_DIR/bin:$PATH" FIXTURE_RSYNC_STATUS=0 \
    FIXTURE_LOG_READY="$TEST_DIR/startup-plan/reader-ready" \
    IMPORT_RSYNC_SERIAL_AUTH=yes IMPORT_TRANSFER_LOG_DIR="$TEST_DIR/startup-logs" \
    import_rsync_workers "$TEST_DIR/startup-plan" 1 unused > "$TEST_DIR/startup-output" 2>&1 || status=$?
wait "$reader_pid"
[ "$status" -eq 0 ] || fail "delayed worker startup returned $status"
if grep -q 'No such file or directory' "$TEST_DIR/startup-output"; then
    fail 'SSH readiness polled diagnostics before the log existed'
fi
grep -Fxq KVS_IMPORT_SSH_READY "$TEST_DIR/startup-logs/1.err" || fail 'the SSH readiness marker was lost'
grep -Fxq 0 "$TEST_DIR/startup-logs/1.status" || fail 'delayed worker status was not saved'
echo 'PASS: delayed child startup cannot race diagnostic-file creation'

# Exercise the setup caller without touching /var/www or contacting SSH.
awk '
    /^import_fetch_remote\(\) \{/ { capture = 1 }
    capture { print }
    capture && /^}$/ { exit }
' "$ROOT_DIR/docker/setup.sh" > "$TEST_DIR/fetch.sh"
# shellcheck source=/dev/null
source "$TEST_DIR/fetch.sh"
DOMAIN=example.test IMPORT_STAGING="$TEST_DIR/staging" LOG_DIR="$TEST_DIR/setup-logs"
IMPORT_REMOTE_COMPRESSOR=gzip IMPORT_REMOTE_DATABASE_FORMAT=sql IMPORT_REMOTE_PORT=22
IMPORT_REMOTE_DIR=/srv/example IMPORT_REMOTE_RSYNC=yes IMPORT_EXPORTER=unused
IMPORT_SSH_TARGET=root@source.test IMPORT_EXCLUDE_PATTERNS=()
RED='' GREEN='' CYAN='' NC=''
mkdir -p "$LOG_DIR"
import_remote_dump() { printf 'synthetic dump\n' > "$3"; }
import_destination_ready() { return 0; }
import_mark_destination() { return 0; }
import_ssh_close() { return 0; }
# The links are searched again after the transfer, failed or not.
import_remote_recheck_links() { printf 'recheck %s\n' "${3:-required}" >> "$TEST_DIR/recheck-calls"; }
import_remote_files() {
    printf 'durable fixture error\n' > "$IMPORT_TRANSFER_LOG_DIR/final-rsync.err"
    return 12
}
status=0
(import_fetch_remote) > "$TEST_DIR/fetch-output" 2>&1 || status=$?
[ "$status" -eq 12 ] || fail "setup discarded status 12: $status"
[ "$(cat "$TEST_DIR/recheck-calls")" = 'recheck best-effort' ] || fail "a failed transfer must still look at the links: $(cat "$TEST_DIR/recheck-calls")"
grep -q 'file transfer failed (status 12)' "$TEST_DIR/fetch-output" || fail 'setup omitted the failure status'
saved=$(sed -n 's/^  Transfer diagnostics: //p' "$TEST_DIR/fetch-output")
[[ "$saved" == "$LOG_DIR"/import-transfer.* ]] || fail 'setup omitted the diagnostics path'
bash -eu -c 'grep -Fxq "durable fixture error" "$1/final-rsync.err"' bash "$saved" || fail 'a fresh process cannot read saved diagnostics'
[ "$(stat -c %a "$saved")" = 700 ] || fail 'diagnostics directory is not private'
import_remote_files() { return 0; }
import_fetch_remote > "$TEST_DIR/fetch-success"
[ "$(sed -n 2p "$TEST_DIR/recheck-calls")" = 'recheck required' ] || fail "a transfer must be followed by the search for links: $(cat "$TEST_DIR/recheck-calls")"
mapfile -t remaining < <(find "$LOG_DIR" -mindepth 1 -maxdepth 1 -type d)
[ "${#remaining[@]}" -eq 1 ] && [ "${remaining[0]}" = "$saved" ] || fail 'success removed previous errors or left a new diagnostics directory'
echo 'PASS: setup preserves failed diagnostics across processes and cleans successful attempts'

# A run that stopped during the file transfer leaves its dump: with
# IMPORT_REUSE_DUMP=yes the same command takes it again instead of a new
# export, once it is known to come from the same source and to be whole.
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/native-import.sh"
IMPORT_TABLES_PREFIX=ktvs_ IMPORT_MARKER_DIR="$TEST_DIR/staging"
import_remote_dump() { echo exported >> "$TEST_DIR/reuse-calls"; printf 'new export\n' > "$3"; }
import_remote_files() { echo files >> "$TEST_DIR/reuse-calls"; return 0; }
reuse_marker() { printf '%s\n' "$1" > "$TEST_DIR/staging/example.test.source"; }
reuse_run() {
    local status=0
    rm -f "$TEST_DIR/reuse-calls"
    (IMPORT_REUSE_DUMP=$1 import_fetch_remote) > "$TEST_DIR/reuse-output" 2>&1 || status=$?
    touch "$TEST_DIR/reuse-calls"
    return "$status"
}
# reuse_sql_dump whole|cut: a dump of one table, with or without the line
# mariadb-dump ends a complete dump with.
reuse_sql_dump() {
    {
        cat <<'SQL'
CREATE TABLE `ktvs_options` (
  `variable` varchar(64)
);
SQL
        [ "$1" = cut ] || echo '-- Dump completed on 2026-10-01'
    } | gzip > "$sql_dump"
}
sql_dump="$TEST_DIR/staging/example.test.sql.gz"
reuse_sql_dump whole
reuse_marker ssh://root@source.test:22/srv/example
cp "$sql_dump" "$TEST_DIR/sql-dump.copy"
reuse_run yes || fail "a whole dump of the same source was refused: $(cat "$TEST_DIR/reuse-output")"
[ "$(cat "$TEST_DIR/reuse-calls")" = files ] || fail "the database was exported again, or the files did not follow: $(cat "$TEST_DIR/reuse-calls")"
cmp -s "$sql_dump" "$TEST_DIR/sql-dump.copy" || fail 'the reused dump changed'
grep -Fq 'Reusing the dump received on' "$TEST_DIR/reuse-output" || fail 'the reuse is not reported'
if grep -Fq 'Dump received:' "$TEST_DIR/reuse-output"; then fail 'a reused dump is reported as received'; fi

reuse_sql_dump cut
reuse_marker ssh://root@source.test:22/srv/example
cp "$sql_dump" "$TEST_DIR/sql-dump.copy"
if reuse_run yes; then fail 'a dump cut off before its completion line was reused'; fi
grep -Fq 'is incomplete or unreadable' "$TEST_DIR/reuse-output" || fail "missing reason for a cut dump: $(cat "$TEST_DIR/reuse-output")"
[ ! -s "$TEST_DIR/reuse-calls" ] || fail "a refused reuse exported or copied: $(cat "$TEST_DIR/reuse-calls")"
cmp -s "$sql_dump" "$TEST_DIR/sql-dump.copy" || fail 'a refused dump was removed or changed'

reuse_sql_dump whole
reuse_marker ssh://root@other.test:22/srv/example
if reuse_run yes; then fail 'a dump of another source was reused'; fi
grep -Fq 'was not received from ssh://root@source.test:22/srv/example (the last import here came from ssh://root@other.test:22/srv/example)' "$TEST_DIR/reuse-output" ||
    fail "missing reason for another source: $(cat "$TEST_DIR/reuse-output")"
[ ! -s "$TEST_DIR/reuse-calls" ] || fail 'a dump of another source led to a transfer'
reuse_marker ssh://root@source.test:22/srv/example

rm -f "$sql_dump"
if reuse_run yes; then fail 'a missing dump was reused'; fi
grep -Fq 'no dump received by an earlier run' "$TEST_DIR/reuse-output" || fail "missing reason for an absent dump: $(cat "$TEST_DIR/reuse-output")"
[ ! -s "$TEST_DIR/reuse-calls" ] || fail 'an absent dump led to a transfer'

printf 'old export\n' > "$sql_dump"
reuse_run no || fail "a fresh export failed: $(cat "$TEST_DIR/reuse-output")"
[ "$(paste -sd' ' "$TEST_DIR/reuse-calls")" = 'exported files' ] || fail "without IMPORT_REUSE_DUMP the database must be exported again: $(cat "$TEST_DIR/reuse-calls")"
grep -Fq 'IMPORT_REUSE_DUMP=yes takes it again' "$TEST_DIR/reuse-output" || fail 'the replaced dump is not pointed out'
[ "$(cat "$sql_dump")" = 'new export' ] || fail 'the new export did not replace the old dump'

# A run records its source right after its dump: a whole dump newer than
# that record came from a run that stopped in between, possibly one
# pointed at another old server.
reuse_sql_dump whole
touch -d '1 minute ago' "$TEST_DIR/staging/example.test.source"
if reuse_run yes; then fail 'a dump newer than the record of its source was reused'; fi
grep -Fq 'arrived after the last import from ssh://root@source.test:22/srv/example started' "$TEST_DIR/reuse-output" ||
    fail "missing reason for a dump newer than its source record: $(cat "$TEST_DIR/reuse-output")"
[ ! -s "$TEST_DIR/reuse-calls" ] || fail 'a dump newer than its source record led to a transfer'

# The same for a native bundle, the format an old MariaDB 11 server gives.
IMPORT_REMOTE_DATABASE_FORMAT=directory
import_native_target_supported() { return 0; }
native_dump="$TEST_DIR/staging/example.test.mariadb.tar.gz"
mkdir -p "$TEST_DIR/bundle/data"
printf 'format=2\ncomplete=yes\nsource_database=old\ntables_prefix=ktvs_\nkvs_version=7.0.2\ntables=1\n' > "$TEST_DIR/bundle/kvs-native-export.manifest"
cat > "$TEST_DIR/bundle/data/ktvs_options.sql" <<'SQL'
CREATE TABLE `ktvs_options` (`variable` varchar(64) NOT NULL PRIMARY KEY) ENGINE=InnoDB;
SQL
head -c 300000 /dev/urandom | base64 -w 76 | sed 's/^/v/' > "$TEST_DIR/bundle/data/ktvs_options.txt"
(cd "$TEST_DIR/bundle" && sha256sum kvs-native-export.manifest data/* > SHA256SUMS)
tar -czf "$native_dump" -C "$TEST_DIR/bundle" kvs-native-export.manifest SHA256SUMS data
reuse_marker ssh://root@source.test:22/srv/example
reuse_run yes || fail "a whole native bundle was refused: $(cat "$TEST_DIR/reuse-output")"
[ "$(cat "$TEST_DIR/reuse-calls")" = files ] || fail "a whole native bundle was exported again: $(cat "$TEST_DIR/reuse-calls")"
head -c "$(($(stat -c %s "$native_dump") / 2))" "$native_dump" > "$TEST_DIR/cut.tar.gz"
mv "$TEST_DIR/cut.tar.gz" "$native_dump"
reuse_marker ssh://root@source.test:22/srv/example
if reuse_run yes; then fail 'a native bundle cut in half was reused'; fi
grep -Fq 'is incomplete or unreadable' "$TEST_DIR/reuse-output" || fail "missing reason for a cut bundle: $(cat "$TEST_DIR/reuse-output")"
[ ! -s "$TEST_DIR/reuse-calls" ] || fail 'a cut native bundle led to a transfer'
IMPORT_REMOTE_DATABASE_FORMAT=sql
echo 'PASS: a run takes the dump an interrupted run received only when asked, from the same source and whole'

# The size of the dump is redrawn in place while the old server reports on
# stderr: each of its messages keeps a line of its own on the terminal
# instead of following the size ("  Received 0 MBDumping ..."), and the
# size is gone once the dump is in.
screen() {
    python3 -c '
import sys
data = sys.stdin.read()
lines, line, col, i = [], [], 0, 0
while i < len(data):
    if data.startswith("\033[K", i):
        del line[col:]
        i += 3
        continue
    c = data[i]
    if c == "\r":
        col = 0
    elif c == "\n":
        lines.append("".join(line))
        line, col = [], 0
    else:
        if col < len(line):
            line[col] = c
        else:
            line.append(c)
        col += 1
    i += 1
lines.append("".join(line))
print("\n".join(lines))
'
}
: > "$TEST_DIR/dump.sql.zst"
{
    (sleep 1; echo 'Dumping kvs with mariadb-dump, compressed with zstd' >&2; sleep 1) &
    import_watch_file_size "$TEST_DIR/dump.sql.zst" "$!" Received
    echo '  Dump in'
} > "$TEST_DIR/dump-screen.raw" 2>&1
screen < "$TEST_DIR/dump-screen.raw" > "$TEST_DIR/dump-screen"
grep -Fxq 'Dumping kvs with mariadb-dump, compressed with zstd' "$TEST_DIR/dump-screen" ||
    fail "the old server's message shares its line with the dump size: $(cat "$TEST_DIR/dump-screen")"
if grep -q 'Received' "$TEST_DIR/dump-screen"; then
    fail "the dump size stayed on the terminal after the dump: $(cat "$TEST_DIR/dump-screen")"
fi
echo 'PASS: the old server messages keep their own line under the dump size'

# The paths left behind are plain names: a wildcard is refused, even when it
# matches names in the directory the setup runs from, and never replaced by
# them.
mkdir -p "$TEST_DIR/setup-directory/bin"
(
    cd "$TEST_DIR/setup-directory"
    import_remote_paths_ok 'b*' && fail 'a wildcard was taken for the files of the current directory'
    import_remote_paths_ok $'backup  contents/videos_sources\n.cache ' || fail 'plain paths were refused'
) || exit 1
echo 'PASS: a wildcard among the paths left behind is refused wherever the setup runs'
