# =============================================================================
# _text.mojo: the text helpers the modules of this package share.
# =============================================================================


def take_chars(text: String, count: Int) -> String:
    """The first `count` characters of `text` (not bytes), all of it when it is
    shorter."""
    var bytes = text.as_bytes()
    var seen = 0
    for i in range(len(bytes)):
        # A byte that starts a character (not a continuation byte).
        if bytes[i] & 0xC0 != 0x80:
            if seen == count:
                return String(text[byte=0:i])
            seen += 1
    return text.copy()
