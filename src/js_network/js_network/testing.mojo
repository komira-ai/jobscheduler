# =============================================================================
# testing.mojo: support for the tests of the package, not used in production.
#
# `serve(server, leg)` runs a leg (a client that makes its calls) on a second
# thread while the calling thread steps a `CannedServer`, and returns when the
# leg is done. The server gives up after 120 s with no connection to step, which
# bounds a leg that never finishes. `ExchangeLeg` makes one request of an
# `Exchange` and keeps its status, its body and the text of the failure;
# `ModeLeg` makes one call of a `NetworkMode` and keeps what it gave. The
# fixtures of the Tailscale tests are here too: a canned server with the four
# routes of the API, the host, the launch, the client, and the mode over a
# server and a clock.
# =============================================================================

from std.memory import Pointer

from atomic_alias import AtomicI64
from clock import ManualClock, MonotonicClock
from fork_join import ForkJoinBody, fork_join
from http_core.codec.types import HttpMethod
from sync import Condvar

from js_elastic import AcquireId, Artifact, HostName, SchedulerId, Secret
from js_provider_lambdalabs import CannedServer, Reply

from .error import NetworkError
from .http import Exchange
from .mode import Contribution, LaunchCtx, NetworkMode
from .oauth import OAuthClient
from .tailscale import TailscaleMode, TailscaleSettings
from .tailscale_api import API_TIMEOUT_MS, TailscaleApi

# One idle pause of the stepping thread.
comptime _SLICE_NS: UInt64 = 1_000_000
# Idle pauses after which the server gives up: 120 s.
comptime _IDLE_LIMIT: Int = 120_000


trait Leg:
    """A client that makes its calls on the thread `serve` gives it."""

    def run(mut self) raises:
        """Makes the calls."""
        ...


struct ExchangeLeg(Leg, Movable):
    """One request of an `Exchange`. After `run`, `failure` holds the text of
    the error when the request failed, and `status` and `body` hold the
    answer when it did not."""

    var exchange: Exchange
    var method: HttpMethod
    var path: String
    var bearer: Optional[String]
    var content_type: Optional[String]
    var request_body: Optional[String]
    var status: Int
    var body: String
    var failure: Optional[String]

    def __init__(
        out self,
        var exchange: Exchange,
        method: HttpMethod,
        var path: String,
        var bearer: Optional[String],
        var content_type: Optional[String],
        var request_body: Optional[String],
    ):
        self.exchange = exchange^
        self.method = method
        self.path = path^
        self.bearer = bearer^
        self.content_type = content_type^
        self.request_body = request_body^
        self.status = 0
        self.body = String()
        self.failure = None

    def run(mut self) raises:
        try:
            var answer = self.exchange.send(
                self.method, self.path, self.bearer, self.content_type, self.request_body
            )
            self.status = answer.status
            self.body = answer.body.copy()
        except e:
            self.failure = Optional[String](String(e))


