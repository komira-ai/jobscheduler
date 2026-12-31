# =============================================================================
# text.mojo: text that comes from a person or from a layout someone else wrote.
#
# The port of crates/js-bundle-cli/src/text.rs. Characters are code points as `Int`.
# =============================================================================


def forbidden(codepoint: Int) -> Bool:
    """Whether the character may not appear in an annotation or be printed as it is: a control character (which
    includes a newline and the escape that starts a terminal sequence), a line or paragraph separator, an invisible
    character (zero-width, soft hyphen, byte-order mark, tag characters), or one that changes the direction text is
    drawn in."""
    if codepoint <= 0x1F or (codepoint >= 0x7F and codepoint <= 0x9F):
        return True
    if codepoint == 0xAD or codepoint == 0x61C or codepoint == 0xFEFF or codepoint == 0x2060:
        return True
    if codepoint == 0x2028 or codepoint == 0x2029:
        return True
    if codepoint >= 0x200B and codepoint <= 0x200F:
        return True
    if codepoint >= 0x202A and codepoint <= 0x202E:
        return True
    if codepoint >= 0x2066 and codepoint <= 0x2069:
        return True
    return codepoint >= 0xE0000 and codepoint <= 0xE007F


def _hex_digit(value: Int) -> String:
    if value < 10:
        return chr(ord("0") + value)
    return chr(ord("a") + value - 10)


def _unicode_escape(codepoint: Int) -> String:
    """`\\u{` and the code in lowercase hex of at least four digits and `}`."""
    var digits = String()
    var rest = codepoint
    while rest > 0:
        var joined = _hex_digit(rest & 0xF) + digits
        digits = joined^
        rest = rest >> 4
    while digits.byte_length() < 4:
        var joined = "0" + digits
        digits = joined^
    return "\\u{" + digits + "}"


def escape(text: String) -> String:
    """`text` for one line of output: forbidden characters and backslashes are written as escapes (`\\u{001b}`,
    `\\\\`), so what is printed is what is stored and cannot start a line or a terminal sequence of its own."""
    var out = String()
    for c in text.codepoints():
        var codepoint = Int(c.to_u32())
        if forbidden(codepoint):
            out += _unicode_escape(codepoint)
        elif codepoint == 0x5C:
            out += "\\\\"
        else:
            out += chr(codepoint)
    return out^
