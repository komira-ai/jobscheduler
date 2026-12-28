# =============================================================================
# test_health_route.mojo: the route the agent answers `GET /healthz` and
# `GET /version` on (js_agent_core.health: `HealthRoute`, `respond`,
# `request_line`, `answer`), on the loopback.
#
# Ports crates/js-agent/src/health_tests.rs
# (`the_request_line_ends_at_the_first_newline_in_one_read_or_several`,
# `a_request_line_that_does_not_end_is_empty_and_the_read_is_bounded`,
# `the_route_answers_the_verdict_on_get_healthz_and_404_to_anything_else`,
# `the_route_answers_get_version_with_the_version_and_the_start`,
# `the_route_serves_the_verdict_over_a_loopback_socket_and_is_not_held_by_bad_
# requests`, `a_route_is_bound_to_a_loopback_address_only`) and the address
# cases of crates/js-agent/tests/agent/health_flag.rs
# (`an_address_that_is_not_loopback_or_is_taken_or_is_no_address_ends_the_
# agent`); the run of the whole agent with `--health-listen` is the agent's
# own test (the agent's main is not in this package). It is the design's
# required test "the health route answers on loopback only".
#
# The sockets are 127.0.0.1 at a port the kernel picks. Most cases step the
# route on the test's own thread (`serve_one` takes one connection that is
# already waiting): the client connects, sends and half-closes first, so the
# loopback holds the whole request and nothing waits on a time. One case runs
# `serve` on an I/O lane thread, as standin.mojo runs its server, and ends it
# with the stop flag. No wait is on a clock: every wait is a count of tries.
#
# Catches: a route that listens on the network (0.0.0.0, `::`, a documentation
# range), a bind error that does not say which flag it is about, an address
# that is not an address taken for one, a route that hangs on a client that
# does not finish, one that serves a stale verdict, one that answers `404`
# to `/version` over a socket, a body whose length is not the body's, a
# request line read past its cap, a path matched by its prefix, and a serve
# loop that does not end when it is told to.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_io import try_io_connect, try_io_read, try_io_write
from async_rt.reactor.socket_setup import (
    close_fd,
    inet_loopback_be,
    shutdown_write,
    sockaddr_in_bytes,
    socket_tcp_nonblocking,
    wait_readable,
)
from async_rt.runtime.io_lane import IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener

from js_wire import Taint

from js_agent_core.health import (
    DRAIN_CAP,
    NO_SESSION,
    OWN_TAINT,
    PATH,
    READ_LIMIT_MS,
    REQUEST_CAP,
    VERSION_PATH,
    Health,
    HealthRoute,
    RequestSource,
    StopFlag,
    answer,
    request_line,
    respond,
)
from js_agent_core.running import Running

comptime _SPINS: Int = 4000
"""The most tries of a wait of the client: each is a poll of at most 10 ms, so
a route that never answers fails the test instead of hanging it."""

comptime PLACEABLE_ANSWER = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 10\r\nConnection: close\r\n\r\nplaceable\n"
comptime VERSION_ANSWER = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 33\r\nConnection: close\r\n\r\nversion 1.2.3\nstarted 1800000000\n"
comptime MISSING_ANSWER = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 10\r\nConnection: close\r\n\r\nnot found\n"
comptime SERVER_RESIDUE = "the lease server holds a taint on this host (reason residue, check daemonised-child, run run-1)"
comptime REFUSAL_TAIL = ": the route has no authentication and is for the host's own supervisor"


def _running() -> Running:
    """The program the tests' routes say they are: a fixed version that
    started at a fixed time."""
    return Running(String("1.2.3"), Optional[UInt64](UInt64(1_800_000_000)))


def _residue() -> Taint:
    return Taint(
        String("residue"),
        Optional[String](String("run-1")),
        Optional[String](String("daemonised-child")),
    )


