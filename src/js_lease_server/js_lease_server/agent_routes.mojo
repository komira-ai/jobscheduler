# =============================================================================
# agent_routes.mojo: the routes of the agent listener of a server that holds
# the job tables, and its `/healthz`.
#
# The port of the agent routes of crates/js-lease-server/src/agent_api.rs
# (`hello`, `heartbeat`) over the job tables, and of `healthz` of
# crates/js-lease-server/src/api.rs, on the agent listener J27 ported
# (`js_agent_service.AgentListener`):
#
#   * `/healthz` (GET, no certificate needed): 200 `ok` while the tick loop
#     runs, 503 `tick loop stopped` once it has stopped.
#   * `/v1/agent/hello` and `/v1/agent/heartbeat` (POST, over the client
#     certificate of the host): read, checked and refused as J27's
#     `AgentRoutes` refuses them, then judged over the job tables
#     (`js_server_passes.beat.serve_hello`, `heartbeat`), whose refusal is the
#     answer's status and code. A heartbeat pokes the placement poller, which
#     runs a pass once the gap after the last beat has passed.
#   * `/v1/agent/dispatch`: 409 `dispatch-not-served`, as J27 answers it (the
#     long poll is not ported).
#
# Differences from the Rust code: a refusal of the job tables' routes carries
# its code and no field or reason (`Refused` holds none); the routes keep no
# usage of the heartbeats, and the hello of a pool that scales is refused by
# the configuration before it gets here (no scaler shell is served).
# =============================================================================

from atomic_alias import AtomicI32
from std.memory import ArcPointer

from clock import Clock
from js_agent_service.limit import HelloLimiter, retry_after
from js_agent_service.refused import (
    CERTIFICATE_HOST_MISMATCH,
    DISPATCH_NOT_SERVED,
    HOST_CERTIFICATE_REQUIRED,
    Reply,
    error_reply,
    refused,
)
from js_agent_service.listener import method_name
from js_agent_service.routes import BODY_LIMIT, HEARTBEAT_PATH, HELLO_PATH, Request, Routes
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from http_core.codec.types import HttpRequest, HttpResponse
from http_server.dispatch import RequestDispatcher
from js_config.config import HelloLimit
from js_registry import Credential, Refusal
from js_server.poller import Poller
from js_server_passes.beat import Refused, heartbeat, serve_hello
from js_state import Store
from js_types.ids import HostId
from js_wire import DISPATCH_PATH, Heartbeat, Hello
from js_wire.codec import begin_object, end_object, parse_document_bytes, put_string, text_of
from js_wire.refusal import BODY_TOO_LARGE, INVALID_HEARTBEAT, INVALID_HELLO, RATE_LIMITED

from .agents import Parts

comptime HEALTH_PATH: StaticString = "/healthz"
"""The liveness route."""
comptime TICK_STOPPED: StaticString = "tick loop stopped"
"""The body of `/healthz` once the tick loop has stopped."""
comptime _NO_CACHE: StaticString = "Cache-Control: no-store\r\nPragma: no-cache\r\n"
comptime _TEXT: StaticString = "Content-Type: text/plain; charset=utf-8\r\n"


struct Ticking(Copyable, Movable):
    """Whether the tick loop runs, which `/healthz` answers. Copies share the
    flag."""

    var _on: ArcPointer[AtomicI32]

    def __init__(out self):
        """A flag that says the loop runs."""
        self._on = ArcPointer[AtomicI32](AtomicI32(Int32(1)))

    def stopped(self):
        """The loop has stopped: `/healthz` answers 503 from now on."""
        self._on[].store(Int32(0))

    def runs(self) -> Bool:
        """Whether the loop runs."""
        return self._on[].load() != Int32(0)


def health_reply(ticking: Ticking) -> Reply:
    """The answer of `/healthz`."""
    if ticking.runs():
        return Reply(200, String(_TEXT), String("ok"))
    return Reply(503, String(_TEXT), String(TICK_STOPPED))