struct _Stop(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Duet[L: Leg, so: MutOrigin, lo: MutOrigin, fo: MutOrigin](ForkJoinBody):
    # SAFETY: the pointers are built in `serve` from its `mut` arguments and a
    # local, and the `fork_join` that runs both threads returns inside that
    # frame; thread 0 alone uses the server, thread 1 alone the leg, and the
    # flag is read and written only through its atomic.
    var server: Pointer[CannedServer, Self.so]
    var leg: Pointer[Self.L, Self.lo]
    var flag: Pointer[_Stop, Self.fo]

    def __init__(
        out self,
        server: Pointer[CannedServer, Self.so],
        leg: Pointer[Self.L, Self.lo],
        flag: Pointer[_Stop, Self.fo],
    ):
        self.server = server
        self.leg = leg
        self.flag = flag

    def run(self, tid: Int) raises:
        if tid == 0:
            var idle = 0
            var nap = Condvar()
            while self.flag[].stop.load() == Int64(0):
                if self.server[].step():
                    idle = 0
                    continue
                idle += 1
                if idle > _IDLE_LIMIT:
                    raise Error("CannedServer: the client did not finish within 120 s")
                _ = nap.wait_until(MonotonicClock(), MonotonicClock().now_ns() + _SLICE_NS)
            return
        try:
            self.leg[].run()
        finally:
            _ = self.flag[].stop.fetch_add(Int64(1))


def serve[L: Leg](mut server: CannedServer, mut leg: L) raises:
    """Runs `leg` on a second thread while this thread steps `server`, and
    returns once the leg is done."""
    var flag = _Stop()
    # SAFETY: `server`, `leg` and `flag` live in this frame past the
    # `fork_join` below, which joins both threads before it returns.
    var duet = _Duet(Pointer(to=server), Pointer(to=leg), Pointer(to=flag))
    fork_join(duet, 2)
    _ = duet^


# The access token the default token route hands out.
comptime TOKEN: StaticString = "tskey-api-TOKENMARK-41c7"
# The auth key the default key route hands out.
comptime AUTH_KEY: StaticString = "tskey-auth-KEYMARK-9f3a"
# The OAuth client secret the tests use.
comptime CLIENT_SECRET: StaticString = "tskey-client-SECRETMARK-77d2"
# The tag the tests launch with.
comptime TAG: StaticString = "tag:js-agent"
# The key lifetime of a normal launch, in nanoseconds.
comptime TEN_MINUTES_NS: UInt64 = 600_000_000_000
# The routes of the API, as `"METHOD /target"`.
comptime TOKEN_ROUTE: StaticString = "POST /api/v2/oauth/token"
comptime KEY_ROUTE: StaticString = "POST /api/v2/tailnet/-/keys"
comptime DEVICES_ROUTE: StaticString = "GET /api/v2/tailnet/-/devices"
comptime DELETE_ROUTE: StaticString = "DELETE /api/v2/device/d1"


def host() raises -> HostName:
    """The host every test launches."""
    try:
        return HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))
    except:
        raise Error("the test host's ids were refused")


def ctx(host: HostName, valid_for_ns: UInt64) -> LaunchCtx:
    """A launch of `host` for the pool `gpu`."""
    return LaunchCtx(String("gpu"), host.copy(), valid_for_ns)


def client() -> OAuthClient:
    """The OAuth client the tests use."""
    return OAuthClient(String("client-id-1"), Secret(String(CLIENT_SECRET)))


def binary() -> Artifact:
    """The Tailscale build the tests fetch."""
    var sha = List[UInt8]()
    for _ in range(32):
        sha.append(UInt8(0x5A))
    return Artifact(String("https://pkgs.example.org/tailscale_static_amd64.tgz"), sha^)


def tailscale_server_without(name: String, omit: List[String]) raises -> CannedServer:
    """A canned Tailscale API for the tailnet `-` with one device named `name`
    and replies that work, except for the routes in `omit`, which have none."""
    var server = CannedServer.plain()
    var routes = List[String]()
    var replies = List[Reply]()
    routes.append(String(TOKEN_ROUTE))
    replies.append(
        Reply.json(
            200,
            String(
                '{"access_token":"',
                TOKEN,
                '","token_type":"Bearer","expires_in":3600,"scope":"auth_keys"}',
            ),
        )
    )
    routes.append(String(KEY_ROUTE))
    replies.append(Reply.json(200, String('{"id":"k1","key":"', AUTH_KEY, '"}')))
    routes.append(String(DEVICES_ROUTE))
    replies.append(
        Reply.json(
            200,
            String(
                '{"devices":[{"id":"d1","hostname":"',
                name,
                '","tags":["tag:js-agent"]},{"id":"d9","hostname":"other","tags":["tag:js-agent"]}]}',
            ),
        )
    )
    routes.append(String(DELETE_ROUTE))
    replies.append(Reply.json(200, String()))
    for i in range(len(routes)):
        var skipped = False
        for route in omit:
            skipped = skipped or route == routes[i]
        if not skipped:
            server.on(routes[i], replies[i].copy())
    return server^


