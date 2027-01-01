# =============================================================================
# routes.mojo: the usage read routes, as a handler a server's router can call.
#
# The port of the handlers `nodes` and `key` of crates/js-lease-server/src/usage_api.rs
# and of its `unavailable`:
#
# - `GET /v1/usage/nodes/{id}?from=<minute>&to=<minute>`: the rows of one node.
# - `GET /v1/usage/keys/{key}`: what is known of one key of work.
#
# `UsageRoutes.serve` answers a request line (method and target, the path and
# query as they came) with a `UsageReply`: a status, a body, and the log lines the
# answer costs. It answers nothing (empty) for a path that is not a usage route, so
# the caller's 404 stands.
#
# Differences from the Rust code:
# - The routes sit on the Rust server's client listener, behind the client token
#   (`authenticate`). This package holds no listener: no Mojo client listener is
#   served yet, so `serve` is not called by a running server, and it checks no
#   token; whoever mounts it does, before calling it, and only when usage is on
#   (without usage the paths are unknown routes, 404).
# - axum answers another method with a 405 and an `Allow: GET,HEAD` header and
#   serves HEAD as GET with no body; `serve` does the same for the two paths. The
#   path `/v1/usage/nodes/` or `/v1/usage/keys/` with nothing after it is no
#   route (axum's wildcard needs a character).
# - A store failure's log line is returned in the reply (`UsageReply.log`) where
#   Rust writes it to its log; its text holds nothing the client sent.
# - `now_minute` is an argument: no clock is read here.
# - The store call runs on the calling thread; the caller picks the lane.
# =============================================================================

from std.memory import ArcPointer

from js_usage import UsageFault, UsageSink

from .hub import Usage
from .query import (
    ApiError,
    KEYS,
    MINUTES_PER_DAY,
    NODES,
    PAGE_PROBE,
    Window,
    host_id,
    key_body,
    key_id,
    page,
    parse_query,
    tail,
    window,
)
from .report import Line, LineLevel

comptime JSON = "application/json"
"""The content type of a body."""

comptime ALLOWED = "GET,HEAD"
"""The methods the usage paths answer, as the `Allow` header of a 405 names
them."""


@fieldwise_init
struct UsageReply(Copyable, Movable):
    """What a usage route answers: the status, the body (empty for a 405 and for
    a HEAD), its content type (empty when there is no body), the `Allow` header
    of a 405, and the lines to log."""

    # The HTTP status.
    var status: Int
    # The body.
    var body: String
    # The content type of the body; empty when it has none.
    var content_type: String
    # The methods allowed, for a 405.
    var allow: Optional[String]
    # What the answer costs the log.
    var log: List[Line]


def _json(status: Int, var body: String) -> UsageReply:
    """A reply of `status` with the JSON `body`."""
    return UsageReply(
        status=status,
        body=body^,
        content_type=String(JSON),
        allow=Optional[String](),
        log=List[Line](),
    )


def _error(err: ApiError) -> UsageReply:
    """The reply of the error `err`."""
    return _json(err.status, err.body_json())


def _unavailable(fault: UsageFault) -> UsageReply:
    """The 503 of a store that failed. The cause is in the log, and holds
    nothing the client sent."""
    var reply = _error(ApiError.coded(503, "usage-unavailable"))
    reply.log.append(
        Line(
            LineLevel.Error,
            "cannot read the usage store error=" + String(fault),
        )
    )
    return reply^


struct UsageRoutes[S: UsageSink](Movable):
    """The two read routes over a usage side."""

    var _usage: ArcPointer[Usage[Self.S]]

    def __init__(out self, var usage: ArcPointer[Usage[Self.S]]):
        """The routes over `usage`."""
        self._usage = usage^

    def serve(
        self, method: String, target: String, now_minute: UInt64
    ) -> Optional[UsageReply]:
        """The answer to a request for `target` (the path and, after a `?`, the
        query, as they came) with `method` at wall minute `now_minute`, or empty
        when `target` is no usage route."""
        var query = Optional[String]()
        var path = target.copy()
        var mark = target.find("?").or_else(-1)
        if mark >= 0:
            path = String(target[byte=0:mark])
            query = Optional[String](String(target[byte = mark + 1 :]))
        var rest = String()
        var nodes = path.startswith(NODES)
        if nodes:
            rest = tail(path, String(NODES))
        elif path.startswith(KEYS):
            rest = tail(path, String(KEYS))
        else:
            return None
        if rest.byte_length() == 0:
            return None
        if method != "GET" and method != "HEAD":
            return Optional[UsageReply](
                UsageReply(
                    status=405,
                    body=String(),
                    content_type=String(),
                    allow=Optional[String](String(ALLOWED)),
                    log=List[Line](),
                )
            )
        var reply = self._answer(nodes, rest, query, now_minute)
        if method == "HEAD":
            reply.body = String()
        return Optional[UsageReply](reply^)

    def _answer(
        self,
        nodes: Bool,
        rest: String,
        query: Optional[String],
        now_minute: UInt64,
    ) -> UsageReply:
        """The answer of the node route, or the key route."""
        if nodes:
            return self._nodes(rest, query, now_minute)
        return self._key(rest, now_minute)

    def _nodes(
        self, id: String, query: Optional[String], now_minute: UInt64
    ) -> UsageReply:
        """`GET /v1/usage/nodes/{id}`."""
        var host = host_id(id)
        if not host:
            return _error(ApiError.bad_request("not a valid host id"))
        var span = Window(0, 0)
        try:
            span = window(parse_query(query), now_minute)
        except e:
            return _error(e)
        try:
            var rows = self._usage[].node_rows(
                host.value(), span.from_minute, span.to_minute, PAGE_PROBE
            )
            return _json(200, page(host.value(), span, rows).json())
        except e:
            return _unavailable(e)

    def _key(self, text: String, now_minute: UInt64) -> UsageReply:
        """`GET /v1/usage/keys/{key}`."""
        var key = key_id(text)
        if not key:
            return _error(ApiError.bad_request("not a valid key"))
        try:
            var profile = self._usage[].key_profile(key.value())
            if not profile:
                return _error(ApiError.coded(404, "unknown-key"))
            return _json(
                200,
                key_body(
                    key.value(), profile.value(), now_minute // MINUTES_PER_DAY
                ).json(),
            )
        except e:
            return _unavailable(e)
