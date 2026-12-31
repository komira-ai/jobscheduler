# =============================================================================
# test_http_catalog.mojo: the catalog reads of the real client: the request
# each makes (path, query, pages) and the records each answer is read into.
# The SKU table and the catalog over the client are test_http_prices.mojo.
#
# The port of the first nine tests of crates/js-provider-gce/tests/http/
# catalog.rs: machine_types_are_requested_and_read_into_the_model,
# machine_types_in_two_pages_are_read_whole, an_empty_next_token_ends_the_walk,
# a_page_that_fails_or_repeats_its_token_fails_the_list,
# an_unreachable_scope_makes_the_list_incomplete,
# a_machine_type_with_a_missing_or_bad_field_is_unreadable,
# accelerator_types_are_requested_and_read_into_the_model,
# an_accelerator_type_with_a_missing_or_bad_field_is_unreadable,
# region_quotas_are_requested_and_read_into_the_model and
# a_quota_with_a_missing_or_bad_number_is_unreadable. Every answer is written
# by hand from the documented response shapes; the project, regions and zones
# are made up. The scripted transport of the Rust crate is a server on the
# loopback address (port 0), see test_credential.mojo for the API.
#
# What differs from the Rust tests, by design of the port (the generated
# clients of komira read each answer into typed messages):
#   * `returnPartialSuccess` is not sent (the pinned message has no such
#     field): the query of an aggregated list is `maxResults=500` and, on the
#     next page, `pageToken=<token>`, in that order, and the tests assert the
#     parameter is absent. `unreachables` in the answer is still `Incomplete`.
#   * An answer is decoded whole, so the scopes of zones that were not asked
#     for, a region scope and a global scope hold readable elements here (the
#     Rust test put elements that would not parse there), and still give no
#     machine type.
#   * A field that is missing is `Unreadable("<field> is missing")`; a field
#     of the wrong kind is `Unreadable` with komira's decode text, so these
#     cases assert the written form starts `the answer cannot be read: `. A
#     quota number is checked by the client itself: its text is exact. A quota
#     number written as a string is read by the decoder as a number and is not
#     a case here.
#   * An answer with no `quotas` (absent or empty) is
#     `Unreadable("quotas is missing")`.
#
# Catches: a request sent to the wrong path, one that drops a page parameter,
# a zone URL kept whole, a scope of another zone read, a walk that stops at the
# first page or asks for an empty token, a walk that returns the rows it has
# when a page fails, one that loops, a partial answer returned as whole, a
# field that defaults to zero or to empty, a request for the wrong resource, a
# usage that defaults to zero, and a bad number truncated into a quota.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import (
    AcceleratorTypeInfo,
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Project,
    QuotaMetric,
    Region,
    Zone,
)

comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _COMPUTE = "/compute/v1/projects/sample-project"
comptime _TYPES = "GET /compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500"
comptime _ACCELERATORS = "GET /compute/v1/projects/sample-project/aggregated/acceleratorTypes?maxResults=500"
comptime _REGION = "GET /compute/v1/projects/sample-project/regions/region-one"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _UNREADABLE = "the answer cannot be read: "


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _zones() raises -> List[Zone]:
    var out = List[Zone]()
    out.append(_zone("region-one-a"))
    out.append(_zone("region-one-b"))
    return out^


def _project() raises -> Project:
    return Project.new("sample-project")


def _region() raises -> Region:
    return _zone("region-one-a").region()


def _server() raises -> CannedServer:
    var server = CannedServer.plain()
    var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
    server.on(_TOKEN_ROUTE, Reply.json(200, token))
    return server^


def _client(server: CannedServer) raises -> HttpGce:
    return HttpGce.new(
        Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
        Endpoints.at("127.0.0.1", server.port()),
        _PATIENT_MS,
        TokenTime.manual(_NOW),
    )


def _api_requests(server: CannedServer) -> List[Seen]:
    var out = List[Seen]()
    for seen in server.seen():
        if seen.target.startswith(_COMPUTE):
            out.append(seen.copy())
    return out^


def _error_body(code: Int, reason: String) -> String:
    return String(
        '{"error":{"code":',
        code,
        ',"message":"private text","status":"STATUS_TEXT","errors":[{"reason":"',
        reason,
        '","message":"private text"}]}}',
    )


# --- the answers, written by hand --------------------------------------------


def _scope(kind: String, *elements: String) -> String:
    """A scope of an aggregated list holding `elements` under `kind`."""
    var out = String('{"', kind, '":[')
    for i in range(len(elements)):
        if i > 0:
            out += ","
        out += elements[i]
    return out + "]}"


