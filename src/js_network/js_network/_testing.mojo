# =============================================================================
# _testing.mojo: what the tests of this package serve and read files with.
# Private to the package: it is not exported by `__init__.mojo` and no
# production code imports it (the way `js_bundle/_testing.mojo` serves the
# tests of that package).
#
# The port of crates/js-lease-server/tests/network/fake.rs and the `Scratch` of
# support.rs:
#   - `Fake`: a server on 127.0.0.1, on a port the system chose, that answers
#     canned replies by `METHOD path` and records what it was asked, and the
#     defaults (`Fake.tailscale`) that make it a Tailscale API. Nothing here
#     dials anything else.
#   - `Scratch`: a directory of its own with files of a chosen mode.
#   - the marks the tests look for: `TOKEN`, `AUTH_KEY`, `CLIENT_SECRET`.
#
# What differs from Rust: the Rust fake serves on a thread of its own that its
# drop wakes. komira has no detached thread, so the fake is a server that
# `during` steps on thread 0 of a `fork_join` pair while the code under test (a
# `FakeLeg`) runs on thread 1, the way `js_alert.Receiver` is served. A bound on
# the steps of the server ends one whose client never finishes, so a defect
# fails the test instead of hanging it; no test reads that bound. A reply that
# claims more bytes than it sends (`Reply.cut`) makes the server hang up after
# writing it, as `Receiver.start_cut` does; the Rust fake's `Hang` (a server
# that says nothing until the client's time limit ends it) races a real
# timeout and has no counterpart.
# =============================================================================

from std.ffi import external_call
from std.memory import ArcPointer, Pointer
from std.tempfile import mkdtemp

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

# The access token the default token route hands out.
comptime TOKEN: StaticString = "tskey-api-TOKENMARK-41c7"
# The auth key the default key route hands out.
comptime AUTH_KEY: StaticString = "tskey-auth-KEYMARK-9f3a"
# The OAuth client secret the tests use.
comptime CLIENT_SECRET: StaticString = "tskey-client-SECRETMARK-77d2"
# The route of the token exchange.
comptime TOKEN_ROUTE: StaticString = "POST /api/v2/oauth/token"
# The route of the key mint on the tailnet `-`.
comptime KEY_ROUTE: StaticString = "POST /api/v2/tailnet/-/keys"
# The route of the device list on the tailnet `-`.
comptime DEVICES_ROUTE: StaticString = "GET /api/v2/tailnet/-/devices"
# The route of the delete of the device `d1`.
comptime DELETE_D1: StaticString = "DELETE /api/v2/device/d1"

# One poll of the server waits at most this long, so the stop flag is seen within it.
comptime _POLL_TIMEOUT_US: Int32 = 5_000
# A bound on the polls of the server loop.
comptime _SERVE_STEPS: Int = 24_000


struct Reply(Copyable, Movable):
    """What the server does with a request: answers `status` with a JSON body
    (the body of `Reply.json`), or one that claims more bytes than it sends
    (`Reply.cut`)."""

    var status: Int
    """The status line's code."""
    var body: String
    """The bytes of the body."""
    var claimed_length: Int
    """The `content-length` the answer claims; -1 for the body's own length."""

    def __init__(out self, status: Int, body: String, claimed_length: Int):
        self.status = status
        self.body = body.copy()
        self.claimed_length = claimed_length

    @staticmethod
    def json(status: Int, body: String) -> Reply:
        """`status` with `body`, and the body's own length."""
        return Reply(status, body, -1)

    @staticmethod
    def cut(status: Int, claimed_length: Int, body: String) -> Reply:
        """`status` with a `content-length` of `claimed_length` and `body`
        (shorter), after which the server hangs up."""
        return Reply(status, body, claimed_length)


struct Seen(Copyable, Movable):
    """One request the server saw."""

    var method: String
    """The method."""
    var target: String
    """The path, and `?` and the query when there was one."""
    var body: String
    """The body as text."""
    var _headers: List[String]
    var _values: List[String]

    def __init__(
        out self,
        method: String,
        target: String,
        body: String,
        var headers: List[String],
        var values: List[String],
    ):
        self.method = method.copy()
        self.target = target.copy()
        self.body = body.copy()
        self._headers = headers^
        self._values = values^

    def route(self) -> String:
        """`METHOD target`, the form a route is written in."""
        return self.method + " " + self.target

    def header(self, name: String) -> Optional[String]:
        """The value of header `name` (any case), if the request had it."""
        var wanted = name.lower()
        for i in range(len(self._headers)):
            if self._headers[i] == wanted:
                return Optional[String](self._values[i].copy())
        return Optional[String]()


