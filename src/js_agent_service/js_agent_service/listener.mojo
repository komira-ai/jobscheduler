# =============================================================================
# js_agent_service/listener.mojo -- the agent listener: TLS, HTTP/1.1, limits
# =============================================================================
#
# The port of the agent listener of crates/js-lease-server/src/listener.rs and
# tls.rs over komira's `ServerTls` (a server certificate, and a client CA that
# a client's certificate, when it gives one, must chain to) and the HTTP/1.1
# codec of `http_core`:
#
#   * ACCEPT. One thread (`js-agent-acc`) accepts while fewer than
#     `max_connections` connections are open: the place is taken before the
#     accept, so a connection past the limit waits in the kernel's backlog.
#     While every place is taken the thread waits for one to be given back
#     (each closing connection, and `stop`, gives a signal), not polling.
#     Each accepted connection takes its place in the server's drain
#     (`Drain.admit`: a place the drain's last, unbounded wait counts)
#     and is handed to the connection lane: a
#     `FixedLane` of `max_connections` threads (`js-agent-conn`), made at
#     start, so a connection never waits for a thread and no thread is ever
#     added.
#   * HANDSHAKE. Within `handshake_timeout_ms`. A client certificate that
#     does not chain to the client CA fails the handshake (komira's check);
#     one that chains but is not a host certificate (`js_server.host_cert`)
#     is closed with no answer, as the Rust verifier fails the handshake. A
#     client with no certificate is served: every route answers it 401.
#   * REQUESTS. Each head within `header_timeout_ms` of the wait for it, its
#     body within `read_timeout_ms` of the head, its answer within
#     `write_timeout_ms`. A head komira's parser refuses is answered with the
#     parser's status and the connection closes; a chunked body is answered
#     411. `Expect: 100-continue` is not answered (the agent never sends it):
#     such a client sends its body after its own wait, or the read times out. A body over
#     `BODY_LIMIT` is not read: the route answers 413 and the connection
#     closes. The `max_requests`-th answer of a connection, and an answer to
#     a request that asked for it, says `Connection: close` and closes it.
#   * DRAIN. Once the drain began, the drain refuses the next connection
#     accepted its place: that connection closes with no answer and the
#     accept thread stops and closes the listening socket, refusing the
#     connections after it. An idle connection closes, and a request being
#     served is answered with `Connection: close`. Once the drain cut what still
#     runs, every connection closes at its next wait and gives its place
#     back.
#
# Every wait is a poll of the socket of at most `_TICK_MS`, after which the
# connection reads the drain's cut and its clock again; a deadline is on the
# listener's clock (`C`), so a test that sets a limit of 0 sees it pass at
# once. komira has no wait for a socket to take more bytes, so a blocked
# write polls again after `_WRITE_TICK_MS`.
#
# The listener serves any `Routes` (js_agent_service.routes): each request is
# handed to `Routes.serve` on the connection's thread, with its method, path,
# query, body and the host the client certificate names (none without one).
# The agent routes over the registry (`AgentRoutes`) are one; a server with
# job tables brings its own.
#
# `reload` swaps the server's certificate and key for the connections
# accepted after it (komira's `ServerTls.swap`, which also reads the client CA
# again); a reload that fails changes nothing. The TLS state sits behind a
# lock, so the reload and the accept thread never use it at once.
# =============================================================================

from std.memory import ArcPointer
from std.time import sleep

from async_rt.reactor.socket_setup import wait_readable
from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.io_lane import IoWork
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32, AtomicI64
from clock import Clock
from http_core.codec import HeadersParseOutcome, ParseLimits, parse_request_head
from http_core.codec.types import HttpMethod
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TLS_OUTCOME_ERROR,
    TlsConnection,
    client_cert_chain,
    tls_init,
)
from js_config.config import Limits
from js_server.drain import Drain, Running
from js_server.host_cert import host_of
from js_types.ids import HostId
from sync import Condvar, SpinMutex

from .refused import Reply
from .routes import BODY_LIMIT, Request, Routes


comptime AUTHORIZATION: StaticString = "authorization"
"""The header a request's `authorization` is read from (the parser's header
names are lowercase)."""
comptime ACCEPT_THREAD: StaticString = "js-agent-acc"
"""The name of the accept thread."""
comptime CONNECTION_LANE: StaticString = "js-agent-conn"
"""The name of the connection lane and of each of its threads."""
comptime _TICK_MS: Int = 50
comptime _WRITE_TICK_MS: Int = 1
comptime _NS_PER_MS = UInt64(1_000_000)
comptime _READ_CHUNK: Int = 16384
comptime _BACKLOG: Int32 = 128


