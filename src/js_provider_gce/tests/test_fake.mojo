# =============================================================================
# test_fake.mojo: the in-memory project's launch side: what an insert, a read,
# a delete and a list do to it, and the failures a test can script.
#
# The port of the fifteen tests of crates/js-provider-gce/tests/offline/fake.rs.
#
# The API these tests assume (js_provider_gce/fake.mojo, api.mojo, launch.mojo).
# `FakeGce` is `Copyable` and `Movable`; a copy shares the project (an
# `ArcPointer` of the state behind a mutex), so every method takes `self` and
# none returns the fake (Mojo has no chaining here):
#   FakeGce()                                a project with nothing in it.
#   add_machine_type(self, var info: MachineTypeInfo)
#   add_accelerator_type(self, name: String, zone: Zone, max_per_instance: UInt32)
#   add_price(self, region: Region, var price: SkuPrice)
#   add_quota(self, region: Region, var metric: QuotaMetric)
#   fail_next(self, method: Method, var error: ApiError)
#   fail_always(self, method: Method, var error: ApiError)
#   fail_next_call(self, var error: ApiError)
#   lose_after_next(self, method: Method, var error: ApiError)
#   fail_next_operation(self, code: String)
#   fail_read_after_next_delete(self, var error: ApiError)
#   paginate(self, size: Int)                a size under one is read as one.
#   fail_page(self, page: Int)               the first page is 1.
#   answer_unreachable_once(self)
#   forget_request_ids(self)
#   add_instance(self, var instance: Instance)
#   set_status(self, id: InstanceId, var status: InstanceStatus)
#   remove_instance(self, id: InstanceId)
#   instances(self) -> List[Instance]; inserts(self) -> List[InsertRequest];
#   inserted(self) -> Int; deletes(self) -> Int; calls(self) -> List[Call];
#   methods(self) -> List[Method].
#   Call(method: Method, project: Optional[Project], region: Optional[Region],
#     zones: List[Zone]), Equatable.
# `FakeGce` is a `GceApi` (api.mojo): insert_instance(self, request:
# InsertRequest) raises ApiError -> Operation, get_instance(self, instance:
# InstanceRef) -> Instance, delete_instance(self, instance: InstanceRef) ->
# Operation, list_instances(self, filter: ListFilter) -> InstancePage,
# get_operation(self, operation: OperationRef) -> Operation, and
# machine_types(self, project: Project, zones: List[Zone]) ->
# List[MachineTypeInfo]. The launch records (launch.mojo) are Copyable and
# Equatable: Instance, InsertRequest, Operation, OperationRef, Label.
# InsertRequest(project, zone, name: InstanceName, machine_type, scheduling:
# Scheduling, image: ImagePath, disk_size_gb: Optional[UInt64], accelerators:
# Optional[AttachedAccelerator], labels, payload: Payload, network:
# NetworkInterface, request_id: RequestId); Scheduling(provisioning_model,
# on_host_maintenance, automatic_restart: Bool, termination_action:
# Optional[TerminationAction], max_run_duration_s: Optional[UInt64]);
# InstanceRef(project, zone, instance: InstanceKey); ListFilter(project, labels,
# page_token: Optional[String]); InstancePage(items, next_page_token:
# Optional[String], unreachable: Bool). A token the fake makes is `page-<n>`.
#
# Catches: an insert that is not idempotent on its request id, a fake that never
# forgets, two instances sharing a name in one zone, a read that ignores the
# zone, an operation that stays pending or is shared by two calls, a delete that
# counts what it did not do, a filter that matches one label only, a page that
# repeats or skips an instance, a lost answer that undoes the call or sticks, a
# scripted failure taken out of order, an unrecorded call, and a status set on
# every instance.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, SchedulerId

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError, ErrorReason
from js_provider_gce.fake import Call, FakeGce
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
from js_provider_gce.model import AttachedAccelerator, MachineTypeName, Project, Region, Zone


comptime PROJECT = "sample-project"
comptime ZONE = "region-one-a"
comptime OTHER_ZONE = "region-one-b"
comptime CPU_TYPE = "q9-standard-2"
comptime X86_IMAGE = "projects/image-project/global/images/js-agent-x86"


def _project() raises -> Project:
    return Project.new(PROJECT)


def _zone(text: String) raises -> Zone:
    return Zone.new(text)


