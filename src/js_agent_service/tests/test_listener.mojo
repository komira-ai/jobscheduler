# =============================================================================
# test_listener.mojo: the agent service over the wire (js_agent_service.
# listener, with the routes and js_server's drain).
#
# The listener serves komira's `localhost` test certificate on 127.0.0.1 at a
# port the kernel picks, asking clients for a certificate of the test host CA.
# Each case issues its own CA and a leaf of each shape in memory
# (`js_server.testing.HostCa`) and writes them as PEM into a temporary
# directory of its own, where the listener and the clients read them (`_Certs`).
# The agent side is the
# Mojo agent of js_agent_core (its `Session` over its `HttpTransport`) and,
# for what the session never sends, a plain client of komira's http_client.
# The cases:
#   * the Mojo agent says hello and is registered (epoch 1, the pool's
#     interval), then its heartbeat is taken, over TLS with `farm-1`'s host
#     certificate; the registry holds `farm-1` live;
#   * a client with no certificate is answered 401
#     `host-certificate-required` on every route, and a GET of a route with
#     a certificate 405 with no body;
#   * `/v1/pools` and `/status`, outside the agent routes, are 404 with no
#     body to a host with its certificate and 401 to a client with none;
#   * the agent with `farm-2`'s certificate saying hello as `farm-1` is told
#     403 `certificate-host-mismatch`, which its session takes as fatal;
#   * a host certificate of the wrong shape (a CA's, `serverAuth` too, no
#     extended key usage, two DNS names, none, a name that is no host id) is
#     refused: the connection closes with no HTTP answer, so the agent's
#     request fails, and the host is never admitted; a client certificate of
#     another CA fails the handshake the same way;
#   * a handshake timeout of 0 closes, sending nothing (no TLS alert, no
#     HTTP), a connection whose client sends nothing, at the handshake's
#     first wait, as the Rust server drops it;
#   * a connection limit of 1 request answers each with `Connection: close`
#     and the agent goes on over new connections; at a limit of 2, the
#     second request of a kept-alive connection is answered with
#     `Connection: close` and the connection closes;
#   * a reload to a certificate of another CA is what the next connection is
#     served (the agent, trusting the first CA, fails), a reload back serves
#     again, and a reload of a key that is not the certificate's raises and
#     changes nothing;
#   * the drain: a connection open and idle closes once the drain began; the
#     first connection after it gets no place and no answer and the listener
#     takes no new connection; a client that connects and sends
#     nothing still runs at the drain's deadline, and the cut ends it, the
#     drain's wait returning only once it gave its place back;
#   * a connection limit of 1: an open connection takes the only place, a
#     second dialled while it is open is neither admitted nor answered, and
#     is served once the first closes; a stop while that place is taken
#     ends the accept thread;
#   * a head the parser refuses is answered with its status and a chunked
#     body 411, over the wire with `Connection: close`;
#   * a listener serves any `Routes`: routes of the test's own answer `GET
#     /healthz` 200 to a client with no certificate, and on another path
#     echo the certificate's host and the query string the listener handed
#     them;
#   * a body shorter than its length closes the connection, unanswered, at a
#     read timeout of 0; every timeout at its largest still serves.
#
# No case reads the time or asserts on one: the limits are on a
# `ManualClock` (a limit of 0 has passed at once, the others never pass).
# =============================================================================

from std.memory import ArcPointer
from std.os.path import realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from async_rt.runtime.tcp_stream import TcpStream
from async_rt.runtime.wake_primitives import cpu_pause
from atomic_alias import AtomicI64
from clock import ManualClock
from http_client import (
    BytesBody,
    ClientIdentity,
    ClientTlsConnector,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    TlsTrust,
    Url,
    build_get_request,
    build_request_with_body,
    method_post,
)
from http_core.transport.kernel_tcp import KernelTcpConnector
from js_agent_core.fake import FixedJitter
from js_agent_core.session import Session
from js_agent_core.transport import HttpTransport
from js_agent_core.verdict import Note
from js_agent_service.listener import AgentListener, answer_text, head_refusal, method_name
from js_agent_service.refused import Reply
from js_agent_service.routes import AgentRoutes, HEARTBEAT_PATH, HELLO_PATH, Request, Routes
from js_config.config import HelloLimit, Limits
from js_registry import SequentialSessions
from js_registry.testing import Fixture, TestPlacer, fixture, hello, host
from js_server.drain import Drain
from js_server.testing import HostCa, shapes
from js_types import HostState
from js_types.ids import HostId
from js_wire import DISPATCH_PATH
from http_core.codec import HeadersParseOutcome, ParseLimits, parse_request_head
from http_core.codec.types import HttpMethod

