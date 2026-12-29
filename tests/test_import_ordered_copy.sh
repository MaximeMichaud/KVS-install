#!/bin/bash
# The ordered copy of a transfer with one worker: the walker of
# docker/lib/import-ordered-copy.pl alone (chunks that cover the site once,
# each in block order, resume points), then import_remote_files through a
# fake ssh that runs the old server's side here: the result against
# rsync -aH, links, hard links and deletions through the rsync pass, a
# connection lost in a chunk within a run and between runs, files the old
# server cannot read (in the tar stream too), and the fallbacks to the
# rsync alone.
# shellcheck disable=SC2034
set -uo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# The block map (FIEMAP) needs a disk filesystem; /tmp is often a tmpfs.
TEST_DIR=$(mktemp -d "${KVS_TEST_DISK_DIR:-${TMPDIR:-/var/tmp}}/kvs-ordered-copy.XXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
# shellcheck source=/dev/null
source "$ROOT_DIR/docker/lib/import.sh"
WALKER="$ROOT_DIR/docker/lib/import-ordered-copy.pl"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }

# A helper: "blocks <file...>" prints the first physical byte of each
# file, the walker's key computed apart; "members <site> <archive>" prints
# the members of a chunk in hexadecimal, one a line, and fails when their
# order is not the order of their first blocks in the site.
cat > "$TEST_DIR/check.pl" <<'PERL'
use strict;
use warnings;
use Fcntl;

sub first_block {
    my ($file) = @_;
    sysopen my $fh, $file, O_RDONLY or die "$file: $!\n";
    my $map = pack('QQLLLL', 0, ~0, 0, 0, 1, 0) . ("\0" x 56);
    ioctl($fh, 0xC020660B, $map) or die "FIEMAP $file: $!\n";
    return unpack('L', substr($map, 20, 4)) ? unpack('Q', substr($map, 40, 8)) : 0;
}

