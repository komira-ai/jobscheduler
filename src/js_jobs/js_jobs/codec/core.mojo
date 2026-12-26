# =============================================================================
# core.mojo: the frame of a row and the readers and writers of its values.
#
# The port of the frame of crates/js-jobs/src/codec.rs: `FORMAT`, `Carried`,
# the private `Writer` and `Fields`, and the value readers (`u64_of`, `time_of`,
# `items_of`, `text_map_of`, ...). The job and allocation rows built on it are
# in `job_row.mojo` and `alloc_row.mojo`.
#
# A row is a format byte (`FORMAT`) and then fields, each a tag (two bytes,
# big-endian), a length (four bytes, big-endian) and that many bytes of value.
# Fields are written in tag order, so one record always has one encoding. An
# integer is big-endian of its width, a time is whole seconds (`u64`) and the
# nanoseconds within the second (`u32`), text is UTF-8, a list is its items each
# as `len:u32` and the bytes, a map is a list of its keys and values in turn in
# key order, and a marker is a field with an empty value.
#
# Differences from the Rust code:
# - `Writer` and `Fields` are public (the row modules of this package build on
#   them); Rust has them private to `codec`. The Rust closure arguments of
#   `Fields::opt` and `Fields::need` become one typed method per value type
#   (`opt_u64`, `need_text`, ...), and the readers (`u64_of`, ...) are public
#   functions for the row modules that read a value of their own type.
# - A `StoreTime` holds nanoseconds in a `UInt64`, Rust's time a `Duration`. A
#   time is written as `ns // 1e9` seconds and `ns % 1e9` nanoseconds. A time
#   field whose nanoseconds are 1e9 or more, or whose seconds and nanoseconds
#   are more than a `UInt64` of nanoseconds, reads as `BadValue` (Rust could
#   hold the larger times; no row Rust writes holds one).
# - Rust's maps are `OrderedMap`s (`js_jobs._ordered`). `Carried` and `Writer`
#   keep their fields in an `OrderedMap[UInt16, List[UInt8]]`. As in Rust, a
#   list item longer than 4 GiB has its length cut to 32 bits, and its field
#   is then refused by `Writer.finish_as` (`TooLarge`).
# - `Fields.parse` takes the newest format byte it accepts; Rust has `of`
#   (`FORMAT`) and `of_job` (the format of a job without an image).
# =============================================================================

from js_state import StoreTime

from .._ordered import OrderedMap
from .._utf8 import text_of as utf8_text_of
from ..error import JobStoreError
from .error import DecodeError

# The format byte of the rows this build writes.
comptime FORMAT: UInt8 = 1

# Nanoseconds in a second: a time's nanoseconds are fewer.
comptime NANOS_PER_SEC: UInt64 = 1_000_000_000

# The most a field's value may hold, in bytes (a `u32` length).
comptime MAX_FIELD_LEN: Int = 4_294_967_295


# ---- byte helpers ----------------------------------------------------------


def push_be(mut out: List[UInt8], value: UInt64, width: Int):
    """Appends the low `width` bytes of `value` to `out`, most significant
    first."""
    var i = width - 1
    while i >= 0:
        out.append(UInt8((value >> UInt64(i * 8)) & 0xFF))
        i -= 1


def be_u8(value: UInt8) -> List[UInt8]:
    """The one byte of `value`."""
    var out = List[UInt8]()
    out.append(value)
    return out^


def be_u16(value: UInt16) -> List[UInt8]:
    """The two big-endian bytes of `value`."""
    var out = List[UInt8]()
    push_be(out, UInt64(value), 2)
    return out^


def be_u32(value: UInt32) -> List[UInt8]:
    """The four big-endian bytes of `value`."""
    var out = List[UInt8]()
    push_be(out, UInt64(value), 4)
    return out^


def be_u64(value: UInt64) -> List[UInt8]:
    """The eight big-endian bytes of `value`."""
    var out = List[UInt8]()
    push_be(out, value, 8)
    return out^


