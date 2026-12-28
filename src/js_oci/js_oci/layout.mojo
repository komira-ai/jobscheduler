# =============================================================================
# layout.mojo: an OCI image-layout directory (`oci-layout`, `index.json`,
# `blobs/sha256/<hex>`) as a `BundleSource`: the second place an artifact can
# be read from, for a host with no registry and for tests.
#
# The port of crates/js-oci/src/layout.rs. The directory is data that was
# written by someone else, so it is read like a hostile one. What is refused
# here and not by a registry:
#   - a symlink anywhere below the root on the way to a file this client reads
#     (so `blobs/sha256` pointing elsewhere, or a blob that is a link to a file
#     outside the layout, cannot make it read what the layout does not hold).
#     The walk is made of `openat` calls from a descriptor of the root, each
#     component opened with `O_NOFOLLOW` (and `O_DIRECTORY` for directories),
#     so it holds against a writer that swaps a directory for a link while the
#     layout is read. The root itself may be reached through a link;
#   - a file that is not a regular file where a blob, `index.json` or
#     `oci-layout` belongs (a FIFO or device is opened non-blocking and refused
#     after `fstat`, so it cannot hold a read open). A hard link to a regular
#     file is accepted: what a blob holds is checked by its length and digest;
#   - an `oci-layout` that does not say version `1.0.0`;
#   - a blob that is absent;
#   - a manifest that `index.json` does not list.
# `index.json` is read up to the kind's manifest limit, `oci-layout` up to
# 4 KiB. What a registry also refuses is refused by the same code: the
# manifest's digest, the kind's types and limits, and each blob's length and
# digest while it is read.
#
# komira's `libc` has `openat`, `fstatat` and `fstat`; its read of a
# descriptor is `supervisor.proc_ffi.proc_read`. No call is declared here.
# =============================================================================

from std.ffi import ErrNo

from json import JsonValue, parse_json_bytes
from libc.at_calls import OpenFlags, at_cwd, fstatat, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from libc.sys_error import Errno, SysError
from supervisor.proc_ffi import proc_read

from .digest import Digest
from .error import LayoutFault, OciError, layout_error, too_large_error
from .manifest import Descriptor, Kind, Manifest, parse_manifest
from .source import BlobSink, BundleSource, Receiving
from .text import escape, shown

comptime _VERSION: String = "1.0.0"
comptime _MARKER_LIMIT: UInt64 = 4096
comptime _CHUNK: Int = 64 << 10


def _os_words(code: Int32) -> String:
    """The words Rust prints for an OS error: the system's text, then `(os error N)`."""
    return String(ErrNo(Int(code))) + " (os error " + String(Int(code)) + ")"


def _unreadable(path: String, code: Int32, errno: Errno) -> OciError:
    """The fault of a path that could not be opened or read: a link when the
    system says it is too deep a chain of them (`ELOOP`), unreadable otherwise."""
    if errno == Errno.ELOOP:
        return _symlink(path)
    var e = layout_error(
        LayoutFault.UNREADABLE, path, path + " cannot be read: " + _os_words(code)
    )
    e.not_found = errno == Errno.ENOENT
    return e^


def _symlink(path: String) -> OciError:
    return layout_error(
        LayoutFault.SYMLINK, path, path + " is a symlink, and a layout is read without following one"
    )


def _not_regular(path: String) -> OciError:
    return layout_error(
        LayoutFault.NOT_REGULAR, path, path + " is not the kind of file a layout holds there"
    )


def _malformed(file: String, why: String) -> OciError:
    var reason = why.copy()
    if reason.startswith("JsonError: "):
        var _cut = String(reason[byte=11 : reason.byte_length()])
        reason = _cut^
    return layout_error(
        LayoutFault.MALFORMED, file, file + " is not what a layout holds: " + escape(reason)
    )


