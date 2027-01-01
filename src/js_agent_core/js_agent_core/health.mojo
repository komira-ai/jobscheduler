# =============================================================================
# health.mojo: whether the host can take a job, for the process that
# supervises the agent, and the loopback route that says it.
#
# The port of crates/js-agent/src/health.rs. `Health` holds what the session
# knows and gives one `HealthVerdict`: placeable, or not placeable for the
# first reason that holds (no session, the lease server's taint, the agent's
# own taint); every change of the verdict is one line for the journal
# (`take_lines`). `HealthRoute` is the listener: `GET /healthz` answers `200
# placeable` or `503 not placeable: <reason>`, `GET /version` the running
# program's version and start, anything else `404`; only the first line of a
# request is judged, at most `REQUEST_CAP` bytes of it, and an address that is
# not a loopback one is refused when the route is bound.
#
# The listener is komira's non-blocking socket API of async_rt (as
# standin.mojo uses it), not http_server: http_server does not keep every byte
# of the Rust answers (the status line, the header order, `Connection:
# close`) and has no request-line cap. Waits are `wait_readable` polls bounded
# by the read limit; there is no sleep.
#
# Differences from Rust: the listener is IPv4 only, so `[::1]:<port>` is
# accepted as a loopback address and listens on 127.0.0.1; every other IPv6
# address is refused as not loopback. `serve` looks at its `StopFlag` every
# `_TICK_MS` while it waits, so `wake` is not needed to end it (it is kept: it
# ends the wait at once). Header names, status texts and bodies are Rust's.
# =============================================================================

from std.memory import ArcPointer

from async_rt.reactor.socket_io import try_io_connect, try_io_read, try_io_write
from async_rt.reactor.socket_setup import (
    close_fd,
    shutdown_write,
    sockaddr_in_bytes,
    socket_tcp_nonblocking,
    wait_readable,
)
from async_rt.runtime.tcp_stream import TcpListener
from sync import SpinMutex

from js_wire import Taint

from .running import Running


comptime REQUEST_CAP: Int = 1024
"""The most bytes of a request the route reads before it answers."""
comptime READ_LIMIT_MS: Int = 2000
"""How long the route waits for a silent client: two seconds."""
comptime DRAIN_CAP: Int = 64 * 1024
"""The most bytes of a request read after its answer, until the client closes."""
comptime PATH: StaticString = "/healthz"
"""The path of the verdict."""
comptime VERSION_PATH: StaticString = "/version"
"""The path of the running program's version and start."""
comptime NO_SESSION: StaticString = "no session with the lease server"
"""The reason while the session holds no welcome."""
comptime OWN_TAINT: StaticString = "the agent holds a taint on this host"
"""The reason while the agent's own taint is held."""
comptime _TICK_MS: Int = 50
comptime _BACKLOG: Int32 = 16
comptime _CHUNK: Int = 4096