comptime _Agents = AgentRoutes[TestPlacer, SequentialSessions, ManualClock]
comptime _Listener = AgentListener[_Agents, ManualClock]
comptime _Agent = Session[HttpTransport, FixedJitter, ManualClock]
comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Rt = BlockingRuntime[NoopSink]
comptime TLS: StaticString = "src/http_core/tests/fixtures/tls/"
# How many times a wait yields before it gives up: far more than a handoff
# between two threads takes, so reaching it means the handoff broke. Each turn
# yields (`cpu_pause`, a system call), so the compiler cannot drop the loop.
comptime _SPIN_LIMIT: Int = 100_000_000


struct _Certs(Movable):
    """A test CA and a leaf of each shape (`js_server.testing`), issued for
    one case and written as PEM into a temporary directory of its own:
    `host_ca.pem`, and `<shape>_cert.pem` with `<shape>_key.pem`."""

    var dir: String

    def __init__(out self, var dir: String):
        self.dir = dir^

    @staticmethod
    def issue() raises -> _Certs:
        var dir = realpath(mkdtemp()) + "/"
        var ca = HostCa.new()
        Path(dir + "host_ca.pem").write_text(ca.ca.cert_pem())
        for shape in shapes():
            var leaf = ca.issue(shape)
            Path(dir + shape + "_cert.pem").write_text(leaf.cert_pem())
            Path(dir + shape + "_key.pem").write_text(leaf.key_pem())
        return _Certs(dir^)

    def ca(self) -> String:
        """The path of the CA's certificate."""
        return self.dir + "host_ca.pem"

    def cert(self, shape: String) -> String:
        """The path of the certificate of `shape`."""
        return self.dir + shape + "_cert.pem"

    def key(self, shape: String) -> String:
        """The path of the key of `shape`."""
        return self.dir + shape + "_key.pem"


def _text(path: String) raises -> String:
    return Path(path).read_text()


def _start_with(certs: _Certs, fx: Fixture, drain: Drain, limits: Limits) raises -> _Listener:
    """A listener of the fixture's registry on loopback, serving komira's
    `localhost` certificate."""
    return _Listener.start(
        _Agents(fx.registry, HelloLimit(60, 1000), fx.clock.copy()),
        drain,
        limits,
        fx.clock.copy(),
        inet_loopback_be(),
        UInt16(0),
        _text(String(TLS) + "leaf_cert.pem"),
        _text(String(TLS) + "leaf_key.pem"),
        certs.ca(),
    )


def _start(certs: _Certs, fx: Fixture, drain: Drain) raises -> _Listener:
    return _start_with(certs, fx, drain, Limits.default())


def _url(listener: _Listener) -> String:
    return "https://localhost:" + String(listener.port())


def _transport(listener: _Listener, cert: String, key: String) raises -> HttpTransport:
    return HttpTransport.connect(_url(listener), cert, key, Optional[String](String(TLS) + "root_ca.pem"))


def _agent_of(certs: _Certs, listener: _Listener, name: String, says: String) raises -> _Agent:
    """The Mojo agent presenting the host certificate `name` of the test CA,
    saying hello as host `says`."""
    var transport = _transport(listener, certs.cert(name), certs.key(name))
    return _Agent(hello(says), transport^, FixedJitter(0), ManualClock(start_ns=UInt64(1) << 50))


def _finish[R: Routes](mut listener: AgentListener[R, ManualClock], drain: Drain) raises:
    """Stops the listener and cuts what still runs, as the server's drain
    does, waiting for every connection to give its place back."""
    drain.begin()
    listener.stop()
    drain.cut()
    _ = drain.finish(ManualClock(), UInt64.MAX)


struct _Caller(Movable):
    """A plain HTTPS client of the listener, with or without a host
    certificate."""

    var http: HttpClient[_Tls]
    var rt: _Rt
    var base: String

    def __init__(out self, certs: _Certs, listener: _Listener, cert: Optional[String]) raises:
        var trust = TlsTrust.from_pem_file(String(TLS) + "root_ca.pem")
        var identity = Optional[ClientIdentity]()
        if cert:
            identity = ClientIdentity(
                certs.cert(cert.value()), certs.key(cert.value())
            )
        var tls = _Tls(KernelTcpConnector.new(), trust^, identity)
        self.http = HttpClient[_Tls](config=HttpClientConfig.defaults(), connector=tls^)
        self.rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        self.base = _url(listener)

    def __deinit__(deinit self):
        # The client first: its connections are registered with the
        # runtime's reactor, which must outlive them.
        _ = self.http^
        _ = self.rt^
        _ = self.base^

    def post(mut self, path: String, body: String) raises -> Tuple[Int, String]:
        var headers = HeaderMap()
        headers.append("Content-Type", "application/json")
        var request = build_request_with_body(
            method_post(), Url.parse(self.base + path), headers^, BytesBody.from_str(body)
        )
        ref reactor = self.rt.reactor()
        var response = self.http.send_buffered[_Rt](request^, reactor)
        var text = String(unsafe_from_utf8=Span(response.body.bytes_ref()))
        return (Int(response.status), text^)

    def get(mut self, path: String) raises -> Tuple[Int, String]:
        var request = build_get_request(Url.parse(self.base + path), HeaderMap())
        ref reactor = self.rt.reactor()
        var response = self.http.send_buffered[_Rt](request^, reactor)
        var text = String(unsafe_from_utf8=Span(response.body.bytes_ref()))
        return (Int(response.status), text^)


