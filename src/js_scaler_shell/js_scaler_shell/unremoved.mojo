# =============================================================================
# unremoved.mojo: the hosts the registry refused to remove: `<state file>.scaler.unremoved`.
#
# The port of crates/js-lease-server/src/scaler/unremoved.rs. With a state store
# no such file is read or written: the same text is the key
# `acquires/scaler/unremoved` (the `kept` module).
#
# The scaler's shell keeps the hosts of machines that are confirmed gone and that
# the registry still holds (a lease is booked on them) and tries to remove them at
# every tick. This file keeps that set across a restart, so that the first tick
# after it tries again.
#
# The text is one JSON object, `{"version":1,"hosts":[...]}` with the host ids in
# order, each once. It is written whole (`replace`): a reader refuses a file anyone
# else can use, one of another version and one that is not this list, because
# reading a damaged file as an empty list would drop the retries without a word.
# No file is an empty list.
# =============================================================================

from json import JsonValue, parse_json_value

from js_config.refusal import StartupError
from js_config.secret import is_utf8
from js_scaler import set_insert

from .replace import IoError, read_if_present, replace

# The flag the refusals name: the file lives beside the state file.
comptime _FLAG = "--state-file"

# The version of the file. A reader refuses any other.
comptime UNREMOVED_VERSION = 1


@fieldwise_init
struct DecodeError(Copyable, Movable, Equatable, Writable):
    """What is wrong with the text of an unremoved-hosts file."""

    var reason: String

    def __eq__(self, other: Self) -> Bool:
        return self.reason == other.reason

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


def encode(hosts: List[String]) -> String:
    """The text of a file that lists `hosts`: in order, each once."""
    var sorted = List[String]()
    for ref host in hosts:
        _ = set_insert(sorted, host.copy())
    var listed = JsonValue.empty_array()
    try:
        for ref host in sorted:
            listed.push(JsonValue.from_string(host.copy()))
    except:
        pass
    return String('{"version":', UNREMOVED_VERSION, ',"hosts":', listed.serialize(), "}")


def _version_of(value: JsonValue) -> Optional[UInt64]:
    """The `version` member of an object, when it is an unsigned integer."""
    if not value.is_object() or not value.has("version"):
        return None
    try:
        var found = value.get("version")
        if found.is_integral_number():
            return Optional[UInt64](found.as_uint64())
    except:
        pass
    return None


def decode(text: String) raises DecodeError -> List[String]:
    """The hosts a file's text lists, sorted and without duplicates.

    Raises:
        `DecodeError` for text that is not JSON, a version other than 1 (spelled
        `version Some(2), this reader reads 1`, or `None` for none), and a `hosts`
        member that is missing or is not a list of text. The text of these two
        refusals is this port's own (`missing field `hosts``, `invalid type: `hosts`
        is not a list of text`); Rust returns serde's text, which names the value found.
    """
    var value = JsonValue()
    try:
        value = parse_json_value(text)
    except e:
        raise DecodeError(String(e))
    var found = _version_of(value)
    if not found or found.value() != UInt64(UNREMOVED_VERSION):
        var shown = String("None")
        if found:
            shown = String("Some(", found.value(), ")")
        raise DecodeError(String("version ", shown, ", this reader reads ", UNREMOVED_VERSION))
    if not value.has("hosts"):
        raise DecodeError(String("missing field `hosts`"))
    var hosts = _hosts_of(value)
    if not hosts:
        raise DecodeError(String("invalid type: `hosts` is not a list of text"))
    return hosts.take()


def _hosts_of(value: JsonValue) -> Optional[List[String]]:
    """The `hosts` member of an object as sorted unique text; none when it is not
    a list of text."""
    var hosts = List[String]()
    try:
        var listed = value.get("hosts")
        if not listed.is_array():
            return None
        for i in range(listed.array_len()):
            var item = listed.element_at(i)
            if not item.is_string():
                return None
            _ = set_insert(hosts, item.as_string())
    except:
        return None
    return Optional[List[String]](hosts^)


struct UnremovedFile(Copyable, Movable):
    """Where the hosts the registry refused to remove are kept."""

    var _path: String

    def __init__(out self, path: String):
        """The file at `path`."""
        self._path = path.copy()

    def load(self) raises StartupError -> List[String]:
        """The hosts in the file; none when there is no file.

        Raises:
            `StartupError` naming `--state-file` and the file when it is not
            owner-only, cannot be read, is not text, is of another version, or is
            not a list of hosts: the scaler does not start on a file it cannot
            read.
        """
        var bytes = Optional[List[UInt8]]()
        try:
            bytes = read_if_present(self._path)
        except e:
            raise StartupError.new(_FLAG, e.text)
        if not bytes:
            return List[String]()
        var why = String()
        if not is_utf8(bytes.value()):
            why = "it is not text"
        else:
            try:
                return decode(String(unsafe_from_utf8=Span(bytes.value())))
            except e:
                why = e.reason.copy()
        raise StartupError.new(
            _FLAG, self._path + " is not a valid scaler unremoved-hosts file: " + why
        )

    def save(self, hosts: List[String]) raises IoError:
        """Replaces the file with `hosts`, all of them.

        Raises:
            `IoError` when the file could not be written; the old file is then
            still there.
        """
        var text = encode(hosts)
        var bytes = List[UInt8]()
        bytes.extend(Span(text.as_bytes()))
        replace(self._path, bytes)