struct HealthVerdict(Copyable, Movable, Equatable, Writable):
    """Whether the host can take a job."""

    var _placeable: Bool
    var reason: String
    """Why not; empty when the host is placeable."""

    def __init__(out self, placeable: Bool, var reason: String):
        self._placeable = placeable
        self.reason = reason^

    @staticmethod
    def placeable() -> Self:
        """The agent is admitted and neither it nor the lease server holds a
        taint."""
        return Self(True, String())

    @staticmethod
    def not_placeable(why: String) -> Self:
        """The host cannot take a job, for `why`."""
        return Self(False, why.copy())

    def is_placeable(self) -> Bool:
        """Whether the host can take a job."""
        return self._placeable

    def __eq__(self, other: Self) -> Bool:
        return self._placeable == other._placeable and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `placeable` or `not placeable: <reason>`."""
        if self._placeable:
            writer.write("placeable")
        else:
            writer.write("not placeable: ", self.reason)


def one_line(text: String) -> String:
    """`text` as one line: each control character (a line break, a delete and
    the C1 controls included) is a space."""
    var out = String()
    for c in text.codepoints():
        var v = c.to_u32()
        if v < 0x20 or (v >= 0x7F and v <= 0x9F):
            out += " "
        else:
            out += chr(Int(v))
    return out^


def _server_reason(taint: Taint) -> String:
    var named = "reason " + taint.reason
    if taint.check:
        named += ", check " + taint.check.value()
    if taint.run_id:
        named += ", run " + taint.run_id.value()
    return "the lease server holds a taint on this host (" + named + ")"


struct _HealthState(Movable):
    """What the session told, the lines not yet taken, and the lock."""

    var mutex: SpinMutex
    var admitted: Bool
    var own: Bool
    var own_detail: Optional[String]
    var server: Optional[Taint]
    var logged: Optional[HealthVerdict]
    var pending: List[String]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.admitted = False
        self.own = False
        self.own_detail = None
        self.server = None
        self.logged = None
        self.pending = List[String]()

    def verdict(self) -> HealthVerdict:
        """The first reason that holds, in the order of the file header."""
        if not self.admitted:
            return HealthVerdict.not_placeable(String(NO_SESSION))
        if self.server:
            return HealthVerdict.not_placeable(_server_reason(self.server.value()))
        if self.own:
            var reason = String(OWN_TAINT)
            if self.own_detail:
                reason += ": " + self.own_detail.value()
            return HealthVerdict.not_placeable(reason)
        return HealthVerdict.placeable()

    def settle(mut self):
        """Keeps a line for the verdict when it is not the one the last line
        was for."""
        var now = self.verdict()
        if not self.logged or self.logged.value() != now:
            self.pending.append("health: " + String(now))
            self.logged = now^


struct Health(Copyable, Movable):
    """What the session knows about the host's taints, shared between the
    session's thread, which feeds it, and the route's, which reads the
    verdict. A copy is another handle on the same state."""

    var _state: ArcPointer[_HealthState]

    def __init__(out self):
        """A host that has no session yet: not placeable, and the first line is
        waiting."""
        self._state = ArcPointer[_HealthState](_HealthState())
        self._state[].settle()

    def admitted(self, admitted: Bool):
        """The session holds a welcome (`True`), or lost it (`False`)."""
        ref state = self._state[]
        state.mutex.lock()
        state.admitted = admitted
        state.settle()
        state.mutex.unlock()

    def own_taint(self, tainted: Bool, detail: Optional[String]):
        """Whether the heartbeat just sent said the agent holds a taint, and
        what changed when the check that found it said so (`detail`, taken as
        one line: a blank one says nothing). The detail of a host that is not
        tainted is not kept."""
        var kept = Optional[String]()
        if Bool(detail) and tainted:
            var line = one_line(detail.value())
            if line.strip().byte_length() > 0:
                kept = line^
        ref state = self._state[]
        state.mutex.lock()
        state.own = tainted
        state.own_detail = kept^
        state.settle()
        state.mutex.unlock()

    def server_taint(self, taint: Optional[Taint]):
        """The taint the lease server holds for the host, as the last reply it
        sent said; none when the reply named none."""
        ref state = self._state[]
        state.mutex.lock()
        state.server = taint.copy()
        state.settle()
        state.mutex.unlock()

    def verdict(self) -> HealthVerdict:
        """The verdict now."""
        ref state = self._state[]
        state.mutex.lock()
        var now = state.verdict()
        state.mutex.unlock()
        return now^

    def take_lines(self) -> List[String]:
        """The lines of the changes of the verdict since the last call, oldest
        first, each without the program's prefix."""
        ref state = self._state[]
        state.mutex.lock()
        var lines = state.pending.copy()
        state.pending = List[String]()
        state.mutex.unlock()
        return lines^


struct _StopState(Movable):
    var mutex: SpinMutex
    var requested: Bool

    def __init__(out self):
        self.mutex = SpinMutex()
        self.requested = False


