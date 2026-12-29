# =============================================================================
# _varint.mojo: the unsigned varint of the stored rows of this package, and
# the reader of a row's bytes. Internal to the package (its name starts with
# an underscore); the root re-exports nothing of it.
#
# The port of `put_varint` and of the `Reader` of crates/js-usage/src/codec.rs
# (the reader of crates/js-usage/src/history/row.rs reads the same varint). A
# varint is little-endian base 128, 7 bits a byte, the high bit set on all but
# the last byte; `put_varint` writes the shortest form, and the reader accepts
# any form of at most ten bytes whose tenth byte carries only the top bit of a
# `UInt64`.
#
# This is not `js_sizing`'s `RecordReader.varint`, which drops the bits past the
# 64th: here a tenth byte above 1, and ten bytes that all carry on, are `RANGE`.
#
# Differences from the Rust code: a reader does not return a `Result`. It keeps
# the first failure in `fault` (`TRUNCATED` or `RANGE`, 0 while every read has
# been made) and answers 0 from every read after it; the caller checks `fault`
# where Rust has a `?`.
# =============================================================================


def put_varint(mut out: List[UInt8], value: UInt64):
    """Appends `value` as a varint, in its shortest form."""
    var v = value
    while True:
        var low = UInt8(v & 0x7F)
        v >>= 7
        if v == 0:
            out.append(low)
            return
        out.append(low | 0x80)


# The reader has made every read so far.
comptime READ_OK: UInt8 = 0
# A read ran past the end of the bytes.
comptime READ_TRUNCATED: UInt8 = 1
# A varint does not fit a `UInt64`.
comptime READ_RANGE: UInt8 = 2


struct ByteReader(Copyable, Movable):
    """The bytes of a row and the place the next read starts at."""

    # The bytes being read.
    var bytes: List[UInt8]
    # The index of the next byte.
    var at: Int
    # The first failure: `READ_OK`, `READ_TRUNCATED` or `READ_RANGE`.
    var fault: UInt8

    def __init__(out self, var bytes: List[UInt8]):
        """A reader at the start of `bytes`."""
        self.bytes = bytes^
        self.at = 0
        self.fault = READ_OK

    def left(self) -> Int:
        """How many bytes are not read yet."""
        return len(self.bytes) - self.at

    def byte(mut self) -> UInt8:
        """The next byte; 0, and `READ_TRUNCATED`, at the end."""
        if self.fault != READ_OK:
            return 0
        if self.at >= len(self.bytes):
            self.fault = READ_TRUNCATED
            return 0
        var b = self.bytes[self.at]
        self.at += 1
        return b

    def varint(mut self) -> UInt64:
        """The next varint; 0, and `READ_TRUNCATED` when the bytes end inside
        it, or `READ_RANGE` when it does not fit a `UInt64`."""
        var value = UInt64(0)
        for i in range(10):
            var b = self.byte()
            if self.fault != READ_OK:
                return 0
            var low = UInt64(b & 0x7F)
            # The tenth byte carries only the top bit of a `UInt64`.
            if i == 9 and low > 1:
                self.fault = READ_RANGE
                return 0
            value |= low << UInt64(7 * i)
            if b & 0x80 == 0:
                return value
        self.fault = READ_RANGE
        return 0
