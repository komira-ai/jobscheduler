# =============================================================================
# unpack.mojo: the extractor: a layer's tar stream onto a directory descriptor.
#
# The port of crates/js-bundle/src/unpack.rs. The input is hostile. Every create
# is `mkdirat`, `openat` with `O_CREAT | O_EXCL | O_NOFOLLOW` or `symlinkat`,
# relative to a descriptor, and each parent is opened one component at a time
# with `O_NOFOLLOW | O_DIRECTORY` (`_fsout.mojo`), so the kernel never resolves a
# path from the root. Creation is thereby safe whatever the archive holds;
# resolution by later tools is protected by the walker, which resolves every
# symlink target the way the kernel does, against the model of the whole tree,
# once the stream has ended.
#
# What is admitted: directories, regular files and symlinks, whose paths and
# targets pass `check_path` and `check_target`, whose parent is an earlier
# directory entry, and whose number and bytes are within the `Limits`. Modes
# are rebuilt from the header's execute bit alone (directories 0755, files 0644
# or 0755); owners, times and every other mode bit are ignored, so a setuid
# bit never reaches disk. Nothing else is written: no extended attribute, no
# device, fifo, socket or hard link.
#
# Two more bounds keep a hostile layer from costing more than its ceilings say:
# the model of the tree holds at most `Limits.model_bytes` of paths and targets,
# and the symlink walker has a budget of resolution steps for the whole tree.
#
# The stream is counted, hashed and capped, whatever follows the end marker, so
# `Unpacked.diff_id` is the digest of every byte and a stream over its ceiling
# is refused as `Ceiling`.
#
# What differs from the Rust crate:
#   - The stream is in memory: `unpack_tar` takes the bytes and `unpack_layer`
#     the blob, and a read position plays the part of Rust's `Meter`. A byte
#     the walk needs that is past the end of the input is `Truncated`; one past
#     the ceiling (the stream may hold the ceiling plus one byte to show it is
#     over) is `Ceiling`.
#   - A zstd blob is decoded whole under that ceiling before the first entry
#     is read (`decode_layer`), so a bomb or a damaged frame is refused as the
#     stream error alone, and not after the entries that precede the damage.
#   - The tar headers are read by `_scan.mojo`, which follows the `tar` crate's
#     reading of a raw entry; the words of a header that is not a number are
#     this package's own (`UnpackError.tar`).
#   - `unpack_layer_file` reads a blob and extracts it into a path (the staging
#     directory), which stands for Rust's `File` and `BorrowedFd` pair.
# =============================================================================

from crypto import sha256
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.owned_fd import OwnedFd
from libc.sys_error import SysError

from ._fsout import create_file, finish_file, make_dir, make_link, open_parent
from ._scan import (
    BLOCK,
    CKSUM_OFFSET,
    MODE_OFFSET,
    PaxRecord,
    SIZE_OFFSET,
    TYPE_OFFSET,
    agrees,
    checksum_of,
    header_link,
    header_path,
    is_zero,
    number,
    octal,
    pax_records,
    trim_nul,
)
from ._debug import debug_quoted
from .media import LayerEncoding
from .names import DiffId
from .stream import StreamError, decode_layer
from .tree import Node, Tree, TreeRefusal, check_path, check_target, show

# The two zero blocks that end a tar stream: two tar blocks of 512 bytes.
comptime END_BLOCKS: UInt64 = 2 * 512

# The most bytes a long-name or PAX record may hold.
comptime _MAX_RECORD_BYTES: UInt64 = 8192


