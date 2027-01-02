# =============================================================================
# routes.mojo: the routes of the plain listeners of the program.
#
#   * `ListenRoutes` (`--listen` of a program without `--job-listen`):
#     `GET /healthz`, which answers `ok`.
#   * `ReadyRoutes` (`--ready-listen`): `GET /readyz` and `GET /readyz/sizes`.
#   * `MetricsRoutes` (`--metrics-listen` of a program without `--job-listen`):
#     `GET /metrics`, a scrape that reads no job tables and no hosts (that
#     program has none).
#   * `JobMetricsRoutes` (`--metrics-listen` of a program with `--job-listen`):
#     `GET /metrics`, a scrape that reads the job tables, the registry's hosts
#     and the placer's views at each request.
#
# The port of the routes of crates/js-lease-server/src/api.rs (`healthz`),
# ready.rs and metrics/scrape.rs. Any other path is 404 and any other method on
# one of these paths is 405 with an `Allow: GET` header, as axum's routers
# answer.
#
# Differences from the Rust code:
# - without `--job-listen`, `/healthz` is `ok` while the server runs: that
#   program has no tick loop or store whose failure it could name (`tick loop
#   stopped`, `store unreachable`), and the agent routes, the job routes and
#   the operator routes are not served (the program refuses the flags that ask
#   for them, see refuse.mojo); with `--job-listen` the agent listener serves
#   `/healthz` (agent_routes.mojo);
# - the scrape's peer is the listener's own address: komira's server does not
#   hand a handler the peer of a connection, and `--metrics-listen` is refused
#   unless its address is private, so a peer that reaches it is on that
#   network;
# - `JobMetricsRoutes` writes the server's own work as zero (no blocking
#   tasks, no queue-status writes, no store tally, no head holds), where Rust's
#   `Work::now` counts them.
# =============================================================================

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from http_core.codec.types import HTTP_METHOD_GET, HttpRequest, HttpResponse
from http_server.dispatch import RequestDispatcher

from js_config.address import SocketAddr
from js_registry import HostView
from js_server.metrics_route import answer, answer_without_jobs
from js_server.metrics_snapshot import PlacerViews
from js_server_metrics import Build, HeadHolds, Process, Recorder, Work

from std.memory import ArcPointer

from clock import Clock
from js_state import Store

from .agents import Parts
from .gate import Gate, Reply, phase_reply, sizes_reply


def text_response(status: Int, content_type: String, body: String) -> HttpResponse:
    """A response of `status` with `body` of `content_type`."""
    var response = HttpResponse(status=Int32(status))
    response.headers[String("content-type")] = content_type.copy()
    for byte in body.as_bytes():
        response.body.append(byte)
    response.headers[String("content-length")] = String(len(response.body))
    return response^


def reply_response(reply: Reply) -> HttpResponse:
    """The plain-text response of `reply`."""
    return text_response(reply.status, String("text/plain"), reply.body)


def not_allowed() -> HttpResponse:
    """405 with `Allow: GET`."""
    var response = text_response(405, String("text/plain"), String())
    response.headers[String("allow")] = String("GET")
    return response^


def _is_get(req: HttpRequest) -> Bool:
    return req.method.code == HTTP_METHOD_GET


struct ListenRoutes(RequestDispatcher):
    """The routes of `--listen`: `/healthz`."""

    def __init__(out self):
        pass

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """Answers the request, or 404 or 405."""
        if req.path != "/healthz":
            return HttpResponse.not_found()
        if not _is_get(req):
            return not_allowed()
        return reply_response(Reply(200, String("ok")))


struct ReadyRoutes(RequestDispatcher):
    """The routes of `--ready-listen`: `/readyz` and `/readyz/sizes`."""

    var gate: Gate
    """The phase the first answers."""

    def __init__(out self, gate: Gate):
        self.gate = gate.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """Answers the request, or 404 or 405."""
        var known = req.path == "/readyz" or req.path == "/readyz/sizes"
        if not known:
            return HttpResponse.not_found()
        if not _is_get(req):
            return not_allowed()
        if req.path == "/readyz":
            return reply_response(phase_reply(self.gate.phase()))
        return reply_response(sizes_reply())


struct MetricsRoutes(RequestDispatcher):
    """The routes of `--metrics-listen`: `/metrics`."""

    var bound: SocketAddr
    """The listener's own address, the peer of every request."""
    var recorder: Recorder
    """The counters the scrape writes."""
    var process: Process
    """The process's figures."""
    var build: Build
    """The program's version and commit."""

    def __init__(
        out self,
        bound: SocketAddr,
        recorder: Recorder,
        process: Process,
        build: Build,
    ):
        self.bound = bound.copy()
        self.recorder = recorder.copy()
        self.process = process.copy()
        self.build = build.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """Answers the scrape, or 404 or 405."""
        if req.path != "/metrics":
            return HttpResponse.not_found()
        if not _is_get(req):
            return not_allowed()
        var answered = answer_without_jobs(
            Optional[SocketAddr](self.bound.copy()),
            req.path,
            List[HostView](),
            PlacerViews(),
            self.recorder,
            self.process,
            Work(UInt64(0), UInt64(0), None, List[HeadHolds]()),
            self.build,
        )
        if answered.status == 404:
            return HttpResponse.not_found()
        return text_response(answered.status, answered.content_type, answered.body)


struct JobMetricsRoutes[S: Store, C: Clock & Copyable](RequestDispatcher):
    """The routes of `--metrics-listen` of a server that holds the job
    tables: `/metrics`, which reads the tables, the registry's hosts and the
    placer's views at each scrape."""

    var bound: SocketAddr
    """The listener's own address, the peer of every request."""
    var parts: ArcPointer[Parts[Self.S, Self.C]]
    """The job tables, the registry and the placer the scrape reads."""
    var recorder: Recorder
    """The counters the scrape writes."""
    var process: Process
    """The process's figures."""
    var build: Build
    """The program's version and commit."""

    def __init__(
        out self,
        bound: SocketAddr,
        parts: ArcPointer[Parts[Self.S, Self.C]],
        recorder: Recorder,
        process: Process,
        build: Build,
    ):
        self.bound = bound.copy()
        self.parts = parts.copy()
        self.recorder = recorder.copy()
        self.process = process.copy()
        self.build = build.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """Answers the scrape, or 404 or 405."""
        if req.path != "/metrics":
            return HttpResponse.not_found()
        if not _is_get(req):
            return not_allowed()
        ref place = self.parts[].place
        var views = PlacerViews()
        views.curves = place.placer.curve_view()
        views.memory = place.placer.memory_shadow_view()
        views.telemetry = Optional(place.placer.telemetry())
        var answered = answer(
            Optional[SocketAddr](self.bound.copy()),
            req.path,
            place.server.jobs[],
            place.server.registry.hosts(),
            views^,
            self.recorder,
            self.process,
            Work(UInt64(0), UInt64(0), None, List[HeadHolds]()),
            self.build,
        )
        if answered.status == 404:
            return HttpResponse.not_found()
        return text_response(answered.status, answered.content_type, answered.body)
