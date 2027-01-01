# =============================================================================
# test_sender_https.mojo: one try of a callback against a TLS receiver on
# 127.0.0.1 at a port the kernel picks.
#
# The port of the inline tests of crates/js-callback/src/sender/tests.rs that
# need a receiver, with the receiver of sender/receiver.rs rebuilt on komira
# (the test authority is made with komira's `crypto.cert`: a CA, and a leaf
# for `hooks.test` signed by it; the server is komira's `ServerTls` on a lane
# thread, as komira's own test_client_tls_on_loopback.mojo serves). Every
# address comes from a fake resolver (it answers `127.0.0.1`), the rule admits
# loopback, and nothing is looked up.
#
# Ported, case for case:
#   * `the_request_is_a_bare_signed_post`
#   * `a_2xx_delivers` (200, 204, 299)
#   * `an_answers_body_is_never_read` (a reply that promises a megabyte and
#     sends none)
#   * `a_410_abandons` (410 abandons; 409 and 411 fail)
#   * `each_failure_is_retried_with_backoff`: 500, 503, 404, 300, a 307 and a
#     302 redirect (whose target is never dialled), a refused connection, a
#     certificate from another authority; a name that does not resolve and one
#     with no address are in test_sender_refusals.mojo
#   * `a_refused_certificate_is_an_abandoned_handshake`
#   * `the_sender_connects_only_to_a_checked_address`, by name, and
#     `a_name_that_turns_inward_is_refused_on_that_try`, with a receiver on
#     the tries that go through (the dial counts are in
#     test_sender_refusals.mojo)
# The receiver here answers a fixed number of connections and is read when its
# job ends (`_finish`), where Rust's receiver keeps a channel read at any time.
#
# Not ported, and why:
#   * the time limit reached against a receiver that never answers, which
#     races a real timeout (Rust's sender test gives a 200 ms limit): a test
#     may not wait on a clock;
#   * a delivery to a literal host (`https://127.0.0.1:<port>`): the
#     certificates komira issues carry DNS names and URIs only
#     (`CertificateTemplate`), so a certificate for the address `127.0.0.1`
#     cannot be made; the dial of a literal host is asserted in
#     test_sender_refusals.mojo;
#   * (held for the port, not a gap of the test) the first case compares the
#     headers whole, so it asks that the request carry no `user-agent`,
#     `accept`, `accept-encoding` or `content-type`, which Rust's ureq meets by
#     configuration; komira's request writer adds `User-Agent` unless the
#     caller gives one, so how the port meets this is the port's to settle, and
#     the test is not weakened for it;
#   * the log lines of `a_failure_reports_only_its_class` (see
#     test_sender_refusals.mojo).
# Header names go out in komira's case (`Host`, `Content-Length`), where
# ureq's are lower case, so the case compares the names in lower case.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from crypto.cert import (
    CertificateTemplate,
    KeyUsage,
    P256PrivateKey,
    certificate_self_sign,
    certificate_sign,
)
from encoding.pem import pem_encode
from http_client import TlsTrust
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    tls_init,
)

from js_callback import (
    IpAddr,
    AddressRule,
    CallbackAnswer,
    CallbackUrl,
    FailureClass,
    KernelTcpSource,
    Resolve,
    ResolveError,
    Sender,
    SigningKey,
    check_url,
)

comptime _HOST = "hooks.test"
comptime _ID = "AAECAwQFBgcICQoLDA0ODw"
comptime _TS = UInt64(1_798_761_600)
comptime _LIMIT_NS = UInt64(60_000_000_000)
# 2026-09-01 and 2046-09-01, in Unix seconds: the validity of the test
# certificates.
comptime _NOT_BEFORE = Int64(1788220800)
comptime _NOT_AFTER = Int64(2419372800)
# The server's waits spin on non-blocking calls; this bounds each one, so a
# client that never comes ends the job with an error instead of a hang.
comptime _SPIN_CAP = 1 << 26


