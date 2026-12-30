# =============================================================================
# test_http_instances.mojo: the list of instances of the real client (the
# request it makes and the page it reads), and the accelerators an insert
# attaches to an N1 type.
#
# The port of the last seven tests of crates/js-provider-gce/tests/http/
# launch.rs: list_instances_reads_every_scope_and_sends_the_filter_and_token,
# list_instances_reports_unreachable_scopes_and_the_end_of_the_list,
# a_list_answer_that_cannot_be_read_is_unreadable,
# an_insert_with_attached_t4_sends_its_guest_accelerators (and the p4 and the
# v100 ones) and
# an_insert_with_no_attached_accelerator_sends_no_guest_accelerators. The
# scripted transport of the Rust crate is a server on the loopback address
# (port 0), see test_credential.mojo for the API and test_http_launch.mojo for
# the insert.
#
# The API these tests assume, besides those: the list is
#   GET /compute/v1/projects/<p>/aggregated/instances
# with the query `filter=<terms joined by AND>` when there are labels (each term
# `labels.<key> = "<value>"`, percent-encoded as komira's clients write it) and
# `pageToken=<token>` when there is one, in that order, and no query at all
# when there is neither. `returnPartialSuccess` is not sent (the pinned message
# has no such field); `unreachables` in the answer is `unreachable` of the
# page. An instance row that cannot be read is `Unreadable` (the decode text of
# komira when the message cannot be decoded: the written form starts `the
# answer cannot be read: `). `InstancePage(items, next_page_token:
# Optional[String], unreachable: Bool)`.
#
# Catches: a filter that is not encoded or is sent empty, a list that reads one
# scope only, a page token that is dropped, an unreachable scope that goes
# unreported, a list that drops what it cannot read, a count sent as a string,
# an accelerator type path with the wrong form, and an empty list sent for a
# machine type whose accelerators are part of it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from js_elastic import AcquireId, SchedulerId

from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import (
    HostMaintenance,
    ImagePath,
    InsertRequest,
    InstanceStatus,
    InstanceName,
    Label,
    ListFilter,
    NetworkInterface,
    Payload,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import AcceleratorTypeName, AttachedAccelerator, MachineTypeName, Project, Zone

comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _LIST = "/compute/v1/projects/sample-project/aggregated/instances"
comptime _ZONE_PATH = "/compute/v1/projects/sample-project/zones/region-one-a"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _UNREADABLE = "the answer cannot be read: "
comptime _IMAGE = "projects/image-project/global/images/js-agent-x86"


def _zone_url(name: String) -> String:
    return "https://www.googleapis.com/compute/v1/projects/sample-project/zones/" + name


def _project() raises -> Project:
    return Project.new("sample-project")


def _label(key: String, value: String) -> Label:
    return Label(key=key, value=value)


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
        if seen.target.startswith("/compute/"):
            out.append(seen.copy())
    return out^


def _instance_json(id: String, name: String, status: String, zone: String) -> String:
    return String(
        '{"id":"',
        id,
        '","name":"',
        name,
        '","status":"',
        status,
        '","machineType":"',
        _zone_url(zone),
        '/machineTypes/q9-standard-2","zone":"',
        _zone_url(zone),
        '","labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"}}',
    )


def _filter(var labels: List[Label], token: Optional[String]) raises -> ListFilter:
    return ListFilter(project=_project(), labels=labels^, page_token=token.copy())


def _no_labels() -> List[Label]:
    return List[Label]()


def test_list_instances_reads_every_scope_and_sends_the_filter_and_token() raises:
    """`list_instances` is one GET of the project's aggregated instances with
    the label terms joined by AND as the `filter` and the page token as
    `pageToken`, percent-encoded and in that order, with no partial-success
    flag; it reads the instances of every scope (two zones), skips a scope that
    holds a warning instead of instances, and answers the next page token."""
    var body = String(
        '{"items":{"zones/region-one-a":{"instances":[',
        _instance_json("1234567890123456789", "js-vm-one", "RUNNING", "region-one-a"),
        ']},"zones/region-one-b":{"instances":[',
        _instance_json("1234567890123456790", "js-vm-two", "STAGING", "region-one-b"),
        ",",
        _instance_json("1234567890123456791", "js-vm-three", "TERMINATED", "region-one-b"),
        ']},"zones/region-one-c":{"warning":{"code":"NO_RESULTS_ON_PAGE"}}},"nextPageToken":"page-3"}',
    )
    var target = String(
        _LIST,
        "?filter=labels.js-scheduler%20%3D%20%22sched-one%22%20AND%20labels.js-acquire-id%20%3D%20%22acquire-1%22",
        "&pageToken=page-2",
    )
    var server = _server()
    server.on("GET " + target, Reply.json(200, body))
    var labels = List[Label]()
    labels.append(_label("js-scheduler", "sched-one"))
    labels.append(_label("js-acquire-id", "acquire-1"))
    var got = ask(server, _client(server), Ask.list(_filter(labels^, Optional[String]("page-2"))))
    assert_false(Bool(got.error))
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, target)
    assert_false("returnPartialSuccess" in calls[0].target)
    assert_equal(calls[0].header("authorization").value(), "Bearer example-access-token")
    var page = got.page.value().copy()
    assert_equal(len(page.items), 3)
    assert_equal(page.items[0].name, "js-vm-one")
    assert_equal(page.items[0].zone.as_str(), "region-one-a")
    assert_equal(page.items[1].name, "js-vm-two")
    assert_equal(page.items[1].zone.as_str(), "region-one-b")
    assert_equal(page.items[2].name, "js-vm-three")
    assert_equal(page.items[2].zone.as_str(), "region-one-b")
    assert_true(page.items[0].status == InstanceStatus.Running())
    assert_true(page.items[1].status == InstanceStatus.Staging())
    assert_true(page.items[2].status == InstanceStatus.Terminated())
    assert_equal(page.next_page_token.value(), "page-3")
    assert_false(page.unreachable)


