# =============================================================================
# stream.mojo: the compressed side of a layer: the zstd codec with the limits
# of the bundle format (section 1.1), and the error every stream failure is
# reported as.
#
# The port of crates/js-bundle/src/stream.rs. A layer is exactly one zstd frame
# whose window is at most 8 MiB (the window sets the decoder's memory), with no
# dictionary, and with nothing after the frame (no second frame, no skippable
# frame, no stray byte). The frame header is read and checked here before any
# byte reaches the decoder.
#
# What differs from the Rust crate:
#   - Mojo takes the bytes in memory, so there is no `Read` adapter and no
#     source that fails mid-way; `read_frame_head` is the check `Decoder::new`
#     makes of the head, and `decode_layer` decodes the one frame to its end
#     under a ceiling on the decompressed bytes. The frame's end is found by
#     walking its block headers, so a short blob is `Truncated` and a byte past
#     the frame is `TrailingBytes` before libzstd is asked anything.
#   - The codec is libzstd (komira's `compression`), level 3, where Rust uses
#     ruzstd's fastest level with a content checksum. `compress` writes no
#     content checksum; the compressed digest is therefore not a golden, only
#     the diff id (the digest of the tar) is. Equal input gives equal bytes.
#   - A decompression bomb is stopped by the capacity given to the decoder, so
#     the answer is `Ceiling` and nothing else, without a decode of the whole
#     frame first.
# =============================================================================

from compression.zstd_frame import (
    ZSTD_CONTENTSIZE_ERROR,
    ZSTD_CONTENTSIZE_UNKNOWN,
    ZSTD_DEFAULT_LEVEL,
    ZSTD_ERROR_DST_SIZE_TOO_SMALL,
    zstd_compress_bound,
    zstd_compress_into,
    zstd_decompress_once,
    zstd_frame_content_size,
)

# The largest zstd window a layer may use, in bytes.
comptime MAX_WINDOW_BYTES: UInt64 = 8 << 20

comptime _FRAME_MAGIC: UInt32 = 0xFD2FB528
comptime _SKIPPABLE_MAGIC: UInt32 = 0x184D2A50
comptime _FIXED_HEAD: Int = 5