my $what = shift @ARGV;
if ($what eq 'blocks') {
    print first_block($_), "\n" for @ARGV;
    exit 0;
}
my ($site, $archive) = @ARGV;
my %escapes = (n => "\n", t => "\t", a => "\a", b => "\b", f => "\f", r => "\r", v => "\x0b");
open my $list, '-|', 'tar', '-tf', $archive or die "tar: $!\n";
my $previous = -1;
while (my $name = <$list>) {
    chomp $name;
    next if $name =~ m{/$};  # Parent modes, outside the file count.
    $name =~ s{\\(?:([0-7]{3})|(.))}{defined $1 ? chr(oct $1) : ($escapes{$2} // $2)}ge;
    my $block = first_block("$site/$name");
    die "$name comes before a file at a lower block\n" if $block < $previous;
    $previous = $block;
    print unpack('H*', $name), "\n";
}
close $list or die "tar -t failed\n";
PERL

# make_site <directory> <outside directory>: files written out of name
# order and flushed one by one, so that blocks and names disagree; links,
# a hard link pair, names tar and the shell find awkward, an empty
# directory and the paths the exporter leaves behind.
make_site() {
    local site="$1" outside="$2" i name

    mkdir -p "$site/contents/videos_screenshots/0/1/180x135" "$site/contents/videos_screenshots/0/2/180x135" \
        "$site/contents/videos/0/1" "$site/admin/include" "$site/empty" "$site/tmp" "$site/backup" "$outside/deep"
    for i in 9 3 7 1 5 2 8 4 6; do
        for name in "$site/contents/videos_screenshots/0/1/180x135/$i.jpg" "$site/contents/videos_screenshots/0/2/180x135/$i.jpg"; do
            head -c $((4096 + i * 1500)) /dev/urandom > "$name"
            sync "$name"
        done
    done
    head -c 300000 /dev/urandom > "$site/contents/videos/0/1/1.mp4"
    printf '<?php\n' > "$site/admin/include/setup.php"
    : > "$site/admin/include/empty.php"
    chmod 0600 "$site/admin/include/setup.php"
    chmod 0751 "$site/contents/videos"
    printf 'space' > "$site/with space.txt"
    printf 'newline' > "$site/$(printf 'new\nline.txt')"
    printf 'dash' > "$site/-dash.txt"
    printf 'latin' > "$site/$(printf 'caf\351.txt')"
    printf 'long' > "$site/admin/$(printf 'l%.0s' {1..150}).txt"
    printf 'linked' > "$site/admin/hard-a"
    ln "$site/admin/hard-a" "$site/contents/hard-b"
    ln -s ../admin/include/setup.php "$site/contents/inside-link"
    printf 'outside file' > "$outside/file.txt"
    printf 'outside deep' > "$outside/deep/deep.txt"
    ln -s "$outside" "$site/contents/store"
    ln -s "$outside/file.txt" "$site/contents/store-file"
    printf 'part' > "$site/tmp/upload.part"
    printf 'old' > "$site/backup/old.sql"
    age_tree "$site" "$outside"
    touch -d '2024-01-02 03:04:05.123456789' "$site/admin/include/setup.php" "$site/with space.txt"
}

# age_tree <directory...>: every entry dated in the past, to the
# nanosecond. rsync takes times in the same second as equal (its default
# --modify-window), so a directory or a link copied within the second it
# was made would keep the time of the copy.
age_tree() {
    find "$@" -exec touch -h -d '2024-03-04 05:06:07.987654321' {} +
}

reference() {
    rm -rf "$TEST_DIR/reference"
    rsync -a -H -s --copy-unsafe-links --exclude='/tmp/*' --exclude=/backup "$SITE/" "$TEST_DIR/reference/"
    chmod 0700 "$TEST_DIR/reference"
}

# same_tree <reference> <copy>: nothing rsync -aH would change, contents
# compared, modification times to the nanosecond.
same_tree() {
    local out

    out=$(rsync -a -H -n -i -c --delete --modify-window=-1 "$1/" "$2/" 2>&1) || return 1
    [ -z "$out" ] || { printf '%s\n' "$out" >&2; return 1; }
}

# A fake ssh: ssh's calling convention, the command run here by bash -c,
# each command line logged. FAKE_SSH_DROP=<n> cuts the stream of the nth
# chunk session after FAKE_SSH_DROP_BYTES bytes and ends it as a lost
# connection does, and FAKE_SSH_DROP_RSYNC=<n> the nth rsync session;
# FAKE_SSH_NO_PERL plays an old server without perl,
# FAKE_SSH_PRELOAD loads a library into the programs of the old server, and
# FAKE_SSH_TAR_OPTIONS gives options to its tar.
mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/ssh" <<'SSH'
#!/bin/bash
while [ $# -gt 0 ]; do
    case "$1" in
        -O) exit 0 ;;
        -o | -p | -i | -S | -l) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift
printf '%s\n' "$*" >> "$FAKE_SSH_LOG"
if [ -n "${FAKE_SSH_NO_PERL:-}" ]; then
    perl() { echo 'bash: perl: command not found' >&2; return 127; }
    export -f perl
fi
[ -z "${FAKE_SSH_TAR_OPTIONS:-}" ] || export TAR_OPTIONS="$FAKE_SSH_TAR_OPTIONS"
[ -z "${FAKE_SSH_PRELOAD:-}" ] || export LD_PRELOAD="$FAKE_SSH_PRELOAD"
case "$*" in
    *'perl - chunk '*)
        if [ "$(grep -c 'perl - chunk ' "$FAKE_SSH_LOG")" = "${FAKE_SSH_DROP:-0}" ]; then
            bash -c "$*" | head -c "${FAKE_SSH_DROP_BYTES:-20000}"
            exit 255
        fi
        ;;
    *' --server '*)
        echo session >> "$FAKE_SSH_LOG.rsync"
        if [ "$(wc -l < "$FAKE_SSH_LOG.rsync")" -eq "${FAKE_SSH_DROP_RSYNC:-0}" ]; then
            bash -c "echo \$\$ > '$FAKE_SSH_LOG.pid'; exec $*" | { dd bs=64k count=3000000 iflag=count_bytes status=none; kill -KILL "$(cat "$FAKE_SSH_LOG.pid")"; }
            exit 255
        fi
        ;;
