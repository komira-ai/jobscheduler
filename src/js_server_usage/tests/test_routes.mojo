# =============================================================================
# test_routes.mojo: the usage read routes, answered from a usage side over a
# store.
#
# New tests, in the manner of the tests of the routes in
# crates/js-lease-server/tests/server/usage.rs that need no listener (the rows, the
# keys, the strict reading of ids and queries, the 503 of a failing store, the
# methods): the Rust server answers them behind its client token, which this
# package does not check.
#
# Catches: a failure answered as an empty result (a quiet node and a broken store
# looking alike); an error or a log line that repeats the request, which would carry
# a client's text into the logs; a wrong method or path answered as if it were a
# read; a key never seen answered with a profile; a HEAD that sends a body.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_jobs import RandomIds
from js_state import Fake
from js_usage.testkit import Wrapped, host

from js_server_usage.hub import Usage
from js_server_usage.node_usage import NodeUsage
from js_server_usage.report import Line
from js_server_usage.routes import UsageReply, UsageRoutes
from js_server_usage.testing import (
    SharedRig,
    finished,
    limits,
    profile,
    reading,
    shared_rig,
)

comptime Sink = NodeUsage[Wrapped[Fake], RandomIds]
comptime NOW: UInt64 = 101


def _routes(r: SharedRig) -> UsageRoutes[Sink]:
    """The routes over the usage side of the rig's sink, made at minute 100."""
    return UsageRoutes[Sink](
        ArcPointer[Usage[Sink]](Usage[Sink](r.sink.copy(), limits(), 100))
    )


def _get(routes: UsageRoutes[Sink], target: String) -> UsageReply:
    """The reply to a GET of `target` at minute `NOW`."""
    var reply = routes.serve("GET", target, NOW)
    if not reply:
        return UsageReply(
            status=0,
            body=String(),
            content_type=String(),
            allow=Optional[String](),
            log=List[Line](),
        )
    return reply.take()


def _two_minutes(r: SharedRig) raises:
    """Stores the minutes 100 and 101 of `h1`."""
    var h1 = host("h1")
    _ = r.sink[].observe(h1, 1, reading(1, 10, 10), limits(), 100)
    _ = r.sink[].observe(h1, 1, reading(2, 20, 15), limits(), 100)
    _ = r.sink[].observe(h1, 1, reading(3, 30, 20), limits(), 101)
    _ = r.sink[].flush(102)


def _row(minute: Int) -> String:
    """The JSON of the stored row of `minute`: 500 millicores, 4096 bytes, one
    lease."""
    return (
        '{"minute":'
        + String(minute)
        + ',"cpu_millis":500,"ws_bytes":4096,"leases":1}'
    )


def test_a_node_request_answers_the_rows_page() raises:
    var r = shared_rig()
    _two_minutes(r)
    var routes = _routes(r)
    var reply = _get(routes, "/v1/usage/nodes/h1")
    assert_equal(reply.status, 200)
    assert_equal(reply.content_type, "application/json")
    assert_equal(len(reply.log), 0)
    assert_equal(
        reply.body,
        '{"host":"h1","from":42,"to":101,"rows":['
        + _row(100)
        + ","
        + _row(101)
        + '],"next":null}',
    )
    var one = _get(routes, "/v1/usage/nodes/h1?from=101&to=101")
    assert_equal(
        one.body,
        '{"host":"h1","from":101,"to":101,"rows":[' + _row(101) + '],"next":null}',
    )
    var nobody = _get(routes, "/v1/usage/nodes/nobody")
    assert_equal(nobody.status, 200)
    assert_equal(
        nobody.body, '{"host":"nobody","from":42,"to":101,"rows":[],"next":null}'
    )


def test_a_key_request_answers_the_profile_or_unknown_key() raises:
    var r = shared_rig()
    var routes = _routes(r)
    var missing = _get(routes, "/v1/usage/keys/est.row-1")
    assert_equal(missing.status, 404)
    assert_equal(missing.body, '{"error":"unknown-key"}')
    var key = profile("est.row-1")
    finished(r.sink[], key, 10)
    var two = _get(routes, "/v1/usage/keys/est.row-1")
    assert_equal(two.status, 200)
    assert_equal(
        two.body,
        '{"key":"est.row-1","runs":1,"curve":null,"last_used_day":0,"stale":false}',
    )
    finished(r.sink[], key, 11)
    finished(r.sink[], key, 12)
    var three = _get(routes, "/v1/usage/keys/est.row-1")
    assert_equal(three.status, 200)
    assert_true(
        three.body.startswith(
            '{"key":"est.row-1","runs":3,"curve":[{"minute":0,"cores_milli":1500,'
        )
    )
    assert_true(three.body.endswith(',"last_used_day":0,"stale":false}'))