def _no_results(name: String) -> String:
    """The scope of a zone with nothing on this page: a warning in place of the
    list."""
    return String(
        '{"warning":{"code":"NO_RESULTS_ON_PAGE","message":"There are no results for scope zones/',
        name,
        ' on this page.","data":[{"key":"scope","value":"zones/',
        name,
        '"}]}}',
    )


def _listing(items: String, next: Optional[String] = None) -> String:
    var out = String('{"id":"projects/sample-project/aggregated/list","items":', items)
    if next:
        out += String(',"nextPageToken":"', next.value(), '"')
    return out + "}"


def _machine_json(name: String, zone: String) -> String:
    """A machine type of 8 vCPUs in `zone` (a name or a URL), with no
    accelerator."""
    return String(
        '{"name":"', name, '","zone":"', zone, '","guestCpus":8,"memoryMb":30720,"isSharedCpu":false}'
    )


def _a2_json(zone: String) -> String:
    return String(
        '{"name":"a2-highgpu-1g","zone":"',
        zone,
        '","guestCpus":12,"memoryMb":87040,',
        '"accelerators":[{"guestAcceleratorType":"nvidia-tesla-a100","guestAcceleratorCount":1}],',
        '"architecture":"X86_64"}',
    )


def _accelerator_json(name: String, zone: String, max: Int) -> String:
    return String(
        '{"name":"', name, '","zone":"', zone, '","description":"made-up","maximumCardsPerInstance":', max, "}"
    )


def _url_of(zone: String) -> String:
    return "https://www.googleapis.com/compute/v1/projects/sample-project/zones/" + zone


def _without(text: String, key: String) raises -> String:
    """The object `text` without its member `key`."""
    var doc = parse_json_value(text)
    var out = JsonValue.empty_object()
    for i in range(doc.num_members()):
        if doc.key_at(i) != key:
            out.set_member(doc.key_at(i), doc.value_at(i))
    return out.serialize()


def _with(text: String, key: String, raw: String) raises -> String:
    """The object `text` with its member `key` set to the JSON text `raw`."""
    var doc = parse_json_value(_without(text, key))
    doc.set_member(key, parse_json_value(raw))
    return doc.serialize()


def _info(name: String, zone_name: String) raises -> MachineTypeInfo:
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=_zone(zone_name),
        vcpus=8,
        memory_mib=30720,
        accelerators=List[AttachedAccelerator](),
        arch=Optional[ArchName](),
    )


# --- one call ------------------------------------------------------------------


def _machine_types_of(*pages: String) raises -> Asked:
    """`machine_types` against a server that answers the pages in order."""
    var server = _server()
    for page in pages:
        server.on(_TYPES, Reply.json(200, page))
    return ask(server, _client(server), Ask.machine_types(_project(), _zones()))


def _accelerator_types_of(page: String) raises -> Asked:
    var server = _server()
    server.on(_ACCELERATORS, Reply.json(200, page))
    return ask(server, _client(server), Ask.accelerator_types(_project(), _zones()))


def _quotas_of(body: String) raises -> Asked:
    var server = _server()
    server.on(_REGION, Reply.json(200, body))
    return ask(server, _client(server), Ask.region_quotas(_project(), _region()))


def _machine_page(element: String) -> String:
    return _listing('{"zones/region-one-a":' + _scope("machineTypes", element) + "}")


def _accelerator_page(element: String) -> String:
    return _listing('{"zones/region-one-a":' + _scope("acceleratorTypes", element) + "}")


def _unreadable(got: Asked) -> Bool:
    return Bool(got.error) and String(got.error.value()).startswith(_UNREADABLE)


def _says(got: Asked, text: String) -> Bool:
    return Bool(got.error) and got.error.value() == ApiError.Unreadable(text)


