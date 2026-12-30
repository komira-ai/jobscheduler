# =============================================================================
# loopback.mojo: a canned HTTP server on 127.0.0.1, for the tests of the real
# client over a socket.
#
# `CannedServer` listens on an ephemeral port of the loopback address and
# answers each request with the replies it was given: in order, the last one
# repeating. A reply is a text answer with a status, a connection closed with no
# answer, or a connection held open that says nothing. It records every request
# it parsed (`seen`).
#
# komira's `HttpServer` cannot send a cut or a missing answer, so this server is
# its own: non-blocking, stepped by one thread. `ask_instance_types` runs one
# call of the client on a second thread (the client blocks its thread) while the
# first steps the server, then joins both, as komira's own duet tests do. A
# server that gets no request ends the wait after a bounded number of idle
# steps, so a client that never started fails the test instead of hanging it.
# The Lambda Labs provider of this repository has the same server for its API.
#
# This is test infrastructure, not a product path; it ships in the package
# because the tests of the packages that call the API use it too.
# =============================================================================

from std.memory import ArcPointer, Pointer

from async_rt.reactor.socket_io import try_io_read, try_io_write
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI64
from clock import MonotonicClock
from fork_join import ForkJoinBody, fork_join
from sync import Condvar

from .error import ApiError
from .http_api import RealEc2
from .model import InstanceTypeInfo, Region

comptime _CHUNK: Int = 16384
comptime _BACKLOG: Int32 = 16
# One idle pause of the stepping thread.
comptime _SLICE_NS: UInt64 = 1_000_000
# Idle pauses after which a server gives up: 120 s.
comptime _IDLE_LIMIT: Int = 120_000


struct Reply(Copyable, Movable):
    """What the server sends for a request."""

    # What kind of reply: `TEXT`, `CLOSE` or `HANG`.
    var kind: Int
    # The status line's code (`TEXT`).
    var status: Int
    # The body (`TEXT`).
    var body: String

    # A text answer.
    comptime TEXT: Int = 0
    # The connection closed with no answer.
    comptime CLOSE: Int = 1
    # The connection held open, with no answer.
    comptime HANG: Int = 2

    def __init__(out self, kind: Int, status: Int, var body: String):
        self.kind = kind
        self.status = status
        self.body = body^

    @staticmethod
    def text(status: Int, body: String) -> Reply:
        """An answer with status `status` and the text `body`."""
        return Reply(Reply.TEXT, status, body)

    @staticmethod
    def close() -> Reply:
        """The connection closed with no answer."""
        return Reply(Reply.CLOSE, 0, String())

    @staticmethod
    def hang() -> Reply:
        """The connection held open, with no answer."""
        return Reply(Reply.HANG, 0, String())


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
    # What `instance_types` returned.
    var types: List[InstanceTypeInfo]

    def __init__(out self):
        self.error = None
        self.types = List[InstanceTypeInfo]()


struct _Conn(Movable):
    """One connection of a client."""

    var stream: TcpStream
    var inbuf: List[UInt8]
    var out: List[UInt8]
    # Whether the request was answered (or the answer decided).
    var answered: Bool
    # Whether to close once `out` is written.
    var close_after: Bool
    var closed: Bool

    def __init__(out self, var stream: TcpStream):
        self.stream = stream^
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
        var colon = line.find(":")
        if colon < 0:
            continue
        seen.names.append(String(line[byte=0:colon]).lower())
        seen.values.append(String(String(line[byte = colon + 1 : line.byte_length()]).strip()))
    seen.body = body.copy()
    return seen^


def _wire(reply: Reply) -> List[UInt8]:
    """The bytes of a `TEXT` reply."""
    var text = String("HTTP/1.1 ", reply.status, " Reply\r\ncontent-type: text/xml\r\ncontent-length: ", reply.body.byte_length())
    text += "\r\nconnection: close\r\n\r\n"
    text += reply.body
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    return bytes^