esac
exec bash -c "$*"
SSH
chmod +x "$TEST_DIR/bin/ssh"
IMPORT_SSH_COMMAND=("$TEST_DIR/bin/ssh")
IMPORT_SSH_OPTS=()
IMPORT_SSH_TARGET=root@old.test
IMPORT_REMOTE_PREFIX=()
IMPORT_REMOTE_SUDO=no
IMPORT_TRANSFER_JOBS=1
IMPORT_TRANSFER_ORDER=disk
IMPORT_TRANSFER_CHUNK=5
IMPORT_TRANSFER_RETRY_PAUSE=0
IMPORT_MARKER_DIR="$TEST_DIR/markers"
export FAKE_SSH_LOG="$TEST_DIR/ssh.log"
mkdir -p "$IMPORT_MARKER_DIR"

SITE="$TEST_DIR/site"
OUTSIDE="$TEST_DIR/outside"
make_site "$SITE" "$OUTSIDE"
if ! perl "$TEST_DIR/check.pl" blocks "$SITE/contents/videos/0/1/1.mp4" > /dev/null 2>&1; then
    echo "SKIP: no block map (FIEMAP) under ${KVS_TEST_DISK_DIR:-${TMPDIR:-/var/tmp}}; set KVS_TEST_DISK_DIR to a directory on a disk filesystem"
    exit 0
fi
EXCLUDES=('/tmp/*' '/backup')
reference

# point_of <n>: the resume point the nth chunk session of the log got.
point_of() {
    grep 'perl - chunk ' "$FAKE_SSH_LOG" | sed -n "${1}p" | awk '{ print $7 }'
}