def _ip(text: String) raises -> IpAddr:
    var found = IpAddr.parse(text)
    if not found:
        raise Error("not an address: " + text)
    return found.value().copy()


# ------------------------------------------------------------------ resolver


struct _Lookups(Movable):
    var answers: List[List[IpAddr]]
    var asked: List[String]

    def __init__(out self, var answers: List[List[IpAddr]]):
        self.answers = answers^
        self.asked = List[String]()


struct _Names(Resolve, Copyable, Movable):
    """A fake resolver: answers each lookup with the next of its answers (the
    last one again once they run out) and records every name asked. A copy
    shares what the original keeps."""

    var _state: ArcPointer[_Lookups]

    def __init__(out self, var answers: List[List[IpAddr]]):
        self._state = ArcPointer[_Lookups](_Lookups(answers^))

    def __init__(out self, *, copy: Self):
        self._state = copy._state

    def asked(self) -> List[String]:
        ref state = self._state[]
        return state.asked.copy()

    def resolve(
        mut self, host: String, within_ns: UInt64
    ) raises ResolveError -> List[IpAddr]:
        _ = within_ns
        ref state = self._state[]
        state.asked.append(host)
        var at = len(state.asked) - 1
        if at > len(state.answers) - 1:
            at = len(state.answers) - 1
        return state.answers[at].copy()


def _at(texts: List[String]) raises -> List[IpAddr]:
    var found = List[IpAddr]()
    for ref text in texts:
        found.append(_ip(text))
    return found^


def _loopback() raises -> _Names:
    """A resolver that answers every lookup with `127.0.0.1`."""
    var answers = List[List[IpAddr]]()
    answers.append(_at(["127.0.0.1"]))
    return _Names(answers^)


# ----------------------------------------------------------------- authority


struct _Authority(Movable):
    """A certificate authority of a test's own."""

    var key: P256PrivateKey
    var cert: List[UInt8]

    def __init__(out self) raises:
        var key = P256PrivateKey.generate()
        var template = CertificateTemplate(1, _NOT_BEFORE, _NOT_AFTER, "Callback test CA")
        template.is_ca = True
        template.path_len = Optional[Int](0)
        template.key_usage = KeyUsage(False, True, True)
        var cert = certificate_self_sign(template, key)
        self.key = key^
        self.cert = cert^

    def trust(self) raises -> TlsTrust:
        """The trust a sender that trusts this authority alone takes."""
        return TlsTrust(pem=pem_encode("CERTIFICATE", Span(self.cert)))

    def server_tls(self) raises -> ServerTls:
        """A server configuration with a certificate for `hooks.test`."""
        var leaf_key = P256PrivateKey.generate()
        var template = CertificateTemplate(2, _NOT_BEFORE, _NOT_AFTER, _HOST)
        template.dns_names.append(_HOST)
        template.key_usage = KeyUsage(True, False, False)
        template.server_auth = True
        var spki = leaf_key.public_key_der()
        var cert = certificate_sign(template, Span(spki), self.key, Span(self.cert))
        var alpn: List[String] = ["http/1.1"]
        return ServerTls(
            pem_encode("CERTIFICATE", Span(cert)),
            leaf_key.pkcs8_pem(),
            alpn,
            Optional[String](),
        )


# ------------------------------------------------------------------ receiver


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def _lane() raises -> PerCoreAsyncRuntime[NoopSink]:
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("test server: accept failed, errno " + String(r.value()))
    raise Error("test server: no client connected")


def _handshake(mut conn: TlsConnection) -> Bool:
    for _ in range(_SPIN_CAP):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if (
            outcome != TLS_OUTCOME_BLOCKED_ON_READ
            and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE
        ):
            return False
    return False


