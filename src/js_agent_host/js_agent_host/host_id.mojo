# =============================================================================
# host_id.mojo: `--host-id-from-facts`: the id hostkeeper's daemon wrote to its
# facts file.
#
# The port of crates/js-agent/src/cli/host_id.rs (`host_id_of`, `read_facts`,
# `FactsError`). The facts file is one JSON object, written whole by rename,
# such as `{"schema":1,"host_id":"web-04","host_group":"web"}`. It is trusted
# like a flags file: a regular file (a link is followed), owned by root or the
# user running the agent, not writable by group or others, at most
# `flags_file.MAX_BYTES` of UTF-8. `schema` must be the integer `SCHEMA`;
# fields this agent does not know are ignored. `host_id` must be an id the
# hello accepts (`js_types.HostId`). A file that cannot be used is an error,
# never a silent fall back to the machine-id default: the host would then
# register under an id other than the one asked for.
#
# Differences from Rust: the reason of a `NOT_JSON` error is komira's `json`
# parse text (`JsonError: unexpected end of input at line 1, byte column 1`),
# not serde_json's; a member named twice reads as its LAST value, as serde's
# map does (the members are walked in order, `JsonValue.get` would give the
# first); `schema` reads as serde's `as_u64`: a JSON number that is integral
# (no `.`, `e` or `E`), not negative, and fits a `u64`; anything else (a
# string, `1.0`, `1e0`, `-1`) is `SCHEMA_MISSING`; a file that cannot be read
# says what komira's call said, not the C library's text.
# =============================================================================

from json import JsonValue, parse_json_value

from js_types import HostId

from .flags_file import MAX_BYTES
from .seams import FileFacts, FileReader
from .text import is_utf8, octal

comptime SCHEMA: UInt64 = 1
"""The facts file schema this agent reads."""


