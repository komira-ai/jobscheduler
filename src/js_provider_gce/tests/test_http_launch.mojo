# =============================================================================
# test_http_launch.mojo: the launch side of the real client: `instances.insert`,
# `instances.get`, `instances.delete` and `zoneOperations.get`, the request each
# makes and the records each answer is read into. The list of instances and the
# accelerators attached to an N1 type are test_http_instances.mojo.
#
# The port of the first eight tests of crates/js-provider-gce/tests/http/
# launch.rs: an_on_demand_insert_is_one_post_with_every_field_of_the_instance,
# a_spot_insert_states_the_termination_action_and_the_run_limit,
# an_operation_is_read_with_its_target_and_its_error_codes,
# an_operation_answer_that_cannot_be_read_is_unreadable,
# get_instance_is_one_get_by_name_or_id_and_reads_the_record,
# an_instance_answer_that_cannot_be_read_is_unreadable,
# delete_instance_is_one_delete_and_answers_the_operation and
# get_operation_is_one_get_of_the_named_operation. The scripted transport of the
# Rust crate is a server on the loopback address (port 0), see
# test_credential.mojo for the API.
#
# The API these tests assume, besides test_credential.mojo's: the requests are
#   POST   /compute/v1/projects/<p>/zones/<z>/instances?requestId=<request id>
#   GET    /compute/v1/projects/<p>/zones/<z>/instances/<name or id>
#   DELETE /compute/v1/projects/<p>/zones/<z>/instances/<name or id>
#   GET    /compute/v1/projects/<p>/zones/<z>/operations/<name, percent-encoded>
# with the bearer token and, for the insert, a JSON content type (it may carry a
# charset) and a JSON body of the message `Instance` (the members are compared
# whatever their order). `Operation(reference, status, target_id, error_codes)`
# and `Instance(id, name, status, labels, machine_type, zone)` are those of
# launch.mojo; an instance's labels are read sorted by key.
#
# What differs from the Rust tests, by design of the port: an operation whose
# `targetId` is a number rather than text is read by the decoder as the number
# (the case is not asserted); the decode failures of the generated messages are
# `Unreadable` with komira's decode text, so the cases that the client does not
# check itself assert the written form starts `the answer cannot be read: `.
#
# Catches: a body that leaves a field off, gives the instance an external
# address, sends the payload altered, or sends no request id; a Spot instance
# that lingers as TERMINATED after a preemption; a run limit sent as a number;
# an operation that loses its error codes or reads the zone URL whole; an answer
# read as a success that is not one; a URL kept whole and a missing label list
# that fails; a delete sent as another method or whose operation is thrown
# away; and an operation name spliced into the path as it is.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from js_elastic import AcquireId, SchedulerId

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
from js_provider_gce.model import AcceleratorTypeName, AttachedAccelerator, MachineTypeName, Project, Zone

comptime _TOKEN_ROUTE = "GET /computeMetadata/v1/instance/service-accounts/default/token"
comptime _ZONE = "region-one-a"
comptime _ZONE_PATH = "/compute/v1/projects/sample-project/zones/region-one-a"
comptime _NOW: Int64 = 1_793_836_800 + 3_661
comptime _PATIENT_MS: Int = 30000
comptime _UNREADABLE = "the answer cannot be read: "
comptime _IMAGE = "projects/image-project/global/images/js-agent-x86"


def _zone_url(name: String) -> String:
    return "https://www.googleapis.com/compute/v1/projects/sample-project/zones/" + name


def _project() raises -> Project:
    return Project.new("sample-project")


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _id(text: String) raises -> InstanceId:
    return InstanceId.new(text).value().copy()


def _label(key: String, value: String) -> Label:
    return Label(key=key, value=value)


def _request_id() raises -> RequestId:
    return RequestId.derive(AcquireId.new("acquire-1"), SchedulerId.new("scheduler-1"))


def _on_demand() -> Scheduling:
    return Scheduling(
        provisioning_model=ProvisioningModel.Standard,
        on_host_maintenance=HostMaintenance.Terminate,
        automatic_restart=False,
        termination_action=Optional[TerminationAction](),
        max_run_duration_s=Optional[UInt64](),
    )


def _spot() -> Scheduling:
    return Scheduling(
        provisioning_model=ProvisioningModel.Spot,
        on_host_maintenance=HostMaintenance.Terminate,
        automatic_restart=False,
        termination_action=Optional[TerminationAction](TerminationAction.Delete),
        max_run_duration_s=Optional[UInt64](3600),
    )


