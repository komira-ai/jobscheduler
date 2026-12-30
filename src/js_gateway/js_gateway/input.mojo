# =============================================================================
# input.mojo: a call's request message, made from an HTTP request: the path
# variables, then either the JSON body (a route whose body is the request) or
# the query string (any other route), checked against the request's schema and
# decoded by the proto3 JSON mapping.
#
# The port of `build` and its helpers in crates/js-api-gateway/src/input.rs.
# What differs from the Rust crate:
#
#  - `build` answers the request message as proto3 JSON text (the body's
#    members, or the query's, with the path variables added) instead of a
#    `DynamicMessage`: the typed message is made from it by the call
#    (`ServiceCalls`, calls.mojo), and `decodes` (routes.mojo) has tried that
#    already, so a text `build` answers decodes. The Rust crate sets the path
#    variables on the decoded message; here they are members of the object, each
#    a string, which decodes to the same message because a path variable is a
#    singular string field (the generator holds the routes to that).
#  - The body is read by komira's JSON parser, which refuses what RFC 8259
#    refuses (the Rust crate's reader is serde_json's). A body is `NOT_JSON`
#    when the parser refuses it, `MEMBER_TWICE` when an object of it names a
#    member twice, `NOT_AN_OBJECT` when it is not an object. serde_json meets
#    a repeated member as it reads and a syntax fault after it never; here the
#    whole text is parsed before the members are compared, so a body that both
#    repeats a member and has a syntax fault after it is `NOT_JSON`, not
#    `MEMBER_TWICE`.
#  - The proto3 JSON mapping is komira's (`proto_codec`), not prost-reflect's.
#    Where the two read a value differently the request is refused or taken by
#    komira's rule: README.md lists them.
# =============================================================================

from json import (
    JSON_ARRAY,
    JSON_OBJECT,
    JsonValue,
    parse_json_bytes,
    refuse_duplicate_keys,
)

from .answer import (
    Answer,
    BAD_ID,
    MALFORMED_KEY,
    MEMBER_TWICE,
    NOT_AN_OBJECT,
    NOT_JSON,
    NOT_TEXT,
    NO_BODY,
    NO_QUERY,
    SET_BY_PATH,
    TWICE,
    UNKNOWN_FIELD,
    WRONG_VALUE,
)
from .check import check, first_bad_id, locate
from .jsonx import order_of_keys
from .routes import decodes
from .table import FieldInfo, FieldKind, FieldShape, Schema
from .text import path_value_ok, unescape


@fieldwise_init
struct Variable(Copyable, Movable):
    """A path variable a route captured: the request field it names (the
    `.proto` name) and its text as written in the path."""

    var name: String
    """The field's name."""
    var value: String
    """The text of the path segment, still percent-encoded."""


@fieldwise_init
struct Pair(Copyable, Movable):
    """One `name=value` of a query string, each side percent-decoded once."""

    var key: String
    """The decoded name."""
    var value: Optional[String]
    """The decoded value; none when it does not decode."""


@fieldwise_init
struct Key(Copyable, Movable):
    """A decoded query name split into a field name and a map key."""

    var name: String
    """The field's name."""
    var entry: Optional[String]
    """The map key, when the name has one."""


def split_key(key: String) -> Key:
    """A decoded query name split into a field name and a map key: `labels[team]`
    is `labels` and `team`, `labels[]` is `labels` and the empty key,
    `labels[a[b]]` is `labels` and `a[b]`, and `pageSize` is `pageSize` alone."""
    var bytes = key.as_bytes()
    var n = len(bytes)
    if n > 0 and bytes[n - 1] == UInt8(ord("]")):
        for i in range(n - 1):
            if bytes[i] == UInt8(ord("[")):
                return Key(
                    String(unsafe_from_utf8=bytes[0:i]),
                    Optional[String](String(unsafe_from_utf8=bytes[i + 1 : n - 1])),
                )
    return Key(key.copy(), Optional[String]())


