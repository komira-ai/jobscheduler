# =============================================================================
# text.mojo: text from a registry or a caller, made safe to put in an error:
# cut to a bounded length, control characters escaped, and URLs without
# anything that is a secret.
#
# The port of crates/js-oci/src/text.rs. What differs from Rust: `escape` is
# `str::escape_debug` for the characters a hostile text uses (controls, quotes,
# backslash); a combining mark or an unassigned code point is not escaped
# (`js_types.debug_quoted` has the same limit).
# =============================================================================

from js_types import debug_quoted

# The most bytes of server-supplied text an error carries.
comptime CLIP: Int = 128


def clip(text: String) -> String:
    """`text` cut to at most 128 bytes, at a character boundary, with an
    ellipsis (U+2026) when something was cut. Nothing is escaped: it is for a
    value an error prints with `{:?}`."""
    var bytes = text.as_bytes()
    if len(bytes) <= CLIP:
        return text.copy()
    var end = CLIP
    while end > 0 and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end]) + chr(0x2026)


def escape(text: String) -> String:
    """`clip`ped `text` with control characters, quotes and backslashes
    escaped, so it stays on one line and cannot move a terminal's cursor or
    colour its output."""
    var quoted = debug_quoted(clip(text))
    var inner = String(quoted[byte = 1 : quoted.byte_length() - 1])
    return inner.replace("'", "\\'")


def shown(text: String) -> String:
    """`escape`d `text` in double quotes."""
    return '"' + escape(text) + '"'


def scheme_byte(b: UInt8) -> Bool:
    """Whether the byte `b` may be in a URI scheme after its first letter."""
    return (
        (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or b == UInt8(ord("+"))
        or b == UInt8(ord("-"))
        or b == UInt8(ord("."))
    )


def _first_of(bytes: Span[UInt8, _], start: Int, chars: String) -> Int:
    """The index of the first byte at or after `start` that is one of `chars`,
    or the length."""
    var set = chars.as_bytes()
    for i in range(start, len(bytes)):
        for k in range(len(set)):
            if bytes[i] == set[k]:
                return i
    return len(bytes)


def url_shown(url: String) -> String:
    """`url` as an error may show it: scheme, host, port and path. The
    userinfo, the query and the fragment are dropped, since a registry's
    redirect to a CDN carries a signature in its query, and the result is
    `escape`d like any server text."""
    var bytes = url.as_bytes()
    var scheme = String()
    var start = 0
    var at = url.find("://").or_else(-1)
    if at >= 0:
        var ok = True
        for i in range(at):
            if not scheme_byte(bytes[i]):
                ok = False
                break
        if ok:
            scheme = String(url[byte=0:at]) + "://"
            start = at + 3
    var slashes = String()
    if scheme.byte_length() == 0 and start + 1 < len(bytes):
        if bytes[start] == UInt8(ord("/")) and bytes[start + 1] == UInt8(ord("/")):
            slashes = "//"
            start += 2
    var end = _first_of(bytes, start, "/?#")
    var host_at = start
    for i in range(start, end):
        if bytes[i] == UInt8(ord("@")):
            host_at = i + 1
    var host = String(url[byte=host_at:end])
    var path_end = _first_of(bytes, end, "?#")
    var path = String(url[byte=end:path_end])
    return escape(scheme + slashes + host + path)
