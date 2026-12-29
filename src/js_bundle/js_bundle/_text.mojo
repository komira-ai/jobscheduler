# =============================================================================
# _text.mojo: small text helpers shared by the modules of the package: hex
# numbers, UTF-8 decoding by hand, Rust's `char::escape_default`, and
# `String::from_utf8_lossy`. Internal to the package.
# =============================================================================


def hex_text(value: UInt32, upper: Bool, width: Int) -> String:
    """`value` in hex, in upper or lower case, padded with zeros to `width`
    digits (Rust's `{:04X}` and `{:x}`)."""
    var digits = List[UInt8]()
    var v = value
    var a = UInt8(0x41) if upper else UInt8(0x61)
    while v > 0:
        var d = UInt8(v & 0xF)
        digits.append(UInt8(0x30) + d if d < 10 else a + (d - 10))
        v = v >> 4
    while len(digits) < width or len(digits) == 0:
        digits.append(UInt8(0x30))
    digits.reverse()
    return String(unsafe_from_utf8=Span(digits))


def decode_width(lead: UInt8) -> Int:
    """The bytes of the UTF-8 sequence a lead byte starts: 1 for ASCII and
    for a byte that starts nothing."""
    if lead >= UInt8(0xF0):
        return 4
    if lead >= UInt8(0xE0):
        return 3
    if lead >= UInt8(0xC0):
        return 2
    return 1


def code_at(bytes: Span[UInt8, _], at: Int, width: Int) -> UInt32:
    """The code point of the well-formed sequence of `width` bytes at `at`."""
    var lead = UInt32(bytes[at])
    if width == 1:
        return lead
    var code = lead & (UInt32(0x7F) >> UInt32(width))
    for k in range(1, width):
        code = (code << 6) | (UInt32(bytes[at + k]) & 0x3F)
    return code


def is_forbidden_code(code: UInt32) -> Bool:
    """Whether a code point may not appear in a placeholder string or a
    path: Unicode `Cc` (the C0 controls, DEL and the C1 controls), the line
    and paragraph separators and the bidirectional controls."""
    return (
        code < 0x20
        or (code >= 0x7F and code <= 0x9F)
        or code == 0x2028
        or code == 0x2029
        or (code >= 0x202A and code <= 0x202E)
        or (code >= 0x2066 and code <= 0x2069)
    )


def escape_default(code: UInt32, mut out: List[UInt8]):
    """Appends Rust's `char::escape_default` of a code point to `out`: `\\t`,
    `\\r`, `\\n`, a quote or backslash escaped, printable ASCII as it is and
    anything else as `\\u{hex}`."""
    if code == 0x09:
        out.extend(Span("\\t".as_bytes()))
    elif code == 0x0D:
        out.extend(Span("\\r".as_bytes()))
    elif code == 0x0A:
        out.extend(Span("\\n".as_bytes()))
    elif code == 0x22 or code == 0x27 or code == 0x5C:
        out.append(UInt8(0x5C))
        out.append(UInt8(code))
    elif code >= 0x20 and code < 0x7F:
        out.append(UInt8(code))
    else:
        out.extend(Span("\\u{".as_bytes()))
        out.extend(Span(hex_text(code, False, 0).as_bytes()))
        out.append(UInt8(ord("}")))


def lossy(bytes: Span[UInt8, _]) -> String:
    """`bytes` as text, each ill-formed part replaced by one U+FFFD, as
    Rust's `String::from_utf8_lossy` does."""
    var out = List[UInt8]()
    var n = len(bytes)
    var i = 0
    while i < n:
        var b = bytes[i]
        if b < UInt8(0x80):
            out.append(b)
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
        # how many bytes of the sequence are well formed so far
        var used = 1
        var good = need > 0
        if good:
            if i + 1 < n and bytes[i + 1] >= low and bytes[i + 1] <= high:
                used = 2
                for k in range(2, need + 1):
                    if i + k < n and bytes[i + k] >= UInt8(0x80) and bytes[i + k] <= UInt8(0xBF):
                        used += 1
                    else:
                        good = False
                        break
                if used < need + 1:
                    good = False
            else:
                good = False
        if good:
            for k in range(need + 1):
                out.append(bytes[i + k])
        else:
            out.append(UInt8(0xEF))
            out.append(UInt8(0xBF))
            out.append(UInt8(0xBD))
        i += used
    return String(unsafe_from_utf8=Span(out))