def _deadline(now: UInt64, limit_ms: UInt64) -> UInt64:
    """`now` plus `limit_ms`, saturating."""
    if limit_ms > (UInt64.MAX - now) // _NS_PER_MS:
        return UInt64.MAX
    return now + limit_ms * _NS_PER_MS


def _power_of_two_at_least(n: Int) -> Int:
    var p = 1
    while p < n:
        p *= 2
    return p


def _reason(status: Int) -> StaticString:
    if status == 200:
        return "OK"
    if status == 400:
        return "Bad Request"
    if status == 401:
        return "Unauthorized"
    if status == 403:
        return "Forbidden"
    if status == 404:
        return "Not Found"
    if status == 405:
        return "Method Not Allowed"
    if status == 409:
        return "Conflict"
    if status == 411:
        return "Length Required"
    if status == 413:
        return "Payload Too Large"
    if status == 429:
        return "Too Many Requests"
    if status == 414:
        return "URI Too Long"
    if status == 431:
        return "Request Header Fields Too Large"
    if status == 501:
        return "Not Implemented"
    if status == 503:
        return "Service Unavailable"
    if status == 505:
        return "HTTP Version Not Supported"
    return "Error"


def _names(headers: String, name: String) -> Bool:
    """Whether the header lines `headers` (each ending `\\r\\n`) hold one
    named `name`, in the case it is written in."""
    return headers.startswith(name + ":") or ("\r\n" + name + ":") in headers


def answer_text(reply: Reply, close: Bool) -> String:
    """The HTTP/1.1 answer of `reply`: its status line, `Content-Type:
    application/json` when it has a body and its headers name no type of
    their own, `Content-Length`, its headers, `Allow: POST` on a 405 whose
    headers name no `Allow` of their own, and `Connection: close` when
    `close`."""
    var text = "HTTP/1.1 " + String(reply.status) + " " + String(_reason(reply.status)) + "\r\n"
    if reply.body.byte_length() > 0 and not _names(reply.headers, "Content-Type"):
        text += "Content-Type: application/json\r\n"
    text += "Content-Length: " + String(reply.body.byte_length()) + "\r\n"
    text += reply.headers
    if reply.status == 405 and not _names(reply.headers, "Allow"):
        text += "Allow: POST\r\n"
    if close:
        text += "Connection: close\r\n"
    return text + "\r\n" + reply.body


def method_name(method: HttpMethod) -> String:
    """The name of the methods the routes tell apart; `OTHER` for the rest."""
    if method.code == HttpMethod.post().code:
        return "POST"
    if method.code == HttpMethod.get().code:
        return "GET"
    return "OTHER"


struct _Tls(Movable):
    """The listener's TLS, behind its lock."""

    var mutex: SpinMutex
    var tls: ServerTls

    def __init__(out self, var tls: ServerTls):
        self.mutex = SpinMutex()
        self.tls = tls^


struct _Shared[R: Routes, C: Clock & Copyable](Copyable, Movable):
    """What the accept thread and every connection share."""

    var routes: Self.R
    var limits: Limits
    var clock: Self.C
    var requests: Drain
    var open: ArcPointer[_Open]  # the connections open
    var stop: ArcPointer[AtomicI32]  # 1 once `stop` was asked

    def __init__(
        out self,
        routes: Self.R,
        limits: Limits,
        clock: Self.C,
        requests: Drain,
    ):
        self.routes = routes.copy()
        self.limits = limits.copy()
        self.clock = clock.copy()
        self.requests = requests.copy()
        self.open = ArcPointer(_Open())
        self.stop = ArcPointer(AtomicI32(Int32(0)))


struct _Open(Movable):
    """The connections open, and the signal given each time one closes (and
    by `stop`), which the accept thread waits for while every place is
    taken."""

    var count: AtomicI64
    var freed: Condvar

    def __init__(out self):
        self.count = AtomicI64(Int64(0))
        self.freed = Condvar()


struct _Slot(Movable):
    """One of the listener's `max_connections` places, given back when the
    connection holding it is dropped, served or not."""

    var _open: ArcPointer[_Open]

    def __init__(out self, open: ArcPointer[_Open]):
        self._open = open
        _ = self._open[].count.fetch_add(Int64(1))

    def __deinit__(deinit self):
        _ = self._open[].count.fetch_sub(Int64(1))
        self._open[].freed.notify()


