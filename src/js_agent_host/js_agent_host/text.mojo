# =============================================================================
# text.mojo: the small text rules the Rust readers lean on: `str::lines`,
# `str::trim`, UTF-8 validation, `{:04o}` and `{:?}` of a string.
#
# They are public because the tests of the package use them. Each works on the
# bytes of a `String`, which is UTF-8 already.
# =============================================================================


def _is_white_space(code: UInt32) -> Bool:
    """Whether `code` has the Unicode `White_Space` property, as Rust's
    `char::is_whitespace` judges it."""
    return (
        (code >= 9 and code <= 13)
        or code == 0x20
        or code == 0x85
        or code == 0xA0
        or code == 0x1680
        or (code >= 0x2000 and code <= 0x200A)
        or code == 0x2028
        or code == 0x2029
        or code == 0x202F
        or code == 0x205F
        or code == 0x3000
    )


def _sequence_length(lead: UInt8) -> Int:
    """How many bytes the well-formed UTF-8 sequence that starts with `lead`
    has."""
    if lead < UInt8(0x80):
        return 1
    if lead >= UInt8(0xF0):
        return 4
    if lead >= UInt8(0xE0):
        return 3
    return 2


def _code_at(bytes: Span[UInt8, _], at: Int) -> UInt32:
    """The code point of the well-formed UTF-8 sequence that starts at `at`."""
    var lead = bytes[at]
    var n = _sequence_length(lead)
    if n == 1:
        return UInt32(lead)
    var code = UInt32(lead & UInt8(0x1F))
    if n == 3:
        code = UInt32(lead & UInt8(0x0F))
    elif n == 4:
        code = UInt32(lead & UInt8(0x07))
    for k in range(1, n):
        code = (code << 6) | UInt32(bytes[at + k] & UInt8(0x3F))
    return code