struct StopFlag(Copyable, Movable):
    """A flag the route's thread looks at; a copy is the same flag."""

    var _state: ArcPointer[_StopState]

    def __init__(out self):
        """A flag that is not set."""
        self._state = ArcPointer[_StopState](_StopState())

    def request(self):
        """Sets the flag."""
        ref state = self._state[]
        state.mutex.lock()
        state.requested = True
        state.mutex.unlock()

    def requested(self) -> Bool:
        """Whether the flag is set."""
        ref state = self._state[]
        state.mutex.lock()
        var value = state.requested
        state.mutex.unlock()
        return value


trait RequestSource(Movable):
    """Where a request's bytes come from."""

    def read_some(mut self, room: Int) -> Optional[List[UInt8]]:
        """At most `room` bytes; none at the end of the input or on a failure."""
        ...


def request_line[S: RequestSource](mut source: S) -> List[UInt8]:
    """The first line of the request `source` gives, without its newline (a
    `\\r` stays): empty when the line does not end within `REQUEST_CAP` bytes,
    or the input ends or a read fails first. Nothing is read after the
    newline's chunk."""
    var line = List[UInt8]()
    while len(line) < REQUEST_CAP:
        var got = source.read_some(REQUEST_CAP - len(line))
        if not got or len(got.value()) == 0:
            return List[UInt8]()
        var chunk = got.take()
        for i in range(len(chunk)):
            if chunk[i] == UInt8(10):
                line.extend(Span(chunk)[0:i])
                return line^
        line.extend(Span(chunk))
    return List[UInt8]()


def answer(status: Int, text: String, body: String) -> String:
    """A complete answer that closes the connection."""
    return (
        "HTTP/1.1 "
        + String(status)
        + " "
        + text
        + "\r\nContent-Type: text/plain\r\nContent-Length: "
        + String(body.byte_length())
        + "\r\nConnection: close\r\n\r\n"
        + body
    )


def _is_space(b: UInt8) -> Bool:
    return b == 32 or (b >= 9 and b <= 13)


def _words(line: List[UInt8]) -> List[List[UInt8]]:
    """The first two words of `line`, split on white space."""
    var words = List[List[UInt8]]()
    var current = List[UInt8]()
    for b in line:
        if _is_space(b):
            if len(current) > 0:
                words.append(current^)
                current = List[UInt8]()
        else:
            current.append(b)
        if len(words) == 2:
            return words^
    if len(current) > 0:
        words.append(current^)
    return words^


def _is(word: List[UInt8], text: StaticString) -> Bool:
    var want = text.as_bytes()
    if len(word) != len(want):
        return False
    for i in range(len(word)):
        if word[i] != want[i]:
            return False
    return True


def respond(health: Health, running: Running, line: List[UInt8]) -> String:
    """What the route answers a request whose first line is `line`: the whole
    answer, status line, headers and body."""
    var words = _words(line)
    if len(words) >= 2 and _is(words[0], "GET"):
        if _is(words[1], PATH):
            var verdict = health.verdict()
            if verdict.is_placeable():
                return answer(200, "OK", String(verdict) + "\n")
            return answer(503, "Service Unavailable", String(verdict) + "\n")
        if _is(words[1], VERSION_PATH):
            return answer(200, "OK", running.body())
    return answer(404, "Not Found", "not found\n")


