# =============================================================================
# scan.mojo: the C8 range scan: the request (`ScanRange`, `Bound`,
# `Direction`), the token a page hands back (`ResumeToken`), the page
# (`ScanPage`), and the helpers every back end turns a request into a span of
# keys with (`KeySpan`, `span_of`, `successor`, `page_of`).
#
# The port of the scan values of `js_state::types`
# (crates/js-state/src/types.rs) and of `Span`, `tighter`, `successor` and
# `page_of` of `js_state::store` (crates/js-state/src/store.rs).
#
# Differences from the Rust code: `Bound` is `std::ops::Bound<&str>` as an
# owned tagged struct (`Bound.unbounded()`, `included(key)`, `excluded(key)`).
# `ScanRange` owns its prefix and bounds, and `ScanRange.resume` takes the
# token by value. `ScanRange.limit` is an `Int`: a limit below 1 is read as 1,
# as `NonZeroUsize` cannot be 0 (`ScanRange.new` and `with_limit` store it
# as given; `page_of` reads a limit below 1 as 1). `KeySpan` (Rust's `Span`, renamed: Mojo's builtin `Span` keeps its name)
# holds its lower side as `lower_key` and `lower_included` (Rust's `Lower`)
# and its upper side as a `Bound`; `span_of` is `Span::of`, and `Span::bounds`
# is not ported. Keys are compared bytewise on their UTF-8, which is code
# point order, by `compare_keys`.
# =============================================================================

from ._debug import debug_quoted
from .types import Entry

# The tags of `Bound`.
comptime _UNBOUNDED: UInt8 = 0
comptime _INCLUDED: UInt8 = 1
comptime _EXCLUDED: UInt8 = 2