def test_machine_types_are_requested_and_read_into_the_model() raises:
    """`machine_types` is one GET of the project's aggregated machine types
    with the largest page size and no partial-success flag, with the bearer
    token, and the answer is read into the records: a type with a built-in
    accelerator and a stated architecture, a type whose zone is a URL, and
    nothing from a zone that has a warning in place of a list, from a zone that
    was not asked for, from a region scope or from a global one."""
    var items = String(
        '{"zones/region-one-a":',
        _scope("machineTypes", _a2_json("region-one-a"), _machine_json("n1-standard-8", _url_of("region-one-a"))),
        ',"zones/region-one-b":',
        _no_results("region-one-b"),
        ',"zones/region-two-a":',
        _scope("machineTypes", _machine_json("q9-other", "region-two-a")),
        ',"regions/region-one":',
        _scope("machineTypes", _machine_json("q9-regional", "region-one-a")),
        ',"global":{}}',
    )
    var server = _server()
    server.on(_TYPES, Reply.json(200, _listing(items)))
    var got = ask(server, _client(server), Ask.machine_types(_project(), _zones()))
    assert_false(Bool(got.error))
    assert_equal(len(got.machine_types), 2)
    var a2 = MachineTypeInfo(
        name=MachineTypeName("a2-highgpu-1g"),
        zone=_zone("region-one-a"),
        vcpus=12,
        memory_mib=87040,
        accelerators=List[AttachedAccelerator](),
        arch=Optional[ArchName](ArchName("X86_64")),
    )
    a2.accelerators.append(
        AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-tesla-a100"), count=1)
    )
    assert_true(got.machine_types[0] == a2)
    assert_true(got.machine_types[1] == _info("n1-standard-8", "region-one-a"))
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, "/compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500")
    assert_false("returnPartialSuccess" in calls[0].target)
    assert_equal(calls[0].header("authorization").value(), "Bearer example-access-token")
    assert_equal(len(server.seen()), 2)


def test_machine_types_in_two_pages_are_read_whole() raises:
    """A list in two pages is read whole and in order: the second request
    carries the first answer's token as `pageToken` and the first carries none,
    and every other parameter is repeated."""
    var first = '{"zones/region-one-a":' + _scope("machineTypes", _machine_json("q9-one", "region-one-a")) + "}"
    var second = '{"zones/region-one-b":' + _scope("machineTypes", _machine_json("q9-two", "region-one-b")) + "}"
    var server = _server()
    server.on(_TYPES, Reply.json(200, _listing(first, Optional[String]("page2"))))
    server.on(_TYPES + "&pageToken=page2", Reply.json(200, _listing(second)))
    var got = ask(server, _client(server), Ask.machine_types(_project(), _zones()))
    assert_false(Bool(got.error))
    assert_equal(len(got.machine_types), 2)
    assert_equal(got.machine_types[0].name.as_str(), "q9-one")
    assert_equal(got.machine_types[1].name.as_str(), "q9-two")
    var calls = _api_requests(server)
    assert_equal(len(calls), 2)
    assert_equal(calls[0].target, "/compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500")
    assert_equal(
        calls[1].target,
        "/compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500&pageToken=page2",
    )


def test_an_empty_next_token_ends_the_walk() raises:
    """An empty next-page token ends the walk after one request."""
    var items = '{"zones/region-one-a":' + _scope("machineTypes", _machine_json("q9-one", "region-one-a")) + "}"
    var server = _server()
    server.on(_TYPES, Reply.json(200, _listing(items, Optional[String](""))))
    var got = ask(server, _client(server), Ask.machine_types(_project(), _zones()))
    assert_false(Bool(got.error))
    assert_equal(len(got.machine_types), 1)
    assert_equal(len(_api_requests(server)), 1)


def test_a_page_that_fails_or_repeats_its_token_fails_the_list() raises:
    """A walk whose second page fails fails with that page's error (a denial),
    a first page that fails fails with its error (a throttle) after one
    request, and a page that repeats the token it was asked with is
    incomplete: no short list is ever returned."""
    var items = '{"zones/region-one-a":' + _scope("machineTypes", _machine_json("q9-one", "region-one-a")) + "}"
    var denied = _server()
    denied.on(_TYPES, Reply.json(200, _listing(items, Optional[String]("page2"))))
    denied.on(_TYPES + "&pageToken=page2", Reply.json(403, _error_body(403, "forbidden")))
    var first = ask(denied, _client(denied), Ask.machine_types(_project(), _zones()))
    assert_true(Bool(first.error))
    assert_true(first.error.value() == ApiError.answered("forbidden"))
    assert_equal(len(first.machine_types), 0)
    assert_equal(len(_api_requests(denied)), 2)
    var slow = _server()
    slow.on(_TYPES, Reply.json(429, _error_body(429, "rateLimitExceeded")))
    var second = ask(slow, _client(slow), Ask.machine_types(_project(), _zones()))
    assert_true(Bool(second.error))
    assert_true(second.error.value() == ApiError.answered("rateLimitExceeded"))
    assert_equal(len(_api_requests(slow)), 1)
    var same = _server()
    same.on(_TYPES, Reply.json(200, _listing(items, Optional[String]("same"))))
    same.on(_TYPES + "&pageToken=same", Reply.json(200, _listing(items, Optional[String]("same"))))
    var third = ask(same, _client(same), Ask.machine_types(_project(), _zones()))
    assert_true(Bool(third.error))
    assert_true(third.error.value() == ApiError.Incomplete())
    assert_equal(len(third.machine_types), 0)


