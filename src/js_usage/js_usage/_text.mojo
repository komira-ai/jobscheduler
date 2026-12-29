# =============================================================================
# _text.mojo: the text of a number in a stored key. Internal to the package (its
# name starts with an underscore); the root re-exports nothing of it.
#
# Not a port of a Rust file: it is Rust's `{value:010}` format, so a key sorts
# bytewise in the order of the numbers it holds.
# =============================================================================


def zero_padded(value: UInt64, width: Int) -> String:
    """The decimal text of `value`, with zeros in front up to `width` digits (a
    longer number is written whole)."""
    var digits = String(value)
    var out = String()
    for _ in range(width - digits.byte_length()):
        out += "0"
    out += digits
    return out^
