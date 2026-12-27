# =============================================================================
# _text.mojo: the byte-level text helpers the modules share (the same helpers as js_mac_provision's).
#
# The Rust crate uses `str::lines`, `str::trim`, `split_whitespace`, `split_once`, `{:?}` and `parse`. These are
# their ASCII forms over the bytes of a `String` (the texts this package reads are `pfctl`'s output, flags files and
# its own rules). Not part of the public API.
# =============================================================================


def _is_space(c: UInt8) -> Bool:
    """Whether `c` is an ASCII whitespace byte (space, tab, newline, vertical tab, form feed, carriage return)."""
    return c == 32 or (c >= 9 and c <= 13)


def slice_of(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to (not including) `end`."""
    var bytes = text.as_bytes()
    return String(unsafe_from_utf8=bytes[start:end])


def trim(text: String) -> String:
    """`text` without the ASCII whitespace at both ends."""
    var bytes = text.as_bytes()
    var lo = 0
    var hi = len(bytes)
    while lo < hi and _is_space(bytes[lo]):
        lo += 1
    while hi > lo and _is_space(bytes[hi - 1]):
        hi -= 1
    return String(unsafe_from_utf8=bytes[lo:hi])


def trim_start(text: String) -> String:
    """`text` without the ASCII whitespace at its start."""
    var bytes = text.as_bytes()
    var lo = 0
    while lo < len(bytes) and _is_space(bytes[lo]):
        lo += 1
    return String(unsafe_from_utf8=bytes[lo:len(bytes)])


def lines_of(text: String) -> List[String]:
    """The lines of `text` as Rust's `str::lines` gives them: split at `\\n`, a `\\r` before it dropped, no empty
    last line after a final `\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    var n = len(bytes)
    for i in range(n):
        if bytes[i] == 10:
            var end = i
            if end > start and bytes[end - 1] == 13:
                end -= 1
            out.append(String(unsafe_from_utf8=bytes[start:end]))
            start = i + 1
    if start < n:
        var end = n
        if bytes[end - 1] == 13:
            end -= 1
        out.append(String(unsafe_from_utf8=bytes[start:end]))
    return out^


def split_ws(text: String) -> List[String]:
    """The words of `text`, split at runs of ASCII whitespace."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    while i < n:
        while i < n and _is_space(bytes[i]):
            i += 1
        var start = i
        while i < n and not _is_space(bytes[i]):
            i += 1
        if i > start:
            out.append(String(unsafe_from_utf8=bytes[start:i]))
    return out^


def split_on(text: String, sep: UInt8) -> List[String]:
    """The pieces of `text` between each `sep` byte, empty pieces kept (so `""` is one empty piece)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(unsafe_from_utf8=bytes[start:i]))
            start = i + 1
    out.append(String(unsafe_from_utf8=bytes[start:len(bytes)]))
    return out^


def find_byte(text: String, byte: UInt8) -> Int:
    """The index of the first `byte` in `text`, or -1."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == byte:
            return i
    return -1


def join(parts: List[String], sep: String) -> String:
    """The `parts` with `sep` between them."""
    var out = String()
    for i in range(len(parts)):
        if i > 0:
            out += sep
        out += parts[i]
    return out^


def all_digits(text: String) -> Bool:
    """Whether `text` is one or more ASCII digits."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return False
    return True


def parse_unsigned(text: String, limit: UInt64) -> Optional[UInt64]:
    """`text` as a whole number no larger than `limit`, as Rust's `parse` reads one: ASCII digits with an optional
    leading `+`. Empty when it is not one or is too large."""
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 1 and bytes[0] == 43:
        i = 1
    if i >= len(bytes):
        return None
    var value = UInt64(0)
    while i < len(bytes):
        var c = bytes[i]
        if c < 48 or c > 57:
            return None
        var digit = UInt64(c - 48)
        # value * 10 + digit must not pass `limit`.
        if value > (limit - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return value


def _hex(value: Int) -> String:
    """`value` in lowercase hexadecimal."""
    var digits = String("0123456789abcdef")
    var bytes = digits.as_bytes()
    if value == 0:
        return String("0")
    var out = String()
    var rest = value
    var reversed = List[UInt8]()
    while rest > 0:
        reversed.append(bytes[rest % 16])
        rest = rest // 16
    var i = len(reversed)
    while i > 0:
        i -= 1
        out += chr(Int(reversed[i]))
    return out^


def debug_str(text: String) -> String:
    """`text` quoted as Rust's `{:?}` writes a string: `\\"`, `\\\\`, `\\n`, `\\r`, `\\t` and `\\0` escaped, other control
    characters as `\\u{..}`, everything else as it is."""
    var out = String('"')
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        var c = bytes[i]
        var escape = String()
        if c == 34:
            escape = String('\\"')
        elif c == 92:
            escape = String("\\\\")
        elif c == 10:
            escape = String("\\n")
        elif c == 13:
            escape = String("\\r")
        elif c == 9:
            escape = String("\\t")
        elif c == 0:
            escape = String("\\0")
        elif c < 32 or c == 127:
            escape = "\\u{" + _hex(Int(c)) + "}"
        if escape.byte_length() > 0:
            out += String(unsafe_from_utf8=bytes[start:i])
            out += escape
            start = i + 1
    out += String(unsafe_from_utf8=bytes[start:len(bytes)])
    out += '"'
    return out^


def is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` is well-formed UTF-8 (RFC 3629): no overlong form, no surrogate, nothing above U+10FFFF, no
    sequence cut short."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = Int(bytes[i])
        if c < 0x80:
            i += 1
            continue
        # The number of continuation bytes, and the range of the first one.
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c == 0xE0:
            need = 2
            lo = 0xA0
        elif c == 0xED:
            need = 2
            hi = 0x9F
        elif c >= 0xE1 and c <= 0xEF:
            need = 2
        elif c == 0xF0:
            need = 3
            lo = 0x90
        elif c == 0xF4:
            need = 3
            hi = 0x8F
        elif c >= 0xF1 and c <= 0xF3:
            need = 3
        else:
            return False
        if i + need >= n:
            return False
        var first = Int(bytes[i + 1])
        if first < lo or first > hi:
            return False
        for k in range(2, need + 1):
            var b = Int(bytes[i + k])
            if b < 0x80 or b > 0xBF:
                return False
        i += need + 1
    return True


def octal4(value: Int) -> String:
    """`value` in octal, at least four digits (`{:04o}`)."""
    var digits = List[UInt8]()
    var rest = value
    while rest > 0:
        digits.append(UInt8(48 + rest % 8))
        rest = rest // 8
    while len(digits) < 4:
        digits.append(48)
    var out = String()
    var i = len(digits)
    while i > 0:
        i -= 1
        out += chr(Int(digits[i]))
    return out^