def be_i32(value: Int32) -> List[UInt8]:
    """The four big-endian two's complement bytes of `value`."""
    var wide = Int64(value)
    if wide < 0:
        wide += 0x1_0000_0000
    var out = List[UInt8]()
    push_be(out, UInt64(wide), 4)
    return out^


def be_i64(value: Int64) -> List[UInt8]:
    """The eight big-endian two's complement bytes of `value`."""
    var bits: UInt64
    if value < 0:
        bits = UInt64(value - Int64.MIN) + UInt64(0x8000_0000_0000_0000)
    else:
        bits = UInt64(value)
    var out = List[UInt8]()
    push_be(out, bits, 8)
    return out^


def text_bytes(value: String) -> List[UInt8]:
    """The UTF-8 bytes of `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def time_bytes(at: StoreTime) -> List[UInt8]:
    """A time as a row holds it: the seconds as a `u64` and the nanoseconds
    within the second as a `u32` (12 bytes)."""
    var out = List[UInt8]()
    push_be(out, at.ns // NANOS_PER_SEC, 8)
    push_be(out, at.ns % NANOS_PER_SEC, 4)
    return out^


def list_value(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value: each item as `len:u32` and its bytes."""
    var out = List[UInt8]()
    for i in range(len(items)):
        push_be(out, UInt64(len(items[i])) & 0xFFFF_FFFF, 4)
        out.extend(Span(items[i]))
    return out^


def texts_value(items: List[String]) -> List[UInt8]:
    """A list value of the UTF-8 bytes of `items`."""
    var parts = List[List[UInt8]]()
    for i in range(len(items)):
        parts.append(text_bytes(items[i]))
    return list_value(parts)


def text_map_value(pairs: OrderedMap[String, String]) -> List[UInt8]:
    """A map value of text to text: the keys and values in turn, in key
    order."""
    var parts = List[List[UInt8]]()
    for i in range(len(pairs)):
        parts.append(text_bytes(pairs.key_at(i)))
        parts.append(text_bytes(pairs.value_at(i)))
    return list_value(parts)


def bytes_map_value(pairs: OrderedMap[String, List[UInt8]]) -> List[UInt8]:
    """A map value of text to bytes: the keys and values in turn, in key
    order."""
    var parts = List[List[UInt8]]()
    for i in range(len(pairs)):
        parts.append(text_bytes(pairs.key_at(i)))
        parts.append(pairs.value_at(i).copy())
    return list_value(parts)


# ---- reading values --------------------------------------------------------


def _unsigned_of(tag: UInt16, value: List[UInt8], width: Int) raises DecodeError -> UInt64:
    if len(value) != width:
        raise DecodeError.bad_length(tag)
    var out = UInt64(0)
    for i in range(width):
        out = (out << 8) | UInt64(value[i])
    return out


def byte_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> UInt8:
    """The one byte of `value`. `BadLength` when it is not one byte."""
    return UInt8(_unsigned_of(tag, value, 1))


def u16_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> UInt16:
    """The big-endian `u16` of `value`. `BadLength` unless it is 2 bytes."""
    return UInt16(_unsigned_of(tag, value, 2))


def u32_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> UInt32:
    """The big-endian `u32` of `value`. `BadLength` unless it is 4 bytes."""
    return UInt32(_unsigned_of(tag, value, 4))


def u64_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> UInt64:
    """The big-endian `u64` of `value`. `BadLength` unless it is 8 bytes."""
    return _unsigned_of(tag, value, 8)


def i32_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> Int32:
    """The big-endian two's complement `i32` of `value`. `BadLength` unless it
    is 4 bytes."""
    var bits = Int64(_unsigned_of(tag, value, 4))
    if bits >= 0x8000_0000:
        bits -= 0x1_0000_0000
    return Int32(bits)


