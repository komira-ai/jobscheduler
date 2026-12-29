# =============================================================================
# archive.mojo: one member of a pinned archive, read in memory: a zip (stored or deflated) or a gzip-compressed tar.
# Nothing is unpacked to disk, so no member name can place a file.
#
# The port of crates/js-mdm/src/archive.rs. The archive has been checked against its pinned sha256 before it is read
# here; the limits only keep a hostile or damaged archive from filling memory. The zip structure is read by hand over
# komira's `zlib` (komira's `zip` reads through a file system and checks the CRC, which the Rust reader does not); a
# tar.gz is inflated whole into memory (to at most `MAX_TAR_STREAM` bytes) and walked with komira's `tar`.
# =============================================================================

from js_mdm_core import Packing
from tar import TarEntry, TarReader
from zlib import ZLIB_WINDOW_BITS_GZIP, ZLIB_WINDOW_BITS_RAW, ZlibInflater

comptime MAX_MEMBER: Int = 512 * 1024 * 1024
"""The largest member read, in bytes."""

comptime MAX_TAR_STREAM: Int = 1 << 30
"""The most a gzip stream may inflate to before its tar is walked: the Rust reader never holds the whole tar, this one
does, so the stream is bounded (a member and the entries around it fit in it)."""

comptime _LOCAL: Int = 0x04034B50
comptime _CENTRAL: Int = 0x02014B50
comptime _FIRST_CHUNK: Int = 65536


@fieldwise_init
struct ArchiveErrorKind(Equatable, ImplicitlyCopyable):
    """Why a member could not be read: one of the values below."""

    var _v: Int

    comptime UNREADABLE = ArchiveErrorKind(0)
    """The archive is damaged or of a kind this reader does not handle."""
    comptime NO_MEMBER = ArchiveErrorKind(1)
    """The member is not in the archive, or is empty."""

    def __eq__(self, other: Self) -> Bool:
        """Whether the kinds are the same."""
        return self._v == other._v


struct ArchiveError(Copyable, Movable, Writable):
    """Why a member could not be read."""

    var kind: ArchiveErrorKind
    """What it is."""
    var archive: String
    """The archive's name."""
    var packing: Packing
    """How the archive is packed (for `UNREADABLE`)."""
    var why: String
    """What is wrong (for `UNREADABLE`); empty otherwise."""
    var member: String
    """The member (for `NO_MEMBER`); empty otherwise."""

    def __init__(
        out self, kind: ArchiveErrorKind, archive: String, packing: Packing, why: String, member: String
    ):
        """An error of these facts."""
        self.kind = kind
        self.archive = archive
        self.packing = packing
        self.why = why
        self.member = member

    @staticmethod
    def unreadable(archive: String, packing: Packing, why: String) -> ArchiveError:
        """The archive `archive`, packed as `packing`, cannot be read, for `why`."""
        return ArchiveError(ArchiveErrorKind.UNREADABLE, archive, packing, why, String())

    @staticmethod
    def no_member(archive: String, member: String) -> ArchiveError:
        """The archive `archive` has no `member`, or it is empty."""
        return ArchiveError(ArchiveErrorKind.NO_MEMBER, archive, Packing.Zip, String(), member)

    def text(self) -> String:
        """The Rust crate's text of the error."""
        if self.kind == ArchiveErrorKind.UNREADABLE:
            var name = String("Zip")
            if self.packing == Packing.TarGz:
                name = "TarGz"
            return self.archive + " is not a readable " + name + " archive: " + self.why
        return self.archive + " has no " + self.member + ", or it is empty"

    def write_to(self, mut writer: Some[Writer]):
        """Writes `text()`."""
        writer.write(self.text())


def _num(bytes: List[UInt8], at: Int, n: Int) raises -> Int:
    """The little-endian number of `n` bytes at `at`; a read past the end is a malformed zip."""
    if at + n > len(bytes):
        raise Error("malformed zip")
    var v = 0
    for i in range(n):
        v = (v << 8) | Int(bytes[at + n - 1 - i])
    return v


def _is_end_record(bytes: List[UInt8], at: Int) -> Bool:
    """Whether the end-of-central-directory signature `PK\\x05\\x06` is at `at`."""
    return (
        at + 4 <= len(bytes)
        and bytes[at] == 0x50
        and bytes[at + 1] == 0x4B
        and bytes[at + 2] == 0x05
        and bytes[at + 3] == 0x06
    )


def _named(bytes: List[UInt8], at: Int, member: String) -> Bool:
    """Whether the `len(member)` bytes at `at` are `member`."""
    var want = member.as_bytes()
    for i in range(len(want)):
        if bytes[at + i] != want[i]:
            return False
    return True


def _inflate_raw(packed: Span[UInt8, _], cap: Int) raises -> List[UInt8]:
    """At most `cap` bytes of the raw deflate stream `packed` holds: a longer stream is cut at `cap`, a stream that
    ends before it is whole, and one that is damaged or truncated raises."""
    var inflater = ZlibInflater(ZLIB_WINDOW_BITS_RAW)
    var buf = List[UInt8](length=min(cap, _FIRST_CHUNK), fill=UInt8(0))
    var got = 0
    var used = 0
    var ended = False
    while got < cap and not ended:
        if got == len(buf):
            buf.resize(min(cap, len(buf) * 2), UInt8(0))
        var room = Span(buf)
        var step = inflater.inflate(room[got:], packed[used:])
        used += step.consumed
        got += step.written
        ended = step.ended
        if step.consumed == 0 and step.written == 0 and not ended:
            raise Error("unexpected end of the deflate stream")
    buf.resize(got, UInt8(0))
    return buf^