struct StreamError(Copyable, Equatable, Movable, Writable):
    """Why a stream of a layer cannot be read."""

    # The stream ended before it was complete.
    comptime TRUNCATED: UInt8 = 0
    # The decompressed stream passed its ceiling.
    comptime CEILING: UInt8 = 1
    # The stream starts with a skippable frame.
    comptime SKIPPABLE_FRAME: UInt8 = 2
    # The stream does not start with a zstd frame.
    comptime NOT_ZSTD: UInt8 = 3
    # The frame names a dictionary.
    comptime DICTIONARY: UInt8 = 4
    # The frame's window is over the limit.
    comptime WINDOW: UInt8 = 5
    # Bytes follow the one frame.
    comptime TRAILING_BYTES: UInt8 = 6
    # The source could not be read.
    comptime READ: UInt8 = 7
    # The frame is malformed.
    comptime CORRUPT: UInt8 = 8

    var kind: UInt8
    """Which failure."""
    var max: UInt64
    """`CEILING`, `WINDOW`: the limit, in bytes."""
    var size: UInt64
    """`WINDOW`: the window the frame asks for, in bytes."""
    var text: String
    """`READ`, `CORRUPT`: what went wrong."""

    def __init__(out self, kind: UInt8, max: UInt64 = 0, size: UInt64 = 0, text: String = ""):
        self.kind = kind
        self.max = max
        self.size = size
        self.text = text

    @staticmethod
    def truncated() -> Self:
        """The stream ended before it was complete."""
        return Self(Self.TRUNCATED)

    @staticmethod
    def ceiling(max: UInt64) -> Self:
        """The decompressed stream passed its ceiling of `max` bytes."""
        return Self(Self.CEILING, max=max)

    @staticmethod
    def skippable_frame() -> Self:
        """The stream starts with a skippable frame."""
        return Self(Self.SKIPPABLE_FRAME)

    @staticmethod
    def not_zstd() -> Self:
        """The stream does not start with a zstd frame."""
        return Self(Self.NOT_ZSTD)

    @staticmethod
    def dictionary() -> Self:
        """The frame names a dictionary."""
        return Self(Self.DICTIONARY)

    @staticmethod
    def window(size: UInt64, max: UInt64) -> Self:
        """The frame's window of `size` bytes is over the limit `max`."""
        return Self(Self.WINDOW, max=max, size=size)

    @staticmethod
    def trailing_bytes() -> Self:
        """Bytes follow the one frame."""
        return Self(Self.TRAILING_BYTES)

    @staticmethod
    def read(why: String) -> Self:
        """The source could not be read."""
        return Self(Self.READ, text=why)

    @staticmethod
    def corrupt(why: String) -> Self:
        """The frame is malformed."""
        return Self(Self.CORRUPT, text=why)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.max == other.max
            and self.size == other.size
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.TRUNCATED:
            writer.write("the stream ended early")
        elif k == Self.CEILING:
            writer.write("the decompressed stream passed its ceiling of ", self.max, " bytes")
        elif k == Self.SKIPPABLE_FRAME:
            writer.write("the stream has a skippable zstd frame")
        elif k == Self.NOT_ZSTD:
            writer.write("the stream is not a zstd frame")
        elif k == Self.DICTIONARY:
            writer.write("the zstd frame names a dictionary")
        elif k == Self.WINDOW:
            writer.write("the zstd window of ", self.size, " bytes is over the limit of ", self.max)
        elif k == Self.TRAILING_BYTES:
            writer.write("bytes follow the zstd frame")
        elif k == Self.READ:
            writer.write("reading the source: ", self.text)
        else:
            writer.write("malformed zstd: ", self.text)


