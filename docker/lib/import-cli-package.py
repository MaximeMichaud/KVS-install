#!/usr/bin/env python3
"""Validate/materialize legacy CLI packages; never execute archive PHP or SQL."""

import argparse
import contextlib
import ctypes
from decimal import Decimal, InvalidOperation
import io
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys
import tarfile
import tempfile
import unicodedata
import zipfile

CHUNK = 256 * 1024
TEXT_LIMIT = 2 * 1024 * 1024
APPLICATION_TEXTS = ('admin/include/setup.php', 'admin/include/setup_db.php', 'admin/include/version.php')
APPLICATION_SIGNATURE = 'admin/include/functions_base.php'


class InvalidPackage(ValueError):
    """An input cannot be adopted without guessing or unsafe extraction."""


class ZstdBuffer(ctypes.Structure):
    """The layout shared by ZSTD_inBuffer and ZSTD_outBuffer."""

    _fields_ = [('data', ctypes.POINTER(ctypes.c_char)), ('size', ctypes.c_size_t), ('position', ctypes.c_size_t)]


def load_zstd():
    """Declare the streaming decoder of the installed libzstd, part of its stable API."""
    library = ctypes.CDLL('libzstd.so.1')
    library.ZSTD_createDStream.argtypes = []
    library.ZSTD_createDStream.restype = ctypes.c_void_p
    library.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
    library.ZSTD_initDStream.restype = ctypes.c_size_t
    library.ZSTD_decompressStream.argtypes = [ctypes.c_void_p, ctypes.POINTER(ZstdBuffer), ctypes.POINTER(ZstdBuffer)]
    library.ZSTD_decompressStream.restype = ctypes.c_size_t
    library.ZSTD_isError.argtypes = [ctypes.c_size_t]
    library.ZSTD_isError.restype = ctypes.c_uint
    library.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]
    library.ZSTD_freeDStream.restype = ctypes.c_size_t
    return library


class ZstdReader(io.RawIOBase):
    """Decode every Zstandard frame of a binary stream, one bounded chunk at a time."""

    # A frame that is invalid, or still open when the source ends, raises
    # InvalidPackage(failure). The library keeps its default 128 MiB window
    # limit, the one of the zstd command.
    def __init__(self, source, failure, copy=None):
        """Read compressed bytes and optionally copy them unchanged."""
        super().__init__()
        self.decoder = None  # close() also runs when the library cannot be loaded.
        self.source, self.failure, self.copy = source, failure, copy
        self.compressed = ctypes.create_string_buffer(CHUNK)
        self.input = ZstdBuffer(self.compressed, 0, 0)
        self.library = load_zstd()
        self.decoder = self.library.ZSTD_createDStream()
        if not self.decoder:
            raise RuntimeError('no memory for a Zstandard decoder')
        # Zero only once a frame is complete, so an empty source is truncated too.
        self.pending = self.library.ZSTD_initDStream(self.decoder)
        if self.library.ZSTD_isError(self.pending):
            self.close()
            raise InvalidPackage(self.failure)

    def readable(self):
        """Tell io.RawIOBase that this stream supports reading."""
        return True

    def close(self):
        """Release the decoder without closing the source or its copy."""
        if self.decoder:
            self.library.ZSTD_freeDStream(self.decoder)
            self.decoder = None
        super().close()

    def refill(self):
        """Make input available and return False at the end of the stream."""
        if self.input.position < self.input.size:
            return True
        size = self.source.readinto(self.compressed)
        if self.copy is not None:
            self.copy.write(memoryview(self.compressed)[:size])
        self.input.size, self.input.position = size, 0
        return size > 0

    def readinto(self, buffer):
        """Decode into the supplied buffer and return the number of bytes written."""
        if self.decoder is None:
            raise ValueError('read from a closed Zstandard stream')
        if not buffer:
            return 0
        target = (ctypes.c_char * len(buffer)).from_buffer(buffer)
        output = ZstdBuffer(target, len(buffer), 0)
        while output.position == 0:
            more = self.refill()
            if not more and self.pending == 0:
                break
            # Without more input, this call can still flush decoded bytes.
            self.pending = self.library.ZSTD_decompressStream(self.decoder, output, self.input)
            stalled = not more and self.pending != 0 and output.position == 0
            if stalled or self.library.ZSTD_isError(self.pending):
                raise InvalidPackage(self.failure)
        return output.position