def _admitted() -> Health:
    var health = Health()
    health.admitted(True)
    _ = health.take_lines()
    return health^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _bound() raises -> HealthRoute:
    """A route on a free loopback port that says `_running()`, whose waits
    for a silent client are short."""
    var route = HealthRoute.bind("127.0.0.1:0", _running())
    route.set_read_limit_ms(20)
    return route^


def _refusal(addr: String) -> String:
    """The text bind refuses `addr` with; `bound` when it binds."""
    try:
        _ = HealthRoute.bind(addr, _running())
    except e:
        return e.message.copy()
    return String("bound")


# ---- the request line, from a scripted source ---------------------------------


struct _Chunks(RequestSource, Movable):
    """A source that gives its chunks in turn (at most as many bytes as asked,
    the rest kept for the next call), a failure where a chunk is `None`, and
    the end of input after them."""

    var parts: List[Optional[List[UInt8]]]
    var next_part: Int
    var asked: List[Int]

    def __init__(out self, var parts: List[Optional[List[UInt8]]]):
        self.parts = parts^
        self.next_part = 0
        self.asked = List[Int]()

    def read_some(mut self, room: Int) -> Optional[List[UInt8]]:
        self.asked.append(room)
        if self.next_part >= len(self.parts):
            return None
        var part = self.parts[self.next_part].copy()
        if not part:
            self.next_part += 1
            return None
        var bytes = part.take()
        if len(bytes) > room:
            var head = List[UInt8]()
            head.extend(Span(bytes)[0:room])
            var rest = List[UInt8]()
            rest.extend(Span(bytes)[room : len(bytes)])
            self.parts[self.next_part] = Optional[List[UInt8]](rest^)
            return Optional[List[UInt8]](head^)
        self.next_part += 1
        return Optional[List[UInt8]](bytes^)

    def left(self) -> Int:
        return len(self.parts) - self.next_part


def _chunks(texts: List[String]) -> _Chunks:
    var parts = List[Optional[List[UInt8]]]()
    for text in texts:
        parts.append(Optional[List[UInt8]](_bytes(text)))
    return _Chunks(parts^)


def test_the_request_line_ends_at_the_first_newline_in_one_read_or_several() raises:
    """The request line is what comes before the first newline, whether it
    arrives in one read or in several, and nothing after it is read.

    Catches: a read that waits for the whole request, or takes only the first
    chunk, or goes on past the line."""
    var one = _chunks(["GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n"])
    assert_equal(_text(request_line(one)), "GET /healthz HTTP/1.1\r")
    var split = _chunks(["GET /hea", "lthz HT", "TP/1.1\r\n", "more"])
    assert_equal(_text(request_line(split)), "GET /healthz HTTP/1.1\r")
    assert_equal(split.left(), 1, "the read went on past the line")


def test_a_request_line_that_does_not_end_is_empty_and_the_read_is_bounded() raises:
    """A line that never ends gives an empty request, whichever way it stops:
    the client closes, a read fails, or the cap is reached with the client
    still sending (and the read stops at the cap, leaving what comes after
    it). No read asks for more than the cap leaves room for.

    Catches: an unbounded read and a half line taken for a request."""
    var closed = _chunks(["GET /healthz"])
    assert_equal(len(request_line(closed)), 0)

    var failing = List[Optional[List[UInt8]]]()
    failing.append(Optional[List[UInt8]](_bytes("GET /heal")))
    failing.append(None)
    failing.append(Optional[List[UInt8]](_bytes("thz HTTP/1.1\r\n")))
    var failed = _Chunks(failing^)
    assert_equal(len(request_line(failed)), 0)
    assert_equal(failed.left(), 1, "the read went on after the failure")

    var endless_parts = List[Optional[List[UInt8]]]()
    var long = List[UInt8]()
    for _ in range(REQUEST_CAP):
        long.append(UInt8(ord("a")))
    endless_parts.append(Optional[List[UInt8]](long^))
    endless_parts.append(Optional[List[UInt8]](_bytes("\n")))
    var endless = _Chunks(endless_parts^)
    assert_equal(len(request_line(endless)), 0)
    assert_equal(endless.left(), 1, "the read went on past the cap")
    for room in endless.asked:
        assert_true(room >= 1 and room <= REQUEST_CAP, "a read asked for " + String(room))