def _insert_request(var scheduling: Scheduling, payload: String) raises -> InsertRequest:
    var labels = List[Label]()
    labels.append(_label("js-scheduler", "sched-one"))
    labels.append(_label("js-acquire-id", "acquire-1"))
    return InsertRequest(
        project=_project(),
        zone=_zone(_ZONE),
        name=InstanceName.new("js-vm-one").value().copy(),
        machine_type=MachineTypeName("q9-standard-2"),
        scheduling=scheduling^,
        image=ImagePath.new(_IMAGE).value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=Optional[AttachedAccelerator](),
        labels=labels^,
        payload=Payload(payload),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/region-one/subnetworks/default"
        ),
        request_id=_request_id(),
    )


def _insert_route(request: InsertRequest) -> String:
    return "POST " + _ZONE_PATH + "/instances?requestId=" + request.request_id.as_str()


def _operation_json(status: String) -> String:
    return String(
        '{"kind":"compute#operation","name":"operation-one","zone":"', _zone_url(_ZONE), '","status":"', status, '"}'
    )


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


def _instance_ref(var key: InstanceKey) raises -> InstanceRef:
    return InstanceRef(project=_project(), zone=_zone(_ZONE), instance=key^)


def _by_name() raises -> InstanceRef:
    return _instance_ref(InstanceKey.Name(InstanceName.new("js-vm-one").value().copy()))


def _operation_ref(name: String) raises -> OperationRef:
    return OperationRef(project=_project(), zone=_zone(_ZONE), name=name)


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


def _quoted(text: String) -> String:
    """`text` as a JSON string literal."""
    return JsonValue.from_string(text).serialize()


def _same(a: JsonValue, b: JsonValue) raises -> Bool:
    """Whether two JSON values are the same, the members of an object in any
    order."""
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


def _body_of(seen: Seen) raises -> JsonValue:
    return parse_json_value(seen.body_text())


def _base_body(payload: String) -> String:
    """The body of an on-demand insert of the request of `_insert_request`, with
    no disk size and no accelerator, and the payload `payload`."""
    return String(
        '{"name":"js-vm-one","machineType":"zones/region-one-a/machineTypes/q9-standard-2",',
        '"disks":[{"boot":true,"autoDelete":true,"initializeParams":{"sourceImage":"',
        _IMAGE,
        '"}}],',
        '"networkInterfaces":[{"network":"global/networks/default",',
        '"subnetwork":"regions/region-one/subnetworks/default"}],',
        '"scheduling":{"provisioningModel":"STANDARD","onHostMaintenance":"TERMINATE","automaticRestart":false},',
        '"labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"},',
        '"metadata":{"items":[{"key":"user-data","value":',
        _quoted(payload),
        "}]}}",
    )


def test_an_on_demand_insert_is_one_post_with_every_field_of_the_instance() raises:
    """An on-demand `insert_instance` with a disk size and an attached
    accelerator is one POST to the zone's instances with the request id as the
    `requestId` query parameter, the bearer token, a JSON content type, and a
    body that names the instance, the machine type path, a boot disk deleted
    with the instance and built from the image at the stated size, one network
    interface with no access config, the accelerator, the standard scheduling,
    the labels (in the order given) and the payload byte for byte as the
    `user-data` metadata item."""
    var payload = String('#cloud-config\njoin: "s3cret" é\\n\n')
    var request = _insert_request(_on_demand(), payload)
    request.disk_size_gb = Optional[UInt64](200)
    request.accelerators = Optional[AttachedAccelerator](
        AttachedAccelerator(type_name=AcceleratorTypeName("q9-gpu-one"), count=2)
    )
    var server = _server()
    server.on(_insert_route(request), Reply.json(200, _operation_json("PENDING")))
    var got = ask(server, _client(server), Ask.insert(request))
    assert_false(Bool(got.error))
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    var call = calls[0].copy()
    assert_equal(call.method, "POST")
    assert_equal(call.target, _ZONE_PATH + "/instances?requestId=" + _request_id().as_str())
    assert_equal(call.header("authorization").value(), "Bearer example-access-token")
    assert_true(call.header("content-type").value().startswith("application/json"))
    var expected = String(
        '{"name":"js-vm-one","machineType":"zones/region-one-a/machineTypes/q9-standard-2",',
        '"disks":[{"boot":true,"autoDelete":true,"initializeParams":{"sourceImage":"',
        _IMAGE,
        '","diskSizeGb":"200"}}],',
        '"networkInterfaces":[{"network":"global/networks/default",',
        '"subnetwork":"regions/region-one/subnetworks/default"}],',
        '"guestAccelerators":[{"acceleratorType":"zones/region-one-a/acceleratorTypes/q9-gpu-one",',
        '"acceleratorCount":2}],',
        '"scheduling":{"provisioningModel":"STANDARD","onHostMaintenance":"TERMINATE","automaticRestart":false},',
        '"labels":{"js-scheduler":"sched-one","js-acquire-id":"acquire-1"},',
        '"metadata":{"items":[{"key":"user-data","value":',
        _quoted(payload),
        "}]}}",
    )
    var body = _body_of(call)
    assert_true(_same(body, parse_json_value(expected)), call.body_text())
    var labels = body.get("labels")
    assert_equal(labels.key_at(0), "js-scheduler")
    assert_equal(labels.key_at(1), "js-acquire-id")
    assert_equal(body.get("metadata").get("items").element_at(0).get("value").as_string(), payload)


