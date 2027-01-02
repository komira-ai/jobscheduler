# =============================================================================
# test_agent_routes.mojo: the agent listener's health answer, the answer of a
# refusal of the job tables' routes, and the routes over plain HTTP.
#
# The port of the parts of crates/js-lease-server/src/api.rs (`healthz`) and
# crates/js-lease-server/src/agent_api.rs (a refusal's body) the program
# answers without the job tables; the routes over them are run against the
# built program by the tests of src/js_server_wire.
# =============================================================================

from std.testing import assert_equal, assert_false

from js_agent_service.refused import Reply
from js_server_passes.beat import Refused

from js_lease_server.agent_routes import Ticking, health_reply, refused_reply, response_of


def test_healthz_is_ok_while_the_tick_loop_runs_and_503_once_it_stopped() raises:
    """`/healthz` answers 200 `ok` until the tick loop stops, then 503 `tick
    loop stopped`; a copy of the flag sees the stop."""
    var ticking = Ticking()
    var seen = ticking.copy()
    var ok = health_reply(seen)
    assert_equal(ok.status, 200)
    assert_equal(ok.body, "ok")
    ticking.stopped()
    assert_false(seen.runs())
    var stopped = health_reply(seen)
    assert_equal(stopped.status, 503)
    assert_equal(stopped.body, "tick loop stopped")


def test_a_refusal_of_the_job_tables_answers_its_status_and_code() raises:
    """A refusal of the job tables' routes answers its status with the body
    `{"error":<code>}`, exactly."""
    var reply = refused_reply(Refused(403, String("pool-full")))
    assert_equal(reply.status, 403)
    assert_equal(reply.body, '{"error":"pool-full"}')
    var unwritten = refused_reply(Refused(503, String("state-write-failed")))
    assert_equal(unwritten.status, 503)
    assert_equal(unwritten.body, '{"error":"state-write-failed"}')


def test_a_reply_becomes_a_response_with_its_headers_and_a_json_type() raises:
    """A reply with a body and no type is answered as JSON; its header lines
    become the response's headers; a reply that names its type keeps it; an
    empty reply has no type and a zero length."""
    var json = response_of(Reply(200, String("Cache-Control: no-store\r\nPragma: no-cache\r\n"), String("{}")))
    assert_equal(Int(json.status), 200)
    assert_equal(json.headers[String("content-type")], "application/json")
    assert_equal(json.headers[String("cache-control")], "no-store")
    assert_equal(json.headers[String("pragma")], "no-cache")
    assert_equal(json.headers[String("content-length")], "2")
    var text = response_of(Reply(200, String("Content-Type: text/plain; charset=utf-8\r\n"), String("ok")))
    assert_equal(text.headers[String("content-type")], "text/plain; charset=utf-8")
    var empty = response_of(Reply.empty(404))
    assert_equal(Int(empty.status), 404)
    assert_false(String("content-type") in empty.headers)
    assert_equal(empty.headers[String("content-length")], "0")


def main() raises:
    test_healthz_is_ok_while_the_tick_loop_runs_and_503_once_it_stopped()
    test_a_refusal_of_the_job_tables_answers_its_status_and_code()
    test_a_reply_becomes_a_response_with_its_headers_and_a_json_type()
    print("test_agent_routes: PASS")