def _read_request_head(mut conn: TlsConnection) raises -> String:
    var got = String()
    for _ in range(_SPIN_CAP):
        if got.find("\r\n\r\n").or_else(-1) >= 0:
            return got
        var buf = List[UInt8](capacity=4096)
        var r = conn.recv(buf, 4096)
        if r[0] == TLS_OUTCOME_DONE:
            if r[1] == 0:
                raise Error("test server: the client closed before its request")
            got += String(unsafe_from_utf8=Span(buf)[0 : r[1]])
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
            raise Error("test server: the request could not be read")
    raise Error("test server: the request never ended")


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
            raise Error("test server: the answer could not be sent")
    raise Error("test server: the answer was never sent")


struct _Held(Movable):
    """One connection the receiver keeps open until its job ends, so a reply
    that promises a body it never sends holds the sender until it has what it
    needs."""

    var conn: TlsConnection
    var socket: TcpStream

    def __init__(out self, var conn: TlsConnection, var socket: TcpStream):
        self.conn = conn^
        self.socket = socket^


struct _Receiver(IoWork):
    """Takes `connections` connections one after another. A connection whose
    handshake fails is counted as abandoned; one that completes is read for its
    request head, answered with the next of `replies` (the last again once they
    run out), written byte for byte, and held."""

    var listener: TcpListener
    var tls: ServerTls
    var replies: List[String]
    var connections: Int
    var heads: List[String]
    var abandoned: Int
    var held: List[_Held]

    def __init__(
        out self,
        var listener: TcpListener,
        var tls: ServerTls,
        var replies: List[String],
        connections: Int,
    ):
        self.listener = listener^
        self.tls = tls^
        self.replies = replies^
        self.connections = connections
        self.heads = List[String]()
        self.abandoned = 0
        self.held = List[_Held]()

    def run(mut self) raises:
        var answered = 0
        for _ in range(self.connections):
            var fd = _accept(self.listener)
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not _handshake(conn):
                # A sender that gave up during the handshake sent no request.
                self.abandoned += 1
                continue
            self.heads.append(_read_request_head(conn))
            var at = answered
            if at > len(self.replies) - 1:
                at = len(self.replies) - 1
            _send_all(conn, self.replies[at])
            answered += 1
            self.held.append(_Held(conn^, socket^))


struct _Running(Movable):
    """A receiver being served: the port it listens on, and its job."""

    var port: Int
    var ticket: Optional[IoTicket[_Receiver]]

    def __init__(out self, port: Int, var ticket: IoTicket[_Receiver]):
        self.port = port
        self.ticket = Optional[IoTicket[_Receiver]](ticket^)


struct _Seen(Movable):
    """What a receiver saw by the time its job ended."""

    var heads: List[String]
    var abandoned: Int

    def __init__(out self, var heads: List[String], abandoned: Int):
        self.heads = heads^
        self.abandoned = abandoned


def _listen() raises -> TcpListener:
    """A listener on 127.0.0.1 at a port the kernel picks."""
    return TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))


def _start(
    mut lane: PerCoreAsyncRuntime[NoopSink],
    authority: _Authority,
    replies: List[String],
    connections: Int,
) raises -> _Running:
    """A receiver whose certificate `authority` signed, answering its first
    connection with `replies[0]`, its second with `replies[1]`, and every later
    one with the last reply; its job ends after `connections` connections."""
    tls_init()
    var listener = _listen()
    var port = Int(listener.local_port())
    var sub = submit_blocking(
        lane.dispatcher(),
        _Receiver(listener^, authority.server_tls(), replies.copy(), connections),
    )
    return _Running(port, sub.take_ticket())


def _finish(var running: _Running) raises -> _Seen:
    """Waits for the receiver's job and gives what it saw."""
    var ticket = running.ticket.take()
    var server = ticket^.wait()
    return _Seen(server.heads.copy(), server.abandoned)


def _status(code: Int) -> String:
    """A reply with `code` and an empty body."""
    return "HTTP/1.1 " + String(code) + " X\r\ncontent-length: 0\r\n\r\n"


def _redirect(code: Int, port: Int) -> String:
    return (
        "HTTP/1.1 "
        + String(code)
        + " X\r\nlocation: https://"
        + _HOST
        + ":"
        + String(port)
        + "/moved\r\ncontent-length: 0\r\n\r\n"
    )


