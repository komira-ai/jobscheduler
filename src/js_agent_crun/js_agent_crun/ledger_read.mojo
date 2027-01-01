# =============================================================================
# ledger_read.mojo: reading a sidecar: the bytes of the file, the entry they
# hold, whether they are a torn sidecar, and the version a file says it is of.
#
# The port of `body_of`, `Ledger::parse`, the decoding serde does of an `Entry`
# (`deny_unknown_fields`), `Ledger::torn`, `Ledger::version_of` and `is_leaf`
# of `crates/js-agent/src/crun/ledger.rs`, and of the `{:?}` Rust writes a
# name in.
#
# `body_of` opens the file without following a link and without waiting on a
# pipe, asks the open descriptor what it is, and reads at most `MAX_BYTES`
# bytes of a regular file.
#
# The entry is read with komira's `json` parser and then checked member by
# member, as serde's derive does: a member that the struct does not name, and
# one named twice, refuse an `Entry`, a `Booked` and a `Supervisor`; the labels
# take the last of a key named twice (a map). A number must be an integer
# literal in the range of its field; `null` reads as none for an optional
# member. The torn rule needs the answer of serde's `is_eof` (the text is a
# proper prefix of a JSON value), which komira's parser does not give, so
# `is_cut` scans the bytes for it.
#
# Differences from Rust: the text after `it is not a sidecar: ` is this
# package's wording (for the members) or komira's `JsonError: ...` (for text
# that is not JSON), not serde's (which adds ` at line L column C`); a JSON
# array read as an `Entry` is refused (serde reads its members by position);
# the text of a failed open is komira's (`openat(...): ELOOP (errno 40)`, after
# `cannot be opened: `) and that of a failed read is `read failed: errno <n>`;
# the file is opened with `NONBLOCK`, so a pipe named like a sidecar is
# refused as not a regular file and does not stop the pass; `debug_quote`
# leaves every non-ASCII character as it is, where Rust writes the ones it
# does not print as `\u{..}`; `is_cut` refuses a string whose bytes are not
# UTF-8 as serde does, and a nesting of 127 containers (the limit serde
# has).
# =============================================================================

from json import JsonValue, parse_json_bytes
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from supervisor.proc_ffi import proc_read

from js_types import TextMap

from .ledger_types import Booked, Entry, MAX_BYTES, OLDEST, Phase, Supervisor, VERSION
from .names import NAME_PREFIX, agent_tag, container_name