@fieldwise_init
struct Limits(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """The ceilings a layer is extracted under, from its config."""

    # The most entries (directories, files and symlinks).
    var entries: UInt64
    # The most bytes of the tar stream before its end blocks, which is also the
    # most bytes of regular files. The whole raw stream, every byte after the
    # end marker included, may not pass this plus the two end blocks.
    var bytes: UInt64
    # The most bytes the model of the tree may hold, as charged: 192 bytes per
    # entry plus every path twice and every symlink target once.
    var model_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.entries == other.entries and self.bytes == other.bytes and self.model_bytes == other.model_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Unpacked(Copyable, Equatable, Movable):
    """What an extraction did."""

    var entries: UInt64
    """The entries created."""
    var file_bytes: UInt64
    """The bytes of the regular files written."""
    var stream_bytes: UInt64
    """The bytes of the raw stream, trailing bytes included."""
    var diff_id: DiffId
    """The digest of the raw stream, which names the tree."""

    def __init__(out self, entries: UInt64, file_bytes: UInt64, stream_bytes: UInt64, var diff_id: DiffId):
        self.entries = entries
        self.file_bytes = file_bytes
        self.stream_bytes = stream_bytes
        self.diff_id = diff_id^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.entries == other.entries
            and self.file_bytes == other.file_bytes
            and self.stream_bytes == other.stream_bytes
            and self.diff_id == other.diff_id
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _char_debug(text: String) -> String:
    """The first character of `text` as Rust's `{:?}` of a `char` writes it."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return "''"
    var code = UInt32(bytes[0])
    var width = 1
    if bytes[0] >= 0xC0 and len(bytes) >= 2:
        code = (UInt32(bytes[0] & 0x1F) << 6) | UInt32(bytes[1] & 0x3F)
        width = 2
    var out = String("'")
    if code == 0:
        out += "\\0"
    elif code == 0x09:
        out += "\\t"
    elif code == 0x0A:
        out += "\\n"
    elif code == 0x0D:
        out += "\\r"
    elif code == UInt32(ord("'")):
        out += "\\'"
    elif code == UInt32(ord("\\")):
        out += "\\\\"
    elif code < 0x20 or (code >= 0x7F and code < 0xA0):
        var digits = String("")
        var v = code
        while v > 0:
            var d = Int(v & 0xF)
            var joined = String(Codepoint(UInt8(0x30 + d) if d < 10 else UInt8(0x57 + d))) + digits
            digits = joined^
            v >>= 4
        out += "\\u{" + digits + "}"
    else:
        out += String(unsafe_from_utf8=bytes[0:width])
    return out + "'"


struct UnpackError(Copyable, Equatable, Movable, Writable):
    """Why a layer is refused."""

    # A path, target or entry breaks a rule of the tree.
    comptime TREE: UInt8 = 0
    # The stream is truncated, over its ceiling or not a layer's zstd frame.
    comptime STREAM: UInt8 = 1
    # The entry is of a type a layer does not hold.
    comptime ENTRY_TYPE: UInt8 = 2
    # The entry carries a PAX record a layer does not allow.
    comptime EXTENSION: UInt8 = 3
    # A long-name or PAX record is too large, comes twice or describes no entry.
    comptime RECORD: UInt8 = 4
    # The header and a long-name or PAX record give different paths.
    comptime DISAGREE: UInt8 = 5
    # A directory or symlink with a size.
    comptime SIZE_ON_NON_FILE: UInt8 = 6
    # More entries than the limit.
    comptime TOO_MANY_ENTRIES: UInt8 = 7
    # More file bytes than the limit.
    comptime TOO_MANY_BYTES: UInt8 = 8
    # The first end block is not followed by a second.
    comptime END_MARKER: UInt8 = 9
    # The stream hashes to another diff id than the config's.
    comptime DIFF_ID: UInt8 = 10
    # The tar reader refused the stream.
    comptime TAR: UInt8 = 11
    # A file-system call failed.
    comptime CREATE: UInt8 = 12

    var kind: UInt8
    """Which refusal."""
    var refusal: Optional[TreeRefusal]
    """`TREE`: the rule that was broken."""
    var stream_error: Optional[StreamError]
    """`STREAM`: how the stream failed."""
    var entry_kind: String
    """`ENTRY_TYPE`: the type flag byte as a character."""
    var key: String
    """`EXTENSION`: the record's key."""
    var why: String
    """`RECORD`: what is wrong with the record. `TAR`: what the reader said.
    `CREATE`: the failure."""
    var path: String
    """The path of the entry (`ENTRY_TYPE`, `EXTENSION`, `DISAGREE`,
    `SIZE_ON_NON_FILE`, `CREATE`)."""
    var max: UInt64
    """`TOO_MANY_ENTRIES`, `TOO_MANY_BYTES`: the limit."""
    var expected: String
    """`DIFF_ID`: the config's."""
    var got: String
    """`DIFF_ID`: the stream's."""

    def __init__(
        out self,
        kind: UInt8,
        refusal: Optional[TreeRefusal] = Optional[TreeRefusal](None),
        stream_error: Optional[StreamError] = Optional[StreamError](None),
        entry_kind: String = "",
        key: String = "",
        why: String = "",
        path: String = "",
        max: UInt64 = 0,
        expected: String = "",
        got: String = "",
    ):
        self.kind = kind
        self.refusal = refusal.copy()
        self.stream_error = stream_error.copy()
        self.entry_kind = entry_kind
        self.key = key
        self.why = why
        self.path = path
        self.max = max
        self.expected = expected
        self.got = got

    @staticmethod
    def tree(refusal: TreeRefusal) -> Self:
        """A path, target or entry breaks a rule of the tree."""
        return Self(Self.TREE, refusal=Optional[TreeRefusal](refusal.copy()))

    @staticmethod
    def stream(error: StreamError) -> Self:
        """The stream cannot be read."""
        return Self(Self.STREAM, stream_error=Optional[StreamError](error.copy()))

    @staticmethod
    def entry_type(path: String, kind: String) -> Self:
        """The entry `path` has the type character `kind`."""
        return Self(Self.ENTRY_TYPE, path=path, entry_kind=kind)

    @staticmethod
    def extension(path: String, key: String) -> Self:
        """The entry `path` carries the extension record `key`."""
        return Self(Self.EXTENSION, path=path, key=key)

    @staticmethod
    def record(why: String) -> Self:
        """A long-name or PAX record is refused, for `why`."""
        return Self(Self.RECORD, why=why)

    @staticmethod
    def disagree(path: String) -> Self:
        """The header of `path` and its long-name record disagree."""
        return Self(Self.DISAGREE, path=path)

    @staticmethod
    def size_on_non_file(path: String) -> Self:
        """`path` is not a file but has a size."""
        return Self(Self.SIZE_ON_NON_FILE, path=path)

    @staticmethod
    def too_many_entries(max: UInt64) -> Self:
        """The layer has more than `max` entries."""
        return Self(Self.TOO_MANY_ENTRIES, max=max)

    @staticmethod
    def too_many_bytes(max: UInt64) -> Self:
        """The layer's files hold more than `max` bytes."""
        return Self(Self.TOO_MANY_BYTES, max=max)

    @staticmethod
    def end_marker() -> Self:
        """The first end block is not followed by a second."""
        return Self(Self.END_MARKER)

    @staticmethod
    def diff_id(expected: String, got: String) -> Self:
        """The stream's diff id is `got`, the config's is `expected`."""
        return Self(Self.DIFF_ID, expected=expected, got=got)

    @staticmethod
    def tar(why: String) -> Self:
        """The tar reader refused the stream, for `why`."""
        return Self(Self.TAR, why=why)

    @staticmethod
    def create(path: String, why: String) -> Self:
        """Creating `path` failed with `why`."""
        return Self(Self.CREATE, path=path, why=why)

    def __eq__(self, other: Self) -> Bool:
        if (
            self.kind != other.kind
            or self.entry_kind != other.entry_kind
            or self.key != other.key
            or self.why != other.why
            or self.path != other.path
            or self.max != other.max
            or self.expected != other.expected
            or self.got != other.got
        ):
            return False
        if Bool(self.refusal) != Bool(other.refusal) or Bool(self.stream_error) != Bool(other.stream_error):
            return False
        if Bool(self.refusal) and self.refusal.value() != other.refusal.value():
            return False
        return not Bool(self.stream_error) or self.stream_error.value() == other.stream_error.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.TREE:
            writer.write(self.refusal.value())
        elif k == Self.STREAM:
            writer.write(self.stream_error.value())
        elif k == Self.ENTRY_TYPE:
            writer.write(
                "entry ",
                debug_quoted(self.path),
                " has the type ",
                _char_debug(self.entry_kind),
                ", which a layer does not hold",
            )
        elif k == Self.EXTENSION:
            writer.write("entry ", debug_quoted(self.path), " carries the extension record ", debug_quoted(self.key))
        elif k == Self.RECORD:
            writer.write("a long-name or PAX record is refused: ", self.why)
        elif k == Self.DISAGREE:
            writer.write("entry ", debug_quoted(self.path), ": the header and its long-name record disagree")
        elif k == Self.SIZE_ON_NON_FILE:
            writer.write("entry ", debug_quoted(self.path), " is not a file but has a size")
        elif k == Self.TOO_MANY_ENTRIES:
            writer.write("the layer has more than ", self.max, " entries")
        elif k == Self.TOO_MANY_BYTES:
            writer.write("the layer's files hold more than ", self.max, " bytes")
        elif k == Self.END_MARKER:
            writer.write("the first end block of the archive is not followed by a second")
        elif k == Self.DIFF_ID:
            writer.write("the stream's diff id is ", self.got, ", the config's is ", self.expected)
        elif k == Self.TAR:
            writer.write("tar: ", self.why)
        else:
            writer.write("creating ", debug_quoted(self.path), ": ", self.why)


def _latin1(byte: UInt8) -> String:
    """The character of code `byte`, as text."""
    if byte < 0x80:
        var one = List[UInt8]()
        one.append(byte)
        return String(unsafe_from_utf8=Span(one))
    var two = List[UInt8]()
    two.append(UInt8(0xC0) | (byte >> 6))
    two.append(UInt8(0x80) | (byte & 0x3F))
    return String(unsafe_from_utf8=Span(two))


struct _Records(Movable):
    """The long-name, long-link and PAX records that precede an entry."""

    var long_name: Optional[List[UInt8]]
    var long_link: Optional[List[UInt8]]
    var pax: Optional[List[UInt8]]

    def __init__(out self):
        self.long_name = Optional[List[UInt8]](None)
        self.long_link = Optional[List[UInt8]](None)
        self.pax = Optional[List[UInt8]](None)

    def waiting(self) -> Bool:
        """Whether any record is waiting for its entry."""
        return Bool(self.long_name) or Bool(self.long_link) or Bool(self.pax)


def _is_allowed_key(key: List[UInt8]) -> Bool:
    for allowed in ["path", "linkpath", "mtime", "uid", "gid", "uname", "gname"]:
        var bytes = allowed.as_bytes()
        if len(bytes) == len(key):
            var same = True
            for i in range(len(bytes)):
                if bytes[i] != key[i]:
                    same = False
                    break
            if same:
                return True
    return False


def _is_key(key: List[UInt8], name: String) -> Bool:
    var bytes = name.as_bytes()
    if len(bytes) != len(key):
        return False
    for i in range(len(bytes)):
        if bytes[i] != key[i]:
            return False
    return True


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct _Walk(Movable):
    """The state of an extraction."""

    var root: Int32
    var limits: Limits
    var ceiling: UInt64
    var length: UInt64
    var tree: Tree
    var entries: UInt64
    var file_bytes: UInt64

    def __init__(out self, root: Int32, limits: Limits, ceiling: UInt64, length: UInt64):
        self.root = root
        self.limits = limits
        self.ceiling = ceiling
        self.length = length
        self.tree = Tree(limits.model_bytes)
        self.entries = 0
        self.file_bytes = 0

    def need(self, end: UInt64) raises UnpackError:
        """Takes the stream as read up to `end`: past the end of the input it
        is `Truncated`, past the ceiling `Ceiling`."""
        if end > self.length or end > self.ceiling:
            if self.length > self.ceiling:
                raise UnpackError.stream(StreamError.ceiling(self.ceiling))
            raise UnpackError.stream(StreamError.truncated())

    def read_record(
        self, size: UInt64, start: Int, data: Span[UInt8, _], mut slot: Optional[List[UInt8]]
    ) raises UnpackError:
        """Reads the body of a long-name, long-link or PAX record into
        `slot`."""
        if size > _MAX_RECORD_BYTES:
            raise UnpackError.record("it is over 8192 bytes")
        if slot:
            raise UnpackError.record("two of one kind describe one entry")
        self.need(UInt64(start) + size)
        slot = Optional[List[UInt8]](List[UInt8](data[start : start + Int(size)]))

    def names(
        self, var records: _Records, hpath: List[UInt8], hlink: List[UInt8]
    ) raises UnpackError -> Tuple[List[UInt8], List[UInt8]]:
        """The effective path and link name of an entry, from its `records` and
        its header, once the records are checked: only the allowed PAX keys,
        each once, and a path (or link name) a record gives is the same as
        every other source gives, up to the cut a header makes."""
        var shown = show(hpath)
        var pax_path = Optional[List[UInt8]](None)
        var pax_link = Optional[List[UInt8]](None)
        var seen = List[List[UInt8]]()
        var parsed = List[PaxRecord]()
        if records.pax:
            if not pax_records(records.pax.value(), parsed):
                raise UnpackError.tar("malformed pax extension")
        for i in range(len(parsed)):
            var fresh = True
            for k in range(len(seen)):
                if _same(seen[k], parsed[i].key):
                    fresh = False
            if not (_is_allowed_key(parsed[i].key) and fresh):
                raise UnpackError.extension(shown, show(parsed[i].key))
            seen.append(parsed[i].key.copy())
            if _is_key(parsed[i].key, "path"):
                pax_path = Optional[List[UInt8]](parsed[i].value.copy())
            elif _is_key(parsed[i].key, "linkpath"):
                pax_link = Optional[List[UInt8]](parsed[i].value.copy())
        var path = hpath.copy()
        if records.long_name:
            path = trim_nul(records.long_name.value())
        elif pax_path:
            path = pax_path.value().copy()
        var link = hlink.copy()
        if records.long_link:
            link = trim_nul(records.long_link.value())
        elif pax_link:
            link = pax_link.value().copy()
        var in_step = agrees(path, hpath) and agrees(link, hlink)
        if pax_path and not _same(pax_path.value(), path):
            in_step = False
        if pax_link and not _same(pax_link.value(), link):
            in_step = False
        if not in_step:
            raise UnpackError.disagree(show(path))
        return (path^, link^)

    def admit(
        mut self,
        var records: _Records,
        at: Int,
        start: Int,
        size: UInt64,
        data: Span[UInt8, _],
    ) raises UnpackError:
        """Admits one entry: checks it, adds it to the model, creates it."""
        var block = data[at : at + BLOCK]
        var flag = block[TYPE_OFFSET]
        var is_link = flag == UInt8(ord("2"))
        var hpath = header_path(block)
        var hlink = List[UInt8]()
        if is_link:
            hlink = header_link(block)
        var resolved = self.names(records^, hpath, hlink)
        var path_bytes = resolved[0].copy()
        var link_bytes = resolved[1].copy()
        var shown = show(path_bytes)
        var is_file = flag == UInt8(ord("0")) or flag == 0
        var is_dir = flag == UInt8(ord("5"))
        if not (is_file or is_dir or is_link):
            raise UnpackError.entry_type(shown, _latin1(flag))
        var text = String("")
        var defect = Optional[TreeRefusal](None)
        try:
            text = check_path(path_bytes)
        except e:
            defect = Optional[TreeRefusal](TreeRefusal.path(shown, e))
        if defect:
            raise UnpackError.tree(defect.value())
        self.entries += 1
        if self.entries > self.limits.entries:
            raise UnpackError.too_many_entries(self.limits.entries)
        var mode = octal(block[MODE_OFFSET : MODE_OFFSET + 8])
        if not mode:
            raise UnpackError.tar("invalid numeric field in the header")
        var exec = (mode.value() & 0o111) != 0
        var node = Node.dir()
        var target = String("")
        if is_file:
            if size > UInt64(0xFFFFFFFFFFFFFFFF) - self.file_bytes:
                self.file_bytes = UInt64(0xFFFFFFFFFFFFFFFF)
            else:
                self.file_bytes += size
            if self.file_bytes > self.limits.bytes:
                raise UnpackError.too_many_bytes(self.limits.bytes)
            node = Node.file()
        elif is_link:
            var bad = Optional[TreeRefusal](None)
            try:
                target = check_target(link_bytes)
            except e:
                bad = Optional[TreeRefusal](TreeRefusal.target(shown, e))
            if bad:
                raise UnpackError.tree(bad.value())
            node = Node.link(target)
        if size != 0 and not is_file:
            raise UnpackError.size_on_non_file(shown)
        var refusal = Optional[TreeRefusal](None)
        try:
            self.tree.add(text, node)
        except e:
            refusal = Optional[TreeRefusal](e^)
        if refusal:
            raise UnpackError.tree(refusal.value())
        self._create(text, flag, exec, target, start, size, data, shown)

    def _create(
        self,
        path: String,
        flag: UInt8,
        exec: Bool,
        target: String,
        start: Int,
        size: UInt64,
        data: Span[UInt8, _],
        shown: String,
    ) raises UnpackError:
        """Creates the entry at `path` below the root, its data taken from the
        stream at `start`."""
        var bytes = path.as_bytes()
        var slash = -1
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord("/")):
                slash = i
        var parent = String("") if slash < 0 else String(unsafe_from_utf8=bytes[0:slash])
        var name = path if slash < 0 else String(unsafe_from_utf8=bytes[slash + 1 :])
        var failure = String("")
        var held = Optional[OwnedFd](None)
        try:
            held = open_parent(self.root, parent)
        except e:
            failure = String(e)
        if failure.byte_length() > 0:
            raise UnpackError.create(shown, failure)
        var dir = held.value().raw() if held else self.root
        if flag == UInt8(ord("5")):
            try:
                make_dir(dir, name)
            except e:
                failure = String(e)
        elif flag == UInt8(ord("2")):
            try:
                make_link(dir, name, target)
            except e:
                failure = String(e)
        else:
            var made = Optional[OwnedFd](None)
            try:
                made = Optional[OwnedFd](create_file(dir, name))
            except e:
                failure = String(e)
            if failure.byte_length() > 0:
                raise UnpackError.create(shown, failure)
            self.need(UInt64(start) + size)
            try:
                finish_file(made.value(), exec, data[start : start + Int(size)], name)
            except e:
                failure = String(e)
        # the parent descriptor must outlive the creates above
        _ = held.__bool__()
        if failure.byte_length() > 0:
            raise UnpackError.create(shown, failure)