def _replies(*texts: String) -> List[String]:
    var out = List[String]()
    for text in texts:
        out.append(text.copy())
    return out^


# --------------------------------------------------------------------- sender


def _key() raises -> SigningKey:
    var bytes = List[UInt8]()
    for i in range(32):
        bytes.append(UInt8(i))
    return SigningKey.new(bytes^)


def _url(host: String, port: Int, path: String) raises -> CallbackUrl:
    return check_url("https://" + host + ":" + String(port) + path)


def _sender(
    names: _Names, trust: TlsTrust
) raises -> Sender[_Names, KernelTcpSource]:
    """A sender with a 60 s limit, the tests' rule (loopback admitted), `names`,
    and `trust` as its only roots."""
    return Sender(
        _LIMIT_NS,
        AddressRule(List[IpAddr]()).admit_loopback(),
        names.copy(),
        trust.copy(),
        KernelTcpSource(),
    )


def _send(mut sender: Sender[_Names, KernelTcpSource], url: CallbackUrl) raises -> CallbackAnswer:
    return sender.send(url, _key(), _ID, _TS)


def _failed() -> CallbackAnswer:
    return CallbackAnswer.Failed(FailureClass.Failed)


def _refused() -> CallbackAnswer:
    return CallbackAnswer.Failed(FailureClass.RefusedAddress)


def _lines(head: String) -> List[String]:
    """The non-empty lines of a request head."""
    var out = List[String]()
    for part in head.split("\r\n"):
        if part.byte_length() > 0:
            out.append(String(part))
    return out^


def _lower_name(line: String) -> String:
    """`line`, a header line, with its name in lower case."""
    var parts = line.split(": ", 1)
    if len(parts) < 2:
        return line
    return String(parts[0]).lower() + ": " + String(parts[1])


# ------------------------------------------------------------------ the cases


def test_the_request_is_a_bare_signed_post() raises:
    """Asserts the whole request a receiver reads, by exact equality: the
    request line (POST, the URL's path and query) and the set of header lines,
    which is `content-length: 0`, `host` and the three Standard Webhooks
    headers, the signature being the reference value a separate HMAC
    implementation computed. Catches a body, a content type, a user agent or an
    accept header sent along, a header holding anything of the job, and a
    signature over another text."""
    var authority = _Authority()
    var lane = _lane()
    var receiver = _start(lane, authority, _replies(_status(200)), 1)
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var answer = _send(sender, _url(_HOST, port, "/js-done/ref-7?x=1"))
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_true(answer == CallbackAnswer.Delivered())
    assert_equal(len(seen.heads), 1)
    var lines = _lines(seen.heads[0])
    assert_equal(lines[0], "POST /js-done/ref-7?x=1 HTTP/1.1")
    var expected: List[String] = [
        "content-length: 0",
        "host: " + _HOST + ":" + String(port),
        "webhook-id: " + _ID,
        "webhook-signature: v1,LnmnFoYopwXHnsZ0Wh/Xiu8raPGSGuBjRcb43YsTs6M=",
        "webhook-timestamp: " + String(_TS),
    ]
    assert_equal(len(lines), 1 + len(expected))
    var got = List[String]()
    for i in range(1, len(lines)):
        got.append(_lower_name(lines[i]))
    for ref line in expected:
        var found = False
        for ref one in got:
            if one == line:
                found = True
        assert_true(found, "missing header line: " + line)


def test_a_2xx_delivers() raises:
    """Asserts that 200, 204 and 299 each deliver, one request each. Catches a
    2xx other than 200 read as a failure, and a delivery that sends twice."""
    var authority = _Authority()
    var lane = _lane()
    var receiver = _start(
        lane, authority, _replies(_status(200), _status(204), _status(299)), 3
    )
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var url = _url(_HOST, port, "/")
    for _ in range(3):
        assert_true(_send(sender, url) == CallbackAnswer.Delivered())
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_equal(len(seen.heads), 3)


