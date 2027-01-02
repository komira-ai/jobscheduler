# =============================================================================
# test_job_routes.mojo: the gateway behind the bearer check, as routes of the
# TLS listener (the job port over TLS).
#
# Covers: a request without a token, with another scheme or with a token no
# client has is 401 with an empty body; a client's token reaches the gateway
# as that client (a submit, then its read; an unknown job's 404); a body the
# listener did not read is the gateway's 413 on a route that takes one and its
# 404 on a path no route has; the gateway's headers are written with their
# names in capitals, beside the type and length the listener writes.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from http_core.codec.types import HttpResponse
from js_agent_service.refused import Reply
from js_agent_service.routes import Request
from js_jobs import JobStore, RandomIds
from js_state import Fake, Flaw

from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import CEILING_NS, START_NS, TOKEN_CI, Fixed, clients

from js_lease_server.job_routes import GatewayRoutes, header_lines, reply_of

comptime _Service = JobService[Fake, RandomIds, Fixed, ManualClock]
comptime _Routes = GatewayRoutes[Fake, RandomIds, Fixed, ManualClock]

comptime _SPEC = '{"spec":{"jobId":"j1","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":600}}'


def _routes() raises -> _Routes:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Fake](Fake.with_flaw(clock.copy(), Flaw.NONE))
    var jobs = ArcPointer[JobStore[Fake, RandomIds]](JobStore[Fake, RandomIds].new(store.copy(), RandomIds()))
    var ctx = SubmitCtx[Fixed](CEILING_NS, Fixed(True))
    var service = ArcPointer[_Service](_Service(jobs^, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^)))
    return _Routes(service, clients())


def _request(method: String, path: String, authorization: String, body: String = "", too_large: Bool = False) -> Request:
    return Request(method.copy(), path.copy(), List[UInt8](body.as_bytes()), too_large, String(), authorization.copy())


def test_a_request_without_a_clients_token_is_401_with_no_body() raises:
    var routes = _routes()
    for authorization in [String(), String("Basic abc"), String("Bearer not-a-token")]:
        var reply = routes.serve(_request("GET", "/v1/jobs/j1", authorization), None)
        assert_equal(reply.status, 401, authorization)
        assert_equal(reply.body, "", authorization)
        assert_equal(reply.headers, "", authorization)


def test_a_clients_token_reaches_the_gateway_as_that_client() raises:
    var routes = _routes()
    var bearer = "Bearer " + String(TOKEN_CI)
    var submitted = routes.serve(_request("POST", "/v1/jobs", bearer, _SPEC), None)
    assert_equal(submitted.status, 201, submitted.body)
    assert_true('"id":"j1"' in submitted.body, submitted.body)
    var read = routes.serve(_request("GET", "/v1/jobs/j1", bearer), None)
    assert_equal(read.status, 200, read.body)
    assert_true('"state":"JOB_STATE_QUEUED"' in read.body, read.body)
    var unknown = routes.serve(_request("GET", "/v1/jobs/nope", bearer), None)
    assert_equal(unknown.status, 404)
    assert_equal(unknown.body, '{"error":"unknown-job"}')


def test_a_body_the_listener_did_not_read_is_the_gateways_413_or_404() raises:
    var routes = _routes()
    var bearer = "Bearer " + String(TOKEN_CI)
    var long = routes.serve(_request("POST", "/v1/jobs", bearer, too_large=True), None)
    assert_equal(long.status, 413)
    assert_equal(long.body, '{"error":"request-too-large"}')
    var nowhere = routes.serve(_request("POST", "/v1/nowhere", bearer, too_large=True), None)
    assert_equal(nowhere.status, 404)


def test_the_gateways_headers_are_written_beside_the_type_and_length() raises:
    var response = HttpResponse(status=Int32(405))
    response.headers[String("content-type")] = String("application/json")
    response.headers[String("content-length")] = String("2")
    response.headers[String("allow")] = String("GET")
    response.headers[String("x-request-kind")] = String("job")
    response.body = List[UInt8](String("{}").as_bytes())
    var lines = header_lines(response)
    assert_true("Allow: GET\r\n" in lines, lines)
    assert_true("X-Request-Kind: job\r\n" in lines, lines)
    assert_true("ontent-" not in lines, lines)
    var reply = reply_of(response)
    assert_equal(reply.status, 405)
    assert_equal(reply.body, "{}")
    assert_equal(reply.headers, lines)


def main() raises:
    test_a_request_without_a_clients_token_is_401_with_no_body()
    test_a_clients_token_reaches_the_gateway_as_that_client()
    test_a_body_the_listener_did_not_read_is_the_gateways_413_or_404()
    test_the_gateways_headers_are_written_beside_the_type_and_length()
    print("test_job_routes: PASS")
