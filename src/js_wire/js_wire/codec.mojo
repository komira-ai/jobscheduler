# =============================================================================
# codec.mojo: the JSON reading and writing every message of the wire shares.
#
# Each type of the wire reads itself from a parsed `JsonValue` (komira's
# `json`) with the functions here, and writes itself into a byte buffer with
# the `put_*` and `write_*` functions here, so every type reads and writes by
# the same rules: the rules of the Rust crate's serde derives.
#
# Reading, as serde_json reads a derived struct:
#
#   - a struct is a JSON object; a member it does not name is ignored, even
#     twice; a member it names that appears twice is refused (`duplicate
#     field`);
#   - a required member that is absent is refused (`missing field`); a member
#     with a default (`def_*`) reads as its default when absent and is refused
#     when `null`, as serde refuses `null` for a `u64` or a `Vec`; an optional
#     member (`opt_*`) reads as none when absent or `null`;
#   - an unsigned integer is a JSON number of digits alone, in the type's
#     range: a fraction, an exponent, a sign and a string are refused, and so
#     is `-0`, which serde_json reads as a float; a signed integer may carry a
#     `-`;
#   - a string is a JSON string, a bool a JSON bool, a list a JSON array, a
#     map of text a JSON object of strings (a key given twice keeps its last
#     value, as a `BTreeMap` insert does);
#   - a value Rust reads into a `serde_json::Value` before its type (the
#     lenient decoders) is read as `last_wins` gives it: a repeated member
#     keeps its last value there instead of being refused.
#
# Two forms serde_json also reads are refused here, as no peer writes them
# (serde writes the object and the string): a struct written as a JSON array
# of its members in order, and a unit variant written as the one-member
# object `{"variant":null}`.
#
# Every refusal raises `DecodeError`, whose text names the member and the
# rule. Unlike a `ValidationError` it may hold a member name the peer sent
# (`unknown variant`), so a transport answers a failed decode with a fixed
# refusal and never forwards the text, as the Rust crate's header says of a
# serde error.
#
# Writing is serde_json's compact form: members in the order the type lists
# them, no white space, strings escaped as RFC 8259 asks (`"`, `\` and the
# bytes below 0x20; the rest of UTF-8 copied), which is komira's
# `write_json_string` and serde_json's escaping alike.
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_BOOL,
    JSON_NULL,
    JSON_NUMBER,
    JSON_OBJECT,
    JSON_STRING,
    JsonValue,
    parse_json_bytes,
    parse_json_value,
    write_i64_dec,
    write_json_bool,
    write_json_string,
    write_u64_dec,
)
from js_types import TextMap


struct DecodeError(Copyable, Movable, Writable):
    """Why a body does not decode: its shape is not the type's. The text
    names the member and what was wrong."""

    var message: String

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _quoted(name: StringSlice) -> String:
    return String("`") + String(name) + "`"


def parse_document(text: String) raises DecodeError -> JsonValue:
    """The one JSON value of `text`, with only JSON white space around it,
    nested at most 128 deep (serde_json's recursion limit)."""
    try:
        return parse_json_value(text)
    except e:
        raise DecodeError(String(e))


def parse_document_bytes(bytes: List[UInt8]) raises DecodeError -> JsonValue:
    """`parse_document` of UTF-8 bytes; bytes that are not UTF-8 are
    refused."""
    try:
        return parse_json_bytes(bytes)
    except e:
        raise DecodeError(String(e))


# ---- values ----------------------------------------------------------------



def last_wins(v: JsonValue) -> JsonValue:
    """`v` as a `serde_json::Value` holds it: in every object, at any depth, a
    member named more than once keeps only its last value. Rust's lenient
    decoders (a command of a reply, a dispatched start, `log_sink::lenient`)
    read their value into a `Value` before its type, so a member repeated
    there is not refused; their ports read `last_wins` of the value."""
    var out = v.copy()
    if v.kind == JSON_ARRAY:
        out.children = List[JsonValue]()
        for child in v.children:
            out.children.append(last_wins(child))
    elif v.kind == JSON_OBJECT:
        out.children = List[JsonValue]()
        out.obj_keys = List[String]()
        var n = len(v.obj_keys)
        for i in range(n):
            var later = False
            for j in range(i + 1, n):
                if v.obj_keys[j] == v.obj_keys[i]:
                    later = True
            if not later:
                out.obj_keys.append(v.obj_keys[i])
                out.children.append(last_wins(v.children[i]))
    return out^