def pairs(query: String) raises Answer -> List[Pair]:
    """The `name=value` pairs of a query string, each side percent-decoded once
    with `+` read as a space. Empty pairs (`a=1&&b=2`) are skipped; a pair
    without `=` has an empty value. A name that does not decode is a 400 naming
    no field; a value that does not is none, for the caller to refuse naming its
    field."""
    var bytes = query.as_bytes()
    var out = List[Pair]()
    var start = 0
    var n = len(bytes)
    while start <= n:
        var end = start
        while end < n and bytes[end] != UInt8(ord("&")):
            end += 1
        if end > start:
            var equals = start
            while equals < end and bytes[equals] != UInt8(ord("=")):
                equals += 1
            var key = unescape(String(unsafe_from_utf8=bytes[start:equals]), True)
            if not key:
                raise Answer.invalid_with(NOT_TEXT)
            var value = String()
            if equals < end:
                value = String(unsafe_from_utf8=bytes[equals + 1 : end])
            out.append(Pair(key.value().copy(), unescape(value, True)))
        start = end + 1
    return out^


def query_field(schema: Schema, message: Int, key: String) -> String:
    """The name a 400 about the query parameter `key` gives its field: the JSON
    name of the field of the message it names, or, for a name that is no field,
    the name as written; never a map key, which is a value of the request."""
    var name = split_key(key).name.copy()
    ref info = schema.messages[message]
    var at = info.lookup(name)
    if at < 0:
        return name^
    return info.fields[at].json.copy()


def _scalar(kind: Int, var text: String) -> JsonValue:
    """The JSON value of query text `text` for a field of kind `kind`: a JSON
    string, which the proto3 JSON mapping reads for numbers, enums and bytes
    too, but for a bool, whose `true` and `false` are JSON booleans."""
    if kind == FieldKind.BOOL:
        if text == "true":
            return JsonValue.from_bool(True)
        if text == "false":
            return JsonValue.from_bool(False)
    return JsonValue.from_string(text^)


struct _Entries(Movable):
    """Named values in the order they were first given."""

    var names: List[String]
    var values: List[JsonValue]

    def __init__(out self):
        self.names = List[String]()
        self.values = List[JsonValue]()

    def find(self, name: String) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == name:
                return i
        return -1

    def at(mut self, name: String, container: Int) -> Int:
        """The index of `name`, made with an empty container (`JSON_ARRAY` or
        `JSON_OBJECT`) when it has none."""
        var found = self.find(name)
        if found >= 0:
            return found
        var value = JsonValue.empty_object()
        if container == JSON_ARRAY:
            value = JsonValue.empty_array()
        self.names.append(name.copy())
        self.values.append(value^)
        return len(self.names) - 1


def query_object(schema: Schema, message: Int, query: String, body: List[UInt8]) raises Answer -> JsonValue:
    """The JSON object of a route that takes no body, from its query string:
    `name=value` for a singular field (once), `name=value` repeated for a list,
    and `name[key]=value` for each entry of a map. A name is the field's JSON
    name or its proto name, after decoding. A value is a JSON string, which the
    proto3 JSON mapping reads for numbers, enums and bytes too, but for a bool,
    whose `true` and `false` are JSON booleans."""
    if len(body) > 0:
        raise Answer.invalid_with(NO_BODY)
    ref info = schema.messages[message]
    var singles = _Entries()
    var lists = _Entries()
    var maps = _Entries()
    var given = pairs(query)
    for p in range(len(given)):
        var key = split_key(given[p].key)
        var found = info.lookup(key.name)
        if found < 0:
            raise Answer.invalid_at(key.name, UNKNOWN_FIELD)
        ref field = info.fields[found]
        var json_name = field.json.copy()
        if not given[p].value:
            raise Answer.invalid_at(json_name, NOT_TEXT)
        var text = given[p].value.value().copy()
        var is_map = field.shape == FieldShape.MAP
        var is_list = field.shape == FieldShape.LIST
        if is_map and key.entry:
            var at = maps.at(json_name, JSON_OBJECT)
            var entry = key.entry.value().copy()
            for i in range(len(maps.values[at].obj_keys)):
                if maps.values[at].obj_keys[i] == entry:
                    raise Answer.invalid_at(json_name, TWICE)
            maps.values[at].obj_keys.append(entry^)
            maps.values[at].children.append(_scalar(field.value, text^))
        elif not is_map and is_list and not key.entry:
            var at = lists.at(json_name, JSON_ARRAY)
            lists.values[at].children.append(_scalar(field.kind, text^))
        elif not is_map and not is_list and not key.entry:
            if singles.find(json_name) >= 0:
                raise Answer.invalid_at(json_name, TWICE)
            singles.names.append(json_name^)
            singles.values.append(_scalar(field.kind, text^))
        else:
            raise Answer.invalid_at(json_name, MALFORMED_KEY)
    var names = List[String]()
    var values = List[JsonValue]()
    for i in range(len(singles.names)):
        names.append(singles.names[i].copy())
        values.append(singles.values[i].copy())
    for i in range(len(lists.names)):
        names.append(lists.names[i].copy())
        values.append(lists.values[i].copy())
    for i in range(len(maps.names)):
        names.append(maps.names[i].copy())
        values.append(maps.values[i].copy())
    var object = JsonValue.empty_object()
    var order = order_of_keys(names)
    for i in range(len(order)):
        object.obj_keys.append(names[order[i]].copy())
        object.children.append(values[order[i]].copy())
    return object^


