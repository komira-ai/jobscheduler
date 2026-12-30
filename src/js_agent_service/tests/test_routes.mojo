# =============================================================================
# test_routes.mojo: the agent routes in process (js_agent_service.routes).
#
# The port of the route cases of tests/server/agents.rs and
# src/agent_api_overlap_tests.rs for a server with no job tables, on the
# registry of js_registry.testing (pool `builders`, a `ManualClock`, secrets
# 1, 2, ... in order). The connection's certificate names `farm-1`. The cases:
#   * no certificate: every route, an unknown path and a wrong method are 401
#     `{"error":"host-certificate-required"}`, byte for byte;
#   * with one: an unknown path is 404 and a GET of a route 405, no body;
#   * as the Rust agent port answers the status routes: a GET of `/v1/pools`
#     or `/status` is 404 with no body to a certified host and 401 to a
#     client with no certificate;
#   * a hello is welcomed (epoch 1, a 64-digit session, not cacheable) and a
#     heartbeat of the session gets the registry's empty reply;
#   * a body over 64 KiB is 413 `body-too-large` (exactly 64 KiB is read);
#     a body that does not decode is 400 with the route's code and never
#     echoes what it held;
#   * a hello's bad host id is 400 `invalid-hello`, a protocol range this
#     server does not speak 400 `unsupported-protocol` with `supported`;
#   * a message about another host than the certificate's is 403
#     `certificate-host-mismatch` on all three routes, and the other host is
#     never admitted;
#   * the registry's refusals: a heartbeat of a host never welcomed 409
#     `unknown-host`, of another epoch 409 `stale-epoch`, of another secret
#     403 `session-mismatch`;
#   * a dispatch poll is checked as a heartbeat (409 `unknown-host` before a
#     hello, 403 `session-mismatch` with a wrong secret), then answered 409
#     `dispatch-not-served`;
#   * the hello limit: the third hello of a burst of 2 is 429 `rate-limited`
#     with `Retry-After: 10`, before its body is read (an oversized one
#     included); a heartbeat is never limited.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_agent_service.refused import Reply
from js_agent_service.routes import AgentRoutes, BODY_LIMIT, HEARTBEAT_PATH, HELLO_PATH, Request
from js_config.config import HelloLimit
from js_registry import SequentialSessions
from js_registry.testing import Fixture, TestPlacer, fixture, hello, host
from js_types.ids import HostId
from js_wire import DISPATCH_PATH, DispatchPoll, Heartbeat, Hello, Phase, Welcome
from js_wire.protocol import ProtocolRange

comptime _Routes = AgentRoutes[TestPlacer, SequentialSessions, ManualClock]
comptime _REQUIRED: StaticString = '{"error":"host-certificate-required"}'
comptime _EMPTY_REPLY: StaticString = '{"commands":[],"result_acks":[],"taint_ack":false}'


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _routes(fx: Fixture) -> _Routes:
    return _Routes(fx.registry, HelloLimit(2, 10_000), fx.clock.copy())


def _farm() -> Optional[HostId]:
    return Optional[HostId](host("farm-1"))


def _post(routes: _Routes, path: StaticString, body: String) -> Reply:
    return routes.serve(Request("POST", String(path), _bytes(body), False), _farm())


def _of_agent(name: String) -> Hello:
    """The hello of `name` from one agent process: a second one, while the
    host is live, is that agent's new session, not another agent's
    (`host-live`)."""
    var h = hello(name)
    h.agent_process = Optional[String]("agent-1")
    return h^


def _welcome(routes: _Routes) raises -> Welcome:
    var reply = _post(routes, HELLO_PATH, _of_agent("farm-1").encode())
    assert_equal(reply.status, 200, reply.body)
    return Welcome.decode(reply.body)


def test_no_certificate_is_401_on_every_path() raises:
    """Without a certificate every route, an unknown path and a GET are 401
    with the exact body."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var paths: List[String] = [String(HELLO_PATH), String(HEARTBEAT_PATH), String(DISPATCH_PATH), "/v1/hosts/farm-1", "/nope"]
    for path in paths:
        for method in ["POST", "GET"]:
            var reply = routes.serve(Request(String(method), path.copy(), _bytes("{}"), False), Optional[HostId]())
            assert_equal(reply.status, 401, path)
            assert_equal(reply.body, String(_REQUIRED))
    var big = routes.serve(Request("POST", String(HELLO_PATH), List[UInt8](), True), Optional[HostId]())
    assert_equal(big.status, 401, "the certificate comes before the body's size")


def test_an_unknown_path_is_404_and_a_wrong_method_405() raises:
    """With a certificate, a path that is no route is 404 and a GET of a
    route is 405, both with no body."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var unknown = _post(routes, "/v1/agent/nope", "{}")
    assert_equal(unknown.status, 404)
    assert_equal(unknown.body, "")
    for path in [HELLO_PATH, HEARTBEAT_PATH, DISPATCH_PATH]:
        var wrong = routes.serve(Request("GET", String(path), List[UInt8](), False), _farm())
        assert_equal(wrong.status, 405)
        assert_equal(wrong.body, "")