struct ReadErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why a file is not read as a sidecar."""

    var _v: Int

    comptime OPEN = ReadErrorKind(0)
    """The file could not be opened (it is a link, or not there)."""
    comptime NOT_REGULAR = ReadErrorKind(1)
    """The file is not a regular file."""
    comptime TOO_LONG = ReadErrorKind(2)
    """The file is longer than `MAX_BYTES`."""
    comptime READ = ReadErrorKind(3)
    """A read of the file failed."""
    comptime NOT_A_SIDECAR = ReadErrorKind(4)
    """The bytes are not an entry."""
    comptime VERSION = ReadErrorKind(5)
    """The entry is of a form that is not read."""
    comptime NAME = ReadErrorKind(6)
    """The entry is not the sidecar of the name of its file."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct ReadError(Copyable, Equatable, Movable, Writable):
    """Why a file is not read as a sidecar; the message is the `why` of a
    malformed file."""

    var kind: ReadErrorKind
    """Which failure."""
    var message: String
    """What is wrong with the file, in the words of the report."""

    def __init__(out self, kind: ReadErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def is_leaf(name: String) -> Bool:
    """Whether `name` is one path component of the characters a lease's name
    has: not empty, not starting with a dot, at most 255 bytes, each an ASCII
    letter or digit or one of `.`, `_`, `-`."""
    if name.byte_length() == 0 or name.byte_length() > 255 or name.startswith("."):
        return False
    for byte in name.as_bytes():
        var word = (
            (byte >= 48 and byte <= 57)
            or (byte >= 65 and byte <= 90)
            or (byte >= 97 and byte <= 122)
            or byte == 46
            or byte == 95
            or byte == 45
        )
        if not word:
            return False
    return True


def _append(mut out: List[UInt8], text: String):
    """Appends the bytes of `text`."""
    out.extend(Span(text.as_bytes()))


def debug_quote(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\`,
    `"`, newline, carriage return and tab escaped, NUL as `\\0`, and any
    other control character as `\\u{hex}`."""
    var out = List[UInt8]()
    out.append(34)
    var digits = String("0123456789abcdef")
    var table = digits.as_bytes()
    for byte in text.as_bytes():
        if byte == 34 or byte == 92:
            out.append(92)
            out.append(byte)
        elif byte == 10:
            _append(out, "\\n")
        elif byte == 13:
            _append(out, "\\r")
        elif byte == 9:
            _append(out, "\\t")
        elif byte == 0:
            _append(out, "\\0")
        elif byte < 32 or byte == 127:
            _append(out, "\\u{")
            if byte >= 16:
                out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 15)])
            out.append(125)
        else:
            out.append(byte)
    out.append(34)
    return String(unsafe_from_utf8=Span(out))


def _read_capped(fd: Int32, cap: Int, mut out: List[UInt8]) -> Int:
    """Reads the descriptor to its end into `out`, at most `cap` bytes; the
    errno of a read that failed, 0 for none."""
    var chunk = List[UInt8](length=65536, fill=UInt8(0))
    while len(out) < cap:
        var want = min(65536, cap - len(out))
        var n = proc_read(fd, chunk, want)
        if n < 0:
            return -n
        if n == 0:
            break
        out.extend(Span(chunk)[0:n])
    return 0


def body_of(path: String) raises ReadError -> List[UInt8]:
    """The bytes of the file `path`, at most `MAX_BYTES` of them: a link is
    refused, not followed, and so is what is not a regular file.

    Raises:
        `ReadError` of the kind `OPEN` (`cannot be opened: <why>`),
        `NOT_REGULAR` (`it is not a regular file`), `READ` or `TOO_LONG`
        (`it is longer than 65536 bytes`).
    """
    var opened = Optional[OwnedFd]()
    try:
        var flags = OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK
        opened = Optional[OwnedFd](openat(at_cwd(), path, flags))
    except e:
        raise ReadError(ReadErrorKind.OPEN, "cannot be opened: " + String(e))
    var fd = opened.take()
    var regular = False
    try:
        regular = fstat(fd.raw()).kind == FileKind.REGULAR
    except e:
        raise ReadError(ReadErrorKind.READ, String(e))
    if not regular:
        raise ReadError(ReadErrorKind.NOT_REGULAR, "it is not a regular file")
    var body = List[UInt8]()
    var errno = _read_capped(fd.raw(), MAX_BYTES + 1, body)
    _ = fd^
    if errno != 0:
        raise ReadError(ReadErrorKind.READ, "read failed: errno " + String(errno))
    if len(body) > MAX_BYTES:
        raise ReadError(ReadErrorKind.TOO_LONG, "it is longer than " + String(MAX_BYTES) + " bytes")
    return body^


# ---- is_cut: is the text a proper prefix of a JSON value --------------------

comptime _U32_MAX: UInt64 = 0xFFFFFFFF
comptime _U64_MAX: UInt64 = 0xFFFFFFFFFFFFFFFF
comptime _OK: Int = 0
comptime _OUT: Int = 1
comptime _BAD: Int = 2
# serde_json's recursion limit: the 128th nested container is refused.
comptime _MAX_NESTING: Int = 127
comptime _OBJECT: UInt8 = 0
comptime _ARRAY: UInt8 = 1


@fieldwise_init
struct _Scan(ImplicitlyCopyable, Copyable, Movable):
    """What scanning one token found: `_OK` (it ended), `_OUT` (the text ended
    inside it) or `_BAD` (it is not JSON), and where it ended."""

    var status: Int
    var next: Int


def _is_digit(b: UInt8) -> Bool:
    return b >= 48 and b <= 57


def _hex_value(b: UInt8) -> Int:
    """The value of the hexadecimal digit `b`, or -1."""
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 97 and b <= 102:
        return Int(b) - 87
    if b >= 65 and b <= 70:
        return Int(b) - 55
    return -1


def _hex4(b: List[UInt8], at: Int, end: Int) -> Int:
    """The four hexadecimal digits at `at` as a number, -1 when one is not a
    digit, -2 when the text ends inside them."""
    var value = 0
    for k in range(4):
        if at + k >= end:
            return -2
        var digit = _hex_value(b[at + k])
        if digit < 0:
            return -1
        value = value * 16 + digit
    return value


def _valid_utf8(b: List[UInt8], start: Int, end: Int) -> Bool:
    """Whether `b[start:end]` is well-formed UTF-8."""
    var i = start
    while i < end:
        var c = Int(b[i])
        var more = 0
        var low = 0x80
        var high = 0xBF
        if c < 0x80:
            i += 1
            continue
        elif c >= 0xC2 and c <= 0xDF:
            more = 1
        elif c == 0xE0:
            more = 2
            low = 0xA0
        elif c >= 0xE1 and c <= 0xEC:
            more = 2
        elif c == 0xED:
            more = 2
            high = 0x9F
        elif c >= 0xEE and c <= 0xEF:
            more = 2
        elif c == 0xF0:
            more = 3
            low = 0x90
        elif c >= 0xF1 and c <= 0xF3:
            more = 3
        elif c == 0xF4:
            more = 3
            high = 0x8F
        else:
            return False
        if i + more >= end:
            return False
        var first = Int(b[i + 1])
        if first < low or first > high:
            return False
        for k in range(2, more + 1):
            var cont = Int(b[i + k])
            if cont < 0x80 or cont > 0xBF:
                return False
        i += more + 1
    return True


def _scan_string(b: List[UInt8], start: Int, end: Int) -> _Scan:
    """Scans the string whose opening quote is at `start`."""
    var j = start + 1
    while j < end:
        var c = b[j]
        if c == 34:
            if not _valid_utf8(b, start + 1, j):
                return _Scan(_BAD, j)
            return _Scan(_OK, j + 1)
        if c < 32:
            return _Scan(_BAD, j)
        if c != 92:
            j += 1
            continue
        if j + 1 >= end:
            return _Scan(_OUT, j)
        var e = b[j + 1]
        if e == 34 or e == 92 or e == 47 or e == 98 or e == 102 or e == 110 or e == 114 or e == 116:
            j += 2
            continue
        if e != 117:
            return _Scan(_BAD, j)
        var unit = _hex4(b, j + 2, end)
        if unit == -2:
            return _Scan(_OUT, j)
        if unit < 0:
            return _Scan(_BAD, j)
        j += 6
        if unit >= 0xDC00 and unit <= 0xDFFF:
            return _Scan(_BAD, j)
        if unit >= 0xD800 and unit <= 0xDBFF:
            if j >= end:
                return _Scan(_OUT, j)
            if b[j] != 92:
                return _Scan(_BAD, j)
            if j + 1 >= end:
                return _Scan(_OUT, j)
            if b[j + 1] != 117:
                return _Scan(_BAD, j)
            var low = _hex4(b, j + 2, end)
            if low == -2:
                return _Scan(_OUT, j)
            if low < 0xDC00 or low > 0xDFFF:
                return _Scan(_BAD, j)
            j += 6
    return _Scan(_OUT, j)


def _scan_literal(b: List[UInt8], start: Int, end: Int, word: String) -> _Scan:
    """Scans `true`, `false` or `null` (`word`) at `start`."""
    var letters = word.as_bytes()
    for k in range(len(letters)):
        if start + k >= end:
            return _Scan(_OUT, start + k)
        if b[start + k] != letters[k]:
            return _Scan(_BAD, start + k)
    return _Scan(_OK, start + len(letters))


def _scan_number(b: List[UInt8], start: Int, end: Int) -> _Scan:
    """Scans the number at `start`: `-`, an integer part with no leading zero,
    a fraction and an exponent, each needing a digit."""
    var j = start
    if b[j] == 45:
        j += 1
        if j >= end:
            return _Scan(_OUT, j)
    if b[j] == 48:
        j += 1
        if j < end and _is_digit(b[j]):
            return _Scan(_BAD, j)
    elif b[j] >= 49 and b[j] <= 57:
        while j < end and _is_digit(b[j]):
            j += 1
    else:
        return _Scan(_BAD, j)
    if j < end and b[j] == 46:
        j += 1
        if j >= end:
            return _Scan(_OUT, j)
        if not _is_digit(b[j]):
            return _Scan(_BAD, j)
        while j < end and _is_digit(b[j]):
            j += 1
    if j < end and (b[j] == 101 or b[j] == 69):
        j += 1
        if j >= end:
            return _Scan(_OUT, j)
        if b[j] == 43 or b[j] == 45:
            j += 1
            if j >= end:
                return _Scan(_OUT, j)
        if not _is_digit(b[j]):
            return _Scan(_BAD, j)
        while j < end and _is_digit(b[j]):
            j += 1
    return _Scan(_OK, j)


# The scanner's states: what the next token must be.
comptime _VALUE: Int = 0  # a value
comptime _VALUE_OR_END: Int = 1  # a value, or the `]` of an empty array
comptime _KEY_OR_END: Int = 2  # a key, or the `}` of an empty object
comptime _KEY: Int = 3  # a key
comptime _COLON: Int = 4  # a `:`
comptime _AFTER: Int = 5  # `,` or the end of the container, after a value


def is_cut(body: List[UInt8], end: Int) -> Bool:
    """Whether `body[:end]` is empty, only white space, or a proper prefix of a
    JSON value: the text ends inside an object, an array, a string, an escape,
    a literal or a number, or after a `,` or a `:`. An error before the end of
    the text, a complete value and a complete value followed by anything but
    white space are not. This is the question serde_json's `Error::is_eof`
    answers."""
    var stack = List[UInt8]()
    var state = _VALUE
    var i = 0
    while True:
        while i < end and (body[i] == 32 or body[i] == 9 or body[i] == 10 or body[i] == 13):
            i += 1
        if i >= end:
            return not (state == _AFTER and len(stack) == 0)
        var c = body[i]
        if state == _VALUE or state == _VALUE_OR_END:
            if state == _VALUE_OR_END and c == 93:
                _ = stack.pop()
                state = _AFTER
                i += 1
                continue
            var scan = _Scan(_OK, i + 1)
            if c == 123 or c == 91:
                if len(stack) >= _MAX_NESTING:
                    return False
                if c == 123:
                    stack.append(_OBJECT)
                    state = _KEY_OR_END
                else:
                    stack.append(_ARRAY)
                    state = _VALUE_OR_END
                i += 1
                continue
            elif c == 34:
                scan = _scan_string(body, i, end)
            elif c == 116:
                scan = _scan_literal(body, i, end, "true")
            elif c == 102:
                scan = _scan_literal(body, i, end, "false")
            elif c == 110:
                scan = _scan_literal(body, i, end, "null")
            elif c == 45 or _is_digit(c):
                scan = _scan_number(body, i, end)
            else:
                return False
            if scan.status == _OUT:
                return True
            if scan.status == _BAD:
                return False
            i = scan.next
            state = _AFTER
        elif state == _KEY_OR_END or state == _KEY:
            if state == _KEY_OR_END and c == 125:
                _ = stack.pop()
                state = _AFTER
                i += 1
                continue
            if c != 34:
                return False
            var scan = _scan_string(body, i, end)
            if scan.status == _OUT:
                return True
            if scan.status == _BAD:
                return False
            i = scan.next
            state = _COLON
        elif state == _COLON:
            if c != 58:
                return False
            i += 1
            state = _VALUE
        else:
            if len(stack) == 0:
                return False
            var top = stack[len(stack) - 1]
            if c == 44:
                if top == _OBJECT:
                    state = _KEY
                else:
                    state = _VALUE
                i += 1
            elif (c == 125 and top == _OBJECT) or (c == 93 and top == _ARRAY):
                _ = stack.pop()
                i += 1
            else:
                return False
    return False  # cov: unreachable the loop returns


# ---- decoding an entry ------------------------------------------------------


def _wrong(why: String) -> ReadError:
    """The refusal of bytes that are not an entry."""
    return ReadError(ReadErrorKind.NOT_A_SIDECAR, "it is not a sidecar: " + why)


def _key_at(value: JsonValue, i: Int) -> String:
    """The key of the `i`th member of the object `value`."""
    try:
        return value.key_at(i)
    except:
        return String()  # cov: unreachable i is below num_members


def _value_at(value: JsonValue, i: Int) -> JsonValue:
    """The value of the `i`th member of the object `value`."""
    try:
        return value.value_at(i)
    except:
        return JsonValue.null()  # cov: unreachable i is below num_members


def _check_members(value: JsonValue, what: String, allowed: List[String]) raises ReadError:
    """Requires that `value` is an object whose members are each named in
    `allowed` and none is named twice: the `deny_unknown_fields` of the
    derive."""
    if not value.is_object():
        raise _wrong("invalid type: expected " + what + " as an object")
    var expected = String()
    for i in range(len(allowed)):
        if i > 0:
            expected += ", "
        expected += "`" + allowed[i] + "`"
    var seen = List[String]()
    for i in range(value.num_members()):
        var key = _key_at(value, i)
        var known = False
        for name in allowed:
            if name == key:
                known = True
        if not known:
            raise _wrong("unknown field `" + key + "`, expected one of " + expected)
        for earlier in seen:
            if earlier == key:
                raise _wrong("duplicate field `" + key + "`")
        seen.append(key)


def _element_at(value: JsonValue, i: Int) -> JsonValue:
    """The `i`th element of the array `value`."""
    try:
        return value.element_at(i)
    except:
        return JsonValue.null()  # cov: unreachable i is below array_len


def _member(value: JsonValue, name: String) -> Optional[JsonValue]:
    """The member `name` of the object `value` (it names none twice), with
    `null` read as missing."""
    for i in range(value.num_members()):
        if _key_at(value, i) == name:
            var found = _value_at(value, i)
            if found.is_null():
                return None
            return Optional[JsonValue](found^)
    return None


def _is_null(value: JsonValue, name: String) -> Bool:
    """Whether the object `value` has the member `name` as `null`."""
    for i in range(value.num_members()):
        if _key_at(value, i) == name:
            return _value_at(value, i).is_null()
    return False


def _required(value: JsonValue, name: String) raises ReadError -> JsonValue:
    """The member `name`, which must be there (and not `null`)."""
    var found = _member(value, name)
    if not found:
        raise _wrong("missing field `" + name + "`")
    return found.take()


def _string(value: JsonValue, name: String) raises ReadError -> String:
    """The string `value` holds, the member `name` of its object."""
    if not value.is_string():
        raise _wrong("invalid type for `" + name + "`: expected a string")
    try:
        return value.as_string()
    except:
        raise _wrong("invalid string for `" + name + "`")  # cov: unreachable a string reads


def _number(value: JsonValue, name: String, limit: UInt64) raises ReadError -> UInt64:
    """The whole number `value` holds, at most `limit`."""
    if not value.is_number() or not value.is_integral_number():
        raise _wrong("invalid type for `" + name + "`: expected an integer")
    var n = UInt64(0)
    try:
        n = value.as_uint64()
    except:
        raise _wrong("invalid value for `" + name + "`: out of range")
    if n > limit:
        raise _wrong("invalid value for `" + name + "`: out of range")
    return n


def _optional_string(value: JsonValue, name: String) raises ReadError -> Optional[String]:
    """The optional string member `name` of `value`."""
    var found = _member(value, name)
    if not found:
        return None
    return Optional[String](_string(found.value(), name))


def _optional_u64(value: JsonValue, name: String) raises ReadError -> Optional[UInt64]:
    """The optional `u64` member `name` of `value`."""
    var found = _member(value, name)
    if not found:
        return None
    return Optional[UInt64](_number(found.value(), name, _U64_MAX))


def _booked(value: JsonValue) raises ReadError -> Booked:
    """The `Booked` of the object `value`."""
    var fields: List[String] = ["cpu_millis", "memory_bytes", "disk_bytes", "gpus", "slot"]
    _check_members(value, "a booking", fields)
    var gpus = List[UInt32]()
    if _is_null(value, "gpus"):
        raise _wrong("invalid type for `gpus`: expected a sequence")
    var listed = _member(value, "gpus")
    if listed:
        var array = listed.take()
        if not array.is_array():
            raise _wrong("invalid type for `gpus`: expected a sequence")
        for i in range(array.array_len()):
            gpus.append(UInt32(_number(_element_at(array, i), "gpus", _U32_MAX)))
    return Booked(
        _number(_required(value, "cpu_millis"), "cpu_millis", _U64_MAX),
        _number(_required(value, "memory_bytes"), "memory_bytes", _U64_MAX),
        _optional_u64(value, "disk_bytes"),
        gpus^,
        UInt32(_number(_required(value, "slot"), "slot", _U32_MAX)),
    )


def _supervisor(value: JsonValue) raises ReadError -> Supervisor:
    """The `Supervisor` of the object `value`."""
    var fields: List[String] = ["pid", "start"]
    _check_members(value, "a supervisor", fields)
    return Supervisor(
        UInt32(_number(_required(value, "pid"), "pid", _U32_MAX)),
        _number(_required(value, "start"), "start", _U64_MAX),
    )


def _labels(value: JsonValue) raises ReadError -> TextMap:
    """The labels of the object `value`: every value a string; a key named
    twice takes its last value, as a map does."""
    if not value.is_object():
        raise _wrong("invalid type for `labels`: expected a map")
    var labels = TextMap()
    for i in range(value.num_members()):
        var item = _value_at(value, i)
        if not item.is_string():
            raise _wrong("invalid type for the label `" + _key_at(value, i) + "`: expected a string")
        _ = labels.insert(_key_at(value, i), _string(item, "labels"))
    return labels^


def decode_entry(body: List[UInt8]) raises ReadError -> Entry:
    """The entry the bytes `body` hold, whatever its version.

    Raises:
        `ReadError` of the kind `NOT_A_SIDECAR`, its message starting `it is
        not a sidecar: `, for bytes that are not JSON, not an object, a
        member the entry does not have or names twice, a required member that
        is missing, and a member of the wrong type or range.
    """
    var parsed = JsonValue.null()
    try:
        parsed = parse_json_bytes(body)
    except e:
        raise _wrong(String(e))
    var fields: List[String] = [
        "version",
        "agent",
        "run_id",
        "name",
        "labels",
        "state",
        "allocation",
        "booked",
        "started_wall_ms",
        "wall_ms",
        "lease_dir",
        "cgroup",
        "scratch",
        "exit_record",
        "image_digest",
        "supervisor",
    ]
    _check_members(parsed, "a sidecar", fields)
    var entry = Entry(
        UInt32(_number(_required(parsed, "version"), "version", _U32_MAX)),
        _string(_required(parsed, "agent"), "agent"),
        _string(_required(parsed, "run_id"), "run_id"),
        _string(_required(parsed, "name"), "name"),
        _labels(_required(parsed, "labels")),
    )
    var state = _member(parsed, "state")
    if state:
        var word = _string(state.value(), "state")
        if word == "starting":
            entry.state = Optional[Phase](Phase.STARTING)
        elif word == "running":
            entry.state = Optional[Phase](Phase.RUNNING)
        else:
            raise _wrong("unknown variant `" + word + "`, expected `starting` or `running`")
    entry.allocation = _optional_string(parsed, "allocation")
    var booked = _member(parsed, "booked")
    if booked:
        entry.booked = Optional[Booked](_booked(booked.value()))
    entry.started_wall_ms = _optional_u64(parsed, "started_wall_ms")
    entry.wall_ms = _optional_u64(parsed, "wall_ms")
    entry.lease_dir = _optional_string(parsed, "lease_dir")
    entry.cgroup = _optional_string(parsed, "cgroup")
    entry.scratch = _optional_string(parsed, "scratch")
    entry.exit_record = _optional_string(parsed, "exit_record")
    entry.image_digest = _optional_string(parsed, "image_digest")
    var supervisor = _member(parsed, "supervisor")
    if supervisor:
        entry.supervisor = Optional[Supervisor](_supervisor(supervisor.value()))
    return entry^


def parse_sidecar(stem: String, body: List[UInt8]) raises ReadError -> Entry:
    """The sidecar `body`, which must be of the lease `stem`.

    Raises:
        `ReadError`: the bytes are not an entry, its form is not `OLDEST` to
        `VERSION` (`its form is version <n>`), or its `name` is not `stem`
        and not the name its agent and run id give (`it names the lease
        "<name>", which is not its own name's`).
    """
    var entry = decode_entry(body)
    if entry.version < OLDEST or entry.version > VERSION:
        raise ReadError(ReadErrorKind.VERSION, "its form is version " + String(entry.version))
    var named = Optional[String]()
    try:
        named = Optional[String](container_name(entry.agent, entry.run_id))
    except:
        named = None
    if entry.name != stem or not named or named.value() != stem:
        raise ReadError(
            ReadErrorKind.NAME,
            "it names the lease " + debug_quote(entry.name) + ", which is not its own name's",
        )
    return entry^


def torn_entry(agent: String, stem: String, body: List[UInt8]) -> Optional[Entry]:
    """The sidecar in the state starting of the lease `stem`, when `body` is a
    torn sidecar of it: `stem` is a lease name `agent` gives, and `body`, less
    the zeroes it ends in, is empty or JSON cut short."""
    var end = len(body)
    while end > 0 and body[end - 1] == 0:
        end -= 1
    if not (end == 0 or is_cut(body, end)):
        return None
    var prefix = String(NAME_PREFIX) + agent_tag(agent) + "-"
    if not stem.startswith(prefix):
        return None
    var run_id = String(stem[byte=prefix.byte_length() :])
    try:
        _ = container_name(agent, run_id)
    except:
        return None
    return Optional[Entry](Entry.new(agent, run_id, stem, TextMap()))


def version_of(path: String) -> Optional[UInt64]:
    """The version the file `path` says it is of, whatever else it holds, for a
    sidecar that cannot be read; none when it says none, or is not a file that
    can be read as one: the body must be JSON, an object with one member
    `version` that is an unsigned integer; every other member is not looked
    at."""
    var body = List[UInt8]()
    try:
        body = body_of(path)
    except:
        return None
    var parsed = JsonValue.null()
    try:
        parsed = parse_json_bytes(body)
    except:
        return None
    if not parsed.is_object():
        return None
    var found = Optional[JsonValue]()
    for i in range(parsed.num_members()):
        if _key_at(parsed, i) == "version":
            if found:
                return None
            found = Optional[JsonValue](_value_at(parsed, i))
    if not found:
        return None
    var value = found.take()
    if not value.is_number() or not value.is_integral_number():
        return None
    try:
        return Optional[UInt64](value.as_uint64())
    except:
        return None
