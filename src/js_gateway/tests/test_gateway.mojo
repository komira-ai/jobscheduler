# =============================================================================
# test_gateway.mojo: the gateway over the real job service (js_gateway.gateway,
# calls.mojo).
#
# The port of the end-to-end cases of crates/js-api-gateway/tests/gateway.rs
# (submit, get, cancel and its repeat, the error answers, the caller's role
# reaching every call, no cause in an answer): a `Gateway` over a `JobService`
# on a fake store and a manual clock, driven as the komira server drives it,
# with the bearer check run first and its caller left in the request context.
#
# Differences from the Rust tests: no listener; the request is an
# `HttpRequest` handed to `dispatch_with_ctx` on a blocking runtime.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import ManualClock
from http_core.codec.types import HttpMethod, HttpRequest, HttpResponse
from http_server.middleware import RequestContext
from js_jobs import JobStore, RandomIds
from js_state import Fake, Flaw

from js_job_service.bearer import Bearer
from js_job_service.caller import identify
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import (
    Fixed,
    CEILING_NS,
    START_NS,
    TOKEN_BRIDGE,
    TOKEN_CI,
    TOKEN_OPS,
    clients,
)

from js_gateway import Gateway

comptime _Store = Fake
comptime _Rt = BlockingRuntime[NoopSink]
comptime _Service = JobService[_Store, RandomIds, Fixed, ManualClock]


def _gateway() raises -> Gateway[_Store, RandomIds, Fixed, ManualClock]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[_Store](Fake.with_flaw(clock.copy(), Flaw.NONE))
    var opened = Optional[JobStore[_Store, RandomIds]]()
    try:
        opened = Optional[JobStore[_Store, RandomIds]](JobStore[_Store, RandomIds].new(store.copy(), RandomIds()))
    except e:
        raise Error("the job tables open: " + String(e))
    var jobs = ArcPointer[JobStore[_Store, RandomIds]](opened.take())
    var ctx = SubmitCtx[Fixed](CEILING_NS, Fixed(True))
    var service = _Service(jobs^, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^))
    return Gateway[_Store, RandomIds, Fixed, ManualClock](ArcPointer[_Service](service^))


def _request(method: HttpMethod, path: String, body: String = "", query: String = "") -> HttpRequest:
    var req = HttpRequest()
    req.method = method
    req.path = path.copy()
    req.query_string = query.copy()
    req.body = List[UInt8](body.as_bytes())
    return req^


def _call(
    mut gateway: Gateway[_Store, RandomIds, Fixed, ManualClock],
    token: String,
    var req: HttpRequest,
) raises -> HttpResponse:
    var check = Bearer(clients())
    var ctx = RequestContext.new()
    req.headers[String("authorization")] = "Bearer " + token
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var refused = check.before[_Rt](req, ctx, reactor)
    if refused:
        return refused.take()
    return gateway.dispatch_with_ctx[_Rt](reactor, req, ctx)


def _text(response: HttpResponse) -> String:
    return String(unsafe_from_utf8=Span(response.body))


comptime SPEC = '{"spec":{"jobId":"j1","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":600}}'


def test_a_client_submits_reads_and_cancels_its_job() raises:
    var gateway = _gateway()
    var submitted = _call(
        gateway,
        String(TOKEN_CI),
        _request(HttpMethod.post(), "/v1/jobs", body=SPEC),
    )
    assert_equal(Int(submitted.status), 201)
    assert_true(_text(submitted).find('"id":"j1"').or_else(-1) >= 0)
    var read = _call(gateway, String(TOKEN_CI), _request(HttpMethod.get(), "/v1/jobs/j1"))
    assert_equal(Int(read.status), 200)
    assert_true(_text(read).find('"state":"JOB_STATE_QUEUED"').or_else(-1) >= 0)
    var cancelled = _call(gateway, String(TOKEN_CI), _request(HttpMethod.post(), "/v1/jobs/j1:cancel"))
    assert_equal(Int(cancelled.status), 200)
    var again = _call(gateway, String(TOKEN_CI), _request(HttpMethod.post(), "/v1/jobs/j1:cancel"))
    assert_equal(Int(again.status), 200)


def test_an_unknown_job_is_404_without_its_cause() raises:
    var gateway = _gateway()
    var response = _call(gateway, String(TOKEN_CI), _request(HttpMethod.get(), "/v1/jobs/nope"))
    assert_equal(Int(response.status), 404)
    assert_equal(_text(response), '{"error":"unknown-job"}')


