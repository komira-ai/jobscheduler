# =============================================================================
# js_agent_service/routes.mojo -- the agent routes over the registry
# =============================================================================
#
# The port of the agent routes of crates/js-lease-server/src/agent_api.rs and
# agent_api/dispatch.rs, for a server with no job tables (the registry
# alone):
#
#   POST /v1/agent/hello      admits a host, answering its `Welcome`;
#   POST /v1/agent/heartbeat  takes a heartbeat, answering the registry's
#                             reply;
#   POST /v1/agent/dispatch   checks the session as a heartbeat would, then
#                             answers 409 `dispatch-not-served`.
#
# `Routes` is what the listener serves (`AgentRoutes` is one): a request
# (method, path, query, body) and the certificate's host in, a `Reply` out.
#
# Every route needs the host certificate the connection presented: without
# one the answer is 401 `host-certificate-required`, before anything else
# (the method, the path, the limit, the body). With one, a path that is no
# route is 404 and a method a route does not take is 405, both with no body.
# The credential is the certificate's (`Credential.of_host_certificate`), and
# a message about another host than the certificate's is 403
# `certificate-host-mismatch`.
#
# The order of a hello: the rate limit (429), the body's size (413), the
# decode (400 `invalid-hello`, never echoing the decoder's text), the host id
# (400 `invalid-hello`), the validation (400 with its code), the certificate's
# host (403), then the registry (its refusal's status and code, or 200 with
# `Cache-Control: no-store` and `Pragma: no-cache`). A heartbeat and a poll
# take the same steps without the limit and the id step (the validation
# checks the id).
# =============================================================================

from clock import Clock
from js_registry import Credential, Placer, Refusal, Registry, SessionSource
from js_config.config import HelloLimit
from js_types.ids import HostId
from js_wire import DISPATCH_PATH, DispatchPoll, Heartbeat, Hello, Phase
from js_wire.codec import parse_document_bytes
from js_wire.refusal import (
    BODY_TOO_LARGE,
    INVALID_DISPATCH,
    INVALID_HEARTBEAT,
    INVALID_HELLO,
    RATE_LIMITED,
)

from .limit import HelloLimiter, retry_after
from .refused import (
    CERTIFICATE_HOST_MISMATCH,
    DISPATCH_NOT_SERVED,
    HOST_CERTIFICATE_REQUIRED,
    Reply,
    error_reply,
    refused,
)


comptime BODY_LIMIT: Int = 65536
"""The largest body a route reads; a longer one is 413 `body-too-large`."""
comptime HELLO_PATH: StaticString = "/v1/agent/hello"
"""The hello route."""
comptime HEARTBEAT_PATH: StaticString = "/v1/agent/heartbeat"
"""The heartbeat route."""
comptime _NO_CACHE: StaticString = "Cache-Control: no-store\r\nPragma: no-cache\r\n"


struct Request(Movable):
    """One request as the listener read it: its method, its path and query
    string, its `Authorization` header, and its body, or that the body was
    longer than `BODY_LIMIT` and was not read."""

    var method: String
    """The method: `POST`, `GET`, or `OTHER` for the rest."""
    var path: String
    """The path, without the query."""
    var body: List[UInt8]
    """The body; empty when it was too large."""
    var too_large: Bool
    """Whether the body was longer than `BODY_LIMIT`."""

    var query: String
    """The query string: the text after the `?` of the request target, empty
    when it has none."""
    var authorization: String
    """The value of the `Authorization` header, empty when it has none."""

    def __init__(
        out self,
        var method: String,
        var path: String,
        var body: List[UInt8],
        too_large: Bool,
        var query: String = String(),
        var authorization: String = String(),
    ):
        """The request of the given parts (no query and no `Authorization`
        by default)."""
        self.method = method^
        self.path = path^
        self.body = body^
        self.too_large = too_large
        self.query = query^
        self.authorization = authorization^


trait Routes(Copyable, Movable, Deinitable):
    """What a listener serves: the answer to each request.

    `serve` is called on a connection thread, concurrently with the other
    connections, so an implementation's shared state must be thread-safe.
    Copies of the routes share that state."""

    def serve(self, request: Request, host: Optional[HostId]) -> Reply:
        """The answer of `request` on a connection whose client certificate
        named `host` (none: it presented no certificate)."""
        ...