test_walker_chunks() {
    local point=start n=0 line count bytes files=0 chunks=0 out="$TEST_DIR/walk"
    local -a patterns=("$(hex '/tmp/*')" "$(hex /backup)")

    mkdir -p "$out"
    while :; do
        n=$((n + 1))
        [ "$n" -le 50 ] || fail "the walk does not end"
        perl - chunk "$SITE" 4 40000 "$point" "${patterns[@]}" < "$WALKER" > "$out/$n.tar" 2> "$out/$n.err" ||
            fail "chunk $n: status $?: $(cat "$out/$n.err")"
        line=$(grep '^KVS-ORDER chunk ' "$out/$n.err")
        if [ -n "$line" ]; then
            perl "$TEST_DIR/check.pl" members "$SITE" "$out/$n.tar" > "$out/$n.members" ||
                fail "chunk $n is not in the order of its blocks"
            read -r _ _ count bytes point <<< "$line"
            [ "$count" -eq "$(wc -l < "$out/$n.members")" ] || fail "chunk $n reports $count files, holds $(wc -l < "$out/$n.members")"
            [ "$count" -le 4 ] || fail "chunk $n holds $count files, more than 4"
            [ "$count" -eq 1 ] || [ "$bytes" -le 40000 ] || fail "chunk $n holds $bytes bytes, more than 40000"
            files=$((files + count))
            chunks=$((chunks + 1))
        fi
        grep -qx 'KVS-ORDER end' "$out/$n.err" && break
    done
    cat "$out"/*.members | LC_ALL=C sort > "$out/all"
    [ -z "$(uniq -d "$out/all")" ] || fail "files sent twice"
    [ "$files" -eq "$(wc -l < "$out/all")" ] || fail "the reports count $files files, the archives $(wc -l < "$out/all")"
    # Every regular file with one name, the files of a link that leaves the
    # site to a directory, nothing excluded, no hard link, no link.
    (cd "$TEST_DIR/reference" && find . -type f -links 1 ! -path ./contents/store-file -print0) |
        perl -0 -ne 'chomp; print unpack("H*", $_), "\n"' | LC_ALL=C sort > "$out/expected"
    cmp -s "$out/expected" "$out/all" || fail "the chunks do not cover the site: $(diff "$out/expected" "$out/all")"
    grep -qx "$(hex ./contents/store/deep/deep.txt)" "$out/all" || fail "a link that leaves the site to a directory is walked into"
    pass "the chunks cover every regular file once, each in block order ($files files, $chunks chunks)"
}

test_walker_refusals() {
    local status=0 loop="$TEST_DIR/loop"

    perl - chunk relative 4 40000 start < "$WALKER" > /dev/null 2>&1 || status=$?
    [ "$status" -eq 2 ] || fail "a relative site directory must be refused, status $status"
    status=0
    perl - chunk "$SITE" 4 40000 'not-hex' < "$WALKER" > /dev/null 2>&1 || status=$?
    [ "$status" -eq 2 ] || fail "a point that is not hexadecimal must be refused, status $status"
    status=0
    perl - chunk "$SITE" 4 40000 "$(hex 'a/../b')" < "$WALKER" > /dev/null 2>&1 || status=$?
    [ "$status" -eq 2 ] || fail "a point with .. must be refused, status $status"
    # A link back to a directory the walk is in would never end.
    mkdir -p "$loop/a"
    printf 'once' > "$loop/a/f"
    ln -s "$loop" "$loop/a/up"
    timeout 20 perl - chunk "$loop" 100 40000 start < "$WALKER" > "$TEST_DIR/loop.tar" 2> "$TEST_DIR/loop.err" ||
        fail "a link loop must end the walk: $(cat "$TEST_DIR/loop.err")"
    [ "$(tar -tf "$TEST_DIR/loop.tar" | sed -e "\|/$|d")" = ./a/f ] || fail "a link loop must not send files twice: $(tar -tf "$TEST_DIR/loop.tar")"
    pass "the walker refuses what it was not meant to get and ends link loops"
}

# run_import <destination> <output> [variable=value...]: import_remote_files
# in a subshell with these settings; prints its status.
run_import() {
    local destination="$1" output="$2" status=0
    shift 2
    (
        for setting in "$@"; do
            export "${setting?}"
        done
        import_remote_files "$SITE" "$destination" yes "${EXCLUDES[@]}"
    ) > "$output" 2>&1 || status=$?
    echo "$status"
}

test_ordered_copy_then_rsync() {
    local destination="$TEST_DIR/dest" status sessions

    : > "$FAKE_SSH_LOG"
    status=$(run_import "$destination" "$TEST_DIR/copy.out")
    [ "$status" -eq 0 ] || fail "the transfer failed with status $status: $(cat "$TEST_DIR/copy.out")"
    grep -q 'each read in the order of its blocks' "$TEST_DIR/copy.out" || fail "the ordered copy did not run: $(cat "$TEST_DIR/copy.out")"
    grep -q 'Checking the whole site with one rsync' "$TEST_DIR/copy.out" || fail "the rsync pass did not run"
    sessions=$(grep -c 'perl - chunk ' "$FAKE_SSH_LOG")
    [ "$sessions" -ge 4 ] || fail "chunks of 5 files must take several sessions, got $sessions"
    same_tree "$TEST_DIR/reference" "$destination" || fail "the copy differs from rsync -aH"
    [ "$(stat -c %i "$destination/admin/hard-a")" = "$(stat -c %i "$destination/contents/hard-b")" ] || fail "hard links must stay linked"
    [ -L "$destination/contents/inside-link" ] || fail "a link inside the site stays a link"
    [ -d "$destination/contents/store" ] && [ ! -L "$destination/contents/store" ] || fail "a link that leaves the site comes as a directory"
    [ ! -e "$IMPORT_MARKER_DIR/dest.order" ] || fail "a finished copy keeps no resume point"
    pass "the ordered copy and the rsync pass give what rsync -aH gives ($sessions sessions)"
}

# A server joined to a Windows domain has groups such as "domain users": the
# size of a file must still be read in the listing of its archive.
test_progress_with_a_space_in_the_group() {
    local group destination="$TEST_DIR/dest-group" output

    for group in users 'domain\ users'; do
        : > "$FAKE_SSH_LOG"
        rm -rf "$destination"
        [ "$(run_import "$destination" "$TEST_DIR/group.out" FAKE_SSH_TAR_OPTIONS="--group=$group:100")" -eq 0 ] ||
            fail "the transfer failed: $(cat "$TEST_DIR/group.out")"
        output="${output:-}$(grep -m 1 '^  Transferred ' "$TEST_DIR/group.out" | sed 's/ in .*//')|"
    done
    [ "${output%%|*}|${output%%|*}|" = "$output" ] || fail "the group changes the bytes counted: $output"
    pass "a space in the group of a file leaves its size in the progress"
}