def test_ids_keys_and_queries_are_read_strictly_and_never_echoed() raises:
    var r = shared_rig()
    var routes = _routes(r)
    var bad_ids = List[String]()
    for id in ["..", ".", "%2e", "%2e%2e", "a/b", "a%2fb", "UPPER", "Zq9Leak"]:
        bad_ids.append(String(id))
    bad_ids.append(String("a") * 64)
    for i in range(len(bad_ids)):
        var reply = _get(routes, "/v1/usage/nodes/" + bad_ids[i])
        assert_equal(reply.status, 400)
        assert_equal(
            reply.body,
            '{"error":"bad-request","reason":"not a valid host id"}',
        )
    for key in ["..", ".", ".hidden", "-x", "%2e", "a/b", "UPPER", "Zq9Leak"]:
        var reply = _get(routes, "/v1/usage/keys/" + String(key))
        assert_equal(reply.status, 400)
        assert_equal(
            reply.body, '{"error":"bad-request","reason":"not a valid key"}'
        )
    for query in [
        "from=Zq9Leak",
        "to=Zq9Leak",
        "Zq9Leak=1",
        "from=1&from=2",
        "from=-1",
        "from=",
        "from",
    ]:
        var reply = _get(routes, "/v1/usage/nodes/h1?" + String(query))
        assert_equal(reply.status, 400)
        assert_equal(
            reply.body,
            '{"error":"bad-request","reason":"the query takes from=<minute> and'
            ' to=<minute>, once each"}',
        )
    var backwards = _get(routes, "/v1/usage/nodes/h1?from=5&to=4")
    assert_equal(backwards.status, 400)
    assert_equal(
        backwards.body, '{"error":"bad-request","reason":"to is before from"}'
    )
    assert_equal(_get(routes, "/v1/usage/nodes/" + String("a") * 63).status, 200)
    assert_equal(_get(routes, "/v1/usage/keys/" + String("k") * 128).status, 404)
    assert_equal(_get(routes, "/v1/usage/keys/" + String("k") * 129).status, 400)


def test_a_failing_store_is_a_503_that_says_nothing_of_the_request() raises:
    var r = shared_rig()
    var routes = _routes(r)
    r.flaky.set_fail_scan(True)
    var nodes = _get(routes, "/v1/usage/nodes/h1?from=7")
    assert_equal(nodes.status, 503)
    assert_equal(nodes.body, '{"error":"usage-unavailable"}')
    assert_equal(len(nodes.log), 1)
    assert_true(
        nodes.log[0].rendered().startswith(
            "ERROR cannot read the usage store error=usage store: "
        )
    )
    r.flaky.set_fail_get(True)
    var keys = _get(routes, "/v1/usage/keys/est.row-1")
    assert_equal(keys.status, 503)
    assert_equal(keys.body, '{"error":"usage-unavailable"}')
    assert_equal(len(keys.log), 1)


def test_another_path_is_not_a_usage_route() raises:
    var r = shared_rig()
    var routes = _routes(r)
    for target in [
        "/v1/usage",
        "/v1/usage/other",
        "/v1/usage/nodes",
        "/v1/usage/nodes/",
        "/v1/usage/keys/",
        "/v1/hosts",
    ]:
        assert_false(Bool(routes.serve("GET", String(target), NOW)), String(target))


def test_another_method_is_a_405_and_a_head_has_no_body() raises:
    var r = shared_rig()
    _two_minutes(r)
    var routes = _routes(r)
    for method in ["POST", "PUT", "DELETE"]:
        for target in ["/v1/usage/nodes/h1", "/v1/usage/keys/est.row-1"]:
            var answered = routes.serve(String(method), String(target), NOW)
            var reply = answered.take()
            assert_equal(reply.status, 405)
            assert_equal(reply.body, "")
            assert_equal(reply.content_type, "")
            assert_equal(reply.allow.value(), "GET,HEAD")
    var head_answer = routes.serve("HEAD", "/v1/usage/nodes/h1", NOW)
    var head = head_answer.take()
    assert_equal(head.status, 200)
    assert_equal(head.body, "")
    assert_false(Bool(head.allow))
    var missing_answer = routes.serve("HEAD", "/v1/usage/keys/est.row-1", NOW)
    var head_missing = missing_answer.take()
    assert_equal(head_missing.status, 404)
    assert_equal(head_missing.body, "")


def main() raises:
    test_a_node_request_answers_the_rows_page()
    test_a_key_request_answers_the_profile_or_unknown_key()
    test_ids_keys_and_queries_are_read_strictly_and_never_echoed()
    test_a_failing_store_is_a_503_that_says_nothing_of_the_request()
    test_another_path_is_not_a_usage_route()
    test_another_method_is_a_405_and_a_head_has_no_body()
    print("test_routes: PASS")