def test_a_line_of_exactly_the_cap_with_its_newline_in_the_last_byte_is_a_request() raises:
    """A request line of the cap's length whose last byte is the newline is
    judged; one byte more is not read.

    Catches: a cap that is off by one on the line's end."""
    var line = String()
    for _ in range(REQUEST_CAP - 1):
        line += "a"
    var fits = _chunks([line + "\n"])
    assert_equal(len(request_line(fits)), REQUEST_CAP - 1)
    var over = _chunks([line + "a" + "\n"])
    assert_equal(len(request_line(over)), 0)


# ---- the answers, without a socket --------------------------------------------


def test_the_route_answers_the_verdict_on_get_healthz_and_404_to_anything_else() raises:
    """The whole of the answers: `200` and `placeable` for a placeable host,
    `503` and the reason for one that is not, and `404` for every other
    request line, including a method other than `GET`, another path, a line
    with one word, an empty line and bytes that are not text.

    Catches: a status that does not follow the verdict, a body without its
    newline or a length that is not the body's."""
    var health = _admitted()
    assert_equal(respond(health, _running(), _bytes("GET /healthz HTTP/1.1\r")), PLACEABLE_ANSWER)
    health.own_taint(True, None)
    var body = "not placeable: " + String(OWN_TAINT) + "\n"
    var refused = (
        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: "
        + String(body.byte_length())
        + "\r\nConnection: close\r\n\r\n"
        + body
    )
    assert_equal(respond(health, _running(), _bytes("GET /healthz HTTP/1.0")), refused)
    var lines: List[List[UInt8]] = []
    lines.append(_bytes("GET /other HTTP/1.1\r"))
    lines.append(_bytes("POST /healthz HTTP/1.1\r"))
    lines.append(_bytes("GET"))
    lines.append(_bytes(""))
    lines.append(_bytes("GET /healthz/ HTTP/1.1"))
    lines.append(_bytes("GET /healthzz HTTP/1.1"))
    var odd = List[UInt8]()
    odd.append(UInt8(0xFF))
    odd.append(UInt8(0xFE))
    odd.extend(_bytes(" /healthz"))
    lines.append(odd^)
    for line in lines:
        assert_equal(respond(health, _running(), line), MISSING_ANSWER, _text(line))


def test_a_request_line_may_be_spaced_loosely() raises:
    """The method and the path are the first two words of the line, split on
    any white space, so extra spaces and a tab do not change the answer.

    Catches: a split on one space only."""
    var health = _admitted()
    assert_equal(respond(health, _running(), _bytes("GET   /healthz   HTTP/1.1")), PLACEABLE_ANSWER)
    assert_equal(respond(health, _running(), _bytes("GET\t/healthz")), PLACEABLE_ANSWER)
    assert_equal(respond(health, _running(), _bytes("  GET /healthz")), PLACEABLE_ANSWER)


def test_the_route_answers_get_version_with_the_version_and_the_start() raises:
    """`GET /version` answers `200` with the version and the start in whole
    seconds, the same whatever the verdict, and `started unknown` for a
    program whose start is not known; `POST /version`, `GET /version/x` and
    `GET /versions` are `404`.

    Catches: a route that answers `404` to `/version`, a body that follows the
    verdict, a missing start said as 0, and a path matched by its prefix."""
    var health = _admitted()
    var get = _bytes("GET /version HTTP/1.1\r")
    assert_equal(respond(health, _running(), get), VERSION_ANSWER)
    health.own_taint(True, None)
    assert_equal(respond(health, _running(), get), VERSION_ANSWER)
    var unknown = Running(String("1.2.3"), None)
    var body = "version 1.2.3\nstarted unknown\n"
    var said = (
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: "
        + String(body.byte_length())
        + "\r\nConnection: close\r\n\r\n"
        + body
    )
    assert_equal(respond(health, unknown, get), said)
    var others: List[String] = ["POST /version HTTP/1.1\r", "GET /version/x HTTP/1.1\r", "GET /versions HTTP/1.1\r"]
    for line in others:
        var got = respond(health, _running(), _bytes(line))
        assert_true(got.startswith("HTTP/1.1 404 Not Found\r\n"), line)


