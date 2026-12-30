# =============================================================================
# test_fixtures_launch.mojo: the launch side of the documented answers: an
# insert, the zone operations, a get, a delete and the list by ownership marks,
# one file each in tests/fixtures/api, read by the package's own client.
#
# The port of the six tests of crates/js-provider-gce/tests/fixtures_parse/
# launch.rs. The files are written from the providers' published response
# shapes, not captured from an account (tests/fixtures/README.md says so per
# file). The scripted transport of the Rust crate is a server on the loopback
# address (port 0) that answers each route with the bytes of one file. See
# test_credential.mojo for the API and test_http_launch.mojo and
# test_http_instances.mojo for the requests (the list sends `filter` and
# `pageToken` and no partial-success flag).
#
# Catches: a target id read as a number, a zone read from the wrong member, an
# error code read from the message, a finished operation read as failed without
# an error, a code mapped to the wrong constant, a status or a label lost, a URL
# kept where a name is wanted, a delete sent as another method, an operation
# read without its target, a page token dropped from the second request, a
# status mapped to the wrong state, a warning scope read as rows, and an empty
# list read as a failure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Acquired, HostStatus, Reason, Refusal, RefusalCode, SchedulerId

from js_provider_gce.credential import Credentials, TokenTime
from js_provider_gce.error import ApiError, ErrorReason
from js_provider_gce.http_gce import Endpoints, HttpGce
from js_provider_gce.launch import (
    HostMaintenance,
    ImagePath,
    InsertRequest,
    Instance,
    InstanceId,
    InstanceKey,
    InstanceName,
    InstanceRef,
    InstanceStatus,
    Label,
    ListFilter,
    NetworkInterface,
    Operation,
    OperationRef,
    OperationStatus,
    Payload,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.loopback import Ask, Asked, CannedServer, Reply, Seen, ask
from js_provider_gce.model import AttachedAccelerator, MachineTypeName, Project, Zone
from js_provider_gce.refusal import launch_answer

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/api/"
comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _ZONE_PATH = "/compute/v1/projects/example-project/zones/us-central1-a"
comptime _LIST = "/compute/v1/projects/example-project/aggregated/instances"
comptime _ZONE_A = "us-central1-a"
comptime _ZONE_B = "us-central1-b"
comptime _INSTANCE_ID = "1234567890123456789"
comptime _INSTANCE_NAME = "js-0123456789ab-fedcba987654"
comptime _OPERATION = "operation-1700000000000-6000000000001-00000001-0000a001"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _FILTER = (
    "filter=labels.js-scheduler%20%3D%20%22example-scheduler%22%20AND"
    "%20labels.js-label-validation-run%20%3D%20%22example-run-1%22"
)


def _fixture(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _project() raises -> Project:
    return Project.new("example-project")


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _id(text: String) raises -> InstanceId:
    return InstanceId.new(text).value().copy()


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


def _request_id() raises -> RequestId:
    return RequestId.derive(AcquireId.new("acquire-0001"), SchedulerId.new("example-scheduler"))


def _insert_request() raises -> InsertRequest:
    var labels = List[Label]()
    labels.append(_label("js-scheduler", "example-scheduler"))
    return InsertRequest(
        project=_project(),
        zone=_zone(_ZONE_A),
        name=InstanceName.new(_INSTANCE_NAME).value().copy(),
        machine_type=MachineTypeName("n1-standard-4"),
        scheduling=Scheduling(
            provisioning_model=ProvisioningModel.Standard,
            on_host_maintenance=HostMaintenance.Terminate,
            automatic_restart=False,
            termination_action=Optional[TerminationAction](),
            max_run_duration_s=Optional[UInt64](),
        ),
        image=ImagePath.new("projects/example-project/global/images/js-agent-x86").value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=Optional[AttachedAccelerator](),
        labels=labels^,
        payload=Payload("REDACTED-BOOT-PAYLOAD"),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/us-central1/subnetworks/default"
        ),
        request_id=_request_id(),
    )


def _by_id(text: String) raises -> InstanceRef:
    return InstanceRef(project=_project(), zone=_zone(_ZONE_A), instance=InstanceKey.Id(_id(text)))


def _operation_of(name: String, status: OperationStatus, *codes: String) raises -> Operation:
    var errors = List[ErrorReason]()
    for code in codes:
        errors.append(ErrorReason.new(code))
    return Operation(
        reference=OperationRef(project=_project(), zone=_zone(_ZONE_A), name=name),
        status=status,
        target_id=Optional[InstanceId](_id(_INSTANCE_ID)),
        error_codes=errors^,
    )


def _refused(code: RefusalCode, reason: String) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.Api(reason)))