def test_a_spot_insert_states_the_termination_action_and_the_run_limit() raises:
    """A Spot `insert_instance` with no disk size and no accelerator states the
    Spot provisioning model, the `DELETE` termination action and the maximum
    run duration in whole seconds as a string, and leaves `diskSizeGb` and
    `guestAccelerators` out; an on-demand one leaves the termination action and
    the duration out."""
    var request = _insert_request(_spot(), "payload")
    var server = _server()
    server.on(_insert_route(request), Reply.json(200, _operation_json("PENDING")))
    var got = ask(server, _client(server), Ask.insert(request))
    assert_false(Bool(got.error))
    var body = _body_of(_api_requests(server)[0])
    var scheduling = String(
        '{"provisioningModel":"SPOT","onHostMaintenance":"TERMINATE","automaticRestart":false,',
        '"instanceTerminationAction":"DELETE","maxRunDuration":{"seconds":"3600"}}',
    )
    assert_true(_same(body.get("scheduling"), parse_json_value(scheduling)))
    var initialize = body.get("disks").element_at(0).get("initializeParams")
    assert_true(_same(initialize, parse_json_value('{"sourceImage":"' + _IMAGE + '"}')))
    assert_false(body.has("guestAccelerators"))
    var plain = _insert_request(_on_demand(), "payload")
    var other = _server()
    other.on(_insert_route(plain), Reply.json(200, _operation_json("PENDING")))
    _ = ask(other, _client(other), Ask.insert(plain))
    var plain_body = _body_of(_api_requests(other)[0])
    assert_false(plain_body.get("scheduling").has("instanceTerminationAction"))
    assert_false(plain_body.get("scheduling").has("maxRunDuration"))
    assert_true(_same(plain_body, parse_json_value(_base_body("payload"))))


def test_an_operation_is_read_with_its_target_and_its_error_codes() raises:
    """The operation an insert answers with is read into its reference (the
    request's project, the zone from the operation's zone URL and its name), its
    status, the target instance id and the codes of its errors in order; an
    operation with no `targetId` and no `error` has neither."""
    var failed = String(
        '{"kind":"compute#operation","name":"operation-one","zone":"',
        _zone_url(_ZONE),
        '","status":"DONE","targetId":"1234567890123456789","error":{"errors":[',
        '{"code":"QUOTA_EXCEEDED","message":"private text"},{"code":"ZONE_RESOURCE_POOL_EXHAUSTED"}]}}',
    )
    var request = _insert_request(_on_demand(), "payload")
    var server = _server()
    server.on(_insert_route(request), Reply.json(200, failed))
    server.on(_insert_route(request), Reply.json(200, _operation_json("RUNNING")))
    var api = _client(server)
    var first = ask(server, api, Ask.insert(request))
    assert_false(Bool(first.error))
    var errors = List[ErrorReason]()
    errors.append(ErrorReason.new("QUOTA_EXCEEDED"))
    errors.append(ErrorReason.new("ZONE_RESOURCE_POOL_EXHAUSTED"))
    var want = Operation(
        reference=_operation_ref("operation-one"),
        status=OperationStatus.Done,
        target_id=Optional[InstanceId](_id("1234567890123456789")),
        error_codes=errors^,
    )
    var operation = first.operation.value().copy()
    assert_true(operation == want)
    assert_true(operation.failed())
    var second = ask(server, api, Ask.insert(request))
    var running = second.operation.value().copy()
    assert_true(running.status == OperationStatus.Running)
    assert_false(Bool(running.target_id))
    assert_equal(len(running.error_codes), 0)
    assert_false(running.failed())