class Members:
    def __init__(self):
        """Start without any known member."""
        self.names = {}
        self.parents = set()

    def add(self, raw, directory):
        if not isinstance(raw, str) or '\0' in raw or '\\' in raw:
            raise InvalidPackage('an archive member has an unsupported path')
        path = PurePosixPath(raw)
        if path.is_absolute() or re.match(r'^[A-Za-z]:', raw) or '..' in path.parts:
            raise InvalidPackage('an archive member escapes its root')
        name = str(path)
        if name == '.':
            if not directory:
                raise InvalidPackage('the archive root must be a directory')
            if name in self.names:
                raise InvalidPackage('duplicate archive root directory')
            self.names[name] = 'directory'
            return None
        if name in self.names:
            raise InvalidPackage('duplicate archive member: ' + repr(name))
        if not directory and name in self.parents:
            raise InvalidPackage('an archive file replaces a parent directory')
        for parent in path.parents:
            parent = str(parent)
            if parent == '.':
                continue
            if self.names.get(parent) == 'file':
                raise InvalidPackage('an archive member has a file as its parent')
            self.parents.add(parent)
        self.names[name] = 'directory' if directory else 'file'
        return name


def php_tokens(text):
    """Tokenize literals/comments sufficiently to reject ambiguous assignments."""
    result, i = [], 0
    while i < len(text):
        start, char = i, text[i]
        if char.isspace():
            i += 1
        elif text.startswith(('//', '/*'), i) or char == '#':
            if text.startswith('/*', i):
                end = text.find('*/', i + 2)
                if end < 0:
                    raise InvalidPackage('unterminated PHP comment')
                i = end + 2
            else:
                end = text.find('\n', i)
                i = len(text) if end < 0 else end + 1
        elif char in "'\"`":
            quote, value, dynamic = char, [], char == '`'
            i += 1
            while i < len(text) and text[i] != quote:
                if text[i] == '\\':
                    if i + 1 >= len(text):
                        raise InvalidPackage('unterminated PHP literal')
                    escaped = text[i + 1]
                    if quote == "'":
                        value.append(escaped if escaped in "'\\" else '\\' + escaped)
                    else:
                        escapes = {'n': '\n', 'r': '\r', 't': '\t', '\\': '\\', '"': '"', '$': '$'}
                        if escaped not in escapes:
                            raise InvalidPackage('unsupported escape in PHP configuration literal')
                        value.append(escapes[escaped])
                    i += 2
                else:
                    dynamic = dynamic or (quote == '"' and text[i] == '$')
                    value.append(text[i])
                    i += 1
            if i == len(text):
                raise InvalidPackage('unterminated PHP literal')
            i += 1
            result.append(('dynamic' if dynamic else 'string', ''.join(value), start, i))
        elif text.startswith('<<<', i):
            raise InvalidPackage('heredoc configuration is not a simple PHP literal')
        else:
            match = re.match(r'[A-Za-z_][A-Za-z0-9_]*|===|!==|==|!=|=>|\.=|\+=|-=|<=|>=|.', text[i:])
            token = match.group()
            i += len(token)
            result.append(('code', token, start, i))
    return result


def assignments(text, keys):
    tokens, found = php_tokens(text), {key: [] for key in keys}
    for i in range(len(tokens) - 5):
        values = [token[1] for token in tokens[i:i + 6]]
        if values[:3] != ['$', 'config', '['] or values[4] != ']':
            continue
        key = values[3]
        if key not in found:
            continue
        if values[5] in ['.=', '+=', '-=']:
            raise InvalidPackage('ambiguous PHP configuration assignment: ' + key)
        if values[5] != '=':
            continue
        if i + 7 >= len(tokens) or tokens[i + 6][0] != 'string' or tokens[i + 7][1] != ';':
            raise InvalidPackage('a simple literal PHP assignment is required for ' + key)
        found[key].append((tokens[i + 6][1], tokens[i][2], tokens[i + 7][3]))
    for key, values in found.items():
        if len(values) > 1:
            raise InvalidPackage('ambiguous repeated PHP assignment: ' + key)
    return found


