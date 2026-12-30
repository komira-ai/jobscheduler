# =============================================================================
# test_http_wire.mojo: what every call of the real client shares: the bearer
# token, how an error answer is told, how a transport failure is told, how a
# success that is not JSON is told, and the walk over pages.
#
# The port of the ten tests of crates/js-provider-gce/tests/http/wire.rs. The
# scripted transport of the Rust crate is a server on the loopback address
# (port 0): `get_instance` is the call every case makes, and the error answers
# are served for the route of one instance. The text a komira client raises for
# an error answer (`<VERB> <Rpc>: HTTP <n>, <CODE> (code <k>)[, reason
# <token>]...`) is read by `classify`, which is also called on texts directly.
#
# The API these tests assume (js_provider_gce/http_error.mojo, http_gce.mojo,
# loopback.mojo, credential.mojo; see test_credential.mojo for the rest):
#   classify(text: String) -> ApiError: an error text of komira's status error
#     is mapped by the status, the reason (the first `errors[].reason` that
#     komira keeps, a token of letters, digits and `_`) and the canonical code
#     name. A text whose code was derived from the HTTP status alone (komira's
#     "unlabelled" texts: no envelope, not JSON, no `error.status`) has no
#     reason: 401 is `Denied("UNAUTHENTICATED")`, 403 `Denied("forbidden")`,
#     429 `Throttled("RATE_LIMIT_EXCEEDED")` and any other status is
#     `Unreadable("an error answer with no reason (HTTP <n>)")`. A text with a
#     reason or a named status: 401 is always `Denied`; a throttle reason is
#     `Throttled` at any status; 429 is `Throttled("RATE_LIMIT_EXCEEDED")`;
#     403 with `quotaExceeded` is `Refused`; any other 403 is `Denied`; the
#     rest are `ApiError.answered(reason)`, where the canonical code name
#     stands in for the reason when the answer names a status and no reason.
#     `HttpError[TIMEOUT]` and `HttpError[CONNECT_TIMEOUT]` texts are
#     `Timeout`; any other `HttpError[...]` text is `Transport(text cut to 200
#     bytes)`.
#   last_segment(url: String) -> String: the part after the last `/`, or the
#     text when it holds none.
#   String(HttpGce) is `HttpGce`.
# A call is made once: a failed call is never retried.
#
# Catches: an error mapped from the status alone, an error that keeps the
# cloud's message, a rejected credential read as a refusal the scheduler might
# retry, a project's quota answer read as a credential the cloud refuses, a 429
# read as an ordinary refusal, an error answer that is guessed at, a timeout
# read as a failure that changed nothing, a client that takes only 200 for a
# success or reads an empty body as an answer, a URL kept whole, a walk that
# loops for ever or ends short in silence, and a written form that prints the
# credential.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError, ErrorReason
from js_provider_gce.http_error import classify, last_segment
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import InstanceKey, InstanceName, InstanceRef
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import Project, Zone

comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _INSTANCE_ROUTE = "GET /compute/v1/projects/sample-project/zones/region-one-a/instances/js-vm-one"
comptime _TYPES = "GET /compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500"
comptime _TYPES_PAGE_2 = "GET /compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500&pageToken=page-2"
comptime _COMPUTE = "/compute/v1/projects/sample-project"
comptime _ZONE = "region-one-a"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _PRIVATE = "private text"


def _zone_url() -> String:
    return "https://www.googleapis.com/compute/v1/projects/sample-project/zones/region-one-a"


def _instance_body(machine_type: String, zone: String) -> String:
    return String(
        '{"id":"1234567890123456789","name":"js-vm-one","status":"RUNNING","machineType":"',
        machine_type,
        '","zone":"',
        zone,
        '","labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"}}',
    )


def _good_instance() -> String:
    return _instance_body(_zone_url() + "/machineTypes/q9-standard-2", _zone_url())


def _error_body(code: Int, reason: String) -> String:
    """A Google error answer of HTTP status `code` whose first error has the
    reason `reason`; its message is text the client must never keep."""
    return String(
        '{"error":{"code":',
        code,
        ',"message":"',
        _PRIVATE,
        '","status":"STATUS_TEXT","errors":[{"reason":"',
        reason,
        '","message":"',
        _PRIVATE,
        '"}]}}',
    )


def _by_name() raises -> InstanceRef:
    return InstanceRef(
        project=Project.new("sample-project"),
        zone=Zone.new(_ZONE),
        instance=InstanceKey.Name(InstanceName.new("js-vm-one").value().copy()),
    )


