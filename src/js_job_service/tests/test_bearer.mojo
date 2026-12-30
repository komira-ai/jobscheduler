# =============================================================================
# test_bearer.mojo: the bearer check in front of the job service
# (js_job_service.bearer).
#
# The port of the cases of crates/js-lease-server/src/job_api/tests.rs
# (`an_unauthenticated_request_runs_no_handler`: the `REFUSED` table of
# `Authorization` values, each way `Bearer <token>` can be wrong) and
# clients_tests.rs (`each_client_token_is_accepted_and_names_its_client`,
# `an_unknown_or_removed_token_is_refused_with_no_handler_run`) that need no
# listener: the middleware's `before` is called on a request, as the chain
# calls it. A request that presents a client's token goes on with the client's
# name and role in its context, where `caller_of` reads them; any other is
# answered 401 with an empty body, and the context is left as it was.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_core.codec.types import HttpRequest, HttpResponse
from http_server.middleware import RequestContext

from js_config.clients import Client, ClientClass, Clients, Role

from js_job_service.bearer import Bearer, caller_of
from js_job_service.caller import Caller
from js_job_service.testing import (
    TOKEN_BRIDGE,
    TOKEN_CI,
    TOKEN_OPS,
    TOKEN_OTHER,
    clients,
)

comptime _Rt = BlockingRuntime[NoopSink]
"""The runtime whose reactor is handed to `before`, as the serve round hands its own."""


def _request(authorization: Optional[String]) -> HttpRequest:
    var req = HttpRequest()
    req.path = String("/v1/jobs")
    if authorization:
        req.headers[String("authorization")] = authorization.value()
    return req^


def _before(
    mut check: Bearer, authorization: Optional[String], mut ctx: RequestContext
) raises -> Optional[HttpResponse]:
    var req = _request(authorization)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    return check.before[_Rt](req, ctx, reactor)


def _admits(token: String, name: String, role: Role) raises:
    var check = Bearer(clients())
    var ctx = RequestContext.new()
    var answer = _before(check, Optional[String]("Bearer " + token), ctx)
    assert_false(Bool(answer), "the request goes on")
    var who = caller_of(ctx)
    assert_true(Bool(who))
    assert_equal(who.value(), Caller(name.copy(), role))


def test_each_client_token_is_accepted_and_names_its_client() raises:
    """The token of each client goes on with that client's name and role in the
    request's context, whichever the client."""
    _admits(String(TOKEN_OPS), "ops", Role.Operator)
    _admits(String(TOKEN_CI), "ci", Role.Client)
    _admits(String(TOKEN_OTHER), "other", Role.Client)
    _admits(String(TOKEN_BRIDGE), "bridge", Role.Reader)


def _refused(authorization: Optional[String]) raises:
    var check = Bearer(clients())
    var ctx = RequestContext.new()
    var answer = _before(check, authorization, ctx)
    assert_true(Bool(answer), "the request is answered")
    assert_equal(Int(answer.value().status), 401)
    assert_equal(len(answer.value().body), 0)
    assert_equal(answer.value().headers[String("content-length")], "0")
    assert_false(Bool(caller_of(ctx)), "no caller is put in the context")
    assert_equal(ctx.attributes.len(), 0)


def test_an_unknown_token_or_a_malformed_header_is_answered_401_with_an_empty_body() raises:
    """Each way `Bearer <token>` can be wrong, and a request with no header at
    all, is answered 401 with an empty body and no caller: the same-length
    token with a last byte changed, a prefix of the token, the token and one
    byte more, the token under another scheme, no space after the scheme, and
    the scheme with no token."""
    var token = String(TOKEN_CI)
    _refused(None)
    _refused(Optional[String]("Bearer " + String(token[byte=0 : token.byte_length() - 1]) + "X"))
    _refused(Optional[String]("Bearer " + String(token[byte=0 : token.byte_length() - 1])))
    _refused(Optional[String]("Bearer " + token + "0"))
    _refused(Optional[String]("Basic " + token))
    _refused(Optional[String]("Bearer" + token))
    _refused(Optional[String]("Bearer "))
    _refused(Optional[String](""))


def test_a_request_of_a_removed_client_is_refused() raises:
    """A middleware built over a set without a client refuses that client's
    token (the set a reload took it out of)."""
    var set = clients()
    var kept = List[Client]()
    for i in range(len(set.each)):
        if set.each[i].name != "ci":
            kept.append(set.each[i].copy())
    var check = Bearer(Clients(kept^, List[ClientClass](), List[String]()))
    var ctx = RequestContext.new()
    var answer = _before(check, Optional[String]("Bearer " + String(TOKEN_CI)), ctx)
    assert_true(Bool(answer))
    assert_equal(Int(answer.value().status), 401)
    var other = RequestContext.new()
    var ok = _before(check, Optional[String]("Bearer " + String(TOKEN_OPS)), other)
    assert_false(Bool(ok))


def test_the_name_and_the_role_come_from_the_token_and_not_the_request() raises:
    """A request that carries a `client` or `role` header or attribute of its
    own is still the client its token names."""
    var check = Bearer(clients())
    var ctx = RequestContext.new()
    ctx.attributes.set(String("client"), String("ops"))
    ctx.attributes.set(String("role"), String("operator"))
    var req = _request(Optional[String]("Bearer " + String(TOKEN_CI)))
    req.headers[String("client")] = String("ops")
    req.headers[String("role")] = String("operator")
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var answer = check.before[_Rt](req, ctx, reactor)
    assert_false(Bool(answer))
    assert_equal(caller_of(ctx).value(), Caller(String("ci"), Role.Client))


def test_a_context_with_no_caller_or_an_unknown_role_has_no_caller() raises:
    """`caller_of` of a context no check admitted is none, and so is one whose
    role is not one this build knows."""
    var ctx = RequestContext.new()
    assert_false(Bool(caller_of(ctx)))
    ctx.attributes.set(String("client"), String("ci"))
    assert_false(Bool(caller_of(ctx)))
    ctx.attributes.set(String("role"), String("root"))
    assert_false(Bool(caller_of(ctx)))
    ctx.attributes.set(String("role"), String("reader"))
    assert_equal(caller_of(ctx).value(), Caller(String("ci"), Role.Reader))


def test_the_response_of_a_call_is_left_as_it_is() raises:
    """`after` changes nothing of the response."""
    var check = Bearer(clients())
    var req = _request(None)
    var resp = HttpResponse(status=Int32(200))
    resp.headers[String("x-seen")] = String("1")
    var ctx = RequestContext.new()
    check.after(req, resp, ctx)
    assert_equal(Int(resp.status), 200)
    assert_equal(resp.headers[String("x-seen")], "1")
    assert_equal(len(resp.headers), 1)


def main() raises:
    test_each_client_token_is_accepted_and_names_its_client()
    test_an_unknown_token_or_a_malformed_header_is_answered_401_with_an_empty_body()
    test_a_request_of_a_removed_client_is_refused()
    test_the_name_and_the_role_come_from_the_token_and_not_the_request()
    test_a_context_with_no_caller_or_an_unknown_role_has_no_caller()
    test_the_response_of_a_call_is_left_as_it_is()
    print("test_bearer: PASS")