def i64_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> Int64:
    """The big-endian two's complement `i64` of `value`. `BadLength` unless it
    is 8 bytes."""
    var bits = _unsigned_of(tag, value, 8)
    if bits >= UInt64(0x8000_0000_0000_0000):
        return Int64(bits - UInt64(0x8000_0000_0000_0000)) + Int64.MIN
    return Int64(bits)


def bool_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> Bool:
    """The byte 0 or 1 of `value` as a `Bool`. `BadLength` unless it is one
    byte, `BadValue` for any other byte."""
    var byte = byte_of(tag, value)
    if byte == 0:
        return False
    if byte == 1:
        return True
    raise DecodeError.bad_value(tag)


def time_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> StoreTime:
    """The time of `value`: seconds (`u64`) and nanoseconds (`u32`).
    `BadLength` unless it is 12 bytes; `BadValue` when the nanoseconds are a
    whole second or more, or the time is more nanoseconds than a `UInt64`
    holds."""
    if len(value) != 12:
        raise DecodeError.bad_length(tag)
    var secs = UInt64(0)
    for i in range(8):
        secs = (secs << 8) | UInt64(value[i])
    var nanos = UInt64(0)
    for i in range(8, 12):
        nanos = (nanos << 8) | UInt64(value[i])
    if nanos >= NANOS_PER_SEC:
        raise DecodeError.bad_value(tag)
    if secs > UInt64.MAX // NANOS_PER_SEC:
        raise DecodeError.bad_value(tag)
    var whole = secs * NANOS_PER_SEC
    if nanos > UInt64.MAX - whole:
        raise DecodeError.bad_value(tag)
    return StoreTime(whole + nanos)


def text_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> String:
    """The text of `value`. `NotUtf8` when it is not UTF-8."""
    var text = utf8_text_of(value)
    if not text:
        raise DecodeError.not_utf8(tag)
    return text.take()


struct BytePair(Copyable, Movable):
    """One key and value of a map value, as bytes."""

    # The key's bytes.
    var key: List[UInt8]
    # The value's bytes.
    var value: List[UInt8]

    def __init__(out self, var key: List[UInt8], var value: List[UInt8]):
        self.key = key^
        self.value = value^


def items_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> List[List[UInt8]]:
    """The items of a list value. `BadValue` when an item runs past the end
    or one to three bytes are left over."""
    var items = List[List[UInt8]]()
    var pos = 0
    var n = len(value)
    while n - pos >= 4:
        var length = Int(_unsigned_of(tag, List[UInt8](value[pos : pos + 4]), 4))
        pos += 4
        if n - pos < length:
            raise DecodeError.bad_value(tag)
        items.append(List[UInt8](value[pos : pos + length]))
        pos += length
    if pos != n:
        raise DecodeError.bad_value(tag)
    return items^


def pairs_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> List[BytePair]:
    """The keys and values of a map value. `BadValue` when the list is
    malformed or holds an odd number of items."""
    var items = items_of(tag, value)
    if len(items) % 2 != 0:
        raise DecodeError.bad_value(tag)
    var pairs = List[BytePair]()
    var i = 0
    while i < len(items):
        pairs.append(BytePair(items[i].copy(), items[i + 1].copy()))
        i += 2
    return pairs^


def texts_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> List[String]:
    """The items of a list value, each as text. `BadValue` for a malformed
    list, `NotUtf8` for an item that is not UTF-8."""
    var items = items_of(tag, value)
    var out = List[String]()
    for i in range(len(items)):
        out.append(text_of(tag, items[i]))
    return out^


def text_map_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedMap[String, String]:
    """A map value of text to text. `BadValue` for a malformed map or a key
    written twice, `NotUtf8` for a key or value that is not UTF-8 (the first in
    key then value order)."""
    var pairs = pairs_of(tag, value)
    var out = OrderedMap[String, String]()
    for i in range(len(pairs)):
        var key = text_of(tag, pairs[i].key)
        var val = text_of(tag, pairs[i].value)
        _ = out.insert(key^, val^)
    if len(out) != len(pairs):
        raise DecodeError.bad_value(tag)
    return out^