struct AgentRoutes[P: Placer, S: SessionSource, C: Clock & Copyable](Routes):
    """The agent routes over a registry, with the hello rate limit. Copies
    share the registry and the limit."""

    var registry: Registry[Self.P, Self.S, Self.C]
    """The registry the routes admit hosts to."""
    var limiter: HelloLimiter[Self.C]
    """The hello rate limit."""

    def __init__(out self, registry: Registry[Self.P, Self.S, Self.C], limit: HelloLimit, var clock: Self.C):
        """The routes over `registry`, limiting hellos to `limit` on
        `clock`."""
        self.registry = registry.copy()
        self.limiter = HelloLimiter[Self.C](limit, clock^)

    def serve(self, request: Request, host: Optional[HostId]) -> Reply:
        """The answer of `request` on a connection whose client certificate
        named `host` (none: it presented no certificate)."""
        if not host:
            return error_reply(401, HOST_CERTIFICATE_REQUIRED)
        var certified = host.value().copy()
        var path = request.path.copy()
        if path != HELLO_PATH and path != HEARTBEAT_PATH and path != DISPATCH_PATH:
            return Reply.empty(404)
        if request.method != "POST":
            return Reply.empty(405)
        var who = Credential.of_host_certificate(certified)
        if path == HELLO_PATH:
            return self._hello(request, certified, who)
        if path == HEARTBEAT_PATH:
            return self._heartbeat(request, certified, who)
        return self._dispatch(request, certified, who)

    def _hello(self, request: Request, certified: HostId, who: Credential) -> Reply:
        var wait = self.limiter.admit(who)
        if wait:
            var held = error_reply(429, RATE_LIMITED)
            held.headers = "Retry-After: " + String(retry_after(wait.value())) + "\r\n"
            return held^
        if request.too_large:
            return error_reply(413, BODY_TOO_LARGE)
        var hello: Hello
        try:
            hello = Hello.from_json(parse_document_bytes(request.body))
        except:
            return error_reply(400, INVALID_HELLO)
        try:
            _ = HostId.new(hello.host_id)
        except e:
            return refused(Refusal.BadHostId(e^))
        try:
            hello.validate()
        except e:
            return refused(Refusal.Invalid(e))
        if hello.host_id != certified.as_str():
            return error_reply(403, CERTIFICATE_HOST_MISMATCH)
        try:
            var welcome = self.registry.hello_as_certified_host(hello, who)
            return Reply(200, String(_NO_CACHE), welcome.encode())
        except e:
            return refused(e)

    def _heartbeat(self, request: Request, certified: HostId, who: Credential) -> Reply:
        if request.too_large:
            return error_reply(413, BODY_TOO_LARGE)
        var beat: Heartbeat
        try:
            beat = Heartbeat.from_json(parse_document_bytes(request.body))
        except:
            return error_reply(400, INVALID_HEARTBEAT)
        try:
            beat.validate()
        except e:
            return refused(Refusal.Invalid(e))
        if beat.host_id != certified.as_str():
            return error_reply(403, CERTIFICATE_HOST_MISMATCH)
        try:
            var reply = self.registry.heartbeat(beat, who)
            return Reply.json(200, reply.encode())
        except e:
            return refused(e)

    def _dispatch(self, request: Request, certified: HostId, who: Credential) -> Reply:
        if request.too_large:
            return error_reply(413, BODY_TOO_LARGE)
        var poll: DispatchPoll
        try:
            poll = DispatchPoll.from_json(parse_document_bytes(request.body))
        except:
            return error_reply(400, INVALID_DISPATCH)
        try:
            poll.validate()
        except e:
            return refused(Refusal.Invalid(e))
        if poll.host_id != certified.as_str():
            return error_reply(403, CERTIFICATE_HOST_MISMATCH)
        # The session is checked as a heartbeat of the poll's host, epoch and
        # secret would be, recording nothing; only then is the poll told no
        # job tables serve it.
        var beat = Heartbeat(poll.host_id.copy(), poll.epoch, poll.session.copy(), Phase.Serving)
        try:
            _ = self.registry.check_heartbeat(beat, who)
        except e:
            return refused(e)
        return error_reply(409, DISPATCH_NOT_SERVED)