def test_an_answer_names_the_length_of_its_body_in_bytes() raises:
    """The `Content-Length` of an answer is the byte length of the body, a
    multi-byte character counted by its bytes.

    Catches: a length counted in characters."""
    assert_equal(
        answer(200, "OK", "café\n"),
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 6\r\nConnection: close\r\n\r\ncafé\n",
    )
    assert_equal(String(PATH), "/healthz")
    assert_equal(String(VERSION_PATH), "/version")
    assert_equal(REQUEST_CAP, 1024)
    assert_equal(READ_LIMIT_MS, 2000)
    assert_equal(DRAIN_CAP, 64 * 1024)


# ---- the address --------------------------------------------------------------


def test_a_route_is_bound_to_a_loopback_address_only() raises:
    """The health route answers on loopback only: `0.0.0.0`, `::` and an
    address of a documentation range are refused with the exact text, which
    names the flag and the address; a loopback address with port 0 takes a
    free port, which the route names, and which is on the loopback.

    Catches: a route that listens on the network."""
    assert_equal(
        _refusal("0.0.0.0:0"),
        "--health-listen: 0.0.0.0:0 is not a loopback address" + String(REFUSAL_TAIL),
    )
    assert_equal(
        _refusal("[::]:0"),
        "--health-listen: [::]:0 is not a loopback address" + String(REFUSAL_TAIL),
    )
    assert_equal(
        _refusal("192.0.2.1:7311"),
        "--health-listen: 192.0.2.1:7311 is not a loopback address" + String(REFUSAL_TAIL),
    )
    assert_equal(
        _refusal("128.0.0.1:80"),
        "--health-listen: 128.0.0.1:80 is not a loopback address" + String(REFUSAL_TAIL),
    )
    var route = HealthRoute.bind("127.0.0.1:0", _running())
    assert_true(route.port() != UInt16(0))
    assert_equal(route.addr(), "127.0.0.1:" + String(Int(route.port())))
    assert_true(route.addr().startswith("127."))


def test_the_whole_loopback_block_is_loopback() raises:
    """Another address of 127.0.0.0/8 is a loopback address and is bound.

    Catches: a loopback check that takes 127.0.0.1 only."""
    var route = HealthRoute.bind("127.0.0.2:0", _running())
    assert_true(route.addr().startswith("127.0.0.2:"))


def test_a_taken_address_is_refused_naming_the_flag_and_the_address() raises:
    """An address that is taken is refused with `--health-listen: cannot
    listen on <addr>: <why>`.

    Catches: a bind error that does not say which flag it is about."""
    var taken = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var busy = "127.0.0.1:" + String(Int(taken.local_port()))
    var said = _refusal(busy)
    assert_true(said.startswith("--health-listen: cannot listen on " + busy + ": "), said)
    _ = taken^


def test_a_text_that_is_not_an_address_is_refused_naming_the_flag() raises:
    """A text that is not `ip:port` is refused with `--health-listen: <text>
    is not a socket address (ip:port)`.

    Catches: an address taken for what it is not, and a refusal that does not
    name the flag."""
    var texts: List[String] = [
        "not-an-address",
        "127.0.0.1",
        "127.0.0.1:",
        "127.0.0.1:70000",
        "127.0.0.1:x",
        "256.0.0.1:80",
        "1.2.3:80",
        "127.00.0.1:80",
        "127.0.0.01:80",
        ":80",
        "",
    ]
    for text in texts:
        assert_equal(
            _refusal(text),
            "--health-listen: " + text + " is not a socket address (ip:port)",
        )