def _server() raises -> CannedServer:
    var server = CannedServer.plain()
    var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
    server.on(_TOKEN_ROUTE, Reply.json(200, token))
    return server^


def _client(server: CannedServer, limit_ms: Int) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
        Endpoints.at("127.0.0.1", server.port()),
        limit_ms,
        TokenTime.manual(_NOW),
    )


def _api_requests(server: CannedServer) -> List[Seen]:
    var out = List[Seen]()
    for seen in server.seen():
        if seen.target.startswith(_COMPUTE):
            out.append(seen.copy())
    return out^


def _error_of(code: Int, body: String) raises -> ApiError:
    """The error `get_instance` gives for the answer `code` and `body`, after
    one request and with none of the answer's text in it."""
    var server = _server()
    server.on(_INSTANCE_ROUTE, Reply.json(code, body))
    var api = _client(server, _PATIENT_MS)
    var got = ask(server, api, Ask.get(_by_name()))
    assert_true(Bool(got.error), body)
    assert_equal(len(_api_requests(server)), 1, "a call is made once")
    var error = got.error.value().copy()
    assert_false(_PRIVATE in String(error))
    return error^


def _throttled(reason: String) -> ApiError:
    return ApiError.Throttled(ErrorReason.new(reason))


def _denied(reason: String) -> ApiError:
    return ApiError.Denied(ErrorReason.new(reason))


def _refused(reason: String) -> ApiError:
    return ApiError.Refused(ErrorReason.new(reason))


def test_an_error_answer_is_told_by_its_reason() raises:
    """An error answer is told by the reason of its first error, whatever the
    HTTP status: a rate limit reason is a throttle (also at 403), a
    `PERMISSION_DENIED` reason a denial, `notFound` and `alreadyExists` are
    refusals the error methods recognise, any other reason is a refusal; and
    the message of the answer is in no error text."""
    assert_true(_error_of(403, _error_body(403, "rateLimitExceeded")) == _throttled("rateLimitExceeded"))
    assert_true(_error_of(429, _error_body(429, "rateLimitExceeded")) == _throttled("rateLimitExceeded"))
    assert_true(_error_of(500, _error_body(500, "backendError")) == _refused("backendError"))
    assert_true(_error_of(400, _error_body(400, "PERMISSION_DENIED")) == _denied("PERMISSION_DENIED"))
    var missing = _error_of(404, _error_body(404, "notFound"))
    assert_true(missing == _refused("notFound"))
    assert_true(missing.is_not_found())
    var taken = _error_of(409, _error_body(409, "alreadyExists"))
    assert_true(taken == _refused("alreadyExists"))
    assert_true(taken.is_already_exists())


def test_a_401_and_a_403_are_denials() raises:
    """HTTP 401 is always a denial, with the answer's reason when it has one
    (`authError`, or the `error.status`) and `UNAUTHENTICATED` when it has none
    or the body is not JSON; HTTP 403 is a denial with the answer's reason, or
    `forbidden` when it has none (a 403 `quotaExceeded` is the one refusal,
    asserted apart)."""
    assert_true(_error_of(401, _error_body(401, "authError")) == _denied("authError"))
    assert_true(_error_of(401, '{"error":{"status":"UNAUTHENTICATED"}}') == _denied("UNAUTHENTICATED"))
    assert_true(_error_of(401, '{"error":{"code":401}}') == _denied("UNAUTHENTICATED"))
    assert_true(_error_of(401, "<html>") == _denied("UNAUTHENTICATED"))
    assert_true(_error_of(401, _error_body(401, "notFound")) == _denied("notFound"))
    assert_true(_error_of(403, _error_body(403, "forbidden")) == _denied("forbidden"))
    assert_true(_error_of(403, _error_body(403, "accessNotConfigured")) == _denied("accessNotConfigured"))
    assert_true(_error_of(403, "{}") == _denied("forbidden"))


def test_a_quota_exceeded_answer_is_a_refusal_not_a_denial() raises:
    """An answer whose reason is `quotaExceeded` is a refusal with that reason,
    at HTTP 403 (the status Compute Engine gives it) and at any other status,
    and the match is on the exact reason: a 403 whose reason differs only in
    case is still a denial."""
    assert_true(_error_of(403, _error_body(403, "quotaExceeded")) == _refused("quotaExceeded"))
    assert_true(_error_of(400, _error_body(400, "quotaExceeded")) == _refused("quotaExceeded"))
    assert_true(_error_of(403, _error_body(403, "quotaexceeded")) == _denied("quotaexceeded"))