trait FakeLeg(Movable):
    """The code under test, run on its own thread while the fake serves."""

    def run(mut self) raises:
        """Runs to completion; what it raises is raised by `Fake.during`."""
        ...


struct _State(Movable):
    """The routes, the requests seen in order, and whether to hang up."""

    var route_names: List[String]
    var route_replies: List[List[Reply]]
    var seen: List[Seen]
    var hangup: Bool

    def __init__(out self):
        self.route_names = List[String]()
        self.route_replies = List[List[Reply]]()
        self.seen = List[Seen]()
        self.hangup = False

    def index_of(self, route: String) -> Int:
        for i in range(len(self.route_names)):
            if self.route_names[i] == route:
                return i
        return -1


struct _Router(RequestDispatcher):
    """Records each request and answers from its route: a route's replies are
    used in order, the last one for every request after; a request with no
    route gets a 404."""

    var state: ArcPointer[_State]

    def __init__(out self, state: ArcPointer[_State]):
        self.state = state

    def dispatch[
        RT: Runtime,
    ](mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest) raises -> HttpResponse:
        var names = List[String]()
        var values = List[String]()
        for item in req.headers.items():
            names.append(item.key.lower())
            values.append(item.value.copy())
        var target = req.path.copy()
        if req.query_string.byte_length() > 0:
            target = target + "?" + req.query_string
        var method = req.method.name()
        var route = method + " " + target
        self.state[].seen.append(
            Seen(method, target, String(from_utf8_lossy=Span(req.body)), names^, values^)
        )
        var reply = Reply.json(404, "{}")
        var at = self.state[].index_of(route)
        if at >= 0:
            if len(self.state[].route_replies[at]) > 1:
                reply = self.state[].route_replies[at].pop(0)
            else:
                reply = self.state[].route_replies[at][0].copy()
        if reply.claimed_length >= 0:
            self.state[].hangup = True
        var response = HttpResponse(Int32(reply.status))
        var claimed = reply.claimed_length
        if claimed < 0:
            claimed = reply.body.byte_length()
        response.headers[String("content-type")] = String("application/json")
        response.headers[String("content-length")] = String(claimed)
        response.body = List[UInt8](reply.body.as_bytes())
        return response^


struct _ServeLoop(Movable):
    """The server and its dispatcher; thread 0 alone touches them."""

    var server: Optional[HttpServer[NoopGrpcDispatch]]
    var router: _Router

    def __init__(out self, var server: HttpServer[NoopGrpcDispatch], var router: _Router):
        self.server = Optional(server^)
        self.router = router^

    def step(mut self) raises:
        _ = self.server.value().serve_one_iteration_dispatch[_Router, BlockingRuntime[NoopSink]](
            self.router, _POLL_TIMEOUT_US
        )


