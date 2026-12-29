# =============================================================================
# receiver.mojo: a receiver on 127.0.0.1 for tests of code that POSTs or GETs:
# it records each request and answers a fixed status and body. Nothing here
# dials anything.
#
# The port of crates/js-alert/src/receiver.rs, on komira's `http_server`. What
# differs from the Rust crate: the Rust receiver serves on a detached thread
# that its drop wakes. komira has no detached thread, so the receiver is a
# server that `during` steps on thread 0 of a `fork_join` pair while the code
# under test (a `ReceiverLeg`) runs on thread 1. A bound on the steps of the
# server (`_SERVE_STEPS` polls of at most 5 ms) ends a server whose client
# never finishes, so a defect fails the test instead of hanging it; no test
# reads that bound. Dropping a receiver closes its listener and so frees its
# port. `start_cut` is a receiver for the one case of a server that promises
# more bytes than it sends and hangs up.
# =============================================================================

from std.memory import ArcPointer, Pointer

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.runtime_trait import Runtime
from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join
from http_core.codec.types import HttpRequest, HttpResponse
from http_core.transport.grpc_emit import NoopGrpcDispatch
from http_server.dispatch import RequestDispatcher
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig

from .transport import Header

# One poll of the server waits at most this long, so the stop flag is seen
# within it.
comptime _POLL_TIMEOUT_US: Int32 = 5_000
# A bound on the polls of the server loop.
comptime _SERVE_STEPS: Int = 24_000


struct Seen(Copyable, Movable):
    """One request a `Receiver` saw."""

    var method: String
    """The method: `GET`, `POST`."""
    var path: String
    """The path, without the query."""
    var query: String
    """The query, without the `?`; empty when there was none."""
    var body: String
    """The body as text."""
    var _headers: List[Header]

    def __init__(
        out self,
        method: String,
        path: String,
        query: String,
        body: String,
        var headers: List[Header],
    ):
        """A request seen with these parts; `headers` have lower-case names."""
        self.method = method.copy()
        self.path = path.copy()
        self.query = query.copy()
        self.body = body.copy()
        self._headers = headers^

    def header(self, name: String) -> Optional[String]:
        """The value of header `name` (any case), if the request had it."""
        var wanted = name.lower()
        for ref header in self._headers:
            if header.name == wanted:
                return Optional[String](header.value.copy())
        return Optional[String]()


trait ReceiverLeg(Movable):
    """The code under test, run on its own thread while the receiver serves."""

    def run(mut self) raises:
        """Runs to completion; what it raises is raised by `Receiver.during`."""
        ...


struct _Log(Movable):
    """The requests seen, in order."""

    var seen: List[Seen]

    def __init__(out self):
        self.seen = List[Seen]()


struct _Recorder(RequestDispatcher):
    """Records each request and answers the fixed reply."""

    var status: Int
    var claimed_length: Int
    var body: List[UInt8]
    var log: ArcPointer[_Log]

    def __init__(
        out self,
        status: Int,
        claimed_length: Int,
        var body: List[UInt8],
        log: ArcPointer[_Log],
    ):
        self.status = status
        self.claimed_length = claimed_length
        self.body = body^
        self.log = log

    def dispatch[
        RT: Runtime,
    ](mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest) raises -> HttpResponse:
        var headers = List[Header]()
        for item in req.headers.items():
            headers.append(Header(item.key.lower(), item.value))
        self.log[].seen.append(
            Seen(
                req.method.name(),
                req.path,
                req.query_string,
                String(from_utf8_lossy=Span(req.body)),
                headers^,
            )
        )
        var response = HttpResponse(Int32(self.status))
        response.headers[String("content-length")] = String(self.claimed_length)
        response.body = self.body.copy()
        return response^


struct _ServeLoop(Movable):
    """The server and its dispatcher; thread 0 alone touches them."""

    var server: Optional[HttpServer[NoopGrpcDispatch]]
    var recorder: _Recorder

    def __init__(out self, var server: HttpServer[NoopGrpcDispatch], var recorder: _Recorder):
        self.server = Optional(server^)
        self.recorder = recorder^

    def step(mut self) raises:
        _ = self.server.value().serve_one_iteration_dispatch[_Recorder, BlockingRuntime[NoopSink]](
            self.recorder, _POLL_TIMEOUT_US
        )


