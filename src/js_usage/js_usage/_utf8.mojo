# =============================================================================
# _utf8.mojo: whether bytes are UTF-8 as Rust's `String::from_utf8` reads
# them, and the text they hold. Internal to the package (its name starts with
# an underscore); the root re-exports nothing of it.
#
# The port of the check inside Rust's `String::from_utf8` (std, not a file of
# this repository), which the row codecs call on every text they read. A copy
# of src/js_jobs/js_jobs/_utf8.mojo, as that one is private to its package.
#
# Differences from the Rust code: `text_of` answers an `Optional[String]`
# where Rust answers a `Result` with the position of the bad byte.
# =============================================================================


def _continuation(b: UInt8) -> Bool:
    return b >= 0x80 and b <= 0xBF


def is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8: shortest forms only, no
    surrogates (U+D800 to U+DFFF), nothing above U+10FFFF, no truncated
    sequence."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var b = bytes[i]
        if b < 0x80:
            i += 1
        elif b >= 0xC2 and b <= 0xDF:
            if i + 1 >= n or not _continuation(bytes[i + 1]):
                return False
            i += 2
        elif b >= 0xE0 and b <= 0xEF:
            if i + 2 >= n:
                return False
            var second = bytes[i + 1]
            var low = UInt8(0x80)
            var high = UInt8(0xBF)
            if b == 0xE0:
                low = 0xA0
            elif b == 0xED:
                high = 0x9F
            if second < low or second > high:
                return False
            if not _continuation(bytes[i + 2]):
                return False
            i += 3
        elif b >= 0xF0 and b <= 0xF4:
            if i + 3 >= n:
                return False
            var second = bytes[i + 1]
            var low = UInt8(0x80)
            var high = UInt8(0xBF)
            if b == 0xF0:
                low = 0x90
            elif b == 0xF4:
                high = 0x8F
            if second < low or second > high:
                return False
            if not _continuation(bytes[i + 2]) or not _continuation(bytes[i + 3]):
                return False
            i += 4
        else:
            return False
    return True


def text_of(bytes: List[UInt8]) -> Optional[String]:
    """The text `bytes` hold, or None when they are not UTF-8 by `is_utf8`."""
    if not is_utf8(bytes):
        return None
    # `is_utf8` has checked every sequence.
    return String(unsafe_from_utf8=Span(bytes))
