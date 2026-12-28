# =============================================================================
# _debug.mojo: text as Rust's `{:?}` writes it, for the messages this package
# copies from the Rust crate. Internal to the package (its name starts with an
# underscore); the root re-exports nothing of it.
# =============================================================================


from .text import _is_control, _is_format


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


def debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes
    it: `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` for any
    other control character (U+0000 to U+001F, U+007F to U+009F) and for the
    format characters and line and paragraph separators `js_types.text.hidden`
    names. Every other character is copied. Rust also escapes unassigned,
    private-use and combining characters, which this does not."""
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
            if _is_control(code) or _is_format(code):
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
