# =============================================================================
# loopback.mojo: a canned HTTP server on 127.0.0.1, for the tests of the
# client.
#
# `CannedServer` listens on an ephemeral port of the loopback address, plain or
# behind TLS, and answers each request by its route (`"METHOD /target"`) with
# the replies it was given: in order, the last one repeating. A route with no
# reply is answered 500 with the body `no route: <route>`. Besides a JSON
# answer it can send raw bytes, close the connection with no answer, or hold
# it open and say nothing. It records every request it parsed (`seen`).
#
# komira's `HttpServer` cannot serve a request over TLS and cannot send a cut
# or a missing answer, so this server is its own: non-blocking, stepped by one
# thread. `serve` runs a `ServerLeg` (the calls of a test; `ask` makes one call of an
# `HttpApi`) on a second thread (the client blocks its thread) while the first
# steps the server, then joins both, as
# komira's own duet tests do. A server that gets no request ends the wait
# after 120 s of idle steps, so a client that never started fails the test
# instead of hanging it.
#
# This is test infrastructure, not a product path; it ships in the package
# because the tests of the packages that call the API use it too.
# =============================================================================

from std.memory import ArcPointer, Pointer
from std.pathlib import Path

from async_rt.reactor.socket_io import try_io_read, try_io_write
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI64
from clock import MonotonicClock
from fork_join import ForkJoinBody, fork_join
from http_core.tls import TlsConfig, tls_init
from http_core.tls.conn import TlsStream
from http_core.tls.s2n_shim import (
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TLS_OUTCOME_ERROR,
)
from sync import Condvar

from .api import LambdaApi
from .error import ApiError
from .fake import Call
from .http_api import HttpApi
from .model import Instance, InstanceId, InstanceTypeOffer

comptime _CHUNK: Int = 16384
comptime _BACKLOG: Int32 = 16
# One idle pause of the stepping thread.
comptime _SLICE_NS: UInt64 = 1_000_000
# Idle pauses after which a server gives up: 120 s.
comptime _IDLE_LIMIT: Int = 120_000


struct Reply(Copyable, Movable):
    """What the server sends for a route."""

    # What kind of reply: `JSON`, `RAW`, `CLOSE` or `HANG`.
    var kind: Int
    # The status line's code (`JSON`).
    var status: Int
    # The body (`JSON`).
    var body: String
    # The bytes sent as they are (`RAW`).
    var bytes: List[UInt8]
    # Extra header names and values (`JSON`).
    var names: List[String]
    var values: List[String]

    # A JSON answer.
    comptime JSON: Int = 0
    # Bytes sent as they are, then the connection closed.
    comptime RAW: Int = 1
    # The connection closed with no answer.
    comptime CLOSE: Int = 2
    # The connection held open, with no answer.
    comptime HANG: Int = 3

    def __init__(out self, kind: Int, status: Int, var body: String, var bytes: List[UInt8]):
        self.kind = kind
        self.status = status
        self.body = body^
        self.bytes = bytes^
        self.names = List[String]()
        self.values = List[String]()

    @staticmethod
    def json(status: Int, body: String) -> Reply:
        """An answer with status `status` and the JSON text `body`."""
        return Reply(Reply.JSON, status, body, List[UInt8]())

    @staticmethod
    def raw(var bytes: List[UInt8]) -> Reply:
        """`bytes`, sent as they are, then the connection closed."""
        return Reply(Reply.RAW, 0, String(), bytes^)

    @staticmethod
    def close() -> Reply:
        """The connection closed with no answer."""
        return Reply(Reply.CLOSE, 0, String(), List[UInt8]())

    @staticmethod
    def hang() -> Reply:
        """The connection held open, with no answer."""
        return Reply(Reply.HANG, 0, String(), List[UInt8]())

    def with_header(self, name: String, value: String) -> Reply:
        """This reply with one more header."""
        var out = self.copy()
        out.names.append(name)
        out.values.append(value)
        return out^