def _without(text: String, key: String) raises -> String:
    var doc = parse_json_value(text)
    var out = JsonValue.empty_object()
    for i in range(doc.num_members()):
        if doc.key_at(i) != key:
            out.set_member(doc.key_at(i), doc.value_at(i))
    return out.serialize()


def _with(text: String, key: String, raw: String) raises -> String:
    var doc = parse_json_value(_without(text, key))
    doc.set_member(key, parse_json_value(raw))
    return doc.serialize()


def _unreadable(error: Optional[ApiError]) -> Bool:
    return Bool(error) and String(error.value()).startswith(_UNREADABLE)


def test_an_operation_answer_that_cannot_be_read_is_unreadable() raises:
    """An operation answer that lacks its name, zone or status, whose zone is
    not a zone name, whose status is not one the cloud documents, whose
    `targetId` is not an instance id, whose `error` lists no errors or an error
    with no code, and an answer that is not JSON are each `Unreadable` for an
    insert, a delete and an operation read alike, with the missing field named
    for the name."""
    var base = _operation_json("DONE")
    var bodies = List[String]()
    bodies.append(_without(base, "name"))
    bodies.append(_without(base, "zone"))
    bodies.append(_without(base, "status"))
    bodies.append(_with(base, "zone", '"nowhere"'))
    bodies.append(_with(base, "status", '"WEIRD"'))
    bodies.append(_with(base, "targetId", '"abc"'))
    bodies.append(_with(base, "error", "{}"))
    bodies.append(_with(base, "error", '{"errors":[{"message":"no code"}]}'))
    bodies.append("not json")
    var request = _insert_request(_on_demand(), "payload")
    for body in bodies:
        var server = _server()
        server.on(_insert_route(request), Reply.json(200, body))
        server.on("DELETE " + _ZONE_PATH + "/instances/js-vm-one", Reply.json(200, body))
        server.on("GET " + _ZONE_PATH + "/operations/operation-one", Reply.json(200, body))
        var api = _client(server)
        assert_true(_unreadable(ask(server, api, Ask.insert(request)).error), body)
        assert_true(_unreadable(ask(server, api, Ask.delete(_by_name())).error), body)
        assert_true(_unreadable(ask(server, api, Ask.operation(_operation_ref("operation-one"))).error), body)
    var nameless = _server()
    nameless.on(_insert_route(request), Reply.json(200, _without(base, "name")))
    var got = ask(nameless, _client(nameless), Ask.insert(request))
    assert_true(got.error.value() == ApiError.Unreadable("name is missing"))


def test_get_instance_is_one_get_by_name_or_id_and_reads_the_record() raises:
    """`get_instance` is one GET of the instance by name or by id with the
    bearer token and no body, and reads the id, name, status, labels (sorted by
    key), the machine type's name from its URL and the zone's name from its
    URL; an instance with no `labels` has none and one with a status this
    release does not know keeps it as `Other`."""
    var unlabeled = _without(_instance_json("1234567890123456790", "js-vm-two", "FUTURE_STATUS", _ZONE), "labels")
    var server = _server()
    server.on(
        "GET " + _ZONE_PATH + "/instances/js-vm-one",
        Reply.json(200, _instance_json("1234567890123456789", "js-vm-one", "RUNNING", _ZONE)),
    )
    server.on("GET " + _ZONE_PATH + "/instances/1234567890123456790", Reply.json(200, unlabeled))
    var api = _client(server)
    var found = ask(server, api, Ask.get(_by_name())).instance.value().copy()
    var labels = List[Label]()
    labels.append(_label("js-acquire-id", "acquire-1"))
    labels.append(_label("js-scheduler", "sched-one"))
    var want = Instance(
        id=_id("1234567890123456789"),
        name="js-vm-one",
        status=InstanceStatus.Running(),
        labels=labels^,
        machine_type=MachineTypeName("q9-standard-2"),
        zone=_zone(_ZONE),
    )
    assert_true(found == want)
    var by_id = _instance_ref(InstanceKey.Id(_id("1234567890123456790")))
    var other = ask(server, api, Ask.get(by_id)).instance.value().copy()
    assert_true(other.status == InstanceStatus.Other("FUTURE_STATUS"))
    assert_equal(len(other.labels), 0)
    var calls = _api_requests(server)
    assert_equal(len(calls), 2)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, _ZONE_PATH + "/instances/js-vm-one")
    assert_equal(calls[1].target, _ZONE_PATH + "/instances/1234567890123456790")
    for call in calls:
        assert_equal(len(call.body), 0)
        assert_false(Bool(call.header("content-type")))
        assert_equal(call.header("authorization").value(), "Bearer example-access-token")