def test_a_reader_cannot_submit_and_a_client_cannot_list_hosts() raises:
    var gateway = _gateway()
    var denied = _call(gateway, String(TOKEN_BRIDGE), _request(HttpMethod.post(), "/v1/jobs", body=SPEC))
    assert_equal(Int(denied.status), 403)
    assert_equal(_text(denied), '{"error":"read-only"}')
    var hosts = _call(gateway, String(TOKEN_CI), _request(HttpMethod.get(), "/v1/hosts"))
    assert_equal(Int(hosts.status), 403)
    assert_equal(_text(hosts), '{"error":"operator-only"}')


def test_the_operator_reaches_the_fleet_calls() raises:
    var gateway = _gateway()
    var hosts = _call(gateway, String(TOKEN_OPS), _request(HttpMethod.get(), "/v1/hosts"))
    assert_true(Int(hosts.status) != 403)
    assert_true(Int(hosts.status) != 401)


def test_a_request_without_a_token_is_refused_before_the_gateway() raises:
    var gateway = _gateway()
    var response = _call(gateway, String("wrong-token"), _request(HttpMethod.get(), "/v1/jobs/j1"))
    assert_equal(Int(response.status), 401)


def test_a_request_read_elsewhere_is_answered_as_its_caller() raises:
    """`answer_as`, for a listener that read the request and checked its
    bearer itself: the client submits and reads its job; with no caller the
    read is refused as the dispatch with no context refuses it."""
    var gateway = _gateway()
    var ci = identify(clients(), String(TOKEN_CI).as_bytes())
    var submitted = gateway.answer_as(ci, "POST", "/v1/jobs", "", List[UInt8](String(SPEC).as_bytes()))
    assert_equal(Int(submitted.status), 201)
    var read = gateway.answer_as(ci, "GET", "/v1/jobs/j1", "", List[UInt8]())
    assert_equal(Int(read.status), 200)
    assert_true(_text(read).find('"id":"j1"').or_else(-1) >= 0)
    var nobody = gateway.answer_as(None, "GET", "/v1/jobs/j1", "", List[UInt8]())
    assert_equal(Int(nobody.status), 500)
    assert_equal(_text(nobody), '{"error":"internal"}')


def test_a_request_with_no_context_has_no_caller() raises:
    var gateway = _gateway()
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = gateway.dispatch[_Rt](reactor, _request(HttpMethod.get(), "/v1/jobs/j1"))
    # The service answers UNAUTHENTICATED, which the error table has no row for.
    assert_equal(Int(response.status), 500)
    assert_equal(_text(response), '{"error":"internal"}')


def test_a_body_the_service_cannot_take_is_named_before_the_call() raises:
    var gateway = _gateway()
    var response = _call(
        gateway, String(TOKEN_CI), _request(HttpMethod.post(), "/v1/jobs", body='{"spec":{"jobId":"a b"}}')
    )
    assert_equal(Int(response.status), 400)
    assert_equal(
        _text(response),
        '{"error":"invalid-argument","field":"spec.jobId: has a byte other than a letter, a digit, \'.\', \'_\' or \'-\' at offset 1","reason":"the field is not a valid id"}',
    )


def main() raises:
    test_a_client_submits_reads_and_cancels_its_job()
    print("test_a_client_submits_reads_and_cancels_its_job: PASS")
    test_an_unknown_job_is_404_without_its_cause()
    print("test_an_unknown_job_is_404_without_its_cause: PASS")
    test_a_reader_cannot_submit_and_a_client_cannot_list_hosts()
    print("test_a_reader_cannot_submit_and_a_client_cannot_list_hosts: PASS")
    test_the_operator_reaches_the_fleet_calls()
    print("test_the_operator_reaches_the_fleet_calls: PASS")
    test_a_request_without_a_token_is_refused_before_the_gateway()
    print("test_a_request_without_a_token_is_refused_before_the_gateway: PASS")
    test_a_request_read_elsewhere_is_answered_as_its_caller()
    print("test_a_request_read_elsewhere_is_answered_as_its_caller: PASS")
    test_a_request_with_no_context_has_no_caller()
    print("test_a_request_with_no_context_has_no_caller: PASS")
    test_a_body_the_service_cannot_take_is_named_before_the_call()
    print("test_a_body_the_service_cannot_take_is_named_before_the_call: PASS")