def test_an_insert_answers_a_running_zone_operation_with_its_target() raises:
    """`instances.insert` is one POST to the zone's instances with the request
    id as `requestId`, and the answer is read as the zone operation it is: the
    name, the zone from its URL, the status `RUNNING` and the id of the instance
    it creates (`targetId`, a string), with no error."""
    var request = _insert_request()
    var server = _server()
    var route = _ZONE_PATH + "/instances?requestId=" + _request_id().as_str()
    server.on("POST " + route, Reply.json(200, _fixture("instances_insert_operation.json")))
    var got = ask(server, _client(server), Ask.insert(request))
    assert_false(Bool(got.error))
    var operation = got.operation.value().copy()
    assert_true(operation == _operation_of(_OPERATION, OperationStatus.Running))
    assert_false(operation.failed())
    var sent = _api_requests(server)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].method, "POST")
    assert_equal(sent[0].target, route)


def _read_operation(fixture: String) raises -> Operation:
    var server = _server()
    server.on("GET " + _ZONE_PATH + "/operations/" + _OPERATION, Reply.json(200, _fixture(fixture)))
    var reference = OperationRef(project=_project(), zone=_zone(_ZONE_A), name=_OPERATION)
    var got = ask(server, _client(server), Ask.operation(reference))
    assert_false(Bool(got.error), fixture)
    var sent = _api_requests(server)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].method, "GET")
    assert_equal(sent[0].target, _ZONE_PATH + "/operations/" + _OPERATION)
    return got.operation.value().copy()


def test_zone_operations_are_read_running_done_and_failed() raises:
    """`zoneOperations.get` reads each state of an insert's operation from the
    request `.../zones/<zone>/operations/<name>`: still running; done with no
    error; done with the error code `ZONE_RESOURCE_POOL_EXHAUSTED`; and done
    with `QUOTA_EXCEEDED`. A failed operation reports `failed()` and its codes,
    and the launch mapping (the same call the provider makes on each code) is a
    capacity refusal for the first and a quota refusal for the second, with the
    code as the reason."""
    var running = _read_operation("zone_operations_get_running.json")
    assert_true(running == _operation_of(_OPERATION, OperationStatus.Running))
    assert_false(running.failed())

    var done = _read_operation("zone_operations_get_done.json")
    assert_true(done == _operation_of(_OPERATION, OperationStatus.Done))
    assert_false(done.failed())

    var exhausted = _read_operation("zone_operations_get_done_zone_resource_pool_exhausted.json")
    assert_true(exhausted == _operation_of(_OPERATION, OperationStatus.Done, "ZONE_RESOURCE_POOL_EXHAUSTED"))
    assert_true(exhausted.failed())
    assert_equal(
        launch_answer(ApiError.answered(exhausted.error_codes[0].as_str())),
        _refused(RefusalCode.Capacity, "ZONE_RESOURCE_POOL_EXHAUSTED"),
    )

    var over_quota = _read_operation("zone_operations_get_done_quota_exceeded.json")
    assert_true(over_quota == _operation_of(_OPERATION, OperationStatus.Done, "QUOTA_EXCEEDED"))
    assert_true(over_quota.failed())
    assert_equal(
        launch_answer(ApiError.answered(over_quota.error_codes[0].as_str())),
        _refused(RefusalCode.Quota, "QUOTA_EXCEEDED"),
    )