def test_an_instance_answer_that_cannot_be_read_is_unreadable() raises:
    """An instance answer that lacks its id, name, status, machine type or zone
    (the field named), whose id is not an id, whose zone is not a zone name,
    whose labels are not an object or hold a value that is not text, and one
    that is not JSON are each `Unreadable`: an instance is never read from a
    half answer."""
    var base = _instance_json("1234567890123456789", "js-vm-one", "RUNNING", _ZONE)
    var fields: List[String] = ["id", "name", "status", "machineType", "zone"]
    for field in fields:
        var server = _server()
        server.on("GET " + _ZONE_PATH + "/instances/js-vm-one", Reply.json(200, _without(base, field)))
        var got = ask(server, _client(server), Ask.get(_by_name()))
        assert_true(Bool(got.error), field)
        assert_true(got.error.value() == ApiError.Unreadable(field + " is missing"), field)
        assert_false(Bool(got.instance))
    var bad = List[String]()
    bad.append(_with(base, "id", '"012"'))
    bad.append(_with(base, "zone", '"nowhere"'))
    bad.append(_with(base, "labels", '"flat"'))
    bad.append(_with(base, "labels", '{"key":5}'))
    bad.append("not json")
    for body in bad:
        var server = _server()
        server.on("GET " + _ZONE_PATH + "/instances/js-vm-one", Reply.json(200, body))
        var got = ask(server, _client(server), Ask.get(_by_name()))
        assert_true(_unreadable(got.error), body)
        assert_false(Bool(got.instance), body)


def test_delete_instance_is_one_delete_and_answers_the_operation() raises:
    """`delete_instance` is one DELETE of the instance by name with the bearer
    token and no body, and answers the operation the cloud started."""
    var server = _server()
    server.on("DELETE " + _ZONE_PATH + "/instances/js-vm-one", Reply.json(200, _operation_json("PENDING")))
    var got = ask(server, _client(server), Ask.delete(_by_name()))
    assert_false(Bool(got.error))
    var operation = got.operation.value().copy()
    assert_true(operation.reference == _operation_ref("operation-one"))
    assert_true(operation.status == OperationStatus.Pending)
    var calls = _api_requests(server)
    assert_equal(len(calls), 1)
    assert_equal(calls[0].method, "DELETE")
    assert_equal(calls[0].target, _ZONE_PATH + "/instances/js-vm-one")
    assert_equal(len(calls[0].body), 0)
    assert_equal(calls[0].header("authorization").value(), "Bearer example-access-token")


def test_get_operation_is_one_get_of_the_named_operation() raises:
    """`get_operation` is one GET of the zone's operation named by the
    reference, the name percent-encoded in the path."""
    var server = _server()
    server.on("GET " + _ZONE_PATH + "/operations/operation-one", Reply.json(200, _operation_json("DONE")))
    server.on("GET " + _ZONE_PATH + "/operations/op%2F1%20x", Reply.json(200, _operation_json("DONE")))
    var api = _client(server)
    assert_false(Bool(ask(server, api, Ask.operation(_operation_ref("operation-one"))).error))
    assert_false(Bool(ask(server, api, Ask.operation(_operation_ref("op/1 x"))).error))
    var calls = _api_requests(server)
    assert_equal(len(calls), 2)
    assert_equal(calls[0].method, "GET")
    assert_equal(calls[0].target, _ZONE_PATH + "/operations/operation-one")
    assert_equal(calls[1].target, _ZONE_PATH + "/operations/op%2F1%20x")


def main() raises:
    test_an_on_demand_insert_is_one_post_with_every_field_of_the_instance()
    test_a_spot_insert_states_the_termination_action_and_the_run_limit()
    test_an_operation_is_read_with_its_target_and_its_error_codes()
    test_an_operation_answer_that_cannot_be_read_is_unreadable()
    test_get_instance_is_one_get_by_name_or_id_and_reads_the_record()
    test_an_instance_answer_that_cannot_be_read_is_unreadable()
    test_delete_instance_is_one_delete_and_answers_the_operation()
    test_get_operation_is_one_get_of_the_named_operation()
    print("test_http_launch: PASS")
