# =============================================================================
# _debug.mojo: text as Rust's `{:?}` of a `str` writes it, for the message of
# `FieldParseError`. Internal to the package.
#
# What differs from Rust: `\"`, `\\`, `\n`, `\r`, `\t`, `\0` and `\u{..}` for
# the other ASCII control bytes are escaped as Rust does; every non-ASCII
# character is copied (Rust escapes the non-printable ones among them).
# =============================================================================


def _hex_digit(d: Int) -> UInt8:
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)  # `a` is 0x61


def debug_quoted(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` does for
    ASCII, with every non-ASCII byte copied."""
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
                out.append(_hex_digit(Int(c >> 4)))
            out.append(_hex_digit(Int(c & 0xF)))
            out.append(UInt8(ord("}")))
        else:
            out.append(c)
    out.append(UInt8(ord('"')))
    return String(unsafe_from_utf8=Span(out))