def _open_root(root: String) raises OciError -> OwnedFd:
    try:
        return openat(at_cwd(), root, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    except e:
        raise _unreadable(".", e.code, e.errno)


def _open_directory(here: OwnedFd, name: String, below: String) raises OciError -> OwnedFd:
    """The directory `name` of `here`, opened without following a link; what a
    refusal says is a link or a wrong kind of file is told apart by asking
    what `name` is."""
    try:
        return openat(here.raw(), name, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW)
    except e:
        if e.errno == Errno.ELOOP or e.errno == Errno.ENOTDIR:
            var is_link = False
            try:
                var seen = fstatat(here.raw(), name)
                if seen:
                    is_link = seen.value().kind == FileKind.SYMLINK
            except:
                pass
            if is_link:
                raise _symlink(below)
            raise _not_regular(below)
        raise _unreadable(below, e.code, e.errno)


def _open_plain(here: OwnedFd, name: String, below: String) raises OciError -> OwnedFd:
    try:
        return openat(here.raw(), name, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)
    except e:
        raise _unreadable(below, e.code, e.errno)


def _open_file(here: OwnedFd, name: String, below: String) raises OciError -> OwnedFd:
    """The regular file `name` of `here`, opened without following a link and
    without waiting on a pipe."""
    var fd = _open_plain(here, name, below)
    var regular = False
    try:
        regular = fstat(fd.raw()).kind == FileKind.REGULAR
    except:
        regular = False
    if not regular:
        raise _not_regular(below)
    return fd^


def _open_below(root: String, parts: List[String]) raises OciError -> OwnedFd:
    """The file `parts` names below `root`, every component opened from the
    descriptor of the one before it."""
    var here = _open_root(root)
    var below = String()
    for i in range(len(parts) - 1):
        if i > 0:
            below += "/"
        below += parts[i]
        here = _open_directory(here, parts[i], below)
    if len(parts) > 1:
        below += "/"
    below += parts[len(parts) - 1]
    return _open_file(here, parts[len(parts) - 1], below)


def _joined(parts: List[String]) -> String:
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += "/"
        out += parts[i]
    return out^


def _parts(a: String, b: String = "", c: String = "") -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    if b.byte_length() > 0:
        out.append(b.copy())
    if c.byte_length() > 0:
        out.append(c.copy())
    return out^


def _read_limited(fd: OwnedFd, limit: UInt64, what: String) raises OciError -> List[UInt8]:
    """The bytes of `fd` up to its end, at most `limit` of them."""
    var out = List[UInt8]()
    var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
    while UInt64(len(out)) <= limit:
        var want = _CHUNK
        var room = Int(limit) + 1 - len(out)
        if room < want:
            want = room
        var n = proc_read(fd.raw(), chunk, want)
        if n < 0:
            raise _unreadable(what, Int32(-n), Errno.OTHER)
        if n == 0:
            break
        out.extend(Span(chunk)[0:n])
    if UInt64(len(out)) > limit:
        raise too_large_error(what, limit)
    return out^


def _marker_version(bytes: List[UInt8]) raises OciError -> String:
    """The `imageLayoutVersion` of the `oci-layout` document `bytes`."""
    try:
        var root = parse_json_bytes(bytes)
        if not root.is_object():
            raise Error("invalid type: expected the oci-layout object")
        if not root.has("imageLayoutVersion"):
            raise Error("missing field `imageLayoutVersion`")
        var version = root.get("imageLayoutVersion")
        if not version.is_string():
            raise Error("invalid type for `imageLayoutVersion`, expected a string")
        return version.as_string()
    except e:
        raise _malformed("oci-layout", String(e))


def _listed(bytes: List[UInt8], digest: Digest) raises OciError -> Bool:
    """Whether the `index.json` document `bytes` lists the manifest `digest`."""
    var found = False
    try:
        var root = parse_json_bytes(bytes)
        if not root.is_object():
            raise Error("invalid type: expected the index object")
        if not root.has("manifests"):
            raise Error("missing field `manifests`")
        var manifests = root.get("manifests")
        if not manifests.is_array():
            raise Error("invalid type for `manifests`, expected a sequence")
        for i in range(manifests.array_len()):
            var entry = manifests.element_at(i)
            if not entry.is_object():
                raise Error("invalid type: expected a manifest entry")
            if not entry.has("digest") or not entry.get("digest").is_string():
                raise Error("missing field `digest`")
            if entry.get("digest").as_string() == digest.as_str():
                found = True
    except e:
        raise _malformed("index.json", String(e))
    return found


struct Layout(BundleSource, Copyable, Movable):
    """An image-layout directory read as the hostile directory it is."""

    var _root: String

    def __init__(out self, *, _root: String):
        self._root = _root.copy()

    @staticmethod
    def open(root: String) raises OciError -> Layout:
        """The layout at `root`: its `oci-layout` marker must say version
        `1.0.0`.

        Raises:
            `OciError` of kind `LAYOUT` for a marker that is missing, a link,
            not a regular file, not what a layout holds, or of another
            version.
        """
        var layout = Layout(_root=root)
        var bytes = layout._read(_parts("oci-layout"), _MARKER_LIMIT)
        var version = _marker_version(bytes)
        if version != _VERSION:
            var e = layout_error(
                LayoutFault.VERSION,
                shown(version),
                "oci-layout declares version " + shown(version) + ", and only version 1.0.0 is read",
            )
            raise e^
        return layout^

    def _read(self, parts: List[String], limit: UInt64) raises OciError -> List[UInt8]:
        var fd = _open_below(self._root, parts)
        return _read_limited(fd, limit, _joined(parts))

    def fetch_manifest(self, digest: Digest, kind: Kind) raises OciError -> Manifest:
        """The manifest `digest` pins: `index.json` must list it, and its blob
        must be the manifest of `kind` that hashes to `digest`."""
        var limit = kind.limits.manifest
        var index = self._read(_parts("index.json"), limit)
        if not _listed(index, digest):
            raise layout_error(
                LayoutFault.NOT_LISTED,
                digest.as_str(),
                "the manifest " + digest.as_str() + " is not listed in index.json",
            )
        var bytes = self._read(_parts("blobs", "sha256", digest.hex()), limit)
        return parse_manifest(bytes, digest, kind)

    def fetch_blob[S: BlobSink](self, blob: Descriptor, mut sink: S) raises OciError:
        """Sends the bytes of `blob` to `sink`, counting and hashing them as
        they are read in chunks of 64 KiB; `sink` is finished only after the
        length and digest agree."""
        var parts = _parts("blobs", "sha256", blob.digest().hex())
        var fd = _open_below(self._root, parts)
        var receiving = Receiving(blob)
        var buffer = List[UInt8](length=_CHUNK, fill=UInt8(0))
        while True:
            var n = proc_read(fd.raw(), buffer, _CHUNK)
            if n < 0:
                raise _unreadable(_joined(parts), Int32(-n), Errno.OTHER)
            if n == 0:
                break
            receiving.accept(Span(buffer)[0:n], sink)
        receiving.finish(sink)