def test_the_status_routes_are_not_on_the_agent_port() raises:
    """The port of the Rust case
    `the_status_routes_are_on_the_listen_port_only_and_need_no_token`, on the
    agent port: a GET of `/v1/pools` or `/status` with a host certificate
    finds no such route (404, no body), and without one is refused before
    routing (401 `host-certificate-required`)."""
    var fx = fixture(4)
    var routes = _routes(fx)
    for path in ["/v1/pools", "/status"]:
        var found = routes.serve(Request("GET", String(path), List[UInt8](), False), _farm())
        assert_equal(found.status, 404, String(path))
        assert_equal(found.body, "", String(path))
        assert_equal(found.headers, "", String(path))
        var refused = routes.serve(Request("GET", String(path), List[UInt8](), False), Optional[HostId]())
        assert_equal(refused.status, 401, String(path))
        assert_equal(refused.body, String(_REQUIRED), String(path))


def test_a_host_is_welcomed_and_heard() raises:
    """A hello is welcomed with epoch 1, a 64-digit session and no caching;
    a heartbeat of that session gets the empty reply."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var reply = _post(routes, HELLO_PATH, hello("farm-1").encode())
    assert_equal(reply.status, 200)
    assert_equal(reply.headers, "Cache-Control: no-store\r\nPragma: no-cache\r\n")
    var welcome = Welcome.decode(reply.body)
    assert_equal(welcome.epoch, UInt64(1))
    assert_equal(welcome.session.byte_length(), 64)
    var beat = Heartbeat("farm-1", 1, welcome.session.copy(), Phase.Serving)
    var heard = _post(routes, HEARTBEAT_PATH, beat.encode())
    assert_equal(heard.status, 200, heard.body)
    assert_equal(heard.body, String(_EMPTY_REPLY))
    assert_equal(heard.headers, "")


def test_oversized_and_malformed_bodies_get_fixed_codes() raises:
    """413 over 64 KiB on each route; 400 with the route's code for a body
    that does not decode, never echoing it; exactly 64 KiB is read. The
    hello limit is set past the hellos the case sends: its 429 comes before
    the body (`test_the_hello_limit_holds_before_the_body`)."""
    var fx = fixture(4)
    var routes = _Routes(fx.registry, HelloLimit(100, 10_000), fx.clock.copy())
    var codes: List[String] = ["invalid-hello", "invalid-heartbeat", "invalid-dispatch"]
    var paths: List[String] = [String(HELLO_PATH), String(HEARTBEAT_PATH), String(DISPATCH_PATH)]
    for i in range(len(paths)):
        var big = routes.serve(Request("POST", paths[i].copy(), List[UInt8](), True), _farm())
        assert_equal(big.status, 413)
        assert_equal(big.body, '{"error":"body-too-large"}')
        for bad in ["{nope-MARKER", "[]", "", '{"host_id":7}']:
            var reply = routes.serve(Request("POST", paths[i].copy(), _bytes(String(bad)), False), _farm())
            assert_equal(reply.status, 400, paths[i] + " " + String(bad))
            assert_equal(reply.body, '{"error":"' + codes[i] + '"}')
    # A body of exactly the limit is read, and refused for what it holds.
    var padded = '{"pad":"' + String("x") * (BODY_LIMIT - 10) + '"}'
    assert_equal(padded.byte_length(), BODY_LIMIT)
    var at_limit = _post(routes, HEARTBEAT_PATH, padded)
    assert_equal(at_limit.status, 400)


def test_a_hello_is_validated_before_use() raises:
    """A bad host id is 400 `invalid-hello`; an unsupported protocol range is
    400 `unsupported-protocol` with the range this server speaks; a session
    that is no token (a space in it) is 400 `invalid-heartbeat`."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var bad_id = _post(routes, HELLO_PATH, hello("Farm_1").encode())
    assert_equal(bad_id.status, 400)
    assert_equal(bad_id.body, '{"error":"invalid-hello"}')
    var h = hello("farm-1")
    h.protocol = ProtocolRange(2, 3)
    var ranged = _post(routes, HELLO_PATH, h.encode())
    assert_equal(ranged.status, 400)
    assert_equal(ranged.body, '{"error":"unsupported-protocol","supported":{"min":1,"max":1}}')
    var beat = Heartbeat("farm-1", 1, "not a secret", Phase.Serving)
    var bad_beat = _post(routes, HEARTBEAT_PATH, beat.encode())
    assert_equal(bad_beat.status, 400)
    assert_equal(bad_beat.body, '{"error":"invalid-heartbeat"}')