def _id(text: String) raises -> InstanceId:
    var made = InstanceId.new(text)
    assert_true(Bool(made), "an instance id is expected: " + text)
    return made.value().copy()


def _label(key: String, value: String) -> Label:
    return Label(key=key, value=value)


def _none() -> List[Label]:
    return List[Label]()


def _one(key: String, value: String) -> List[Label]:
    var out = List[Label]()
    out.append(_label(key, value))
    return out^


def _two(k1: String, v1: String, k2: String, v2: String) -> List[Label]:
    var out = _one(k1, v1)
    out.append(_label(k2, v2))
    return out^


def _row(id: String, status: InstanceStatus, name: String, var labels: List[Label]) raises -> Instance:
    return Instance(
        id=_id(id),
        name=name,
        status=status.copy(),
        labels=labels^,
        machine_type=MachineTypeName(CPU_TYPE),
        zone=_zone(ZONE),
    )


def _request(name: String, acquire: String, var labels: List[Label]) raises -> InsertRequest:
    """An insert of the instance `name` for the acquire `acquire`."""
    return InsertRequest(
        project=_project(),
        zone=_zone(ZONE),
        name=InstanceName.new(name).value().copy(),
        machine_type=MachineTypeName(CPU_TYPE),
        scheduling=Scheduling(
            provisioning_model=ProvisioningModel.Standard,
            on_host_maintenance=HostMaintenance.Terminate,
            automatic_restart=False,
            termination_action=Optional[TerminationAction](),
            max_run_duration_s=Optional[UInt64](),
        ),
        image=ImagePath.new(X86_IMAGE).value().copy(),
        disk_size_gb=Optional[UInt64](),
        accelerators=Optional[AttachedAccelerator](),
        labels=labels^,
        payload=Payload("boot"),
        network=NetworkInterface(
            network="global/networks/default", subnetwork="regions/region-one/subnetworks/default"
        ),
        request_id=RequestId.derive(AcquireId.new(acquire), SchedulerId.new("one")),
    )


def _by(var key: InstanceKey) raises -> InstanceRef:
    return InstanceRef(project=_project(), zone=_zone(ZONE), instance=key^)


def _by_name(name: String) raises -> InstanceRef:
    return _by(InstanceKey.Name(InstanceName.new(name).value().copy()))


def _by_id(text: String) raises -> InstanceRef:
    return _by(InstanceKey.Id(_id(text)))


def _filter(var labels: List[Label], page_token: Optional[String]) raises -> ListFilter:
    return ListFilter(project=_project(), labels=labels^, page_token=page_token.copy())


def _holding(count: Int) raises -> FakeGce:
    """A fake that holds the instances `vm-0` to `vm-<count - 1>`, all inserted
    by it."""
    var fake = FakeGce()
    for n in range(count):
        _ = fake.insert_instance(_request("vm-" + String(n), "a" + String(n), _none()))
    return fake^


def _insert_error(fake: FakeGce, request: InsertRequest) -> Optional[ApiError]:
    try:
        _ = fake.insert_instance(request)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _get_error(fake: FakeGce, reference: InstanceRef) -> Optional[ApiError]:
    try:
        _ = fake.get_instance(reference)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _delete_error(fake: FakeGce, reference: InstanceRef) -> Optional[ApiError]:
    try:
        _ = fake.delete_instance(reference)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _list_error(fake: FakeGce, filter: ListFilter) -> Optional[ApiError]:
    try:
        _ = fake.list_instances(filter)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _operation_error(fake: FakeGce, reference: OperationRef) -> Optional[ApiError]:
    try:
        _ = fake.get_operation(reference)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _fails(found: Optional[ApiError], want: ApiError, what: String) raises:
    assert_true(Bool(found), what + ": a failure is expected")
    assert_true(found.value() == want, what + ": " + String(found.value()))


def _not_found(found: Optional[ApiError], what: String) raises:
    assert_true(Bool(found), what + ": a failure is expected")
    assert_true(found.value().is_not_found(), what + ": " + String(found.value()))


def _ok(found: Optional[ApiError], what: String) raises:
    if found:
        assert_true(False, what + ": " + String(found.value()))


def _names(fake: FakeGce, var labels: List[Label]) raises -> List[String]:
    var out = List[String]()
    var page = fake.list_instances(_filter(labels^, Optional[String]()))
    for found in page.items:
        out.append(found.name)
    return out^


