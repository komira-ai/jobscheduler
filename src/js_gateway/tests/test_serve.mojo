# =============================================================================
# test_serve.mojo: the router and the request decoding, through the gateway's
# serve function over a recording service (js_gateway.serve, input, check).
#
# The port of the route table, specificity, 404 and 405, body limit and
# request-decoding cases of crates/js-api-gateway/tests/gateway.rs,
# tests/requests.rs and src/tests.rs. The service is `StubCalls`, which
# records the call and answers what the test sets, so each case asserts the
# exact request message the gateway built and the exact response bytes.
#
# Differences from the Rust tests: no listener and no body stream; a body that
# repeats a member and then has a syntax fault is NOT_JSON here (the whole
# text is parsed first).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.clients import Role
from js_job_service.caller import Caller
from js_job_service.status import CallStatus

from js_gateway.serve import BODY_LIMIT, Template, bindings_of, capture, specificity
from js_gateway.routes import routes
from js_gateway.testing import Harness, text_of

comptime NOT_AN_ID = '"reason":"the field is not a valid id"'


def _refused(field: String, reason: String) -> String:
    return '{"error":"invalid-argument","field":"' + field + '","reason":"' + reason + '"}'


def _bare(reason: String) -> String:
    return '{"error":"invalid-argument","reason":"' + reason + '"}'


def test_the_routes_are_the_fourteen_calls_in_order() raises:
    var table = routes()
    var seen = String()
    for i in range(len(table)):
        seen += table[i].verb + " " + table[i].template + " " + table[i].rpc + " " + String(table[i].status) + "\n"
    assert_equal(
        seen,
        "POST /v1/jobs SubmitJob 201\n"
        "GET /v1/jobs/{job_id} GetJob 200\n"
        "GET /v1/jobs ListJobs 200\n"
        "POST /v1/jobs/{job_id}:cancel CancelJob 200\n"
        "GET /v1/jobs/{job_id}/result GetResult 200\n"
        "GET /v1/jobs/{job_id}/logs GetLogs 200\n"
        "GET /v1/hosts ListHosts 200\n"
        "POST /v1/hosts/{host_id}:cordon CordonHost 200\n"
        "POST /v1/hosts/{host_id}:uncordon UncordonHost 200\n"
        "POST /v1/hosts/{host_id}:cleartaint ClearHostTaint 200\n"
        "POST /v1/hosts/{host_id}:retire RetireHost 200\n"
        "GET /v1/pools ListPools 200\n"
        "GET /v1/providers ListProviders 200\n"
        "GET /v1/usage GetUsage 200\n",
    )


def test_a_template_parses_into_literals_variables_and_a_verb() raises:
    var cancel = Template.parse("/v1/jobs/{job_id}:cancel").value().copy()
    assert_equal(len(cancel.segments), 3)
    assert_equal(cancel.literals(), 2)
    assert_equal(cancel.verb.value(), "cancel")
    var plain = Template.parse("/v1/jobs").value().copy()
    assert_equal(plain.literals(), 2)
    assert_false(Bool(plain.verb))


def test_a_template_outside_the_grammar_does_not_parse() raises:
    assert_false(Bool(Template.parse("/v2/jobs")))
    assert_false(Bool(Template.parse("/v1/leases/{x}")))
    assert_false(Bool(Template.parse("/v1/agent/x")))
    assert_false(Bool(Template.parse("/v1/{x}/jobs")))
    assert_false(Bool(Template.parse("/v1/jobs/{}")))
    assert_false(Bool(Template.parse("/v1/jobs/{A}")))
    assert_false(Bool(Template.parse("/v1/jobs/UPPER")))
    assert_false(Bool(Template.parse("/v1/jobs//x")))
    assert_false(Bool(Template.parse("/v1/jobs:cancel")))
    assert_false(Bool(Template.parse("/v1/jobs/{x}:Cancel")))
    assert_false(Bool(Template.parse("/v1/jobs/{x}:")))


def test_a_bad_template_makes_every_route_unavailable() raises:
    var table = routes()
    table[0].template = String("/nope")
    assert_false(Bool(bindings_of(table)))