def test_an_answers_body_is_never_read() raises:
    """Asserts that an answer of 200 that promises a megabyte of body and never
    sends a byte of it delivers (the receiver keeps the connection open, so a
    sender that read the body would wait on it until its limit and fail).
    Catches a sender that reads, or drains, the answer's body."""
    var authority = _Authority()
    var lane = _lane()
    var promised = String("HTTP/1.1 200 X\r\ncontent-length: 1000000\r\n\r\n")
    var receiver = _start(lane, authority, _replies(promised), 1)
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var answer = _send(sender, _url(_HOST, port, "/"))
    _ = _finish(receiver^)
    lane.shutdown()
    assert_true(answer == CallbackAnswer.Delivered())


def test_a_410_abandons() raises:
    """Asserts that 410 abandons, and that its neighbours 409 and 411 fail.
    Catches a 4xx range read as abandoned, and a 410 tried again."""
    var authority = _Authority()
    var lane = _lane()
    var receiver = _start(
        lane, authority, _replies(_status(410), _status(409), _status(411)), 3
    )
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var url = _url(_HOST, port, "/")
    var first = _send(sender, url)
    var second = _send(sender, url)
    var third = _send(sender, url)
    _ = _finish(receiver^)
    lane.shutdown()
    assert_true(first == CallbackAnswer.Abandoned())
    assert_true(second == _failed())
    assert_true(third == _failed())


def test_each_other_status_and_a_redirect_is_the_class_failed() raises:
    """Asserts that 500, 503, 404, 300, a 307 and a 302 redirect (whose target
    receives no connection at all) are each the class `failed`, which the store
    tries again after its doubling wait (`js-jobs`, `answer_callback`), and
    that each reached the receiver once. Catches a redirect followed, and a
    failure read as delivered."""
    var authority = _Authority()
    var lane = _lane()
    # The redirects' target: bound, never served. A connection made to it would
    # sit in its accept queue, where `try_accept` finds it.
    var target = _listen()
    var target_port = Int(target.local_port())
    var replies = _replies(
        _status(500),
        _status(503),
        _status(404),
        _status(300),
        _redirect(307, target_port),
        _redirect(302, target_port),
    )
    var receiver = _start(lane, authority, replies, 6)
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var url = _url(_HOST, port, "/")
    var wrong = String("")
    for i in range(6):
        if not (_send(sender, url) == _failed()):
            wrong += String(i) + " "
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_equal(wrong, "")
    assert_equal(len(seen.heads), 6)
    assert_false(target.try_accept().is_ready())


def test_a_refused_connection_and_a_certificate_of_another_authority_fail() raises:
    """Asserts that a connection refused (a port no one listens on) and a
    certificate from another authority are the class `failed`, and that the
    receiver whose certificate was refused read no request. Catches a refused
    connection read as a refused address, and a certificate trusted that the
    sender does not hold."""
    var authority = _Authority()
    var stranger = _Authority()
    var lane = _lane()
    var closed = _listen()
    var closed_port = Int(closed.local_port())
    _ = closed^
    var receiver = _start(lane, stranger, _replies(_status(200)), 1)
    var port = receiver.port
    var sender = _sender(_loopback(), authority.trust())
    var no_one = _send(sender, _url(_HOST, closed_port, "/"))
    var other = _send(sender, _url(_HOST, port, "/"))
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_true(no_one == _failed())
    assert_true(other == _failed())
    assert_equal(len(seen.heads), 0)
    assert_equal(seen.abandoned, 1)


