# =============================================================================
# standin.mojo: a stand-in of the lease server on loopback, for the tests of
# the session, the transport and the dispatch poll.
#
# A server on an I/O lane thread of komira's `async_rt` listens on 127.0.0.1
# at a port the kernel picks and serves one connection for each canned answer,
# in order: the TLS handshake with the test certificate of komira's http_core
# (`localhost`), asking for a client certificate that chains to the test CA,
# then one HTTP/1.1 request, read whole (its head and the body its
# `Content-Length` gives), then the canned answer with `Connection: close`. A
# `lost` answer closes the connection after the request is read, as a server
# that processed a message but whose reply never arrived. For each
# connection it records the path, the body and the client's leaf
# certificate.
#
# The certificates are the fixtures of komira's http_core, which a test's
# `test_data` puts in its directory: `root_ca.pem` signs the server's
# `leaf_cert.pem` and the client's `client_cert.pem`, so a transport trusts
# `CA_CERT` and presents `HOST_CERT` and `HOST_KEY`.
#
# The server's waits spin on non-blocking calls, each bounded by `_SPIN_CAP`
# tries, so a client that never comes ends the job with an error instead of
# a hang. No wait is on a time.
# =============================================================================

from std.pathlib import Path

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    client_cert_chain,
    tls_init,
)


comptime FIXTURES: StaticString = "src/http_core/tests/fixtures/tls/"
"""Where a test's `test_data` puts komira's TLS fixtures."""
comptime CA_CERT: StaticString = "src/http_core/tests/fixtures/tls/root_ca.pem"
"""The CA a transport trusts to reach the stand-in."""
comptime HOST_CERT: StaticString = "src/http_core/tests/fixtures/tls/client_cert.pem"
"""The host certificate a transport presents."""
comptime HOST_KEY: StaticString = "src/http_core/tests/fixtures/tls/client_key.pem"
"""The key of `HOST_CERT`."""
comptime _SPIN_CAP: Int = 1 << 26


@fieldwise_init
struct Canned(Copyable, Movable):
    """One answer of the stand-in: a status, the headers beside the body's
    length (each line ending `\\r\\n`) and the body; or, when `lost`, no
    answer at all."""

    var status: Int
    var headers: String
    var body: String
    var lost: Bool

    @staticmethod
    def json(status: Int, body: String) -> Canned:
        """An answer of `status` with the JSON text `body`."""
        return Canned(status, String("Content-Type: application/json\r\n"), body.copy(), False)

    @staticmethod
    def waiting(status: Int, retry_after: String, body: String) -> Canned:
        """An answer of `status` with the JSON text `body` and the
        `Retry-After` value `retry_after`."""
        return Canned(status, "Content-Type: application/json\r\nRetry-After: " + retry_after + "\r\n", body.copy(), False)

    @staticmethod
    def no_answer() -> Canned:
        """No answer: the connection is closed once the request is read."""
        return Canned(0, String(), String(), True)


@fieldwise_init
struct Heard(Copyable, Movable):
    """What the stand-in read on one connection."""

    # The request's path.
    var path: String
    # The request's body.
    var body: String
    # The DER of the client's leaf certificate; empty when none came.
    var client_leaf: List[UInt8]


def _fixture(name: String) raises -> String:
    return Path(String(FIXTURES) + name).read_text()


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("stand-in: accept failed, errno " + String(r.value()))
    raise Error("stand-in: no client connected")


def _handshake(mut conn: TlsConnection) -> Bool:
    for _ in range(_SPIN_CAP):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if outcome != TLS_OUTCOME_BLOCKED_ON_READ and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE:
            return False
    return False


def _content_length(head: String) -> Int:
    """The `Content-Length` of a request head; 0 when it has none."""
    var lines = head.split("\r\n")
    for line in lines:
        var text = String(line)
        var colon = text.find(":").or_else(-1)
        if colon > 0 and String(text[byte=0:colon]).lower() == "content-length":
            try:
                return Int(String(text[byte = colon + 1 : text.byte_length()]).strip())
            except:
                return 0
    return 0