def test_a_429_is_a_throttle() raises:
    """HTTP 429 is a throttle whatever the answer says, with
    `RATE_LIMIT_EXCEEDED` when the answer names no throttle reason (none,
    another reason, or a body that is not JSON)."""
    var expected = _throttled("RATE_LIMIT_EXCEEDED")
    assert_true(_error_of(429, "") == expected)
    assert_true(_error_of(429, _error_body(429, "backendError")) == expected)
    assert_true(_error_of(429, '{"error":{"status":"RESOURCE_EXHAUSTED"}}') == expected)


def test_an_error_answer_with_no_reason_is_unreadable() raises:
    """The `error.status` is the reason when the first error has none; an error
    answer with no reason at all (no error object, no reasons, an empty reason,
    a body that is not JSON, no body) is `Unreadable` naming the HTTP status;
    and none of these keeps text of the answer."""
    var message = '"message":"' + _PRIVATE + '"'
    assert_true(
        _error_of(
            503,
            '{"error":{"errors":[{' + message + '}],"status":"UNAVAILABLE"}}',
        )
        == _refused("UNAVAILABLE")
    )
    var bodies = List[String]()
    bodies.append('{"error":{"code":500,' + message + "}}")
    bodies.append("{" + message + "}")
    bodies.append('{"error":{"errors":[],"status":""}}')
    bodies.append('{"error":{"errors":[{"reason":""}]}}')
    bodies.append("<html>" + _PRIVATE + "</html>")
    bodies.append("")
    for body in bodies:
        assert_true(
            _error_of(500, body) == ApiError.Unreadable("an error answer with no reason (HTTP 500)"),
            body,
        )


def test_the_text_of_an_error_is_classified_the_same_way_directly() raises:
    """`classify` reads the text komira's status error writes: the reason when
    it names one, the canonical code name when it names a status only, and the
    HTTP status alone when it names neither; a text of a failure below HTTP is
    a timeout or a transport failure whose text is cut to 200 bytes."""
    var head = "GET Instances.Get: HTTP "
    assert_true(
        classify(head + "403, PERMISSION_DENIED (code 7), reason rateLimitExceeded, error.message 12 bytes, body 90 bytes")
        == _throttled("rateLimitExceeded")
    )
    assert_true(
        classify(head + "403, PERMISSION_DENIED (code 7), reason quotaExceeded, error.message 12 bytes, body 90 bytes")
        == _refused("quotaExceeded")
    )
    assert_true(
        classify(head + "403, PERMISSION_DENIED (code 7), error.message 12 bytes, body 90 bytes")
        == _denied("PERMISSION_DENIED")
    )
    assert_true(
        classify(head + "403, PERMISSION_DENIED (code 7), no google.rpc.Status envelope, body 2 bytes")
        == _denied("forbidden")
    )
    assert_true(
        classify(head + "429, RESOURCE_EXHAUSTED (code 8), body is not a JSON document, body 0 bytes")
        == _throttled("RATE_LIMIT_EXCEEDED")
    )
    assert_true(
        classify(head + "500, INTERNAL (code 13), no google.rpc.Status envelope, body 2 bytes")
        == ApiError.Unreadable("an error answer with no reason (HTTP 500)")
    )
    assert_true(classify("HttpError[TIMEOUT]: the request timed out") == ApiError.Timeout())
    assert_true(classify("HttpError[CONNECT_TIMEOUT]: the connection timed out") == ApiError.Timeout())
    var long = String("HttpError[CONNECT_REFUSED]: ")
    for _ in range(300):
        long += "x"
    var cut = String(classify(long))
    assert_true(cut.startswith("cannot talk to the cloud: HttpError[CONNECT_REFUSED]: "))
    assert_true(cut.byte_length() <= 200 + "cannot talk to the cloud: ".byte_length())
    assert_false(classify(long) == ApiError.Timeout())


def test_a_transport_failure_is_a_timeout_or_a_transport_error() raises:
    """A connection hung up with no answer is a transport error whose written
    form is the client's own text, a call the server never answers is a
    `Timeout` (the limit of the client is 300 ms and the test asserts the
    kind only), and neither is retried: one request is seen."""
    var closing = _server()
    closing.on(_INSTANCE_ROUTE, Reply.close())
    var api = _client(closing, _PATIENT_MS)
    var got = ask(closing, api, Ask.get(_by_name()))
    assert_true(Bool(got.error))
    assert_true(String(got.error.value()).startswith("cannot talk to the cloud: "))
    assert_false(got.error.value() == ApiError.Timeout())
    assert_equal(len(_api_requests(closing)), 1)
    var hanging = _server()
    hanging.on(_INSTANCE_ROUTE, Reply.hang())
    var slow = _client(hanging, 300)
    var late = ask(hanging, slow, Ask.get(_by_name()))
    assert_true(Bool(late.error))
    assert_true(late.error.value() == ApiError.Timeout())
    assert_equal(len(_api_requests(hanging)), 1)


