# =============================================================================
# test_routes.mojo: the three plain listeners on loopback, over raw sockets
# (js_lease_server.routes and js_lease_server.plain_port).
#
# The server is stepped on this thread a bounded number of times and the client
# is a non-blocking socket on the same thread; nothing sleeps.
#   * `/readyz` answers `starting`, `ready` and `draining` with the status of
#     each phase, and `/readyz/sizes` answers `nothing to teach` in all of them;
#   * `/healthz` answers `ok`; an unknown path is 404 and another method 405
#     with `Allow: GET`;
#   * `/metrics` answers the text format with the build line, and a listener
#     whose address is not private answers 404 (the scrape's peer rule);
#   * a drain ends an idle connection and returns when none is left.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from http_server.dispatch import RequestDispatcher

from js_config.address import SocketAddr
from js_config.config import Limits
from js_server_metrics import Build, Process, Recorder
from js_server_metrics.testing import known_procfs

from js_lease_server.gate import Gate, Phase
from js_lease_server.plain_port import PlainPort
from js_lease_server.routes import ListenRoutes, MetricsRoutes, ReadyRoutes
from js_lease_server.testing import Client, body_of, get

comptime _STEPS = 400
comptime _POLL_US = Int32(2_000)


def _addr(text: String) raises -> SocketAddr:
    return SocketAddr.parse(text)


def _ask[
    D: RequestDispatcher
](mut port: PlainPort[D, ManualClock], request: String) raises -> String:
    """The whole answer to `request`, stepping `port` until it arrives."""
    var client = Client(port.local_port())
    client.send(request)
    for _ in range(_STEPS):
        _ = port.step(_POLL_US)
        client.pull()
        if client.answered() or client.eof:
            break
    return client.text()


def _ready(gate: Gate) raises -> PlainPort[ReadyRoutes, ManualClock]:
    return PlainPort[ReadyRoutes, ManualClock](
        _addr("127.0.0.1:0"), Limits.default(), ReadyRoutes(gate), ManualClock()
    )


def test_the_readiness_route_says_each_phase_with_its_status() raises:
    """`/readyz` is 503 `starting`, 200 `ready`, then 503 `draining`."""
    var gate = Gate(Phase.Starting)
    var port = _ready(gate)
    var text = _ask(port, get("/readyz"))
    assert_true(text.startswith("HTTP/1.1 503 "), text)
    assert_equal(body_of(text), "starting")
    gate.set(Phase.Ready)
    text = _ask(port, get("/readyz"))
    assert_true(text.startswith("HTTP/1.1 200 "), text)
    assert_equal(body_of(text), "ready")
    gate.set(Phase.Draining)
    text = _ask(port, get("/readyz"))
    assert_true(text.startswith("HTTP/1.1 503 "), text)
    assert_equal(body_of(text), "draining")


def test_the_sizes_route_has_nothing_to_teach_in_every_phase() raises:
    """`/readyz/sizes` is 200 `nothing to teach` whatever the phase."""
    var gate = Gate(Phase.Starting)
    var port = _ready(gate)
    var text = _ask(port, get("/readyz/sizes"))
    assert_true(text.startswith("HTTP/1.1 200 "), text)
    assert_equal(body_of(text), "nothing to teach")
    gate.set(Phase.Draining)
    assert_equal(body_of(_ask(port, get("/readyz/sizes"))), "nothing to teach")


def test_an_unknown_path_is_404_and_another_method_is_405() raises:
    """A path the route does not have is 404; a POST to one it has is 405 with
    `Allow: GET`."""
    var port = _ready(Gate(Phase.Ready))
    assert_true(_ask(port, get("/nope")).startswith("HTTP/1.1 404 "))
    var post = "POST /readyz HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n\r\n"
    var text = _ask(port, post)
    assert_true(text.startswith("HTTP/1.1 405 "), text)
    assert_true("allow: GET" in text or "Allow: GET" in text, text)


def test_the_health_route_says_ok() raises:
    """`GET /healthz` is 200 `ok`; a POST is 405 and any other path 404."""
    var port = PlainPort[ListenRoutes, ManualClock](
        _addr("127.0.0.1:0"), Limits.default(), ListenRoutes(), ManualClock()
    )
    var text = _ask(port, get("/healthz"))
    assert_true(text.startswith("HTTP/1.1 200 "), text)
    assert_equal(body_of(text), "ok")
    var post = "POST /healthz HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n\r\n"
    assert_true(_ask(port, post).startswith("HTTP/1.1 405 "))
    assert_true(_ask(port, get("/v1/hosts")).startswith("HTTP/1.1 404 "))


def _metrics(bound: String) raises -> PlainPort[MetricsRoutes, ManualClock]:
    var routes = MetricsRoutes(
        _addr(bound), Recorder(), Process.start(known_procfs()), Build(String("9.9.9"), String("abc123"))
    )
    return PlainPort[MetricsRoutes, ManualClock](
        _addr("127.0.0.1:0"), Limits.default(), routes^, ManualClock()
    )


def test_a_scrape_answers_the_text_format_with_the_build_line() raises:
    """`GET /metrics` on a private address is 200 in the text format and ends
    with the build's `js_build_info`."""
    var port = _metrics("127.0.0.1:0")
    var text = _ask(port, get("/metrics"))
    assert_true(text.startswith("HTTP/1.1 200 "), text)
    assert_true("text/plain; version=0.0.4; charset=utf-8" in text, text)
    assert_true('js_build_info{version="9.9.9",commit="abc123"} 1' in text, text)
    assert_true("js_blocking_tasks_total 0" in text, text)


def test_metrics_answers_only_its_path_and_only_get() raises:
    """Another path is 404 and a POST to `/metrics` is 405."""
    var port = _metrics("127.0.0.1:0")
    assert_true(_ask(port, get("/healthz")).startswith("HTTP/1.1 404 "))
    var post = "POST /metrics HTTP/1.1\r\nHost: t\r\nContent-Length: 0\r\n\r\n"
    assert_true(_ask(port, post).startswith("HTTP/1.1 405 "))


def test_a_scrape_on_a_public_address_is_404() raises:
    """A listener whose own address is public is not a private peer: 404."""
    var port = _metrics("203.0.113.1:0")
    var text = _ask(port, get("/metrics"))
    assert_true(text.startswith("HTTP/1.1 404 "), text)


def test_a_drain_ends_an_idle_connection_and_returns() raises:
    """A drain closes the idle connection a client left open and returns 0
    (nothing had to be cut)."""
    var gate = Gate(Phase.Ready)
    var port = _ready(gate)
    var client = Client(port.local_port())
    client.send(get("/readyz"))
    for _ in range(_STEPS):
        _ = port.step(_POLL_US)
        client.pull()
        if client.answered():
            break
    assert_equal(port.connections(), 1)
    assert_equal(port.drain(ManualClock(), _POLL_US), 0)
    assert_equal(port.connections(), 0)


def main() raises:
    test_the_readiness_route_says_each_phase_with_its_status()
    test_the_sizes_route_has_nothing_to_teach_in_every_phase()
    test_an_unknown_path_is_404_and_another_method_is_405()
    test_the_health_route_says_ok()
    test_a_scrape_answers_the_text_format_with_the_build_line()
    test_metrics_answers_only_its_path_and_only_get()
    test_a_scrape_on_a_public_address_is_404()
    test_a_drain_ends_an_idle_connection_and_returns()
    print("test_routes: PASS")