struct HealthError(Copyable, Movable, Writable):
    """A route that cannot be bound or served; the text names the flag."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct _SocketSource(RequestSource, Movable):
    """The bytes a connection sends, each read waiting at most `limit_ms`."""

    var fd: Int32
    var limit_ms: Int

    def __init__(out self, fd: Int32, limit_ms: Int):
        self.fd = fd
        self.limit_ms = limit_ms

    def read_some(mut self, room: Int) -> Optional[List[UInt8]]:
        var buf = List[UInt8](length=room, fill=UInt8(0))
        while True:
            var r = try_io_read(self.fd, Span(buf))
            if r.is_ready():
                var n = Int(r.value())
                if n == 0:
                    return None
                var got = List[UInt8]()
                got.extend(Span(buf)[0:n])
                return Optional[List[UInt8]](got^)
            if not r.is_would_block():
                return None
            try:
                if not wait_readable(self.fd, Int32(-1), self.limit_ms):
                    return None
            except:
                return None


struct _Connection(Movable):
    """An accepted connection, closed when it goes."""

    var fd: Int32

    def __init__(out self, fd: Int32):
        self.fd = fd

    def __deinit__(deinit self):
        close_fd(self.fd)


def _loopback_octets(text: String) -> Optional[List[Int]]:
    """The four numbers of a dotted IPv4 address, none when it is not one
    (a number with a leading zero is not one)."""
    var parts = text.split(".")
    if len(parts) != 4:
        return None
    var out = List[Int]()
    for part in parts:
        var piece = String(part)
        if piece.byte_length() == 0 or piece.byte_length() > 3 or not _digits(piece):
            return None
        if piece.byte_length() > 1 and piece.as_bytes()[0] == 48:
            return None  # a leading zero, which an address never has
        var n = _number(piece)
        if n > 255:
            return None
        out.append(n)
    return Optional[List[Int]](out^)


def _digits(text: String) -> Bool:
    for b in text.as_bytes():
        if b < 48 or b > 57:
            return False
    return True


def _number(digits: String) -> Int:
    """The value of a text of ASCII digits."""
    var n = 0
    for b in digits.as_bytes():
        n = n * 10 + Int(b) - 48
    return n


struct _Parsed(Movable):
    """A socket address text, read."""

    var octets: List[Int]
    var port: Int
    var loopback: Bool

    def __init__(out self, var octets: List[Int], port: Int, loopback: Bool):
        self.octets = octets^
        self.port = port
        self.loopback = loopback


def _parse(addr: String) -> Optional[_Parsed]:
    """`ip:port` (IPv4 dotted, or an IPv6 address in brackets), none when it is
    not a socket address."""
    var host: String
    var port_text: String
    var bracket = addr.startswith("[")
    var split = addr.find("]:").or_else(-1) if bracket else addr.rfind(":").or_else(-1)
    if split < 0:
        return None
    var skip = 2 if bracket else 1
    host = String(addr[byte = 1 if bracket else 0 : split])
    port_text = String(addr[byte = split + skip : addr.byte_length()])
    if port_text.byte_length() == 0 or port_text.byte_length() > 5 or not _digits(port_text):
        return None
    var port = _number(port_text)
    if port > 65535:
        return None
    if bracket:
        if host.find(":").or_else(-1) < 0:
            return None
        var v6: List[Int] = [127, 0, 0, 1]
        return Optional[_Parsed](_Parsed(v6^, port, host == "::1"))
    var v4 = _loopback_octets(host)
    if not v4:
        return None
    var first = v4.value()[0]
    return Optional[_Parsed](_Parsed(v4.take(), port, first == 127))


struct HealthRoute(Movable):
    """A listener on a loopback address that answers `PATH` and `VERSION_PATH`
    (see the file header), one connection at a time."""

    var _listener: TcpListener
    var _host: String
    var _ip_be: UInt32
    var _port: UInt16
    var _running: Running
    var _read_limit_ms: Int

    def __init__(
        out self, var listener: TcpListener, var host: String, ip_be: UInt32, port: UInt16, var running: Running
    ):
        self._listener = listener^
        self._host = host^
        self._ip_be = ip_be
        self._port = port
        self._running = running^
        self._read_limit_ms = READ_LIMIT_MS

    @staticmethod
    def bind(addr: String, var running: Running) raises HealthError -> HealthRoute:
        """Listens on `addr` (`ip:port`), which must be a loopback address;
        port 0 takes a free port. `GET /version` answers with `running`.
        Raises the text of the refusal, which names `--health-listen`."""
        var parsed = _parse(addr)
        if not parsed:
            raise HealthError("--health-listen: " + addr + " is not a socket address (ip:port)")
        ref found = parsed.value()
        if not found.loopback:
            raise HealthError(
                "--health-listen: "
                + addr
                + " is not a loopback address: the route has no authentication and is for the host's own"
                " supervisor"
            )
        var ip_be = UInt32(found.octets[0]) | (UInt32(found.octets[1]) << 8)
        ip_be |= (UInt32(found.octets[2]) << 16) | (UInt32(found.octets[3]) << 24)
        var host = String(found.octets[0]) + "." + String(found.octets[1]) + "." + String(found.octets[2])
        host += "." + String(found.octets[3])
        var listener: TcpListener
        var port: UInt16
        try:
            listener = TcpListener.bind(ip_be, UInt16(found.port), _BACKLOG)
            port = listener.local_port()
        except e:
            raise HealthError("--health-listen: cannot listen on " + addr + ": " + String(e))
        return HealthRoute(listener^, host^, ip_be, port, running^)

    def port(self) -> UInt16:
        """The port the route listens on (the one taken when 0 was asked)."""
        return self._port

    def addr(self) -> String:
        """The address the route listens on, with the port that was taken."""
        return self._host + ":" + String(Int(self._port))

    def set_read_limit_ms(mut self, ms: Int):
        """Sets how long a wait for a silent client lasts (a test's seam;
        `READ_LIMIT_MS` by default)."""
        self._read_limit_ms = ms

    def _wait(self, ms: Int) raises HealthError -> Bool:
        var ready = False
        try:
            ready = wait_readable(self._listener.fd(), Int32(-1), ms)
        except e:
            raise HealthError("--health-listen: cannot wait on " + self.addr() + ": " + String(e))
        return ready

    def serve_one(mut self, health: Health) raises HealthError -> Bool:
        """Waits at most the read limit for a connection and answers the one
        that comes: its request line is read (each read bounded by the read
        limit), the answer written (a write that fails is ignored), the write
        side shut, and what is left of the request read and dropped, at most
        `DRAIN_CAP` bytes, until the client closes. False when none came."""
        if not self._wait(self._read_limit_ms):
            return False
        var accepted = self._listener.try_accept()
        if not accepted.is_ready():
            return False
        var connection = _Connection(Int32(accepted.value()))
        var source = _SocketSource(connection.fd, self._read_limit_ms)
        var line = request_line(source)
        var text = respond(health, self._running, line)
        var data = text.as_bytes()
        var sent = 0
        while sent < len(data):
            var r = try_io_write(connection.fd, data[sent : len(data)])
            if not r.is_ready():
                break
            sent += Int(r.value())
        try:
            shutdown_write(connection.fd)
        except:
            pass
        var drained = 0
        while drained < DRAIN_CAP:
            var got = source.read_some(min(_CHUNK, DRAIN_CAP - drained))
            if not got:
                break
            drained += len(got.value())
        _ = connection^
        return True

    def serve(mut self, health: Health, stop: StopFlag) raises HealthError:
        """Answers connections one at a time until `stop` is set, looking at it
        every `_TICK_MS` while no connection comes; a connection that is
        waiting when the flag is already set is left."""
        while not stop.requested():
            if self._wait(_TICK_MS) and not stop.requested():
                _ = self.serve_one(health)

    def wake(self):
        """Makes a connection that is closed at once, so the route's thread
        looks at its stop flag now. Never fails."""
        try:
            var fd = socket_tcp_nonblocking()
            var addr = sockaddr_in_bytes(self._ip_be, self._port)
            _ = try_io_connect(fd, Span[UInt8](addr))
            close_fd(fd)
        except:
            pass