def test_an_unreachable_scope_makes_the_list_incomplete() raises:
    """An aggregated list that names an unreachable scope is incomplete, for
    machine types and for accelerator types, even when the scope is not one
    asked for, and an empty `unreachables` list is not."""
    var items = '{"zones/region-one-a":' + _scope("machineTypes", _machine_json("q9-one", "region-one-a")) + "}"
    var page = _with(_listing(items), "unreachables", '["zones/region-two-a"]')
    var machines = _machine_types_of(page)
    assert_true(Bool(machines.error))
    assert_true(machines.error.value() == ApiError.Incomplete())
    var empty = '{"zones/region-one-a":' + _scope("acceleratorTypes") + "}"
    var accelerators = _accelerator_types_of(_with(_listing(empty), "unreachables", '["zones/region-one-b"]'))
    assert_true(Bool(accelerators.error))
    assert_true(accelerators.error.value() == ApiError.Incomplete())
    var whole = _machine_types_of(_with(_listing(items), "unreachables", "[]"))
    assert_false(Bool(whole.error))
    assert_equal(len(whole.machine_types), 1)


def test_a_machine_type_with_a_missing_or_bad_field_is_unreadable() raises:
    """A machine type answer missing a field the documentation gives is
    unreadable and names the field; one holding a field that is not what it
    says (text, a count that fits 32 bits, a list) is unreadable; so is an
    answer with no `items` and a scope whose list is not a list."""
    var base = _machine_json("q9-one", "region-one-a")
    var fields: List[String] = ["name", "zone", "guestCpus", "memoryMb"]
    for field in fields:
        assert_true(_says(_machine_types_of(_machine_page(_without(base, field))), field + " is missing"), field)
    assert_true(
        _says(
            _machine_types_of(_machine_page(_with(base, "accelerators", '[{"guestAcceleratorCount":1}]'))),
            "guestAcceleratorType is missing",
        )
    )
    assert_true(
        _says(
            _machine_types_of(
                _machine_page(_with(base, "accelerators", '[{"guestAcceleratorType":"nvidia-tesla-t4"}]'))
            ),
            "guestAcceleratorCount is missing",
        )
    )
    var bad = List[String]()
    bad.append(_with(base, "name", "7"))
    bad.append(_with(base, "zone", '"Bad Zone"'))
    bad.append(_with(base, "guestCpus", '"eight"'))
    bad.append(_with(base, "guestCpus", "5000000000"))
    bad.append(_with(base, "guestCpus", "-1"))
    bad.append(_with(base, "memoryMb", "1.5"))
    bad.append(_with(base, "accelerators", '"none"'))
    bad.append(_with(base, "architecture", "64"))
    for element in bad:
        var got = _machine_types_of(_machine_page(element))
        assert_true(_unreadable(got), element)
        assert_equal(len(got.machine_types), 0, element)
    assert_true(_says(_machine_types_of('{"id":"list"}'), "items is missing"))
    assert_true(
        _unreadable(_machine_types_of(_listing('{"zones/region-one-a":{"machineTypes":"none"}}')))
    )


def test_accelerator_types_are_requested_and_read_into_the_model() raises:
    """`accelerator_types` is one GET of the project's aggregated accelerator
    types with the same query, and the answer is read into the records of the
    zones asked for (a zone given as a URL is its name), with the other zones'
    scopes and the warning scope giving nothing."""
    var items = String(
        '{"zones/region-one-a":',
        _scope(
            "acceleratorTypes",
            _accelerator_json("nvidia-tesla-t4", "region-one-a", 4),
            _accelerator_json("nvidia-l4", _url_of("region-one-a"), 8),
        ),
        ',"zones/region-one-b":',
        _no_results("region-one-b"),
        ',"zones/region-two-a":',
        _scope("acceleratorTypes", _accelerator_json("nvidia-tesla-p4", "region-two-a", 2)),
        "}",
    )
    var server = _server()
    server.on(_ACCELERATORS, Reply.json(200, _listing(items)))
    var got = ask(server, _client(server), Ask.accelerator_types(_project(), _zones()))
    assert_false(Bool(got.error))
    assert_equal(len(got.accelerator_types), 2)
    var t4 = AcceleratorTypeInfo(
        name=AcceleratorTypeName("nvidia-tesla-t4"), zone=_zone("region-one-a"), max_per_instance=UInt32(4)
    )
    var l4 = AcceleratorTypeInfo(
        name=AcceleratorTypeName("nvidia-l4"), zone=_zone("region-one-a"), max_per_instance=UInt32(8)
    )
    assert_true(got.accelerator_types[0] == t4)
    assert_true(got.accelerator_types[1] == l4)
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    assert_equal(calls[0].target, "/compute/v1/projects/sample-project/aggregated/acceleratorTypes?maxResults=500")
    assert_false("returnPartialSuccess" in calls[0].target)


