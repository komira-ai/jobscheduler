# =============================================================================
# job_routes.mojo: the job port's gateway, as routes of the TLS listener.
#
# With a certificate the Rust server serves the job port over TLS, offering
# HTTP/2 (gRPC) and HTTP/1.1 (the gateway) by ALPN, with no client
# certificate asked for (crates/js-lease-server/src/tls.rs, `job_acceptor`).
# komira's HTTP server serves TLS only to its router: its dispatcher path,
# which the job port's bearer check and gateway need, drops a TLS connection.
# So over TLS the job port is the agent listener's TLS stack (J27, started
# with no client CA) serving `GatewayRoutes`: the bearer check of the
# configured clients, then the gateway. Its ALPN offers HTTP/1.1 only, so
# gRPC is not served over TLS; the program says so when it starts.
#
# The bearer check answers a request without a client's token 401 with an
# empty body, as the job port's `Bearer` middleware does. A body the listener
# did not read (longer than its limit, which is the gateway's) reaches the
# gateway as one byte past its limit, so the gateway matches the route first
# and then answers 413 `request-too-large`, as it does on the job port.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from http_core.codec.types import HttpResponse
from js_agent_service.refused import Reply
from js_agent_service.routes import Request, Routes
from js_config.clients import Clients
from js_gateway import BODY_LIMIT, Gateway
from js_job_service.caller import bearer, identify
from js_job_service.service import JobService
from js_job_service.submit import Admission
from js_jobs import IdSource
from js_state import Store
from js_types import HostId


def header_lines(response: HttpResponse) -> String:
    """The headers of `response` beside `content-type` and `content-length`
    (which the listener writes), each as `Name: value\\r\\n` with the name's
    first letter and each letter after a `-` in capitals."""
    var text = String()
    for entry in response.headers.items():
        var name = entry.key
        if name == "content-type" or name == "content-length":
            continue
        var shown = String()
        var upper = True
        for ch in name.codepoint_slices():
            if upper:
                shown += ch.upper()
            else:
                shown += ch
            upper = ch == "-"
        text += shown + ": " + entry.value + "\r\n"
    return text^


def reply_of(response: HttpResponse) -> Reply:
    """The listener's answer of the gateway's `response`: its status, its
    other headers and its body."""
    return Reply(
        Int(response.status),
        header_lines(response),
        String(unsafe_from_utf8=Span(response.body)),
    )


struct GatewayRoutes[S: Store, I: IdSource, A: Admission, K: Clock](Routes):
    """The gateway of the job service behind the bearer check of the
    configured clients, as routes of the TLS listener. Each request is
    answered by a gateway of its own over the shared service, so copies of
    the routes share nothing mutable but the service."""

    var _service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]]
    var _clients: Clients

    def __init__(out self, service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]], clients: Clients):
        """The gateway of `service`, admitting the requests that present the
        token of one of `clients`."""
        self._service = service.copy()
        self._clients = clients.copy()

    def serve(self, request: Request, host: Optional[HostId]) -> Reply:
        """401 with an empty body unless `request` presents a client's token
        (`Authorization: Bearer <token>`); else the gateway's answer as that
        client. The host certificate, which this port does not ask for, is
        not looked at."""
        _ = host
        var token = bearer(request.authorization)
        if not token:
            return Reply.empty(401)
        var caller = identify(self._clients, token.value().as_bytes())
        if not caller:
            return Reply.empty(401)
        var gateway = Gateway[Self.S, Self.I, Self.A, Self.K](self._service)
        if request.too_large:
            var past = List[UInt8](length=BODY_LIMIT + 1, fill=UInt8(0))
            return reply_of(gateway.answer_as(caller, request.method, request.path, request.query, past))
        return reply_of(gateway.answer_as(caller, request.method, request.path, request.query, request.body))
