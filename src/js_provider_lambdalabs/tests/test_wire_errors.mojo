# =============================================================================
# test_wire_errors.mojo: what the client makes of error answers and of success
# answers it cannot read.
#
# The port of crates/js-provider-lambdalabs/tests/fixtures_parse/errors.rs
# (every_error_fixture_is_read_as_its_exact_variant_status_code_and_request_id,
# the_same_error_body_gives_the_same_error_on_each_of_the_nine_calls for the
# four calls of this slice, a_429_is_rate_limited_with_the_retry_after_the_
# header_carries, only_the_documented_404_reads_as_an_absent_instance; the
# launch answers of that file are the provider step) and of
# crates/js-provider-lambdalabs/tests/http/errors.rs (documented_error_codes_map_
# to_their_names, a_provider_code_stays_a_provider_code, the_message_and_
# suggestion_are_not_kept, a_code_that_is_not_known_is_kept_as_printable_text_
# and_shortened, a_body_with_no_code_is_unparsed, a_redirect_is_not_followed,
# rate_limited_carries_whole_second_retry_after_and_nothing_else, a_429_without_a_
# readable_body_is_still_rate_limited, a_success_that_is_not_the_documented_
# shape_is_malformed, the_malformed_message_quotes_no_part_of_the_answer, an_
# instance_id_that_could_alter_a_path_is_malformed). The status of an answer
# is not part of a fixture: each is served under the status the table gives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import (
    ApiError,
    ApiKey,
    Asked,
    Call,
    CannedServer,
    ErrorCode,
    HttpApi,
    InstanceId,
    Reply,
)
from js_provider_lambdalabs.wire import error_parts, instances as read_instances

comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _LIST = "GET /api/v1/instances"
comptime _PATIENT_MS: Int = 30000
comptime _FIRST = "a1b2c3d4e5f60718293a4b5c6d7e8f90"


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _connect(server: CannedServer, name: String) raises -> HttpApi:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("key-one\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return HttpApi.connect(server.url("http"), ApiKey.from_file(path), Optional[String](), _PATIENT_MS)


def _err(var asked: Asked) raises -> ApiError:
    if not asked.error:
        raise Error("the call succeeded")
    return asked.error.take()


def _list_error(reply: Reply, name: String) raises -> ApiError:
    """The error `list_instances` gives when the server answers `reply`."""
    var server = CannedServer.plain()
    server.on(_LIST, reply.copy())
    return _err(server.ask(_connect(server, name), Call.ListInstances))


# Every error fixture with the status it is served under, the code the client
# reads and the request id the file carries.
def _files() -> List[String]:
    return [
        "error_invalid_api_key.json",
        "error_account_inactive.json",
        "error_forbidden.json",
        "error_invalid_address.json",
        "error_object_does_not_exist.json",
        "error_not_found.json",
        "error_invalid_parameters.json",
        "error_file_system_in_wrong_region.json",
        "error_insufficient_capacity.json",
        "error_quota_exceeded.json",
        "error_internal.json",
        "error_provider_unavailable.json",
    ]


def _statuses() -> List[Int]:
    return [401, 403, 403, 400, 404, 404, 400, 400, 400, 400, 500, 502]


def _codes() -> List[ErrorCode]:
    var out = List[ErrorCode]()
    out.append(ErrorCode.InvalidApiKey())
    out.append(ErrorCode.AccountInactive())
    out.append(ErrorCode.Forbidden())
    out.append(ErrorCode.InvalidAddress())
    out.append(ErrorCode.ObjectDoesNotExist())
    out.append(ErrorCode.NotFound())
    out.append(ErrorCode.InvalidParameters())
    out.append(ErrorCode.FileSystemInWrongRegion())
    out.append(ErrorCode.InsufficientCapacity())
    out.append(ErrorCode.QuotaExceeded())
    out.append(ErrorCode.InternalError())
    out.append(ErrorCode.Provider("provider/internal-unavailable"))
    return out^


def _request_ids() -> List[String]:
    return [
        "req-invalid_api_key",
        "req-account_inactive",
        "req-forbidden",
        "req-invalid_address",
        "req-object_does_not_exist",
        "req-not_found",
        "req-invalid_parameters",
        "req-file_system_in_wrong_region",
        "req-capacity",
        "req-quota",
        "req-internal",
        "req-provider_unavailable",
    ]


def test_every_error_fixture_is_read_as_its_exact_variant_status_code_and_request_id() raises:
    """Each of the twelve error fixtures, served under its status, is the
    `Api` error of that status, code and request id, over HTTP and from the
    body alone."""
    var files = _files()
    var statuses = _statuses()
    var codes = _codes()
    var ids = _request_ids()
    for i in range(len(files)):
        var got = _list_error(Reply.json(statuses[i], _fixture(files[i])), "we_each")
        assert_true(got == ApiError.Api(statuses[i], codes[i].copy(), Optional[String](ids[i])), files[i])
        var parts = error_parts(_fixture(files[i]))
        assert_true(parts.code == codes[i], files[i])
        assert_equal(parts.request_id.value(), ids[i], files[i])


def test_the_same_error_body_gives_the_same_error_on_each_call() raises:
    """The instance types, the list, a read by id and a terminate all read one
    error body as the same error."""
    var server = CannedServer.plain()
    var body = _fixture("error_insufficient_capacity.json")
    server.on("GET /api/v1/instance-types", Reply.json(400, body))
    server.on(_LIST, Reply.json(400, body))
    server.on("GET /api/v1/instances/" + _FIRST, Reply.json(400, body))
    server.on("POST /api/v1/instance-operations/terminate", Reply.json(400, body))
    var api = _connect(server, "we_same")
    var id = Optional[InstanceId](InstanceId.new(_FIRST))
    var expected = ApiError.Api(400, ErrorCode.InsufficientCapacity(), Optional[String]("req-capacity"))
    assert_true(_err(server.ask(api, Call.InstanceTypes)) == expected)
    assert_true(_err(server.ask(api, Call.ListInstances)) == expected)
    assert_true(_err(server.ask(api, Call.GetInstance, id)) == expected)
    assert_true(_err(server.ask(api, Call.Terminate, id)) == expected)
    assert_equal(len(server.seen()), 4)


def test_a_429_is_rate_limited_with_the_retry_after_the_header_carries() raises:
    """A 429 is rate limited with the whole seconds of `Retry-After` and the
    request id, and with none when the header is not there."""
    var body = _fixture("error_rate_limited.json")
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(429, body).with_header("Retry-After", "30"))
    server.on(_LIST, Reply.json(429, body))
    var api = _connect(server, "we_429")
    assert_true(
        _err(server.ask(api, Call.ListInstances))
        == ApiError.RateLimited(Optional[Int](30), Optional[String]("req-rate_limited"))
    )
    assert_true(
        _err(server.ask(api, Call.ListInstances))
        == ApiError.RateLimited(Optional[Int](), Optional[String]("req-rate_limited"))
    )


def test_only_the_documented_404_reads_as_an_absent_instance() raises:
    """Over every error fixture served under its status as the answer to a read
    by id, only `object-does-not-exist` under 404 is absent."""
    var files = _files()
    var statuses = _statuses()
    var codes = _codes()
    for i in range(len(files)):
        var server = CannedServer.plain()
        server.on("GET /api/v1/instances/" + _FIRST, Reply.json(statuses[i], _fixture(files[i])))
        var err = _err(server.ask(_connect(server, "we_absent"), Call.GetInstance, Optional[InstanceId](InstanceId.new(_FIRST))))
        var absent = codes[i] == ErrorCode.ObjectDoesNotExist() and statuses[i] == 404
        assert_equal(err.is_absent(), absent, files[i])