struct Seen(Copyable, Movable):
    """One request the server parsed."""

    # The method, as sent.
    var method: String
    # The request target, as sent.
    var target: String
    # The header names, lower-cased, and their values.
    var names: List[String]
    var values: List[String]
    # The body.
    var body: List[UInt8]

    def __init__(out self):
        self.method = String()
        self.target = String()
        self.names = List[String]()
        self.values = List[String]()
        self.body = List[UInt8]()

    def header(self, name: String) -> Optional[String]:
        """The value of the first header called `name` (lower case)."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return Optional[String](self.values[i])
        return None

    def body_text(self) -> String:
        """The body as text."""
        return String(from_utf8_lossy=Span(self.body))


struct Asked(Movable):
    """What one call of the client got."""

    # The error the call raised, if it did.
    var error: Optional[ApiError]
    # What `ListInstances` returned.
    var instances: List[Instance]
    # What `InstanceTypes` returned.
    var offers: List[InstanceTypeOffer]
    # What `GetInstance` returned.
    var instance: Optional[Instance]
    # What `Terminate` returned.
    var ids: List[InstanceId]

    def __init__(out self):
        self.error = None
        self.instances = List[Instance]()
        self.offers = List[InstanceTypeOffer]()
        self.instance = None
        self.ids = List[InstanceId]()


struct _Conn(Movable):
    """One connection of a client."""

    var stream: TcpStream
    var tls: Optional[TlsStream]
    var inbuf: List[UInt8]
    var out: List[UInt8]
    # Whether the request was answered (or the answer decided).
    var answered: Bool
    # Whether to close once `out` is written.
    var close_after: Bool
    var closed: Bool

    def __init__(out self, var stream: TcpStream, var tls: Optional[TlsStream]):
        self.stream = stream^
        self.tls = tls^
        self.inbuf = List[UInt8]()
        self.out = List[UInt8]()
        self.answered = False
        self.close_after = False
        self.closed = False


def _head_end(buf: List[UInt8]) -> Int:
    """The index just past the first CRLFCRLF in `buf`, or -1."""
    var i = 0
    while i + 3 < len(buf):
        if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
            return i + 4
        i += 1
    return -1


def _is_method(byte: UInt8) -> Bool:
    return byte >= 0x41 and byte <= 0x5A


def _int(text: String) -> Int:
    var n = 0
    for b in text.as_bytes():
        if b < 0x30 or b > 0x39:
            return 0
        n = n * 10 + Int(b - 0x30)
    return n


def _parse(head: String, body: List[UInt8]) -> Seen:
    """The request in `head` (up to its blank line) and `body`."""
    var seen = Seen()
    var lines = head.split("\r\n")
    var first = String(lines[0]).split(" ")
    seen.method = String(first[0])
    if len(first) > 1:
        seen.target = String(first[1])
    for i in range(1, len(lines)):
        var line = String(lines[i])
        var colon = line.find(":").or_else(-1)
        if colon < 0:
            continue
        seen.names.append(String(line[byte=0:colon]).lower())
        seen.values.append(String(String(line[byte = colon + 1 : line.byte_length()]).strip()))
    seen.body = body.copy()
    return seen^


def _wire(reply: Reply) -> List[UInt8]:
    """The bytes of a `JSON` reply."""
    var text = String(
        "HTTP/1.1 ", reply.status, " Reply\r\ncontent-type: application/json\r\ncontent-length: ", reply.body.byte_length()
    )
    text += "\r\nconnection: close"
    for i in range(len(reply.names)):
        text += "\r\n" + reply.names[i] + ": " + reply.values[i]
    text += "\r\n\r\n"
    text += reply.body
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    return bytes^


struct CannedServer(Movable):
    """A server on 127.0.0.1 that answers by route; see the module header."""

    var _listener: TcpListener
    var _config: Optional[TlsConfig]
    var _routes: List[String]
    var _replies: List[List[Reply]]
    var _used: List[Int]
    var _seen: List[Seen]
    var _conns: List[ArcPointer[_Conn]]

    def __init__(out self, var config: Optional[TlsConfig]) raises:
        self._listener = TcpListener.bind_loopback(UInt16(0), _BACKLOG)
        self._config = config^
        self._routes = List[String]()
        self._replies = List[List[Reply]]()
        self._used = List[Int]()
        self._seen = List[Seen]()
        self._conns = List[ArcPointer[_Conn]]()

    @staticmethod
    def plain() raises -> CannedServer:
        """A server that speaks plain HTTP."""
        return CannedServer(Optional[TlsConfig]())

    @staticmethod
    def tls(cert_path: String, key_path: String) raises -> CannedServer:
        """A server that speaks TLS 1.3 with the certificate and key in the
        PEM files at `cert_path` and `key_path`, offering `http/1.1`."""
        tls_init()
        var config = TlsConfig()
        config.set_cipher_preferences(String("default_tls13"))
        config.load_cert(Path(cert_path).read_text(), Path(key_path).read_text())
        var alpn = List[String]()
        alpn.append(String("http/1.1"))
        config.set_alpn_protocols(alpn)
        return CannedServer(Optional[TlsConfig](config^))

    def port(self) raises -> UInt16:
        """The port the server listens on."""
        return self._listener.local_port()

    def url(self, scheme: String) raises -> String:
        """The base URL of the server: `<scheme>://127.0.0.1:<port>`."""
        return String(scheme, "://127.0.0.1:", Int(self.port()))

    def on(mut self, route: String, var reply: Reply):
        """Adds a reply for `route` (`"GET /api/v1/instances"`): replies are
        used in the order given and the last one repeats."""
        for i in range(len(self._routes)):
            if self._routes[i] == route:
                self._replies[i].append(reply^)
                return
        self._routes.append(route)
        var list = List[Reply]()
        list.append(reply^)
        self._replies.append(list^)
        self._used.append(0)

    def seen(self) -> List[Seen]:
        """The requests parsed so far, in order."""
        return self._seen.copy()

    def _pick(mut self, route: String) -> Reply:
        for i in range(len(self._routes)):
            if self._routes[i] == route:
                var at = self._used[i]
                if at < len(self._replies[i]) - 1:
                    self._used[i] = at + 1
                return self._replies[i][at].copy()
        return Reply.json(500, "no route: " + route)

    def step(mut self) raises -> Bool:
        """Accepts what is waiting and moves every connection as far as it
        goes without blocking. True when anything moved."""
        var moved = False
        while True:
            var accepted = self._listener.try_accept()
            if not accepted.is_ready():
                break
            moved = True
            var fd = Int32(Int(accepted.value()))
            var stream = TcpStream(fd)
            var tls = Optional[TlsStream]()
            if self._config:
                tls = Optional[TlsStream](TlsStream(self._config.value(), fd))
            self._conns.append(ArcPointer[_Conn](_Conn(stream^, tls^)))
        var kept = List[ArcPointer[_Conn]]()
        for i in range(len(self._conns)):
            var conn = self._conns[i]
            if self._step_conn(conn[]):
                moved = True
            if not conn[].closed:
                kept.append(conn)
        self._conns = kept^
        return moved

    def _step_conn(mut self, mut c: _Conn) -> Bool:
        var moved = False
        if c.tls and not c.tls.value().handshake_done():
            var handshake = c.tls.value().drive_handshake()
            if handshake[0] == TLS_OUTCOME_ERROR:
                c.closed = True
                return True
            if handshake[0] != TLS_OUTCOME_DONE:
                return False
            moved = True
        # What arrived.
        var fd = c.stream.fd()
        while not c.closed:
            var buf = List[UInt8]()
            buf.resize(_CHUNK, UInt8(0))
            if c.tls:
                var got = c.tls.value().read_app(buf, _CHUNK)
                if got[0] == TLS_OUTCOME_DONE and got[1] > 0:
                    c.inbuf.extend(Span(buf)[0 : got[1]])
                    moved = True
                    continue
                if got[0] == TLS_OUTCOME_DONE or got[0] == TLS_OUTCOME_ERROR:
                    c.closed = True
                    return True
                break
            var r = try_io_read(fd, Span(buf))
            if r.is_would_block():
                break
            if r.is_error() or r.value() == 0:
                c.closed = True
                return True
            c.inbuf.extend(Span(buf)[0 : Int(r.value())])
            moved = True
        if c.closed:
            return True
        if not c.answered and len(c.inbuf) > 0:
            if not _is_method(c.inbuf[0]):
                # Not HTTP (a TLS hello sent to a plain server): hang up.
                c.closed = True
                return True
            var head_end = _head_end(c.inbuf)
            if head_end >= 0:
                var head = String(from_utf8_lossy=Span(c.inbuf)[0:head_end])
                var length = 0
                for line in head.lower().split("\r\n"):
                    if line.startswith("content-length:"):
                        length = _int(String(String(line[byte = 15 : line.byte_length()]).strip()))
                if len(c.inbuf) >= head_end + length:
                    var body = List[UInt8]()
                    body.extend(Span(c.inbuf)[head_end : head_end + length])
                    var seen = _parse(head, body)
                    var route = seen.method + " " + seen.target
                    self._seen.append(seen^)
                    self._answer(c, self._pick(route))
                    moved = True
        # What to send.
        while len(c.out) > 0 and not c.closed:
            var sent = 0
            if c.tls:
                var w = c.tls.value().write_app(Span(c.out))
                if w[0] == TLS_OUTCOME_DONE and w[1] > 0:
                    sent = w[1]
                elif w[0] == TLS_OUTCOME_BLOCKED_ON_WRITE or w[0] == TLS_OUTCOME_BLOCKED_ON_READ:
                    break
                else:
                    c.closed = True
                    return True
            else:
                var w = try_io_write(fd, Span(c.out))
                if w.is_would_block():
                    break
                if w.is_error():
                    c.closed = True
                    return True
                sent = Int(w.value())
            var rest = List[UInt8]()
            rest.extend(Span(c.out)[sent : len(c.out)])
            c.out = rest^
            moved = True
        if c.close_after and len(c.out) == 0:
            c.closed = True
            moved = True
        return moved

    def _answer(self, mut c: _Conn, reply: Reply):
        c.answered = True
        if reply.kind == Reply.JSON:
            c.out = _wire(reply)
            c.close_after = True
        elif reply.kind == Reply.RAW:
            c.out = reply.bytes.copy()
            c.close_after = True
        elif reply.kind == Reply.CLOSE:
            c.closed = True

    def ask(
        mut self, api: HttpApi, call: Call, id: Optional[InstanceId] = None
    ) raises -> Asked:
        """Makes one `call` of `api` (with `id` for a read of one instance
        or a terminate) on a second thread while this thread serves it, and
        returns what the call got."""
        var leg = _Leg(api.copy(), call, id.copy())
        self.serve(leg)
        return leg.take()

    def serve[L: ServerLeg](mut self, mut leg: L) raises:
        """Runs `leg` on a second thread while this thread serves it, and joins
        both before it returns: the client half of a test that talks to this
        server."""
        var flag = _Stop()
        # SAFETY: `self`, `leg` and `flag` live in this frame past the
        # `fork_join` below, which joins both threads before it returns;
        # thread 0 alone uses `self`, thread 1 alone `leg`, and `flag` is read
        # and written only through its atomic.
        var duet = _Duet(Pointer(to=self), Pointer(to=leg), Pointer(to=flag))
        fork_join(duet, 2)
        _ = duet^
        self._conns = List[ArcPointer[_Conn]]()


trait ServerLeg(Movable):
    """The client half of a test of a `CannedServer`: what runs on the second
    thread while the first serves."""

    def run(mut self) raises:
        """Makes the calls of the test."""
        ...


struct _Stop(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Leg(ServerLeg):
    """The client half of `ask`: one call."""

    var api: HttpApi
    var call: Call
    var id: Optional[InstanceId]
    var asked: Asked

    def __init__(out self, var api: HttpApi, call: Call, var id: Optional[InstanceId]):
        self.api = api^
        self.call = call
        self.id = id^
        self.asked = Asked()

    def take(mut self) -> Asked:
        var out = self.asked^
        self.asked = Asked()
        return out^

    def run(mut self) raises:
        try:
            if self.call == Call.ListInstances:
                self.asked.instances = self.api.list_instances()
            elif self.call == Call.InstanceTypes:
                self.asked.offers = self.api.instance_types()
            elif self.call == Call.GetInstance:
                self.asked.instance = Optional[Instance](self.api.get_instance(self.id.value()))
            else:
                self.asked.ids = self.api.terminate(self.id.value())
        except e:
            self.asked.error = Optional[ApiError](e^)


struct _Duet[L: ServerLeg, so: MutOrigin, lo: MutOrigin, fo: MutOrigin](ForkJoinBody):
    # SAFETY: the pointers are built in `CannedServer.serve` from its `mut self`
    # and locals, and the `fork_join` that runs both threads returns inside
    # that frame; see `serve` for which thread uses which.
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
