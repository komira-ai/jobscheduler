# =============================================================================
# pool_file.mojo: the pool file of `--agent-pool-config`: what an operator
# decides about the hosts that register themselves.
#
# The port of `crates/js-lease-server/src/agent_pool.rs`. `parse_pool_file`
# reads the text of one pool file (TOML, unknown keys refused) into a
# `PoolFile`, checking in Rust's order; `read_pool_file` reads the file first.
# Every refusal is Rust's text, word for word.
#
# What differs from the Rust server:
#   - Rust's `toml` crate reads the file into serde structs and its error shows
#     the line and column of the key or value at fault. komira's `toml` gives
#     the tree and the place of a syntax error only, so this module reads the
#     tree key by key in document order (as serde does) and finds the line of
#     a key or value in the text itself, to write the same error form:
#         TOML parse error at line L, column C
#           |
#         L | the line
#           |  ^^^
#         the message
#     A syntax error keeps komira's message; unknown field, missing field and
#     type errors have serde's messages. A missing field of the file has no line
#     to show; one of `[shape]` is shown at the shape table, as the toml crate
#     gives a spanless error the span of its table.
#   - Rust logs the surplus and deprecated-key warnings when it reads the
#     file. This module has no log: the `PoolFile` carries them
#     (`surplus`, `deprecated`) for the caller to print.
#   - `parse_pool_file_with(text, mixed)` is the port of Rust's test hook
#     `parse_with`: with `mixed` true every class name reads as one class that
#     books part of a host, which no file can name today.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from js_types import (
    Admission,
    ClassId,
    Dims,
    ExecMode,
    MemoryPercent,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
)

from js_config.keys import pool_file_keys, pool_file_shape_keys
from js_config.numbers import MIXED_UNSERVED
from js_config.pool_settings import (
    CAPABILITIES_TOO_LONG,
    DEFAULT_GRACE_MS,
    DEFAULT_HEARTBEAT_INTERVAL_MS,
    DEFAULT_LOST_RETENTION_MS,
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_GPUS,
    MAX_MACHINES,
    MAX_MEMORY_BYTES,
    PoolSettings,
    WholeNode,
    capabilities_fit,
    share_class,
    shipped_class,
)
from js_config.duration import parse_duration
from js_config.refusal import BadValue, StartupError
from js_config.secret import SecretFiles
from js_config.text import joined, quoted

comptime POOL_FILE_FLAG = "--agent-pool-config"
"""The flag that names a pool file; the place of every refusal of `read_pool_file`."""

comptime WHOLE_NEEDS_MACHINES = "max_machines: required for a whole-node class, whose max_whole_node is counted from it"
"""Why a pool of the whole-node class that leaves `max_machines` out is
refused: its `max_whole_node` defaults to the machine count and is checked
against it."""

comptime DRAIN_AFTER_DEPRECATED = "drain_after is deprecated and does nothing: a whole-node request reserves a host at once (drop the key)"
"""The warning for a pool file that sets `drain_after`."""

comptime MAX_RESERVE_ATTEMPTS_DEPRECATED = "max_reserve_attempts is deprecated and does nothing: a reservation is never given up (drop the key)"
"""The warning for a pool file that sets `max_reserve_attempts`."""

comptime MIXED_CLASS_NAME = "mixed"
"""The id of the class every name reads as under `parse_pool_file_with(text,
True)`."""

comptime _MAX_U32 = UInt64(4294967295)


struct PoolFile(Copyable, Movable):
    """A pool file as read: the pool, and whether the file names
    `join_token_file`, a key that is accepted and not read."""

    var pool: PoolSettings
    """The pool the file describes."""
    var names_join_token_file: Bool
    """Whether the file names `join_token_file`."""
    var deprecated: List[String]
    """One warning for each deprecated key the file sets, `drain_after` then
    `max_reserve_attempts`: each still loads and does nothing."""
    var surplus: Optional[String]
    """The warning for a dedicated pool that allows fewer whole hosts than
    machines, when it does: the surplus hosts would serve nothing."""

    def __init__(
        out self,
        var pool: PoolSettings,
        names_join_token_file: Bool,
        var deprecated: List[String],
        var surplus: Optional[String],
    ):
        """A pool file read: `pool`, whether it names `join_token_file`, and
        its warnings."""
        self.pool = pool^
        self.names_join_token_file = names_join_token_file
        self.deprecated = deprecated^
        self.surplus = surplus^