def test_documented_error_codes_map_to_their_names() raises:
    """The five common codes, under their usual statuses, are read as their
    names with the request id the fixture carries."""
    var files: List[String] = [
        "error_invalid_api_key.json",
        "error_account_inactive.json",
        "error_forbidden.json",
        "error_not_found.json",
        "error_internal.json",
    ]
    var statuses: List[Int] = [401, 403, 403, 404, 500]
    var ids: List[String] = [
        "req-invalid_api_key",
        "req-account_inactive",
        "req-forbidden",
        "req-not_found",
        "req-internal",
    ]
    var codes = List[ErrorCode]()
    codes.append(ErrorCode.InvalidApiKey())
    codes.append(ErrorCode.AccountInactive())
    codes.append(ErrorCode.Forbidden())
    codes.append(ErrorCode.NotFound())
    codes.append(ErrorCode.InternalError())
    for i in range(len(files)):
        assert_true(
            _list_error(Reply.json(statuses[i], _fixture(files[i])), "we_names")
            == ApiError.Api(statuses[i], codes[i].copy(), Optional[String](ids[i])),
            files[i],
        )


def test_a_provider_code_stays_a_provider_code() raises:
    """A `provider/` code is kept whole under its own variant."""
    var err = _list_error(Reply.json(502, _fixture("error_provider_unavailable.json")), "we_provider")
    assert_true(
        err
        == ApiError.Api(
            502, ErrorCode.Provider("provider/internal-unavailable"), Optional[String]("req-provider_unavailable")
        )
    )


def test_the_message_and_suggestion_are_not_kept() raises:
    """No error the client returns repeats the message or the suggestion of the
    answer, which may echo the request."""
    var files: List[String] = ["error_invalid_api_key.json", "error_provider_unavailable.json"]
    for file in files:
        var err = _list_error(Reply.json(400, _fixture(file)), "we_canary")
        assert_true(String(err).find("CANARY").or_else(-1) < 0, String(err))
        assert_true(String(err.code).find("CANARY").or_else(-1) < 0)
        assert_true(err.request_id.value().find("CANARY").or_else(-1) < 0)


def test_a_code_that_is_not_known_is_kept_as_printable_text_and_shortened() raises:
    """An unknown code and a request id keep their printable ASCII only and at
    most 80 characters."""
    var long = _rep("x", 200)
    var body = (
        '{"error": {"code": "weird/\\u0007code ' + long + '", "request_id": "id\\u0001' + long + '"}}'
    )
    var err = _list_error(Reply.json(418, body), "we_unknown")
    assert_equal(err.status, 418)
    assert_true(err.code == ErrorCode.Other(err.code.as_str()))
    assert_true(err.code.as_str().startswith("weird/code"), err.code.as_str())
    assert_equal(err.code.as_str().byte_length(), 80)
    assert_equal(err.request_id.value().byte_length(), 80)
    assert_true(err.request_id.value().startswith("id"))


def test_a_body_with_no_code_is_unparsed() raises:
    """An empty body, an empty object, an error without a code and a list are
    each an `Api` error with the code `unparsed` and no request id."""
    var bodies: List[String] = ["", "{}", '{"error": {"message": "no code"}}', "[1]"]
    for body in bodies:
        var err = _list_error(Reply.json(503, body), "we_unparsed")
        assert_true(err == ApiError.Api(503, ErrorCode.Unparsed(), Optional[String]()), body)
        assert_true(err.code == error_parts(body).code)
        assert_false(Bool(error_parts(body).request_id))