def kind_name(v: JsonValue) -> StaticString:
    """The JSON kind of `v`, as a refusal names it."""
    if v.kind == JSON_NULL:
        return "null"
    elif v.kind == JSON_BOOL:
        return "a boolean"
    elif v.kind == JSON_NUMBER:
        return "a number"
    elif v.kind == JSON_STRING:
        return "a string"
    elif v.kind == JSON_ARRAY:
        return "an array"
    return "an object"


def type_error(v: JsonValue, what: StringSlice, expected: StaticString) -> DecodeError:
    """The refusal of `v`, read for `what`, which is not `expected`."""
    return DecodeError(
        String("invalid type for ") + _quoted(what) + ": " + String(kind_name(v)) + ", expected " + String(expected)
    )


def expect_object(v: JsonValue, what: StringSlice) raises DecodeError:
    """Refuses `v` unless it is a JSON object."""
    if v.kind != JSON_OBJECT:
        raise type_error(v, what, "an object")


def expect_array(v: JsonValue, what: StringSlice) raises DecodeError:
    """Refuses `v` unless it is a JSON array."""
    if v.kind != JSON_ARRAY:
        raise type_error(v, what, "an array")


def _digits(text: String, start: Int, limit: UInt64) -> Optional[UInt64]:
    """The decimal digits of `text` from `start` on as a number of at most
    `limit`; none when a byte is not a digit, there is none, or the number is
    larger."""
    var b = text.as_bytes()
    if start >= len(b):
        return None
    var acc: UInt64 = 0
    for i in range(start, len(b)):
        var c = b[i]
        if c < 0x30 or c > 0x39:
            return None
        var d = UInt64(c - 0x30)
        if acc > (limit - d) // 10:
            return None
        acc = acc * 10 + d
    return acc


def _unsigned(v: JsonValue, what: StringSlice, limit: UInt64, name: StaticString) raises DecodeError -> UInt64:
    if v.kind != JSON_NUMBER:
        raise type_error(v, what, name)
    var got = _digits(v.text, 0, limit)
    if not got:
        raise DecodeError(String("invalid value for ") + _quoted(what) + ": " + v.text + ", expected " + String(name))
    return got.value()


def read_u64(v: JsonValue, what: StringSlice) raises DecodeError -> UInt64:
    """`v` as a `u64`: a JSON number of digits alone, at most `UInt64.MAX`."""
    return _unsigned(v, what, UInt64.MAX, "u64")


def read_u32(v: JsonValue, what: StringSlice) raises DecodeError -> UInt32:
    """`v` as a `u32`: a JSON number of digits alone, at most `UInt32.MAX`."""
    return UInt32(_unsigned(v, what, UInt64(UInt32.MAX), "u32"))


def read_u16(v: JsonValue, what: StringSlice) raises DecodeError -> UInt16:
    """`v` as a `u16`: a JSON number of digits alone, at most `UInt16.MAX`."""
    return UInt16(_unsigned(v, what, UInt64(UInt16.MAX), "u16"))


def read_i64(v: JsonValue, what: StringSlice) raises DecodeError -> Int64:
    """`v` as an `i64`: a JSON number of digits with an optional `-`, from
    `Int64.MIN` to `Int64.MAX`; `-0` is refused, as serde_json reads it as a
    float."""
    if v.kind != JSON_NUMBER:
        raise type_error(v, what, "i64")
    var b = v.text.as_bytes()
    if len(b) > 0 and b[0] == 0x2D:
        var mag = _digits(v.text, 1, UInt64(Int64.MAX) + 1)
        if mag and mag.value() > 0:
            if mag.value() == UInt64(Int64.MAX) + 1:
                return Int64.MIN
            return -Int64(mag.value())
    else:
        var got = _digits(v.text, 0, UInt64(Int64.MAX))
        if got:
            return Int64(got.value())
    raise DecodeError(String("invalid value for ") + _quoted(what) + ": " + v.text + ", expected i64")