def test_an_accelerator_type_with_a_missing_or_bad_field_is_unreadable() raises:
    """An accelerator type missing a field is unreadable and names it; one with
    a bad field is unreadable."""
    var base = _accelerator_json("nvidia-tesla-t4", "region-one-a", 4)
    var fields: List[String] = ["name", "zone", "maximumCardsPerInstance"]
    for field in fields:
        assert_true(
            _says(_accelerator_types_of(_accelerator_page(_without(base, field))), field + " is missing"), field
        )
    assert_true(_unreadable(_accelerator_types_of(_accelerator_page(_with(base, "zone", '"nowhere"')))))
    assert_true(
        _unreadable(_accelerator_types_of(_accelerator_page(_with(base, "maximumCardsPerInstance", '"four"'))))
    )


def test_region_quotas_are_requested_and_read_into_the_model() raises:
    """`region_quotas` is one GET of the region with no query, and its `quotas`
    become records: whole numbers written with or without a fraction of zero, a
    quota with no usage, and a limit of zero."""
    var body = String(
        '{"name":"region-one","quotas":[',
        '{"metric":"CPUS","limit":24.0,"usage":8.0},',
        '{"metric":"NVIDIA_A100_GPUS","limit":16,"usage":0},',
        '{"metric":"PREEMPTIBLE_NVIDIA_L4_GPUS","limit":0}]}',
    )
    var server = _server()
    server.on(_REGION, Reply.json(200, body))
    var got = ask(server, _client(server), Ask.region_quotas(_project(), _region()))
    assert_false(Bool(got.error))
    assert_equal(len(got.quotas), 3)
    assert_true(got.quotas[0] == QuotaMetric(metric="CPUS", limit=24, usage=Optional[UInt64](8)))
    assert_true(got.quotas[1] == QuotaMetric(metric="NVIDIA_A100_GPUS", limit=16, usage=Optional[UInt64](0)))
    assert_true(
        got.quotas[2] == QuotaMetric(metric="PREEMPTIBLE_NVIDIA_L4_GPUS", limit=0, usage=Optional[UInt64]())
    )
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, "/compute/v1/projects/sample-project/regions/region-one")


def _whole(name: String) -> String:
    return name + " is not a whole number that is not negative"


def test_a_quota_with_a_missing_or_bad_number_is_unreadable() raises:
    """A region answer with no `quotas`, or a quota with no metric or limit, or
    a limit or usage that is fractional, negative or beyond what a number holds
    exactly, is unreadable and says why; a bad number is never truncated or
    clamped into a quota."""
    assert_true(_says(_quotas_of('{"name":"region-one"}'), "quotas is missing"))
    assert_true(_says(_quotas_of('{"quotas":[{"limit":1}]}'), "metric is missing"))
    assert_true(_says(_quotas_of('{"quotas":[{"metric":"CPUS"}]}'), "limit is missing"))
    var limits: List[String] = ["2.5", "-1", "1e300"]
    for limit in limits:
        var got = _quotas_of('{"quotas":[{"metric":"CPUS","limit":' + limit + "}]}")
        assert_true(_says(got, _whole("limit")), limit)
        assert_equal(len(got.quotas), 0)
    var usages: List[String] = ["0.5", "-3.0"]
    for usage in usages:
        var got = _quotas_of('{"quotas":[{"metric":"CPUS","limit":4,"usage":' + usage + "}]}")
        assert_true(_says(got, _whole("usage")), usage)


def main() raises:
    test_machine_types_are_requested_and_read_into_the_model()
    test_machine_types_in_two_pages_are_read_whole()
    test_an_empty_next_token_ends_the_walk()
    test_a_page_that_fails_or_repeats_its_token_fails_the_list()
    test_an_unreachable_scope_makes_the_list_incomplete()
    test_a_machine_type_with_a_missing_or_bad_field_is_unreadable()
    test_accelerator_types_are_requested_and_read_into_the_model()
    test_an_accelerator_type_with_a_missing_or_bad_field_is_unreadable()
    test_region_quotas_are_requested_and_read_into_the_model()
    test_a_quota_with_a_missing_or_bad_number_is_unreadable()
    print("test_http_catalog: PASS")