def _is(got: List[String], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def test_an_insert_creates_one_instance_and_a_repeated_request_id_creates_none() raises:
    """An insert creates one provisioning instance with the name, labels,
    machine type and zone of the request and the first id, answers a pending
    operation that names it; a repeat of the request id answers that same
    operation and creates nothing; and once the request ids are forgotten the
    same id inserts again under a new id."""
    var fake = FakeGce()
    var first = _request("vm-a", "a1", _one("k", "v"))
    var operation = fake.insert_instance(first)
    assert_true(operation.status == OperationStatus.Pending)
    assert_false(operation.failed())
    assert_true(operation.reference.project == _project())
    assert_true(operation.reference.zone == _zone(ZONE))
    var rows = fake.instances()
    assert_equal(len(rows), 1)
    assert_true(rows[0].id == _id("1"))
    assert_equal(rows[0].name, "vm-a")
    assert_true(rows[0].status == InstanceStatus.Provisioning())
    assert_equal(len(rows[0].labels), 1)
    assert_true(rows[0].labels[0] == _label("k", "v"))
    assert_true(rows[0].machine_type == MachineTypeName(CPU_TYPE))
    assert_true(rows[0].zone == _zone(ZONE))
    assert_true(operation.target_id.value() == _id("1"))
    assert_true(fake.insert_instance(first) == operation)
    assert_equal(fake.inserted(), 1)
    assert_equal(len(fake.instances()), 1)
    var inserts = fake.inserts()
    assert_equal(len(inserts), 1)
    assert_true(inserts[0] == first)
    fake.forget_request_ids()
    var again = fake.insert_instance(_request("vm-b", "a1", _none()))
    assert_true(again.reference != operation.reference)
    assert_true(again.target_id.value() == _id("2"))
    assert_equal(fake.inserted(), 2)
    assert_equal(len(fake.instances()), 2)


def test_a_name_taken_in_the_zone_is_already_exists() raises:
    """An insert of a name a zone holds already fails with the reason
    `alreadyExists` and creates nothing, while the same name in another zone is
    inserted."""
    var fake = FakeGce()
    _ = fake.insert_instance(_request("vm-a", "a1", _none()))
    var error = _insert_error(fake, _request("vm-a", "a2", _none()))
    assert_true(Bool(error))
    assert_true(error.value().is_already_exists())
    assert_equal(fake.inserted(), 1)
    var elsewhere = _request("vm-a", "a3", _none())
    elsewhere.zone = _zone(OTHER_ZONE)
    _ = fake.insert_instance(elsewhere)
    assert_equal(fake.inserted(), 2)
    assert_true(fake.instances()[1].zone == _zone(OTHER_ZONE))


def test_a_read_answers_by_name_or_id_within_its_zone() raises:
    """A read answers the instance by its name and by its id, and answers
    `notFound` for a name or id the fake does not hold and for a name that
    another zone holds."""
    var fake = _holding(1)
    var held = fake.instances()[0].copy()
    assert_true(fake.get_instance(_by_name("vm-0")) == held)
    assert_true(fake.get_instance(_by_id("1")) == held)
    var elsewhere = _by_name("vm-0")
    elsewhere.zone = _zone(OTHER_ZONE)
    _not_found(_get_error(fake, elsewhere), "another zone")
    _not_found(_get_error(fake, _by_name("vm-9")), "another name")
    _not_found(_get_error(fake, _by_id("77")), "another id")


def test_an_operation_reads_done_after_the_call_that_started_it() raises:
    """A read of the operation an insert or a delete answered shows it done
    with the same name and target, a delete's operation is another one, and an
    operation the fake does not know is `notFound`."""
    var fake = _holding(0)
    var inserted = fake.insert_instance(_request("vm-a", "a1", _none()))
    var read = fake.get_operation(inserted.reference)
    var expected = inserted.copy()
    expected.status = OperationStatus.Done
    assert_true(read == expected)
    assert_false(read.failed())
    var deleted = fake.delete_instance(_by_id("1"))
    assert_true(deleted.status == OperationStatus.Pending)
    assert_true(deleted.target_id.value() == _id("1"))
    assert_true(deleted.reference.name != inserted.reference.name)
    assert_true(fake.get_operation(deleted.reference).status == OperationStatus.Done)
    var unknown = inserted.reference.copy()
    unknown.name = "operation-99"
    _not_found(_operation_error(fake, unknown), "an unknown operation")


def test_a_delete_takes_effect_unless_it_fails_before_or_names_nothing() raises:
    """A delete moves the instance to stopping and counts one call, by id or by
    name; an instance the zone does not hold (an unknown id, or one of another
    zone) is `notFound` and changes and counts nothing; and a delete scripted to
    fail before it is sent is not counted."""
    var fake = _holding(2)
    _not_found(_delete_error(fake, _by_id("77")), "an unknown id")
    var elsewhere = _by_id("1")
    elsewhere.zone = _zone(OTHER_ZONE)
    _not_found(_delete_error(fake, elsewhere), "another zone")
    assert_equal(fake.deletes(), 0)
    _ = fake.delete_instance(_by_id("1"))
    assert_equal(fake.deletes(), 1)
    assert_true(fake.instances()[0].status == InstanceStatus.Stopping())
    assert_true(fake.instances()[1].status == InstanceStatus.Provisioning())
    _ = fake.delete_instance(_by_name("vm-1"))
    assert_equal(fake.deletes(), 2)
    assert_true(fake.instances()[1].status == InstanceStatus.Stopping())
    fake.fail_next(Method.DeleteInstance, ApiError.Timeout())
    _fails(_delete_error(fake, _by_id("1")), ApiError.Timeout(), "a scripted failure")
    assert_equal(fake.deletes(), 2)


def test_a_list_answers_the_instances_with_every_label_of_the_filter() raises:
    """A list answers the instances that carry every label of the filter, of
    any status (a terminated one included) and of any launcher, in the order
    they were added (the ones it inserted and the ones added from outside),
    none when a label is missing or has another value, and all when the filter
    has none; the page names no next page and no unreachable scope; and only
    the fake's own inserts are counted as inserted."""
    var fake = FakeGce()
    _ = fake.insert_instance(_request("vm-a", "a1", _two("k", "v", "x", "y")))
    _ = fake.insert_instance(_request("vm-b", "a2", _one("k", "v")))
    fake.add_instance(_row("9000001", InstanceStatus.Running(), "vm-c", _one("x", "y")))
    fake.set_status(_id("2"), InstanceStatus.Terminated())
    assert_true(_is(_names(fake, _one("k", "v")), "vm-a", "vm-b"))
    assert_true(_is(_names(fake, _two("k", "v", "x", "y")), "vm-a"))
    assert_true(_is(_names(fake, _one("x", "y")), "vm-a", "vm-c"))
    assert_equal(len(_names(fake, _one("k", "other"))), 0)
    assert_equal(len(_names(fake, _none())), 3)
    var page = fake.list_instances(_filter(_none(), Optional[String]()))
    assert_false(Bool(page.next_page_token))
    assert_false(page.unreachable)
    assert_equal(fake.inserted(), 2)


def test_a_paginated_list_is_followed_token_by_token() raises:
    """A paginated list answers pages of the size asked for, each naming the
    token of the next until the last, which names none; following the tokens
    gives every instance once in order; and a size of zero is read as one."""
    var fake = _holding(5)
    fake.paginate(2)
    var first = fake.list_instances(_filter(_none(), Optional[String]()))
    assert_equal(len(first.items), 2)
    assert_equal(first.next_page_token.value(), "page-2")
    var second = fake.list_instances(_filter(_none(), first.next_page_token))
    assert_equal(len(second.items), 2)
    var third = fake.list_instances(_filter(_none(), second.next_page_token))
    assert_equal(len(third.items), 1)
    assert_false(Bool(third.next_page_token))
    var walked = List[String]()
    for found in first.items:
        walked.append(found.name)
    for found in second.items:
        walked.append(found.name)
    for found in third.items:
        walked.append(found.name)
    assert_true(_is(walked, "vm-0", "vm-1", "vm-2", "vm-3", "vm-4"))
    fake.paginate(0)
    var single = fake.list_instances(_filter(_none(), Optional[String]()))
    assert_equal(len(single.items), 1)
    assert_equal(single.next_page_token.value(), "page-1")


def test_a_token_the_fake_did_not_make_is_the_first_page_and_one_past_the_end_is_empty() raises:
    """A token the fake did not make is read as the first page, a token past the
    last instance answers an empty page that names no next one, and a page
    beyond the walk is not an error."""
    var fake = _holding(3)
    var junk: List[String] = ["junk", "page-x", ""]
    for token in junk:
        var page = fake.list_instances(_filter(_none(), Optional[String](token)))
        assert_equal(len(page.items), 3, token)
    var past = fake.list_instances(_filter(_none(), Optional[String]("page-99")))
    assert_equal(len(past.items), 0)
    assert_false(Bool(past.next_page_token))


def test_a_failed_page_fails_one_call_and_an_unreachable_scope_marks_one_page() raises:
    """A page failure fails the one call that asks for that page with an
    incomplete answer and no short list, the next call for it answers, a page
    beyond the walk fails nothing, and an unreachable scope marks exactly the
    next page it is scripted for."""
    var fake = _holding(3)
    fake.paginate(1)
    fake.fail_page(2)
    var first = fake.list_instances(_filter(_none(), Optional[String]()))
    var token = first.next_page_token.copy()
    _fails(_list_error(fake, _filter(_none(), token)), ApiError.Incomplete(), "the failed page")
    _ok(_list_error(fake, _filter(_none(), token)), "the page asked again")
    fake.fail_page(9)
    _ok(_list_error(fake, _filter(_none(), Optional[String]())), "a page beyond the walk")
    fake.answer_unreachable_once()
    assert_true(fake.list_instances(_filter(_none(), Optional[String]())).unreachable)
    assert_false(fake.list_instances(_filter(_none(), Optional[String]())).unreachable)


def test_a_lost_answer_leaves_the_effect_for_every_launch_call() raises:
    """An answer lost after a call took effect leaves the effect and answers
    the error, once, for each of the five launch calls and for a catalog call,
    and several queue in order: an insert that landed is found again by its
    request id and is not inserted twice, a delete that landed is counted."""
    var fake = FakeGce()
    var insert = _request("vm-a", "a1", _none())
    fake.lose_after_next(Method.InsertInstance, ApiError.Timeout())
    _fails(_insert_error(fake, insert), ApiError.Timeout(), "a lost insert")
    assert_equal(fake.inserted(), 1)
    var found = fake.insert_instance(insert)
    assert_true(found.target_id.value() == _id("1"))
    assert_equal(fake.inserted(), 1)

    fake.lose_after_next(Method.GetInstance, ApiError.Timeout())
    fake.lose_after_next(Method.GetInstance, ApiError.Incomplete())
    _fails(_get_error(fake, _by_id("1")), ApiError.Timeout(), "a lost read")
    _fails(_get_error(fake, _by_id("1")), ApiError.Incomplete(), "the second lost read")
    _ok(_get_error(fake, _by_id("1")), "the read after")

    fake.lose_after_next(Method.GetOperation, ApiError.Timeout())
    _fails(_operation_error(fake, found.reference), ApiError.Timeout(), "a lost operation read")
    _ok(_operation_error(fake, found.reference), "the operation read after")

    fake.lose_after_next(Method.ListInstances, ApiError.Timeout())
    _fails(_list_error(fake, _filter(_none(), Optional[String]())), ApiError.Timeout(), "a lost list")
    _ok(_list_error(fake, _filter(_none(), Optional[String]())), "the list after")

    fake.lose_after_next(Method.DeleteInstance, ApiError.Timeout())
    _fails(_delete_error(fake, _by_id("1")), ApiError.Timeout(), "a lost delete")
    assert_equal(fake.deletes(), 1)
    assert_true(fake.instances()[0].status == InstanceStatus.Stopping())

    fake.lose_after_next(Method.MachineTypes, ApiError.Timeout())
    var lost = False
    var project = _project()
    try:
        _ = fake.machine_types(project, List[Zone]())
    except e:
        lost = e == ApiError.Timeout()
    assert_true(lost)
    assert_equal(len(fake.machine_types(_project(), List[Zone]())), 0)


def test_a_failure_scripted_before_a_launch_call_leaves_nothing_behind() raises:
    """A failure scripted for the next call of a launch method fails that call
    before it does anything, for each of the five, and is spent by it: nothing
    is inserted, nothing is deleted, and the next call answers."""
    var fake = FakeGce()
    var insert = _request("vm-a", "a1", _none())
    fake.fail_next(Method.InsertInstance, ApiError.Timeout())
    _fails(_insert_error(fake, insert), ApiError.Timeout(), "a failed insert")
    assert_equal(fake.inserted(), 0)
    assert_equal(len(fake.instances()), 0)
    var operation = fake.insert_instance(insert)
    assert_equal(fake.inserted(), 1)

    fake.fail_next(Method.GetInstance, ApiError.Timeout())
    _fails(_get_error(fake, _by_id("1")), ApiError.Timeout(), "a failed read")
    _ok(_get_error(fake, _by_id("1")), "the read after")

    fake.fail_next(Method.GetOperation, ApiError.Timeout())
    _fails(_operation_error(fake, operation.reference), ApiError.Timeout(), "a failed operation read")
    _ok(_operation_error(fake, operation.reference), "the operation read after")

    fake.fail_next(Method.ListInstances, ApiError.Timeout())
    _fails(_list_error(fake, _filter(_none(), Optional[String]())), ApiError.Timeout(), "a failed list")
    _ok(_list_error(fake, _filter(_none(), Optional[String]())), "the list after")

    fake.fail_next(Method.DeleteInstance, ApiError.Timeout())
    _fails(_delete_error(fake, _by_id("1")), ApiError.Timeout(), "a failed delete")
    assert_equal(fake.deletes(), 0)
    assert_true(fake.instances()[0].status == InstanceStatus.Provisioning())


def test_scripted_failures_are_taken_in_order_and_every_call_is_recorded() raises:
    """Scripted failures are taken in this order: the next call of any kind
    first, then the next call of the method, then the standing failure of the
    method, which stays; a standing failure of one method leaves the others
    alone; and every call, failed ones included, is recorded in order with its
    method, project and zones."""
    var fake = _holding(1)
    fake.fail_always(Method.GetInstance, ApiError.Timeout())
    fake.fail_next(Method.GetInstance, ApiError.Incomplete())
    fake.fail_next_call(ApiError.Transport("reset"))
    _fails(_get_error(fake, _by_id("1")), ApiError.Transport("reset"), "the next call of any kind")
    _fails(_get_error(fake, _by_id("1")), ApiError.Incomplete(), "the next call of the method")
    _fails(_get_error(fake, _by_id("1")), ApiError.Timeout(), "the standing failure")
    _fails(_get_error(fake, _by_id("1")), ApiError.Timeout(), "the standing failure stays")
    _ok(_list_error(fake, _filter(_none(), Optional[String]())), "another method")
    var methods = fake.methods()
    assert_equal(len(methods), 6)
    assert_true(methods[0] == Method.InsertInstance)
    for i in range(1, 5):
        assert_true(methods[i] == Method.GetInstance, String(i))
    assert_true(methods[5] == Method.ListInstances)
    var calls = fake.calls()
    assert_equal(len(calls), 6)
    var zones = List[Zone]()
    zones.append(_zone(ZONE))
    assert_true(
        calls[0]
        == Call(
            method=Method.InsertInstance,
            project=Optional[Project](_project()),
            region=Optional[Region](),
            zones=zones^,
        )
    )
    assert_true(
        calls[5]
        == Call(
            method=Method.ListInstances,
            project=Optional[Project](_project()),
            region=Optional[Region](),
            zones=List[Zone](),
        )
    )


def test_an_insert_can_start_an_operation_that_fails() raises:
    """The operation of an insert scripted to fail is answered pending with no
    target, inserts no instance, shows done with the scripted error code when it
    is read, is the answer to a repeat of the same request id (which uses up no
    further code), and several queue in order, one per insert that is not a
    repeat, after which inserts go through."""
    var fake = FakeGce()
    fake.fail_next_operation("ZONE_RESOURCE_POOL_EXHAUSTED")
    fake.fail_next_operation("QUOTA_EXCEEDED")
    var first = _request("vm-a", "a1", _none())
    var answer = fake.insert_instance(first)
    assert_true(answer.status == OperationStatus.Pending)
    assert_false(Bool(answer.target_id))
    assert_equal(len(answer.error_codes), 0)
    assert_equal(fake.inserted(), 0)
    assert_equal(len(fake.instances()), 0)
    var read = fake.get_operation(answer.reference)
    assert_true(read.failed())
    assert_equal(len(read.error_codes), 1)
    assert_equal(read.error_codes[0].as_str(), "ZONE_RESOURCE_POOL_EXHAUSTED")
    assert_true(fake.insert_instance(first) == answer)

    var second = fake.insert_instance(_request("vm-b", "a2", _none()))
    var second_read = fake.get_operation(second.reference)
    assert_equal(len(second_read.error_codes), 1)
    assert_equal(second_read.error_codes[0].as_str(), "QUOTA_EXCEEDED")
    assert_equal(fake.inserted(), 0)

    var third = fake.insert_instance(_request("vm-c", "a3", _none()))
    assert_true(third.target_id.value() == _id("1"))
    assert_false(fake.get_operation(third.reference).failed())
    assert_equal(fake.inserted(), 1)


def test_a_read_after_the_next_delete_can_be_failed() raises:
    """A read scripted to fail after the next delete lets the reads before it
    answer, fails the first read after a delete that took effect and only that
    one, takes one scripted failure per delete in order, is not armed by a
    delete that failed before it was sent, and is not armed by a delete with
    nothing queued."""
    var fake = _holding(2)
    fake.fail_read_after_next_delete(ApiError.Timeout())
    fake.fail_read_after_next_delete(ApiError.Incomplete())
    _ok(_get_error(fake, _by_id("1")), "a read before the delete")
    _ = fake.delete_instance(_by_id("1"))
    _fails(_get_error(fake, _by_id("2")), ApiError.Timeout(), "the read after the first delete")
    _ok(_get_error(fake, _by_id("2")), "the read after that")
    _ = fake.delete_instance(_by_id("2"))
    _fails(_get_error(fake, _by_id("2")), ApiError.Incomplete(), "the read after the second delete")
    _ok(_get_error(fake, _by_id("2")), "the read after that")
    _ = fake.delete_instance(_by_id("2"))
    _ok(_get_error(fake, _by_id("2")), "a read after a delete with nothing queued")

    fake.fail_read_after_next_delete(ApiError.Timeout())
    fake.fail_next(Method.DeleteInstance, ApiError.Transport("reset"))
    assert_true(Bool(_delete_error(fake, _by_id("1"))))
    _ok(_get_error(fake, _by_id("1")), "a read after a delete that failed before it was sent")
    _ = fake.delete_instance(_by_id("1"))
    _fails(_get_error(fake, _by_id("1")), ApiError.Timeout(), "the read after the delete that took effect")


def test_instances_can_be_set_removed_and_added_from_outside() raises:
    """`set_status` changes the instance named and no other and does nothing for
    an id the fake does not hold, `remove_instance` makes the cloud forget the
    one named so that a read of it is `notFound`, and an instance added from
    outside is held and listed but not counted as inserted."""
    var fake = _holding(2)
    fake.set_status(_id("1"), InstanceStatus.Running())
    fake.set_status(_id("77"), InstanceStatus.Stopped())
    var rows = fake.instances()
    assert_equal(len(rows), 2)
    assert_true(rows[0].status == InstanceStatus.Running())
    assert_true(rows[1].status == InstanceStatus.Provisioning())
    fake.remove_instance(_id("1"))
    fake.remove_instance(_id("77"))
    _not_found(_get_error(fake, _by_id("1")), "a removed instance")
    assert_equal(len(fake.instances()), 1)
    fake.add_instance(_row("9000001", InstanceStatus.Terminated(), "vm-x", _none()))
    assert_equal(len(fake.instances()), 2)
    assert_equal(fake.instances()[1].name, "vm-x")
    assert_equal(fake.inserted(), 2)


def main() raises:
    test_an_insert_creates_one_instance_and_a_repeated_request_id_creates_none()
    test_a_name_taken_in_the_zone_is_already_exists()
    test_a_read_answers_by_name_or_id_within_its_zone()
    test_an_operation_reads_done_after_the_call_that_started_it()
    test_a_delete_takes_effect_unless_it_fails_before_or_names_nothing()
    test_a_list_answers_the_instances_with_every_label_of_the_filter()
    test_a_paginated_list_is_followed_token_by_token()
    test_a_token_the_fake_did_not_make_is_the_first_page_and_one_past_the_end_is_empty()
    test_a_failed_page_fails_one_call_and_an_unreachable_scope_marks_one_page()
    test_a_lost_answer_leaves_the_effect_for_every_launch_call()
    test_a_failure_scripted_before_a_launch_call_leaves_nothing_behind()
    test_scripted_failures_are_taken_in_order_and_every_call_is_recorded()
    test_an_insert_can_start_an_operation_that_fails()
    test_a_read_after_the_next_delete_can_be_failed()
    test_instances_can_be_set_removed_and_added_from_outside()
    print("test_fake: PASS")