struct _StopFlag(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Duet[L: FakeLeg, so: MutOrigin, lo: MutOrigin, fo: MutOrigin](ForkJoinBody):
    """The two-thread body of `Fake.during`."""

    # SAFETY: the three fields borrow `during`'s locals with concrete origins;
    # that frame outlives both threads because `fork_join` joins inside it.
    # `run` mutates through an immutably borrowed `self`, which is sound
    # because thread 0 alone dereferences `loop`, thread 1 alone dereferences
    # `leg`, and `flag` is only touched through its atomic.
    var loop: Pointer[_ServeLoop, Self.so]
    var leg: Pointer[Self.L, Self.lo]
    var flag: Pointer[_StopFlag, Self.fo]

    def __init__(
        out self,
        loop: Pointer[_ServeLoop, Self.so],
        leg: Pointer[Self.L, Self.lo],
        flag: Pointer[_StopFlag, Self.fo],
    ):
        self.loop = loop
        self.leg = leg
        self.flag = flag

    def run(self, tid: Int) raises:
        if tid == 0:
            var steps = 0
            while self.flag[].stop.load() == Int64(0):
                if steps >= _SERVE_STEPS:
                    raise Error("the fake's client did not finish")
                steps += 1
                self.loop[].step()
                if self.loop[].router.state[].hangup:
                    # The reply is written: hang up on it, short of its length.
                    self.loop[].server = None
                    return
            return
        try:
            self.leg[].run()
        finally:
            _ = self.flag[].stop.fetch_add(Int64(1))


struct Fake(Movable):
    """A server on 127.0.0.1, on a port the system chose, answering canned
    replies by `METHOD path`. A route's replies are used in order, the last one
    for every request after; a request with no route gets a 404. It serves
    only while `during` runs."""

    var _loop: _ServeLoop
    var _state: ArcPointer[_State]
    var _port: UInt16

    def __init__(out self) raises:
        var state = ArcPointer[_State](_State())
        var server = HttpServer(HttpServerConfig.default_ephemeral(), Router())
        self._port = server.local_port()
        self._loop = _ServeLoop(server^, _Router(state))
        self._state = state

    @staticmethod
    def empty() raises -> Fake:
        """A server with no routes."""
        return Fake()

    @staticmethod
    def tailscale(host: String) raises -> Fake:
        """A Tailscale API for the tailnet `-` with one device named `host`
        (tagged `tag:js-agent`), one named `other`, and replies that work: a
        token of `TOKEN` that lives 3600 seconds, the key `AUTH_KEY`, and the
        delete of the device `d1`."""
        var fake = Fake()
        fake.on(
            String(TOKEN_ROUTE),
            Reply.json(
                200,
                '{"access_token":"' + String(TOKEN) + '","token_type":"Bearer","expires_in":3600,"scope":"auth_keys"}',
            ),
        )
        fake.on(String(KEY_ROUTE), Reply.json(200, '{"id":"k1","key":"' + String(AUTH_KEY) + '"}'))
        fake.on(
            String(DEVICES_ROUTE),
            Reply.json(
                200,
                '{"devices":[{"id":"d1","hostname":"' + host + '","tags":["tag:js-agent"]},'
                '{"id":"d9","hostname":"other","tags":["tag:js-agent"]}]}',
            ),
        )
        fake.on(String(DELETE_D1), Reply.json(200, ""))
        return fake^

    def url(self) -> String:
        """The server's base URL: `http://127.0.0.1:<port>`."""
        return "http://127.0.0.1:" + String(Int(self._port))

    def port(self) -> UInt16:
        """The port the system chose."""
        return self._port

    def on(mut self, route: String, reply: Reply):
        """Adds `reply` to the route `route` (such as `POST /api/v2/oauth/token`)."""
        var at = self._state[].index_of(route)
        if at < 0:
            self._state[].route_names.append(route.copy())
            self._state[].route_replies.append(List[Reply]())
            at = len(self._state[].route_names) - 1
        self._state[].route_replies[at].append(reply.copy())

    def set(mut self, route: String, reply: Reply):
        """Replaces the replies of `route` with `reply`."""
        var at = self._state[].index_of(route)
        if at >= 0:
            self._state[].route_replies[at] = List[Reply]()
        self.on(route, reply)

    def seen(self) -> List[Seen]:
        """What the server has been asked so far, in order."""
        return self._state[].seen.copy()

    def count(self, route: String) -> Int:
        """How many requests the server has had for `route`."""
        var n = 0
        for ref one in self._state[].seen:
            if one.route() == route:
                n += 1
        return n

    def during[L: FakeLeg](mut self, mut leg: L) raises:
        """Serves on thread 0 while `leg.run()` runs on thread 1, and returns
        when the leg has finished. What the leg raises is raised here, after
        the server has stopped; the requests seen so far are kept. Raises when
        the server was closed by an earlier `Reply.cut` answer."""
        if not self._loop.server:
            raise Error("the fake has hung up")
        var flag = _StopFlag()
        var duet = _Duet(Pointer(to=self._loop), Pointer(to=leg), Pointer(to=flag))
        fork_join(duet, 2)
        _ = duet^
        _ = flag^


def closed_port_url() raises -> String:
    """The base URL of a loopback port nothing listens on: one a fake held and
    let go."""
    var fake = Fake()
    return fake.url()


def _chmod(path: String, mode: Int) raises:
    var p = path
    # SAFETY: `p` owns the NUL-terminated path and outlives this synchronous
    # call; chmod reads it and keeps no pointer.
    var rc = external_call["chmod", Int32](p.as_c_string_slice().unsafe_ptr(), Int32(mode))
    if rc != 0:
        raise Error("test: chmod failed for '" + path + "'")


struct Scratch(Movable):
    """A directory of its own, made in the test's temporary directory. Mojo
    destroys a value right after its last use, so a scratch removes nothing
    when it is dropped: the harness removes the temporary directory of a test
    when the test ends."""

    var dir: String

    def __init__(out self) raises:
        self.dir = mkdtemp()

    def write_bytes(self, name: String, bytes: List[UInt8], mode: Int) raises -> String:
        """Writes `bytes` to the file `name` with `mode` and returns its path."""
        var path = self.dir + "/" + name
        with open(path, "w") as f:
            f.write_bytes(Span(bytes))
        _chmod(path, mode)
        return path

    def write(self, name: String, text: String, mode: Int) raises -> String:
        """Writes `text` to the file `name` with `mode` and returns its path."""
        return self.write_bytes(name, List[UInt8](text.as_bytes()), mode)
