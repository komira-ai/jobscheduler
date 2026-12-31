# =============================================================================
# _text.mojo: the few text helpers the verbs share: words, blank lines and a lossy decode, as Rust's `str` methods give
# them.
# =============================================================================

from crypto import hex_lower, sha256
from js_mdm_core import is_space


def lossy(bytes: List[UInt8]) -> String:
    """`bytes` as text, a byte that is not UTF-8 shown as U+FFFD (`String::from_utf8_lossy`)."""
    return String(from_utf8_lossy=bytes)


def is_blank(text: String) -> Bool:
    """Whether `text` is empty or holds only white space."""
    for c in text.codepoints():
        if not is_space(Int(c.to_u32())):
            return False
    return True


def words(text: String) -> List[String]:
    """The words of `text` split at white space (`str::split_whitespace`)."""
    var out = List[String]()
    var word = String()
    for c in text.codepoints():
        if is_space(Int(c.to_u32())):
            if word.byte_length() > 0:
                out.append(word)
                word = String()
        else:
            word += String(c)
    if word.byte_length() > 0:
        out.append(word)
    return out^


def sha_hex(bytes: List[UInt8]) -> String:
    """The sha256 of `bytes` as 64 lower-case hex digits."""
    var sum = sha256(Span(bytes))
    return hex_lower(Span(sum))


def joined(items: List[String], sep: String) -> String:
    """`items` joined with `sep`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += sep
        out += items[i]
    return out^


def contains(items: List[String], item: String) -> Bool:
    """Whether `item` is one of `items`."""
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False
