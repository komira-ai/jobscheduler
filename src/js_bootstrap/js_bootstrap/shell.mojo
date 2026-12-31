# =============================================================================
# shell.mojo: quoting and the text of one boot step.
#
# The port of crates/js-lease-server/src/bootstrap/shell.rs. Every value that
# comes from a plan or a secret is quoted here, so no step can add shell syntax.
# =============================================================================

comptime _HEX_DIGITS: StaticString = "0123456789abcdef"


def _is_plain_byte(b: UInt8) -> Bool:
    """Whether a byte means nothing to the shell: an ASCII letter or digit,
    or one of `_ @ % + = : , . / -`."""
    if b >= 0x30 and b <= 0x39:
        return True
    if b >= 0x41 and b <= 0x5A:
        return True
    if b >= 0x61 and b <= 0x7A:
        return True
    return (
        b == UInt8(ord("_"))
        or b == UInt8(ord("@"))
        or b == UInt8(ord("%"))
        or b == UInt8(ord("+"))
        or b == UInt8(ord("="))
        or b == UInt8(ord(":"))
        or b == UInt8(ord(","))
        or b == UInt8(ord("."))
        or b == UInt8(ord("/"))
        or b == UInt8(ord("-"))
    )


def word(text: String) -> String:
    """`text` as one shell word: as it is when it holds only characters that
    mean nothing to the shell, otherwise in single quotes."""
    var plain = text.byte_length() > 0
    for b in text.as_bytes():
        if not _is_plain_byte(b):
            plain = False
            break
    if plain:
        return text
    return single_quoted(text)


def single_quoted(text: String) -> String:
    """`text` in single quotes, always. A quote inside it closes the string, is
    written escaped, and opens it again."""
    return "'" + text.replace("'", "'\\''") + "'"


def unit_quoted(text: String) -> String:
    """`text` as a double-quoted value of a systemd unit file: `\\`, `"`, `%`
    and `$` are escaped, so the value is one argument and nothing in it is
    expanded."""
    var escaped = text.replace("\\", "\\\\")
    escaped = escaped.replace('"', '\\"')
    escaped = escaped.replace("%", "%%")
    escaped = escaped.replace("$", "$$")
    return '"' + escaped + '"'


def hex(digest: List[UInt8]) -> String:
    """A SHA-256 as lowercase hex, two digits to a byte."""
    var digits = _HEX_DIGITS.as_bytes()
    var out = List[UInt8]()
    for b in digest:
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 0xF)])
    return String(unsafe_from_utf8=Span(out))