# The rsync pass moves no data for a file a chunk brought: rsync writes
# what it transfers to a new file renamed into place, a new inode.
test_rsync_pass_moves_no_data() {
    local destination="$TEST_DIR/dest-inodes" status before after

    mkdir -p "$destination"
    import_ordered_copy "$WALKER" "$SITE" "$destination" "" 5 start "${EXCLUDES[@]}" > "$TEST_DIR/inodes-copy.out" 2>&1 ||
        fail "the ordered copy alone failed: $(cat "$TEST_DIR/inodes-copy.out")"
    before=$(cd "$destination" && find . -type f -printf '%i %p\n' | LC_ALL=C sort)
    [ -n "$before" ] || fail "the ordered copy brought nothing"
    : > "$FAKE_SSH_LOG"
    status=$(run_import "$destination" "$TEST_DIR/inodes.out")
    [ "$status" -eq 0 ] || fail "the rsync pass failed with status $status"
    ! grep -q 'perl - chunk' "$FAKE_SSH_LOG" || fail "files no ordered copy left unfinished take the rsync alone"
    after=$(cd "$destination" && find . -type f -printf '%i %p\n' | LC_ALL=C sort)
    diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep '^<' && fail "the rsync pass copied these files again"
    same_tree "$TEST_DIR/reference" "$destination" || fail "the copy differs from rsync -aH"
    pass "the rsync pass moves no data for the files of the chunks"
}

test_lost_connection_resumes_after_the_last_chunk() {
    local destination="$TEST_DIR/dest-drop" status

    : > "$FAKE_SSH_LOG"
    status=$(run_import "$destination" "$TEST_DIR/drop.out" FAKE_SSH_DROP=2)
    [ "$status" -eq 0 ] || fail "a lost connection must be retried, status $status: $(cat "$TEST_DIR/drop.out")"
    grep -q 'The ordered copy lost its connection to the old server; attempt 2 of 9 in 0 s, after the last complete chunk' "$TEST_DIR/drop.out" ||
        fail "the new attempt must be announced: $(cat "$TEST_DIR/drop.out")"
    [ "$(point_of 2)" != start ] && [ "$(point_of 2)" = "$(point_of 3)" ] ||
        fail "the new attempt must start after chunk 1 ($(point_of 2)), not at $(point_of 3)"
    same_tree "$TEST_DIR/reference" "$destination" || fail "the copy after a lost connection differs from rsync -aH"
    pass "a lost connection starts its chunk again, not the copy"
}

test_next_run_resumes_and_applies_deletions() {
    local destination="$TEST_DIR/dest-rerun" status point

    : > "$FAKE_SSH_LOG"
    status=$(run_import "$destination" "$TEST_DIR/rerun1.out" FAKE_SSH_DROP=3 IMPORT_TRANSFER_RETRIES=0)
    [ "$status" -eq 255 ] || fail "a lost connection without attempts left must stop with 255, got $status: $(cat "$TEST_DIR/rerun1.out")"
    grep -q 'the same command resumes it after the last complete chunk' "$TEST_DIR/rerun1.out" || fail "the stop must say how to resume"
    point=$(cat "$IMPORT_MARKER_DIR/dest-rerun.order")
    [ "$point" = "$(point_of 3)" ] || fail "the resume point must be the end of chunk 2"
    # Meanwhile the live site deletes a copied file and one of the cut
    # chunk, adds one before the point and one after it.
    rm -f "$SITE/admin/include/empty.php" "$SITE/contents/videos_screenshots/0/1/180x135/1.jpg"
    printf 'new' > "$SITE/admin/include/new.php"
    printf 'new' > "$SITE/contents/videos_screenshots/0/1/180x135/10.jpg"
    age_tree "$SITE/admin/include" "$SITE/contents/videos_screenshots/0/1/180x135"
    reference
    : > "$FAKE_SSH_LOG"
    status=$(run_import "$destination" "$TEST_DIR/rerun2.out")
    [ "$status" -eq 0 ] || fail "the next run failed with status $status: $(cat "$TEST_DIR/rerun2.out")"
    grep -q '^  Resuming the ordered copy after contents/videos/0/1/1.mp4, where an earlier run stopped' "$TEST_DIR/rerun2.out" ||
        fail "the next run must resume: $(cat "$TEST_DIR/rerun2.out")"
    [ "$(point_of 1)" = "$point" ] || fail "the next run must start at the recorded point $point, not $(point_of 1)"
    same_tree "$TEST_DIR/reference" "$destination" || fail "the resumed copy differs from rsync -aH"
    [ ! -e "$destination/admin/include/empty.php" ] || fail "a file deleted on the old server must go"
    [ -f "$destination/admin/include/new.php" ] || fail "a file added before the point must come with the rsync pass"
    [ ! -e "$IMPORT_MARKER_DIR/dest-rerun.order" ] || fail "a finished copy keeps no resume point"
    pass "the next run resumes after the last chunk, the rsync pass applies changes and deletions"
}

