# =============================================================================
# check.mojo: what is checked of a request's JSON before and after it is
# decoded, and the search for the field to blame when it does not decode.
#
# The port of `check`, `check_element`, `locate`, `decodes`, `first_bad_element`,
# `within` and `first_bad_id` of crates/js-api-gateway/src/input.rs, over the
# `Schema` of the generated routes.mojo where the Rust crate reads a
# `MessageDescriptor`. The decoding itself (the proto3 JSON mapping) is the
# generated `decodes`, which reads the text as the message's own Mojo type
# does, through komira's `proto_codec`; the Rust crate asks prost-reflect.
# The walks go over the members of an object in key order, as the Rust ones
# do over a `serde_json::Map`.
# =============================================================================

from json import JsonValue

from .answer import TWICE, WRONG_VALUE
from .jsonx import is_exact_integer, sorted_members
from .routes import decodes
from .table import FieldInfo, FieldKind, FieldShape, Schema
from .text import job_id_fault


@fieldwise_init
struct Found(Copyable, Movable):
    """A field to blame, by its JSON-name path, and why."""

    var field: String
    """The path of the field, such as `spec.ports[1].hostPort`."""
    var reason: String
    """The fixed text of the 400."""


def join(prefix: String, name: String) -> String:
    """`name` under `prefix`: `spec.jobId`, or `name` alone at the top."""
    if prefix.byte_length() == 0:
        return name.copy()
    return prefix + "." + name


def _seen(numbers: List[Int], number: Int) -> Bool:
    for i in range(len(numbers)):
        if numbers[i] == number:
            return True
    return False


def check(schema: Schema, message: Int, object: JsonValue, prefix: String) -> Optional[Found]:
    """The first field of `object` (a message of `schema.messages[message]`), by
    its JSON-name path from `prefix`, that decoding would read wrongly, with the
    reason: a field given under both its names, or an integer field holding a
    JSON number that is not an exact integer (in a list, the element is named as
    `name[index]`; in a map, the map field). Keys that name no field are left to
    the decoding."""
    ref info = schema.messages[message]
    var members = sorted_members(object)
    var numbers = List[Int]()
    for m in range(len(members)):
        var at = info.lookup(members[m].key)
        if at < 0:
            continue
        ref field = info.fields[at]
        var path = join(prefix, field.json)
        if _seen(numbers, field.number):
            return Optional[Found](Found(path^, String(TWICE)))
        numbers.append(field.number)
        ref item = members[m].value
        var found = Optional[Found]()
        if item.is_array() and field.shape == FieldShape.LIST:
            for i in range(len(item.children)):
                found = check_element(
                    schema, field.kind, field.message, item.children[i], path + "[" + String(i) + "]"
                )
                if found:
                    break
        elif item.is_object() and field.shape == FieldShape.MAP:
            for i in range(len(item.children)):
                found = check_element(schema, field.value, field.message, item.children[i], path)
                if found:
                    break
        else:
            found = check_element(schema, field.kind, field.message, item, path)
        if found:
            return found^
    return None


def check_element(
    schema: Schema, kind: Int, message: String, item: JsonValue, path: String
) -> Optional[Found]:
    """`check` of one value of kind `kind` (of the message `message` when it
    holds one) at `path`."""
    if kind == FieldKind.MESSAGE and item.is_object():
        return check(schema, schema.find(message), item, path)
    if kind == FieldKind.INTEGER and item.is_number() and not is_exact_integer(item):
        return Optional[Found](Found(path.copy(), String(WRONG_VALUE)))
    return None


def decodes_member(message: String, key: String, item: JsonValue) -> Bool:
    """Whether the member `key: item` alone decodes as a field of `message`."""
    var single = JsonValue.empty_object()
    single.obj_keys.append(key.copy())
    single.children.append(item.copy())
    return decodes(message, single.serialize())


def locate(schema: Schema, message: Int, object: JsonValue, prefix: String) -> Optional[String]:
    """The path, by JSON names from `prefix`, of the first field of `object` (in
    key order) that does not decode on its own as a field of the message: an
    unknown key (named as it was written), or a value of the wrong kind. The
    search goes on into a singular message field and into each element of a list
    (`name[index]`), and stops at a map field, whose keys are values of the
    request. None when every field decodes on its own but not all together (two
    fields of one oneof)."""
    ref info = schema.messages[message]
    var members = sorted_members(object)
    for m in range(len(members)):
        ref key = members[m].key
        ref item = members[m].value
        if decodes_member(info.name, key, item):
            continue
        var at = info.lookup(key)
        if at < 0:
            return Optional[String](join(prefix, key))
        ref field = info.fields[at]
        var path = join(prefix, field.json)
        var deeper = Optional[String]()
        if item.is_array() and field.shape == FieldShape.LIST:
            deeper = first_bad_element(schema, info.name, key, field, item, path)
        elif field.shape != FieldShape.MAP:
            deeper = within(schema, field.kind, field.message, item, path)
        if deeper:
            return deeper^
        return Optional[String](path^)
    return None


def first_bad_element(
    schema: Schema,
    message: String,
    key: String,
    field: FieldInfo,
    items: JsonValue,
    path: String,
) -> Optional[String]:
    """The path of the first element of the list `items` (the value of `key` in
    `message`) that does not decode, as `path[index]`, or of the field inside it
    that does not."""
    for i in range(len(items.children)):
        var one = JsonValue.empty_array()
        one.children.append(items.children[i].copy())
        if decodes_member(message, key, one):
            continue
        var at = path + "[" + String(i) + "]"
        var deeper = within(schema, field.kind, field.message, items.children[i], at)
        if deeper:
            return deeper^
        return Optional[String](at^)
    return None


def within(
    schema: Schema, kind: Int, message: String, item: JsonValue, path: String
) -> Optional[String]:
    """The path inside a message value `item` of kind `kind` at `path` that does
    not decode."""
    if kind == FieldKind.MESSAGE and item.is_object():
        return locate(schema, schema.find(message), item, path)
    return None


def _member_naming(object: JsonValue, field: FieldInfo) -> Int:
    """The index of the member of `object` that names `field` (by its JSON name
    or its proto name); -1 when none does."""
    for i in range(len(object.obj_keys)):
        if object.obj_keys[i] == field.json or object.obj_keys[i] == field.name:
            return i
    return -1


def first_bad_id(schema: Schema, message: Int, object: JsonValue, prefix: String) -> Optional[String]:
    """The path of the first `job_id` of `object`, outside lists and maps, that
    is set and is not a job id, by JSON names from `prefix`, then `: ` and why
    it is not one (`job_id_fault`), as the service names a refused field with its
    reason. The fields are visited in the order of their numbers; a field is set
    when it is given and has presence, or is not at its default."""
    ref info = schema.messages[message]
    for f in range(len(info.fields)):
        ref field = info.fields[f]
        var at = _member_naming(object, field)
        if at < 0 or field.shape != FieldShape.SINGLE:
            continue
        ref item = object.children[at]
        var path = join(prefix, field.json)
        if field.kind == FieldKind.STRING and field.name == "job_id" and item.is_string():
            if field.explicit or item.text.byte_length() > 0:
                var fault = job_id_fault(item.text)
                if fault:
                    return Optional[String](path + ": " + fault.value())
        elif field.kind == FieldKind.MESSAGE and item.is_object():
            var inner = first_bad_id(schema, schema.find(field.message), item, path)
            if inner:
                return inner^
    return None