def test_a_template_captures_whole_segments() raises:
    var cancel = Template.parse("/v1/jobs/{job_id}:cancel").value().copy()
    var vars = capture(cancel, "/v1/jobs/abc:cancel").value().copy()
    assert_equal(len(vars), 1)
    assert_equal(vars[0].name, "job_id")
    assert_equal(vars[0].value, "abc")
    assert_false(Bool(capture(cancel, "/v1/jobs/abc")))
    assert_false(Bool(capture(cancel, "/v1/jobs/abc/x:cancel")))
    assert_false(Bool(capture(cancel, "v1/jobs/abc:cancel")))
    var empty = capture(cancel, "/v1/jobs/:cancel").value().copy()
    assert_equal(empty[0].value, "")
    var by_id = Template.parse("/v1/jobs/{job_id}").value().copy()
    assert_false(Bool(capture(by_id, "/v1/pools/x")))
    var wrong_resource = capture(by_id, "/v1/jobs/a:b").value().copy()
    assert_equal(wrong_resource[0].value, "a:b")


def test_a_verb_outranks_a_template_without_one() raises:
    var table = bindings_of(routes()).value().copy()
    var cancel = 0
    var by_id = 0
    var listed = 0
    for i in range(len(table)):
        if table[i].route.rpc == "CancelJob":
            cancel = specificity(table[i])
        if table[i].route.rpc == "GetJob":
            by_id = specificity(table[i])
        if table[i].route.rpc == "ListJobs":
            listed = specificity(table[i])
    assert_true(cancel > by_id)
    assert_equal(by_id, listed)


def test_a_get_by_id_calls_get_job_with_the_id() raises:
    var h = Harness()
    h.calls.reply = String('{"job":{"state":"JOB_STATE_QUEUED","id":"abc"}}')
    var response = h.send("GET", "/v1/jobs/abc")
    assert_equal(Int(response.status), 200)
    assert_equal(h.calls.rpc, "GetJob")
    assert_equal(h.calls.request, '{"jobId":"abc"}')
    assert_equal(text_of(response), '{"job":{"id":"abc","state":"JOB_STATE_QUEUED"}}')
    assert_equal(response.headers[String("content-type")], "application/json")
    assert_equal(response.headers[String("content-length")], String(len(response.body)))


def test_a_submit_answers_201_with_its_body_as_the_request() raises:
    var h = Harness()
    h.calls.reply = String('{"job":{"id":"j1"}}')
    var response = h.send("POST", "/v1/jobs", body='{"spec":{"jobId":"j1","image":"i"}}')
    assert_equal(Int(response.status), 201)
    assert_equal(h.calls.rpc, "SubmitJob")
    assert_equal(h.calls.request, '{"spec":{"jobId":"j1","image":"i"}}')
    assert_equal(text_of(response), '{"job":{"id":"j1"}}')


def test_a_cancel_by_its_verb_answers_200_and_takes_an_empty_body() raises:
    var h = Harness()
    var response = h.send("POST", "/v1/jobs/abc:cancel")
    assert_equal(Int(response.status), 200)
    assert_equal(h.calls.rpc, "CancelJob")
    assert_equal(h.calls.request, '{"jobId":"abc"}')
    assert_equal(text_of(response), "{}")


def test_a_host_verb_sets_the_host_id() raises:
    var h = Harness()
    _ = h.send("POST", "/v1/hosts/h1:cordon")
    assert_equal(h.calls.rpc, "CordonHost")
    assert_equal(h.calls.request, '{"hostId":"h1"}')
    _ = h.send("POST", "/v1/hosts/h2:uncordon")
    assert_equal(h.calls.rpc, "UncordonHost")
    _ = h.send("POST", "/v1/hosts/h3:cleartaint")
    assert_equal(h.calls.rpc, "ClearHostTaint")
    _ = h.send("POST", "/v1/hosts/h4:retire")
    assert_equal(h.calls.rpc, "RetireHost")
    assert_equal(h.calls.request, '{"hostId":"h4"}')
    assert_equal(h.calls.count, 4)


def test_the_listing_routes_take_no_fields() raises:
    var h = Harness()
    _ = h.send("GET", "/v1/hosts")
    assert_equal(h.calls.rpc, "ListHosts")
    _ = h.send("GET", "/v1/pools")
    assert_equal(h.calls.rpc, "ListPools")
    _ = h.send("GET", "/v1/providers")
    assert_equal(h.calls.rpc, "ListProviders")
    _ = h.send("GET", "/v1/usage")
    assert_equal(h.calls.rpc, "GetUsage")
    assert_equal(h.calls.request, "{}")