# --- the text, and where a key is in it --------------------------------------


struct _Source(Copyable, Movable):
    """The lines of the file's text, to show the line a refusal is at."""

    var lines: List[String]

    def __init__(out self, text: String):
        self.lines = List[String]()
        var current = List[UInt8]()
        for b in text.as_bytes():
            if b == 10:
                self._push(current)
                current = List[UInt8]()
            else:
                current.append(b)
        self._push(current)

    def _push(mut self, mut bytes: List[UInt8]):
        if len(bytes) > 0 and bytes[len(bytes) - 1] == 13:
            _ = bytes.pop()
        self.lines.append(String(unsafe_from_utf8=Span(bytes)))


@fieldwise_init
struct _Spot(Copyable, Movable):
    """Where a span starts: a 0-based line, a 1-based column in characters,
    and the length of the span in characters."""

    var line: Int
    var column: Int
    var length: Int


def _slice(text: String, start: Int, end: Int) -> String:
    """The bytes `start` up to `end` of `text`."""
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(start, end):
        out.append(bytes[i])
    return String(unsafe_from_utf8=Span(out))


def _chars(text: String) -> Int:
    """The number of characters of `text`."""
    var n = 0
    for b in text.as_bytes():
        if (b & 0xC0) != 0x80:
            n += 1
    return n


