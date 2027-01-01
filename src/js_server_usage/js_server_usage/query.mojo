# =============================================================================
# query.mojo: how the usage read routes read a request and shape an answer.
#
# The port of the part of crates/js-lease-server/src/usage_api.rs that reads no
# state (`tail`, `host_id`, `key_id`, `number`, `parse_query`, `window`, `page`,
# `RowView`, `NodeRows`, `PointView`, `KeyBody`) and of the error body of
# crates/js-lease-server/src/wire.rs that the usage routes use (`ApiError`).
#
# The id and the key are read from the raw path, not from the decoded one, and
# only in their canonical spelling: an escape (`%2e`), a slash, a capital, a
# dot-only segment or a segment over the length cap is a 400 that says what kind
# of fault it was and nothing of the request. Nothing a client sent reaches a
# store key, a log line or an answer.
#
# Differences from the Rust code:
# - Rust serialises the bodies with serde; here each body writes its own JSON, in
#   the order of the Rust fields and without spaces, as serde_json writes it. A
#   `None` is `null`. The only strings are ids, keys and static reasons, which are
#   escaped for `"`, `\` and control characters nonetheless.
# - The query is `Optional[String]` of the text after `?`; `parse_query` answers a
#   `QueryRange` and `window` a `Window` where Rust has tuples.
# - `ApiError` is a value with a `body_json`, not an axum response.
# =============================================================================

from js_types import HostId
from js_usage import KeyProfile, NodeMinute, ProfileKey

comptime NODES = "/v1/usage/nodes/"
"""The path before a node id."""

comptime KEYS = "/v1/usage/keys/"
"""The path before a key."""

comptime PAGE_ROWS: Int = 1440
"""The most rows one answer holds; the answer's `next` says where the rest
begins."""

comptime PAGE_PROBE: Int = 1441
"""How many rows are asked of the store: a page and one more, to tell whether a
next page exists."""

comptime MINUTES_PER_DAY: UInt64 = 1440
"""Minutes in a day, for the day a key was last used."""

comptime DEFAULT_MINUTES: UInt64 = 60
"""The minutes an answer covers when the request names no range: the last
hour."""

comptime BAD_QUERY = "the query takes from=<minute> and to=<minute>, once each"
"""The reason of a 400 for a query that is not `from` and `to` once each."""


def _hex_digit(value: Int) -> String:
    """The lowercase hexadecimal digit of `value`, 0 to 15."""
    if value < 10:
        return chr(48 + value)
    return chr(87 + value)


def _same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    """Whether two optional numbers are both empty or hold the same one."""
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


def quote(text: String) -> String:
    """`text` as a JSON string: quoted, with `"`, `\\` and control characters
    escaped and every other byte as it is."""
    var out = List[UInt8]()
    out.append(0x22)
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b == 0x22 or b == 0x5C:
            out.append(0x5C)
            out.append(b)
        elif b < 0x20:
            var escape = "\\u00" + _hex_digit(Int(b >> 4)) + _hex_digit(Int(b & 15))
            var escaped = escape.as_bytes()
            for k in range(len(escaped)):
                out.append(escaped[k])
        else:
            out.append(b)
    out.append(0x22)
    return String(unsafe_from_utf8=Span(out))


struct ApiError(Copyable, Movable, Equatable, Writable):
    """An error answer: a status and `{"error": "<code>"}`, with a `reason` for a
    400."""

    # The HTTP status.
    var status: Int
    # The error's code.
    var code: String
    # Why, for a 400.
    var reason: Optional[String]

    def __init__(out self, status: Int, code: String, var reason: Optional[String]):
        """The error of `status` and `code`, with `reason` when it has one."""
        self.status = status
        self.code = code.copy()
        self.reason = reason^

    @staticmethod
    def coded(status: Int, code: String) -> Self:
        """An error of `status` with the code `code` alone."""
        return Self(status, code, Optional[String]())

    @staticmethod
    def bad_request(reason: String) -> Self:
        """A 400 with a short reason."""
        return Self(400, "bad-request", Optional[String](reason.copy()))

    def body_json(self) -> String:
        """`{"error":"<code>"}`, with `"reason":"<reason>"` after it when there
        is one."""
        var out = '{"error":' + quote(self.code)
        if self.reason:
            out += ',"reason":' + quote(self.reason.value())
        return out + "}"

    def __eq__(self, other: Self) -> Bool:
        if self.status != other.status or self.code != other.code:
            return False
        if Bool(self.reason) != Bool(other.reason):
            return False
        return not self.reason or self.reason.value() == other.reason.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the status and the body."""
        writer.write(self.status, " ", self.body_json())


def tail(path: String, prefix: String) -> String:
    """The part of the raw path after `prefix` (empty when the path is no
    longer than it). Nothing is decoded."""
    if path.byte_length() <= prefix.byte_length():
        return String()
    return String(path[byte = prefix.byte_length() :])


def host_id(text: String) -> Optional[HostId]:
    """The host a path segment names, if it is exactly an id and not a segment
    made of dots."""
    var bytes = text.as_bytes()
    var dots = True
    for i in range(len(bytes)):
        if bytes[i] != 0x2E:
            dots = False
    if dots:
        return None
    try:
        return Optional[HostId](HostId.new(text))
    except:
        return None


def key_id(text: String) -> Optional[ProfileKey]:
    """The key a path segment names, if it is exactly a key in its canonical
    spelling. The key's own grammar requires a first byte of `0-9` or `a-z`, so
    `.`, `..` and a leading dash never reach the store."""
    try:
        return Optional[ProfileKey](ProfileKey.parse(text))
    except:
        return None


def number(text: String) -> Optional[UInt64]:
    """A decimal number of minutes: digits only, and no more than a `UInt64`
    holds."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return None
    var acc = UInt64(0)
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < 0x30 or b > 0x39:
            return None
        var digit = UInt64(b - 0x30)
        if acc > (UInt64.MAX - digit) // 10:
            return None
        acc = acc * 10 + digit
    return Optional[UInt64](acc)


