# =============================================================================
# record.mojo: the varint record format the stored forms of this package share.
#
# The port of `Writer` and `Reader` of `crates/js-sizing/src/stored.rs`, named
# `RecordWriter` and `RecordReader` because `Writer` is a trait of Mojo's own.
#
# A record is a version byte and then its fields in order: an integer is an
# unsigned LEB128 varint written in its shortest form, a flag is one byte, a
# text is its length and its UTF-8 bytes, a list is its length and its items.
# The same value always writes the same bytes. A stored form decodes only when
# it is exactly the bytes its value encodes to (`same_bytes` of the re-encoded
# value and the input), so another version, a record cut short or followed by
# more bytes, an integer not in its shortest form or past its type, a flag
# other than 0 or 1, and a text over `MAX_TEXT` bytes or not UTF-8 all decode
# to nothing.
#
# What the port does differently from Rust:
#
#   - A `RecordReader` does not answer each read with an `Option`. A read that
#     cannot be made (the record is cut short, an integer does not fit or a
#     text is not UTF-8) clears `RecordReader.ok()`, and it and every later read
#     answer 0, false or the empty text, so a decoder reads all its fields and
#     asks `ok()` once. A read always ends, so a decoder is bounded by its
#     record and by the lists it asks `list_len` of.
#   - A `RecordReader` holds a copy of the bytes it reads, with its position.
# =============================================================================

# The longest text a stored key holds: an instance's or a platform's name.
comptime MAX_TEXT: Int = 4096


struct RecordWriter(Movable):
    """The bytes of a record being written."""

    var bytes: List[UInt8]
    """The record so far: its version byte and the fields written."""

    def __init__(out self, version: UInt8):
        """A record that begins with `version`."""
        self.bytes = List[UInt8]()
        self.bytes.append(version)

    def varint(mut self, value: UInt64):
        """`value` as an unsigned LEB128 varint: seven bits a byte, the lowest
        first, each byte but the last with its top bit set."""
        var rest = value
        while rest >= 0x80:
            self.bytes.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        self.bytes.append(UInt8(rest))

    def list_len(mut self, length: Int):
        """A list's length."""
        self.varint(UInt64(length))

    def flag(mut self, value: Bool):
        """`value` as one byte, 1 or 0."""
        if value:
            self.bytes.append(1)
        else:
            self.bytes.append(0)

    def text(mut self, text: String):
        """`text` as its length and its UTF-8 bytes."""
        self.list_len(text.byte_length())
        self.bytes.extend(Span(text.as_bytes()))


struct RecordReader(Movable):
    """The bytes of a record not read yet. A failed read clears `ok`."""

    var _bytes: List[UInt8]
    var _at: Int
    var _ok: Bool

    def __init__(out self, bytes: List[UInt8], at: Int):
        """A reader of `bytes` from position `at` (1, past the version byte,
        for a stored form)."""
        self._bytes = bytes.copy()
        self._at = at
        self._ok = True

    def ok(self) -> Bool:
        """Whether every read so far could be made."""
        return self._ok

    def refuse(mut self):
        """Marks the record unreadable (a list longer than a value keeps, a
        value no encoding makes)."""
        self._ok = False

    def byte(mut self) -> UInt8:
        """The next byte; 0, and not `ok`, at the end."""
        if not self._ok or self._at >= len(self._bytes):
            self._ok = False
            return 0
        var byte = self._bytes[self._at]
        self._at += 1
        return byte

    def varint(mut self) -> UInt64:
        """The next unsigned LEB128 varint, of at most ten bytes; 0, and not
        `ok`, at the end, or when ten bytes all carry on. Bits past 64 are
        dropped, so the value does not encode back to them."""
        var value = UInt64(0)
        var shift = 0
        while shift < 64:
            var byte = self.byte()
            if not self._ok:
                return 0
            value |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte & 0x80 == 0:
                return value
            shift += 7
        self._ok = False
        return 0

    def u32(mut self) -> UInt32:
        """The next varint as a `UInt32`; 0, and not `ok`, past `UInt32` max."""
        var value = self.varint()
        if value > 4294967295:
            self._ok = False
            return 0
        return UInt32(value)

    def u8(mut self) -> UInt8:
        """The next varint as a `UInt8`; 0, and not `ok`, past 255."""
        var value = self.varint()
        if value > 255:
            self._ok = False
            return 0
        return UInt8(value)

    def list_len(mut self, most: Int) -> Int:
        """The next list's length; 0, and not `ok`, past `most`."""
        var value = self.varint()
        if value > UInt64(most):
            self._ok = False
            return 0
        return Int(value)

    def flag(mut self) -> Bool:
        """The next flag: any byte but 0 reads as set, and encodes back as 1
        only."""
        return self.byte() != 0

    def text(mut self) -> String:
        """The next text, of at most `MAX_TEXT` bytes of UTF-8; the empty
        text, and not `ok`, otherwise."""
        var length = self.list_len(MAX_TEXT)
        if not self._ok:
            return String()
        if length > len(self._bytes) - self._at:
            self._ok = False
            return String()
        var text = List[UInt8]()
        for i in range(length):
            text.append(self._bytes[self._at + i])
        self._at += length
        if not is_utf8(text):
            self._ok = False
            return String()
        return String(unsafe_from_utf8=Span(text))


def is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8: no overlong form, no surrogate,
    nothing past U+10FFFF and no sequence cut short."""
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = bytes[i]
        var extra: Int
        var low = UInt8(0x80)
        var high = UInt8(0xBF)
        if lead < 0x80:
            i += 1
            continue
        elif lead >= 0xC2 and lead <= 0xDF:
            extra = 1
        elif lead >= 0xE0 and lead <= 0xEF:
            extra = 2
            if lead == 0xE0:
                low = 0xA0
            elif lead == 0xED:
                high = 0x9F
        elif lead >= 0xF0 and lead <= 0xF4:
            extra = 3
            if lead == 0xF0:
                low = 0x90
            elif lead == 0xF4:
                high = 0x8F
        else:
            return False
        if i + extra >= n:
            return False
        var second = bytes[i + 1]
        if second < low or second > high:
            return False
        for k in range(2, extra + 1):
            var cont = bytes[i + k]
            if cont < 0x80 or cont > 0xBF:
                return False
        i += extra + 1
    return True


def same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    """Whether two byte lists are the same bytes."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True
