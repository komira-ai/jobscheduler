# =============================================================================
# _rules.mojo: the byte rules the names, the endpoint and the prefix grant share.
#
# The port of `allowed`, `segment_ok` and the bucket rule of crates/js-logstore (layout.rs, credential.rs,
# presigned.rs), and of the checked add of an expiry to a time (`SystemTime::checked_add`). Everything here is pure.
# =============================================================================

comptime NS_PER_SEC: UInt64 = 1_000_000_000
"""Nanoseconds in a second."""

comptime MAX_PREFIX_LEN: Int = 512
"""The longest log prefix, in bytes."""

comptime _SLASH = UInt8(ord("/"))
comptime _DOT = UInt8(ord("."))
comptime _DASH = UInt8(ord("-"))
comptime _UNDERSCORE = UInt8(ord("_"))


def is_lower(b: UInt8) -> Bool:
    """Whether `b` is an ASCII lower-case letter."""
    return b >= UInt8(ord("a")) and b <= UInt8(ord("z"))


def is_digit(b: UInt8) -> Bool:
    """Whether `b` is an ASCII digit."""
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def is_alnum(b: UInt8) -> Bool:
    """Whether `b` is an ASCII letter or digit."""
    return is_lower(b) or is_digit(b) or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))


def bucket_ok(name: String) -> Bool:
    """Whether `name` is 3 to 63 bytes of `[a-z0-9.-]`."""
    var bytes = name.as_bytes()
    if len(bytes) < 3 or len(bytes) > 63:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        if not (is_lower(b) or is_digit(b) or b == _DOT or b == _DASH):
            return False
    return True


def _allowed(b: UInt8) -> Bool:
    """Whether `b` is in `[A-Za-z0-9._-]`."""
    return is_alnum(b) or b == _DOT or b == _DASH or b == _UNDERSCORE


def _segment_ok(bytes: Span[UInt8, _], start: Int, end: Int) -> Bool:
    """Whether `bytes[start:end]` is a segment a log prefix may hold: not empty, not `.` or `..`, only allowed bytes."""
    var length = end - start
    if length == 0:
        return False
    if length == 1 and bytes[start] == _DOT:
        return False
    if length == 2 and bytes[start] == _DOT and bytes[start + 1] == _DOT:
        return False
    for i in range(start, end):
        if not _allowed(bytes[i]):
            return False
    return True


def segments_ok(text: String) -> Bool:
    """Whether `text` is `/`-separated segments that a log prefix may hold. The empty text is one empty segment, so it
    is not."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var start = 0
    for i in range(n + 1):
        if i == n or bytes[i] == _SLASH:
            if not _segment_ok(bytes, start, i):
                return False
            start = i + 1
    return True


def checked_expiry(now_ns: UInt64, ttl_secs: UInt64) -> Optional[UInt64]:
    """`now_ns` plus `ttl_secs` seconds in nanoseconds, or none when the sum is more than a `UInt64` holds."""
    if ttl_secs > UInt64.MAX // NS_PER_SEC:
        return Optional[UInt64]()
    var ttl_ns = ttl_secs * NS_PER_SEC
    if ttl_ns > UInt64.MAX - now_ns:
        return Optional[UInt64]()
    return Optional[UInt64](now_ns + ttl_ns)