def read_text(data, label):
    if len(data) > TEXT_LIMIT:
        raise InvalidPackage(label + ' exceeds the configuration size limit')
    return data.decode('utf-8')


def safe_mode(mode, default):
    if mode & 0o6000:
        raise InvalidPackage('setuid/setgid archive members are unsupported')
    return mode & 0o777 if mode else default


def content_mtime_ns(member):
    try:
        timestamp = Decimal(member.pax_headers.get('mtime', str(member.mtime)))
    except (InvalidOperation, TypeError) as error:
        raise InvalidPackage('invalid content modification time') from error
    if not timestamp.is_finite() or not -(1 << 63) <= timestamp < (1 << 63):
        raise InvalidPackage('invalid content modification time')
    return int(timestamp * 1000000000)


def copy_bytes(source, destination=None):
    count = 0
    while True:
        chunk = source.read(CHUNK)
        if not chunk:
            return count
        count += len(chunk)
        if destination is not None:
            destination.write(chunk)


def open_output(target):
    """Open an output file, or stand in for it when nothing is written."""
    if target is None:
        return contextlib.nullcontext()
    target.parent.mkdir(parents=True, exist_ok=True)
    return target.open('wb')


def add_directory(target, mode, modes):
    """Create a directory and defer its permissions until its children exist."""
    if target is not None:
        target.mkdir(parents=True, exist_ok=True)
        modes[target] = safe_mode(mode, 0o755)


def application_member(members, member):
    """Return the validated name of a ZIP member and whether it is a directory."""
    kind = stat.S_IFMT(member.external_attr >> 16)
    directory = member.is_dir() or kind == stat.S_IFDIR
    if kind not in [0, stat.S_IFREG, stat.S_IFDIR] or member.flag_bits & 1:
        raise InvalidPackage('application ZIP contains a link, special or encrypted member')
    name = members.add(member.orig_filename, directory)
    if name in ['metadata.json', 'database.sql.zst']:
        raise InvalidPackage('application ZIP contains reserved package metadata/SQL')
    return name, directory


def read_application_file(archive, member, name, target):
    """Read one whole ZIP member and return the leading bytes worth inspecting."""
    limit = 0
    if name in APPLICATION_TEXTS:
        limit = TEXT_LIMIT
        # zipfile never returns more than the declared size.
        if member.file_size > limit:
            raise InvalidPackage('application configuration is too large')
    elif name == APPLICATION_SIGNATURE:
        limit = 4096
    with archive.open(member) as stream, open_output(target) as output:
        head = stream.read(limit)
        if output is not None:
            output.write(head)
        size = len(head) + copy_bytes(stream, output)
    if size != member.file_size:
        raise InvalidPackage('truncated application ZIP member')
    return head


def ioncube_state(signature):
    """Tell from the leading bytes of a stock file whether the code is encoded."""
    if signature is None:
        return 'unknown'
    if (re.match(rb'\s*<\?php\s+//[0-9a-f]{5,6}', signature)
            or b"extension_loaded('ionCube Loader')" in signature or b'_il_exec' in signature):
        return 'yes'
    return 'no'