def test_a_success_is_any_2xx_and_must_be_json() raises:
    """Any 2xx answer is a success (201 and 202 with the instance), and a
    success whose body is not JSON, or has none, is `Unreadable`."""
    var codes: List[Int] = [200, 201, 202]
    for code in codes:
        var server = _server()
        server.on(_INSTANCE_ROUTE, Reply.json(code, _good_instance()))
        var got = ask(server, _client(server, _PATIENT_MS), Ask.get(_by_name()))
        assert_false(Bool(got.error), String(code))
        assert_equal(got.instance.value().name, "js-vm-one")
    var bodies: List[String] = ["", "plain text"]
    for body in bodies:
        var server = _server()
        server.on(_INSTANCE_ROUTE, Reply.json(200, body))
        var got = ask(server, _client(server, _PATIENT_MS), Ask.get(_by_name()))
        assert_true(Bool(got.error), body)
        assert_true(String(got.error.value()).startswith("the answer cannot be read: "), body)


def test_a_resource_url_is_read_as_its_last_segment() raises:
    """A machine type or zone URL is read as its last segment and a name with
    no `/` is read as it is."""
    assert_equal(last_segment(_zone_url()), "region-one-a")
    assert_equal(last_segment(_zone_url() + "/machineTypes/q9-standard-2"), "q9-standard-2")
    assert_equal(last_segment("q9-standard-2"), "q9-standard-2")
    assert_equal(last_segment("zones/region-one-a"), "region-one-a")
    var server = _server()
    server.on(_INSTANCE_ROUTE, Reply.json(200, _instance_body("q9-standard-2", _ZONE)))
    var got = ask(server, _client(server, _PATIENT_MS), Ask.get(_by_name()))
    assert_false(Bool(got.error))
    var instance = got.instance.value().copy()
    assert_equal(instance.machine_type.as_str(), "q9-standard-2")
    assert_equal(instance.zone.as_str(), _ZONE)


def test_a_list_is_walked_page_by_page_and_never_ends_short() raises:
    """A list read in pages sends the token of each page, stops when no token
    follows, and fails with `Incomplete` when the cloud answers the token it
    was just given."""
    var project = Project.new("sample-project")
    var zones = List[Zone]()
    zones.append(Zone.new(_ZONE))
    var page = '{"items":{},"nextPageToken":"page-2"}'
    var walking = _server()
    walking.on(_TYPES, Reply.json(200, page))
    walking.on(_TYPES_PAGE_2, Reply.json(200, '{"items":{}}'))
    var done = ask(walking, _client(walking, _PATIENT_MS), Ask.machine_types(project, zones))
    assert_false(Bool(done.error))
    assert_equal(len(done.machine_types), 0)
    var calls = _api_requests(walking)
    assert_equal(len(calls), 2)
    assert_false("pageToken" in calls[0].target)
    assert_true("pageToken=page-2" in calls[1].target)
    var looping = _server()
    looping.on(_TYPES, Reply.json(200, page))
    looping.on(_TYPES_PAGE_2, Reply.json(200, page))
    var stuck = ask(looping, _client(looping, _PATIENT_MS), Ask.machine_types(project, zones))
    assert_true(Bool(stuck.error))
    assert_true(stuck.error.value() == ApiError.Incomplete())
    assert_equal(len(_api_requests(looping)), 2)


def test_the_written_form_of_the_client_names_nothing() raises:
    """The written form of the client names the type and nothing else: no
    credential, no address."""
    var server = _server()
    assert_equal(String(_client(server, _PATIENT_MS)), "HttpGce")


def main() raises:
    test_an_error_answer_is_told_by_its_reason()
    test_a_401_and_a_403_are_denials()
    test_a_quota_exceeded_answer_is_a_refusal_not_a_denial()
    test_a_429_is_a_throttle()
    test_an_error_answer_with_no_reason_is_unreadable()
    test_the_text_of_an_error_is_classified_the_same_way_directly()
    test_a_transport_failure_is_a_timeout_or_a_transport_error()
    test_a_success_is_any_2xx_and_must_be_json()
    test_a_resource_url_is_read_as_its_last_segment()
    test_a_list_is_walked_page_by_page_and_never_ends_short()
    test_the_written_form_of_the_client_names_nothing()
    print("test_http_wire: PASS")