def test_a_percent_encoded_id_is_decoded_once_and_checked() raises:
    var h = Harness()
    _ = h.send("GET", "/v1/jobs/a%2Eb")
    assert_equal(h.calls.request, '{"jobId":"a.b"}')
    var slash = h.send("GET", "/v1/jobs/a%2Fb")
    assert_equal(Int(slash.status), 400)
    assert_equal(text_of(slash), _refused("jobId", "the field is not a valid id"))
    var raw = h.send("GET", "/v1/jobs/%zz")
    assert_equal(
        text_of(raw),
        _refused("jobId", "the text has a malformed percent escape or does not decode as UTF-8"),
    )
    var empty = h.send("POST", "/v1/jobs/:cancel")
    assert_equal(text_of(empty), _refused("jobId", "the field is not a valid id"))
    assert_equal(h.calls.count, 1)


def test_a_query_sets_lists_maps_and_scalars() raises:
    var h = Harness()
    var response = h.send(
        "GET",
        "/v1/jobs",
        query="pageSize=5&labels[team]=a+b&labels[env]=x&states=JOB_STATE_QUEUED&states=JOB_STATE_RUNNING&&queued_after_ms=7",
    )
    assert_equal(Int(response.status), 200)
    assert_equal(
        h.calls.request,
        '{"labels":{"team":"a b","env":"x"},"pageSize":"5","queuedAfterMs":"7",'
        '"states":["JOB_STATE_QUEUED","JOB_STATE_RUNNING"]}',
    )


def test_a_logs_query_sets_the_stream_and_the_bool() raises:
    var h = Harness()
    _ = h.send("GET", "/v1/jobs/j1/logs", query="stream=LOG_STREAM_STDERR&fromOffset=10&follow=true")
    assert_equal(h.calls.rpc, "GetLogs")
    assert_equal(
        h.calls.request,
        '{"follow":true,"fromOffset":"10","stream":"LOG_STREAM_STDERR","jobId":"j1"}',
    )
    _ = h.send("GET", "/v1/jobs/j1/logs", query="follow=false")
    assert_equal(h.calls.request, '{"follow":false,"jobId":"j1"}')


def test_a_query_that_cannot_be_read_names_its_field() raises:
    var h = Harness()
    assert_equal(
        text_of(h.send("GET", "/v1/jobs", query="bogus=1")),
        _refused("bogus", "the request has no such field"),
    )
    assert_equal(
        text_of(h.send("GET", "/v1/jobs", query="pageSize=1&pageSize=2")),
        _refused("pageSize", "the field is set twice"),
    )
    assert_equal(
        text_of(h.send("GET", "/v1/jobs", query="labels[a]=1&labels[a]=2")),
        _refused("labels", "the field is set twice"),
    )
    var malformed = "a map field is set as name[key]=value, any other field as name=value"
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="labels=x")), _refused("labels", malformed))
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="pageSize[a]=1")), _refused("pageSize", malformed))
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="states[a]=x")), _refused("states", malformed))
    var not_text = "the text has a malformed percent escape or does not decode as UTF-8"
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="pageSize=%zz")), _refused("pageSize", not_text))
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="%zz=1")), _bare(not_text))
    assert_equal(h.calls.count, 0)


def test_a_query_value_of_the_wrong_kind_names_its_field() raises:
    var h = Harness()
    var wrong = "the field is unknown, or does not hold a value of its type"
    assert_equal(text_of(h.send("GET", "/v1/jobs", query="pageSize=abc")), _refused("pageSize", wrong))
    assert_equal(
        text_of(h.send("GET", "/v1/jobs/j/logs", query="follow=yes")), _refused("follow", wrong)
    )
    assert_equal(
        text_of(h.send("GET", "/v1/jobs", query="states=NOT_A_STATE")), _refused("states[0]", wrong)
    )
    assert_equal(h.calls.count, 0)


def test_a_route_that_takes_a_query_takes_no_body() raises:
    var h = Harness()
    var no_body = "this route takes no body; its fields are set by the path and the query"
    assert_equal(text_of(h.send("GET", "/v1/jobs/abc", body="{}")), _bare(no_body))
    assert_equal(h.calls.count, 0)


def test_a_route_that_takes_a_body_takes_no_query() raises:
    var h = Harness()
    var no_query = "this route takes its fields in the body, not in the query"
    assert_equal(text_of(h.send("POST", "/v1/jobs", query="spec=x")), _refused("spec", no_query))
    assert_equal(text_of(h.send("POST", "/v1/jobs", query="zzz=x")), _refused("zzz", no_query))
    assert_equal(h.calls.count, 0)