# ---- a client of the loopback -------------------------------------------------


struct _Client(Movable):
    """A client socket of the loopback: it connects to a port, sends what it
    is given, closes its sending side when asked and reads what the route
    answers up to the end of the stream."""

    var fd: Int32

    def __init__(out self, fd: Int32):
        self.fd = fd

    def __deinit__(deinit self):
        close_fd(self.fd)

    @staticmethod
    def connect(port: UInt16) raises -> _Client:
        var fd = socket_tcp_nonblocking()
        var addr = sockaddr_in_bytes(inet_loopback_be(), port)
        var r = try_io_connect(fd, Span[UInt8](addr))
        if r.is_error():
            close_fd(fd)
            raise Error("client: connect failed, errno " + String(r.value()))
        return _Client(fd)

    def send(mut self, data: List[UInt8]) raises:
        var view = Span(data)
        var sent = 0
        for _ in range(_SPINS * 100):
            if sent == len(data):
                return
            var r = try_io_write(self.fd, view[sent : len(data)])
            if r.is_ready():
                sent += Int(r.value())
            elif r.is_error():
                raise Error("client: send failed, errno " + String(r.value()))
        raise Error("client: the request was never sent")

    def finish_sending(mut self) raises:
        shutdown_write(self.fd)

    def read_all(mut self) raises -> String:
        var out = List[UInt8]()
        var buf = List[UInt8](length=4096, fill=UInt8(0))
        for _ in range(_SPINS):
            var r = try_io_read(self.fd, Span(buf))
            if r.is_ready():
                var n = Int(r.value())
                if n == 0:
                    return _text(out)
                out.extend(Span(buf)[0:n])
            elif r.is_would_block():
                _ = wait_readable(self.fd, Int32(-1), 10)
            else:
                raise Error("client: read failed, errno " + String(r.value()))
        raise Error("client: the answer never ended")


def _ask(mut route: HealthRoute, health: Health, request: List[UInt8], close: Bool) raises -> String:
    """Sends `request` to `route`, closes the sending side when `close`, has
    the route answer the one connection and returns all it answered."""
    var client = _Client.connect(route.port())
    client.send(request)
    if close:
        client.finish_sending()
    assert_true(route.serve_one(health), "the route found no connection")
    return client.read_all()


def test_the_route_serves_the_verdict_over_a_loopback_socket_and_is_not_held_by_bad_requests() raises:
    """The status line and body follow the health state as it changes, `404`
    for another path, and the route goes on answering after a request that was
    malformed, one that stopped before its line ended and one that filled the
    cap with no line end (each answered, not waited on); `GET /version` is
    answered with the version and start the route was bound with.

    Catches: a route that hangs on a client that does not finish, one that
    serves a stale verdict, and one that answers `404` to `/version` over a
    socket."""
    var health = _admitted()
    var route = _bound()
    var first = _ask(route, health, _bytes("GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n"), False)
    assert_equal(first, PLACEABLE_ANSWER)
    var other = _ask(route, health, _bytes("GET /metrics HTTP/1.1\r\n\r\n"), False)
    var garbage_bytes = List[UInt8]()
    garbage_bytes.append(UInt8(0))
    garbage_bytes.append(UInt8(1))
    garbage_bytes.append(UInt8(2))
    garbage_bytes.extend(_bytes("\r\n"))
    var garbage = _ask(route, health, garbage_bytes, False)
    var short = _ask(route, health, _bytes("GET /healthz"), True)
    var full_bytes = List[UInt8]()
    for _ in range(REQUEST_CAP):
        full_bytes.append(UInt8(ord("a")))
    var full = _ask(route, health, full_bytes, False)
    for text in [other, garbage, short, full]:
        assert_true(text.startswith("HTTP/1.1 404 Not Found\r\n"), text)
        assert_true(text.endswith("\r\n\r\nnot found\n"), text)
    health.server_taint(_residue())
    var second = _ask(route, health, _bytes("GET /healthz HTTP/1.0\r\n\r\n"), False)
    assert_true(second.startswith("HTTP/1.1 503 Service Unavailable\r\n"), second)
    assert_true(second.endswith("\r\n\r\nnot placeable: " + String(SERVER_RESIDUE) + "\n"), second)
    health.server_taint(None)
    var last = _ask(route, health, _bytes("GET /healthz HTTP/1.0\r\n\r\n"), False)
    assert_equal(last, PLACEABLE_ANSWER)
    var version = _ask(route, health, _bytes("GET /version HTTP/1.1\r\n\r\n"), False)
    assert_equal(version, VERSION_ANSWER)


