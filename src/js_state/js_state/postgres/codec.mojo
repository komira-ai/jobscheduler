# =============================================================================
# codec.mojo: the binary bodies of the Postgres arrays and integers the store
# sends and reads.
#
# Not a file of the Rust crate: the Rust `postgres` crate encodes the `int8[]`,
# `int2[]`, `text[]` and `bytea[]` parameters of the write statement and reads
# the `int2` and `int8` columns itself; komira's client takes the binary body
# of each parameter, so this file builds them.
#
# Differences from the Rust code: there is no Rust counterpart to differ from.
# The layout is Postgres's `array_send`: `ndim` (i32), `hasnull` (i32, 0 or 1),
# the element type's OID (i32: 20 `int8`, 21 `int2`, 25 `text`, 17 `bytea`),
# then for one dimension the size (i32) and the lower bound (i32, always 1),
# then for each element its length (i32, -1 for NULL) and its bytes; every
# number big-endian. An empty array is `ndim` 0, `hasnull` 0 and the OID: 12
# bytes and nothing else.
# =============================================================================

comptime _OID_INT8: Int32 = 20
comptime _OID_INT2: Int32 = 21
comptime _OID_TEXT: Int32 = 25
comptime _OID_BYTEA: Int32 = 17


def _unsigned(value: Int64) -> UInt64:
    """The 64 bits of `value` in two's complement."""
    if value >= 0:
        return UInt64(value)
    return UInt64(0xFFFFFFFFFFFFFFFF) - UInt64(-(value + 1))


def _put(mut out: List[UInt8], value: Int64, width: Int):
    """Appends the low `width` bytes of `value`, big-endian."""
    var bits = _unsigned(value)
    var shift = (width - 1) * 8
    while shift >= 0:
        out.append(UInt8((bits >> UInt64(shift)) & 0xFF))
        shift -= 8


def _put_i32(mut out: List[UInt8], value: Int):
    """Appends `value` as four big-endian bytes."""
    _put(out, Int64(value), 4)


def _header(
    mut out: List[UInt8], oid: Int32, count: Int, has_null: Bool
):
    """Appends the header of an array of `count` elements of type `oid`: the
    twelve bytes of an empty array, or the twenty of a one-dimensional one."""
    if count == 0:
        _put_i32(out, 0)
        _put_i32(out, 0)
        _put_i32(out, Int(oid))
        return
    _put_i32(out, 1)
    _put_i32(out, 1 if has_null else 0)
    _put_i32(out, Int(oid))
    _put_i32(out, count)
    _put_i32(out, 1)


def encode_int8_array(values: List[Int64]) -> List[UInt8]:
    """The binary body of an `int8[]` of `values`."""
    var out = List[UInt8]()
    _header(out, _OID_INT8, len(values), False)
    for i in range(len(values)):
        _put_i32(out, 8)
        _put(out, values[i], 8)
    return out^


def encode_int8_array_opt(values: List[Optional[Int64]]) -> List[UInt8]:
    """The binary body of an `int8[]` whose element may be NULL (an absent
    element: length -1, no bytes, `hasnull` set)."""
    var has_null = False
    for i in range(len(values)):
        if not values[i]:
            has_null = True
    var out = List[UInt8]()
    _header(out, _OID_INT8, len(values), has_null)
    for i in range(len(values)):
        if values[i]:
            _put_i32(out, 8)
            _put(out, values[i].value(), 8)
        else:
            _put_i32(out, -1)
    return out^


def encode_int2_array(values: List[Int16]) -> List[UInt8]:
    """The binary body of an `int2[]` of `values`."""
    var out = List[UInt8]()
    _header(out, _OID_INT2, len(values), False)
    for i in range(len(values)):
        _put_i32(out, 2)
        _put(out, Int64(values[i]), 2)
    return out^


def encode_text_array(values: List[String]) -> List[UInt8]:
    """The binary body of a `text[]` of `values`: each element's length is its
    byte length, and its bytes are its UTF-8."""
    var out = List[UInt8]()
    _header(out, _OID_TEXT, len(values), False)
    for i in range(len(values)):
        _put_i32(out, len(values[i].as_bytes()))
        out.extend(Span(values[i].as_bytes()))
    return out^


def _any_absent(values: List[Optional[List[UInt8]]]) -> Bool:
    """Whether some element of `values` is NULL."""
    for i in range(len(values)):
        if not values[i]:
            return True
    return False


def encode_bytea_array(values: List[Optional[List[UInt8]]]) -> List[UInt8]:
    """The binary body of a `bytea[]` of `values`; an absent element is NULL
    (length -1, no bytes) and sets `hasnull`."""
    var out = List[UInt8]()
    _header(out, _OID_BYTEA, len(values), _any_absent(values))
    for i in range(len(values)):
        if values[i]:
            _put_i32(out, len(values[i].value()))
            out.extend(Span(values[i].value()))
        else:
            _put_i32(out, -1)
    return out^


def _fold(bytes: List[UInt8]) -> UInt64:
    """The big-endian unsigned number of `bytes`."""
    var bits = UInt64(0)
    for i in range(len(bytes)):
        bits = (bits << 8) | UInt64(bytes[i])
    return bits


def decode_int2(bytes: List[UInt8]) raises -> Int16:
    """The signed big-endian `int2` of exactly two bytes."""
    if len(bytes) != 2:
        raise Error(
            "an int2 is 2 bytes, the server sent " + String(len(bytes))
        )
    var bits = Int(_fold(bytes))
    if bits >= 0x8000:
        bits -= 0x10000
    return Int16(bits)


def decode_int8(bytes: List[UInt8]) raises -> Int64:
    """The signed big-endian `int8` of exactly eight bytes."""
    if len(bytes) != 8:
        raise Error(
            "an int8 is 8 bytes, the server sent " + String(len(bytes))
        )
    var bits = _fold(bytes)
    if bits >= UInt64(0x8000000000000000):
        return -Int64(UInt64(0xFFFFFFFFFFFFFFFF) - bits) - 1
    return Int64(bits)