def test_an_instance_is_read_with_its_status_and_labels() raises:
    """`instances.get` by id is one GET of the instance's URL and the answer is
    read into the instance: its id (a string), name, `PROVISIONING` status
    (booting to the scheduler), the machine type's name from its URL, the zone's
    name from its URL, and the three ownership labels (the scheduler's, the
    acquire's and a user label); the scheduler's reference to it is
    `<zone>/<id>`."""
    var server = _server()
    server.on("GET " + _ZONE_PATH + "/instances/" + _INSTANCE_ID, Reply.json(200, _fixture("instances_get_provisioning.json")))
    var got = ask(server, _client(server), Ask.get(_by_id(_INSTANCE_ID)))
    assert_false(Bool(got.error))
    var instance = got.instance.value().copy()
    var labels = List[Label]()
    labels.append(_label("js-acquire-id", "acquire-0001"))
    labels.append(_label("js-label-validation-run", "example-run-1"))
    labels.append(_label("js-scheduler", "example-scheduler"))
    var want = Instance(
        id=_id(_INSTANCE_ID),
        name=_INSTANCE_NAME,
        status=InstanceStatus.Provisioning(),
        labels=labels^,
        machine_type=MachineTypeName("n1-standard-4"),
        zone=_zone(_ZONE_A),
    )
    assert_true(instance == want)
    assert_equal(instance.status.status(), HostStatus.Booting())
    assert_equal(instance.label("js-scheduler").value(), "example-scheduler")
    assert_equal(instance.host_ref().as_str(), _ZONE_A + "/" + _INSTANCE_ID)
    var sent = _api_requests(server)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].method, "GET")
    assert_equal(sent[0].target, _ZONE_PATH + "/instances/" + _INSTANCE_ID)


def test_a_delete_answers_a_running_zone_operation_with_its_target() raises:
    """`instances.delete` is one DELETE of the instance's URL with no body and
    its answer is read as the running delete operation of that instance."""
    var server = _server()
    server.on(
        "DELETE " + _ZONE_PATH + "/instances/" + _INSTANCE_ID,
        Reply.json(200, _fixture("instances_delete_operation.json")),
    )
    var got = ask(server, _client(server), Ask.delete(_by_id(_INSTANCE_ID)))
    assert_false(Bool(got.error))
    var want = _operation_of("operation-1700000000000-6000000000002-00000002-0000a002", OperationStatus.Running)
    assert_true(got.operation.value() == want)
    var sent = _api_requests(server)
    assert_equal(len(sent), 1)
    assert_equal(sent[0].method, "DELETE")
    assert_equal(len(sent[0].body), 0)
    assert_equal(sent[0].target, _ZONE_PATH + "/instances/" + _INSTANCE_ID)


def _marks(token: Optional[String]) raises -> ListFilter:
    var labels = List[Label]()
    labels.append(_label("js-scheduler", "example-scheduler"))
    labels.append(_label("js-label-validation-run", "example-run-1"))
    return ListFilter(project=_project(), labels=labels^, page_token=token.copy())


def _owned(n: Int, status: InstanceStatus, zone: String, machine: String) raises -> Instance:
    var labels = List[Label]()
    var number = String(n)
    labels.append(_label("js-acquire-id", "acquire-000" + number))
    labels.append(_label("js-label-validation-run", "example-run-1"))
    labels.append(_label("js-scheduler", "example-scheduler"))
    return Instance(
        id=_id("123456789012345670" + number),
        name="js-0123456789ab-fedcba98765" + number,
        status=status.copy(),
        labels=labels^,
        machine_type=MachineTypeName(machine),
        zone=_zone(zone),
    )