@fieldwise_init
struct QueryRange(Copyable, Movable, Equatable):
    """The `from` and `to` a query named, each when it did."""

    # The first minute asked for.
    var from_minute: Optional[UInt64]
    # The last minute asked for.
    var to_minute: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return _same(self.from_minute, other.from_minute) and _same(
            self.to_minute, other.to_minute
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Window(Copyable, Movable, Equatable):
    """The minutes an answer covers, both included."""

    # The first minute.
    var from_minute: UInt64
    # The last minute.
    var to_minute: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.from_minute == other.from_minute
            and self.to_minute == other.to_minute
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _pairs(query: String) -> List[String]:
    """The non-empty pieces of `query` between `&`."""
    var out = List[String]()
    var bytes = query.as_bytes()
    var start = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 0x26:
            if i > start:
                out.append(String(query[byte=start:i]))
            start = i + 1
    return out^


def parse_query(query: Optional[String]) raises ApiError -> QueryRange:
    """The `from` and `to` of a query: each at most once, nothing else. Anything
    else (another name, a pair without `=`, a bad number, a repeat) is a 400
    whose reason names the grammar and never the text."""
    var from_minute = Optional[UInt64]()
    var to_minute = Optional[UInt64]()
    if not query:
        return QueryRange(from_minute, to_minute)
    var pairs = _pairs(query.value())
    for i in range(len(pairs)):
        var eq = pairs[i].find("=").or_else(-1)
        if eq < 0:
            raise ApiError.bad_request(String(BAD_QUERY))
        var name = String(pairs[i][byte=0:eq])
        var minute = number(String(pairs[i][byte = eq + 1 :]))
        if not minute:
            raise ApiError.bad_request(String(BAD_QUERY))
        if name == "from":
            if from_minute:
                raise ApiError.bad_request(String(BAD_QUERY))
            from_minute = minute
        elif name == "to":
            if to_minute:
                raise ApiError.bad_request(String(BAD_QUERY))
            to_minute = minute
        else:
            raise ApiError.bad_request(String(BAD_QUERY))
    return QueryRange(from_minute, to_minute)


def window(asked: QueryRange, now: UInt64) raises ApiError -> Window:
    """The minutes to answer for: `to` defaults to `now`, `from` to the hour
    before it. A `to` before the `from` is a 400."""
    var to_minute = now
    if asked.to_minute:
        to_minute = asked.to_minute.value()
    var from_minute = UInt64(0)
    if asked.from_minute:
        from_minute = asked.from_minute.value()
    elif to_minute > DEFAULT_MINUTES - 1:
        from_minute = to_minute - (DEFAULT_MINUTES - 1)
    if to_minute < from_minute:
        raise ApiError.bad_request("to is before from")
    return Window(from_minute, to_minute)


@fieldwise_init
struct RowView(Copyable, Movable, Equatable):
    """One minute of a node in an answer."""

    # The wall minute.
    var minute: UInt64
    # The CPU the host was busy, in millicores.
    var cpu_millis: UInt32
    # The largest working set, in bytes.
    var ws_bytes: UInt64
    # The most leases running at once.
    var leases: UInt32

    @staticmethod
    def of(row: NodeMinute) -> Self:
        """The view of a stored row."""
        return Self(
            minute=row.minute,
            cpu_millis=row.cpu_millis,
            ws_bytes=row.ws_max_bytes,
            leases=row.leases,
        )

    def json(self) -> String:
        """`{"minute":..,"cpu_millis":..,"ws_bytes":..,"leases":..}`."""
        return (
            '{"minute":'
            + String(self.minute)
            + ',"cpu_millis":'
            + String(self.cpu_millis)
            + ',"ws_bytes":'
            + String(self.ws_bytes)
            + ',"leases":'
            + String(self.leases)
            + "}"
        )

    def __eq__(self, other: Self) -> Bool:
        return self.json() == other.json()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct NodeRows(Copyable, Movable):
    """The body of `GET /v1/usage/nodes/{id}`."""

    # The host's id.
    var host: String
    # The first minute asked for.
    var from_minute: UInt64
    # The last minute asked for.
    var to_minute: UInt64
    # The rows, oldest first.
    var rows: List[RowView]
    # Where the rest begins, when there is more.
    var next: Optional[UInt64]

    def json(self) -> String:
        """`{"host":..,"from":..,"to":..,"rows":[..],"next":..}`."""
        var rows = String("[")
        for i in range(len(self.rows)):
            if i > 0:
                rows += ","
            rows += self.rows[i].json()
        rows += "]"
        var next = String("null")
        if self.next:
            next = String(self.next.value())
        return (
            '{"host":'
            + quote(self.host)
            + ',"from":'
            + String(self.from_minute)
            + ',"to":'
            + String(self.to_minute)
            + ',"rows":'
            + rows
            + ',"next":'
            + next
            + "}"
        )


def page(host: HostId, win: Window, rows: List[NodeMinute]) -> NodeRows:
    """The answer for `rows`, which hold one row more than a page when there is
    more: that row is not sent, and its minute is where the next request
    begins."""
    var next = Optional[UInt64]()
    if len(rows) > PAGE_ROWS:
        next = Optional[UInt64](rows[PAGE_ROWS].minute)
    var views = List[RowView]()
    for i in range(len(rows)):
        if i >= PAGE_ROWS:
            break
        views.append(RowView.of(rows[i]))
    return NodeRows(
        host=String(host),
        from_minute=win.from_minute,
        to_minute=win.to_minute,
        rows=views^,
        next=next,
    )


@fieldwise_init
struct PointView(Copyable, Movable, Equatable):
    """One point of a curve in an answer."""

    # The point's place in the run's life.
    var minute: UInt16
    # Empty (`null`) when the fit's cores were not learned: a memory-only curve.
    var cores_milli: Optional[UInt32]
    # The working set, in bytes.
    var ws_bytes: UInt64

    def json(self) -> String:
        """`{"minute":..,"cores_milli":..,"ws_bytes":..}`."""
        var cores = String("null")
        if self.cores_milli:
            cores = String(self.cores_milli.value())
        return (
            '{"minute":'
            + String(self.minute)
            + ',"cores_milli":'
            + cores
            + ',"ws_bytes":'
            + String(self.ws_bytes)
            + "}"
        )

    def __eq__(self, other: Self) -> Bool:
        return self.json() == other.json()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct KeyBody(Copyable, Movable):
    """The body of `GET /v1/usage/keys/{key}`."""

    # The key's name.
    var key: String
    # How many runs its ring holds.
    var runs: UInt16
    # The fit's points; empty (`null`) until there is a fit.
    var curve: Optional[List[PointView]]
    # The day the key was last used.
    var last_used_day: UInt64
    # Whether the key has been idle past the staleness limit.
    var stale: Bool

    def json(self) -> String:
        """`{"key":..,"runs":..,"curve":..,"last_used_day":..,"stale":..}`."""
        var curve = String("null")
        if self.curve:
            curve = String("[")
            ref points = self.curve.value()
            for i in range(len(points)):
                if i > 0:
                    curve += ","
                curve += points[i].json()
            curve += "]"
        var stale = String("false")
        if self.stale:
            stale = "true"
        return (
            '{"key":'
            + quote(self.key)
            + ',"runs":'
            + String(self.runs)
            + ',"curve":'
            + curve
            + ',"last_used_day":'
            + String(self.last_used_day)
            + ',"stale":'
            + stale
            + "}"
        )


def key_body(key: ProfileKey, profile: KeyProfile, today: UInt64) -> KeyBody:
    """The answer for `profile` on day `today`: the curve is the fit's points,
    point `i` being minute `i` of a run's life (at most 65535), with no cores when
    the fit did not learn them."""
    var curve = Optional[List[PointView]]()
    if profile.fit:
        ref fit = profile.fit.value()
        var points = List[PointView]()
        for i in range(len(fit.points)):
            var minute = UInt16.MAX
            if i < Int(UInt16.MAX):
                minute = UInt16(i)
            var cores = Optional[UInt32]()
            if fit.cores_learned:
                cores = Optional[UInt32](fit.points[i].cores_milli)
            points.append(
                PointView(
                    minute=minute,
                    cores_milli=cores,
                    ws_bytes=fit.points[i].working_set_bytes,
                )
            )
        curve = Optional[List[PointView]](points^)
    return KeyBody(
        key=String(key),
        runs=profile.runs,
        curve=curve^,
        last_used_day=profile.last_used_day,
        stale=profile.is_stale(today),
    )