def test_a_body_must_be_one_json_object_without_repeats() raises:
    var h = Harness()
    assert_equal(text_of(h.send("POST", "/v1/jobs", body="{")), _bare("the body is not valid JSON"))
    assert_equal(text_of(h.send("POST", "/v1/jobs", body="[]")), _bare("the body is not a JSON object"))
    assert_equal(text_of(h.send("POST", "/v1/jobs", body="3")), _bare("the body is not a JSON object"))
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{},"spec":{}}')),
        _bare("an object of the body gives a member twice"),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"image":"a","image":"b"}}')),
        _bare("an object of the body gives a member twice"),
    )
    assert_equal(h.calls.count, 0)
    _ = h.send("POST", "/v1/jobs")
    assert_equal(h.calls.request, "{}")


def test_a_body_field_that_does_not_decode_is_named_by_its_path() raises:
    var h = Harness()
    var wrong = "the field is unknown, or does not hold a value of its type"
    assert_equal(text_of(h.send("POST", "/v1/jobs", body='{"nope":1}')), _refused("nope", wrong))
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"nope":1}}')), _refused("spec.nope", wrong)
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"needs":{"cpuMillis":"x"}}}')),
        _refused("spec.needs.cpuMillis", wrong),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"ports":[{"hostPort":1},{"hostPort":"x"}]}}')),
        _refused("spec.ports[1].hostPort", wrong),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"args":["a",1]}}')),
        _refused("spec.args[1]", wrong),
    )
    assert_equal(h.calls.count, 0)


def test_an_integer_field_holds_an_exact_integer() raises:
    var h = Harness()
    var wrong = "the field is unknown, or does not hold a value of its type"
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"wallLimitSeconds":1.5}}')),
        _refused("spec.wallLimitSeconds", wrong),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"wallLimitSeconds":1e3}}')),
        _refused("spec.wallLimitSeconds", wrong),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"wallLimitSeconds":18446744073709551616}}')),
        _refused("spec.wallLimitSeconds", wrong),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"ports":[{"hostPort":2.5}]}}')),
        _refused("spec.ports[0].hostPort", wrong),
    )
    _ = h.send("POST", "/v1/jobs", body='{"spec":{"wallLimitSeconds":600}}')
    assert_equal(h.calls.request, '{"spec":{"wallLimitSeconds":600}}')


def test_a_field_given_under_both_names_is_set_twice() raises:
    var h = Harness()
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"jobId":"a","job_id":"a"}}')),
        _refused("spec.jobId", "the field is set twice"),
    )


def test_a_field_the_path_sets_may_not_be_in_the_body() raises:
    var h = Harness()
    var by_path = "the field is set by the path"
    assert_equal(
        text_of(h.send("POST", "/v1/hosts/h1:cordon", body='{"hostId":"h2"}')),
        _refused("hostId", by_path),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/hosts/h1:cordon", body='{"host_id":null}')),
        _refused("hostId", by_path),
    )
    assert_equal(
        text_of(h.send("GET", "/v1/jobs/abc/logs", query="jobId=x")), _refused("jobId", by_path)
    )
    assert_equal(h.calls.count, 0)


def test_a_job_id_in_a_body_is_checked_with_the_job_service_words() raises:
    var h = Harness()
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"jobId":"a b"}}')),
        _refused(
            "spec.jobId: has a byte other than a letter, a digit, '.', '_' or '-' at offset 1",
            "the field is not a valid id",
        ),
    )
    assert_equal(
        text_of(h.send("POST", "/v1/jobs", body='{"spec":{"jobId":"' + String("a") * 101 + '"}}')),
        _refused("spec.jobId: is 101 bytes, more than 100", "the field is not a valid id"),
    )
    _ = h.send("POST", "/v1/jobs", body='{"spec":{"jobId":""}}')
    assert_equal(h.calls.count, 1)
    _ = h.send("POST", "/v1/jobs", body='{"spec":{"job_id":"fine-1"}}')
    assert_equal(h.calls.count, 2)