def test_a_client_that_says_nothing_is_answered_404_when_the_read_limit_is_over() raises:
    """A client that connects and sends nothing, and does not close, is
    answered `404` once the read limit is over, and the route is free for the
    next one. The limit is the route's setting, here 20 ms; the answer is the
    same whatever the limit.

    Catches: a route that waits for a silent client for ever."""
    var health = _admitted()
    var route = _bound()
    var silent = _Client.connect(route.port())
    assert_true(route.serve_one(health))
    assert_equal(silent.read_all(), MISSING_ANSWER)
    var next = _ask(route, health, _bytes("GET /healthz HTTP/1.1\r\n\r\n"), False)
    assert_equal(next, PLACEABLE_ANSWER)


def test_the_rest_of_a_long_request_is_read_and_dropped_after_the_answer() raises:
    """A request far longer than the cap is answered `404` once and its rest
    is read and dropped until the client closes, so that the close does not
    reset the connection under the answer.

    Catches: an answer lost to a reset, and a rest of the request left to be
    taken for the next request."""
    var health = _admitted()
    var route = _bound()
    var long = List[UInt8]()
    for _ in range(3000):
        long.append(UInt8(ord("b")))
    assert_equal(_ask(route, health, long, True), MISSING_ANSWER)
    assert_equal(_ask(route, health, _bytes("GET /healthz HTTP/1.1\r\n\r\n"), True), PLACEABLE_ANSWER)


def test_no_connection_waiting_is_not_an_error() raises:
    """With no connection waiting, `serve_one` answers nothing and says so.

    Catches: a step that blocks or raises when nobody has connected."""
    var health = _admitted()
    var route = _bound()
    assert_false(route.serve_one(health))


def test_a_wake_is_a_connection_that_closes_at_once_and_is_survived() raises:
    """`wake` makes a connection that is closed at once; the route takes it
    as an empty request, tries to answer it and goes on, whether or not the
    write finds the client gone.

    Catches: a route that raises on a client that left, which would end the
    serve loop."""
    var health = _admitted()
    var route = _bound()
    route.wake()
    assert_true(route.serve_one(health))
    assert_equal(_ask(route, health, _bytes("GET /healthz HTTP/1.1\r\n\r\n"), True), PLACEABLE_ANSWER)


def test_serve_ends_at_once_when_the_stop_flag_is_set_and_leaves_the_connection() raises:
    """`serve` with the stop flag already set returns without taking a
    connection: the one waiting is still there for `serve_one`.

    Catches: a serve loop that does not look at its stop flag first, and one
    that answers a connection after it was told to stop."""
    var health = _admitted()
    var route = _bound()
    var stop = StopFlag()
    assert_false(stop.requested())
    stop.request()
    assert_true(stop.requested())
    var client = _Client.connect(route.port())
    client.send(_bytes("GET /healthz HTTP/1.1\r\n\r\n"))
    client.finish_sending()
    route.serve(health, stop)
    assert_true(route.serve_one(health), "serve took the connection")
    assert_equal(client.read_all(), PLACEABLE_ANSWER)