def _repeat(unit: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += unit
    return out^


def _is_blank(b: UInt8) -> Bool:
    return b == 32 or b == 9


def _value_end(bytes: Span[UInt8, _], start: Int) -> Int:
    """The byte after the value that starts at `start` of a line."""
    var n = len(bytes)
    var quote = UInt8(0)
    if start < n:
        quote = bytes[start]
    var j = start + 1
    if quote == 34:
        while j < n and bytes[j] != 34:
            if bytes[j] == 92:
                j += 1
            j += 1
        return min(j + 1, n)
    if quote == 39:
        while j < n and bytes[j] != 39:
            j += 1
        return min(j + 1, n)
    j = start
    while j < n and not _is_blank(bytes[j]) and bytes[j] != 35:
        j += 1
    return j


def _chars_before(bytes: Span[UInt8, _], end: Int) -> Int:
    var n = 0
    for i in range(end):
        if (bytes[i] & 0xC0) != 0x80:
            n += 1
    return n


def _locate(
    src: _Source, table: String, key: String, value: Bool
) -> Optional[_Spot]:
    """The place of `key` in the table called `table` (empty for the top of
    the file): the key itself, or its value. A key that is not at the start
    of a line of its table (a dotted key, an inline table) is found as text."""
    var current = String()
    for i in range(len(src.lines)):
        var line = src.lines[i].copy()
        var bytes = line.as_bytes()
        var n = len(bytes)
        var p = 0
        while p < n and _is_blank(bytes[p]):
            p += 1
        if p >= n or bytes[p] == 35:
            continue
        if bytes[p] == 91:
            var q = p
            while q < n and bytes[q] == 91:
                q += 1
            var start = q
            while q < n and bytes[q] != 93 and bytes[q] != 35:
                q += 1
            var stop = q
            while stop > start and _is_blank(bytes[stop - 1]):
                stop -= 1
            current = _slice(line, start, stop)
            continue
        if current != table:
            continue
        var k = p
        while k < n and not _is_blank(bytes[k]) and bytes[k] != 61:
            k += 1
        if _slice(line, p, k) != key:
            continue
        var e = k
        while e < n and _is_blank(bytes[e]):
            e += 1
        if e >= n or bytes[e] != 61:
            continue
        if not value:
            return _Spot(i, _chars_before(bytes, p) + 1, _chars(key))
        var v = e + 1
        while v < n and _is_blank(bytes[v]):
            v += 1
        var stop = _value_end(bytes, v)
        return _Spot(
            i, _chars_before(bytes, v) + 1, _chars(_slice(line, v, stop))
        )
    for i in range(len(src.lines)):
        var at = src.lines[i].find(key)
        if at >= 0:
            var bytes = src.lines[i].as_bytes()
            return _Spot(i, _chars_before(bytes, at) + 1, _chars(key))
    return None


def _digits(n: Int) -> Int:
    var count = 1
    var rest = n
    while rest >= 10:
        rest = rest // 10
        count += 1
    return count


def _snippet(src: _Source, line: Int, column: Int, length: Int, message: String) -> String:
    """A refusal in the form of the toml crate's: where, the line, a mark under
    the span, and the message."""
    var shown = line + 1
    var gutter = _repeat(" ", _digits(shown) + 1)
    var marks = length
    if marks < 1:
        marks = 1
    var text = String("TOML parse error at line ", shown, ", column ", column, "\n")
    text += gutter + "|\n"
    text += String(shown) + " | " + src.lines[line] + "\n"
    text += gutter + "|" + _repeat(" ", column) + _repeat("^", marks) + "\n"
    text += message + "\n"
    return text^


def _fail(
    src: _Source, table: String, key: String, value: Bool, message: String
) -> BadValue:
    """The refusal of `key` of `table`, at its key or at its value."""
    var spot = _locate(src, table, key, value)
    if spot:
        var at = spot.value().copy()
        return BadValue(_snippet(src, at.line, at.column, at.length, message))
    return BadValue(message + "\n")


# --- the tree, as the serde structs read it ------------------------------------


def _get(table: TomlValue, key: String) -> TomlValue:
    var item = TomlValue(TomlKind.TABLE)
    try:
        item = table.get(key).copy()
    except:
        pass
    return item^


def _keys_of(table: TomlValue) -> List[String]:
    var names = List[String]()
    try:
        names = table.keys()
    except:
        pass
    return names^


def _text_of(value: TomlValue) -> String:
    var text = String()
    try:
        text = value.as_string()
    except:
        pass
    return text^


def _int_of(value: TomlValue) -> Int64:
    var n = Int64(0)
    try:
        n = value.as_int()
    except:
        pass
    return n


def _bool_of(value: TomlValue) -> Bool:
    var flag = False
    try:
        flag = value.as_bool()
    except:
        pass
    return flag


def _float_of(value: TomlValue) -> Float64:
    var x = Float64(0.0)
    try:
        x = value.as_float()
    except:
        pass
    return x


def _float_text(x: Float64) -> String:
    """A float as Rust's `{}` writes it: `1.0` is `1`."""
    var text = String(x)
    if text.endswith(".0"):
        return _slice(text, 0, text.byte_length() - 2)
    return text^


def _unexpected(value: TomlValue) -> String:
    """What serde says it found: `integer `5``, `string "x"`, `map`."""
    var kind = value.kind()
    if kind == TomlKind.STRING:
        return "string " + quoted(_text_of(value))
    if kind == TomlKind.INTEGER:
        return "integer `" + String(_int_of(value)) + "`"
    if kind == TomlKind.FLOAT:
        return "floating point `" + _float_text(_float_of(value)) + "`"
    if kind == TomlKind.BOOLEAN:
        return "boolean `" + String(_bool_of(value)).lower() + "`"
    if kind == TomlKind.ARRAY:
        return "sequence"
    if kind == TomlKind.TABLE:
        return "map"
    return "datetime"


def _unknown_field(key: String, known: List[String]) -> String:
    """serde's refusal of a key a struct does not have."""
    # Refused, never warned, as Rust refuses it: `deny_unknown_fields`
    # (crates/js-lease-server/src/agent_pool.rs:30 and :104).
    var text = "unknown field `" + key + "`, expected "
    var each = List[String]()
    for name in known:
        each.append("`" + name + "`")
    return text + "one of " + joined(each, ", ")


def _string(
    value: TomlValue, src: _Source, table: String, key: String, wanted: String
) raises BadValue -> String:
    if value.kind() != TomlKind.STRING:
        var said = "invalid type: " + _unexpected(value) + ", expected " + wanted
        raise _fail(src, table, key, True, said)
    return _text_of(value)


def _unsigned(
    value: TomlValue,
    src: _Source,
    table: String,
    key: String,
    wanted: String,
    most: UInt64,
) raises BadValue -> UInt64:
    if value.kind() != TomlKind.INTEGER:
        var said = "invalid type: " + _unexpected(value) + ", expected " + wanted
        raise _fail(src, table, key, True, said)
    var n = _int_of(value)
    if n < 0 or UInt64(n) > most:
        var said = "invalid value: " + _unexpected(value) + ", expected " + wanted
        raise _fail(src, table, key, True, said)
    return UInt64(n)


def _flag(
    value: TomlValue, src: _Source, table: String, key: String
) raises BadValue -> Bool:
    if value.kind() != TomlKind.BOOLEAN:
        var said = "invalid type: " + _unexpected(value) + ", expected a boolean"
        raise _fail(src, table, key, True, said)
    return _bool_of(value)


struct _Raw(Copyable, Movable):
    """The file as written: every key of a pool file and of its `[shape]`."""

    var name: Optional[String]
    var class_name: Optional[String]
    var max_machines: Optional[UInt64]
    var shape_given: Bool
    var cpu_millis: Optional[UInt64]
    var memory_bytes: Optional[UInt64]
    var gpus: UInt64
    var gpu_class: Optional[String]
    var disk_bytes: UInt64
    var memory_percent: Optional[UInt64]
    var capabilities: TextMap
    var heartbeat_interval: Optional[String]
    var grace: Optional[String]
    var lost_retention: Optional[String]
    var exec_name: Optional[String]
    var max_whole_node: Optional[UInt64]
    var max_draining: Optional[UInt64]
    var max_whole_node_per_consumer: Optional[UInt64]
    var keep_for_ordinary: Optional[UInt64]
    var allow_last_capable: Optional[Bool]
    var drain_after: Optional[String]
    var drain_deadline: Optional[String]
    var reserve_backoff: Optional[String]
    var max_reserve_attempts: Optional[UInt64]
    var prepare_timeout: Optional[String]
    var max_replace: Optional[UInt64]
    var regain_grace: Optional[String]
    var share_class_name: Optional[String]
    var join_token_file: Bool

    def __init__(out self):
        self.name = None
        self.class_name = None
        self.max_machines = None
        self.shape_given = False
        self.cpu_millis = None
        self.memory_bytes = None
        self.gpus = 0
        self.gpu_class = None
        self.disk_bytes = 0
        self.memory_percent = None
        self.capabilities = TextMap()
        self.heartbeat_interval = None
        self.grace = None
        self.lost_retention = None
        self.exec_name = None
        self.max_whole_node = None
        self.max_draining = None
        self.max_whole_node_per_consumer = None
        self.keep_for_ordinary = None
        self.allow_last_capable = None
        self.drain_after = None
        self.drain_deadline = None
        self.reserve_backoff = None
        self.max_reserve_attempts = None
        self.prepare_timeout = None
        self.max_replace = None
        self.regain_grace = None
        self.share_class_name = None
        self.join_token_file = False

    def sets_whole_node_keys(self) -> Bool:
        """Whether the file sets any whole-node key."""
        return (
            Bool(self.max_whole_node)
            or Bool(self.max_draining)
            or Bool(self.max_whole_node_per_consumer)
            or Bool(self.keep_for_ordinary)
            or Bool(self.allow_last_capable)
            or Bool(self.drain_after)
            or Bool(self.drain_deadline)
            or Bool(self.reserve_backoff)
            or Bool(self.max_reserve_attempts)
            or Bool(self.prepare_timeout)
            or Bool(self.max_replace)
            or Bool(self.regain_grace)
        )


def _brace_end(bytes: Span[UInt8, _], open: Int) -> Int:
    """The byte after the `}` that closes the `{` at `open` on this line, or
    the end of the line when the table goes on past it."""
    var n = len(bytes)
    var depth = 0
    var j = open
    while j < n:
        var b = bytes[j]
        if b == 34 or b == 39:
            j += 1
            while j < n and bytes[j] != b:
                if b == 34 and bytes[j] == 92:
                    j += 1
                j += 1
        elif b == 123:
            depth += 1
        elif b == 125:
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    return n


def _shape_spot(src: _Source) -> Optional[_Spot]:
    """The span the toml crate gives the `shape` table: a `[shape]` header
    from its `[` to its `]`, an inline table from its `{` to its `}` (or the
    end of its first line, where the mark stops), and a table made by dotted
    keys the `shape` of the first of them."""
    var headed = False
    for i in range(len(src.lines)):
        var line = src.lines[i].copy()
        var bytes = line.as_bytes()
        var n = len(bytes)
        var p = 0
        while p < n and _is_blank(bytes[p]):
            p += 1
        if p >= n or bytes[p] == 35:
            continue
        if bytes[p] == 91:
            headed = True
            if p + 1 < n and bytes[p + 1] == 91:
                continue
            var q = p + 1
            while q < n and bytes[q] != 93 and bytes[q] != 35:
                q += 1
            var stop = q
            while stop > p + 1 and _is_blank(bytes[stop - 1]):
                stop -= 1
            var start = p + 1
            while start < stop and _is_blank(bytes[start]):
                start += 1
            if q < n and bytes[q] == 93 and _slice(line, start, stop) == "shape":
                return _Spot(i, _chars_before(bytes, p) + 1, _chars(_slice(line, p, q + 1)))
            continue
        if headed or _slice(line, p, min(p + 5, n)) != "shape":
            continue
        var k = p + 5
        if k < n and bytes[k] == 46:
            return _Spot(i, _chars_before(bytes, p) + 1, 5)
        while k < n and _is_blank(bytes[k]):
            k += 1
        if k >= n or bytes[k] != 61:
            continue
        k += 1
        while k < n and _is_blank(bytes[k]):
            k += 1
        if k < n and bytes[k] == 123:
            var stop = _brace_end(bytes, k)
            return _Spot(i, _chars_before(bytes, k) + 1, _chars(_slice(line, k, stop)))
    return None


def _shape_missing(src: _Source, key: String) -> BadValue:
    """The refusal of a `[shape]` without `key`: serde's error has no span, so
    the toml crate gives it the span of the shape table, and a refusal with a
    snippet leaves out the `in `shape`` line."""
    var said = "missing field `" + key + "`"
    var spot = _shape_spot(src)
    if spot:
        var at = spot.value().copy()
        return BadValue(_snippet(src, at.line, at.column, at.length, said))
    return BadValue(said + "\nin `shape`\n")


def _read_shape(
    value: TomlValue, src: _Source, mut raw: _Raw
) raises BadValue:
    """The `[shape]` table into `raw`, keys in document order."""
    if value.kind() != TomlKind.TABLE:
        var said = "invalid type: " + _unexpected(value) + ", expected struct RawShape"
        raise _fail(src, "", "shape", True, said)
    raw.shape_given = True
    var known = pool_file_shape_keys()
    var keys = _keys_of(value)
    for key in keys:
        var item = _get(value, key)
        if key == "cpu_millis":
            raw.cpu_millis = _unsigned(item, src, "shape", key, "u64", UInt64.MAX)
        elif key == "memory_bytes":
            raw.memory_bytes = _unsigned(item, src, "shape", key, "u64", UInt64.MAX)
        elif key == "gpus":
            raw.gpus = _unsigned(item, src, "shape", key, "u64", UInt64.MAX)
        elif key == "gpu_class":
            raw.gpu_class = _string(item, src, "shape", key, "a string")
        elif key == "disk_bytes":
            raw.disk_bytes = _unsigned(item, src, "shape", key, "u64", UInt64.MAX)
        else:
            raise _fail(src, "shape", key, False, _unknown_field(key, known))
    if not raw.cpu_millis:
        raise _shape_missing(src, "cpu_millis")
    if not raw.memory_bytes:
        raise _shape_missing(src, "memory_bytes")


def _read_capabilities(
    value: TomlValue, src: _Source, mut raw: _Raw
) raises BadValue:
    """The `[capabilities]` table into `raw`, a text for each key."""
    if value.kind() != TomlKind.TABLE:
        var said = "invalid type: " + _unexpected(value) + ", expected a map"
        raise _fail(src, "", "capabilities", True, said)
    var keys = _keys_of(value)
    for key in keys:
        var item = _get(value, key)
        var text = _string(item, src, "capabilities", key, "a string")
        _ = raw.capabilities.insert(key.copy(), text^)


def _read_raw(doc: TomlValue, src: _Source) raises BadValue -> _Raw:
    """The top table of the file into a `_Raw`, as serde reads a struct that
    denies unknown fields: key by key in document order, the first mistake
    wins, and a missing required key is found after the last key."""
    var raw = _Raw()
    var known = pool_file_keys()
    var keys = _keys_of(doc)
    for key in keys:
        var item = _get(doc, key)
        if key == "name":
            raw.name = _string(item, src, "", key, "a string")
        elif key == "class":
            raw.class_name = _string(item, src, "", key, "a string")
        elif key == "max_machines":
            raw.max_machines = _unsigned(item, src, "", key, "usize", UInt64.MAX)
        elif key == "shape":
            _read_shape(item, src, raw)
        elif key == "memory_schedulable_percent":
            raw.memory_percent = _unsigned(item, src, "", key, "u64", UInt64.MAX)
        elif key == "capabilities":
            _read_capabilities(item, src, raw)
        elif key == "heartbeat_interval":
            raw.heartbeat_interval = _string(item, src, "", key, "a string")
        elif key == "grace":
            raw.grace = _string(item, src, "", key, "a string")
        elif key == "lost_retention":
            raw.lost_retention = _string(item, src, "", key, "a string")
        elif key == "exec":
            raw.exec_name = _string(item, src, "", key, "a string")
        elif key == "max_whole_node":
            raw.max_whole_node = _unsigned(item, src, "", key, "usize", UInt64.MAX)
        elif key == "max_draining":
            raw.max_draining = _unsigned(item, src, "", key, "usize", UInt64.MAX)
        elif key == "max_whole_node_per_consumer":
            raw.max_whole_node_per_consumer = _unsigned(
                item, src, "", key, "usize", UInt64.MAX
            )
        elif key == "keep_for_ordinary":
            raw.keep_for_ordinary = _unsigned(item, src, "", key, "usize", UInt64.MAX)
        elif key == "allow_last_capable":
            raw.allow_last_capable = _flag(item, src, "", key)
        elif key == "drain_after":
            raw.drain_after = _string(item, src, "", key, "a string")
        elif key == "drain_deadline":
            raw.drain_deadline = _string(item, src, "", key, "a string")
        elif key == "reserve_backoff":
            raw.reserve_backoff = _string(item, src, "", key, "a string")
        elif key == "max_reserve_attempts":
            raw.max_reserve_attempts = _unsigned(item, src, "", key, "u32", _MAX_U32)
        elif key == "prepare_timeout":
            raw.prepare_timeout = _string(item, src, "", key, "a string")
        elif key == "max_replace":
            raw.max_replace = _unsigned(item, src, "", key, "u32", _MAX_U32)
        elif key == "regain_grace":
            raw.regain_grace = _string(item, src, "", key, "a string")
        elif key == "share_class":
            raw.share_class_name = _string(item, src, "", key, "a string")
        elif key == "join_token_file":
            _ = _string(item, src, "", key, "path string")
            raw.join_token_file = True
        else:
            raise _fail(src, "", key, False, _unknown_field(key, known))
    if not raw.name:
        raise BadValue("missing field `name`\n")
    if not raw.class_name:
        raise BadValue("missing field `class`\n")
    if not raw.shape_given:
        raise BadValue("missing field `shape`\n")
    return raw^


def _parse_document(text: String, src: _Source) raises BadValue -> TomlValue:
    """The tree of `text`, or komira's refusal in the toml crate's form."""
    try:
        return parse_toml(text.as_bytes())
    except e:
        raise BadValue(_snippet(src, e.line - 1, e.column, 1, e.message))


# --- the checks of the pool ----------------------------------------------------


def _millis(
    field: String, text: Optional[String], default: UInt64
) raises BadValue -> UInt64:
    """A duration setting in milliseconds: `text` read as the flags read
    durations, else `default`."""
    if not text:
        return default
    try:
        return parse_duration(text.value())
    except e:
        raise BadValue(field + ": " + e.reason)


def _millis_or_zero(
    field: String, text: Optional[String], default: UInt64
) raises BadValue -> UInt64:
    """Like `_millis`, but `0`, `0s`, `0m` and `0h` are a value: none."""
    if text:
        var said = text.value()
        if said == "0" or said == "0s" or said == "0m" or said == "0h":
            return 0
    return _millis(field, text, default)


def _within(field: String, value: UInt64, most: UInt64) raises BadValue:
    """Refuses a `value` above `most`: a floor no hello could meet."""
    if value > most:
        raise BadValue(
            field + " is above the wire's cap of " + String(most)
        )


def _provider(text: String) raises BadValue -> ProviderId:
    try:
        return ProviderId.new(text)
    except e:
        raise BadValue("name: " + String(e))


def _class_of(name: String, mixed: Bool) raises BadValue -> ResourceClass:
    """The class a name stands for: a shipped class, or one that books a whole
    host; under `mixed`, one class that books part of a host."""
    if mixed:
        return ResourceClass.new(
            ClassId.from_trusted(String(MIXED_CLASS_NAME)),
            Admission.Book(Dims()),
            0,
        )
    var id: ClassId
    try:
        id = ClassId.new(name)
    except e:
        raise BadValue("class: " + String(e))
    return shipped_class(id)


def _whole_node(
    raw: _Raw, admission: Admission
) raises BadValue -> Optional[WholeNode]:
    """The whole-node settings a file asks for: a `Whole` class takes the
    dedicated defaults with the file's keys over them; a `Book` class takes
    them only when `max_whole_node` is set; any other class takes none and
    refuses the keys."""
    var whole = WholeNode.dedicated(0)
    if admission.is_whole():
        if not raw.max_machines:
            raise BadValue(String(WHOLE_NEEDS_MACHINES))
        whole = WholeNode.dedicated(raw.max_machines.value())
    elif admission.is_book():
        if not raw.max_whole_node:
            return None
        whole = WholeNode.mixed(raw.max_whole_node.value())
    else:
        if raw.sets_whole_node_keys():
            raise BadValue("whole-node keys need a whole-node class")
        return None
    if raw.max_whole_node:
        whole.max_whole_node = raw.max_whole_node.value()
    if raw.max_draining:
        whole.max_draining = raw.max_draining.value()
    whole.max_whole_node_per_consumer = raw.max_whole_node_per_consumer.copy()
    if raw.keep_for_ordinary:
        whole.keep_for_ordinary = raw.keep_for_ordinary.value()
    if raw.allow_last_capable:
        whole.allow_last_capable = raw.allow_last_capable.value()
    whole.drain_after_ms = _millis_or_zero(
        "drain_after", raw.drain_after, whole.drain_after_ms
    )
    if raw.drain_deadline:
        whole.drain_deadline_ms = Optional[UInt64](
            _millis("drain_deadline", raw.drain_deadline, 0)
        )
    whole.reserve_backoff_ms = _millis(
        "reserve_backoff", raw.reserve_backoff, whole.reserve_backoff_ms
    )
    if raw.max_reserve_attempts:
        whole.max_reserve_attempts = UInt32(raw.max_reserve_attempts.value())
    whole.prepare_timeout_ms = _millis(
        "prepare_timeout", raw.prepare_timeout, whole.prepare_timeout_ms
    )
    if raw.max_replace:
        whole.max_replace = UInt32(raw.max_replace.value())
    whole.regain_grace_ms = _millis(
        "regain_grace", raw.regain_grace, whole.regain_grace_ms
    )
    return Optional[WholeNode](whole^)


def _percent_of(raw: _Raw) raises BadValue -> MemoryPercent:
    if raw.memory_percent:
        try:
            return MemoryPercent.new(raw.memory_percent.value())
        except e:
            raise BadValue(String(e))
    return MemoryPercent.POOL_DEFAULT


def _resources_of(raw: _Raw) raises BadValue -> Resources:
    """What `[shape]` books, after the wire's caps."""
    var cpu = raw.cpu_millis.value()
    var memory = raw.memory_bytes.value()
    _within("shape.cpu_millis", cpu, UInt64(MAX_CPU_MILLIS))
    _within("shape.memory_bytes", memory, UInt64(MAX_MEMORY_BYTES))
    _within("shape.gpus", raw.gpus, UInt64(MAX_GPUS))
    _within("shape.disk_bytes", raw.disk_bytes, UInt64(MAX_DISK_BYTES))
    try:
        var resources = Resources.new(cpu, memory, raw.gpus, raw.gpu_class.copy())
        return resources^.with_disk_bytes(raw.disk_bytes)
    except e:
        raise BadValue("shape: " + String(e))


def _exec_of(name: String) raises BadValue -> ExecMode:
    try:
        return ExecMode.parse(name)
    except e:
        raise BadValue("exec: " + String(e))


def _shared_class(name: String) raises BadValue -> ResourceClass:
    try:
        return share_class(name)
    except e:
        raise BadValue("share_class: " + e.reason)


def _pool_of(raw: _Raw, mixed: Bool) raises BadValue -> PoolSettings:
    """The pool `raw` describes, checked in Rust's order (the first mistake
    wins), its class read as `mixed` says."""
    var name = _provider(raw.name.value())
    var class_ = _class_of(raw.class_name.value(), mixed)
    var admission = class_.admission()
    var whole = _whole_node(raw, admission)
    if raw.max_machines:
        var most = raw.max_machines.value()
        if most < 1 or most > UInt64(MAX_MACHINES):
            raise BadValue(
                "max_machines must be from 1 to " + String(UInt64(MAX_MACHINES))
            )
    var resources = _resources_of(raw)
    if not capabilities_fit(raw.capabilities):
        raise BadValue(String(CAPABILITIES_TOO_LONG))
    var interval = _millis(
        "heartbeat_interval",
        raw.heartbeat_interval,
        UInt64(DEFAULT_HEARTBEAT_INTERVAL_MS),
    )
    var grace = _millis("grace", raw.grace, UInt64(DEFAULT_GRACE_MS))
    var percent = _percent_of(raw)
    var shape = Shape.new(resources^, raw.capabilities.copy())
    var pool = PoolSettings.new(name, class_, shape, raw.max_machines.copy())
    try:
        pool = pool.checked()
    except e:
        raise BadValue("shape.disk_bytes: " + e.reason)
    pool = pool.with_memory_percent(percent)
    try:
        pool = pool.with_timing(interval, grace)
    except e:
        raise BadValue("heartbeat_interval and grace: " + e.reason)
    var retention = _millis(
        "lost_retention",
        raw.lost_retention,
        UInt64(DEFAULT_LOST_RETENTION_MS),
    )
    try:
        pool = pool.with_lost_retention(retention)
    except e:
        raise BadValue("lost_retention: " + e.reason)
    if whole:
        pool = pool.with_whole_node(whole.value())
    if raw.exec_name:
        pool = pool.with_exec(_exec_of(raw.exec_name.value()))
    if raw.share_class_name:
        var shared = _shared_class(raw.share_class_name.value())
        try:
            pool = pool.with_share_class(shared)
        except e:
            raise BadValue("share_class: " + e.reason)
    if admission.is_book():
        raise BadValue(String(MIXED_UNSERVED))
    return pool^


def _deprecated_keys(raw: _Raw) -> List[String]:
    """The warning for each deprecated key the file sets, whatever its value."""
    # Accepted and ignored, with a warning, as Rust does
    # (crates/js-lease-server/src/agent_pool.rs:149).
    var notes = List[String]()
    if raw.drain_after:
        notes.append(String(DRAIN_AFTER_DEPRECATED))
    if raw.max_reserve_attempts:
        notes.append(String(MAX_RESERVE_ATTEMPTS_DEPRECATED))
    return notes^


def surplus_warning(pool: PoolSettings) -> Optional[String]:
    """What to tell the operator when a dedicated pool allows fewer whole hosts
    than machines: the surplus hosts would serve nothing."""
    var surplus = pool.whole_surplus()
    if surplus > 0:
        return Optional[String](
            "max_whole_node is below max_machines, so "
            + String(surplus)
            + " host(s) of the pool will serve nothing"
        )
    return None


def parse_pool_file_with(text: String, mixed: Bool) raises BadValue -> PoolFile:
    """The pool a file's text describes, with the class names read as `mixed`
    says: false reads them as the shipped classes or a class that books a whole
    host (a real file), true reads every name as one class that books part of a
    host, which no file can name today (Rust's test hook `parse_with`)."""
    var src = _Source(text)
    var doc = _parse_document(text, src)
    var raw = _read_raw(doc, src)
    var deprecated = _deprecated_keys(raw)
    var pool = _pool_of(raw, mixed)
    var surplus = surplus_warning(pool)
    return PoolFile(pool^, raw.join_token_file, deprecated^, surplus^)


def parse_pool_file(text: String) raises BadValue -> PoolFile:
    """The pool a file's text describes, with the class names of a real file;
    the reason of a refusal is Rust's, bare, without the path."""
    return parse_pool_file_with(text, False)


def read_pool_file[
    F: SecretFiles
](path: String, files: F) raises StartupError -> PoolFile:
    """Reads the pool file at `path` through `files` and parses it. A file that
    cannot be read, or is not a pool file, is refused as
    `--agent-pool-config: {path}: {reason}`."""
    var text: String
    try:
        text = files.read_plain(path)
    except e:
        raise StartupError.new(POOL_FILE_FLAG, path + ": " + e.reason)
    try:
        return parse_pool_file(text)
    except e:
        raise StartupError.new(POOL_FILE_FLAG, path + ": " + e.reason)