struct _Idle(Movable):
    """A connection that completed its TLS handshake, presenting a host
    certificate, and sends nothing: the listener holds it idle, waiting for
    a head. komira's HTTPS client closes its connection after each answer,
    so a kept-alive connection is made this way. Dropping it closes it."""

    var rt: _Rt
    var stream: Optional[_Tls.Stream]

    def __init__(out self, certs: _Certs, listener: _Listener, cert: String) raises:
        var trust = TlsTrust.from_pem_file(String(TLS) + "root_ca.pem")
        var identity = Optional[ClientIdentity](
            ClientIdentity(certs.cert(cert), certs.key(cert))
        )
        var tls = _Tls(KernelTcpConnector.new(), trust^, identity)
        tls.set_dial_host(String("localhost"))
        self.rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = self.rt.reactor()
        self.stream = Optional[_Tls.Stream](tls.connect[_Rt](reactor, inet_loopback_be(), listener.port()))

    def write(mut self, text: String) raises:
        """Sends `text` whole, as it is."""
        ref reactor = self.rt.reactor()
        var data = text.as_bytes()
        var sent = 0
        for _ in range(_SPIN_LIMIT):
            if sent == len(data):
                return
            var put = self.stream.value().try_write[_Rt](reactor, data[sent:])
            if put.is_ready():
                sent += Int(put.n_bytes())
            elif put.is_pending():
                cpu_pause()
            else:
                raise Error("the listener closed before it took the bytes")
        raise Error("the listener never took the bytes")

    def answer(mut self) raises -> String:
        """What the listener sends until it closes the connection."""
        ref reactor = self.rt.reactor()
        var got = List[UInt8]()
        var chunk = List[UInt8](length=4096, fill=0)
        for _ in range(_SPIN_LIMIT):
            var read = self.stream.value().try_read[_Rt](reactor, Span(chunk))
            if read.is_ready():
                for i in range(Int(read.n_bytes())):
                    got.append(chunk[i])
            elif read.is_pending():
                cpu_pause()
            else:
                return String(unsafe_from_utf8=Span(got))
        raise Error("the listener never closed the connection")

    def __deinit__(deinit self):
        # The stream first: it is registered with the runtime's reactor,
        # which must outlive it.
        _ = self.stream^
        _ = self.rt^


struct _Calling(Movable):
    """A hello on a thread of its own, behind a pointer the thread shares:
    `dialling` is 1 once the thread began the call, `status` the answer's
    status once it came (0 before)."""

    var caller: _Caller
    var dialling: AtomicI64
    var status: AtomicI64

    def __init__(out self, var caller: _Caller):
        self.caller = caller^
        self.dialling = AtomicI64(Int64(0))
        self.status = AtomicI64(Int64(0))


struct _Dial(ThreadBody):
    """Says hello as `farm-1` over a new connection, and records the answer's
    status."""

    var calling: ArcPointer[_Calling]

    def __init__(out self, calling: ArcPointer[_Calling]):
        self.calling = calling

    def run(mut self) raises:
        self.calling[].dialling.store(Int64(1))
        var answered = self.calling[].caller.post(String(HELLO_PATH), hello("farm-1").encode())
        self.calling[].status.store(Int64(answered[0]))


def _until_dialling(calling: ArcPointer[_Calling]):
    """Yields until the thread of `calling` began its call."""
    for _ in range(_SPIN_LIMIT):
        if calling[].dialling.load() == 1:
            return
        cpu_pause()


def _until_running(drain: Drain, n: Int):
    """Yields until `n` requests hold a place in `drain`: the listener's
    threads take and give back places on their own."""
    for _ in range(_SPIN_LIMIT):
        if drain.running() == n:
            return
        cpu_pause()


def _interval_ms(fx: Fixture) -> UInt64:
    return fx.registry.heartbeat_interval() // 1_000_000


