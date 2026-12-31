# =============================================================================
# _text.mojo: the few text operations of Rust's `str` that the parsers of this
# package use and Mojo's `String` does not give in the same form. Internal to
# the package (its name starts with an underscore); the root re-exports
# nothing of it.
#
# Each function reads bytes, never a pointer, and says in its docstring which
# `str` method it stands for.
# =============================================================================


def lines(text: String) -> List[String]:
    """`str::lines`: the pieces between `\\n`, each without the `\\r` before
    its `\\n` (a final piece with no `\\n` after it keeps a trailing `\\r`);
    a final empty piece after the last `\\n` is not a line, and the empty text
    has none."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    var i = 0
    while i <= n:
        if i == n or bytes[i] == UInt8(0x0A):
            if i == n and start == n:
                break
            var stop = i
            if i < n and stop > start and bytes[stop - 1] == UInt8(0x0D):
                stop -= 1
            out.append(String(text[byte=start:stop]))
            start = i + 1
        i += 1
    return out^


def is_whitespace(code: UInt32) -> Bool:
    """`char::is_whitespace`: the Unicode `White_Space` property."""
    return (
        (code >= 0x09 and code <= 0x0D)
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


def has_whitespace(text: String) -> Bool:
    """`text.contains(char::is_whitespace)`."""
    for c in text.codepoints():
        if is_whitespace(c.to_u32()):
            return True
    return False


def ascii_lower(text: String) -> String:
    """`str::to_ascii_lowercase`: ASCII upper-case letters become lower case,
    every other byte is kept."""
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            out.append(b + UInt8(32))
        else:
            out.append(b)
    # Only ASCII bytes were changed, so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


def eq_ignore_ascii_case(a: String, b: String) -> Bool:
    """`str::eq_ignore_ascii_case`."""
    return ascii_lower(a) == ascii_lower(b)


@fieldwise_init
struct Split(Copyable, Movable):
    """The two parts `split_once` makes of a text."""

    var head: String
    var tail: String


def split_once(text: String, sep: String) -> Optional[Split]:
    """`str::split_once`: the text before and after the first `sep`, or None
    when it holds none."""
    var at = text.find(sep).or_else(-1)
    if at < 0:
        return None
    return Optional[Split](
        Split(String(text[byte=0:at]), String(text[byte = at + sep.byte_length() :]))
    )


def strip_prefix(text: String, prefix: String) -> Optional[String]:
    """`str::strip_prefix`: the text after `prefix`, or None when it does not
    start with it."""
    if not text.startswith(prefix):
        return None
    return Optional[String](String(text[byte = prefix.byte_length() :]))


def strip_suffix(text: String, suffix: String) -> Optional[String]:
    """`str::strip_suffix`: the text before `suffix`, or None when it does not
    end with it."""
    if not text.endswith(suffix):
        return None
    return Optional[String](String(text[byte=0 : text.byte_length() - suffix.byte_length()]))


def is_ascii_hexdigit(b: UInt8) -> Bool:
    """`u8::is_ascii_hexdigit`."""
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
    )


def hex_value(b: UInt8) -> UInt32:
    """The value of one ASCII hex digit `b`."""
    if b <= UInt8(ord("9")):
        return UInt32(b - UInt8(ord("0")))
    if b <= UInt8(ord("F")):
        return UInt32(b - UInt8(ord("A"))) + 10
    return UInt32(b - UInt8(ord("a"))) + 10