def _walk(data: Span[UInt8, _], root: Int32, limits: Limits, ceiling: UInt64) raises UnpackError -> Tuple[UInt64, UInt64]:
    """Reads the archive in `data` to the end of the stream. Returns the
    entries created and the bytes of regular files written."""
    var state = _Walk(root, limits, ceiling, UInt64(len(data)))
    var records = _Records()
    var next = UInt64(0)
    var consumed = UInt64(0)
    var last_end = UInt64(0)
    while True:
        # skip to the next header
        state.need(next)
        consumed = next
        if consumed == UInt64(len(data)):
            break
        state.need(consumed + UInt64(BLOCK))
        var at = Int(consumed)
        var block = data[at : at + BLOCK]
        consumed += UInt64(BLOCK)
        if is_zero(block):
            break
        var recorded = octal(block[CKSUM_OFFSET : CKSUM_OFFSET + 8])
        if not recorded:
            raise UnpackError.tar("invalid numeric field in the header")
        if recorded.value() != checksum_of(block):
            raise UnpackError.tar("archive header checksum mismatch")
        var size_field = number(block[SIZE_OFFSET : SIZE_OFFSET + 12])
        if not size_field:
            raise UnpackError.tar("invalid numeric field in the header")
        var size = size_field.value()
        if size > UInt64(0xFFFFFFFFFFFFFFFF) - UInt64(BLOCK - 1):
            raise UnpackError.tar("size overflow")
        var start = at + BLOCK
        var blocks = size // UInt64(BLOCK)
        if size % UInt64(BLOCK) != 0:
            blocks += 1
        var padded = blocks * UInt64(BLOCK)
        var after = UInt64(start) + padded
        if after < UInt64(start):
            raise UnpackError.tar("size overflow")
        var flag = block[TYPE_OFFSET]
        if flag == UInt8(ord("L")):
            state.read_record(size, start, data, records.long_name)
        elif flag == UInt8(ord("K")):
            state.read_record(size, start, data, records.long_link)
        elif flag == UInt8(ord("x")):
            state.read_record(size, start, data, records.pax)
        else:
            var taken = records^
            records = _Records()
            state.admit(taken^, at, start, size, data)
        next = after
        last_end = after
    if records.waiting():
        raise UnpackError.record("it describes no entry")
    # the reader stops at the first zero block, or at the end of the input; only the
    # first may be followed by the second, and whatever follows both is read to the end
    if consumed != last_end + UInt64(BLOCK):
        raise UnpackError.stream(StreamError.truncated())
    state.need(consumed + UInt64(BLOCK))
    var second = Int(consumed)
    if not is_zero(data[second : second + BLOCK]):
        raise UnpackError.end_marker()
    state.need(UInt64(len(data)))
    var walked = Optional[TreeRefusal](None)
    try:
        state.tree.check_links()
    except e:
        walked = Optional[TreeRefusal](e^)
    if walked:
        raise UnpackError.tree(walked.value())
    return (state.entries, state.file_bytes)