def read_application(source, www, modes):
    members, heads, total = Members(), {}, 0
    with zipfile.ZipFile(source) as archive:
        for member in archive.infolist():
            name, directory = application_member(members, member)
            if name is None:
                continue
            target = www / name if www is not None else None
            mode = member.external_attr >> 16
            if directory:
                if member.file_size != 0:
                    raise InvalidPackage('an application directory contains file data')
                add_directory(target, mode, modes)
                continue
            head = read_application_file(archive, member, name, target)
            total += member.file_size
            if name in APPLICATION_TEXTS or name == APPLICATION_SIGNATURE:
                heads[name] = head
            if target is not None:
                modes[target] = safe_mode(mode, 0o644)
    if set(APPLICATION_TEXTS) - set(heads):
        raise InvalidPackage('application ZIP is missing setup.php, setup_db.php or version.php')
    texts = {name: read_text(heads[name], name) for name in APPLICATION_TEXTS}
    version = assignments(texts['admin/include/version.php'], ['project_version'])['project_version']
    if not version:
        raise InvalidPackage('application version.php has no literal project_version')
    return texts['admin/include/setup.php'], version[0][0], ioncube_state(heads.get(APPLICATION_SIGNATURE)), total


def count_database(source, destination):
    """Validate the entire dump while preserving the original compressed bytes."""
    failure = 'database.sql.zst is empty, invalid or truncated'
    with open_output(destination) as output, ZstdReader(source, failure, output) as stream:
        total = copy_bytes(stream)
    if total == 0:
        raise InvalidPackage(failure)
    return total


def json_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise InvalidPackage('duplicate JSON metadata key')
        result[key] = value
    return result


def package_member(members, member):
    """Return the validated name of a package member, None for the archive root."""
    if member.type not in [tarfile.REGTYPE, tarfile.AREGTYPE, tarfile.DIRTYPE] or member.sparse is not None or member.size < 0:
        raise InvalidPackage('package contains a link, sparse or special member')
    name = members.add(member.name, member.isdir())
    if name not in [None, 'metadata.json', 'database.sql.zst', 'content'] and not name.startswith('content/'):
        raise InvalidPackage('unexpected member outside metadata, database and content')
    return name


def read_content(archive, member, target, modes):
    """Read one content member to its end and return its actual size."""
    if member.isdir():
        if member.size != 0:
            raise InvalidPackage('a package directory contains file data')
        add_directory(target, member.mode, modes)
        return 0
    with archive.extractfile(member) as stream, open_output(target) as output:
        actual = copy_bytes(stream, output)
    if actual != member.size:
        raise InvalidPackage('truncated content member')
    if target is not None:
        modes[target] = safe_mode(member.mode, 0o644)
    return actual


def read_metadata(archive, member):
    """Parse the package metadata without accepting duplicate keys or constants."""
    if member.size > TEXT_LIMIT:
        raise InvalidPackage('package metadata is too large')
    with archive.extractfile(member) as stream:
        raw = stream.read(TEXT_LIMIT + 1)
    if len(raw) != member.size:
        raise InvalidPackage('truncated package metadata')
    return json.loads(read_text(raw, 'metadata'), object_pairs_hook=json_object,
                      parse_constant=lambda value: (_ for _ in ()).throw(InvalidPackage('invalid JSON constant')))


def read_tar_end(archive):
    """Require both end records, then read the outer stream to its real end."""
    # tarfile accepts missing end records; CLI packages must contain both.
    if archive.fileobj.tell() != archive.offset + 512 or archive.fileobj.read(512) != b'\0' * 512:
        raise InvalidPackage('truncated tar end records')
    trailer_bytes = 0
    while True:
        chunk = archive.fileobj.read(CHUNK)
        if not chunk:
            return
        trailer_bytes += len(chunk)
        if chunk.strip(b'\0') or trailer_bytes > 1024 * 1024:
            raise InvalidPackage('unexpected data after the tar end records')


def read_package(source, www, database, modes, mtimes):
    members, metadata, sql_bytes, content_bytes, included = Members(), None, 0, 0, False
    with ZstdReader(source, 'invalid or truncated outer Zstandard package') as stream, \
            tarfile.open(fileobj=stream, mode='r|') as archive:
        for member in archive:
            name = package_member(members, member)
            if name is None:
                continue
            if name not in ['metadata.json', 'database.sql.zst']:
                included = True
                timestamp = content_mtime_ns(member)
                target = www / 'contents' / name[len('content/'):] if www is not None else None
                if target is not None:
                    mtimes[target] = timestamp
                if name == 'content' and not member.isdir():
                    raise InvalidPackage('content must be a directory')
                content_bytes += read_content(archive, member, target, modes)
            elif member.isdir():
                raise InvalidPackage('metadata and database must be regular files')
            elif name == 'metadata.json':
                metadata = read_metadata(archive, member)
            else:
                with archive.extractfile(member) as payload:
                    sql_bytes = count_database(payload, database)
        read_tar_end(archive)
    return metadata, sql_bytes, content_bytes, included