def read_i32(v: JsonValue, what: StringSlice) raises DecodeError -> Int32:
    """`v` as an `i32`: `read_i64`, from `Int32.MIN` to `Int32.MAX`."""
    var wide = read_i64(v, what)
    if wide < Int64(Int32.MIN) or wide > Int64(Int32.MAX):
        raise DecodeError(String("invalid value for ") + _quoted(what) + ": " + v.text + ", expected i32")
    return Int32(wide)


def read_string(v: JsonValue, what: StringSlice) raises DecodeError -> String:
    """`v` as a string."""
    if v.kind != JSON_STRING:
        raise type_error(v, what, "a string")
    return v.text


def read_bool(v: JsonValue, what: StringSlice) raises DecodeError -> Bool:
    """`v` as a bool."""
    if v.kind != JSON_BOOL:
        raise type_error(v, what, "a boolean")
    return v.bool_val


def read_strings(v: JsonValue, what: StringSlice) raises DecodeError -> List[String]:
    """`v` as a list of strings."""
    expect_array(v, what)
    var out = List[String](capacity=len(v.children))
    for x in v.children:
        out.append(read_string(x, what))
    return out^


def read_u32s(v: JsonValue, what: StringSlice) raises DecodeError -> List[UInt32]:
    """`v` as a list of `u32`."""
    expect_array(v, what)
    var out = List[UInt32](capacity=len(v.children))
    for x in v.children:
        out.append(read_u32(x, what))
    return out^


def read_u64s(v: JsonValue, what: StringSlice) raises DecodeError -> List[UInt64]:
    """`v` as a list of `u64`."""
    expect_array(v, what)
    var out = List[UInt64](capacity=len(v.children))
    for x in v.children:
        out.append(read_u64(x, what))
    return out^


def read_text_map(v: JsonValue, what: StringSlice) raises DecodeError -> TextMap:
    """`v` as a map of text: an object whose values are strings. A key given
    twice keeps its last value."""
    expect_object(v, what)
    var out = TextMap()
    for i in range(len(v.obj_keys)):
        _ = out.insert(v.obj_keys[i], read_string(v.children[i], what))
    return out^


def read_items(v: JsonValue, what: StringSlice) raises DecodeError -> List[JsonValue]:
    """The elements of the array `v`."""
    expect_array(v, what)
    var out = List[JsonValue](capacity=len(v.children))
    for x in v.children:
        out.append(x.copy())
    return out^


# ---- members ---------------------------------------------------------------


def member_index(obj: JsonValue, name: StringSlice) raises DecodeError -> Int:
    """The index of the member `name` of the object `obj`, or -1 when it has
    none. A member named twice is refused."""
    var found = -1
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == name:
            if found >= 0:
                raise DecodeError(String("duplicate field ") + _quoted(name))
            found = i
    return found


def _present(obj: JsonValue, name: StringSlice) raises DecodeError -> Int:
    """`member_index`, refusing an absent member."""
    var at = member_index(obj, name)
    if at < 0:
        raise DecodeError(String("missing field ") + _quoted(name))
    return at


def _given(obj: JsonValue, name: StringSlice) raises DecodeError -> Int:
    """`member_index`, with a `null` member read as absent (-1)."""
    var at = member_index(obj, name)
    if at >= 0 and obj.children[at].kind == JSON_NULL:
        return -1
    return at


def req_value(obj: JsonValue, name: StringSlice) raises DecodeError -> JsonValue:
    """The member `name`, which must be present."""
    return obj.children[_present(obj, name)].copy()


