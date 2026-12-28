# =============================================================================
# text.mojo: the characters no text a person or a log may read is allowed to
# hold: one predicate, `hidden`, for every package that checks such text, so
# the server and the agent refuse the same characters.
#
# The port of `js_types::text` (crates/js-types/src/text.rs). A module of its
# own, reached by its path (`from js_types.text import hidden`).
#
# The Rust code keeps the format characters in a table of 21 ranges; this port
# writes the same 21 ranges as comparisons, one line each, in the same order.
# =============================================================================


def hidden(c: Codepoint) -> Bool:
    """Whether `c` must not appear in text a person or a log may read: a
    control character, a format character or a line or paragraph separator."""
    var code = c.to_u32()
    return _is_control(code) or _is_format(code)


def _is_control(code: UInt32) -> Bool:
    """Whether `code` is a control character (general category Cc): U+0000 to
    U+001F and U+007F to U+009F."""
    return code <= 0x1F or (code >= 0x7F and code <= 0x9F)


def _in(code: UInt32, low: UInt32, high: UInt32) -> Bool:
    """Whether `code` is from `low` to `high`, both included."""
    return code >= low and code <= high


def _is_format(code: UInt32) -> Bool:
    """The Unicode format characters (general category Cf) of Unicode 16.0, as
    listed by UCD 16.0.0, and U+2028 and U+2029 (categories Zl and Zp). None
    draws a glyph, but each can reorder or hide the text around it."""
    return (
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
    )