@fieldwise_init
struct FactsErrorKind(Equatable, ImplicitlyCopyable, Movable):
    """Why a facts file was refused: its kind. `UNREADABLE`: it cannot be
    read. `NOT_REGULAR`: it is not a regular file. `WRITABLE`: group or others
    can write it. `OWNER`: it is neither root's nor the agent's user's.
    `TOO_LARGE`: larger than `MAX_BYTES`. `NOT_UTF8`: not text. `NOT_JSON`:
    not JSON. `NOT_OBJECT`: JSON but not an object. `SCHEMA_MISSING`: no
    `schema` that is an integer. `SCHEMA_REFUSED`: a `schema` other than
    `SCHEMA`. `HOST_ID_MISSING`: no `host_id`. `HOST_ID_NOT_STRING`: the
    `host_id` is not a string. `HOST_ID_REFUSED`: the `host_id` is not an id
    the hello accepts."""

    var _kind: Int

    comptime UNREADABLE = FactsErrorKind(1)
    comptime NOT_REGULAR = FactsErrorKind(2)
    comptime WRITABLE = FactsErrorKind(3)
    comptime OWNER = FactsErrorKind(4)
    comptime TOO_LARGE = FactsErrorKind(5)
    comptime NOT_UTF8 = FactsErrorKind(6)
    comptime NOT_JSON = FactsErrorKind(7)
    comptime NOT_OBJECT = FactsErrorKind(8)
    comptime SCHEMA_MISSING = FactsErrorKind(9)
    comptime SCHEMA_REFUSED = FactsErrorKind(10)
    comptime HOST_ID_MISSING = FactsErrorKind(11)
    comptime HOST_ID_NOT_STRING = FactsErrorKind(12)
    comptime HOST_ID_REFUSED = FactsErrorKind(13)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct FactsError(Copyable, Movable, Writable):
    """Why a facts file was refused. The text names the flag and the file, and
    says why."""

    var kind: FactsErrorKind
    """Which rule was broken."""
    var message: String
    """The whole text of the error."""

    def __init__(out self, kind: FactsErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def _read_facts[
    R: FileReader
](path: String, euid: UInt32, files: R) raises FactsError -> String:
    """The `host_id` of the facts file at `path`."""
    var named = "--host-id-from-facts " + path
    var facts: FileFacts
    try:
        facts = files.facts(path)
    except e:
        raise FactsError(
            FactsErrorKind.UNREADABLE,
            named + ": cannot be read: " + e.message,
        )
    if not facts.regular:
        raise FactsError(
            FactsErrorKind.NOT_REGULAR, named + ": not a regular file"
        )
    if (facts.mode & 0o022) != 0:
        raise FactsError(
            FactsErrorKind.WRITABLE,
            named
            + ": writable by group or others (mode "
            + octal(facts.mode, 4)
            + ")",
        )
    if facts.uid != euid and facts.uid != 0:
        raise FactsError(
            FactsErrorKind.OWNER,
            named
            + ": owned by uid "
            + String(Int(facts.uid))
            + ", not root or the agent's user",
        )
    if UInt64(len(facts.bytes)) > MAX_BYTES:
        raise FactsError(
            FactsErrorKind.TOO_LARGE,
            named + ": larger than " + String(MAX_BYTES) + " bytes",
        )
    if not is_utf8(Span(facts.bytes)):
        raise FactsError(FactsErrorKind.NOT_UTF8, named + ": not UTF-8")
    var text = String(unsafe_from_utf8=Span(facts.bytes))
    var value = JsonValue()
    try:
        value = parse_json_value(text)
    except e:
        raise FactsError(
            FactsErrorKind.NOT_JSON, named + ": not JSON: " + String(e)
        )
    if not value.is_object():
        raise FactsError(
            FactsErrorKind.NOT_OBJECT, named + ": not a JSON object"
        )
    # A member named twice reads as its last value, as serde's map does.
    var schema = JsonValue()
    var has_schema = False
    var id = JsonValue()
    var has_id = False
    try:
        for i in range(value.num_members()):
            var key = value.key_at(i)
            if key == "schema":
                schema = value.value_at(i)
                has_schema = True
            elif key == "host_id":
                id = value.value_at(i)
                has_id = True
    except e:
        raise FactsError(
            FactsErrorKind.NOT_JSON, named + ": not JSON: " + String(e)
        )
    var found = UInt64(0)
    var is_number = False
    if has_schema and schema.is_integral_number():
        try:
            found = schema.as_uint64()
            is_number = True
        except e:
            is_number = False
    if not is_number:
        raise FactsError(
            FactsErrorKind.SCHEMA_MISSING,
            named + ": schema missing or not an integer",
        )
    if found != SCHEMA:
        raise FactsError(
            FactsErrorKind.SCHEMA_REFUSED,
            named
            + ": schema "
            + String(found)
            + ", this agent reads "
            + String(SCHEMA),
        )
    if not has_id:
        raise FactsError(
            FactsErrorKind.HOST_ID_MISSING, named + ": host_id missing"
        )
    if not id.is_string():
        raise FactsError(
            FactsErrorKind.HOST_ID_NOT_STRING,
            named + ": host_id is not a string",
        )
    var name = String()
    try:
        name = id.as_string()
    except e:
        raise FactsError(
            FactsErrorKind.HOST_ID_NOT_STRING,
            named + ": host_id is not a string",
        )
    try:
        _ = HostId.new(name)
    except e:
        raise FactsError(
            FactsErrorKind.HOST_ID_REFUSED,
            named + ": host_id: " + String(e),
        )
    return name^


def host_id_of[
    R: FileReader
](
    host_id: Optional[String],
    from_facts: Optional[String],
    euid: UInt32,
    files: R,
) raises FactsError -> Optional[String]:
    """The host id of a `--host-id` and a `--host-id-from-facts` (at most one
    is given): the `host_id` of the facts file when one is named (read with
    `files` as the file's owner `euid` judges it), else the id given, else
    none. The agent's flags and the cordon verb's both resolve through it.

    Raises a `FactsError` when the facts file cannot be used."""
    if from_facts:
        return Optional[String](_read_facts(from_facts.value(), euid, files))
    return host_id.copy()