def bytes_map_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedMap[String, List[UInt8]]:
    """A map value of text to bytes. `BadValue` for a malformed map or a key
    written twice, `NotUtf8` for a key that is not UTF-8."""
    var pairs = pairs_of(tag, value)
    var out = OrderedMap[String, List[UInt8]]()
    for i in range(len(pairs)):
        var key = text_of(tag, pairs[i].key)
        _ = out.insert(key^, pairs[i].value.copy())
    if len(out) != len(pairs):
        raise DecodeError.bad_value(tag)
    return out^


def u16s_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> List[UInt16]:
    """The two-byte big-endian values of `value`. `BadLength` unless its length
    is a multiple of 2."""
    if len(value) % 2 != 0:
        raise DecodeError.bad_length(tag)
    var out = List[UInt16]()
    var i = 0
    while i < len(value):
        out.append((UInt16(value[i]) << 8) | UInt16(value[i + 1]))
        i += 2
    return out^


def host_ports_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> List[UInt16]:
    """The host ports of an allocation row: 2 bytes each, each above the one
    before it (so none is zero and none repeats). `BadLength` unless its length
    is a multiple of 2, then `BadValue` when they do not ascend from above 0."""
    var ports = u16s_of(tag, value)
    var before = UInt16(0)
    for i in range(len(ports)):
        if ports[i] <= before:
            raise DecodeError.bad_value(tag)
        before = ports[i]
    return ports^


# ---- the unknown fields of a row -------------------------------------------


struct Carried(Copyable, Movable, Equatable, Sized):
    """The fields of a row this build does not know, by tag, as the row held
    them. A record keeps them and the next write of its row carries them
    forward."""

    # The fields by tag.
    var fields: OrderedMap[UInt16, List[UInt8]]

    def __init__(out self):
        self.fields = OrderedMap[UInt16, List[UInt8]]()

    def __len__(self) -> Int:
        return len(self.fields)

    def is_empty(self) -> Bool:
        """Whether no field is carried."""
        return len(self.fields) == 0

    def get(self, tag: UInt16) -> Optional[List[UInt8]]:
        """The value carried under `tag`, if any."""
        return self.fields.get(tag)

    def insert(mut self, tag: UInt16, var value: List[UInt8]):
        """Carries `value` under `tag`, in place of one already carried."""
        _ = self.fields.insert(tag, value^)

    def __eq__(self, other: Self) -> Bool:
        if len(self.fields) != len(other.fields):
            return False
        for i in range(len(self.fields)):
            if self.fields.key_at(i) != other.fields.key_at(i):
                return False
            if self.fields.value_at(i) != other.fields.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# ---- writing ---------------------------------------------------------------