def test_the_mojo_agent_is_registered_and_heard_over_tls() raises:
    """The agent's hello is welcomed (epoch 1, the pool's interval) and its
    heartbeat taken; the registry holds `farm-1` live."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var agent = _agent_of(certs, listener, "farm_1", "farm-1")
    var welcomed = agent.tick()
    assert_false(welcomed.fatal)
    assert_true(welcomed.note.value() == Note.registered(1, _interval_ms(fx)))
    var beat = agent.tick()
    assert_false(beat.fatal)
    assert_equal(beat.after_ms, _interval_ms(fx), "the heartbeat was taken")
    var own = fx.registry.own_host(host("farm-1"))
    assert_true(own.value().host.state == HostState.Live)
    _finish(listener, drain)


def test_no_certificate_is_401_and_a_wrong_method_405() raises:
    """Without a certificate each route is 401 with the exact body; with one,
    a GET of the hello route is 405 with no body."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var bare = _Caller(certs, listener, Optional[String]())
    for path in [HELLO_PATH, HEARTBEAT_PATH, DISPATCH_PATH]:
        var got = bare.post(String(path), hello("farm-1").encode())
        assert_equal(got[0], 401)
        assert_equal(got[1], '{"error":"host-certificate-required"}')
    var certified = _Caller(certs, listener, Optional[String]("farm_1"))
    var wrong = certified.get(String(HELLO_PATH))
    assert_equal(wrong[0], 405)
    assert_equal(wrong[1], "")
    var admitted = certified.post(String(HELLO_PATH), hello("farm-1").encode())
    assert_equal(admitted[0], 200, admitted[1])
    _finish(listener, drain)


def test_a_path_outside_the_agent_routes_is_404_with_a_certificate_and_401_without() raises:
    """Over the wire, as the Rust case
    `the_status_routes_are_on_the_listen_port_only_and_need_no_token` asks of
    the agent port: `/v1/pools` and `/status` are 404 with no body to a host
    with its certificate, and 401 `host-certificate-required` to a client
    with none."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var certified = _Caller(certs, listener, Optional[String]("farm_1"))
    var bare = _Caller(certs, listener, Optional[String]())
    for path in ["/v1/pools", "/status"]:
        var found = certified.get(String(path))
        assert_equal(found[0], 404, String(path))
        assert_equal(found[1], "", String(path))
        var refused = bare.get(String(path))
        assert_equal(refused[0], 401, String(path))
        assert_equal(refused[1], '{"error":"host-certificate-required"}', String(path))
    _finish(listener, drain)


def test_another_hosts_certificate_is_403_and_fatal() raises:
    """`farm-2`'s certificate saying hello as `farm-1` is 403
    `certificate-host-mismatch`, fatal to the agent, and admits no one."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var agent = _agent_of(certs, listener, "farm_2", "farm-1")
    var step = agent.tick()
    assert_true(step.fatal, "a certificate of another host is fatal to the agent")
    var raw = _Caller(certs, listener, Optional[String]("farm_2"))
    var got = raw.post(String(HELLO_PATH), hello("farm-1").encode())
    assert_equal(got[0], 403)
    assert_equal(got[1], '{"error":"certificate-host-mismatch"}')
    assert_false(Bool(fx.registry.own_host(host("farm-1"))))
    assert_false(Bool(fx.registry.own_host(host("farm-2"))))
    _finish(listener, drain)


def _refused(listener: _Listener, cert: String, key: String) raises -> Bool:
    """Whether a hello as `farm-1` over a connection presenting `cert` gets
    no answer at all."""
    var transport = _transport(listener, cert, key)
    try:
        _ = transport.post(String(HELLO_PATH), hello("farm-1").encode())
    except:
        return True
    return False


def test_a_host_certificate_of_the_wrong_shape_is_refused() raises:
    """Each certificate of the wrong shape, though it chains to the host CA,
    gets no answer; so does a client certificate of another CA; and no host
    is admitted. The good certificate is then answered."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    for name in ["authority", "server_too", "no_usage", "two_names", "no_name", "bad_id"]:
        var cert = certs.cert(String(name))
        var key = certs.key(String(name))
        assert_true(_refused(listener, cert, key), String(name))
    assert_true(
        _refused(listener, String(TLS) + "client_cert.pem", String(TLS) + "client_key.pem"),
        "a certificate of another CA",
    )
    assert_false(Bool(fx.registry.own_host(host("farm-1"))))
    assert_false(
        _refused(listener, certs.cert("farm_1"), certs.key("farm_1")),
        "the host certificate is answered",
    )
    _finish(listener, drain)


def test_a_handshake_timeout_of_zero_answers_nothing() raises:
    """A handshake timeout of 0 has passed at the handshake's first wait: a
    client that connects and sends nothing, so that the handshake must
    wait, is sent nothing at all (no TLS alert, no HTTP) and closed, as the
    Rust server drops a connection whose handshake timed out; its place is
    given back."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.handshake_timeout_ms = 0
    var listener = _start_with(certs, fx, drain, limits)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var silent = TcpStream.connect_loopback[NoopSink](reactor, listener.port())
    var got = List[UInt8]()
    var chunk = List[UInt8](length=64, fill=0)
    for _ in range(_SPIN_LIMIT):
        var n = Int(silent.read[NoopSink](reactor, Span(chunk)))
        if n == 0:
            break
        for i in range(n):
            got.append(chunk[i])
    assert_equal(len(got), 0, "nothing is sent, not even a TLS alert")
    _until_running(drain, 0)
    assert_equal(drain.running(), 0, "the closed connection gave its place back")
    _finish(listener, drain)
    # The stream first: it is registered with the runtime's reactor.
    _ = silent^
    _ = rt^


