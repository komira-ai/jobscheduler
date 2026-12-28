# =============================================================================
# pack.mojo: the packer: a directory into a layer, byte for byte the same
# whenever the tree is the same.
#
# The port of crates/js-bundle/src/pack.rs. An `Io` refusal names the path and
# the operating system's reason, without the ` (os error N)` suffix Rust's
# `io::Error` appends. The tar stream is deterministic:
# entries sorted by path, headers with a fixed mode (directories 0755, files
# 0644 or 0755 by their execute bit, symlinks 0777), owner 0:0, no user or
# group name, time 0; long paths and targets use GNU long-name records whose
# header holds the first 100 bytes. komira's `tar.pack_reproducible` writes
# those bytes, the same ones the Rust packer writes. The config's
# `uncompressed_bytes` is the length of the tar stream before its end blocks.
# The whole layer is built in memory (every file, the tar, the compressed
# copy). `.DS_Store` and `__MACOSX` are refused, since they appear when
# someone opens the folder in Finder.
#
# The directory itself is not followed if it is a symlink, and each file is read
# through one descriptor opened without following a link, so what is checked
# (kind, set-id bits, link count) is what is read. The packer applies the rules
# the extractor applies (same path and target checks, same walker), so it
# refuses what the extractor would, and also, because the extractor ignores
# them, a file with a set-id or sticky bit or with more than one hard link, and
# anything that is not a directory, a regular file or a symlink.
#
# What differs from the Rust crate:
#   - The compressed layer is libzstd's (see `stream.mojo`), so its digest is
#     not the Rust packer's; the diff id is.
#   - A file that is not a regular file, a directory or a symlink is refused as
#     `Special` from its `lstat`, without being opened: a fifo is refused by the
#     same answer Rust reaches by opening it, and no open can hang.
#   - A directory entry whose name is not UTF-8 cannot be listed (komira's
#     `list_dir` refuses it), so it is refused as `ForbiddenByte` at the path of
#     the directory that holds it.
# =============================================================================

from crypto import hex_lower, sha256
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.dir_walk import list_dir
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, lstat, readlink
from tar import TarError, TreeEntry, pack_reproducible

from ._debug import debug_quoted
from .names import DiffId
from .stream import compress
from .tree import (
    DEFAULT_MODEL_BYTES,
    NameDefect,
    Node,
    Tree,
    TreeRefusal,
    check_path,
    check_target,
    show,
)
from .unpack import END_BLOCKS

comptime _SET_ID_BITS: Int = 0o7000


def _octal(value: Int) -> String:
    if value == 0:
        return "0"
    var digits = List[UInt8]()
    var v = value
    while v > 0:
        digits.append(UInt8(0x30 + (v & 7)))
        v >>= 3
    digits.reverse()
    return String(unsafe_from_utf8=Span(digits))