def test_list_instances_reports_unreachable_scopes_and_the_end_of_the_list() raises:
    """A list with no labels sends no `filter` and no page token sends no
    `pageToken` (no query at all); an answer with unreachable scopes is a page
    marked unreachable; an empty next page token and an absent one both end the
    list; an answer with no `items` is an empty page."""
    var server = _server()
    var route = "GET " + _LIST
    server.on(
        route,
        Reply.json(
            200,
            String(
                '{"items":{"zones/region-one-a":{"warning":{"code":"UNREACHABLE"}}},',
                '"nextPageToken":"","unreachables":["zones/region-one-b"]}',
            ),
        ),
    )
    server.on(route, Reply.json(200, "{}"))
    server.on(route, Reply.json(200, '{"unreachables":[]}'))
    var api = _client(server)
    var first = ask(server, api, Ask.list(_filter(_no_labels(), Optional[String]()))).page.value().copy()
    assert_equal(len(first.items), 0)
    assert_false(Bool(first.next_page_token))
    assert_true(first.unreachable)
    var second = ask(server, api, Ask.list(_filter(_no_labels(), Optional[String]()))).page.value().copy()
    assert_equal(len(second.items), 0)
    assert_false(Bool(second.next_page_token))
    assert_false(second.unreachable)
    var third = ask(server, api, Ask.list(_filter(_no_labels(), Optional[String]()))).page.value().copy()
    assert_false(third.unreachable)
    var calls = _api_requests(server)
    assert_equal(len(calls), 3)
    assert_equal(calls[0].target, _LIST)


def test_a_list_answer_that_cannot_be_read_is_unreadable() raises:
    """A list answer whose `items` is not an object, whose scope holds
    `instances` that is not a list, or which holds an instance that cannot be
    read, and one that is not JSON, are each `Unreadable`, never a short
    page."""
    var bodies = List[String]()
    bodies.append('{"items":[]}')
    bodies.append('{"items":{"zones/region-one-a":{"instances":"none"}}}')
    bodies.append('{"items":{"zones/region-one-a":{"instances":[{"id":"1234567890123456789"}]}}}')
    bodies.append("not json")
    for body in bodies:
        var server = _server()
        server.on("GET " + _LIST, Reply.json(200, body))
        var got = ask(server, _client(server), Ask.list(_filter(_no_labels(), Optional[String]())))
        assert_true(Bool(got.error), body)
        assert_true(String(got.error.value()).startswith(_UNREADABLE), body)
        assert_false(Bool(got.page), body)


# --- attached accelerators ---------------------------------------------------


def _request_id() raises -> RequestId:
    return RequestId.derive(AcquireId.new("acquire-1"), SchedulerId.new("scheduler-1"))


def _n1_request(attached: Optional[AttachedAccelerator]) raises -> InsertRequest:
    var labels = List[Label]()
    labels.append(_label("js-scheduler", "sched-one"))
    labels.append(_label("js-acquire-id", "acquire-1"))
    return InsertRequest(
        project=_project(),
        zone=Zone.new("region-one-a"),
        name=InstanceName.new("js-vm-one").value().copy(),
        machine_type=MachineTypeName("n1-standard-8"),
        scheduling=Scheduling(
            provisioning_model=ProvisioningModel.Standard,
            on_host_maintenance=HostMaintenance.Terminate,
            automatic_restart=False,
            termination_action=Optional[TerminationAction](),
            max_run_duration_s=Optional[UInt64](),
        ),
        image=ImagePath.new(_IMAGE).value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=attached.copy(),
        labels=labels^,
        payload=Payload("payload"),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/region-one/subnetworks/default"
        ),
        request_id=_request_id(),
    )