struct CannedServer(Movable):
    """A server on 127.0.0.1 that answers with the replies it was given; see
    the module header."""

    var _listener: TcpListener
    var _replies: List[Reply]
    var _used: Int
    var _seen: List[Seen]
    var _conns: List[ArcPointer[_Conn]]

    def __init__(out self) raises:
        self._listener = TcpListener.bind_loopback(UInt16(0), _BACKLOG)
        self._replies = List[Reply]()
        self._used = 0
        self._seen = List[Seen]()
        self._conns = List[ArcPointer[_Conn]]()

    @staticmethod
    def plain() raises -> CannedServer:
        """A server that speaks plain HTTP."""
        return CannedServer()

    def port(self) raises -> UInt16:
        """The port the server listens on."""
        return self._listener.local_port()

    def url(self) raises -> String:
        """The base URL of the server: `http://127.0.0.1:<port>`."""
        return String("http://127.0.0.1:", Int(self.port()))

    def reply(mut self, var reply: Reply):
        """Adds a reply: replies are used in the order given and the last one
        repeats."""
        self._replies.append(reply^)

    def seen(self) -> List[Seen]:
        """The requests parsed so far, in order."""
        return self._seen.copy()

    def _pick(mut self) -> Reply:
        if len(self._replies) == 0:
            return Reply.text(500, "no reply")
        var at = self._used
        if at < len(self._replies) - 1:
            self._used = at + 1
        return self._replies[at].copy()

    def step(mut self) raises -> Bool:
        """Accepts what is waiting and moves every connection as far as it goes
        without blocking. True when anything moved."""
        var moved = False
        while True:
            var accepted = self._listener.try_accept()
            if not accepted.is_ready():
                break
            moved = True
            var fd = Int32(Int(accepted.value()))
            self._conns.append(ArcPointer[_Conn](_Conn(TcpStream(fd))))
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
        var fd = c.stream.fd()
        # What arrived.
        while not c.closed:
            var buf = List[UInt8]()
            buf.resize(_CHUNK, UInt8(0))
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
                # Not HTTP: hang up.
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
                    self._seen.append(_parse(head, body))
                    self._answer(c, self._pick())
                    moved = True
        # What to send.
        while len(c.out) > 0 and not c.closed:
            var w = try_io_write(fd, Span(c.out))
            if w.is_would_block():
                break
            if w.is_error():
                c.closed = True
                return True
            var sent = Int(w.value())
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
        if reply.kind == Reply.TEXT:
            c.out = _wire(reply)
            c.close_after = True
        elif reply.kind == Reply.CLOSE:
            c.closed = True

    def ask_instance_types(mut self, api: RealEc2, region: Region) raises -> Asked:
        """Makes one `instance_types` call of `api` for `region` on a second
        thread while this thread serves it, and returns what the call got."""
        var leg = _Leg(api.copy(), region.copy())
        self._serve(leg)
        return leg.take()

    def _serve(mut self, mut leg: _Leg) raises:
        """Runs `leg` on a second thread while this thread serves it, and joins
        both before it returns."""
        var flag = _Stop()
        # SAFETY: `self`, `leg` and `flag` live in this frame past the
        # `fork_join` below, which joins both threads before it returns;
        # thread 0 alone uses `self`, thread 1 alone `leg`, and `flag` is read
        # and written only through its atomic.
        var duet = _Duet(Pointer(to=self), Pointer(to=leg), Pointer(to=flag))
        fork_join(duet, 2)
        _ = duet^
        self._conns = List[ArcPointer[_Conn]]()


struct _Stop(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Leg(Movable):
    """The client half of `ask_instance_types`: one call."""

    var api: RealEc2
    var region: Region
    var asked: Asked

    def __init__(out self, var api: RealEc2, var region: Region):
        self.api = api^
        self.region = region^
        self.asked = Asked()

    def take(mut self) -> Asked:
        var out = self.asked^
        self.asked = Asked()
        return out^

    def run(mut self) raises:
        try:
            self.asked.types = self.api.instance_types(self.region)
        except e:
            self.asked.error = Optional[ApiError](e^)


struct _Duet[so: MutOrigin, lo: MutOrigin, fo: MutOrigin](ForkJoinBody):
    # SAFETY: the pointers are built in `CannedServer._serve` from its `mut self`
    # and locals, and the `fork_join` that runs both threads returns inside
    # that frame; see `_serve` for which thread uses which.
    var server: Pointer[CannedServer, Self.so]
    var leg: Pointer[_Leg, Self.lo]
    var flag: Pointer[_Stop, Self.fo]

    def __init__(
        out self,
        server: Pointer[CannedServer, Self.so],
        leg: Pointer[_Leg, Self.lo],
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