def compare_keys(a: String, b: String) -> Int:
    """Orders two keys as Rust's `str::cmp` does and SQLite's BINARY collation
    does, bytewise on their UTF-8: -1, 0 or 1."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x)
    if len(y) < n:
        n = len(y)
    for i in range(n):
        if x[i] != y[i]:
            if x[i] < y[i]:
                return -1
            return 1
    if len(x) == len(y):
        return 0
    if len(x) < len(y):
        return -1
    return 1


struct Bound(Copyable, Movable, Equatable, Writable):
    """One end of a scan's key range: `Bound.unbounded()`,
    `Bound.included(key)` or `Bound.excluded(key)`."""

    var _tag: UInt8
    var _key: String

    def __init__(out self, tag: UInt8, var key: String):
        self._tag = tag
        self._key = key^

    @staticmethod
    def unbounded() -> Bound:
        """No limit on this side."""
        return Bound(_UNBOUNDED, String())

    @staticmethod
    def included(key: String) -> Bound:
        """Keys up to and including `key` (or from `key` on)."""
        return Bound(_INCLUDED, key.copy())

    @staticmethod
    def excluded(key: String) -> Bound:
        """Keys up to but not including `key` (or past `key`)."""
        return Bound(_EXCLUDED, key.copy())

    def is_unbounded(self) -> Bool:
        """Whether there is no limit on this side."""
        return self._tag == _UNBOUNDED

    def is_included(self) -> Bool:
        """Whether the bound's key itself is inside."""
        return self._tag == _INCLUDED

    def is_excluded(self) -> Bool:
        """Whether the bound's key itself is outside."""
        return self._tag == _EXCLUDED

    def key(self) -> String:
        """The bound's key; empty when unbounded."""
        return self._key.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._key == other._key

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Unbounded`, `Included("k")` or `Excluded("k")`."""
        if self._tag == _UNBOUNDED:
            writer.write("Unbounded")
        elif self._tag == _INCLUDED:
            writer.write("Included(", debug_quoted(self._key), ")")
        else:
            writer.write("Excluded(", debug_quoted(self._key), ")")


struct Direction(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which way a C8 scan walks the key order: `Direction.forward()` (ascending,
    from the lower bound up) or `Direction.reverse()` (descending, from the
    upper bound down: newest first over keys that embed an ascending time, or
    the last key at or before a bound with a limit of 1)."""

    var _reverse: Bool

    def __init__(out self, reverse: Bool):
        self._reverse = reverse

    @staticmethod
    def forward() -> Direction:
        """Ascending key order."""
        return Direction(False)

    @staticmethod
    def reverse() -> Direction:
        """Descending key order."""
        return Direction(True)

    def is_forward(self) -> Bool:
        """Whether the scan walks ascending."""
        return not self._reverse

    def is_reverse(self) -> Bool:
        """Whether the scan walks descending."""
        return self._reverse

    def __eq__(self, other: Self) -> Bool:
        return self._reverse == other._reverse

    def __ne__(self, other: Self) -> Bool:
        return self._reverse != other._reverse

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Forward` or `Reverse`."""
        if self._reverse:
            writer.write("Reverse")
        else:
            writer.write("Forward")


struct ResumeToken(Copyable, Movable, Equatable, Comparable, Writable):
    """Where a paged range scan resumes (C8): past the last key of the page
    that returned it, in the scan's direction (`ScanRange.resume`). It is a
    key, not a position in a snapshot, so it stays valid across commits and
    restarts; a caller may carry it in a URL (`key`, `after`)."""

    var _key: String

    def __init__(out self, var key: String):
        self._key = key^

    @staticmethod
    def after(key: String) -> ResumeToken:
        """The token that resumes a scan past `key`."""
        return ResumeToken(key.copy())

    def key(self) -> String:
        """The last key the page returned."""
        return self._key.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._key == other._key

    def __ne__(self, other: Self) -> Bool:
        return self._key != other._key

    def __lt__(self, other: Self) -> Bool:
        return compare_keys(self._key, other._key) < 0

    def __le__(self, other: Self) -> Bool:
        return compare_keys(self._key, other._key) <= 0

    def __gt__(self, other: Self) -> Bool:
        return compare_keys(self._key, other._key) > 0

    def __ge__(self, other: Self) -> Bool:
        return compare_keys(self._key, other._key) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ResumeToken("<key>")`."""
        writer.write("ResumeToken(", debug_quoted(self._key), ")")


