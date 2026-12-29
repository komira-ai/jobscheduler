# =============================================================================
# mounts.mojo: readers of the JSON the engine prints for `inspect` and `info`:
# the mounts of a container, its labels, the options of a volume and the
# security options of the daemon.
#
# The port of `mount_entries`, `binds_read`, `unprivileged_binds`,
# `volumes_read`, `bind_of` and `volume_of` of
# crates/js-agent/src/cli_runtime/mod.rs, and the JSON the runtime reads with
# `serde_json` in `found`, `verify_scratch_volume` and `require_userns`.
#
# Difference from Rust: one reader gives every bind and volume entry of
# `.Mounts` (a bind or volume entry that lacks the fields of its kind makes the
# whole text unreadable, where Rust reads binds and volumes apart).
# =============================================================================

from json import JsonValue, parse_json_value, write_json_string
from js_types import TextMap

from js_agent_host.text import rust_trim, split_on


@fieldwise_init
struct MountEntry(Copyable, Movable):
    """One bind or volume entry of the `.Mounts` of an `inspect`."""

    var is_bind: Bool
    """A bind (else a volume); entries of other kinds are left out."""
    var source: String
    """A bind's source."""
    var destination: String
    """Where the job sees it."""
    var writable: Bool
    """`RW`."""
    var name: String
    """A volume's name."""
    var driver: String
    """A volume's driver."""
    var unprivileged: Bool
    """Whether a bind's `Options` list both `nosuid` and `nodev`."""


def _str(v: JsonValue, key: String) -> Optional[String]:
    """The string member `key` of the object `v`."""
    try:
        if v.is_object() and v.has(key) and v.get(key).is_string():
            return Optional[String](v.get(key).as_string())
    except:
        pass
    return None


def _bool(v: JsonValue, key: String) -> Optional[Bool]:
    """The boolean member `key` of the object `v`."""
    try:
        if v.is_object() and v.has(key) and v.get(key).is_bool():
            return Optional[Bool](v.get(key).as_bool())
    except:
        pass
    return None


def _unprivileged(entry: JsonValue) -> Bool:
    """Whether the `Options` of a bind, a list of strings, hold `nosuid` and
    `nodev`; a bind without them, or with a list that is not of strings, does
    not."""
    var seen_suid = False
    var seen_dev = False
    try:
        var options = entry.get("Options")
        if not options.is_array():
            return False
        for i in range(options.array_len()):
            var option = options.element_at(i)
            if not option.is_string():
                return False
            seen_suid = seen_suid or option.as_string() == "nosuid"
            seen_dev = seen_dev or option.as_string() == "nodev"
    except:
        return False
    return seen_suid and seen_dev


def read_mounts(text: String) -> Optional[List[MountEntry]]:
    """The bind and volume entries of the JSON `.Mounts` of an `inspect`
    (`null` is none); other kinds are left out. None when the text is not a
    list or `null`, an entry has no `Type`, or a bind or volume lacks the
    fields of its kind."""
    var out = List[MountEntry]()
    try:
        var doc = parse_json_value(rust_trim(text))
        if doc.is_null():
            return Optional[List[MountEntry]](out^)
        if not doc.is_array():
            return None
        for i in range(doc.array_len()):
            var entry = doc.element_at(i)
            var kind = _str(entry, "Type")
            if not kind:
                return None
            if kind.value() != "bind" and kind.value() != "volume":
                continue
            var is_bind = kind.value() == "bind"
            var destination = _str(entry, "Destination")
            var writable = _bool(entry, "RW")
            var source = _str(entry, "Source")
            var name = _str(entry, "Name")
            var driver = _str(entry, "Driver")
            if not destination or not writable:
                return None
            if is_bind and not source:
                return None
            if not is_bind and (not name or not driver):
                return None
            out.append(
                MountEntry(
                    is_bind,
                    source.or_else(String()),
                    destination.value(),
                    writable.value(),
                    name.or_else(String()),
                    driver.or_else(String()),
                    is_bind and _unprivileged(entry),
                )
            )
    except:
        return None
    return Optional[List[MountEntry]](out^)


def read_labels(text: String) -> Optional[TextMap]:
    """The labels of the JSON `{{json .Config.Labels}}` of an `inspect`:
    `null` is none; a text that is not an object of strings is unreadable."""
    var out = TextMap()
    try:
        var doc = parse_json_value(rust_trim(text))
        if doc.is_null():
            return Optional[TextMap](out^)
        if not doc.is_object():
            return None
        for i in range(doc.num_members()):
            var value = doc.value_at(i)
            if not value.is_string():
                return None
            _ = out.insert(doc.key_at(i), value.as_string())
    except:
        return None
    return Optional[TextMap](out^)


def canonical_options(text: String) -> Optional[String]:
    """The JSON object of strings in `text` written with its keys in order and
    no space: what `volume inspect` prints as `.Options`, comparable with
    `scratch_volume_options`. None when the text is not such an object."""
    var sorted = TextMap()
    try:
        var doc = parse_json_value(rust_trim(text))
        if not doc.is_object():
            return None
        for i in range(doc.num_members()):
            var value = doc.value_at(i)
            if not value.is_string():
                return None
            _ = sorted.insert(doc.key_at(i), value.as_string())
    except:
        return None
    var buf = List[UInt8]()
    buf.append(UInt8(ord("{")))
    var keys = sorted.keys()
    var values = sorted.values()
    for i in range(len(keys)):
        if i > 0:
            buf.append(UInt8(ord(",")))
        write_json_string(buf, keys[i])
        buf.append(UInt8(ord(":")))
        write_json_string(buf, values[i])
    buf.append(UInt8(ord("}")))
    return Optional[String](String(unsafe_from_utf8=Span(buf)))


def names_userns(text: String) -> Optional[Bool]:
    """Whether the JSON `{{json .SecurityOptions}}` of the daemon (a list of
    strings, or `null`) holds a `name=userns` entry; None when it is neither."""
    var found = False
    try:
        var doc = parse_json_value(rust_trim(text))
        if doc.is_null():
            return Optional[Bool](False)
        if not doc.is_array():
            return None
        for i in range(doc.array_len()):
            var option = doc.element_at(i)
            if not option.is_string():
                return None
            for part in split_on(option.as_string(), UInt8(ord(","))):
                found = found or part == "name=userns"
    except:
        return None
    return Optional[Bool](found)
