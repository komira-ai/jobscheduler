# =============================================================================
# jsonx.mojo: what the gateway needs of komira's JSON value that the value
# does not give: objects whose members are in key order, and the test of a
# number as an exact integer.
#
# The Rust crate works on `serde_json::Value`, whose objects are ordered maps
# (keys sorted by their bytes, a key once): the decoder walks a body's members
# in that order, and a response is written in it, so equal messages are equal
# bytes. komira's `JsonValue` keeps the members in the order the text gives
# them, duplicates included, so the walks here sort first, and `sorted_value`
# writes a whole value in key order. A member is read through the fields of
# `JsonValue` (`obj_keys`, `children`, `text`), which komira's own decoders
# read the same way, because its accessors raise on a value of the wrong kind.
# =============================================================================

from json import JSON_OBJECT, JsonValue


def bytes_less(left: String, right: String) -> Bool:
    """Whether `left` sorts before `right` by their bytes, as Rust's `String`
    ordering does."""
    var a = left.as_bytes()
    var b = right.as_bytes()
    var n = len(a)
    if len(b) < n:
        n = len(b)
    for i in range(n):
        if a[i] != b[i]:
            return a[i] < b[i]
    return len(a) < len(b)


@fieldwise_init
struct Member(Copyable, Movable):
    """One member of a JSON object."""

    var key: String
    """The member's name."""
    var value: JsonValue
    """The member's value."""


def order_of_keys(keys: List[String]) -> List[Int]:
    """The indexes of `keys` in the order of their bytes; equal keys keep
    their order."""
    var order = List[Int]()
    for i in range(len(keys)):
        var at = len(order)
        while at > 0 and bytes_less(keys[i], keys[order[at - 1]]):
            at -= 1
        order.insert(at, i)
    return order^


def sorted_members(object: JsonValue) -> List[Member]:
    """The members of `object` in key order; none for a value that is not an
    object."""
    var members = List[Member]()
    if object.kind != JSON_OBJECT:
        return members^
    var order = order_of_keys(object.obj_keys)
    for i in range(len(order)):
        members.append(Member(object.obj_keys[order[i]].copy(), object.children[order[i]].copy()))
    return members^


def object_of(members: List[Member]) -> JsonValue:
    """The object that holds `members`, in the order given."""
    var object = JsonValue.empty_object()
    for i in range(len(members)):
        object.obj_keys.append(members[i].key.copy())
        object.children.append(members[i].value.copy())
    return object^


def sorted_value(value: JsonValue) -> JsonValue:
    """`value` with the members of every object in key order, which is how
    the Rust crate writes a response (a `serde_json::Value`, whose objects keep
    their keys sorted), so that one message is always the same bytes."""
    var out = JsonValue()
    out.kind = value.kind
    out.bool_val = value.bool_val
    out.text = value.text.copy()
    if value.kind == JSON_OBJECT:
        var order = order_of_keys(value.obj_keys)
        for i in range(len(order)):
            out.obj_keys.append(value.obj_keys[order[i]].copy())
            out.children.append(sorted_value(value.children[order[i]]))
    else:
        for i in range(len(value.children)):
            out.children.append(sorted_value(value.children[i]))
    return out^


# The largest magnitudes of a 64-bit integer, as digits: `u64::MAX`, and
# `i64::MIN` without its sign.
comptime _U64_MAX = "18446744073709551615"
comptime _I64_MIN = "9223372036854775808"


def is_exact_integer(number: JsonValue) -> Bool:
    """Whether the JSON number is an integer a 64-bit integer holds exactly:
    digits only (no fraction, no exponent), and no more than `u64::MAX`, or no
    less than `i64::MIN` for a negative one. This is `Number::is_i64() ||
    is_u64()` of the Rust crate: a number past those is one a JSON reader
    would round to a float."""
    var bytes = number.text.as_bytes()
    var start = 0
    var negative = False
    if len(bytes) > 0 and bytes[0] == UInt8(ord("-")):
        negative = True
        start = 1
    if start >= len(bytes):
        return False
    for i in range(start, len(bytes)):
        if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
            return False
    var limit = String(_U64_MAX)
    if negative:
        limit = String(_I64_MIN)
    var digits = len(bytes) - start
    if digits != len(limit.as_bytes()):
        return digits < len(limit.as_bytes())
    var cap = limit.as_bytes()
    for i in range(digits):
        if bytes[start + i] != cap[i]:
            return bytes[start + i] < cap[i]
    return True
