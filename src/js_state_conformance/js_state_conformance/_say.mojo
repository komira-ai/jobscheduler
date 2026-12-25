# =============================================================================
# _say.mojo: `check`, the assertion of the clauses, and values as Rust's `{:?}`
# writes them, for the assertion messages the conformance suite copies from the
# Rust crate. Internal to the package
# (its name starts with an underscore); the root re-exports nothing of it.
#
# There is no Rust file this ports: the Rust suite formats with `{:?}` inline.
#
# Differences from the Rust code: Rust escapes every character its tables name
# unprintable (unassigned, private-use, format, separator characters and the
# controls). This copy escapes the controls, the format characters and
# separators of Unicode 16.0, the spaces other than U+0020, the private-use
# ranges, the noncharacters and the unassigned code points the suite's keys
# use (U+D7FC to U+D7FF); a character outside those tables is copied as it is.
# =============================================================================


from js_state import Revision


def check(ok: Bool, message: String) raises:
    """Rust's `assert!(ok, message)`: raises an `Error` holding `message` when
    `ok` is false. The message is built before the call, whether or not `ok`
    holds, so it names only values that exist in both cases."""
    if not ok:
        raise Error(message)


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
    return code >= low and code <= high


def _is_unprintable(code: UInt32) -> Bool:
    """Whether Rust's `{:?}` writes `code` as `\\u{..}`."""
    if code <= 0x1F or _in(code, 0x7F, 0x9F):
        return True
    # Spaces other than U+0020.
    if (
        code == 0xA0
        or code == 0x1680
        or _in(code, 0x2000, 0x200A)
        or code == 0x202F
        or code == 0x205F
        or code == 0x3000
    ):
        return True
    # Format characters, line and paragraph separators.
    if (
        code == 0x00AD
        or _in(code, 0x0600, 0x0605)
        or code == 0x061C
        or code == 0x06DD
        or code == 0x070F
        or _in(code, 0x0890, 0x0891)
        or code == 0x08E2
        or code == 0x180E
        or _in(code, 0x200B, 0x200F)
        or _in(code, 0x2028, 0x202E)
        or _in(code, 0x2060, 0x2064)
        or _in(code, 0x2066, 0x206F)
        or code == 0xFEFF
        or _in(code, 0xFFF9, 0xFFFB)
        or code == 0x110BD
        or code == 0x110CD
        or _in(code, 0x13430, 0x1343F)
        or _in(code, 0x1BCA0, 0x1BCA3)
        or _in(code, 0x1D173, 0x1D17A)
        or code == 0xE0001
        or _in(code, 0xE0020, 0xE007F)
    ):
        return True
    # Unassigned just below the surrogates, private use, noncharacters.
    if _in(code, 0xD7FC, 0xD7FF):
        return True
    if _in(code, 0xE000, 0xF8FF):
        return True
    if _in(code, 0xFDD0, 0xFDEF):
        return True
    if (code & 0xFFFF) >= 0xFFFE:
        return True
    return code >= 0xF0000


def debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes it:
    `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` for the
    characters this module's header names."""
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
            if _is_unprintable(code):
                _hex(out, code)
            else:
                for k in range(n):
                    out.append(b[i + k])
            i += n
            continue
        i += 1
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added, and whole UTF-8 sequences of `text` copied,
    # so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


def debug_list(items: List[String]) -> String:
    """`items` as Rust's `{:?}` writes a `Vec<&str>`: `["a", "b"]`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += debug_quoted(items[i])
    out += "]"
    return out^


def debug_u64s(items: List[UInt64]) -> String:
    """`items` as Rust's `{:?}` writes a `Vec<u64>`: `[1, 2]`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += String(items[i])
    out += "]"
    return out^


def debug_revision(revision: Revision) -> String:
    """`revision` as Rust's `{:?}` writes it: `Revision(7)`."""
    return String("Revision(") + String(revision.n) + ")"


def _decimal(mut out: String, integer: UInt64, fraction: UInt64, divisor: UInt64):
    """Rust's `Duration` decimal: the integer part, then the fraction's digits
    without trailing zeros."""
    out += String(integer)
    var frac = fraction
    var div = divisor
    if frac > 0:
        out += "."
        while frac > 0 and div > 0:
            out += String(frac // div)
            frac = frac % div
            div = div // 10


def debug_duration_ns(ns: UInt64) -> String:
    """A span of `ns` nanoseconds as Rust's `{:?}` writes a `Duration`: `5ms`,
    `2.5ms`, `1s`, `700ns`."""
    var out = String()
    var secs = ns // 1_000_000_000
    var nanos = ns % 1_000_000_000
    if secs > 0:
        _decimal(out, secs, nanos, 100_000_000)
        out += "s"
    elif nanos >= 1_000_000:
        _decimal(out, nanos // 1_000_000, nanos % 1_000_000, 100_000)
        out += "ms"
    elif nanos >= 1_000:
        _decimal(out, nanos // 1_000, nanos % 1_000, 100)
        out += String(chr(0xB5))
        out += "s"
    else:
        out += String(nanos)
        out += "ns"
    return out^