def test_a_stop_flag_copy_shares_the_flag() raises:
    """A copy of a stop flag is the same flag.

    Catches: a copy that holds a flag of its own, which the thread running
    `serve` would never see set."""
    var stop = StopFlag()
    var other = stop.copy()
    other.request()
    assert_true(stop.requested())


# ---- serve, on a thread -------------------------------------------------------


def _noop_sink() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


struct _Serving(IoWork):
    """`serve` of a route on an I/O lane thread."""

    var route: HealthRoute
    var health: Health
    var stop: StopFlag

    def __init__(out self, var route: HealthRoute, var health: Health, var stop: StopFlag):
        self.route = route^
        self.health = health^
        self.stop = stop^

    def run(mut self) raises:
        self.route.serve(self.health, self.stop)


def test_serve_answers_on_a_thread_from_the_state_the_session_feeds_and_stops_on_its_flag() raises:
    """`serve` answers connections one at a time on another thread from the
    health state the test's thread changes between requests (the route reads
    what the session writes), and ends when the stop flag is set.

    Catches: a route whose thread reads a copy of the state, one that serves
    a stale verdict, and a serve loop that never ends."""
    var health = Health()
    var stop = StopFlag()
    var route = HealthRoute.bind("127.0.0.1:0", _running())
    var port = route.port()
    var lane = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    lane.attach_workers(1, _noop_sink, BACKEND_MOCK)
    lane.attach_io_workers(1, _noop_sink, BACKEND_MOCK)
    lane.start()
    var submission = submit_blocking(lane.dispatcher(), _Serving(route^, health.copy(), stop.copy()))
    var ticket = submission.take_ticket()
    var seen = List[String]()
    var failure = String()
    try:
        for i in range(3):
            if i == 1:
                health.admitted(True)
            if i == 2:
                health.own_taint(True, None)
            var client = _Client.connect(port)
            client.send(_bytes("GET /healthz HTTP/1.1\r\n\r\n"))
            client.finish_sending()
            seen.append(client.read_all())
    except e:
        failure = String(e)
    stop.request()
    _ = ticket^.wait()
    lane.shutdown()
    assert_equal(failure, "")
    assert_equal(len(seen), 3)
    assert_true(seen[0].endswith("\r\n\r\nnot placeable: " + String(NO_SESSION) + "\n"), seen[0])
    assert_equal(seen[1], PLACEABLE_ANSWER)
    assert_true(seen[2].endswith("\r\n\r\nnot placeable: " + String(OWN_TAINT) + "\n"), seen[2])


def main() raises:
    test_the_request_line_ends_at_the_first_newline_in_one_read_or_several()
    test_a_request_line_that_does_not_end_is_empty_and_the_read_is_bounded()
    test_a_line_of_exactly_the_cap_with_its_newline_in_the_last_byte_is_a_request()
    test_the_route_answers_the_verdict_on_get_healthz_and_404_to_anything_else()
    test_a_request_line_may_be_spaced_loosely()
    test_the_route_answers_get_version_with_the_version_and_the_start()
    test_an_answer_names_the_length_of_its_body_in_bytes()
    test_a_route_is_bound_to_a_loopback_address_only()
    test_the_whole_loopback_block_is_loopback()
    test_a_taken_address_is_refused_naming_the_flag_and_the_address()
    test_a_text_that_is_not_an_address_is_refused_naming_the_flag()
    test_the_route_serves_the_verdict_over_a_loopback_socket_and_is_not_held_by_bad_requests()
    test_a_client_that_says_nothing_is_answered_404_when_the_read_limit_is_over()
    test_the_rest_of_a_long_request_is_read_and_dropped_after_the_answer()
    test_no_connection_waiting_is_not_an_error()
    test_a_wake_is_a_connection_that_closes_at_once_and_is_survived()
    test_serve_ends_at_once_when_the_stop_flag_is_set_and_leaves_the_connection()
    test_a_stop_flag_copy_shares_the_flag()
    test_serve_answers_on_a_thread_from_the_state_the_session_feeds_and_stops_on_its_flag()
    print("test_health_route: PASS")