def test_one_request_per_connection_closes_each() raises:
    """With `max_requests` 1 every answer closes its connection, and the
    agent's hello, heartbeat and next heartbeat each go over a new one."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.max_requests = 1
    var listener = _start_with(certs, fx, drain, limits)
    var agent = _agent_of(certs, listener, "farm_1", "farm-1")
    assert_true(agent.tick().note.value() == Note.registered(1, _interval_ms(fx)))
    assert_equal(agent.tick().after_ms, _interval_ms(fx))
    assert_equal(agent.tick().after_ms, _interval_ms(fx))
    _finish(listener, drain)


def test_the_last_request_of_a_kept_alive_connection_closes_it() raises:
    """With `max_requests` 2, two requests on one kept-alive connection, of
    which neither asks to close: the first is answered as it is, the second
    with `Connection: close`, and then the listener closes the connection
    and gives its place back."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.max_requests = 2
    var listener = _start_with(certs, fx, drain, limits)
    var kept = _Idle(certs, listener, "farm_1")
    var get = "GET " + String(HELLO_PATH) + " HTTP/1.1\r\nHost: localhost\r\n\r\n"
    kept.write(get)
    kept.write(get)
    assert_equal(kept.answer(), answer_text(Reply.empty(405), False) + answer_text(Reply.empty(405), True))
    _until_running(drain, 0)
    assert_equal(drain.running(), 0, "the closed connection gave its place back")
    _finish(listener, drain)


def test_a_reload_serves_the_next_connections() raises:
    """After a reload to a certificate of another CA, the agent (trusting the
    first CA) is not answered; after a reload back it is; a reload of a key
    that is not the certificate's raises and changes nothing."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var good = certs.cert("farm_1")
    var good_key = certs.key("farm_1")
    listener.reload(_text(String(TLS) + "other_leaf_cert.pem"), _text(String(TLS) + "other_leaf_key.pem"))
    assert_true(_refused(listener, good, good_key), "the other CA's server certificate is served")
    listener.reload(_text(String(TLS) + "leaf_cert.pem"), _text(String(TLS) + "leaf_key.pem"))
    assert_false(_refused(listener, good, good_key), "the first certificate is served again")
    var failed = False
    try:
        listener.reload(_text(String(TLS) + "leaf_cert.pem"), _text(String(TLS) + "other_leaf_key.pem"))
    except:
        failed = True
    assert_true(failed, "a key that is not the certificate's is refused")
    assert_false(_refused(listener, good, good_key), "and the certificate in place stays")
    _finish(listener, drain)


def test_a_drain_closes_an_idle_connection_and_waits_for_it() raises:
    """A connection that finished its handshake and sent nothing holds its
    place; once the drain began it closes, the drain returns with nothing
    cut, and the stopped listener takes no new connection."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var idle = _Idle(certs, listener, "farm_1")
    _until_running(drain, 1)
    assert_equal(drain.running(), 1, "the idle connection holds its place")
    drain.begin()
    assert_equal(drain.finish(ManualClock(), UInt64.MAX), 0)
    listener.stop()
    assert_true(
        _refused(listener, certs.cert("farm_1"), certs.key("farm_1")),
        "the listening socket is closed once the accept thread ended",
    )
    _ = idle^


