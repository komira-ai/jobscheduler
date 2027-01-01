# =============================================================================
# binding_file.mojo: the bindings kept in a file beside the state file: one TOML
# document, `version` and a `[[host]]` table for each binding, written whole
# through a temporary file and renamed, and read with the keys it does not know
# ignored.
#
# The port of `Document`, `load`, `parse`, `render` and `replace` of
# crates/js-lease-server/src/agent_state.rs.
#
# ```toml
# version = 1
#
# [[host]]
# id = "builder-7"
# credential = "<64 hex digits: the digest of the credential the host was admitted with>"
# instance_provider = "aws"      # with instance_id, when the first hello named one
# instance_id = "i-0abc"
# taint_reason = "residue"       # when the host reported a taint
# taint_run_id = "run-3-1"       # optional, with taint_reason
# taint_check = "tmp-files"      # optional, with taint_reason
# cordon_until_ms = 1760000000000 # when the host is cordoned: when the cordon lapses
# ```
#
# Differences from the Rust code:
# - The TOML text is written by hand, since komira's writer does not write an
#   array of tables.
# - The file is written through komira's `write_file_atomic` (a temporary file
#   renamed over it, the directory synced); it is made with the process's
#   default mode, not owner-only, and read without a check of its owner and
#   mode.
# =============================================================================

from std.os.path import exists
from std.pathlib import Path

from fs.atomic_write import write_file_atomic
from js_registry import Binding
from js_registry.ordered import OrderedMap
from js_types import HostId
from toml import TomlValue, parse_toml

from .binding_value import BindingEntry, BindingError


comptime VERSION: UInt64 = 1
"""The version this build writes."""




def _escape_of(byte: UInt8) -> Optional[String]:
    """The escape a TOML basic string writes for `byte`, or none for a byte
    it holds as it is (every byte of 0x80 and above among them)."""
    if byte == 0x22:
        return String('\\"')
    if byte == 0x5C:
        return String("\\\\")
    if byte == 0x0A:
        return String("\\n")
    if byte == 0x0D:
        return String("\\r")
    if byte == 0x09:
        return String("\\t")
    if byte < 0x20 or byte == 0x7F:
        var hex = "0123456789abcdef"
        return "\\u00" + String(hex[byte = Int(byte >> 4)]) + String(hex[byte = Int(byte & 0xF)])
    return None


def _escaped(text: String) -> String:
    """`text` as a TOML basic string. Each run of bytes that needs no escape is
    copied as it is, so a character of several UTF-8 bytes is written as the
    same bytes; every byte escaped is ASCII, so no cut falls inside one."""
    var out = String('"')
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        var escape = _escape_of(bytes[i])
        if escape:
            out += String(text[byte=start:i])
            out += escape.value()
            start = i + 1
    out += String(text[byte=start:])
    out += '"'
    return out^


def render(bindings: OrderedMap[HostId, Binding]) -> String:
    """The text of the file that holds `bindings`."""
    var out = String("version = ") + String(VERSION) + "\n"
    for i in range(len(bindings)):
        var entry = BindingEntry(bindings.value_at(i))
        out += "\n[[host]]\n"
        out += "id = " + _escaped(String(bindings.key_at(i).as_str())) + "\n"
        out += "credential = " + _escaped(entry.credential) + "\n"
        if entry.instance_provider:
            out += "instance_provider = " + _escaped(entry.instance_provider.value()) + "\n"
        if entry.instance_id:
            out += "instance_id = " + _escaped(entry.instance_id.value()) + "\n"
        if entry.taint_reason:
            out += "taint_reason = " + _escaped(entry.taint_reason.value()) + "\n"
        if entry.taint_run_id:
            out += "taint_run_id = " + _escaped(entry.taint_run_id.value()) + "\n"
        if entry.taint_check:
            out += "taint_check = " + _escaped(entry.taint_check.value()) + "\n"
        if entry.cordon_until_ms:
            out += "cordon_until_ms = " + String(entry.cordon_until_ms.value()) + "\n"
    return out^


def _toml_text(table: TomlValue, name: String) raises -> Optional[String]:
    if not table.has(name):
        return Optional[String]()
    return Optional[String](table.get(name).as_string())


def _parsed(text: String) raises -> OrderedMap[HostId, Binding]:
    """`parse`, raising the plain `Error` of whatever is wrong."""
    var bindings = OrderedMap[HostId, Binding]()
    var document = parse_toml(text.as_bytes())
    _ = document.get("version").as_int()
    if not document.has("host"):
        return bindings^
    var hosts = document.get("host").copy()
    for i in range(len(hosts)):
        var table = hosts.at(i).copy()
        var cordon = Optional[UInt64]()
        if table.has("cordon_until_ms"):
            var ms = table.get("cordon_until_ms").as_int()
            if ms < 0:
                raise Error("cordon_until_ms is negative")
            cordon = Optional[UInt64](UInt64(ms))
        var entry = BindingEntry(
            table.get("credential").as_string(),
            _toml_text(table, "instance_provider"),
            _toml_text(table, "instance_id"),
            _toml_text(table, "taint_reason"),
            _toml_text(table, "taint_run_id"),
            _toml_text(table, "taint_check"),
            cordon,
        )
        var id = table.get("id").as_string()
        var reason = String()
        var made = Optional[Tuple[HostId, Binding]]()
        try:
            made = Optional[Tuple[HostId, Binding]](entry^.into_binding(id))
        except e:
            reason = e.message.copy()
        if not made:
            raise Error(reason)
        var found = made.take()
        if bindings.contains(found[0]):
            raise Error("a host id is listed twice")
        bindings.insert(found[0].copy(), found[1].copy())
    return bindings^


def parse(text: String) raises BindingError -> OrderedMap[HostId, Binding]:
    """The bindings a file's text holds, or what is wrong with it."""
    try:
        return _parsed(text)
    except e:
        raise BindingError(String(e))


def load(path: String) raises BindingError -> OrderedMap[HostId, Binding]:
    """The bindings of the file at `path`; none when there is no file. A file
    that cannot be read as written is a refusal rather than a start with no
    bindings, which would reopen the gap it exists to close."""
    if not exists(path):
        return OrderedMap[HostId, Binding]()
    var text: String
    try:
        text = Path(path).read_text()
    except e:
        raise BindingError(path + ": " + String(e))
    try:
        return parse(text)
    except e:
        raise BindingError(path + " is not a valid agent state file: " + e.message)


def replace(path: String, text: String) raises BindingError:
    """Replaces the file at `path` with `text`, written beside it and renamed
    over it, so a reader sees the old file or the new one."""
    try:
        write_file_atomic(path, text.as_bytes())
    except e:
        raise BindingError(String(e))
