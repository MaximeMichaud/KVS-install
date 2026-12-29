#!/usr/bin/perl
# One chunk of the ordered copy of a site, run on the old server by
# docker/lib/import.sh: perl reads this program from its standard input,
# nothing is written on the old server.
#
#   perl - chunk <site dir> <files> <bytes> <start|hex path> [hex pattern...]
#
# The walk goes through the tree in name order, the files of a directory
# before its subdirectories, from the file after <hex path> (the last file
# of the previous chunk). It looks up where each regular file starts on
# the disk (FIEMAP) right after reading its directory, until the chunk
# holds <files> files or <bytes> bytes, then streams the chunk as one tar
# archive on stdout, its files in the order of their first block. On a
# disk where the files of a directory lie apart, that read is a sweep
# instead of a seek for nearly every file, and the metadata the walk read
# is still cached when the data is.
#
# Only regular files with a single name travel this way. Symbolic links,
# hard links, other file types and final directory timestamps are left to the
# rsync pass that follows, which also applies deletions; it finds the
# files of the chunks complete (same size and modification time) and
# moves no data for them. A symbolic link that leaves the site and points
# to a directory is walked into, as rsync's --copy-unsafe-links copies its
# target. The patterns, hexadecimal, are rsync exclusions anchored at the
# site directory; they are matched more widely than rsync does, since a
# file left out here is copied by the rsync pass.
#
# On stderr: "KVS-ORDER chunk <files> <bytes> <hex path of the last file>"
# once the archive of the chunk is written, "KVS-ORDER end" when the walk
# reached the end of the tree, and "KVS-ORDER unsupported <reason>" with
# status 3, before anything is sent, when this server cannot give the
# order (no block map on the filesystem of the first chunk, no GNU tar).
# "KVS-ORDER unread <hex path>" comes as soon as tar fails to read a file it
# already began to its end: the archive holds that file completed with
# zeros, under the size and modification time it had, so the copy must not
# be kept.
use strict;
use warnings;
no warnings 'recursion';
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);

$ENV{LC_ALL} = 'C';
my $FS_IOC_FIEMAP = 0xC020660B;
my $HEX = qr/^(?:[0-9a-f]{2})+$/;

sub usage {
    print STDERR "usage: perl - chunk <site dir> <files> <bytes> <start|hex path> [hex pattern...]\n";
    exit 2;
}

sub unsupported {
    print STDERR "KVS-ORDER unsupported $_[0]\n";
    exit 3;
}

my ($mode, $root, $max_files, $max_bytes, $after, @hex_patterns) = @ARGV;
usage() unless defined $after && $mode eq 'chunk' && $root =~ m{^/}
    && $max_files =~ /^[1-9][0-9]{0,8}$/ && $max_bytes =~ /^[1-9][0-9]{0,15}$/
    && ($after eq 'start' || $after =~ $HEX);
my @after = $after eq 'start' ? () : split m{/}, pack('H*', $after), -1;
for my $part (@after) {
    usage() if $part eq '' || $part eq '.' || $part eq '..';
}

# rsync wildcards, widened: * and ? also cross a slash, a class or an
# escaped character matches any one character, a trailing slash (a
# directory only) any entry.
sub pattern_regex {
    my ($pattern) = @_;
    my ($regex, $tail) = ('', '');

    $pattern =~ s{/+$}{};
    $tail = '(?:/.*)?' if $pattern =~ s{/\*\*\*$}{};
    while (length $pattern) {
        if ($pattern =~ s/^\*+//) {
            $regex .= '.*';
        } elsif ($pattern =~ s/^\?//) {
            $regex .= '.';
        } elsif ($pattern =~ s/^\[[!^]?\]?[^\]]*\]//) {
            $regex .= '.';
        } elsif ($pattern =~ s/^\\.//s) {
            $regex .= '.';
        } else {
            $pattern =~ s/^(.)//s;
            $regex .= quotemeta $1;
        }
    }
    return qr/^$regex$tail$/s;
}

my @excludes;
for my $hex (@hex_patterns) {
    usage() unless $hex =~ $HEX;
    my $pattern = pack 'H*', $hex;
    usage() unless $pattern =~ s{^/+}{} && length $pattern;
    push @excludes, pattern_regex($pattern);
}

sub excluded {
    my ($path) = @_;
    for my $regex (@excludes) {
        return 1 if $path =~ $regex;
    }
    return 0;
}

# rsync's unsafe_symlink(): an empty or absolute target, or one whose ..
# components climb above the site directory from where the link is.
sub unsafe_link {
    my ($target, $path) = @_;
    my $depth = 0;

    return 1 if $target eq '' || $target =~ m{^/};
    my @dirs = split m{/+}, $path;
    pop @dirs;
    for my $part (@dirs) {
        if ($part eq '..') {
            $depth = 0;
        } elsif ($part ne '.') {
            $depth++;
        }
    }
    my @parts = split m{/+}, $target, -1;
    my $last = pop @parts;
    for my $part (@parts) {
        if ($part eq '..') {
            return 1 if --$depth < 0;
        } elsif ($part ne '.' && $part ne '') {
            $depth++;
        }
    }
    $depth-- if defined $last && $last eq '..';
    return $depth < 0;
}

unsupported('perl without 64-bit integers') unless eval { my $quad = pack 'Q', $max_bytes; 1 };
my $version = '';
if (open my $tar_version, '-|', 'tar', '--version') {
    local $/;
    $version = <$tar_version> // '';
    close $tar_version;
}
unsupported('tar is not GNU tar') unless $version =~ /GNU tar/;