def test_a_cut_ends_a_handshake_and_the_drain_waits_for_it() raises:
    """A client that connects and sends nothing holds its place through the
    drain's deadline (a handshake is not idle); the cut ends it, and the
    drain's wait returns only once it gave its place back."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var silent = TcpStream.connect_loopback[NoopSink](reactor, listener.port())
    for _ in range(_SPIN_LIMIT):
        if drain.running() == 1:
            break
        cpu_pause()
    assert_equal(drain.running(), 1, "the silent connection was accepted")
    drain.begin()
    assert_equal(drain.finish(ManualClock(), UInt64(0)), 1, "at the deadline it still runs")
    drain.cut()
    assert_equal(drain.finish(ManualClock(), UInt64.MAX), 0)
    listener.stop()
    # The stream first: it may be registered with the runtime's reactor.
    _ = silent^
    _ = rt^


def test_a_chunked_body_is_answered_411_and_the_connection_closes() raises:
    """A head the parser takes but the listener does not serve, one with a
    chunked body, is answered 411 with `Connection: close` and nothing
    else; the connection then closes and gives its place back."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    var idle = _Idle(certs, listener, "farm_1")
    idle.write(
        "POST " + String(HELLO_PATH) + " HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
    )
    assert_equal(idle.answer(), answer_text(Reply.empty(411), True))
    _until_running(drain, 0)
    assert_equal(drain.running(), 0, "the closed connection gave its place back")
    assert_false(Bool(fx.registry.own_host(host("farm-1"))))
    _finish(listener, drain)


def test_a_body_not_read_within_the_read_timeout_closes_the_connection_unanswered() raises:
    """With `read_timeout_ms` 0, a body shorter than its `Content-Length`
    ends the connection at the first wait for the rest: no answer, no
    hello served, and the place given back."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.read_timeout_ms = 0
    var listener = _start_with(certs, fx, drain, limits)
    var idle = _Idle(certs, listener, "farm_1")
    idle.write("POST " + String(HELLO_PATH) + " HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\n{}")
    assert_equal(idle.answer(), "")
    _until_running(drain, 0)
    assert_equal(drain.running(), 0, "the closed connection gave its place back")
    assert_false(Bool(fx.registry.own_host(host("farm-1"))))
    _finish(listener, drain)


def test_limits_too_long_for_the_clock_end_at_its_last_instant() raises:
    """Every timeout at its largest: a deadline the clock cannot reach is
    its last instant, not a sum that wraps round to the past, so the
    hello is served."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.handshake_timeout_ms = UInt64.MAX
    limits.header_timeout_ms = UInt64.MAX
    limits.read_timeout_ms = UInt64.MAX
    limits.write_timeout_ms = UInt64.MAX
    var listener = _start_with(certs, fx, drain, limits)
    var caller = _Caller(certs, listener, Optional[String]("farm_1"))
    var answered = caller.post(String(HELLO_PATH), hello("farm-1").encode())
    assert_equal(answered[0], 200, answered[1])
    _finish(listener, drain)


def test_the_first_connection_after_the_drain_began_closes_the_listener() raises:
    """Once the drain began, the next connection gets no place and no
    answer, the listening socket closes, and the connection after it is
    refused as well."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var listener = _start(certs, fx, drain)
    drain.begin()
    var cert = certs.cert("farm_1")
    var key = certs.key("farm_1")
    assert_true(_refused(listener, cert, key), "the connection the drain refused gets no answer")
    assert_true(_refused(listener, cert, key), "the listening socket closed")
    assert_equal(drain.running(), 0)
    assert_false(Bool(fx.registry.own_host(host("farm-1"))))
    listener.stop()


def test_a_connection_past_the_limit_waits_for_a_place() raises:
    """With `max_connections` 1, an open connection takes the only place; a
    second, dialled while it is open, is not admitted and not answered; once
    the first closes and gives its place back, the second is served."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.max_connections = 1
    var listener = _start_with(certs, fx, drain, limits)
    var first = _Idle(certs, listener, "farm_1")
    _until_running(drain, 1)
    assert_equal(drain.running(), 1, "the open connection holds the only place")
    var calling = ArcPointer(_Calling(_Caller(certs, listener, Optional[String]("farm_1"))))
    var thread = NamedThread[_Dial]("js-test-dial", _Dial(calling))
    _until_dialling(calling)
    assert_equal(calling[].dialling.load(), Int64(1), "the second connection is being dialled")
    assert_equal(drain.running(), 1, "the second connection is not admitted while the first is open")
    assert_equal(calling[].status.load(), Int64(0), "nor answered")
    _ = first^
    _ = thread.join()
    assert_equal(calling[].status.load(), Int64(200), "the second is served once the first closed")
    _finish(listener, drain)


def test_a_stop_while_every_place_is_taken_ends_the_accept_thread() raises:
    """With `max_connections` 1 and the only place taken, the accept thread
    waits for a place to be given back; `stop` ends that wait and returns
    with the connection still open, and the listening socket is closed."""
    var certs = _Certs.issue()
    var fx = fixture(4)
    var drain = Drain()
    var limits = Limits.default()
    limits.max_connections = 1
    var listener = _start_with(certs, fx, drain, limits)
    var first = _Idle(certs, listener, "farm_1")
    _until_running(drain, 1)
    assert_equal(drain.running(), 1, "the open connection holds the only place")
    listener.stop()
    assert_equal(drain.running(), 1, "the open connection runs on")
    assert_true(
        _refused(listener, certs.cert("farm_1"), certs.key("farm_1")),
        "the listening socket is closed",
    )
    _ = first^
    _until_running(drain, 0)
    assert_equal(drain.running(), 0, "the closed connection gave its place back")