struct PackError(Copyable, Equatable, Movable, Writable):
    """Why a directory cannot be packed."""

    # A name, target or entry breaks a rule of the tree.
    comptime TREE: UInt8 = 0
    # The entry is neither a directory, a regular file nor a symlink.
    comptime SPECIAL: UInt8 = 1
    # The file has a set-user-id, set-group-id or sticky bit.
    comptime SET_ID: UInt8 = 2
    # The file has other names (hard links).
    comptime HARD_LINKED: UInt8 = 3
    # The entry is a Finder leftover.
    comptime EXCLUDED: UInt8 = 4
    # The directory to pack is itself a symlink.
    comptime ROOT_SYMLINK: UInt8 = 5
    # Reading the directory failed.
    comptime IO: UInt8 = 6
    # Writing the archive failed.
    comptime WRITE: UInt8 = 7

    var kind: UInt8
    """Which refusal."""
    var refusal: Optional[TreeRefusal]
    """`TREE`: the rule that was broken."""
    var path: String
    """The path the refusal concerns (`SPECIAL`, `SET_ID`, `HARD_LINKED`,
    `EXCLUDED`, `ROOT_SYMLINK`, `IO`); `WRITE`: what went wrong."""
    var mode: Int
    """`SET_ID`: the file's mode."""
    var links: Int
    """`HARD_LINKED`: the link count."""
    var why: String
    """`IO`: the failure."""

    def __init__(
        out self,
        kind: UInt8,
        refusal: Optional[TreeRefusal] = Optional[TreeRefusal](None),
        path: String = "",
        mode: Int = 0,
        links: Int = 0,
        why: String = "",
    ):
        self.kind = kind
        self.refusal = refusal.copy()
        self.path = path
        self.mode = mode
        self.links = links
        self.why = why

    @staticmethod
    def tree(refusal: TreeRefusal) -> Self:
        """A name, target or entry breaks a rule of the tree."""
        return Self(Self.TREE, refusal=Optional[TreeRefusal](refusal.copy()))

    @staticmethod
    def special(path: String) -> Self:
        """`path` is neither a directory, a regular file nor a symlink."""
        return Self(Self.SPECIAL, path=path)

    @staticmethod
    def set_id(path: String, mode: Int) -> Self:
        """`path` has the mode `mode`, which sets a set-id or sticky bit."""
        return Self(Self.SET_ID, path=path, mode=mode)

    @staticmethod
    def hard_linked(path: String, links: Int) -> Self:
        """`path` has `links` hard links."""
        return Self(Self.HARD_LINKED, path=path, links=links)

    @staticmethod
    def excluded(path: String) -> Self:
        """`path` is a Finder leftover."""
        return Self(Self.EXCLUDED, path=path)

    @staticmethod
    def root_symlink(path: String) -> Self:
        """The directory to pack, `path`, is a symlink."""
        return Self(Self.ROOT_SYMLINK, path=path)

    @staticmethod
    def io(path: String, why: String) -> Self:
        """Reading `path` failed with `why`."""
        return Self(Self.IO, path=path, why=why)

    @staticmethod
    def write(why: String) -> Self:
        """Writing the archive failed with `why`."""
        return Self(Self.WRITE, path=why)

    def __eq__(self, other: Self) -> Bool:
        if (
            self.kind != other.kind
            or self.path != other.path
            or self.mode != other.mode
            or self.links != other.links
            or self.why != other.why
        ):
            return False
        if Bool(self.refusal) != Bool(other.refusal):
            return False
        return not Bool(self.refusal) or self.refusal.value() == other.refusal.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.TREE:
            writer.write(self.refusal.value())
        elif k == Self.SPECIAL:
            writer.write(debug_quoted(self.path), " is neither a directory, a regular file nor a symlink")
        elif k == Self.SET_ID:
            writer.write(
                debug_quoted(self.path), " has the mode ", _octal(self.mode), ", which sets a set-id or sticky bit"
            )
        elif k == Self.HARD_LINKED:
            writer.write(debug_quoted(self.path), " has ", self.links, " hard links; a layer holds none")
        elif k == Self.EXCLUDED:
            writer.write(debug_quoted(self.path), " is a Finder leftover; remove it before packing")
        elif k == Self.ROOT_SYMLINK:
            writer.write(debug_quoted(self.path), " is a symlink; name the directory it points to")
        elif k == Self.IO:
            writer.write(self.path, ": ", self.why)
        else:
            writer.write("writing the archive: ", self.path)