# The first physical byte of a file and whether it could be opened; the
# byte is undefined when the filesystem has no block map.
sub first_block {
    my ($file) = @_;

    sysopen my $fh, $file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK or return (undef, 0);
    my $map = pack('QQLLLL', 0, ~0, 0, 0, 1, 0) . ("\0" x 56);
    my $ok = ioctl $fh, $FS_IOC_FIEMAP, $map;
    close $fh;
    return (undef, 1) unless $ok;
    return (0, 1) unless unpack 'L', substr($map, 20, 4);
    return (unpack('Q', substr($map, 40, 8)), 1);
}

my (@chunk, %walking);
my ($chunk_bytes, $mapped, $full, $last) = (0, 0, 0, undef);

# walk <directory> <path in the site> <depth> <on the way to the resume point>
sub walk {
    my ($dir, $rel, $depth, $resume) = @_;
    my ($child, $skip_to, @subdirs);

    opendir my $dh, $dir or return;
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh;
    if ($resume) {
        if ($depth < $#after) {
            $child = $after[$depth];
        } else {
            $skip_to = $after[$depth];
        }
    }
    for my $name (@names) {
        # Before the resume point everything was sent, and so were the
        # files of a directory the walk returns to: they come before its
        # subdirectories.
        next if defined $child && $name lt $child;
        my $path = $rel eq '' ? $name : "$rel/$name";
        next if excluded($path);
        my @st = lstat "$dir/$name" or next;
        if (-d _) {
            push @subdirs, [$name, "$st[0]:$st[1]"];
            next;
        }
        if (-l _) {
            my $target = readlink "$dir/$name";
            next unless defined $target && unsafe_link($target, $path);
            my @to = stat "$dir/$name" or next;
            push @subdirs, [$name, "$to[0]:$to[1]"] if -d _;
            next;
        }
        next if defined $child;
        next if defined $skip_to && $name le $skip_to;
        next unless -f _ && $st[3] == 1;
        if (@chunk && (@chunk >= $max_files || $chunk_bytes + $st[7] > $max_bytes)) {
            $full = 1;
            return;
        }
        my ($block, $opened) = first_block("$dir/$name");
        next unless $opened;
        $mapped++ if defined $block;
        push @chunk, [$block // 0, scalar @chunk, $path];
        $chunk_bytes += $st[7];
        $last = $path;
    }
    for my $subdir (@subdirs) {
        my ($name, $id) = @$subdir;
        # A link back to a directory being walked would never end.
        next if $walking{$id};
        $walking{$id} = 1;
        walk("$dir/$name", $rel eq '' ? $name : "$rel/$name", $depth + 1, defined $child && $name eq $child);
        delete $walking{$id};
        return if $full;
    }
}

my @root = stat $root or die "cannot read $root: $!\n";
-d _ or die "$root is not a directory\n";
$walking{"$root[0]:$root[1]"} = 1;
walk($root, '', 0, scalar @after);

if (!@chunk) {
    print STDERR "KVS-ORDER end\n";
    exit 0;
}
unsupported('no block map (FIEMAP) on the filesystem of the site') if $after eq 'start' && !$mapped;
my @order = sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @chunk;
# Files that vanish or turn unreadable on the live site are left to the
# rsync pass: --ignore-failed-read keeps the archive going. The posix
# format keeps the modification times to the nanosecond, as rsync does.
# The messages of tar go through a child that reports, as they come, the
# files tar completed with zeros. After a bad sector, tar says that the
# file shrank when the read that met it returned the bytes before it.
my $messages;
my $relay = open $messages, '|-';
defined $relay or die "cannot relay the messages of tar: $!\n";
if (!$relay) {
    my %escapes = (n => "\n", t => "\t", a => "\a", b => "\b", f => "\f", r => "\r", v => "\x0b");
    close STDOUT;
    while (my $message = <STDIN>) {
        print STDERR $message;
        next unless $message =~ m{^[^:]*: \./(.+?): (?:(?:Warning: )?Read error at byte |File shrank by )};
        my $name = $1;
        $name =~ s{\\(?:([0-7]{3})|(.))}{defined $1 ? chr(oct $1) : ($escapes{$2} // $2)}ge;
        print STDERR 'KVS-ORDER unread ' . unpack('H*', $name) . "\n";
    }
    exit 0;
}
open my $stderr, '>&', \*STDERR or die "cannot keep the standard error: $!\n";
open STDERR, '>&', $messages or die "cannot relay the messages of tar: $!\n";
my $started = open my $tar, '|-', 'tar', '-C', $root, '--no-recursion', '--dereference', '--null', '--no-unquote',
    '--quoting-style=escape', '--ignore-failed-read', '--format=posix', '-T', '-', '-cf', '-';
my $tar_error = $!;
open STDERR, '>&', $stderr;
die "cannot start tar: $tar_error\n" unless $started;
# The final rsync preserves modes already set at the destination. Include
# the parent directory entries so tar does not invent their permissions.
# Never include the site root, which stays private until initialization.
my %sent;
for my $entry (@order) {
    my @parts = split m{/}, $entry->[2];
    pop @parts;
    my $parent = '.';
    for my $part (@parts) {
        $parent .= "/$part";
        print {$tar} "$parent\0" unless $sent{$parent}++;
    }
    print {$tar} "./$entry->[2]\0";
}
close $tar;
my $status = $?;
close $messages;
if ($status & 127) {
    print STDERR 'tar stopped by signal ' . ($status & 127) . "\n";
    exit 1;
}
if (($status >> 8) > 1) {
    print STDERR 'tar failed with status ' . ($status >> 8) . "\n";
    exit 1;
}
printf STDERR "KVS-ORDER chunk %d %.0f %s\n", scalar @chunk, $chunk_bytes, unpack('H*', $last);
print STDERR "KVS-ORDER end\n" unless $full;
exit 0;