def tailscale_server(name: String) raises -> CannedServer:
    """A canned Tailscale API with every route answering."""
    return tailscale_server_without(name, List[String]())


def count(server: CannedServer, route: String) -> Int:
    """The number of requests `server` saw for `route` (`"METHOD /target"`)."""
    var n = 0
    for seen in server.seen():
        if String(seen.method, " ", seen.target) == route:
            n += 1
    return n


def api_at(url: String, clock: ManualClock, timeout_ms: Int) raises NetworkError -> TailscaleApi[ManualClock]:
    """An API client for `url` on the tailnet `-`."""
    return TailscaleApi[ManualClock].new(url, "-", client(), clock.copy(), timeout_ms)


def mode_over(var api: TailscaleApi[ManualClock]) raises NetworkError -> TailscaleMode[ManualClock]:
    """A Tailscale mode over `api` with the tag and the build of the tests."""
    return TailscaleMode[ManualClock].new(api^, TailscaleSettings(String(TAG), binary()))


def mode_at(server: CannedServer, clock: ManualClock) raises -> TailscaleMode[ManualClock]:
    """A Tailscale mode over `server`, timed by `clock`, with the default
    limit of a request."""
    return mode_over(api_at(server.url("http"), clock, API_TIMEOUT_MS))


struct Outcome(Movable):
    """What one call of a mode gave: the error, or the contribution of a
    `prepare`."""

    var error: Optional[NetworkError]
    var contribution: Optional[Contribution]

    def __init__(out self, var error: Optional[NetworkError], var contribution: Optional[Contribution]):
        self.error = error^
        self.contribution = contribution^


comptime _PREPARE: Int = 0
comptime _CHECK: Int = 1
comptime _FORGET: Int = 2


struct ModeLeg[M: NetworkMode](Leg, Movable):
    """One call of a mode: `prepare`, `check` or `forget`."""

    var mode: Self.M
    var op: Int
    var launch: LaunchCtx
    var error: Optional[NetworkError]
    var contribution: Optional[Contribution]

    def __init__(out self, var mode: Self.M, op: Int, var launch: LaunchCtx):
        self.mode = mode^
        self.op = op
        self.launch = launch^
        self.error = None
        self.contribution = None

    def into_outcome(deinit self) -> Outcome:
        """What the call gave."""
        return Outcome(self.error^, self.contribution^)

    def run(mut self) raises:
        try:
            if self.op == _PREPARE:
                self.contribution = Optional[Contribution](self.mode.prepare(self.launch))
            elif self.op == _CHECK:
                self.mode.check()
            else:
                self.mode.forget(self.launch.host)
        except e:
            self.error = Optional[NetworkError](e^)


def _call[M: NetworkMode](mut server: CannedServer, mode: M, op: Int, var launch: LaunchCtx) raises -> Outcome:
    var leg = ModeLeg[M](mode.copy(), op, launch^)
    serve(server, leg)
    return leg^.into_outcome()


def run_prepare[M: NetworkMode](mut server: CannedServer, mode: M, launch: LaunchCtx) raises -> Outcome:
    """`prepare` of `mode` for `launch`, run against `server`."""
    return _call(server, mode, _PREPARE, launch.copy())


def run_check[M: NetworkMode](mut server: CannedServer, mode: M) raises -> Outcome:
    """`check` of `mode`, run against `server`."""
    return _call(server, mode, _CHECK, LaunchCtx(String(), host(), UInt64(0)))


def run_forget[M: NetworkMode](mut server: CannedServer, mode: M, name: HostName) raises -> Outcome:
    """`forget` of `name` by `mode`, run against `server`."""
    return _call(server, mode, _FORGET, LaunchCtx(String(), name.copy(), UInt64(0)))