def _inflate(method: Int, packed: Span[UInt8, _], plain: Int, limit: Int) raises -> List[UInt8]:
    """The member's bytes: stored, or inflated to at most one byte past `min(limit, plain)`; the size must be the one
    the zip lists (cut at the limit)."""
    var out: List[UInt8]
    if method == 0:
        out = List[UInt8](packed)
    elif method == 8:
        out = _inflate_raw(packed, min(limit, plain) + 1)
    else:
        raise Error("compression method " + String(method) + " is not supported")
    if len(out) != min(plain, limit):
        raise Error("member is " + String(len(out)) + " bytes, not the " + String(plain) + " the zip lists")
    return out^


def _zip_member(bytes: List[UInt8], member: String, limit: Int) raises -> Optional[List[UInt8]]:
    """The member named `member` of the zip `bytes`, or none; the reason as an `Error` for a damaged zip."""
    # The end record is the last 22 bytes, or earlier by the length of a comment.
    var last = 0
    if len(bytes) > 22:
        last = len(bytes) - 22
    var first = 0
    if last > 65535:
        first = last - 65535
    var end = -1
    var i = last
    while i >= first:
        if _is_end_record(bytes, i):
            end = i
            break
        i -= 1
    if end < 0:
        raise Error("malformed zip")
    var at = _num(bytes, end + 16, 4)
    for _ in range(_num(bytes, end + 10, 2)):
        if _num(bytes, at, 4) != _CENTRAL:
            raise Error("malformed zip")
        var method = _num(bytes, at + 10, 2)
        var packed = _num(bytes, at + 20, 4)
        var plain = _num(bytes, at + 24, 4)
        var name = _num(bytes, at + 28, 2)
        var extra = _num(bytes, at + 30, 2)
        var comment = _num(bytes, at + 32, 2)
        var local = _num(bytes, at + 42, 4)
        if at + 46 + name > len(bytes):
            raise Error("malformed zip")
        if name == member.byte_length() and _named(bytes, at + 46, member):
            # The local header repeats the name and extra lengths; the data follows them.
            if _num(bytes, local, 4) != _LOCAL:
                raise Error("malformed zip")
            var data = local + 30 + _num(bytes, local + 26, 2) + _num(bytes, local + 28, 2)
            if data + packed > len(bytes):
                raise Error("malformed zip")
            return Optional[List[UInt8]](_inflate(method, Span(bytes)[data : data + packed], plain, limit))
        at += 46 + name + extra + comment
    return None


def gunzip_limited(bytes: List[UInt8], cap: Int) raises -> List[UInt8]:
    """The bytes the gzip stream `bytes` inflates to, at most `cap` of them. Raises the reason (text) for a stream that
    is damaged or truncated, or that inflates to more than `cap` bytes."""
    var inflater = ZlibInflater(ZLIB_WINDOW_BITS_GZIP)
    var buf = List[UInt8](length=min(cap, _FIRST_CHUNK), fill=UInt8(0))
    var got = 0
    var used = 0
    var ended = False
    while not ended:
        if got == len(buf):
            if len(buf) >= cap:
                raise Error("archive is larger than " + String(cap) + " bytes when unpacked")
            buf.resize(min(cap, len(buf) * 2), UInt8(0))
        var room = Span(buf)
        var step = inflater.inflate(room[got:], Span(bytes)[used:])
        used += step.consumed
        got += step.written
        ended = step.ended
        if step.consumed == 0 and step.written == 0 and not ended:
            inflater.finish()
    buf.resize(got, UInt8(0))
    return buf^


def _tar_member(bytes: List[UInt8], member: String, limit: Int) raises -> Optional[List[UInt8]]:
    """The member named `member` (its whole path) of the gzip-compressed tar `bytes`, or none."""
    var reader = TarReader(gunzip_limited(bytes, MAX_TAR_STREAM))
    while True:
        var next: Optional[TarEntry]
        try:
            next = reader.next()
        except e:
            raise Error(String(e))
        if not next:
            return None
        var entry = next.take()
        if entry.path_text() == member:
            if entry.size > limit:
                raise Error("member is larger than " + String(limit) + " bytes")
            return Optional[List[UInt8]](List[UInt8](reader.data(entry)))


def member_with_limit(
    archive: String, packing: Packing, bytes: List[UInt8], wanted: String, limit: Int
) raises ArchiveError -> List[UInt8]:
    """The bytes of the member `wanted` in `bytes`, an archive called `archive` (for errors), a member of at most
    `limit` bytes: a larger one is an error, never a truncated read."""
    var found = Optional[List[UInt8]]()
    try:
        if packing == Packing.Zip:
            found = _zip_member(bytes, wanted, limit)
        else:
            found = _tar_member(bytes, wanted, limit)
    except e:
        raise ArchiveError.unreadable(archive, packing, String(e))
    if found and len(found.value()) > 0:
        return found.take()
    raise ArchiveError.no_member(archive, wanted)


def member(archive: String, packing: Packing, bytes: List[UInt8], wanted: String) raises ArchiveError -> List[UInt8]:
    """The bytes of the member `wanted` in `bytes`, an archive called `archive` (for errors), of at most `MAX_MEMBER`
    bytes."""
    return member_with_limit(archive, packing, bytes, wanted, MAX_MEMBER)