def refused_reply(refusal: Refused) -> Reply:
    """The answer of a refusal of the job tables' routes: its status and
    `{"error":<code>}`."""
    var buf = List[UInt8]()
    var sep = begin_object(buf)
    put_string(buf, sep, "error", refusal.code)
    end_object(buf)
    return Reply.json(refusal.status, text_of(buf))


struct ProgramRoutes[S: Store, C: Clock & Copyable](Routes):
    """The agent listener's routes of a server that holds the job tables.
    Copies share the parts, the hello limit, the poller and the tick flag."""

    var parts: ArcPointer[Parts[Self.S, Self.C]]
    """The job tables and the registry the routes judge over."""
    var limiter: HelloLimiter[Self.C]
    """The hello rate limit."""
    var poller: Poller
    """The placement poller a heartbeat pokes."""
    var ticking: Ticking
    """Whether the tick loop runs."""

    def __init__(
        out self,
        parts: ArcPointer[Parts[Self.S, Self.C]],
        limit: HelloLimit,
        var clock: Self.C,
        poller: Poller,
        ticking: Ticking,
    ):
        """The routes over `parts`, limiting hellos to `limit` on `clock`."""
        self.parts = parts.copy()
        self.limiter = HelloLimiter[Self.C](limit, clock^)
        self.poller = poller.copy()
        self.ticking = ticking.copy()

    def serve(self, request: Request, host: Optional[HostId]) -> Reply:
        """The answer of `request` on a connection whose client certificate
        named `host` (none: it presented no certificate)."""
        var path = request.path.copy()
        if path == HEALTH_PATH:
            if request.method != "GET":
                return Reply.empty(405)
            return health_reply(self.ticking)
        if path != HELLO_PATH and path != HEARTBEAT_PATH and path != DISPATCH_PATH:
            return Reply.empty(404)
        if not host:
            return error_reply(401, HOST_CERTIFICATE_REQUIRED)
        if request.method != "POST":
            return Reply.empty(405)
        var certified = host.value().copy()
        var who = Credential.of_host_certificate(certified)
        if path == HELLO_PATH:
            return self._hello(request, certified, who)
        if path == HEARTBEAT_PATH:
            return self._heartbeat(request, certified, who)
        return error_reply(409, DISPATCH_NOT_SERVED)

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
            var welcome = serve_hello(self.parts[].place.server, hello, who)
            return Reply(200, String(_NO_CACHE), welcome.encode())
        except e:
            return refused_reply(e)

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
            var reply = heartbeat(self.parts[].place.server, beat, who)
            self.poller.poke_after_beat()
            return Reply.json(200, reply.encode())
        except e:
            return refused_reply(e)


def response_of(reply: Reply) -> HttpResponse:
    """The HTTP response of `reply`, as the agent listener writes it: its
    status, its header lines, `content-type: application/json` when it has a
    body and names no type, and its body."""
    var response = HttpResponse(status=Int32(reply.status))
    for line in reply.headers.split("\r\n"):
        var text = String(line)
        var found = text.find(":")
        if not found:
            continue
        var colon = found.value()
        if colon <= 0:
            continue
        response.headers[String(text[byte=0:colon]).lower()] = String(String(text[byte = colon + 1 :]).strip())
    if reply.body.byte_length() > 0 and String("content-type") not in response.headers:
        response.headers[String("content-type")] = String("application/json")
    for byte in reply.body.as_bytes():
        response.body.append(byte)
    response.headers[String("content-length")] = String(len(response.body))
    return response^


struct PlainRoutes[R: Routes](RequestDispatcher):
    """The routes `R` over plain HTTP: no connection presents a client
    certificate, so the agent routes answer 401 `host-certificate-required`
    and `/healthz` is served as over TLS."""

    var routes: Self.R
    """The routes."""

    def __init__(out self, routes: Self.R):
        """The routes `routes` over plain HTTP."""
        self.routes = routes.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """The answer of `req`, which no certificate names a host for."""
        var too_large = len(req.body) > BODY_LIMIT
        var body = List[UInt8]()
        if not too_large:
            body = req.body.copy()
        var request = Request(method_name(req.method), req.path.copy(), body^, too_large, req.query_string.copy())
        return response_of(self.routes.serve(request, Optional[HostId]()))
