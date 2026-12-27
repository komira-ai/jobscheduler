# =============================================================================
# _quote.mojo: a string as a JSON string literal, as serde_json writes it.
# Internal to the package (its name starts with an underscore).
# =============================================================================

from json import write_json_string


def json_string(text: String) -> String:
    """`text` as a JSON string literal with its quotes: `"` and `\\` and the
    control characters escaped, every other character copied."""
    var buf = List[UInt8]()
    write_json_string(buf, text)
    return String(unsafe_from_utf8=Span(buf))