def _saturating_ceiling(bytes: UInt64) -> UInt64:
    if bytes > UInt64(0xFFFFFFFFFFFFFFFF) - END_BLOCKS:
        return UInt64(0xFFFFFFFFFFFFFFFF)
    return bytes + END_BLOCKS


def _unpack(data: Span[UInt8, _], root: Int32, limits: Limits, ceiling: UInt64) raises UnpackError -> Unpacked:
    """The walk over `data` and the digest of every byte of it."""
    var length = UInt64(len(data))
    var progress = _walk(data, root, limits, ceiling)
    var digest = sha256(data)
    return Unpacked(progress[0], progress[1], length, DiffId.from_sha256(digest))


def unpack_tar(tar: Span[UInt8, _], root: Int32, limits: Limits) raises UnpackError -> Unpacked:
    """Extracts the tar stream `tar` into the directory `root`, which must be
    empty. Raises the `UnpackError` of a stream that breaks a rule of the top
    of this file, is over its ceiling or ends early, or when a file-system call
    fails. The directory may hold part of the tree then; the caller discards
    it."""
    return _unpack(tar, root, limits, _saturating_ceiling(limits.bytes))


def unpack_layer(
    layer: Span[UInt8, _], encoding: LayerEncoding, root: Int32, expect: DiffId, limits: Limits
) raises UnpackError -> Unpacked:
    """Extracts a layer, stored as `encoding`, into the directory `root`, and
    checks that its raw stream is the one `expect` names. Raises as
    `unpack_tar` does, and when the compressed stream breaks a limit of the
    zstd reader or the stream's digest is another one."""
    var ceiling = _saturating_ceiling(limits.bytes)
    var done: Unpacked
    if encoding == LayerEncoding.TarZstd:
        var raw = List[UInt8]()
        var failure = Optional[StreamError](None)
        try:
            raw = decode_layer(layer, ceiling)
        except e:
            failure = Optional[StreamError](e^)
        if failure:
            raise UnpackError.stream(failure.value())
        done = _unpack(Span(raw), root, limits, ceiling)
    else:
        done = _unpack(layer, root, limits, ceiling)
    if done.diff_id != expect:
        raise UnpackError.diff_id(expect.as_str(), done.diff_id.as_str())
    return done^


def unpack_layer_file(
    blob_path: String, encoding: LayerEncoding, stage_path: String, expect: DiffId, limits: Limits
) raises UnpackError -> Unpacked:
    """Reads the layer stored in the file `blob_path` and extracts it into the
    directory `stage_path` (see `unpack_layer`). A blob that cannot be read is
    a `Read` stream error; a stage that cannot be opened is a `Create`
    error."""
    var blob = List[UInt8]()
    var failure = String("")
    try:
        with open(blob_path, "r") as f:
            blob = f.read_bytes()
    except e:
        failure = String(e)
    if failure.byte_length() > 0:
        raise UnpackError.stream(StreamError.read(failure))
    var stage = Optional[OwnedFd](None)
    try:
        stage = Optional[OwnedFd](openat(at_cwd(), stage_path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY))
    except e:
        failure = String(e)
    if failure.byte_length() > 0:
        raise UnpackError.create(stage_path, failure)
    var done = unpack_layer(Span(blob), encoding, stage.value().raw(), expect, limits)
    # the stage descriptor must stay open until the unpack returns
    _ = stage.__bool__()
    return done^