struct Writer(Copyable, Movable):
    """The fields of a row being written, by tag: a `put` of a tag already put
    replaces it."""

    # The fields by tag.
    var fields: OrderedMap[UInt16, List[UInt8]]

    def __init__(out self):
        self.fields = OrderedMap[UInt16, List[UInt8]]()

    def put(mut self, tag: UInt16, var value: List[UInt8]):
        """Puts the raw bytes `value` under `tag`."""
        _ = self.fields.insert(tag, value^)

    def put_raw(mut self, tag: UInt16, value: List[UInt8]):
        """Puts a copy of the raw bytes `value` under `tag`."""
        self.put(tag, value.copy())

    def put_opt(mut self, tag: UInt16, value: Optional[List[UInt8]]):
        """Puts `value` under `tag` when it is present."""
        if value:
            self.put(tag, value.value().copy())

    def put_marker(mut self, tag: UInt16):
        """Puts the marker `tag`: a field with an empty value."""
        self.put(tag, List[UInt8]())

    def put_u8(mut self, tag: UInt16, value: UInt8):
        """Puts the one byte `value`."""
        self.put(tag, be_u8(value))

    def put_u16(mut self, tag: UInt16, value: UInt16):
        """Puts `value` as 2 big-endian bytes."""
        self.put(tag, be_u16(value))

    def put_u32(mut self, tag: UInt16, value: UInt32):
        """Puts `value` as 4 big-endian bytes."""
        self.put(tag, be_u32(value))

    def put_u64(mut self, tag: UInt16, value: UInt64):
        """Puts `value` as 8 big-endian bytes."""
        self.put(tag, be_u64(value))

    def put_i32(mut self, tag: UInt16, value: Int32):
        """Puts `value` as 4 big-endian two's complement bytes."""
        self.put(tag, be_i32(value))

    def put_i64(mut self, tag: UInt16, value: Int64):
        """Puts `value` as 8 big-endian two's complement bytes."""
        self.put(tag, be_i64(value))

    def put_bool(mut self, tag: UInt16, value: Bool):
        """Puts `value` as the byte 0 or 1."""
        self.put(tag, be_u8(UInt8(1) if value else UInt8(0)))

    def put_text(mut self, tag: UInt16, value: String):
        """Puts the UTF-8 bytes of `value`."""
        self.put(tag, text_bytes(value))

    def put_time(mut self, tag: UInt16, value: StoreTime):
        """Puts `value` as seconds (`u64`) and nanoseconds (`u32`)."""
        self.put(tag, time_bytes(value))

    def put_texts(mut self, tag: UInt16, items: List[String]):
        """Puts `items` as a list value (empty when `items` is empty)."""
        self.put(tag, texts_value(items))

    def put_list(mut self, tag: UInt16, items: List[List[UInt8]]):
        """Puts `items` as a list value."""
        self.put(tag, list_value(items))

    def put_map(mut self, tag: UInt16, pairs: OrderedMap[String, String]):
        """Puts `pairs` as a map value of text to text."""
        self.put(tag, text_map_value(pairs))

    def put_bytes_map(
        mut self, tag: UInt16, pairs: OrderedMap[String, List[UInt8]]
    ):
        """Puts `pairs` as a map value of text to bytes."""
        self.put(tag, bytes_map_value(pairs))

    def put_u16s(mut self, tag: UInt16, values: List[UInt16]):
        """Puts `values` as 2 big-endian bytes each, in the order given."""
        var out = List[UInt8]()
        for i in range(len(values)):
            push_be(out, UInt64(values[i]), 2)
        self.put(tag, out^)

    def put_opt_u8(mut self, tag: UInt16, value: Optional[UInt8]):
        """Puts `value` when it is present."""
        if value:
            self.put_u8(tag, value.value())

    def put_opt_u64(mut self, tag: UInt16, value: Optional[UInt64]):
        """Puts `value` when it is present."""
        if value:
            self.put_u64(tag, value.value())

    def put_opt_text(mut self, tag: UInt16, value: Optional[String]):
        """Puts `value` when it is present."""
        if value:
            self.put_text(tag, value.value())

    def put_opt_time(mut self, tag: UInt16, value: Optional[StoreTime]):
        """Puts `value` when it is present."""
        if value:
            self.put_time(tag, value.value())

    def finish(self, carried: Carried) raises JobStoreError -> List[UInt8]:
        """The row of format `FORMAT`: `finish_as`."""
        return self.finish_as(FORMAT, carried)

    def finish_as(
        self, format: UInt8, carried: Carried
    ) raises JobStoreError -> List[UInt8]:
        """The row: the format byte `format`, then the fields and `carried`,
        in tag order, a field put here winning over a carried one of the same
        tag. `TooLarge` when a value is over 4 GiB."""
        var merged = carried.fields.copy()
        for i in range(len(self.fields)):
            _ = merged.insert(self.fields.key_at(i), self.fields.value_at(i))
        var out = List[UInt8]()
        out.append(format)
        for i in range(len(merged)):
            var tag = merged.key_at(i)
            var value = merged.value_at(i)
            if len(value) > MAX_FIELD_LEN:
                raise JobStoreError.too_large(tag)
            push_be(out, UInt64(tag), 2)
            push_be(out, UInt64(len(value)), 4)
            out.extend(Span(value))
        return out^