def test_a_path_that_no_template_matches_is_not_found() raises:
    var h = Harness()
    for path in ["/", "/v1", "/v1/nothing", "/v2/jobs", "/v1/jobs/a/b/c", "/v1/jobs/a/result/x"]:
        var response = h.send("GET", path)
        assert_equal(Int(response.status), 404)
        assert_equal(text_of(response), '{"error":"not-found"}')
    assert_equal(h.calls.count, 0)


def test_a_method_no_matching_template_has_is_405_with_allow() raises:
    var h = Harness()
    var jobs = h.send("PUT", "/v1/jobs")
    assert_equal(Int(jobs.status), 405)
    assert_equal(jobs.headers[String("allow")], "POST, GET")
    assert_equal(text_of(jobs), '{"error":"method-not-allowed"}')
    assert_equal(h.send("DELETE", "/v1/jobs/abc").headers[String("allow")], "GET")
    assert_equal(h.send("GET", "/v1/jobs/abc:cancel").headers[String("allow")], "POST")
    assert_equal(h.send("POST", "/v1/pools").headers[String("allow")], "GET")
    assert_equal(h.calls.count, 0)


def test_a_custom_verb_path_is_never_a_job_id() raises:
    var h = Harness()
    _ = h.send("GET", "/v1/jobs/abc:cancel")
    assert_equal(h.calls.count, 0)
    _ = h.send("GET", "/v1/jobs/a:b")
    assert_equal(h.calls.rpc, "")
    assert_equal(h.calls.count, 0)


def test_a_body_over_the_limit_is_413_once_a_route_matches() raises:
    var h = Harness()
    var big = String("x") * (BODY_LIMIT + 1)
    var response = h.send("POST", "/v1/jobs", body=big)
    assert_equal(Int(response.status), 413)
    assert_equal(text_of(response), '{"error":"request-too-large"}')
    assert_equal(Int(h.send("POST", "/v1/nowhere", body=big).status), 404)
    assert_equal(Int(h.send("GET", "/v1/jobs", body=big).status), 413)
    assert_equal(h.calls.count, 0)


def test_a_body_at_the_limit_is_read() raises:
    var h = Harness()
    var padding = String(" ") * (BODY_LIMIT - 2)
    var response = h.send("POST", "/v1/jobs", body="{}" + padding)
    assert_equal(Int(response.status), 201)
    assert_equal(h.calls.count, 1)


def test_the_caller_reaches_the_call() raises:
    var h = Harness()
    _ = h.send("GET", "/v1/pools")
    assert_false(Bool(h.calls.caller))
    _ = h.send("GET", "/v1/pools", caller=Optional[Caller](Caller(String("ops"), Role.Operator)))
    assert_equal(h.calls.caller.value().name, "ops")
    assert_true(h.calls.caller.value().role == Role.Operator)


def test_a_failed_call_is_answered_by_the_error_table() raises:
    var h = Harness()
    h.calls.failure = Optional[CallStatus](CallStatus.unknown_job())
    var response = h.send("GET", "/v1/jobs/abc")
    assert_equal(Int(response.status), 404)
    assert_equal(text_of(response), '{"error":"unknown-job"}')
    h.calls.failure = Optional[CallStatus](CallStatus.internal(String("secret detail")))
    var internal = h.send("GET", "/v1/jobs/abc")
    assert_equal(Int(internal.status), 500)
    assert_equal(text_of(internal), '{"error":"internal"}')


def test_a_response_is_written_with_its_keys_in_order() raises:
    var h = Harness()
    h.calls.reply = String('{"b":1,"a":{"d":[{"z":1,"y":2}],"c":true}}')
    assert_equal(text_of(h.send("GET", "/v1/pools")), '{"a":{"c":true,"d":[{"y":2,"z":1}]},"b":1}')
    h.calls.reply = String()
    assert_equal(text_of(h.send("GET", "/v1/pools")), "{}")
    h.calls.reply = String("not json")
    var broken = h.send("GET", "/v1/pools")
    assert_equal(Int(broken.status), 500)
    assert_equal(text_of(broken), '{"error":"internal"}')


def test_without_routes_every_request_is_internal() raises:
    var h = Harness()
    h.bindings = None
    var response = h.send("GET", "/v1/pools")
    assert_equal(Int(response.status), 500)
    assert_equal(text_of(response), '{"error":"internal"}')
    assert_equal(h.calls.count, 0)