@fieldwise_init
struct FrameHead(Copyable, Equatable, Movable):
    """What the head of a zstd frame says, once it has passed the checks."""

    var window_bytes: UInt64
    """The window the frame asks for, in bytes."""
    var head_bytes: Int
    """The bytes of the head: magic, descriptor, window byte, content size."""
    var checksum: Bool
    """Whether the frame ends with a four-byte content checksum."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.window_bytes == other.window_bytes
            and self.head_bytes == other.head_bytes
            and self.checksum == other.checksum
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _size_field_bytes(flag: Int, single: Bool) -> Int:
    """The bytes of the content size field, by its two-bit flag; flag 0 means
    one byte in a single-segment frame and none in any other."""
    if flag == 0:
        return 1 if single else 0
    if flag == 1:
        return 2
    if flag == 2:
        return 4
    return 8


def read_frame_head(bytes: Span[UInt8, _]) raises StreamError -> FrameHead:
    """Reads and checks the frame header at the start of `bytes`: a zstd frame
    (not a skippable one), no dictionary, no reserved bit, a window of at most
    `MAX_WINDOW_BYTES`. Raises `Truncated` when the head is not all there."""
    if len(bytes) < _FIXED_HEAD:
        raise StreamError.truncated()
    var magic = (
        UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
    )
    if (magic & 0xFFFFFFF0) == _SKIPPABLE_MAGIC:
        raise StreamError.skippable_frame()
    if magic != _FRAME_MAGIC:
        raise StreamError.not_zstd()
    var descriptor = bytes[4]
    if (descriptor & 0x03) != 0:
        raise StreamError.dictionary()
    if (descriptor & 0x08) != 0:
        raise StreamError.corrupt("a reserved bit is set")
    var single = (descriptor & 0x20) != 0
    var flag = Int(descriptor >> 6)
    var window_len = 0 if single else 1
    var size_len = _size_field_bytes(flag, single)
    var total = _FIXED_HEAD + window_len + size_len
    if len(bytes) < total:
        raise StreamError.truncated()
    var content_size = UInt64(0)
    for i in range(size_len):
        content_size |= UInt64(bytes[_FIXED_HEAD + window_len + i]) << UInt64(8 * i)
    if flag == 1:
        content_size += 256
    var window = content_size
    if not single:
        var window_byte = UInt64(bytes[_FIXED_HEAD])
        var base = UInt64(1) << (10 + (window_byte >> 3))
        window = base + (base >> 3) * (window_byte & 7)
    if window > MAX_WINDOW_BYTES:
        raise StreamError.window(window, MAX_WINDOW_BYTES)
    return FrameHead(window, total, (descriptor & 0x04) != 0)


def _frame_end(bytes: Span[UInt8, _], head: FrameHead) raises StreamError -> Int:
    """The offset one past the last byte of the frame: walks the block
    headers. `Truncated` when the blob ends inside the frame, `Corrupt` for a
    block of the reserved type."""
    var at = head.head_bytes
    while True:
        if at + 3 > len(bytes):
            raise StreamError.truncated()
        var header = UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8) | (UInt32(bytes[at + 2]) << 16)
        var last = (header & 1) != 0
        var block_type = (header >> 1) & 3
        var size = Int(header >> 3)
        at += 3
        if block_type == 3:
            raise StreamError.corrupt("a block has the reserved type")
        if block_type == 1:
            at += 1
        else:
            at += size
        if at > len(bytes):
            raise StreamError.truncated()
        if last:
            break
    if head.checksum:
        at += 4
        if at > len(bytes):
            raise StreamError.truncated()
    return at


def decode_layer(blob: Span[UInt8, _], ceiling: UInt64) raises StreamError -> List[UInt8]:
    """Decodes the one zstd frame of `blob` under the limits of a layer: the
    head is checked (`read_frame_head`), nothing may follow the frame, and the
    decompressed bytes may be at most `ceiling` (`Ceiling` otherwise)."""
    var head = read_frame_head(blob)
    var end = _frame_end(blob, head)
    if end != len(blob):
        raise StreamError.trailing_bytes()
    var limit = ceiling + 1 if ceiling < UInt64(0x7FFFFFFFFFFFFFFE) else ceiling
    var claim = UInt64(0)
    var failure = String("")
    var failed = False
    try:
        claim = zstd_frame_content_size(blob)
    except e:
        failed = True
        failure = String(e)
    if failed:
        raise StreamError.corrupt(failure)
    var capacity = UInt64(len(blob)) * 4
    if claim != ZSTD_CONTENTSIZE_UNKNOWN and claim != ZSTD_CONTENTSIZE_ERROR:
        capacity = claim
    if capacity > limit:
        capacity = limit
    if capacity < 64:
        capacity = 64
    if capacity > limit:
        capacity = limit
    while True:
        var out = List[UInt8](length=Int(capacity), fill=0)
        var written = 0
        var code = 0
        try:
            var outcome = zstd_decompress_once(Span(out), blob)
            written = outcome.written
            code = outcome.error_code
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise StreamError.corrupt(failure)
        if code == 0:
            if UInt64(written) > ceiling:
                raise StreamError.ceiling(ceiling)
            out.resize(written, UInt8(0))
            return out^
        if code != ZSTD_ERROR_DST_SIZE_TOO_SMALL:
            raise StreamError.corrupt(String("zstd error ", code))
        if capacity >= limit:
            raise StreamError.ceiling(ceiling)
        capacity = capacity * 2
        if capacity > limit:
            capacity = limit


def compress(tar: Span[UInt8, _]) raises -> List[UInt8]:
    """Compresses `tar` into the one frame a layer is: fixed level, no
    dictionary, and no field that depends on the host or the time, so equal
    input gives equal bytes."""
    var out = List[UInt8](length=zstd_compress_bound(len(tar)), fill=0)
    var written = zstd_compress_into(Span(out), tar, ZSTD_DEFAULT_LEVEL)
    out.resize(written, UInt8(0))
    return out^