# The exclusions name entries of the site as they are written: a bracket or
# a backslash in one is no wildcard. What a chunk brings in spite of its
# exclusion stays, since rsync never deletes what is excluded.
test_excluded_names_are_literal() {
    local destination="$TEST_DIR/dest-names" site="$TEST_DIR/names" status name

    for name in '.c[1]' '.b\x' '.st*r' '.plain'; do
        mkdir -p "$site/$name/deep"
        printf 'left behind' > "$site/$name/deep/secret.txt"
    done
    mkdir -p "$site/.t[2]"
    printf 'left behind' > "$site/.t[2]/upload.part"
    printf 'site' > "$site/index.php"
    age_tree "$site"
    : > "$FAKE_SSH_LOG"
    EXCLUDES=('/.c[1]' '/.b\x' '/.st*r' '/.plain' '/.t[2]/*')
    status=$(SITE=$site run_import "$destination" "$TEST_DIR/names.out")
    EXCLUDES=('/tmp/*' '/backup')
    [ "$status" -eq 0 ] || fail "the transfer failed with status $status: $(cat "$TEST_DIR/names.out")"
    grep -q 'perl - chunk ' "$FAKE_SSH_LOG" || fail "the ordered copy did not run: $(cat "$TEST_DIR/names.out")"
    [ "$(cd "$destination" && find . -mindepth 1 | LC_ALL=C sort)" = "$(printf '%s\n' './.t[2]' ./index.php)" ] ||
        fail "excluded names must stay behind: $(cd "$destination" && find . -type f)"
    pass "an excluded name with brackets, a backslash or an asterisk stays behind"
}

# rsync keeps what it received of a file whose transfer was cut, and never
# deletes that part itself: the file can be gone from the old server since.
test_partial_files_do_not_outlive_the_mirror() {
    local destination="$TEST_DIR/dest-partial" site="$TEST_DIR/partial" status

    mkdir -p "$site/videos"
    head -c 6000000 /dev/urandom > "$site/videos/gone.mp4"
    printf 'site' > "$site/videos/kept.jpg"
    age_tree "$site"
    : > "$FAKE_SSH_LOG.rsync"
    # The first rsync session counts, the second one copies.
    status=$(SITE=$site run_import "$destination" "$TEST_DIR/partial.out" IMPORT_TRANSFER_ORDER=name IMPORT_TRANSFER_RETRIES=0 FAKE_SSH_DROP_RSYNC=2)
    [ "$status" -ne 0 ] || fail "the cut transfer must fail: $(cat "$TEST_DIR/partial.out")"
    [ -s "$destination/videos/.rsync-partial/gone.mp4" ] || fail "a failed transfer keeps the part it received for the next run: $(find "$destination")"
    rm -f "$site/videos/gone.mp4"
    status=$(SITE=$site run_import "$destination" "$TEST_DIR/partial.out" IMPORT_TRANSFER_ORDER=name)
    [ "$status" -eq 0 ] || fail "the next run failed with status $status: $(cat "$TEST_DIR/partial.out")"
    [ "$(cd "$destination" && find . -mindepth 1 | LC_ALL=C sort)" = "$(printf '%s\n' ./videos ./videos/kept.jpg)" ] ||
        fail "the part of a file deleted on the old server stayed: $(cd "$destination" && find . -type f)"
    pass "the part of a file deleted on the old server goes with the complete mirror"
}