def main() raises:
    test_the_routes_are_the_fourteen_calls_in_order()
    print("test_the_routes_are_the_fourteen_calls_in_order: PASS")
    test_a_template_parses_into_literals_variables_and_a_verb()
    print("test_a_template_parses_into_literals_variables_and_a_verb: PASS")
    test_a_template_outside_the_grammar_does_not_parse()
    print("test_a_template_outside_the_grammar_does_not_parse: PASS")
    test_a_bad_template_makes_every_route_unavailable()
    print("test_a_bad_template_makes_every_route_unavailable: PASS")
    test_a_template_captures_whole_segments()
    print("test_a_template_captures_whole_segments: PASS")
    test_a_verb_outranks_a_template_without_one()
    print("test_a_verb_outranks_a_template_without_one: PASS")
    test_a_get_by_id_calls_get_job_with_the_id()
    print("test_a_get_by_id_calls_get_job_with_the_id: PASS")
    test_a_submit_answers_201_with_its_body_as_the_request()
    print("test_a_submit_answers_201_with_its_body_as_the_request: PASS")
    test_a_cancel_by_its_verb_answers_200_and_takes_an_empty_body()
    print("test_a_cancel_by_its_verb_answers_200_and_takes_an_empty_body: PASS")
    test_a_host_verb_sets_the_host_id()
    print("test_a_host_verb_sets_the_host_id: PASS")
    test_the_listing_routes_take_no_fields()
    print("test_the_listing_routes_take_no_fields: PASS")
    test_a_percent_encoded_id_is_decoded_once_and_checked()
    print("test_a_percent_encoded_id_is_decoded_once_and_checked: PASS")
    test_a_query_sets_lists_maps_and_scalars()
    print("test_a_query_sets_lists_maps_and_scalars: PASS")
    test_a_logs_query_sets_the_stream_and_the_bool()
    print("test_a_logs_query_sets_the_stream_and_the_bool: PASS")
    test_a_query_that_cannot_be_read_names_its_field()
    print("test_a_query_that_cannot_be_read_names_its_field: PASS")
    test_a_query_value_of_the_wrong_kind_names_its_field()
    print("test_a_query_value_of_the_wrong_kind_names_its_field: PASS")
    test_a_route_that_takes_a_query_takes_no_body()
    print("test_a_route_that_takes_a_query_takes_no_body: PASS")
    test_a_route_that_takes_a_body_takes_no_query()
    print("test_a_route_that_takes_a_body_takes_no_query: PASS")
    test_a_body_must_be_one_json_object_without_repeats()
    print("test_a_body_must_be_one_json_object_without_repeats: PASS")
    test_a_body_field_that_does_not_decode_is_named_by_its_path()
    print("test_a_body_field_that_does_not_decode_is_named_by_its_path: PASS")
    test_an_integer_field_holds_an_exact_integer()
    print("test_an_integer_field_holds_an_exact_integer: PASS")
    test_a_field_given_under_both_names_is_set_twice()
    print("test_a_field_given_under_both_names_is_set_twice: PASS")
    test_a_field_the_path_sets_may_not_be_in_the_body()
    print("test_a_field_the_path_sets_may_not_be_in_the_body: PASS")
    test_a_job_id_in_a_body_is_checked_with_the_job_service_words()
    print("test_a_job_id_in_a_body_is_checked_with_the_job_service_words: PASS")
    test_a_path_that_no_template_matches_is_not_found()
    print("test_a_path_that_no_template_matches_is_not_found: PASS")
    test_a_method_no_matching_template_has_is_405_with_allow()
    print("test_a_method_no_matching_template_has_is_405_with_allow: PASS")
    test_a_custom_verb_path_is_never_a_job_id()
    print("test_a_custom_verb_path_is_never_a_job_id: PASS")
    test_a_body_over_the_limit_is_413_once_a_route_matches()
    print("test_a_body_over_the_limit_is_413_once_a_route_matches: PASS")
    test_a_body_at_the_limit_is_read()
    print("test_a_body_at_the_limit_is_read: PASS")
    test_the_caller_reaches_the_call()
    print("test_the_caller_reaches_the_call: PASS")
    test_a_failed_call_is_answered_by_the_error_table()
    print("test_a_failed_call_is_answered_by_the_error_table: PASS")
    test_a_response_is_written_with_its_keys_in_order()
    print("test_a_response_is_written_with_its_keys_in_order: PASS")
    test_without_routes_every_request_is_internal()
    print("test_without_routes_every_request_is_internal: PASS")
