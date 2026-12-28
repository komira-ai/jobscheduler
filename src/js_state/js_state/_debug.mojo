# =============================================================================
# _debug.mojo: text and byte lists as Rust's `{:?}` writes them, for the
# messages this package copies from the Rust crate. Internal to the package
# (its name starts with an underscore); the root re-exports nothing of it.
#
# Not a Rust file: it stands in for `core::fmt`'s `Debug` of `str` and of
# `Vec<u8>`.
#
# Differences from Rust: Rust escapes every character its `is_printable`
# table calls non-printable or that extends a grapheme. This file keeps no
# table of Unicode 16: `_escaped` names the control characters, the no-break
# and other space separators, the format characters, the common combining
# marks (U+0300 to U+036F and the other large blocks of marks), the variation
# selectors, the private-use areas, the noncharacters, the unassigned tail of
# the Hangul block (U+D7FC to U+D7FF), the unassigned planes 4 to 13 and the
# plane-14 to plane-16 characters. A printable character such as an accented
# letter, a CJK character or an emoji is copied, as Rust copies it. A rare
# combining mark or unassigned code point outside those ranges is copied here
# and escaped by Rust.
# =============================================================================


def _ascii(mut out: List[UInt8], text: String):
    out.extend(Span(text.as_bytes()))


def _hex_digit(d: Int) -> UInt8:
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)  # `a` is 0x61


def _hex(mut out: List[UInt8], code: UInt32):
    """`\\u{<hex>}` of `code`: lowercase hex digits, no leading zeros."""
    _ascii(out, "\\u{")
    var shift = 28
    while shift > 0 and (code >> UInt32(shift)) & 0xF == 0:
        shift -= 4
    while shift >= 0:
        out.append(_hex_digit(Int((code >> UInt32(shift)) & 0xF)))
        shift -= 4
    _ascii(out, "}")


def _in(code: UInt32, low: UInt32, high: UInt32) -> Bool:
    """Whether `code` is from `low` to `high`, both included."""
    return code >= low and code <= high


def _escaped(code: UInt32) -> Bool:
    """Whether Rust's `{:?}` writes the character `code` as `\\u{..}` (see the
    banner for what is approximated)."""
    if code <= 0x1F or _in(code, 0x7F, 0xA0) or code == 0xAD:
        return True
    # Combining marks and variation selectors (grapheme extenders).
    if (
        _in(code, 0x0300, 0x036F)
        or _in(code, 0x0483, 0x0489)
        or _in(code, 0x0591, 0x05BD)
        or _in(code, 0x0610, 0x061A)
        or _in(code, 0x064B, 0x065F)
        or _in(code, 0x1AB0, 0x1AFF)
        or _in(code, 0x1DC0, 0x1DFF)
        or _in(code, 0x20D0, 0x20FF)
        or _in(code, 0xFE00, 0xFE0F)
        or _in(code, 0xFE20, 0xFE2F)
    ):
        return True
    # Space separators and format characters.
    if (
        code == 0x1680
        or code == 0x180E
        or _in(code, 0x2000, 0x200F)
        or _in(code, 0x2028, 0x202F)
        or _in(code, 0x205F, 0x206F)
        or code == 0x3000
        or code == 0xFEFF
        or _in(code, 0xFFF0, 0xFFFB)
    ):
        return True
    # Unassigned, private use and noncharacters.
    if (
        _in(code, 0xD7FC, 0xD7FF)
        or _in(code, 0xE000, 0xF8FF)
        or _in(code, 0xFDD0, 0xFDEF)
        or (code & 0xFFFE) == 0xFFFE
        or _in(code, 0x2FA20, 0x2FFFF)
        or code >= 0x323B0
    ):
        return True
    return False


def debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes
    it: `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` (lowercase,
    no leading zeros) for any other character Rust does not print (see the
    banner). Every other character, the single quote included, is copied."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    var b = text.as_bytes()
    var i = 0
    while i < len(b):
        var c = b[i]
        if c == UInt8(ord('"')) or c == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(c)
        elif c == UInt8(0x0A):
            _ascii(out, "\\n")
        elif c == UInt8(0x0D):
            _ascii(out, "\\r")
        elif c == UInt8(0x09):
            _ascii(out, "\\t")
        elif c == UInt8(0):
            _ascii(out, "\\0")
        elif c < UInt8(0x20) or c == UInt8(0x7F):
            _hex(out, UInt32(c))
        elif c < UInt8(0x80):
            out.append(c)
        else:
            # A lead byte of a well-formed UTF-8 sequence: 2, 3 or 4 bytes.
            var n = 2
            var code = UInt32(c & 0x1F)
            if c >= UInt8(0xF0):
                n = 4
                code = UInt32(c & 0x07)
            elif c >= UInt8(0xE0):
                n = 3
                code = UInt32(c & 0x0F)
            for k in range(1, n):
                code = (code << 6) | UInt32(b[i + k] & 0x3F)
            if _escaped(code):
                _hex(out, code)
            else:
                for k in range(n):
                    out.append(b[i + k])
            i += n
            continue
        i += 1
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added, and whole UTF-8 sequences of `text`
    # copied, so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


def debug_bytes(bytes: List[UInt8]) -> String:
    """`bytes` as Rust's `{:?}` of a `Vec<u8>` writes it: `[1, 2, 3]`."""
    var out = String("[")
    for i in range(len(bytes)):
        if i > 0:
            out += ", "
        out += String(bytes[i])
    out += "]"
    return out^