# A bad sector on the old server: tar completes the file with zeros, under
# its real size and time, which the rsync pass takes for a complete copy.
# The preloaded read() fails past the first 20 kB of the *.damaged files,
# after it returned the bytes before the bad sector (tar then says that the
# file shrank) or, for abrupt.damaged, without a short read (a read error).
test_read_errors_are_reported() {
    local destination status site="$TEST_DIR/damaged" name drop

    command -v cc > /dev/null 2>&1 || { echo "SKIP: no C compiler to play a disk with a bad sector"; return 0; }
    cat > "$TEST_DIR/eio.c" <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

ssize_t read(int fd, void *buffer, size_t count) {
    static ssize_t (*real_read)(int, void *, size_t);
    char link[64], path[4096];
    ssize_t length;
    off_t offset;

    if (!real_read) real_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    length = readlink(link, path, sizeof(path) - 1);
    if (length > 8 && memcmp(path + length - 8, ".damaged", 8) == 0) {
        offset = lseek(fd, 0, SEEK_CUR);
        if (offset >= 20500) { errno = EIO; return -1; }
        if (!strstr(path, "abrupt") && offset + (off_t)count > 20500) count = 20500 - offset;
    }
    return real_read(fd, buffer, count);
}

/* A cat that splices falls back to read(). */
ssize_t splice(int in, off64_t *in_offset, int out, off64_t *out_offset, size_t count, unsigned int flags) {
    (void)in; (void)in_offset; (void)out; (void)out_offset; (void)count; (void)flags;
    errno = EINVAL;
    return -1;
}
C
    cc -shared -fPIC -o "$TEST_DIR/eio.so" "$TEST_DIR/eio.c" -ldl || fail "the read() of a bad sector does not build"
    mkdir -p "$site/a: b"
    for name in abrupt plain "$(printf 'c:\\d \303\251\nx')"; do
        head -c 100000 /dev/urandom > "$site/a: b/$name.damaged"
    done
    printf 'whole' > "$site/whole.txt"
    age_tree "$site"
    for drop in 0 1; do
        destination="$TEST_DIR/dest-damaged-$drop"
        : > "$FAKE_SSH_LOG"
        # The second time the connection is lost once the padded files are
        # there, before the chunk ends, and the next run is a plain rsync.
        status=$(SITE=$site run_import "$destination" "$TEST_DIR/damaged.out" FAKE_SSH_PRELOAD="$TEST_DIR/eio.so" \
            FAKE_SSH_DROP="$drop" FAKE_SSH_DROP_BYTES=300000 IMPORT_TRANSFER_RETRIES=0)
        if [ "$drop" = 1 ]; then
            [ "$status" -eq 255 ] || fail "the lost connection must stop the run, status $status"
            status=$(SITE=$site run_import "$destination" "$TEST_DIR/damaged.out" FAKE_SSH_PRELOAD="$TEST_DIR/eio.so" IMPORT_TRANSFER_ORDER=name)
        fi
        [ "$drop" = 1 ] || { grep -q 'abrupt.damaged: Warning: Read error' "$TEST_DIR/damaged.out" && grep -q 'plain.damaged: File shrank' "$TEST_DIR/damaged.out"; } ||
            fail "tar must meet both kinds of read errors: $(cat "$TEST_DIR/damaged.out")"
        [ "$status" -eq 23 ] || fail "files the old server cannot read must fail the transfer with 23, got $status: $(cat "$TEST_DIR/damaged.out")"
        for name in "$site/a: b"/*.damaged; do
            name=${name##*/}
            [ ! -e "$destination/a: b/$name" ] || cmp -s "$site/a: b/$name" "$destination/a: b/$name" ||
                fail "a file completed with zeros was kept: $name"
        done
        [ "$(cat "$destination/whole.txt")" = whole ] || fail "the readable files must come"
    done
    pass "a file the old server cannot read to its end is reported, never kept completed with zeros"
}

# The tar stream of an old server without rsync meets the same disk: a file
# tar says shrank is one the old server cannot read, or one a live site cut.
test_tar_stream_reports_read_errors() {
    local site="$TEST_DIR/damaged" destination="$TEST_DIR/dest-tar" status=0

    [ -f "$TEST_DIR/eio.so" ] || return 0
    rm -f "$site/a: b/abrupt.damaged"
    (export FAKE_SSH_PRELOAD="$TEST_DIR/eio.so"; import_remote_files "$site" "$destination" no) > "$TEST_DIR/tar.out" 2>&1 || status=$?
    grep -q 'plain.damaged: File shrank' "$TEST_DIR/tar.out" || fail "tar must take the bad sector for a file that shrank: $(cat "$TEST_DIR/tar.out")"
    [ "$status" -eq 1 ] || fail "files completed with zeros must fail the tar stream, got $status: $(cat "$TEST_DIR/tar.out")"
    [ "$(grep -c '^cat: .*Input/output error' "$TEST_DIR/tar.out")" -eq 2 ] || fail "both unreadable files must be named: $(cat "$TEST_DIR/tar.out")"
    # The same words of tar for a file that reads well since: a live site.
    status=0
    printf 'tar: ./a\\: b/plain.damaged: File shrank by 10 bytes; padding with zeros\ntar: ./gone: File shrank by 10 bytes; padding with zeros\n' > "$TEST_DIR/shrank"
    import_remote_tar_reread "$TEST_DIR/shrank" "$site" > "$TEST_DIR/tar.out" 2>&1 || status=$?
    [ "$status" -eq 0 ] || fail "a file cut by a live site must not fail the transfer: $(cat "$TEST_DIR/tar.out")"
    pass "a tar stream fails on a file the old server cannot read to its end"
}