def opt_value(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[JsonValue]:
    """The member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return obj.children[at].copy()


def def_value(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[JsonValue]:
    """The member `name`, or none when it is absent; a `null` member is kept,
    for the caller to refuse as its type does."""
    var at = member_index(obj, name)
    if at < 0:
        return None
    return obj.children[at].copy()


def req_u64(obj: JsonValue, name: StringSlice) raises DecodeError -> UInt64:
    """The required `u64` member `name`."""
    return read_u64(obj.children[_present(obj, name)], name)


def def_u64(obj: JsonValue, name: StringSlice, fallback: UInt64 = 0) raises DecodeError -> UInt64:
    """The `u64` member `name`, or `fallback` when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return fallback
    return read_u64(obj.children[at], name)


def opt_u64(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[UInt64]:
    """The `u64` member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_u64(obj.children[at], name)


def req_u32(obj: JsonValue, name: StringSlice) raises DecodeError -> UInt32:
    """The required `u32` member `name`."""
    return read_u32(obj.children[_present(obj, name)], name)


def def_u32(obj: JsonValue, name: StringSlice, fallback: UInt32 = 0) raises DecodeError -> UInt32:
    """The `u32` member `name`, or `fallback` when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return fallback
    return read_u32(obj.children[at], name)


def opt_u32(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[UInt32]:
    """The `u32` member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_u32(obj.children[at], name)


def req_u16(obj: JsonValue, name: StringSlice) raises DecodeError -> UInt16:
    """The required `u16` member `name`."""
    return read_u16(obj.children[_present(obj, name)], name)


def opt_u16(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[UInt16]:
    """The `u16` member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_u16(obj.children[at], name)


def opt_i32(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[Int32]:
    """The `i32` member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_i32(obj.children[at], name)


def req_string(obj: JsonValue, name: StringSlice) raises DecodeError -> String:
    """The required string member `name`."""
    return read_string(obj.children[_present(obj, name)], name)


def def_string(obj: JsonValue, name: StringSlice) raises DecodeError -> String:
    """The string member `name`, or the empty string when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return String()
    return read_string(obj.children[at], name)


def opt_string(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[String]:
    """The string member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_string(obj.children[at], name)


def req_bool(obj: JsonValue, name: StringSlice) raises DecodeError -> Bool:
    """The required bool member `name`."""
    return read_bool(obj.children[_present(obj, name)], name)


def def_bool(obj: JsonValue, name: StringSlice) raises DecodeError -> Bool:
    """The bool member `name`, or false when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return False
    return read_bool(obj.children[at], name)


def opt_bool(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[Bool]:
    """The bool member `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_bool(obj.children[at], name)


def def_strings(obj: JsonValue, name: StringSlice) raises DecodeError -> List[String]:
    """The list of strings `name`, or the empty list when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return List[String]()
    return read_strings(obj.children[at], name)


def opt_strings(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[List[String]]:
    """The list of strings `name`, or none when it is absent or `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_strings(obj.children[at], name)


def def_u32s(obj: JsonValue, name: StringSlice) raises DecodeError -> List[UInt32]:
    """The list of `u32` `name`, or the empty list when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return List[UInt32]()
    return read_u32s(obj.children[at], name)


def def_u64s(obj: JsonValue, name: StringSlice) raises DecodeError -> List[UInt64]:
    """The list of `u64` `name`, or the empty list when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return List[UInt64]()
    return read_u64s(obj.children[at], name)


def def_text_map(obj: JsonValue, name: StringSlice) raises DecodeError -> TextMap:
    """The map of text `name`, or the empty map when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return TextMap()
    return read_text_map(obj.children[at], name)


def def_items(obj: JsonValue, name: StringSlice) raises DecodeError -> List[JsonValue]:
    """The elements of the array `name`, or none when it is absent."""
    var at = member_index(obj, name)
    if at < 0:
        return List[JsonValue]()
    return read_items(obj.children[at], name)


def req_items(obj: JsonValue, name: StringSlice) raises DecodeError -> List[JsonValue]:
    """The elements of the required array `name`."""
    return read_items(obj.children[_present(obj, name)], name)


def opt_items(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[List[JsonValue]]:
    """The elements of the array `name`, or none when it is absent or
    `null`."""
    var at = _given(obj, name)
    if at < 0:
        return None
    return read_items(obj.children[at], name)


def unknown_variant(what: StringSlice, got: String) -> DecodeError:
    """The refusal of the text `got`, which names no value of `what`."""
    return DecodeError(String("unknown variant ") + _quoted(got) + " for " + _quoted(what))


# ---- writing ---------------------------------------------------------------


@fieldwise_init
struct Sep(Copyable, Movable):
    """Whether an object or array being written holds a member yet, so the
    next one is written after a comma."""

    var any: Bool


def begin_object(mut buf: List[UInt8]) -> Sep:
    """Writes `{`; the members follow through `member` or a `put_*`."""
    buf.append(0x7B)
    return Sep(False)


def end_object(mut buf: List[UInt8]):
    """Writes `}`."""
    buf.append(0x7D)


def begin_array(mut buf: List[UInt8]) -> Sep:
    """Writes `[`; each element follows `item`."""
    buf.append(0x5B)
    return Sep(False)


def end_array(mut buf: List[UInt8]):
    """Writes `]`."""
    buf.append(0x5D)


def item(mut buf: List[UInt8], mut sep: Sep):
    """Starts the next element of an array: a comma after the first."""
    if sep.any:
        buf.append(0x2C)
    sep.any = True


def member(mut buf: List[UInt8], mut sep: Sep, name: StringSlice):
    """Starts the member `name` of an object: a comma after the first, the
    quoted name and `:`. The value follows."""
    item(buf, sep)
    write_json_string(buf, String(name))
    buf.append(0x3A)


def write_string(mut buf: List[UInt8], value: String):
    """Writes `value` as a JSON string."""
    write_json_string(buf, value)


def write_u64(mut buf: List[UInt8], value: UInt64):
    """Writes `value` in decimal."""
    write_u64_dec(buf, value)


def write_i64(mut buf: List[UInt8], value: Int64):
    """Writes `value` in decimal, with a `-` when negative."""
    write_i64_dec(buf, value)


def write_bool(mut buf: List[UInt8], value: Bool):
    """Writes `true` or `false`."""
    write_json_bool(buf, value)


def write_strings(mut buf: List[UInt8], values: List[String]):
    """Writes `values` as a JSON array of strings."""
    var sep = begin_array(buf)
    for v in values:
        item(buf, sep)
        write_json_string(buf, v)
    end_array(buf)


def write_u32s(mut buf: List[UInt8], values: List[UInt32]):
    """Writes `values` as a JSON array of numbers."""
    var sep = begin_array(buf)
    for v in values:
        item(buf, sep)
        write_u64_dec(buf, UInt64(v))
    end_array(buf)


def write_u64s(mut buf: List[UInt8], values: List[UInt64]):
    """Writes `values` as a JSON array of numbers."""
    var sep = begin_array(buf)
    for v in values:
        item(buf, sep)
        write_u64_dec(buf, v)
    end_array(buf)


def write_text_map(mut buf: List[UInt8], map: TextMap):
    """Writes `map` as a JSON object, its keys in ascending order (a
    `BTreeMap`'s order)."""
    var sep = begin_object(buf)
    var keys = map.keys()
    var values = map.values()
    for i in range(len(keys)):
        member(buf, sep, keys[i])
        write_json_string(buf, values[i])
    end_object(buf)


def put_string(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: String):
    """The member `name` with the string `value`."""
    member(buf, sep, name)
    write_json_string(buf, value)


def put_u64(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: UInt64):
    """The member `name` with the number `value`."""
    member(buf, sep, name)
    write_u64_dec(buf, value)


def put_i64(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Int64):
    """The member `name` with the signed number `value`."""
    member(buf, sep, name)
    write_i64_dec(buf, value)


def put_bool(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Bool):
    """The member `name` with `true` or `false`."""
    member(buf, sep, name)
    write_json_bool(buf, value)


def put_strings(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, values: List[String]):
    """The member `name` with the array of strings `values`."""
    member(buf, sep, name)
    write_strings(buf, values)


def put_u32s(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, values: List[UInt32]):
    """The member `name` with the array of numbers `values`."""
    member(buf, sep, name)
    write_u32s(buf, values)


def put_u64s(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, values: List[UInt64]):
    """The member `name` with the array of numbers `values`."""
    member(buf, sep, name)
    write_u64s(buf, values)


def put_text_map(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, map: TextMap):
    """The member `name` with the object `map`."""
    member(buf, sep, name)
    write_text_map(buf, map)


def put_opt_string(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Optional[String]):
    """The member `name` with the string `value`, left out when none."""
    if value:
        put_string(buf, sep, name, value.value())


def put_opt_u64(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Optional[UInt64]):
    """The member `name` with the number `value`, left out when none."""
    if value:
        put_u64(buf, sep, name, value.value())


def put_opt_bool(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Optional[Bool]):
    """The member `name` with the bool `value`, left out when none."""
    if value:
        put_bool(buf, sep, name, value.value())


def text_of(buf: List[UInt8]) -> String:
    """The written bytes as text. Every byte the writers append is ASCII or
    a byte of a `String` they were given, so the bytes are UTF-8."""
    return String(unsafe_from_utf8=Span(buf))