struct _Places(Movable):
    """A connection's two places, the drain's and the listener's. The
    connection keeps them behind a pointer and gives them back in `_close`:
    a place held in a field of the connection itself was measured to be
    given back once the lane ran the connection, before it closed."""

    var place: Optional[Running]
    var slot: Optional[_Slot]

    def __init__(out self, var place: Running, var slot: _Slot):
        self.place = Optional[Running](place^)
        self.slot = Optional[_Slot](slot^)


def head_refusal(head: HeadersParseOutcome) -> Optional[Reply]:
    """The answer of a request head the listener does not serve, after which
    the connection closes: the status komira's parser gives the head it
    refused (400, 414, 431, 501 or 505), 411 for a chunked body; none for a
    head it serves."""
    if not head.err.is_ok():
        return Reply.empty(Int(head.err.status))
    if head.is_chunked:
        return Reply.empty(411)
    return None


def _tick(outcome: UInt8) -> Int:
    """How long a wait for a blocked call polls before it tries again."""
    return _WRITE_TICK_MS if outcome == TLS_OUTCOME_BLOCKED_ON_WRITE else _TICK_MS


struct _Connection[R: Routes, C: Clock & Copyable](IoWork):
    """One accepted connection, served on a thread of the connection lane."""

    var shared: _Shared[Self.R, Self.C]
    var socket: Optional[TcpStream]
    var tls: Optional[TlsConnection]
    var places: ArcPointer[_Places]
    var fd: Int32
    var pending: List[UInt8]  # bytes read and not yet used
    var shaken: Bool  # the handshake finished

    def __init__(
        out self,
        shared: _Shared[Self.R, Self.C],
        var socket: TcpStream,
        var tls: TlsConnection,
        var place: Running,
        var slot: _Slot,
        fd: Int32,
    ):
        self.shared = shared.copy()
        self.socket = Optional[TcpStream](socket^)
        self.tls = Optional[TlsConnection](tls^)
        self.places = ArcPointer(_Places(place^, slot^))
        self.fd = fd
        self.pending = List[UInt8]()
        self.shaken = False

    def run(mut self) raises:
        try:
            self._serve()
        except:
            # A connection that cannot be served is closed; the client sees
            # its end.
            pass
        self._close()

    def _close(mut self):
        """Closes the connection (TLS first, then the socket) and gives its
        places back: the drain's, then the listener's. Only a connection
        whose handshake finished is sent TLS's close: one that did not is
        dropped with nothing sent, as the Rust server drops it (and s2n's
        shutdown of a handshake under way was measured to corrupt the
        heap)."""
        if self.tls:
            var tls = self.tls.take()
            if self.shaken:
                _ = tls.shutdown()
            _ = tls^
        if self.socket:
            _ = self.socket.take()
        self.places[].place = None
        self.places[].slot = None

    def _wait(self, outcome: UInt8, deadline: UInt64, idle: Bool = False) -> Bool:
        """Waits out a call that `outcome` says blocked: until the socket has
        bytes to read or a tick passed. False when the call failed, once the
        drain cut the connection, once `deadline` passed, or, for an `idle`
        connection (no request begun), once the drain began."""
        var now = self.shared.clock.now_ns()
        var drained = idle and self.shared.requests.draining()
        if outcome == TLS_OUTCOME_ERROR or drained or self.shared.requests.is_cut() or now >= deadline:
            return False
        var left = Int((deadline - now) // _NS_PER_MS) + 1
        try:
            _ = wait_readable(self.fd, Int32(-1), min(_tick(outcome), left))
        except:
            # A wait a signal broke off (komira does not retry it) ends the
            # turn early: the caller tries its call again, and the next turn
            # reads the deadline and the cut again.
            pass
        return True

    def _handshake(mut self) raises -> Bool:
        var deadline = _deadline(self.shared.clock.now_ns(), self.shared.limits.handshake_timeout_ms)
        while True:
            var outcome = self.tls.value().handshake()
            if outcome == TLS_OUTCOME_DONE:
                self.shaken = True
                return True
            if not self._wait(outcome, deadline):
                return False

    def _read_more(mut self, deadline: UInt64, idle: Bool = False) raises -> Bool:
        """Reads what the client sent into `pending`: False at its end, on
        an error, once `deadline` passed, once the drain cut the connection,
        or, while `idle`, once the drain began."""
        while True:
            var buf = List[UInt8](capacity=_READ_CHUNK)
            var got = self.tls.value().recv(buf, _READ_CHUNK)
            if got[0] == TLS_OUTCOME_DONE:
                for i in range(got[1]):
                    self.pending.append(buf[i])
                # No bytes is the client's end.
                return got[1] > 0
            if not self._wait(got[0], deadline, idle):
                return False

    def _send(mut self, text: String) raises -> Bool:
        """Sends `text` whole within the write timeout: False when it could
        not be."""
        var deadline = _deadline(self.shared.clock.now_ns(), self.shared.limits.write_timeout_ms)
        var data = text.as_bytes()
        var sent = 0
        while sent < len(data):
            var put = self.tls.value().send(data[sent:])
            if put[0] == TLS_OUTCOME_DONE:
                sent += put[1]
            elif not self._wait(put[0], deadline):
                return False
        return True

    def _drop_pending(mut self, n: Int):
        var rest = List[UInt8](capacity=len(self.pending) - n)
        for i in range(n, len(self.pending)):
            rest.append(self.pending[i])
        self.pending = rest^

    def _host(mut self) raises -> Optional[HostId]:
        """The host the client's certificate names; raises when it gave one
        that is not a host certificate."""
        var chain = client_cert_chain(self.tls.value())
        if len(chain) == 0:
            return Optional[HostId]()
        try:
            return Optional[HostId](host_of(Span(chain[0])))
        except fault:
            raise Error(String(fault))

    def _serve(mut self) raises:
        if not self._handshake():
            return
        var host = self._host()
        var served = UInt32(0)
        var limits = self.shared.limits.copy()
        while True:
            # The head: within the header timeout of the wait for it. An
            # idle connection closes once the drain began.
            var deadline = _deadline(self.shared.clock.now_ns(), limits.header_timeout_ms)
            var head = parse_request_head(Span(self.pending), ParseLimits.defaults())
            while head.err.is_need_more():
                if not self._read_more(deadline, len(self.pending) == 0):
                    return
                head = parse_request_head(Span(self.pending), ParseLimits.defaults())
            var refusal = head_refusal(head)
            if refusal:
                _ = self._send(answer_text(refusal.value(), True))
                return
            self._drop_pending(head.headers_end_off)
            var length = max(head.content_length, 0)
            var too_large = length > BODY_LIMIT
            var body = List[UInt8]()
            if not too_large:
                var read_by = _deadline(self.shared.clock.now_ns(), limits.read_timeout_ms)
                while len(self.pending) < length:
                    if not self._read_more(read_by):
                        return
                for i in range(length):
                    body.append(self.pending[i])
                self._drop_pending(length)
            served += 1
            var authorization = head.request.headers.get(String(AUTHORIZATION), String())
            var request = Request(
                method_name(head.request.method),
                head.request.path.copy(),
                body^,
                too_large,
                head.request.query_string.copy(),
                authorization^,
            )
            var reply = self.shared.routes.serve(request, host)
            var close = (
                too_large
                or head.connection_close
                or served >= limits.max_requests
                or self.shared.requests.draining()
            )
            if not self._send(answer_text(reply, close)) or close:
                return


struct _Accept[R: Routes, C: Clock & Copyable](ThreadBody):
    """The accept thread: it owns the listening socket and the connection
    lane."""

    var shared: _Shared[Self.R, Self.C]
    var listener: Optional[TcpListener]
    var tls: ArcPointer[_Tls]
    var lane: FixedLane[_Connection[Self.R, Self.C]]

    def __init__(
        out self,
        shared: _Shared[Self.R, Self.C],
        var listener: TcpListener,
        tls: ArcPointer[_Tls],
        var lane: FixedLane[_Connection[Self.R, Self.C]],
    ):
        self.shared = shared.copy()
        self.listener = Optional[TcpListener](listener^)
        self.tls = tls
        self.lane = lane^

    def _stopping(self) -> Bool:
        return self.shared.stop[].load() != 0

    def run(mut self) raises:
        var most = Int64(self.shared.limits.max_connections)
        var fd = self.listener.value().fd()
        while not self._stopping():
            if self.shared.open[].count.load() >= most:
                # Every place is taken: the next connection waits in the
                # backlog until one closes, whose signal (or `stop`'s) ends
                # this wait. A signal given before the wait is kept for it.
                _ = self.shared.open[].freed.wait_until(self.shared.clock, UInt64.MAX)
            elif self._readable(fd):
                var accepted = self.listener.value().try_accept()
                if not accepted.is_ready():
                    # An accept that failed (out of files, say), or one whose
                    # client went before it was taken, is tried again a tick
                    # later, not at once.
                    sleep(Float64(_TICK_MS) / 1000.0)
                elif not self._hand_over(Int32(accepted.value())):
                    break
        # Closing the listening socket refuses the connections that come
        # after the one the drain refused.
        self.listener = None

    def _readable(self, fd: Int32) -> Bool:
        """Whether a connection waits to be accepted, after at most a tick. A
        wait a signal broke off counts as none: the loop waits again."""
        try:
            return wait_readable(fd, Int32(-1), _TICK_MS)
        except:
            return False

    def _hand_over(mut self, fd: Int32) -> Bool:
        """Hands the connection `fd` to the lane, with its places: False,
        closing it, once the drain began. A connection whose TLS cannot be
        set up is closed."""
        var socket = TcpStream(fd)
        var place = self.shared.requests.admit()
        if not place:
            return False
        var slot = _Slot(self.shared.open)
        try:
            var tls = self._connection()
            tls.bind_fd(fd)
            # The lane has a thread for every place, so it takes the call; a
            # call it handed back would close the connection as it is dropped.
            _ = self.lane.submit(
                _Connection[Self.R, Self.C](self.shared, socket^, tls^, place.take(), slot^, fd), UInt64.MAX
            )
        except:
            pass
        return True

    def _connection(self) raises -> TlsConnection:
        ref cell = self.tls[]
        cell.mutex.lock()
        try:
            return cell.tls.connection()
        finally:
            cell.mutex.unlock()


struct AgentListener[R: Routes, C: Clock & Copyable](Movable):
    """The agent listener, accepting from its start until `stop`, or until
    the first connection that comes after the drain began. A listener
    dropped without `stop` leaves its accept thread running until then."""

    var _thread: Optional[NamedThread[_Accept[Self.R, Self.C]]]
    var _stop: ArcPointer[AtomicI32]
    var _open: ArcPointer[_Open]
    var _tls: ArcPointer[_Tls]
    var _port: UInt16

    def __init__(
        out self,
        *,
        var _thread: NamedThread[_Accept[Self.R, Self.C]],
        _stop: ArcPointer[AtomicI32],
        _open: ArcPointer[_Open],
        _tls: ArcPointer[_Tls],
        _port: UInt16,
    ):
        self._thread = Optional[NamedThread[_Accept[Self.R, Self.C]]](_thread^)
        self._stop = _stop
        self._open = _open
        self._tls = _tls
        self._port = _port

    @staticmethod
    def start(
        routes: Self.R,
        requests: Drain,
        limits: Limits,
        clock: Self.C,
        ip_be: UInt32,
        port: UInt16,
        cert_pem: String,
        key_pem: String,
        client_ca: Optional[String],
    ) raises -> Self:
        """Listens on `ip_be`:`port` (0: a port the kernel picks), serving
        `cert_pem` with `key_pem`, asking clients for a certificate that
        chains to the PEM file `client_ca` when one is given (none: no client
        certificate is asked for), and starts the accept thread and the
        connection lane. Raises what the TLS setup, the socket or a lane
        refuses."""
        tls_init()
        var alpn: List[String] = ["http/1.1"]
        var tls = ArcPointer(_Tls(ServerTls(cert_pem, key_pem, alpn, client_ca)))
        var listener = TcpListener.bind(ip_be, port, _BACKLOG)
        var bound = listener.local_port()
        var most = max(Int(limits.max_connections), 1)
        var lane = FixedLane[_Connection[Self.R, Self.C]](
            String(CONNECTION_LANE), most, _power_of_two_at_least(most)
        )
        var shared = _Shared[Self.R, Self.C](routes, limits, clock, requests)
        var stop = shared.stop
        var open = shared.open
        var thread = NamedThread[_Accept[Self.R, Self.C]](
            String(ACCEPT_THREAD), _Accept[Self.R, Self.C](shared, listener^, tls, lane^)
        )
        return Self(_thread=thread^, _stop=stop, _open=open, _tls=tls, _port=bound)

    def port(self) -> UInt16:
        """The port the listener is bound to."""
        return self._port

    def reload(self, cert_pem: String, key_pem: String) raises:
        """Serves `cert_pem` with `key_pem` to the connections accepted from
        now on, reading the client CA again. Raises, changing nothing, when
        the pair or the CA is refused."""
        ref cell = self._tls[]
        cell.mutex.lock()
        try:
            cell.tls.swap(cert_pem, key_pem)
            cell.mutex.unlock()
        except e:
            cell.mutex.unlock()
            raise e^

    def stop(mut self) raises:
        """Stops accepting and closes the listening socket, waiting for the
        accept thread to end. The connections open run on until they close
        or the drain cuts them."""
        self._stop[].store(Int32(1))
        # The accept thread may wait for a place to be given back.
        self._open[].freed.notify()
        if self._thread:
            var thread = self._thread.take()
            _ = thread.join()