def test_a_refused_certificate_is_an_abandoned_handshake() raises:
    """Asserts that a receiver counts a connection whose sender refused its
    certificate as one abandoned handshake with no request, and then answers the
    next sender's request: a sender that trusts the receiver's authority sends
    after the refused one. Catches a receiver that counts nothing for a
    handshake that ended, one that reads it as a request, and one that stops
    accepting after it."""
    var authority = _Authority()
    var other = _Authority()
    var lane = _lane()
    var receiver = _start(lane, other, _replies(_status(200)), 2)
    var port = receiver.port
    var url = _url(_HOST, port, "/")
    var refusing = _sender(_loopback(), authority.trust())
    var trusting = _sender(_loopback(), other.trust())
    var refused = _send(refusing, url)
    var trusted = _send(trusting, url)
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_true(refused == _failed())
    assert_true(trusted == CallbackAnswer.Delivered())
    assert_equal(seen.abandoned, 1)
    assert_equal(len(seen.heads), 1)


def test_a_name_that_turns_inward_is_refused_on_that_try_and_delivers_on_the_rest() raises:
    """Asserts that a name that answers loopback, then the metadata address,
    then both, then loopback again is resolved again at each try and refused on
    exactly the tries whose answer holds a denied address, which send nothing,
    while the tries that are let through are delivered to the receiver. Catches
    a sender that caches the first answer (DNS rebinding), and one that checks
    a name once and connects to it again later."""
    var authority = _Authority()
    var lane = _lane()
    var receiver = _start(lane, authority, _replies(_status(200)), 2)
    var port = receiver.port
    var answers = List[List[IpAddr]]()
    answers.append(_at(["127.0.0.1"]))
    answers.append(_at(["169.254.169.254"]))
    answers.append(_at(["127.0.0.1", "169.254.169.254"]))
    answers.append(_at(["127.0.0.1"]))
    var names = _Names(answers^)
    var sender = _sender(names, authority.trust())
    var url = _url(_HOST, port, "/")
    var first = _send(sender, url)
    var second = _send(sender, url)
    var third = _send(sender, url)
    var fourth = _send(sender, url)
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_true(first == CallbackAnswer.Delivered())
    assert_true(second == _refused())
    assert_true(third == _refused())
    assert_true(fourth == CallbackAnswer.Delivered())
    assert_equal(len(seen.heads), 2)
    var asked = names.asked()
    assert_equal(len(asked), 4)
    for ref name in asked:
        assert_equal(name, _HOST)


def test_a_try_goes_to_the_address_the_resolver_gave_and_the_rule_admitted() raises:
    """Asserts that a try to a name is asked once of the resolver and delivered
    to the receiver at the address it answered, and that an answer holding one denied address among admitted ones refuses
    the whole try before any connection. Catches a sender that resolves the
    name a second way, one that connects to an unchecked address, and one that
    skips the denied address and uses the rest."""
    var authority = _Authority()
    var lane = _lane()
    var receiver = _start(lane, authority, _replies(_status(200)), 1)
    var port = receiver.port
    var answers = List[List[IpAddr]]()
    answers.append(_at(["127.0.0.1"]))
    answers.append(_at(["127.0.0.1", "169.254.169.254"]))
    var names = _Names(answers^)
    var sender = _sender(names, authority.trust())
    var by_name = _send(sender, _url(_HOST, port, "/"))
    var one_denied = _send(sender, _url(_HOST, port, "/"))
    var seen = _finish(receiver^)
    lane.shutdown()
    assert_true(by_name == CallbackAnswer.Delivered())
    assert_true(one_denied == _refused())
    assert_equal(len(seen.heads), 1)
    assert_equal(len(names.asked()), 2)


def main() raises:
    test_the_request_is_a_bare_signed_post()
    test_a_2xx_delivers()
    test_an_answers_body_is_never_read()
    test_a_410_abandons()
    test_each_other_status_and_a_redirect_is_the_class_failed()
    test_a_refused_connection_and_a_certificate_of_another_authority_fail()
    test_a_refused_certificate_is_an_abandoned_handshake()
    test_a_name_that_turns_inward_is_refused_on_that_try_and_delivers_on_the_rest()
    test_a_try_goes_to_the_address_the_resolver_gave_and_the_rule_admitted()
    print("test_sender_https: PASS")
