# =============================================================================
# gateway.mojo: the gateway as a komira `http_server` dispatcher: the
# REST-and-JSON face of the job service.
#
# The port of crates/js-api-gateway/src/gateway.rs. The Rust `gateway()`
# answers an axum `Router` over a service trait object; here `Gateway` is a
# `CtxRequestDispatcher` over a `JobService`, and the caller is the one the
# `Bearer` middleware of `js_job_service.bearer` left in the request context
# (`caller_of`). A request that did not pass through that middleware has no
# caller, so every call of it is the service's UNAUTHENTICATED answer.
# =============================================================================

from std.memory import ArcPointer

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from clock import Clock
from http_core.codec.types import HttpRequest, HttpResponse
from http_server.dispatch import CtxRequestDispatcher
from http_server.middleware import RequestContext

from js_jobs import IdSource
from js_state import Store

from js_job_service.bearer import caller_of
from js_job_service.caller import Caller
from js_job_service.service import JobService
from js_job_service.submit import Admission

from .calls import ServiceCalls
from .routes import routes, schema
from .serve import Binding, bindings_of, serve
from .table import Schema


struct Gateway[S: Store, I: IdSource, A: Admission, K: Clock](CtxRequestDispatcher):
    """The HTTP and JSON gateway of a `JobService`: the 14 routes of the job
    API (`routes()`), each answering the call's response as JSON with its
    route's status, or an error `{"error", "field", "reason"}` that never holds
    a value of the request."""

    var _calls: ServiceCalls[Self.S, Self.I, Self.A, Self.K]
    var _schema: Schema
    var _bindings: Optional[List[Binding]]

    def __init__(out self, service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]]):
        """A gateway that calls `service`."""
        self._calls = ServiceCalls[Self.S, Self.I, Self.A, Self.K](service)
        self._schema = Schema(schema())
        self._bindings = bindings_of(routes())

    def dispatch[
        RT: Runtime
    ](mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest) raises -> HttpResponse:
        """Serves `req` with no caller: a request that did not pass through
        the bearer middleware."""
        return self._answer(req, Optional[Caller]())

    def dispatch_with_ctx[
        RT: Runtime
    ](
        mut self,
        mut reactor: Reactor[RT.Sink],
        mut req: HttpRequest,
        ctx: RequestContext,
    ) raises -> HttpResponse:
        """Serves `req` as the caller the bearer middleware left in `ctx`."""
        return self._answer(req, caller_of(ctx))

    def answer_as(
        mut self,
        caller: Optional[Caller],
        method: String,
        path: String,
        query: String,
        body: List[UInt8],
    ) -> HttpResponse:
        """Serves a request of `method` on `path` with the query string
        `query` (no leading `?`) and `body`, as `caller`: for a listener that
        read the request and ran the bearer check itself."""
        return serve(self._calls, self._schema, self._bindings, caller, method, path, query, body)

    def _answer(mut self, req: HttpRequest, caller: Optional[Caller]) -> HttpResponse:
        return serve(
            self._calls,
            self._schema,
            self._bindings,
            caller,
            req.method.name(),
            req.path,
            req.query_string,
            req.body,
        )