struct PackedTar(Copyable, Equatable, Movable):
    """The tar stream of a tree."""

    var bytes: List[UInt8]
    """The stream, end blocks included."""
    var entries: UInt64
    """The entries in it."""
    var diff_id: DiffId
    """The digest of the stream: the diff id of the layer."""

    def __init__(out self, var bytes: List[UInt8], entries: UInt64, var diff_id: DiffId):
        self.bytes = bytes^
        self.entries = entries
        self.diff_id = diff_id^

    def body_bytes(self) -> UInt64:
        """The length of the stream before its two end blocks, which is the
        layer's `uncompressed_bytes` in the config."""
        var total = UInt64(len(self.bytes))
        return total - END_BLOCKS if total > END_BLOCKS else UInt64(0)

    def __eq__(self, other: Self) -> Bool:
        return self.bytes == other.bytes and self.entries == other.entries and self.diff_id == other.diff_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Packed(Copyable, Equatable, Movable):
    """A layer ready to be pushed."""

    var diff_id: DiffId
    """The digest of the tar stream: the diff id of the layer."""
    var blob: List[UInt8]
    """The compressed layer, the blob a registry stores."""
    var blob_digest: String
    """The digest of the blob, `sha256:` and 64 hex digits."""
    var uncompressed_bytes: UInt64
    """The config's `uncompressed_bytes` for the layer."""
    var entries: UInt64
    """The config's `entries` for the layer."""

    def __init__(
        out self,
        var diff_id: DiffId,
        var blob: List[UInt8],
        blob_digest: String,
        uncompressed_bytes: UInt64,
        entries: UInt64,
    ):
        self.diff_id = diff_id^
        self.blob = blob^
        self.blob_digest = blob_digest
        self.uncompressed_bytes = uncompressed_bytes
        self.entries = entries

    def __eq__(self, other: Self) -> Bool:
        return (
            self.diff_id == other.diff_id
            and self.blob == other.blob
            and self.blob_digest == other.blob_digest
            and self.uncompressed_bytes == other.uncompressed_bytes
            and self.entries == other.entries
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Item(Copyable, Movable):
    """What one entry of the directory is."""

    var path: String
    var kind: UInt8
    """0 directory, 1 file, 2 link."""
    var data: List[UInt8]
    var exec: Bool
    var target: String

    def __init__(out self, path: String, kind: UInt8):
        self.path = path
        self.kind = kind
        self.data = List[UInt8]()
        self.exec = False
        self.target = ""


def _read_file(source: String, shown: String) raises PackError -> Tuple[List[UInt8], Bool]:
    """Reads the regular file `source` (shown as `shown` in errors) through one
    descriptor opened without following a link and without blocking, and what
    it is, its mode and its link count are those of the descriptor."""
    var failure = String("")
    var data = List[UInt8]()
    var executable = False
    var opened = Optional[OwnedFd](None)
    var facts = Optional[FileStat](None)
    try:
        opened = Optional[OwnedFd](
            openat(at_cwd(), source, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)
        )
        facts = Optional[FileStat](fstat(opened.value().raw()))
    except e:
        failure = String(e)
    if failure.byte_length() > 0:
        raise PackError.io(source, failure)
    var stat = facts.value()
    if stat.kind != FileKind.REGULAR:
        raise PackError.special(shown)
    if (stat.mode & _SET_ID_BITS) != 0:
        raise PackError.set_id(shown, stat.mode & 0o7777)
    if stat.link_count > 1:
        raise PackError.hard_linked(shown, stat.link_count)
    executable = (stat.mode & 0o111) != 0
    try:
        with open("/dev/fd/" + String(opened.value().raw()), "r") as f:
            data = f.read_bytes()
    except e:
        failure = String(e)
    # the descriptor must outlive the read of `/dev/fd/N` above
    _ = opened.value().is_valid()
    if failure.byte_length() > 0:
        raise PackError.io(source, failure)
    return (data^, executable)


def _collect(dir: String, prefix: String, mut out: List[_Item]) raises PackError:
    """Lists everything below `dir` (whose path in the layer is `prefix`) into
    `out`, checking each path and target."""
    var failure = String("")
    var listed = List[String]()
    var kinds = List[FileKind]()
    try:
        var entries = list_dir(dir)
        for i in range(len(entries)):
            listed.append(entries[i].path)
            kinds.append(entries[i].stat.kind)
    except e:
        failure = String(e)
    if failure.byte_length() > 0:
        if "is not UTF-8" in failure:
            raise PackError.tree(TreeRefusal.path(prefix, NameDefect.ForbiddenByte))
        raise PackError.io(dir, failure)
    for i in range(len(listed)):
        var name = listed[i]
        var joined = name if prefix.byte_length() == 0 else prefix + "/" + name
        var shown = show(joined.as_bytes())
        var path = String("")
        var defect = Optional[NameDefect](None)
        try:
            path = check_path(joined.as_bytes())
        except e:
            defect = Optional[NameDefect](e)
        if defect:
            raise PackError.tree(TreeRefusal.path(shown, defect.value()))
        if name == ".DS_Store" or name == "__MACOSX":
            raise PackError.excluded(shown)
        var source = dir + "/" + name
        var kind = kinds[i]
        if kind == FileKind.DIRECTORY:
            _collect(source, path, out)
            out.append(_Item(path, 0))
        elif kind == FileKind.REGULAR:
            var item = _Item(path, 1)
            var read = _read_file(source, shown)
            item.data = read[0].copy()
            item.exec = read[1]
            out.append(item^)
        elif kind == FileKind.SYMLINK:
            var target = String("")
            var why = String("")
            try:
                target = readlink(source)
            except e:
                why = String(e)
            if why.byte_length() > 0:
                raise PackError.io(source, why)
            var checked = String("")
            var bad = Optional[NameDefect](None)
            try:
                checked = check_target(target.as_bytes())
            except e:
                bad = Optional[NameDefect](e)
            if bad:
                raise PackError.tree(TreeRefusal.target(shown, bad.value()))
            var item = _Item(path, 2)
            item.target = checked
            out.append(item^)
        else:
            raise PackError.special(shown)


def _order(items: List[_Item]) -> List[Int]:
    """The indices of `items` in bytewise order of their paths (a merge sort)."""
    var n = len(items)
    var order = List[Int](capacity=n)
    for i in range(n):
        order.append(i)
    var merged = List[Int](length=n, fill=0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var i = lo
            var j = mid
            for k in range(lo, hi):
                var take_left = i < mid
                if take_left and j < hi:
                    take_left = not (items[order[j]].path < items[order[i]].path)
                if take_left:
                    merged[k] = order[i]
                    i += 1
                else:
                    merged[k] = order[j]
                    j += 1
            lo += 2 * width
        for k in range(n):
            order[k] = merged[k]
        width *= 2
    return order^


def _bare(root: String) -> String:
    """`root` without its empty and `.` components: a trailing `/` or `.` makes
    the system resolve a link, so the symlink check looks at the path without
    them."""
    var absolute = root.startswith("/")
    var out = String("")
    var bytes = root.as_bytes()
    var start = 0
    for end in range(len(bytes) + 1):
        if end == len(bytes) or bytes[end] == UInt8(ord("/")):
            var part = String(unsafe_from_utf8=bytes[start:end])
            if part.byte_length() > 0 and part != ".":
                if out.byte_length() > 0 or absolute:
                    out += "/"
                out += part
            start = end + 1
    if out.byte_length() == 0:
        return "/" if absolute else "."
    return out^


def pack_tar(root: String) raises PackError -> PackedTar:
    """Packs the directory `root` into a tar stream. Raises the `PackError` of
    a directory that cannot be read, holds something a layer does not (see the
    top of this file), or breaks a rule of the tree."""
    var bare = _bare(root)
    var failure = String("")
    var is_link = False
    var found = True
    try:
        var facts = lstat(bare)
        if facts:
            is_link = facts.value().kind == FileKind.SYMLINK
        else:
            found = False
    except e:
        failure = String(e)
    if failure.byte_length() > 0:
        raise PackError.io(bare, failure)
    if not found:
        raise PackError.io(bare, "No such file or directory")
    if is_link:
        raise PackError.root_symlink(show(root.as_bytes()))
    var collected = List[_Item]()
    _collect(root, "", collected)
    var order = _order(collected)
    var tree = Tree(DEFAULT_MODEL_BYTES)
    var refusal = Optional[TreeRefusal](None)
    try:
        for k in range(len(order)):
            ref item = collected[order[k]]
            var node = Node.dir()
            if item.kind == 1:
                node = Node.file()
            elif item.kind == 2:
                node = Node.link(item.target)
            tree.add(item.path, node)
        tree.check_links()
    except e:
        refusal = Optional[TreeRefusal](e^)
    if refusal:
        raise PackError.tree(refusal.value())
    var entries = List[TreeEntry]()
    for k in range(len(order)):
        ref item = collected[order[k]]
        if item.kind == 0:
            entries.append(TreeEntry.directory(item.path))
        elif item.kind == 1:
            entries.append(TreeEntry.file(item.path, item.data.copy(), item.exec))
        else:
            entries.append(TreeEntry.symlink(item.path, item.target))
    var written = String("")
    var bytes = List[UInt8]()
    var write_failed = False
    try:
        bytes = pack_reproducible(entries^)
    except e:
        write_failed = True
        written = String(e)
    if write_failed:
        raise PackError.write(written)
    var digest = sha256(Span(bytes))
    return PackedTar(bytes^, UInt64(len(collected)), DiffId.from_sha256(digest))


def pack_layer(root: String) raises PackError -> Packed:
    """Packs the directory `root` into a compressed layer. Raises as
    `pack_tar` does."""
    var tar = pack_tar(root)
    var blob = List[UInt8]()
    var failure = String("")
    var failed = False
    try:
        blob = compress(Span(tar.bytes))
    except e:
        failed = True
        failure = String(e)
    if failed:
        raise PackError.write(failure)
    var digest = sha256(Span(blob))
    return Packed(
        tar.diff_id.copy(),
        blob^,
        "sha256:" + hex_lower(Span(digest)),
        tar.body_bytes(),
        tar.entries,
    )