struct _StopFlag(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Duet[L: ReceiverLeg, so: MutOrigin, lo: MutOrigin, fo: MutOrigin](ForkJoinBody):
    """The two-thread body of `Receiver.during`."""

    # SAFETY: the three fields borrow `during`'s locals with concrete origins;
    # that frame outlives both threads because `fork_join` joins inside it.
    # `run` mutates through an immutably borrowed `self`, which is sound
    # because thread 0 alone dereferences `loop`, thread 1 alone dereferences
    # `leg`, and `flag` is only touched through its atomic.
    var loop: Pointer[_ServeLoop, Self.so]
    var leg: Pointer[Self.L, Self.lo]
    var flag: Pointer[_StopFlag, Self.fo]
    var cut: Bool

    def __init__(
        out self,
        loop: Pointer[_ServeLoop, Self.so],
        leg: Pointer[Self.L, Self.lo],
        flag: Pointer[_StopFlag, Self.fo],
        cut: Bool,
    ):
        self.loop = loop
        self.leg = leg
        self.flag = flag
        self.cut = cut

    def run(self, tid: Int) raises:
        if tid == 0:
            var steps = 0
            while self.flag[].stop.load() == Int64(0):
                if steps >= _SERVE_STEPS:
                    raise Error("the receiver's client did not finish")
                steps += 1
                self.loop[].step()
                if self.cut and len(self.loop[].recorder.log[].seen) > 0:
                    # The reply is written: hang up on it, short of its length.
                    self.loop[].server = None
                    return
            return
        try:
            self.leg[].run()
        finally:
            _ = self.flag[].stop.fetch_add(Int64(1))


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


struct Receiver(Movable):
    """A server on 127.0.0.1, on a port the system chose, that answers every
    request with one status and body and keeps the requests. It serves only
    while `during` runs."""

    var _loop: _ServeLoop
    var _log: ArcPointer[_Log]
    var _port: UInt16
    var _cut: Bool

    def __init__(out self, status: Int, claimed_length: Int, var body: List[UInt8], cut: Bool) raises:
        var log = ArcPointer[_Log](_Log())
        var server = HttpServer(HttpServerConfig.default_ephemeral(), Router())
        self._port = server.local_port()
        self._loop = _ServeLoop(server^, _Recorder(status, claimed_length, body^, log))
        self._log = log
        self._cut = cut

    @staticmethod
    def start(status: Int) raises -> Receiver:
        """A receiver that answers `status` to everything, with no body."""
        return Receiver.start_with(status, "")

    @staticmethod
    def start_with(status: Int, body: String) raises -> Receiver:
        """A receiver that answers `status` and `body` to everything."""
        var bytes = _bytes_of(body)
        return Receiver(status, len(bytes), bytes^, False)

    @staticmethod
    def start_cut(status: Int, claimed_length: Int, body: String) raises -> Receiver:
        """A receiver that answers `status` with a `content-length` of
        `claimed_length`, writes `body` (which is shorter) and hangs up: the
        reader of the answer sees a body cut short. It answers one request."""
        return Receiver(status, claimed_length, _bytes_of(body), True)

    def addr(self) -> String:
        """The address it listens on: `127.0.0.1:<port>`."""
        return "127.0.0.1:" + String(Int(self._port))

    def port(self) -> UInt16:
        """The port the system chose."""
        return self._port

    def requests(self) -> List[Seen]:
        """The requests seen so far, in order."""
        return self._log[].seen.copy()

    def during[L: ReceiverLeg](mut self, mut leg: L) raises:
        """Serves on thread 0 while `leg.run()` runs on thread 1, and returns
        when the leg has finished. What the leg raises is raised here, after
        the server has stopped; the requests seen so far are kept. Raises when
        the server was closed by an earlier `start_cut` answer."""
        if not self._loop.server:
            raise Error("the receiver has hung up")
        var flag = _StopFlag()
        var duet = _Duet(Pointer(to=self._loop), Pointer(to=leg), Pointer(to=flag), self._cut)
        fork_join(duet, 2)
        _ = duet^
        _ = flag^