def validate_metadata(metadata, version, included, sql_bytes):
    if not isinstance(metadata, dict) or metadata.get('version') != '1.0':
        raise InvalidPackage('only metadata version 1.0 is supported')
    if metadata.get('kvs_version') != version or not isinstance(version, str) or not version:
        raise InvalidPackage('metadata KVS version does not match application version.php')
    prefix, source = metadata.get('table_prefix'), metadata.get('source_path')
    if not isinstance(prefix, str) or not re.fullmatch(r'[A-Za-z0-9_]{1,32}', prefix):
        raise InvalidPackage('metadata table_prefix must contain 1 to 32 identifier characters')
    if not isinstance(source, str) or not source.startswith('/') or source == '/':
        raise InvalidPackage('metadata source_path must be an absolute, non-root path')
    if any(unicodedata.category(char) == 'Cc' for char in source + version) or any(char in source for char in "'\"\\"):
        raise InvalidPackage('source_path quotes, backslashes and controls cannot be represented by the shared PHP reader')
    if '..' in PurePosixPath(source).parts:
        raise InvalidPackage('metadata source_path contains parent traversal')
    source.encode('utf-8')
    database, content = metadata.get('database'), metadata.get('content')
    if not isinstance(database, dict) or database.get('file') != 'database.sql.zst' or not sql_bytes:
        raise InvalidPackage('metadata must name the existing database.sql.zst payload exactly')
    if not isinstance(content, dict) or not isinstance(content.get('included'), bool) or content['included'] != included:
        raise InvalidPackage('content.included does not match the actual content members')
    return source, prefix


def adapt_setup(setup, source, prefix):
    fields = assignments(setup, ['project_path', 'tables_prefix', 'tables_prefix_multi'])
    if not fields['project_path'] or not fields['tables_prefix']:
        raise InvalidPackage('setup.php needs literal project_path and tables_prefix assignments')
    changes = []
    for key, value in [('project_path', source), ('tables_prefix', prefix), ('tables_prefix_multi', prefix)]:
        replacement = "\n$config['" + key + "']='" + value + "';\n"
        if fields[key]:
            _, start, end = fields[key][0]
            changes.append((start, end, replacement))
        else:
            _, _, end = fields['tables_prefix'][0]
            changes.append((end, end, replacement))
    for start, end, replacement in sorted(changes, reverse=True):
        setup = setup[:start] + replacement + setup[end:]
    return setup


def file_identity(stream):
    entry = os.fstat(stream.fileno())
    return entry.st_dev, entry.st_ino, entry.st_size, entry.st_mtime_ns, entry.st_ctime_ns


def remove_owned_tree(path):
    """Copied directory modes must not prevent removal of our own stage."""
    if path.is_symlink() or not path.is_dir():
        path.unlink()
        return
    path.chmod(0o700)
    with os.scandir(path) as entries:
        for entry in entries:
            remove_owned_tree(Path(entry.path))
    path.rmdir()


def create_private_directory(stage):
    """Return the checked stage and our own working directory inside it."""
    absolute = Path(os.path.abspath(stage))
    if absolute != absolute.resolve(strict=True) or not absolute.is_dir():
        raise InvalidPackage('stage must be an existing directory without symbolic links')
    entry = absolute.stat()
    if entry.st_uid != os.geteuid() or entry.st_mode & 0o022 or any(absolute.iterdir()):
        raise InvalidPackage('stage must be empty and privately writable by its owner')
    return absolute, Path(tempfile.mkdtemp(prefix='.cli-package-', dir=absolute))