# ---- reading ---------------------------------------------------------------


struct Fields(Copyable, Movable, Sized):
    """The fields of a row being read, and its format byte. A typed read
    (`opt_*`, `need_*`, `has`, `take_raw`) removes the tag it reads; what is
    left after the known tags are taken is `carried()`."""

    # The fields not yet read, by tag.
    var fields: OrderedMap[UInt16, List[UInt8]]
    # The row's format byte.
    var format: UInt8

    def __init__(out self, format: UInt8):
        self.fields = OrderedMap[UInt16, List[UInt8]]()
        self.format = format

    @staticmethod
    def parse(row: List[UInt8], newest: UInt8) raises DecodeError -> Fields:
        """The fields of `row`, whose format byte is from `FORMAT` to
        `newest`. Raises `Empty` for no bytes, `Newer` for a format above
        `newest`, `BadFormat` for 0 (in that order), then `Truncated` for a
        row that ends inside a tag, length or value or has one byte too many
        to be a field, and `DuplicateTag` for a tag twice (at the second)."""
        var n = len(row)
        if n == 0:
            raise DecodeError.empty()
        var format = row[0]
        if format > newest:
            raise DecodeError.newer()
        if format < FORMAT:
            raise DecodeError.bad_format()
        var out = Fields(format)
        var pos = 1
        while n - pos >= 2:
            var tag = (UInt16(row[pos]) << 8) | UInt16(row[pos + 1])
            pos += 2
            if n - pos < 4:
                raise DecodeError.truncated()
            var length = 0
            for i in range(4):
                length = (length << 8) | Int(row[pos + i])
            pos += 4
            if n - pos < length:
                raise DecodeError.truncated()
            var old = out.fields.insert(tag, List[UInt8](row[pos : pos + length]))
            if old:
                raise DecodeError.duplicate_tag(tag)
            pos += length
        if pos != n:
            raise DecodeError.truncated()
        return out^

    @staticmethod
    def of(row: List[UInt8]) raises DecodeError -> Fields:
        """The fields of `row`, an allocation, mark or taint row, of format
        `FORMAT`: `parse(row, FORMAT)`."""
        return Fields.parse(row, FORMAT)

    def __len__(self) -> Int:
        return len(self.fields)

    def tags(self) -> List[UInt16]:
        """The tags not yet read, ascending."""
        return self.fields.keys()

    def get_raw(self, tag: UInt16) -> Optional[List[UInt8]]:
        """A copy of the value of `tag` without removing it."""
        return self.fields.get(tag)

    def insert_raw(mut self, tag: UInt16, var value: List[UInt8]):
        """Sets the value of `tag`, in place of one it holds (test support and
        a value left in the row to be carried)."""
        _ = self.fields.insert(tag, value^)

    def take_raw(mut self, tag: UInt16) -> Optional[List[UInt8]]:
        """The raw value of `tag`, removed, or `None` when the row lacks it."""
        return self.fields.remove(tag)

    def has(mut self, tag: UInt16) raises DecodeError -> Bool:
        """Whether the row holds the marker `tag`, removing it. `BadValue`
        when the field holds a value."""
        var value = self.fields.remove(tag)
        if not value:
            return False
        if len(value.value()) != 0:
            raise DecodeError.bad_value(tag)
        return True

    def opt_u8(mut self, tag: UInt16) raises DecodeError -> Optional[UInt8]:
        """The one-byte field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return byte_of(tag, raw.value())

    def opt_u16(mut self, tag: UInt16) raises DecodeError -> Optional[UInt16]:
        """The `u16` field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return u16_of(tag, raw.value())

    def opt_u32(mut self, tag: UInt16) raises DecodeError -> Optional[UInt32]:
        """The `u32` field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return u32_of(tag, raw.value())

    def opt_u64(mut self, tag: UInt16) raises DecodeError -> Optional[UInt64]:
        """The `u64` field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return u64_of(tag, raw.value())

    def opt_i32(mut self, tag: UInt16) raises DecodeError -> Optional[Int32]:
        """The `i32` field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return i32_of(tag, raw.value())

    def opt_i64(mut self, tag: UInt16) raises DecodeError -> Optional[Int64]:
        """The `i64` field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return i64_of(tag, raw.value())

    def opt_bool(mut self, tag: UInt16) raises DecodeError -> Optional[Bool]:
        """The 0 or 1 field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return bool_of(tag, raw.value())

    def opt_time(mut self, tag: UInt16) raises DecodeError -> Optional[StoreTime]:
        """The time field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return time_of(tag, raw.value())

    def opt_text(mut self, tag: UInt16) raises DecodeError -> Optional[String]:
        """The text field `tag`, removed, or `None` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return text_of(tag, raw.value())

    def opt_texts(
        mut self, tag: UInt16
    ) raises DecodeError -> Optional[List[String]]:
        """The list-of-text field `tag`, removed, or `None` when the row lacks
        it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return texts_of(tag, raw.value())

    def opt_text_map(
        mut self, tag: UInt16
    ) raises DecodeError -> Optional[OrderedMap[String, String]]:
        """The map-of-text field `tag`, removed, or `None` when the row lacks
        it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return text_map_of(tag, raw.value())

    def opt_bytes_map(
        mut self, tag: UInt16
    ) raises DecodeError -> Optional[OrderedMap[String, List[UInt8]]]:
        """The map-of-bytes field `tag`, removed, or `None` when the row lacks
        it."""
        var raw = self.fields.remove(tag)
        if not raw:
            return None
        return bytes_map_of(tag, raw.value())

    def need_raw(mut self, tag: UInt16) raises DecodeError -> List[UInt8]:
        """The raw value of `tag`, removed; `Missing` when the row lacks it."""
        var raw = self.fields.remove(tag)
        if not raw:
            raise DecodeError.missing(tag)
        return raw.take()

    def need_u8(mut self, tag: UInt16) raises DecodeError -> UInt8:
        """The one-byte field `tag`, removed; `Missing` when the row lacks
        it."""
        var value = self.opt_u8(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_u16(mut self, tag: UInt16) raises DecodeError -> UInt16:
        """The `u16` field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_u16(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_u32(mut self, tag: UInt16) raises DecodeError -> UInt32:
        """The `u32` field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_u32(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_u64(mut self, tag: UInt16) raises DecodeError -> UInt64:
        """The `u64` field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_u64(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_i32(mut self, tag: UInt16) raises DecodeError -> Int32:
        """The `i32` field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_i32(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_i64(mut self, tag: UInt16) raises DecodeError -> Int64:
        """The `i64` field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_i64(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_bool(mut self, tag: UInt16) raises DecodeError -> Bool:
        """The 0 or 1 field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_bool(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_time(mut self, tag: UInt16) raises DecodeError -> StoreTime:
        """The time field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_time(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.value()

    def need_text(mut self, tag: UInt16) raises DecodeError -> String:
        """The text field `tag`, removed; `Missing` when the row lacks it."""
        var value = self.opt_text(tag)
        if not value:
            raise DecodeError.missing(tag)
        return value.take()

    def carried(self) -> Carried:
        """What is left of the row after the known fields are taken: the
        fields this build does not know."""
        var out = Carried()
        out.fields = self.fields.copy()
        return out^