struct _OwnRoutes(Routes):
    """Routes of the test's own: `GET /healthz` is 200 `ok` to anyone; any
    other path answers the certificate's host (`none` without one), the path
    and the query string it was handed."""

    def __init__(out self):
        pass

    def serve(self, request: Request, host: Optional[HostId]) -> Reply:
        if request.method == "GET" and request.path == "/healthz":
            return Reply(200, String(), String("ok"))
        if request.path == "/authorization":
            return Reply(200, String(), "[" + request.authorization + "]")
        var who = String("none")
        if host:
            who = String(host.value().as_str())
        return Reply(200, String(), who + " " + request.path + " ?" + request.query)


def test_a_listener_without_a_client_ca_hands_the_routes_the_authorization_header() raises:
    """A listener started with no client CA asks for no certificate: a client
    without one is served, and the routes are handed the request's
    `Authorization` value (empty when it sends none)."""
    var drain = Drain()
    var listener = AgentListener[_OwnRoutes, ManualClock].start(
        _OwnRoutes(),
        drain,
        Limits.default(),
        ManualClock(),
        inet_loopback_be(),
        UInt16(0),
        _text(String(TLS) + "leaf_cert.pem"),
        _text(String(TLS) + "leaf_key.pem"),
        None,
    )
    var url = "https://localhost:" + String(listener.port()) + "/authorization"
    var tls = _Tls(KernelTcpConnector.new(), TlsTrust.from_pem_file(String(TLS) + "root_ca.pem"), Optional[ClientIdentity]())
    var client = HttpClient[_Tls](config=HttpClientConfig.defaults(), connector=tls^)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var headers = HeaderMap()
    headers.append(String("Authorization"), String("Bearer t0k"))
    var given = client.send_buffered[_Rt](build_get_request(Url.parse(url), headers^), reactor)
    assert_equal(String(unsafe_from_utf8=Span(given.body.bytes_ref())), "[Bearer t0k]")
    var none = client.send_buffered[_Rt](build_get_request(Url.parse(url), HeaderMap()), reactor)
    assert_equal(String(unsafe_from_utf8=Span(none.body.bytes_ref())), "[]")
    _ = client^
    _ = rt^
    _finish(listener, drain)


def test_a_listener_serves_any_routes_with_the_certificates_host_and_the_query() raises:
    """Routes that are not the agent's are served over the same TLS listener:
    `/healthz` is 200 `ok` with no certificate, and another path is handed the
    host the certificate names (`farm-1`, none without one) and the query
    string, with the path holding nothing of it."""
    var certs = _Certs.issue()
    var drain = Drain()
    var listener = AgentListener[_OwnRoutes, ManualClock].start(
        _OwnRoutes(),
        drain,
        Limits.default(),
        ManualClock(),
        inet_loopback_be(),
        UInt16(0),
        _text(String(TLS) + "leaf_cert.pem"),
        _text(String(TLS) + "leaf_key.pem"),
        certs.ca(),
    )
    var base = "https://localhost:" + String(listener.port())
    var trust = TlsTrust.from_pem_file(String(TLS) + "root_ca.pem")
    var bare_tls = _Tls(KernelTcpConnector.new(), trust^, Optional[ClientIdentity]())
    var bare = HttpClient[_Tls](config=HttpClientConfig.defaults(), connector=bare_tls^)
    var certified_tls = _Tls(
        KernelTcpConnector.new(),
        TlsTrust.from_pem_file(String(TLS) + "root_ca.pem"),
        Optional[ClientIdentity](ClientIdentity(certs.cert("farm_1"), certs.key("farm_1"))),
    )
    var certified = HttpClient[_Tls](config=HttpClientConfig.defaults(), connector=certified_tls^)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var health = bare.send_buffered[_Rt](build_get_request(Url.parse(base + "/healthz"), HeaderMap()), reactor)
    assert_equal(Int(health.status), 200)
    assert_equal(String(unsafe_from_utf8=Span(health.body.bytes_ref())), "ok")
    var without = bare.send_buffered[_Rt](build_get_request(Url.parse(base + "/who?a=1&b=2"), HeaderMap()), reactor)
    assert_equal(String(unsafe_from_utf8=Span(without.body.bytes_ref())), "none /who ?a=1&b=2")
    var named = certified.send_buffered[_Rt](build_get_request(Url.parse(base + "/who?a=1&b=2"), HeaderMap()), reactor)
    assert_equal(String(unsafe_from_utf8=Span(named.body.bytes_ref())), "farm-1 /who ?a=1&b=2")
    var plain = certified.send_buffered[_Rt](build_get_request(Url.parse(base + "/who"), HeaderMap()), reactor)
    assert_equal(String(unsafe_from_utf8=Span(plain.body.bytes_ref())), "farm-1 /who ?")
    _ = bare^
    _ = certified^
    _ = rt^
    _finish(listener, drain)