def body_object(schema: Schema, message: Int, query: String, body: List[UInt8]) raises Answer -> JsonValue:
    """The JSON object of a route whose body is the request. Its query string
    must be empty, and an empty body is `{}`; the body must be a JSON object
    that gives no member twice, at any depth."""
    var given = pairs(query)
    if len(given) > 0:
        raise Answer.invalid_at(query_field(schema, message, given[0].key), NO_QUERY)
    if len(body) == 0:
        return JsonValue.empty_object()
    var parsed = JsonValue()
    try:
        parsed = parse_json_bytes(body)
    except e:
        _ = e
        raise Answer.invalid_with(NOT_JSON)
    try:
        refuse_duplicate_keys(parsed)
    except e:
        _ = e
        raise Answer.invalid_with(MEMBER_TWICE)
    if parsed.kind != JSON_OBJECT:
        raise Answer.invalid_with(NOT_AN_OBJECT)
    return parsed^


def _names(field: FieldInfo, key: String) -> Bool:
    """Whether `key` names `field`, by its JSON name or its proto name."""
    return key == field.json or key == field.name


def build(
    schema: Schema,
    message: Int,
    takes_body: Bool,
    variables: List[Variable],
    query: String,
    body: List[UInt8],
) raises Answer -> String:
    """The request message of `schema.messages[message]` for an HTTP request, as
    proto3 JSON text: its path `variables` (field name and text as written in the
    path), its `query` string and its `body`. `takes_body` says the route's body
    is the request; otherwise the query sets the fields and the body must be
    empty.

    Checks, in order, each answering a 400 that names the field (by its
    JSON-name path) when one is to blame:

    - each path variable, percent-decoded once, against its grammar;
    - the body (a JSON object whose objects give no member twice; an empty body
      is `{}`) or the query;
    - no field the path sets also named by the body or the query, under either
      of its names, whatever its value (`null` and the default too);
    - no field given under both its names, and every integer field that holds a
      JSON number holding an exact integer (a fraction, an exponent or a number
      past the 64-bit range would otherwise be rounded);
    - the decoding by the proto3 JSON mapping (an unknown field, a value of the
      wrong kind);
    - every `job_id` the message holds outside lists and maps (the answer's field
      is its path, `: ` and why it is not a job id)."""
    ref info = schema.messages[message]
    var path = List[Variable]()
    var path_fields = List[Int]()
    for i in range(len(variables)):
        var at = info.by_name(variables[i].name)
        if at < 0:
            raise Answer.internal()
        ref field = info.fields[at]
        var value = unescape(variables[i].value, False)
        if not value:
            raise Answer.invalid_at(field.json, NOT_TEXT)
        if not path_value_ok(variables[i].name, value.value()):
            raise Answer.invalid_at(field.json, BAD_ID)
        path.append(Variable(field.json.copy(), value.take()))
        path_fields.append(at)
    var object: JsonValue
    if takes_body:
        object = body_object(schema, message, query, body)
    else:
        object = query_object(schema, message, query, body)
    for i in range(len(path_fields)):
        ref field = info.fields[path_fields[i]]
        for k in range(len(object.obj_keys)):
            if _names(field, object.obj_keys[k]):
                raise Answer.invalid_at(field.json, SET_BY_PATH)
    var checked = check(schema, message, object, String(""))
    if checked:
        raise Answer.invalid(Optional[String](checked.value().field.copy()), checked.value().reason)
    if not decodes(info.name, object.serialize()):
        raise Answer.invalid(locate(schema, message, object, String("")), WRONG_VALUE)
    var bad = first_bad_id(schema, message, object, String(""))
    if bad:
        raise Answer.invalid(bad^, BAD_ID)
    for i in range(len(path)):
        object.obj_keys.append(path[i].name.copy())
        object.children.append(JsonValue.from_string(path[i].value.copy()))
    return object.serialize()