def test_a_redirect_is_not_followed() raises:
    """A 302 is an answer, an `Api` error with no readable code; the client
    asks the one place and never the one it is sent to."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(302, "").with_header("location", "/api/v1/elsewhere"))
    server.on("GET /api/v1/elsewhere", Reply.json(200, '{"data": []}'))
    var err = _err(server.ask(_connect(server, "we_redirect"), Call.ListInstances))
    assert_true(err == ApiError.Api(302, ErrorCode.Unparsed(), Optional[String]()))
    assert_equal(len(server.seen()), 1)


def test_rate_limited_carries_whole_second_retry_after_and_nothing_else() raises:
    """`Retry-After` is read as whole seconds; a date, text and no header read
    as none."""
    var body = _fixture("error_rate_limited.json")
    var headers: List[String] = ["7", "12", "Wed, 21 Oct 2026 07:28:00 GMT", "soon", ""]
    var expected: List[Int] = [7, 12, -1, -1, -1]
    for i in range(len(headers)):
        var reply = Reply.json(429, body)
        if headers[i].byte_length() > 0:
            reply = reply.with_header("retry-after", headers[i])
        var wanted = Optional[Int]()
        if expected[i] >= 0:
            wanted = Optional[Int](expected[i])
        assert_true(
            _list_error(reply, "we_retry") == ApiError.RateLimited(wanted, Optional[String]("req-rate_limited")),
            headers[i],
        )


def test_a_429_without_a_readable_body_is_still_rate_limited() raises:
    """A 429 whose body is not an error object is rate limited, with no retry
    time and no request id."""
    assert_true(
        _list_error(Reply.json(429, "slow down"), "we_429_plain")
        == ApiError.RateLimited(Optional[Int](), Optional[String]())
    )


def _malformed(body: String) raises -> String:
    """The text of the `Malformed` error reading `body` as a list gives."""
    var why = Optional[ApiError]()
    try:
        _ = read_instances(body)
    except e:
        why = e^
    if not why:
        raise Error("accepted: " + body)
    assert_equal(why.value().kind, ApiError.MALFORMED, body)
    return why.value().text


def test_a_success_that_is_not_the_documented_shape_is_malformed() raises:
    """An empty body, text, null, an object where the list is, an instance with
    only an id, and an answer with no data are each malformed, over HTTP too."""
    var bodies: List[String] = [
        "",
        "not json",
        "null",
        '{"data": {}}',
        '{"data": [{"id": "x"}]}',
        '{"nothing": []}',
    ]
    for body in bodies:
        _ = _malformed(body)
    var err = _list_error(Reply.json(200, "not json"), "we_malformed")
    assert_equal(err.kind, ApiError.MALFORMED)
    assert_true(String(err).startswith("the answer cannot be read: unexpected answer shape (line "))


def test_the_malformed_message_quotes_no_part_of_the_answer() raises:
    """The text names the line and the column of the shape and holds nothing of
    the 5000-character body."""
    var why = _malformed('{"data": "' + _rep("y", 5000) + '"}')
    assert_true(why.startswith("unexpected answer shape (line 1, column "), why)
    assert_true(why.find("y").or_else(-1) < 0, why)


def test_an_instance_id_that_could_alter_a_path_is_malformed() raises:
    """An id with dots and slashes, a space, nothing, a slash, a non-ASCII
    letter, or 65 characters is refused, and the refusal names an id."""
    var bad: List[String] = ["../x", "a b", "", "a/b", "é", _rep("a", 65)]
    for text in bad:
        var body = (
            '{"data": [{"id": "'
            + text
            + '", "status": "active", "region": {"name": "r"}, "instance_type": {"name": "t"}}]}'
        )
        assert_true(_malformed(body).find("id").or_else(-1) >= 0, text)


def main() raises:
    test_every_error_fixture_is_read_as_its_exact_variant_status_code_and_request_id()
    test_the_same_error_body_gives_the_same_error_on_each_call()
    test_a_429_is_rate_limited_with_the_retry_after_the_header_carries()
    test_only_the_documented_404_reads_as_an_absent_instance()
    test_documented_error_codes_map_to_their_names()
    test_a_provider_code_stays_a_provider_code()
    test_the_message_and_suggestion_are_not_kept()
    test_a_code_that_is_not_known_is_kept_as_printable_text_and_shortened()
    test_a_body_with_no_code_is_unparsed()
    test_a_redirect_is_not_followed()
    test_rate_limited_carries_whole_second_retry_after_and_nothing_else()
    test_a_429_without_a_readable_body_is_still_rate_limited()
    test_a_success_that_is_not_the_documented_shape_is_malformed()
    test_the_malformed_message_quotes_no_part_of_the_answer()
    test_an_instance_id_that_could_alter_a_path_is_malformed()
    print("test_wire_errors: PASS")