test_fallbacks() {
    local status shm

    : > "$FAKE_SSH_LOG"
    status=$(run_import "$TEST_DIR/dest-noperl" "$TEST_DIR/noperl.out" FAKE_SSH_NO_PERL=yes)
    [ "$status" -eq 0 ] || fail "an old server without perl must fall back to rsync, status $status: $(cat "$TEST_DIR/noperl.out")"
    grep -q 'The ordered copy could not run on the old server (status 127' "$TEST_DIR/noperl.out" ||
        fail "the fallback must be said: $(cat "$TEST_DIR/noperl.out")"
    same_tree "$TEST_DIR/reference" "$TEST_DIR/dest-noperl" || fail "the fallback copy differs from rsync -aH"

    : > "$FAKE_SSH_LOG"
    status=$(run_import "$TEST_DIR/dest-name" "$TEST_DIR/name.out" IMPORT_TRANSFER_ORDER=name)
    if [ "$status" -ne 0 ] || grep -q 'perl - chunk' "$FAKE_SSH_LOG"; then
        fail "IMPORT_TRANSFER_ORDER=name must leave the transfer to rsync"
    fi
    same_tree "$TEST_DIR/reference" "$TEST_DIR/dest-name" || fail "the rsync copy differs from rsync -aH"
    status=$(run_import "$TEST_DIR/dest-bad" "$TEST_DIR/bad.out" IMPORT_TRANSFER_ORDER=inode)
    if [ "$status" -ne 1 ] || ! grep -q 'IMPORT_TRANSFER_ORDER must be disk or name' "$TEST_DIR/bad.out"; then
        fail "an unknown order must be refused"
    fi

    # A filesystem without a block map (a tmpfs): rsync copies the site.
    shm=$(mktemp -d /dev/shm/kvs-ordered-copy.XXXXXX 2>/dev/null) || shm=""
    if [ -n "$shm" ] && printf 'probe' > "$shm/probe" && ! perl "$TEST_DIR/check.pl" blocks "$shm/probe" > /dev/null 2>&1; then
        rm -f "$shm/probe"
        cp -a "$SITE/." "$shm/"
        status=$(SITE=$shm run_import "$TEST_DIR/dest-shm" "$TEST_DIR/shm.out")
        rm -rf "$shm"
        [ "$status" -eq 0 ] || fail "a site without a block map must fall back to rsync, status $status: $(cat "$TEST_DIR/shm.out")"
        grep -q 'The old server cannot give the order of its disk (no block map' "$TEST_DIR/shm.out" ||
            fail "the fallback must be said: $(cat "$TEST_DIR/shm.out")"
        same_tree "$TEST_DIR/reference" "$TEST_DIR/dest-shm" || fail "the fallback copy differs from rsync -aH"
        pass "no perl, no block map or IMPORT_TRANSFER_ORDER=name: rsync copies the site"
    else
        [ -z "$shm" ] || rm -rf "$shm"
        pass "no perl or IMPORT_TRANSFER_ORDER=name: rsync copies the site (no filesystem without a block map to try here)"
    fi
}

test_walker_chunks
test_walker_refusals
test_ordered_copy_then_rsync
test_progress_with_a_space_in_the_group
test_rsync_pass_moves_no_data
test_lost_connection_resumes_after_the_last_chunk
test_next_run_resumes_and_applies_deletions
test_excluded_names_are_literal
test_partial_files_do_not_outlive_the_mirror
test_read_errors_are_reported
test_tar_stream_reports_read_errors
test_fallbacks