@fieldwise_init
struct ScanRange(Copyable, Movable, Equatable, Writable):
    """One page request of a C8 range scan: the live keys under `prefix` that
    lie within `lower` and `upper`, walked in `direction`, at most `limit` of
    them.

    The bounds are positions in the key order whichever way the scan walks; a
    bound outside the prefix is clipped to it. `ScanRange.resume` turns a
    page's `ResumeToken` into the request for the next page."""

    # Only keys that start with this are returned.
    var prefix: String
    # The smallest key the scan may return.
    var lower: Bound
    # The largest key the scan may return.
    var upper: Bound
    # The order the rows are walked and returned in.
    var direction: Direction
    # The most rows one page holds; a store reads a limit below 1 as 1.
    var limit: Int

    @staticmethod
    def new(prefix: String, limit: Int) -> ScanRange:
        """A forward scan of every live key under `prefix`, `limit` rows a
        page."""
        return ScanRange(
            prefix.copy(),
            Bound.unbounded(),
            Bound.unbounded(),
            Direction.forward(),
            limit,
        )

    def reverse(self) -> ScanRange:
        """The same scan in descending key order."""
        return ScanRange(
            self.prefix.copy(),
            self.lower.copy(),
            self.upper.copy(),
            Direction.reverse(),
            self.limit,
        )

    def resume(self, token: ResumeToken) -> ScanRange:
        """The request for the page after the one that returned `token`: the
        bound on the side the scan walked from moves to just past the token's
        key (the lower bound of a forward scan, the upper bound of a reverse
        one); the other bound stays."""
        var past = Bound.excluded(token.key())
        if self.direction.is_forward():
            return self.with_lower(past)
        return self.with_upper(past)

    def with_lower(self, lower: Bound) -> ScanRange:
        """The same scan with another lower bound."""
        return ScanRange(
            self.prefix.copy(),
            lower.copy(),
            self.upper.copy(),
            self.direction,
            self.limit,
        )

    def with_upper(self, upper: Bound) -> ScanRange:
        """The same scan with another upper bound."""
        return ScanRange(
            self.prefix.copy(),
            self.lower.copy(),
            upper.copy(),
            self.direction,
            self.limit,
        )

    def with_limit(self, limit: Int) -> ScanRange:
        """The same scan with another page size."""
        return ScanRange(
            self.prefix.copy(),
            self.lower.copy(),
            self.upper.copy(),
            self.direction,
            limit,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.prefix == other.prefix
            and self.lower == other.lower
            and self.upper == other.upper
            and self.direction == other.direction
            and self.limit == other.limit
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ScanRange { prefix: "p", lower: .., upper: .., direction:
        .., limit: <n> }`."""
        writer.write(
            "ScanRange { prefix: ",
            debug_quoted(self.prefix),
            ", lower: ",
            self.lower,
            ", upper: ",
            self.upper,
            ", direction: ",
            self.direction,
            ", limit: ",
            self.limit,
            " }",
        )


@fieldwise_init
struct ScanPage(Copyable, Movable, Equatable, Writable):
    """A page of a bounded range scan (C8)."""

    # Live keys of the request's range, in its direction, at most its limit.
    var rows: List[Entry]
    # Set when a live key of the range followed the last row, in the scan's
    # direction, when the page was read; absent when the page reached the end
    # of the range.
    var resume: Optional[ResumeToken]

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and self.resume == other.resume

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ScanPage { rows: [..], resume: None }` (or `Some(..)`)."""
        writer.write("ScanPage { rows: [")
        for i in range(len(self.rows)):
            if i > 0:
                writer.write(", ")
            writer.write(self.rows[i])
        writer.write("], resume: ")
        if self.resume:
            writer.write("Some(", self.resume.value(), ")")
        else:
            writer.write("None")
        writer.write(" }")


@fieldwise_init
struct KeySpan(Copyable, Movable, Equatable, Writable):
    """The keys a `ScanRange` can reach, as one span of the key order: a lower
    key (included or not) and an upper `Bound`. Module only: back ends read it
    to make their own query."""

    # The smallest key of the span.
    var lower_key: String
    # Whether `lower_key` itself is inside.
    var lower_included: Bool
    # The upper end: unbounded, or a key included or excluded.
    var upper: Bound

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lower_key == other.lower_key
            and self.lower_included == other.lower_included
            and self.upper == other.upper
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `KeySpan { lower_key: "k", lower_included: true, upper: .. }`."""
        writer.write(
            "KeySpan { lower_key: ",
            debug_quoted(self.lower_key),
            ", lower_included: ",
            "true" if self.lower_included else "false",
            ", upper: ",
            self.upper,
            " }",
        )


@fieldwise_init
struct _Edge(Copyable, Movable):
    """A key and whether it is inside: Rust's `(&str, bool)`."""

    var key: String
    var included: Bool


def _tighter(base: _Edge, other: Bound, inward: Int) -> _Edge:
    """`base`, or `other` when `other` lies further `inward` (1: a larger key,
    -1: a smaller one) than `base`: an included bound that is strictly
    further, or an excluded bound that is not on the outer side."""
    if other.is_included():
        if compare_keys(other.key(), base.key) == inward:
            return _Edge(other.key(), True)
    elif other.is_excluded():
        if compare_keys(other.key(), base.key) != -inward:
            return _Edge(other.key(), False)
    return _Edge(base.key.copy(), base.included)


def _decode(text: String) -> List[UInt32]:
    """The code points of `text`."""
    var out = List[UInt32]()
    var b = text.as_bytes()
    var i = 0
    while i < len(b):
        var c = b[i]
        var n = 1
        var code = UInt32(c)
        if c >= UInt8(0xF0):
            n = 4
            code = UInt32(c & 0x07)
        elif c >= UInt8(0xE0):
            n = 3
            code = UInt32(c & 0x0F)
        elif c >= UInt8(0xC0):
            n = 2
            code = UInt32(c & 0x1F)
        for k in range(1, n):
            code = (code << 6) | UInt32(b[i + k] & 0x3F)
        out.append(code)
        i += n
    return out^


def _encode(codes: List[UInt32]) -> String:
    """The string of the code points `codes` (scalar values only)."""
    var out = List[UInt8]()
    for i in range(len(codes)):
        var code = codes[i]
        if code < 0x80:
            out.append(UInt8(code))
        elif code < 0x800:
            out.append(UInt8(0xC0 | (code >> 6)))
            out.append(UInt8(0x80 | (code & 0x3F)))
        elif code < 0x10000:
            out.append(UInt8(0xE0 | (code >> 12)))
            out.append(UInt8(0x80 | ((code >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (code & 0x3F)))
        else:
            out.append(UInt8(0xF0 | (code >> 18)))
            out.append(UInt8(0x80 | ((code >> 12) & 0x3F)))
            out.append(UInt8(0x80 | ((code >> 6) & 0x3F)))
            out.append(UInt8(0x80 | (code & 0x3F)))
    return String(unsafe_from_utf8=Span(out))


def successor(prefix: String) -> Optional[String]:
    """The smallest string past every string that starts with `prefix`: the
    last character stepped to the next one (U+D7FF steps to U+E000, as there
    is no character between), and a last character that cannot step
    (U+10FFFF) dropped, carrying into the one before. Absent when there is
    none: the empty prefix, or one of nothing but U+10FFFF."""
    var chars = _decode(prefix)
    while len(chars) > 0:
        var last = chars.pop()
        var next = UInt32(0)
        if last == 0xD7FF:
            next = UInt32(0xE000)
        elif last + 1 <= 0x10FFFF:
            next = last + 1
        else:
            continue
        chars.append(next)
        return Optional[String](_encode(chars))
    return None


def span_of(scan: ScanRange) -> Optional[KeySpan]:
    """The span of keys `scan` can reach: its prefix and bounds folded into one
    lower key and one upper bound. Absent when the span is empty."""
    var low = _tighter(_Edge(scan.prefix.copy(), True), scan.lower, 1)
    var upper = scan.upper.copy()
    var ceiling = successor(scan.prefix)
    if ceiling:
        var high = _tighter(_Edge(ceiling.value().copy(), False), scan.upper, -1)
        if high.included:
            upper = Bound.included(high.key)
        else:
            upper = Bound.excluded(high.key)
    var empty = False
    if upper.is_included():
        var order = compare_keys(low.key, upper.key())
        if low.included:
            empty = order > 0
        else:
            empty = order >= 0
    elif upper.is_excluded():
        empty = compare_keys(low.key, upper.key()) >= 0
    if empty:
        return None
    return Optional[KeySpan](KeySpan(low.key.copy(), low.included, upper^))


def page_of(var rows: List[Entry], limit: Int) -> ScanPage:
    """The page of `rows`, which a back end read up to one row past `limit`:
    the first `limit` rows (a limit below 1 is read as 1), and a resume token
    after the last of them when there was a row past the limit."""
    var lim = limit
    if lim < 1:
        lim = 1
    var more = len(rows) > lim
    while len(rows) > lim:
        _ = rows.pop()
    if more:
        var token = ResumeToken.after(rows[len(rows) - 1].key)
        return ScanPage(rows^, Optional[ResumeToken](token^))
    return ScanPage(rows^, Optional[ResumeToken]())