def rust_lines(text: String) -> List[String]:
    """The lines of `text` as Rust's `str::lines` gives them: split at `\\n`,
    a `\\r` right before the `\\n` dropped, and no empty last line after a
    final `\\n`. `""` has no line, `"a\\n"` has `"a"`, and `"a\\n\\nb"` has
    `"a"`, `""` and `"b"`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    for i in range(n):
        if bytes[i] == UInt8(10):
            var end = i
            if end > start and bytes[end - 1] == UInt8(13):
                end -= 1
            out.append(String(unsafe_from_utf8=bytes[start:end]))
            start = i + 1
    if start < n:
        out.append(String(unsafe_from_utf8=bytes[start:n]))
    return out^


def rust_trim(text: String) -> String:
    """`text` without the white space at both ends, as Rust's `str::trim`
    reads it: ASCII white space and the Unicode `White_Space` set (U+0085,
    U+00A0, U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F and
    U+3000)."""
    var bytes = text.as_bytes()
    var lo = 0
    var hi = len(bytes)
    while lo < hi:
        var n = _sequence_length(bytes[lo])
        if not _is_white_space(_code_at(bytes, lo)):
            break
        lo += n
    while hi > lo:
        var at = hi - 1
        while at > lo and (bytes[at] & UInt8(0xC0)) == UInt8(0x80):
            at -= 1
        if not _is_white_space(_code_at(bytes, at)):
            break
        hi = at
    return String(unsafe_from_utf8=bytes[lo:hi])


def is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` is well-formed UTF-8 as Rust's `str::from_utf8` judges
    it: no overlong form, no surrogate, nothing above U+10FFFF, no sequence cut
    short."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var b = bytes[i]
        if b < UInt8(0x80):
            i += 1
            continue
        var need = 0
        var low = UInt8(0x80)
        var high = UInt8(0xBF)
        if b >= UInt8(0xC2) and b <= UInt8(0xDF):
            need = 1
        elif b >= UInt8(0xE0) and b <= UInt8(0xEF):
            need = 2
            if b == UInt8(0xE0):
                low = UInt8(0xA0)
            elif b == UInt8(0xED):
                high = UInt8(0x9F)
        elif b >= UInt8(0xF0) and b <= UInt8(0xF4):
            need = 3
            if b == UInt8(0xF0):
                low = UInt8(0x90)
            elif b == UInt8(0xF4):
                high = UInt8(0x8F)
        else:
            return False
        if i + need >= n:
            return False
        if bytes[i + 1] < low or bytes[i + 1] > high:
            return False
        for k in range(2, need + 1):
            var c = bytes[i + k]
            if c < UInt8(0x80) or c > UInt8(0xBF):
                return False
        i += need + 1
    return True


def _digit(d: Int) -> UInt8:
    """The lower-case hexadecimal digit of `d` (0 to 15)."""
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)


def octal(value: Int, width: Int) -> String:
    """`value` in lower-case octal, padded on the left with zeros to `width`
    digits (Rust's `{:04o}` is `octal(mode, 4)`). A negative value is written
    as zero."""
    var digits = List[UInt8]()
    var rest = value
    if rest < 0:
        rest = 0
    while rest > 0:
        digits.append(UInt8(0x30 + (rest % 8)))
        rest = rest // 8
    var out = List[UInt8]()
    var pad = width - len(digits)
    for _ in range(pad):
        out.append(UInt8(0x30))
    if len(digits) == 0 and pad <= 0:
        out.append(UInt8(0x30))
    var k = len(digits)
    while k > 0:
        k -= 1
        out.append(digits[k])
    # Only ASCII digits were written.
    return String(unsafe_from_utf8=Span(out))


def debug_quoted(text: String) -> String:
    """`text` as Rust's `{:?}` of a `&str` writes it: in double quotes, with
    `\\\\`, `\\"`, `\\n`, `\\r`, `\\t` and `\\0` escaped, every other byte
    below 0x20 and 0x7F as `\\u{xx}` (lower-case hex, no padding), and
    everything else as it is."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    for c in text.as_bytes():
        if c == UInt8(ord('"')) or c == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(c)
        elif c == UInt8(0x0A):
            out.extend(Span("\\n".as_bytes()))
        elif c == UInt8(0x0D):
            out.extend(Span("\\r".as_bytes()))
        elif c == UInt8(0x09):
            out.extend(Span("\\t".as_bytes()))
        elif c == UInt8(0):
            out.extend(Span("\\0".as_bytes()))
        elif c < UInt8(0x20) or c == UInt8(0x7F):
            out.extend(Span("\\u{".as_bytes()))
            if c >= UInt8(0x10):
                out.append(_digit(Int(c >> 4)))
            out.append(_digit(Int(c & UInt8(0xF))))
            out.append(UInt8(ord("}")))
        else:
            out.append(c)
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added and the other bytes of `text` copied whole,
    # so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


def split_whitespace(text: String) -> List[String]:
    """The words of `text` split at runs of white space, as Rust's
    `str::split_whitespace` does (the same white space as `rust_trim`); empty
    pieces are not kept."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    var start = -1
    while i < n:
        var width = _sequence_length(bytes[i])
        if _is_white_space(_code_at(bytes, i)):
            if start >= 0:
                out.append(String(unsafe_from_utf8=bytes[start:i]))
                start = -1
        elif start < 0:
            start = i
        i += width
    if start >= 0:
        out.append(String(unsafe_from_utf8=bytes[start:n]))
    return out^


def split_on(text: String, sep: UInt8) -> List[String]:
    """The pieces of `text` between each `sep` byte (an ASCII byte), empty
    pieces kept, as Rust's `str::split(char)` gives them: `""` is one empty
    piece."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(unsafe_from_utf8=bytes[start:i]))
            start = i + 1
    out.append(String(unsafe_from_utf8=bytes[start : len(bytes)]))
    return out^


def parse_u64(text: String) -> Optional[UInt64]:
    """`text` read as Rust's `u64::from_str` reads it: an optional `+`, then
    one or more ASCII digits, no white space, no more than `u64::MAX`; none
    otherwise."""
    var b = text.as_bytes()
    var i = 0
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        i = 1
    if i >= len(b):
        return None
    var value = UInt64(0)
    while i < len(b):
        var c = b[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        var digit = UInt64(c - UInt8(ord("0")))
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return value