def _read_request(mut conn: TlsConnection) raises -> Tuple[String, String]:
    """The path and the body of one request."""
    var got = String()
    var head_end = -1
    var wanted = -1
    for _ in range(_SPIN_CAP):
        if head_end < 0:
            head_end = got.find("\r\n\r\n").or_else(-1)
            if head_end >= 0:
                wanted = head_end + 4 + _content_length(String(got[byte=0:head_end]))
        if wanted >= 0 and got.byte_length() >= wanted:
            var request_line = String(got[byte = 0 : got.find("\r\n").or_else(-1)])
            var parts = request_line.split(" ")
            var path = String(parts[1]) if len(parts) > 1 else String()
            return (path^, String(got[byte = head_end + 4 : wanted]))
        var buf = List[UInt8](capacity=4096)
        var r = conn.recv(buf, 4096)
        if r[0] == TLS_OUTCOME_DONE:
            if r[1] == 0:
                raise Error("stand-in: the client closed before its request ended")
            got += String(unsafe_from_utf8=Span(buf)[0 : r[1]])
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
            raise Error("stand-in: the request could not be read")
    raise Error("stand-in: the request never ended")


def _send_all(mut conn: TlsConnection, text: String) raises:
    var data = text.as_bytes()
    var sent = 0
    for _ in range(_SPIN_CAP):
        if sent == len(data):
            return
        var r = conn.send(data[sent:])
        if r[0] == TLS_OUTCOME_DONE:
            sent += r[1]
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_WRITE:
            raise Error("stand-in: the answer could not be sent")
    raise Error("stand-in: the answer was never sent")


def _reason(status: Int) -> String:
    if status == 200:
        return "OK"
    return "Status"


struct _Serve(IoWork):
    """Serves one connection for each canned answer, one after another."""

    var listener: TcpListener
    var tls: ServerTls
    var answers: List[Canned]
    var heard: List[Heard]

    def __init__(out self, var listener: TcpListener, var tls: ServerTls, var answers: List[Canned]):
        self.listener = listener^
        self.tls = tls^
        self.answers = answers^
        self.heard = List[Heard]()

    def run(mut self) raises:
        for i in range(len(self.answers)):
            var canned = self.answers[i].copy()
            var fd = _accept(self.listener)
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not _handshake(conn):
                raise Error("stand-in: the handshake failed")
            var leaf = List[UInt8]()
            var chain = client_cert_chain(conn)
            if len(chain) > 0:
                leaf = chain[0].copy()
            var request = _read_request(conn)
            self.heard.append(Heard(request[0].copy(), request[1].copy(), leaf^))
            if not canned.lost:
                _send_all(
                    conn,
                    "HTTP/1.1 "
                    + String(canned.status)
                    + " "
                    + _reason(canned.status)
                    + "\r\n"
                    + canned.headers
                    + "Content-Length: "
                    + String(canned.body.byte_length())
                    + "\r\nConnection: close\r\n\r\n"
                    + canned.body,
                )
            _ = conn.shutdown()
            _ = conn^
            _ = socket^


def _noop_sink() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


struct StandIn(Movable):
    """The stand-in, serving on its lane until `finish`."""

    var _lane: PerCoreAsyncRuntime[NoopSink]
    var _ticket: Optional[IoTicket[_Serve]]
    var _port: UInt16

    def __init__(out self, var lane: PerCoreAsyncRuntime[NoopSink], var ticket: IoTicket[_Serve], port: UInt16):
        self._lane = lane^
        self._ticket = ticket^
        self._port = port

    @staticmethod
    def start(var answers: List[Canned]) raises -> StandIn:
        """A stand-in that serves `answers`, one connection each."""
        tls_init()
        var lane = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
        lane.attach_workers(1, _noop_sink, BACKEND_MOCK)
        lane.attach_io_workers(1, _noop_sink, BACKEND_MOCK)
        lane.start()
        var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
        var port = listener.local_port()
        var alpn: List[String] = ["http/1.1"]
        var tls = ServerTls(_fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), alpn, Optional[String](String(CA_CERT)))
        var sub = submit_blocking(lane.dispatcher(), _Serve(listener^, tls^, answers^))
        return StandIn(lane^, sub.take_ticket(), port)

    def url(self) -> String:
        """The `--server` of the stand-in: `https://localhost:<port>`."""
        return "https://localhost:" + String(self._port)

    def finish(mut self) raises -> List[Heard]:
        """Waits until every answer was served and gives what was heard; raises
        what went wrong on the server's side."""
        var ticket = self._ticket.take()
        var served = ticket^.wait()
        self._lane.shutdown()
        return served.heard.copy()