def _head(text: String) -> HeadersParseOutcome:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    return parse_request_head(Span(bytes), ParseLimits.defaults())


def test_a_head_the_listener_does_not_serve() raises:
    """A head the parser refuses is answered with its status, a chunked body
    411; a head the listener serves has no refusal."""
    assert_equal(head_refusal(_head("GARBAGE\r\n\r\n")).value().status, 400)
    var chunked = _head("POST /v1/agent/hello HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
    assert_equal(head_refusal(chunked).value().status, 411)
    assert_false(Bool(head_refusal(_head("POST /v1/agent/hello HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n"))))


def test_the_answer_text() raises:
    """An answer with a body names its type (JSON, unless its headers name
    one) and length; a 405 says what it allows, unless its headers already do
    (first or after another); a closing one says so; an unknown method is
    named `OTHER`."""
    var json = answer_text(Reply(200, "Pragma: no-cache\r\n", "{}"), False)
    assert_equal(
        json,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nPragma: no-cache\r\n\r\n{}",
    )
    assert_equal(
        answer_text(Reply.empty(405), True),
        "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: POST\r\nConnection: close\r\n\r\n",
    )
    assert_equal(
        answer_text(Reply(200, "Content-Type: text/plain\r\n", "ok"), False),
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Type: text/plain\r\n\r\nok",
    )
    assert_equal(
        answer_text(Reply(405, "Allow: GET\r\n", String()), False),
        "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: GET\r\n\r\n",
    )
    assert_equal(
        answer_text(Reply(405, "Pragma: no-cache\r\nAllow: GET\r\n", String()), False),
        "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nPragma: no-cache\r\nAllow: GET\r\n\r\n",
    )
    var reasons: List[Int] = [400, 401, 403, 404, 409, 411, 413, 414, 429, 431, 501, 503, 505, 599]
    var texts: List[String] = [
        "Bad Request",
        "Unauthorized",
        "Forbidden",
        "Not Found",
        "Conflict",
        "Length Required",
        "Payload Too Large",
        "URI Too Long",
        "Too Many Requests",
        "Request Header Fields Too Large",
        "Not Implemented",
        "Service Unavailable",
        "HTTP Version Not Supported",
        "Error",
    ]
    for i in range(len(reasons)):
        var line = answer_text(Reply.empty(reasons[i]), False)
        assert_true(line.startswith("HTTP/1.1 " + String(reasons[i]) + " " + texts[i] + "\r\n"), line)
    assert_equal(method_name(HttpMethod.post()), "POST")
    assert_equal(method_name(HttpMethod.get()), "GET")
    assert_equal(method_name(HttpMethod.put()), "OTHER")


def main() raises:
    test_the_mojo_agent_is_registered_and_heard_over_tls()
    test_no_certificate_is_401_and_a_wrong_method_405()
    test_a_path_outside_the_agent_routes_is_404_with_a_certificate_and_401_without()
    test_another_hosts_certificate_is_403_and_fatal()
    test_a_host_certificate_of_the_wrong_shape_is_refused()
    test_a_handshake_timeout_of_zero_answers_nothing()
    test_one_request_per_connection_closes_each()
    test_the_last_request_of_a_kept_alive_connection_closes_it()
    test_a_reload_serves_the_next_connections()
    test_a_drain_closes_an_idle_connection_and_waits_for_it()
    test_a_cut_ends_a_handshake_and_the_drain_waits_for_it()
    test_a_connection_past_the_limit_waits_for_a_place()
    test_a_stop_while_every_place_is_taken_ends_the_accept_thread()
    test_a_chunked_body_is_answered_411_and_the_connection_closes()
    test_a_body_not_read_within_the_read_timeout_closes_the_connection_unanswered()
    test_limits_too_long_for_the_clock_end_at_its_last_instant()
    test_the_first_connection_after_the_drain_began_closes_the_listener()
    test_a_listener_serves_any_routes_with_the_certificates_host_and_the_query()
    test_a_listener_without_a_client_ca_hands_the_routes_the_authorization_header()
    test_a_head_the_listener_does_not_serve()
    test_the_answer_text()
    print("test_listener: PASS")