def test_another_host_than_the_certificates_is_403() raises:
    """A hello, a heartbeat and a poll about `farm-2` on `farm-1`'s
    certificate are 403, and `farm-2` is never admitted."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var welcome = _welcome(routes)
    var mismatch = '{"error":"certificate-host-mismatch"}'
    var other = _post(routes, HELLO_PATH, hello("farm-2").encode())
    assert_equal(other.status, 403)
    assert_equal(other.body, mismatch)
    var beat = Heartbeat("farm-2", 1, welcome.session.copy(), Phase.Serving)
    var other_beat = _post(routes, HEARTBEAT_PATH, beat.encode())
    assert_equal(other_beat.status, 403)
    assert_equal(other_beat.body, mismatch)
    var poll = DispatchPoll("farm-2", 1, welcome.session.copy())
    var other_poll = _post(routes, DISPATCH_PATH, poll.encode())
    assert_equal(other_poll.status, 403)
    assert_equal(other_poll.body, mismatch)
    assert_false(Bool(fx.registry.own_host(host("farm-2"))))
    assert_true(Bool(fx.registry.own_host(host("farm-1"))))


def test_the_registry_refusals_of_a_heartbeat() raises:
    """Never welcomed: 409 `unknown-host`; another epoch: 409 `stale-epoch`;
    another secret: 403 `session-mismatch`."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var secret = String("0") * 64
    var unknown = _post(routes, HEARTBEAT_PATH, Heartbeat("farm-1", 1, secret, Phase.Serving).encode())
    assert_equal(unknown.status, 409)
    assert_equal(unknown.body, '{"error":"unknown-host"}')
    var welcome = _welcome(routes)
    var stale = _post(routes, HEARTBEAT_PATH, Heartbeat("farm-1", 7, welcome.session.copy(), Phase.Serving).encode())
    assert_equal(stale.status, 409)
    assert_equal(stale.body, '{"error":"stale-epoch"}')
    var wrong = _post(routes, HEARTBEAT_PATH, Heartbeat("farm-1", 1, secret, Phase.Serving).encode())
    assert_equal(wrong.status, 403)
    assert_equal(wrong.body, '{"error":"session-mismatch"}')


def test_a_dispatch_poll_is_checked_then_not_served() raises:
    """Before a hello a poll is 409 `unknown-host`; with a wrong secret 403
    `session-mismatch`; with the session 409 `dispatch-not-served`."""
    var fx = fixture(4)
    var routes = _routes(fx)
    var secret = String("0") * 64
    var unknown = _post(routes, DISPATCH_PATH, DispatchPoll("farm-1", 1, secret).encode())
    assert_equal(unknown.status, 409)
    assert_equal(unknown.body, '{"error":"unknown-host"}')
    var welcome = _welcome(routes)
    var wrong = _post(routes, DISPATCH_PATH, DispatchPoll("farm-1", 1, secret).encode())
    assert_equal(wrong.status, 403)
    assert_equal(wrong.body, '{"error":"session-mismatch"}')
    var invalid = _post(routes, DISPATCH_PATH, DispatchPoll("Farm_1", 1, welcome.session.copy()).encode())
    assert_equal(invalid.status, 400)
    assert_equal(invalid.body, '{"error":"invalid-dispatch"}')
    var served = _post(routes, DISPATCH_PATH, DispatchPoll("farm-1", 1, welcome.session.copy()).encode())
    assert_equal(served.status, 409)
    assert_equal(served.body, '{"error":"dispatch-not-served"}')


def test_the_hello_limit_holds_before_the_body() raises:
    """The third hello of a burst of 2 is 429 with `Retry-After: 10`, an
    oversized one too; a heartbeat is not limited."""
    var fx = fixture(4)
    var routes = _routes(fx)
    _ = _welcome(routes)
    _ = _welcome(routes)
    var held = _post(routes, HELLO_PATH, hello("farm-1").encode())
    assert_equal(held.status, 429)
    assert_equal(held.body, '{"error":"rate-limited"}')
    assert_equal(held.headers, "Retry-After: 10\r\n")
    var big = routes.serve(Request("POST", String(HELLO_PATH), List[UInt8](), True), _farm())
    assert_equal(big.status, 429)
    fx.clock.advance_ns(UInt64(3000) * 1_000_000)
    var later = _post(routes, HELLO_PATH, hello("farm-1").encode())
    assert_equal(later.headers, "Retry-After: 7\r\n")
    var second = _post(routes, HELLO_PATH, "{nope")
    assert_equal(second.status, 429, "any hello counts, whatever its body")
    var beat = Heartbeat("farm-1", 2, String("0") * 64, Phase.Serving)
    for _ in range(4):
        var reply = _post(routes, HEARTBEAT_PATH, beat.encode())
        assert_equal(reply.status, 403, "a heartbeat is never held")


def main() raises:
    test_no_certificate_is_401_on_every_path()
    test_an_unknown_path_is_404_and_a_wrong_method_405()
    test_the_status_routes_are_not_on_the_agent_port()
    test_a_host_is_welcomed_and_heard()
    test_oversized_and_malformed_bodies_get_fixed_codes()
    test_a_hello_is_validated_before_use()
    test_another_host_than_the_certificates_is_403()
    test_the_registry_refusals_of_a_heartbeat()
    test_a_dispatch_poll_is_checked_then_not_served()
    test_the_hello_limit_holds_before_the_body()
    print("test_routes: PASS")