def restore_attributes(modes, mtimes):
    """Restore times, then modes, from the deepest path up to the root."""
    # Restore times after child writes, while every parent is still accessible.
    for path, timestamp in sorted(mtimes.items(), key=lambda item: len(item[0].parts), reverse=True):
        try:
            os.utime(path, ns=(path.lstat().st_atime_ns, timestamp), follow_symlinks=False)
        except OverflowError as error:
            raise InvalidPackage('content modification time is unsupported by the destination') from error
        if path.lstat().st_mtime_ns != timestamp:
            raise InvalidPackage('content modification time is unsupported by the destination')
    for path, mode in sorted(modes.items(), key=lambda item: len(item[0].parts), reverse=True):
        os.chmod(path, mode)


def publish(private, stage, published):
    """Move both outputs into the stage, recording each identity before its move."""
    if {path.name for path in stage.iterdir()} != {private.name}:
        raise InvalidPackage('stage changed during preparation; refusing publication')
    for name in ['www', 'database.sql.zst']:
        origin, destination = private / name, stage / name
        identity = origin.lstat()
        published[destination] = identity.st_dev, identity.st_ino
        if os.path.lexists(destination):
            raise InvalidPackage('stage publication target already exists')
        os.rename(origin, destination)
    remove_owned_tree(private)


def discard_outputs(private, published):
    """Remove only what this run created and return the errors met."""
    errors = []
    for path, identity in published.items():
        try:
            if os.path.lexists(path):
                current = path.lstat()
                if (current.st_dev, current.st_ino) != identity:
                    raise InvalidPackage('output ownership changed: ' + str(path))
                remove_owned_tree(path)
        except (OSError, InvalidPackage) as error:
            errors.append(str(error))
    if private is not None and os.path.lexists(private):
        try:
            remove_owned_tree(private)
        except OSError as error:
            errors.append(str(error))
    return errors


def materialize(package, application, stage):
    private, www, database, published, modes, mtimes = None, None, None, {}, {}, {}
    if stage is not None:
        stage, private = create_private_directory(stage)
    try:
        if private is not None:
            www, database = private / 'www', private / 'database.sql.zst'
            www.mkdir()
        with open(package, 'rb') as package_file, open(application, 'rb') as application_file:
            original = file_identity(package_file), file_identity(application_file)
            setup, version, ioncube, app_bytes = read_application(application_file, www, modes)
            metadata, sql_bytes, content_bytes, included = read_package(package_file, www, database, modes, mtimes)
            source, prefix = validate_metadata(metadata, version, included, sql_bytes)
            adapted = adapt_setup(setup, source, prefix)
            if original != (file_identity(package_file), file_identity(application_file)):
                raise InvalidPackage('an input archive changed while it was being read')
            if private is not None:
                (www / 'admin/include/setup.php').write_text(adapted, encoding='utf-8')
                os.chmod(database, 0o600)
                restore_attributes(modes, mtimes)
                publish(private, stage, published)
        return [version, source, prefix, 'yes' if included else 'no',
                str(max(1, math.ceil((app_bytes + sql_bytes + content_bytes) / 1048576))), ioncube]
    except BaseException as error:
        cleanup_errors = discard_outputs(private, published)
        if cleanup_errors:
            raise InvalidPackage('preparation failed; cleanup failed and manual cleanup is required: '
                                 + '; '.join(cleanup_errors)) from error
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['inspect', 'prepare'])
    parser.add_argument('package')
    parser.add_argument('application')
    parser.add_argument('stage', nargs='?')
    arguments = parser.parse_args()
    if (arguments.action == 'prepare') != (arguments.stage is not None):
        raise InvalidPackage('prepare requires an empty stage; inspect takes no stage')
    result = materialize(arguments.package, arguments.application, arguments.stage)
    if arguments.action == 'inspect':
        print('\t'.join(result))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, EOFError, tarfile.TarError, zipfile.BadZipFile, RuntimeError) as error:
        print('ERROR: ' + str(error), file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        print('ERROR: package preparation interrupted.', file=sys.stderr)
        sys.exit(130)
