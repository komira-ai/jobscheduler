# =============================================================================
# _text.mojo: the text rules of Rust's standard library that the settings, the templates and the profiles read by.
#
# Mojo's own text splits and classifies differently from Rust's (`splitlines` also breaks at U+000B, U+000C,
# U+001C to U+001E, U+0085, U+2028 and U+2029; its white space is not the Unicode `White_Space` property), so each rule
# the Rust crate takes from `str::lines`, `char::is_whitespace`, `char::is_control`, `{:?}` and `from_str` is a
# function here, held to the Rust behaviour by tests/test_text.mojo.
# =============================================================================


def lines_of(text: String) -> List[String]:
    """The lines of `text` as Rust's `str::lines` gives them: split at `\\n` only, a `\\r` directly before the `\\n`
    dropped, a last line with no `\\n` kept, no empty last element after a final `\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    for i in range(n):
        if bytes[i] == 10:
            var end = i
            if end > start and bytes[end - 1] == 13:
                end -= 1
            out.append(String(unsafe_from_utf8=bytes[start:end]))
            start = i + 1
    if start < n:
        out.append(String(unsafe_from_utf8=bytes[start:n]))
    return out^


def is_space(cp: Int) -> Bool:
    """Whether `cp` has the Unicode `White_Space` property, as `char::is_whitespace`."""
    return (
        (cp >= 9 and cp <= 13)
        or cp == 32
        or cp == 0x85
        or cp == 0xA0
        or cp == 0x1680
        or (cp >= 0x2000 and cp <= 0x200A)
        or cp == 0x2028
        or cp == 0x2029
        or cp == 0x202F
        or cp == 0x205F
        or cp == 0x3000
    )


def is_control(cp: Int) -> Bool:
    """Whether `cp` is a Unicode control character (general category `Cc`), as `char::is_control`."""
    return cp < 32 or (cp >= 127 and cp <= 159)


def _unprintable(cp: Int) -> Bool:
    """Whether `{:?}` writes `cp` as `\\u{..}`: a control character or one of the invisible format characters."""
    return (
        is_control(cp)
        or cp == 0xAD
        or (cp >= 0x200B and cp <= 0x200F)
        or (cp >= 0x2028 and cp <= 0x202E)
        or (cp >= 0x2060 and cp <= 0x206F)
        or cp == 0xFEFF
    )


def _hex_of(value: Int) -> String:
    """`value` in lower-case hexadecimal with no leading zeros."""
    if value == 0:
        return "0"
    var digits = "0123456789abcdef".as_bytes()
    var rev = List[UInt8]()
    var v = value
    while v > 0:
        rev.append(digits[v & 15])
        v >>= 4
    var out = List[UInt8]()
    for i in range(len(rev)):
        out.append(rev[len(rev) - 1 - i])
    return String(unsafe_from_utf8=out)


def debug_quote(text: String) -> String:
    """`text` as Rust's `{:?}` writes a `str`: in double quotes, with `\\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0` and
    `\\u{hex}` for the other control characters; printable text, `'` included, is written as it is."""
    var out = String('"')
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if cp == 34:
            out += '\\"'
        elif cp == 92:
            out += "\\\\"
        elif cp == 10:
            out += "\\n"
        elif cp == 13:
            out += "\\r"
        elif cp == 9:
            out += "\\t"
        elif cp == 0:
            out += "\\0"
        elif _unprintable(cp):
            out += "\\u{" + _hex_of(cp) + "}"
        else:
            out += String(c)
    out += '"'
    return out^


def split_white_space(text: String) -> List[String]:
    """The words of `text`, split at runs of Unicode `White_Space` characters, as `str::split_whitespace`."""
    var out = List[String]()
    var word = String()
    for c in text.codepoints():
        if is_space(Int(c.to_u32())):
            if word.byte_length() > 0:
                out.append(word^)
                word = String()
        else:
            word += String(c)
    if word.byte_length() > 0:
        out.append(word^)
    return out^


def is_blank(text: String) -> Bool:
    """Whether `text` holds only Unicode white space (`text.trim().is_empty()`)."""
    for c in text.codepoints():
        if not is_space(Int(c.to_u32())):
            return False
    return True


def starts_with_hash_after_space(text: String) -> Bool:
    """Whether the first character of `text` that is not white space is `#` (`text.trim_start().starts_with('#')`)."""
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if not is_space(cp):
            return cp == 35
    return False


def _parse_unsigned(text: String, max: UInt64) -> Optional[UInt64]:
    """`text` as the `from_str` of an unsigned integer type whose largest value is `max`: an optional `+`, then one or
    more ASCII digits (leading zeros allowed), in range."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    if n > 0 and bytes[0] == 43:
        i = 1
    if i >= n:
        return None
    var value = UInt64(0)
    while i < n:
        var b = bytes[i]
        if b < 48 or b > 57:
            return None
        var d = UInt64(b - 48)
        if value > (max - d) // 10:
            return None
        value = value * 10 + d
        i += 1
    return Optional[UInt64](value)


def parse_u8(text: String) -> Optional[UInt8]:
    """`text` as Rust's `u8::from_str`."""
    var v = _parse_unsigned(text, 255)
    if not v:
        return None
    return Optional[UInt8](UInt8(v.value()))


def parse_u16(text: String) -> Optional[UInt16]:
    """`text` as Rust's `u16::from_str`: an optional `+`, then ASCII digits, in range."""
    var v = _parse_unsigned(text, 65535)
    if not v:
        return None
    return Optional[UInt16](UInt16(v.value()))


def parse_u32(text: String) -> Optional[UInt32]:
    """`text` as Rust's `u32::from_str`."""
    var v = _parse_unsigned(text, 4294967295)
    if not v:
        return None
    return Optional[UInt32](UInt32(v.value()))


def parse_u64(text: String) -> Optional[UInt64]:
    """`text` as Rust's `u64::from_str`."""
    return _parse_unsigned(text, 18446744073709551615)


def is_ascii_upper(b: UInt8) -> Bool:
    """Whether `b` is an ASCII upper-case letter."""
    return b >= 65 and b <= 90


def is_ascii_lower(b: UInt8) -> Bool:
    """Whether `b` is an ASCII lower-case letter."""
    return b >= 97 and b <= 122


def is_ascii_digit(b: UInt8) -> Bool:
    """Whether `b` is an ASCII digit."""
    return b >= 48 and b <= 57


def is_ascii_alnum(b: UInt8) -> Bool:
    """Whether `b` is an ASCII letter or digit."""
    return is_ascii_upper(b) or is_ascii_lower(b) or is_ascii_digit(b)


def contains_byte(text: String, b: UInt8) -> Bool:
    """Whether `text` holds the byte `b`."""
    for x in text.as_bytes():
        if x == b:
            return True
    return False


def slice_of(text: String, start: Int, end: Int) -> String:
    """The bytes of `text` from `start` up to (not including) `end`."""
    var bytes = text.as_bytes()
    return String(unsafe_from_utf8=bytes[start:end])


def find_byte(text: String, b: UInt8, from_index: Int = 0) -> Int:
    """The index of the first `b` in `text` at or after `from_index`, or -1."""
    var bytes = text.as_bytes()
    for i in range(from_index, len(bytes)):
        if bytes[i] == b:
            return i
    return -1


def rfind_byte(text: String, b: UInt8) -> Int:
    """The index of the last `b` in `text`, or -1."""
    var bytes = text.as_bytes()
    var i = len(bytes) - 1
    while i >= 0:
        if bytes[i] == b:
            return i
        i -= 1
    return -1
