# =============================================================================
# testing.mojo: what the tests of the gateway build on.
#
# `StubCalls` is an `RpcCalls` that calls no service: it records the method
# and the request message it is called with, and answers the response (or
# raises the status) a test sets. It plays the part the Rust tests give a
# `JobService` fake (crates/js-api-gateway/tests/common/mod.rs). Nothing here
# reads the clock, opens a socket or a file.
# =============================================================================

from js_job_service.caller import Caller
from js_job_service.status import CallStatus

from .rpc import RpcCalls
from .table import Schema
from .routes import routes, schema
from .serve import Binding, bindings_of, serve
from http_core.codec.types import HttpResponse


struct StubCalls(RpcCalls):
    """A service that records its last call and answers what it was told."""

    var reply: String
    """The response message, as JSON, that the next call answers."""
    var failure: Optional[CallStatus]
    """The status the next call raises, if any."""
    var rpc: String
    """The method of the last call; empty before the first."""
    var request: String
    """The request message of the last call, as JSON."""
    var caller: Optional[Caller]
    """The caller of the last call."""
    var count: Int
    """How many calls were made."""

    def __init__(out self):
        """A service that answers `{}` and has not been called."""
        self.reply = String("{}")
        self.failure = None
        self.rpc = String()
        self.request = String()
        self.caller = None
        self.count = 0

    def call(
        mut self, caller: Optional[Caller], rpc: String, request: String
    ) raises CallStatus -> String:
        """Records the call, then raises `failure` or answers `reply`."""
        self.count += 1
        self.rpc = rpc.copy()
        self.request = request.copy()
        self.caller = caller.copy()
        if self.failure:
            raise self.failure.value().copy()
        return self.reply.copy()


struct Harness(Movable):
    """The router over a `StubCalls`, made as a gateway makes it."""

    var calls: StubCalls
    """The recording service."""
    var schema: Schema
    """The schema of the routes."""
    var bindings: Optional[List[Binding]]
    """The routes and their parsed templates."""

    def __init__(out self):
        """The router over the 14 routes and a fresh service."""
        self.calls = StubCalls()
        self.schema = Schema(schema())
        self.bindings = bindings_of(routes())

    def send(
        mut self,
        method: String,
        path: String,
        query: String = "",
        body: String = "",
        caller: Optional[Caller] = None,
    ) -> HttpResponse:
        """The response to a request of `method` on `path`."""
        return serve(
            self.calls,
            self.schema,
            self.bindings,
            caller,
            method,
            path,
            query,
            List[UInt8](body.as_bytes()),
        )


def text_of(response: HttpResponse) -> String:
    """The body of `response` as text."""
    return String(unsafe_from_utf8=Span(response.body))