def test_the_list_by_ownership_marks_walks_two_pages_and_maps_every_status() raises:
    """The list of the scheduler's instances, asked for by its ownership marks,
    is two requests that both carry the label filter (`labels.<key> = "<value>"`
    joined by `AND`), the second with the first page's token; the first page
    holds the PROVISIONING, STAGING and RUNNING instances and the second the
    STOPPING, TERMINATED and SUSPENDED ones, each with its id, name, labels,
    machine type and zone; the scheduler reads them as booting, booting, active,
    terminating, terminated and terminated; and the warning-only scope of a zone
    with nothing on the page adds no row and does not mark the page
    unreachable."""
    var server = _server()
    server.on("GET " + _LIST + "?" + _FILTER, Reply.json(200, _fixture("instances_aggregated_list_page1.json")))
    server.on(
        "GET " + _LIST + "?" + _FILTER + "&pageToken=EXAMPLE-PAGE-TOKEN-3",
        Reply.json(200, _fixture("instances_aggregated_list_page2.json")),
    )
    var api = _client(server)
    var first = ask(server, api, Ask.list(_marks(Optional[String]()))).page.value().copy()
    assert_equal(first.next_page_token.value(), "EXAMPLE-PAGE-TOKEN-3")
    assert_false(first.unreachable)
    var second = ask(server, api, Ask.list(_marks(first.next_page_token))).page.value().copy()
    assert_false(Bool(second.next_page_token))
    assert_false(second.unreachable)
    assert_equal(len(first.items), 3)
    assert_true(first.items[0] == _owned(1, InstanceStatus.Provisioning(), _ZONE_A, "n1-standard-4"))
    assert_true(first.items[1] == _owned(2, InstanceStatus.Staging(), _ZONE_A, "n1-standard-4"))
    assert_true(first.items[2] == _owned(3, InstanceStatus.Running(), _ZONE_A, "a2-highgpu-1g"))
    assert_equal(len(second.items), 3)
    assert_true(second.items[0] == _owned(4, InstanceStatus.Stopping(), _ZONE_B, "n1-standard-4"))
    assert_true(second.items[1] == _owned(5, InstanceStatus.Terminated(), _ZONE_B, "n1-standard-4"))
    assert_true(second.items[2] == _owned(6, InstanceStatus.Suspended(), _ZONE_B, "n1-standard-4"))
    var states = List[HostStatus]()
    for instance in first.items:
        states.append(instance.status.status())
    for instance in second.items:
        states.append(instance.status.status())
    assert_equal(len(states), 6)
    assert_equal(states[0], HostStatus.Booting())
    assert_equal(states[1], HostStatus.Booting())
    assert_equal(states[2], HostStatus.Active())
    assert_equal(states[3], HostStatus.Terminating())
    assert_equal(states[4], HostStatus.Terminated())
    assert_equal(states[5], HostStatus.Terminated())
    var sent = _api_requests(server)
    assert_equal(len(sent), 2)
    assert_equal(sent[0].target, _LIST + "?" + _FILTER)
    assert_equal(sent[1].target, _LIST + "?" + _FILTER + "&pageToken=EXAMPLE-PAGE-TOKEN-3")


def test_a_list_whose_scopes_hold_only_warnings_is_an_empty_page() raises:
    """An aggregated list whose every scope holds only a `NO_RESULTS_ON_PAGE`
    warning is an empty page with no next token that is not marked
    unreachable."""
    var server = _server()
    server.on("GET " + _LIST + "?" + _FILTER, Reply.json(200, _fixture("instances_aggregated_list_empty.json")))
    var got = ask(server, _client(server), Ask.list(_marks(Optional[String]())))
    assert_false(Bool(got.error))
    var page = got.page.value().copy()
    assert_equal(len(page.items), 0)
    assert_false(Bool(page.next_page_token))
    assert_false(page.unreachable)


def main() raises:
    test_an_insert_answers_a_running_zone_operation_with_its_target()
    test_zone_operations_are_read_running_done_and_failed()
    test_an_instance_is_read_with_its_status_and_labels()
    test_a_delete_answers_a_running_zone_operation_with_its_target()
    test_the_list_by_ownership_marks_walks_two_pages_and_maps_every_status()
    test_a_list_whose_scopes_hold_only_warnings_is_an_empty_page()
    print("test_fixtures_launch: PASS")
