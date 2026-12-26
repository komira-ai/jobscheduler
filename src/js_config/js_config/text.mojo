# =============================================================================
# text.mojo: the small text rules the Rust readers lean on: `{:?}` quoting,
# Rust's integer parse, digit checks, and joining a list.
# =============================================================================

from js_types._debug import debug_quoted


def quoted(text: String) -> String:
    """`text` as Rust's `{:?}` of a `str` writes it: in double quotes, with
    `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0` and `\\u{..}` escapes."""
    return debug_quoted(text)


def joined(items: List[String], sep: String) -> String:
    """`items` written one after the other with `sep` between them."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += sep
        out += items[i]
    return out^


def all_digits(text: String) -> Bool:
    """Whether every byte of `text` is an ASCII digit (true of empty text, as
    Rust's `all` is)."""
    for b in text.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return False
    return True


def rust_u64(text: String) -> Optional[UInt64]:
    """`text` read as Rust's `u64::from_str` reads it: an optional `+`, then
    one or more ASCII digits, no more than `u64::MAX`; none otherwise."""
    var b = text.as_bytes()
    var i = 0
    if len(b) > 0 and b[0] == UInt8(ord("+")):
        i = 1
    if i >= len(b):
        return None
    var value = UInt64(0)
    while i < len(b):
        var c = b[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        var digit = UInt64(c - UInt8(ord("0")))
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return value


def contains_word(words: List[String], word: String) -> Bool:
    """Whether `word` is one of `words`."""
    for w in words:
        if w == word:
            return True
    return False


def sorted_words(var words: List[String]) -> List[String]:
    """`words` in the byte order of their UTF-8 text, the order of a Rust
    `BTreeMap<String, _>` or `BTreeSet<String>`."""
    # Insertion sort: the lists here are a few dozen names at most.
    for i in range(1, len(words)):
        var j = i
        while j > 0 and _less(words[j], words[j - 1]):
            var held = words[j - 1].copy()
            words[j - 1] = words[j].copy()
            words[j] = held^
            j -= 1
    return words^


def _less(a: String, b: String) -> Bool:
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)
