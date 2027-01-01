# =============================================================================
# words.mojo: what `crun` and the container's init say when a container did
# not run, as one line of words; and the small text helpers the package's
# messages are made with.
#
# The port of `crun_words` and `init_words` of
# `crates/js-contain/src/oci/words.rs`. `crun` writes its errors as JSON
# records to the `--log` file of its lease; the container's init writes one
# plain line per failure to the report file. Both are turned into
# `crun: <message>` so that one reader serves both.
#
# Differences from the Rust:
# - A record that names a key twice is read as `serde_json` reads it, by its
#   last member (komira's `JsonValue.get` gives the first).
# - `text_lines` is `str::lines` (a `\r` is dropped only before a `\n`),
#   `debug_quoted` is `{:?}` of a `str` for the bytes the package's messages
#   hold (`"`, `\`, `\n`, `\r`, `\t`, other control bytes as `\u{..}`); a
#   non-ASCII character is written as it is, as Rust does for a printable one.
# - `read_text_or_empty` is `read_to_string(..).unwrap_or_default()`: a
#   missing file, one that cannot be read, and one that is not UTF-8 are all "".
# =============================================================================

from json import JsonValue, parse_json_value


def text_lines(text: String) -> List[String]:
    """The lines of `text` as `str::lines` gives them: split at `\\n`, a `\\r`
    dropped before the `\\n`, no empty last line after a final `\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    var i = 0
    while i < n:
        if bytes[i] == 10:
            var end = i
            if end > start and bytes[end - 1] == 13:
                end -= 1
            out.append(String(text[byte=start:end]))
            start = i + 1
        i += 1
    if start < n:
        out.append(String(text[byte=start:n]))
    return out^


def _push(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    out.extend(Span(text.as_bytes()))


def _hex_digit(value: Int) -> String:
    if value < 10:
        return chr(48 + value)
    return chr(97 + value - 10)


def debug_quoted(text: String) -> String:
    """`text` as Rust's `{:?}` writes a string: in double quotes, with `"` and
    `\\` escaped, `\\n`, `\\r`, `\\t` and `\\0` as such, and any other control
    byte as `\\u{..}` in lower-case hex."""
    var out = List[UInt8]()
    out.append(34)
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 34:
            _push(out, '\\"')
        elif b == 92:
            _push(out, "\\\\")
        elif b == 10:
            _push(out, "\\n")
        elif b == 13:
            _push(out, "\\r")
        elif b == 9:
            _push(out, "\\t")
        elif b == 0:
            _push(out, "\\0")
        elif b < 32 or b == 127:
            _push(out, "\\u{" + _hex_digit(b // 16) + _hex_digit(b % 16) + "}")
        else:
            out.append(bytes[i])
    out.append(34)
    return String(unsafe_from_utf8=Span(out))


def _is_continuation(bytes: List[UInt8], at: Int) -> Bool:
    return at < len(bytes) and (Int(bytes[at]) & 0xC0) == 0x80


def _sequence_length(bytes: List[UInt8], at: Int) -> Int:
    """The length of the UTF-8 sequence that starts at `at`, 0 when what
    starts there is not a well-formed one."""
    var lead = Int(bytes[at])
    if lead < 0x80:
        return 1
    if lead >= 0xC2 and lead <= 0xDF:
        if _is_continuation(bytes, at + 1):
            return 2
        return 0
    if lead >= 0xE0 and lead <= 0xEF:
        if _is_continuation(bytes, at + 1) and _is_continuation(bytes, at + 2):
            var second = Int(bytes[at + 1])
            if lead == 0xE0 and second < 0xA0:
                return 0
            if lead == 0xED and second > 0x9F:
                return 0
            return 3
        return 0
    if lead >= 0xF0 and lead <= 0xF4:
        if (
            _is_continuation(bytes, at + 1)
            and _is_continuation(bytes, at + 2)
            and _is_continuation(bytes, at + 3)
        ):
            var second = Int(bytes[at + 1])
            if lead == 0xF0 and second < 0x90:
                return 0
            if lead == 0xF4 and second > 0x8F:
                return 0
            return 4
        return 0
    return 0


def valid_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8."""
    var at = 0
    while at < len(bytes):
        var length = _sequence_length(bytes, at)
        if length == 0:
            return False
        at += length
    return True


def lossy_text(bytes: List[UInt8]) -> String:
    """`bytes` as text, each byte that is not part of a well-formed UTF-8
    sequence replaced by U+FFFD (`String::from_utf8_lossy`, but one
    replacement for each such byte)."""
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        var length = _sequence_length(bytes, at)
        if length == 0:
            out.append(0xEF)
            out.append(0xBF)
            out.append(0xBD)
            at += 1
        else:
            for k in range(length):
                out.append(bytes[at + k])
            at += length
    return String(unsafe_from_utf8=Span(out))


def read_text_or_empty(path: String) -> String:
    """The text of the file `path`, or "" when it is missing, cannot be read
    or is not UTF-8: a report that is not there says nothing."""
    try:
        with open(path, "r") as f:
            var bytes = f.read_bytes()
            if not valid_utf8(bytes):
                return String()
            return String(unsafe_from_utf8=Span(bytes))
    except:
        return String()


def _last(doc: JsonValue, name: String) -> Optional[JsonValue]:
    """The value of the last member `name` of the object `doc`: what
    `serde_json` keeps of a member named twice."""
    var i = len(doc.obj_keys)
    while i > 0:
        i -= 1
        if doc.obj_keys[i] == name:
            return Optional[JsonValue](doc.children[i].copy())
    return None


def _text_member(doc: JsonValue, name: String) -> Optional[String]:
    """The last member `name` of `doc` when it is a string."""
    var member = _last(doc, name)
    if not member:
        return None
    try:
        return Optional[String](member.value().as_string())
    except:
        return None  # Not a string.


def _word_of(line: String) -> Optional[String]:
    """`crun: <msg>` for a log line that is an `error` or `fatal` record with
    a message; nothing for any other line."""
    var doc = JsonValue.null()
    try:
        doc = parse_json_value(line)
    except:
        return None  # Not a record.
    if not doc.is_object():
        return None
    var level = _text_member(doc, "level")
    if not level:
        return None
    if level.value() != "error" and level.value() != "fatal":
        return None
    var msg = _text_member(doc, "msg")
    if not msg:
        return None
    return Optional[String]("crun: " + msg.value())


def _joined(words: List[String]) -> String:
    """`words` joined by `; `."""
    var out = String()
    for i in range(len(words)):
        if i > 0:
            out += "; "
        out += words[i]
    return out^


def crun_words(log: String) -> String:
    """The error and fatal records of `crun`'s JSON `log`, each as
    `crun: <message>`, joined by `; `. Warnings, records with no message and
    lines that are not records are left out."""
    var lines = text_lines(log)
    var words = List[String]()
    for i in range(len(lines)):
        var word = _word_of(lines[i])
        if word:
            words.append(word.value())
    return _joined(words)


def init_words(report: String) -> String:
    """The init's `report`, one `crun: <line>` for each line that is not
    empty, joined by `; `."""
    var lines = text_lines(report)
    var words = List[String]()
    for i in range(len(lines)):
        if lines[i].byte_length() > 0:
            words.append("crun: " + lines[i])
    return _joined(words)