def _n1_body(attached: Optional[AttachedAccelerator]) raises -> JsonValue:
    """The insert body of an on-demand request for the N1 type `n1-standard-8`
    with `attached`, as the client sends it."""
    var request = _n1_request(attached)
    var server = _server()
    var operation = String(
        '{"kind":"compute#operation","name":"operation-one","zone":"', _zone_url("region-one-a"), '","status":"PENDING"}'
    )
    server.on("POST " + _ZONE_PATH + "/instances?requestId=" + request.request_id.as_str(), Reply.json(200, operation))
    var got = ask(server, _client(server), Ask.insert(request))
    assert_false(Bool(got.error))
    return parse_json_value(_api_requests(server)[0].body_text())


def _same(a: JsonValue, b: JsonValue) raises -> Bool:
    if a.kind_tag() != b.kind_tag():
        return False
    if a.is_object():
        if a.num_members() != b.num_members():
            return False
        for i in range(a.num_members()):
            var key = a.key_at(i)
            if not b.has(key) or not _same(a.value_at(i), b.get(key)):
                return False
        return True
    if a.is_array():
        if a.array_len() != b.array_len():
            return False
        for i in range(a.array_len()):
            if not _same(a.element_at(i), b.element_at(i)):
                return False
        return True
    return a.serialize() == b.serialize()


def _assert_attached_body(name: String, counts: List[Int]) raises:
    """For every count of the attachable accelerator `name`, the whole insert
    body is the N1 instance with `guestAccelerators` holding one entry: the
    zone-relative path of the accelerator type and the number as a JSON number,
    and the `TERMINATE` host maintenance an instance with accelerators needs."""
    for count in counts:
        var attached = AttachedAccelerator(type_name=AcceleratorTypeName(name), count=UInt32(count))
        var expected = String(
            '{"name":"js-vm-one","machineType":"zones/region-one-a/machineTypes/n1-standard-8",',
            '"disks":[{"boot":true,"autoDelete":true,"initializeParams":{"sourceImage":"',
            _IMAGE,
            '"}}],"networkInterfaces":[{"network":"global/networks/default",',
            '"subnetwork":"regions/region-one/subnetworks/default"}],',
            '"guestAccelerators":[{"acceleratorType":"zones/region-one-a/acceleratorTypes/',
            name,
            '","acceleratorCount":',
            count,
            "}],",
            '"scheduling":{"provisioningModel":"STANDARD","onHostMaintenance":"TERMINATE","automaticRestart":false},',
            '"labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"},',
            '"metadata":{"items":[{"key":"user-data","value":"payload"}]}}',
        )
        var body = _n1_body(Optional[AttachedAccelerator](attached^))
        assert_true(_same(body, parse_json_value(expected)), name + " x " + String(count) + ": " + body.serialize())


def test_an_insert_with_attached_t4_sends_its_guest_accelerators() raises:
    """An insert of the N1 type with 1, 2 or 4 attached `nvidia-tesla-t4` sends
    that count and the type path in `guestAccelerators`."""
    _assert_attached_body("nvidia-tesla-t4", [1, 2, 4])


def test_an_insert_with_attached_p4_sends_its_guest_accelerators() raises:
    """An insert of the N1 type with 1, 2 or 4 attached `nvidia-tesla-p4` sends
    that count and the type path in `guestAccelerators`."""
    _assert_attached_body("nvidia-tesla-p4", [1, 2, 4])


def test_an_insert_with_attached_v100_sends_its_guest_accelerators() raises:
    """An insert of the N1 type with 1, 2, 4 or 8 attached `nvidia-tesla-v100`
    sends that count and the type path in `guestAccelerators`."""
    _assert_attached_body("nvidia-tesla-v100", [1, 2, 4, 8])


def test_an_insert_with_no_attached_accelerator_sends_no_guest_accelerators() raises:
    """An insert with no attached accelerator, which is what a CPU-only offer
    and an offer of a type that carries its accelerators make, has no
    `guestAccelerators` key."""
    var body = _n1_body(Optional[AttachedAccelerator]())
    assert_false(body.has("guestAccelerators"), body.serialize())


def main() raises:
    test_list_instances_reads_every_scope_and_sends_the_filter_and_token()
    test_list_instances_reports_unreachable_scopes_and_the_end_of_the_list()
    test_a_list_answer_that_cannot_be_read_is_unreadable()
    test_an_insert_with_attached_t4_sends_its_guest_accelerators()
    test_an_insert_with_attached_p4_sends_its_guest_accelerators()
    test_an_insert_with_attached_v100_sends_its_guest_accelerators()
    test_an_insert_with_no_attached_accelerator_sends_no_guest_accelerators()
    print("test_http_instances: PASS")
