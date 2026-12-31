# =============================================================================
# test_acquire.mojo: what an acquire does: the checks that refuse it with
# nothing sent, the launch guard, and the insert with its labels, image,
# scheduling and disk.
#
# The port of the first twelve tests of crates/js-provider-gce/tests/offline/
# acquire.rs, by name. The other eleven are test_acquire_unresolved.mojo. The
# Rust `Wrapped` project (closures that change an answer of the in-memory
# project) is the package's `Edited` (js_provider_gce/testing.mojo), a `GceApi`
# over the in-memory project with the changes the tests ask for as data.
#
# The API these tests assume (js_provider_gce/testing.mojo; the log is a
# capturing `GceLog` the rig keeps, a line is `<LEVEL> <message> name=value`):
#   Rig[V]: `account`, `fake` (the same project as `account`), `clock:
#     ManualClock`, `log: GceLog`, `provider: GceProvider[Account, ManualClock,
#     V]`. rig(config) -> Rig[GoogleIdentityVerifier]; rig_over(account,
#     config) restarts a provider over the same project.
#   Edits() (every field off): `hide_first_list: Bool` (the first list answers
#     an empty page, as a list that lags the project does), `insert_codes:
#     List[String]` (the insert's answer is done with these error codes, when
#     the list is not empty), `insert_without_target: Bool`,
#     `read_without_target: Bool` (the operation answers name no instance),
#     `next_token: Optional[String]` (every list page names this next page).
#     rig_edited(account, edits, config) -> EditedRig with `account`, `fake`,
#     `clock`, `log` and `provider` over the changed project.
#   SCHEDULER, PROJECT, ZONE, OTHER_ZONE, CPU_TYPE, ARM_TYPE, GPU_TYPE,
#     X86_IMAGE, ARM_IMAGE, NETWORK, SUBNETWORK; HOLD_MS (600000, the hold of
#     an insert that got no answer); live(n), live_x86_only(n); ask(acquire),
#     candidate(), offer(id, arch), offer_as(id, arch, purchase), host(id_text),
#     id(text), zone(name), label(key, value), marks(scheduler, acquire) ->
#     List[Label], name_of(scheduler, acquire), network() -> NetworkInterface,
#     row(id_text, status, name, labels) and ours(id_text, status, acquire)
#     -> Instance, stranger(n: Int) -> String.
# The provider's `acquire(request) -> Acquired` takes the request by reference
# (an `AcquireRequest` is not copied). `Acquired.Deferred(wait_ms)` holds
# milliseconds. `InsertRequest.accelerators: Optional[AttachedAccelerator]`,
# `disk_size_gb: Optional[UInt64]`, `Scheduling.max_run_duration_s:
# Optional[UInt64]`; the request's `lifetime_ms: Optional[UInt64]` is rounded
# up to whole seconds in the run duration.
#
# Catches: a retry that inserts a second instance, a name conflict taken for a
# failure, a suspect taken for the acquire's machine, a name conflict whose
# instance cannot be read taken for a refusal, an image of the wrong
# architecture, an offer the provider does not launch inserted, an accelerator
# read wrongly from the offer id, an allow list that is ignored, a host name of
# another scheduler inserted, an instance that restarts or lingers terminated,
# a disk size that rounds down, and labels or fields lost on the insert.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireRequest,
    Acquired,
    Capacity,
    Held,
    HostName,
    HostStatus,
    Offer,
    Purchase,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
)

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.fake import FakeGce
from js_provider_gce.launch import (
    HostMaintenance,
    InstanceStatus,
    Label,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.model import AcceleratorTypeName, MachineTypeName
from js_provider_gce.testing import (
    ARM_IMAGE,
    ARM_TYPE,
    CPU_TYPE,
    GPU_TYPE,
    NETWORK,
    OTHER_ZONE,
    PROJECT,
    SCHEDULER,
    SUBNETWORK,
    X86_IMAGE,
    ZONE,
    Account,
    Edits,
    ask,
    candidate,
    host,
    label,
    live,
    live_x86_only,
    marks,
    name_of,
    network,
    offer,
    offer_as,
    ours,
    rig,
    rig_edited,
    rig_over,
    row,
    stranger,
    zone,
)


def _accepted(answer: Acquired) raises -> Held:
    assert_true(answer.is_accepted(), "not accepted: " + String(answer))
    return answer.held.value().copy()


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _not_allowed() -> Acquired:
    return _refused(RefusalCode.Shape, Reason.NotAllowed())


def _calls(fake: FakeGce, method: Method) -> Int:
    """How many times the project was asked for `method`."""
    var n = 0
    for called in fake.methods():
        if called == method:
            n += 1
    return n


def _methods_are(fake: FakeGce, *want: Method) -> Bool:
    var got = fake.methods()
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _asking(acquire: String, offer: Offer) -> AcquireRequest:
    """An acquire of `acquire` for the offer `offer`."""
    var request = ask(acquire)
    request.offer = offer.copy()
    return request^


def _said(lines: List[String], fragment: String) -> Bool:
    for line in lines:
        if fragment in line:
            return True
    return False


def _can_add(supplied_and_room: Capacity) -> Int:
    return Int(supplied_and_room.can_add.value())


def _same_labels(got: List[Label], want: List[Label]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def test_acquire_is_idempotent_on_the_acquire_id() raises:
    """Two acquires with one id answer the same machine and the cloud inserts
    once, with one request id derived from the scheduler and the acquire; and
    when the cloud's window for the request id has passed, a provider that
    remembers nothing finds the instance again by its labels and inserts
    nothing. It catches a retry that inserts a second instance."""
    var first_rig = rig(live(2))
    var request = ask("a1")
    var first = _accepted(first_rig.provider.acquire(request))
    var second = _accepted(first_rig.provider.acquire(request))
    assert_true(first.id == second.id)
    assert_equal(first.name.value(), request.name.as_str())
    assert_equal(second.name.value(), first.name.value())
    assert_equal(first_rig.fake.inserted(), 1)
    var sent = first_rig.fake.inserts()
    assert_equal(len(sent), 1)
    var scheduler = SchedulerId.new(SCHEDULER)
    assert_true(sent[0].request_id == RequestId.derive(request.acquire, scheduler))

    first_rig.fake.forget_request_ids()
    var restarted = rig_over(first_rig.account.copy(), live(2))
    var third = _accepted(restarted.provider.acquire(request))
    assert_true(third.id == first.id)
    assert_equal(third.acquire, "a1")
    assert_equal(first_rig.fake.inserted(), 1)
    assert_equal(_calls(first_rig.fake, Method.InsertInstance), 1)


def test_a_name_already_taken_by_our_instance_is_answered_with_it() raises:
    """An insert the cloud refuses because the name is taken is answered with
    the instance of that name, read by name, when it is ours and the list did
    not show it, with nothing inserted, the instance counted, and the acquire
    not left unresolved. It catches a name conflict taken for a failure."""
    var account = Account()
    account.fake.add_instance(ours(stranger(1), InstanceStatus.Running(), "a1"))
    var edits = Edits()
    edits.hide_first_list = True
    var r = rig_edited(account, edits, live(2))
    var held = _accepted(r.provider.acquire(ask("a1")))
    assert_true(held.id == host(stranger(1)))
    assert_equal(held.acquire, "a1")
    assert_true(held.status == HostStatus.Active())
    assert_equal(account.fake.inserted(), 0)
    assert_true(_methods_are(account.fake, Method.ListInstances, Method.InsertInstance, Method.GetInstance))
    assert_equal(r.provider.capacity(), Capacity(supplied=1, can_add=Optional[UInt32](UInt32(1))))


def test_a_name_taken_by_a_suspect_is_refused_as_half_marked() raises:
    """An insert the cloud refuses because the name is taken by an instance
    that carries only some of our marks (here the scheduler's label and the
    name, not the acquire's label) is refused as half-marked, with nothing
    inserted and the instance counted toward the cap. It catches a suspect
    taken for the acquire's machine."""
    var account = Account()
    var only_scheduler = List[Label]()
    only_scheduler.append(label("js-scheduler", SCHEDULER))
    account.fake.add_instance(row(stranger(2), InstanceStatus.Running(), name_of(SCHEDULER, "a1"), only_scheduler^))
    var lab = rig_over(account.copy(), live(2))
    assert_equal(lab.provider.acquire(ask("a1")), _refused(RefusalCode.Denied, Reason.HalfMarked(1)))
    assert_equal(lab.fake.inserted(), 0)
    assert_true(_methods_are(lab.fake, Method.ListInstances, Method.InsertInstance, Method.GetInstance))
    assert_equal(_can_add(lab.provider.capacity()), 1)


def test_a_name_taken_whose_instance_cannot_be_read_is_unknown() raises:
    """When the name is taken and the instance of that name cannot be read,
    whether the cloud says it does not exist or does not answer, the acquire is
    `Unknown` and holds its room, and the next try finds the instance in the
    list and answers it with nothing inserted. It catches a name conflict whose
    instance cannot be read taken for a refusal, which would free the room."""
    var errors = List[ApiError]()
    errors.append(ApiError.answered("notFound"))
    errors.append(ApiError.Transport("reset"))
    for error in errors:
        var account = Account()
        account.fake.add_instance(ours(stranger(1), InstanceStatus.Running(), "a1"))
        var edits = Edits()
        edits.hide_first_list = True
        var r = rig_edited(account, edits, live(2))
        account.fake.fail_next(Method.GetInstance, error.copy())
        var answer = r.provider.acquire(ask("a1"))
        assert_equal(answer, Acquired.Unknown())
        assert_true(_said(r.log.lines(), "WARN the instance cannot be read"), String(error))
        assert_equal(_can_add(r.provider.capacity()), 1)
        var held = _accepted(r.provider.acquire(ask("a1")))
        assert_true(held.id == host(stranger(1)))
        assert_equal(account.fake.inserted(), 0)


def test_the_image_is_selected_by_offer_architecture() raises:
    """The image of an insert is the one configured for the architecture of the
    offer, `arm64` or `x86_64`, and an offer of an architecture with no image is
    refused as not allowed, with nothing sent and a warning that names the
    architecture and not the payload."""
    var lab = rig(live(3))
    var arm = _asking("a1", offer(ARM_TYPE + "/on-demand", "arm64"))
    _ = _accepted(lab.provider.acquire(arm))
    _ = _accepted(lab.provider.acquire(ask("a2")))
    var inserts = lab.fake.inserts()
    assert_equal(len(inserts), 2)
    assert_equal(inserts[0].image.as_str(), ARM_IMAGE)
    assert_equal(inserts[1].image.as_str(), X86_IMAGE)

    var narrow = rig(live_x86_only(2))
    assert_equal(narrow.provider.acquire(arm), _not_allowed())
    var lines = narrow.log.lines()
    assert_true(_said(lines, "WARN no image is configured"))
    assert_true(_said(lines, "arm64"))
    assert_false(_said(lines, "user-data"))
    assert_equal(len(narrow.fake.methods()), 0)
    var other = _asking("a3", offer(CPU_TYPE + "/on-demand", "riscv64"))
    assert_equal(narrow.provider.acquire(other), _not_allowed())
    _ = _accepted(narrow.provider.acquire(ask("a4")))


def test_an_offer_the_provider_does_not_launch_is_refused_as_shape() raises:
    """An offer the provider does not launch is refused as a shape error with
    nothing sent: one with no zone, a zone that is not a zone name, or a zone
    the configuration does not list; one that is not on demand or Spot (a
    capacity block, or no purchase stated); and one whose id names no machine
    type; and a Spot offer in a configured zone is launched, as Spot, in that
    zone."""
    var lab = rig(live(5))
    var offers = List[Offer]()
    var no_zone = candidate()
    no_zone.zone = Optional[String]()
    offers.append(no_zone^)
    var nowhere = candidate()
    nowhere.zone = Optional[String]("nowhere")
    offers.append(nowhere^)
    var unlisted = candidate()
    unlisted.zone = Optional[String]("region-two-a")
    offers.append(unlisted^)
    var block = candidate()
    block.purchase = Optional[Purchase](Purchase.CapacityBlock())
    offers.append(block^)
    var unstated = candidate()
    unstated.purchase = Optional[Purchase]()
    offers.append(unstated^)
    var empty_id = candidate()
    empty_id.id = ""
    offers.append(empty_id^)
    var no_type = candidate()
    no_type.id = "/on-demand"
    offers.append(no_type^)
    for n in range(len(offers)):
        assert_equal(lab.provider.acquire(_asking("a" + String(n), offers[n])), _not_allowed(), "offer " + String(n))
    assert_equal(len(lab.fake.methods()), 0)

    var spot = offer_as(CPU_TYPE + "/spot", "x86_64", Purchase.Spot())
    spot.zone = Optional[String](OTHER_ZONE)
    _ = _accepted(lab.provider.acquire(_asking("spot", spot)))
    var sent = lab.fake.inserts()
    assert_true(sent[0].scheduling.provisioning_model == ProvisioningModel.Spot)
    assert_equal(sent[0].zone.as_str(), OTHER_ZONE)
    assert_true(sent[0].machine_type == MachineTypeName(CPU_TYPE))


def test_attached_accelerators_come_from_the_offer_id() raises:
    """An offer id that names attached accelerators (`<type>+<accelerator>x<n>`)
    is inserted with the machine type and the accelerators attached, and an id
    with none, or one of a type that carries its accelerators, with none
    attached; and a suffix that is not an accelerator and a count (no `x`, a
    count of zero, a count that is not a number or none) is refused as a shape
    error with nothing sent."""
    var lab = rig(live(5))
    var t4 = offer_as("n1-standard-8+nvidia-tesla-t4x2/spot", "x86_64", Purchase.Spot())
    _ = _accepted(lab.provider.acquire(_asking("a1", t4)))
    _ = _accepted(lab.provider.acquire(ask("a2")))
    var built_in = offer(GPU_TYPE + "/on-demand", "x86_64")
    _ = _accepted(lab.provider.acquire(_asking("a3", built_in)))
    var sent = lab.fake.inserts()
    assert_equal(sent[0].machine_type.as_str(), "n1-standard-8")
    assert_true(Bool(sent[0].accelerators))
    assert_true(sent[0].accelerators.value().type_name == AcceleratorTypeName("nvidia-tesla-t4"))
    assert_equal(sent[0].accelerators.value().count, UInt32(2))
    assert_false(Bool(sent[1].accelerators))
    assert_equal(sent[2].machine_type.as_str(), GPU_TYPE)
    assert_false(Bool(sent[2].accelerators))

    var before = len(lab.fake.methods())
    var suffixes: List[String] = ["t4", "t4x0", "t4xtwo", "t4x", "t4x-1"]
    for suffix in suffixes:
        var offer_id = "n1-standard-8+nvidia-tesla-" + suffix + "/spot"
        var bad = offer_as(offer_id, "x86_64", Purchase.Spot())
        assert_equal(lab.provider.acquire(_asking("a9", bad)), _not_allowed(), offer_id)
    var no_type = offer_as("+nvidia-tesla-t4x1/spot", "x86_64", Purchase.Spot())
    assert_equal(lab.provider.acquire(_asking("a9", no_type)), _not_allowed())
    assert_equal(len(lab.fake.methods()), before)


def test_a_machine_type_outside_the_allow_list_is_refused() raises:
    """With an allow list of machine types an acquire of a type the list leaves
    out is refused as a shape error with nothing sent, and one of a type it
    names is inserted."""
    var only = List[MachineTypeName]()
    only.append(MachineTypeName(ARM_TYPE))
    var lab = rig(live(2).allowed(only^))
    assert_equal(lab.provider.acquire(ask("a1")), _not_allowed())
    assert_equal(len(lab.fake.methods()), 0)
    var arm = _asking("a2", offer(ARM_TYPE + "/on-demand", "arm64"))
    _ = _accepted(lab.provider.acquire(arm))


def test_a_host_name_of_another_scheduler_is_refused() raises:
    """A host name that does not carry this scheduler's prefix is refused as a
    shape error with nothing sent, because the instance could not be recognised
    as ours afterwards."""
    var lab = rig(live(1))
    var request = ask("a1")
    request.name = HostName.derive(SchedulerId.new("sched-two"), request.acquire)
    assert_equal(lab.provider.acquire(request), _refused(RefusalCode.Shape, Reason.Name()))
    assert_equal(len(lab.fake.methods()), 0)


def _scheduled(
    got: Scheduling, model: ProvisioningModel, action: Optional[TerminationAction], run: Optional[UInt64]
) -> Bool:
    if got.provisioning_model != model:
        return False
    if got.on_host_maintenance != HostMaintenance.Terminate:
        return False
    if got.automatic_restart:
        return False
    if Bool(got.termination_action) != Bool(action):
        return False
    if action and got.termination_action.value() != action.value():
        return False
    if Bool(got.max_run_duration_s) != Bool(run):
        return False
    return not run or got.max_run_duration_s.value() == run.value()


def test_every_instance_is_created_without_restart_and_a_spot_one_deletes_on_termination() raises:
    """Every instance is created with host maintenance `TERMINATE` and no
    automatic restart; an on-demand instance without a lifetime has no
    termination action and no run duration; a Spot instance is deleted when the
    cloud ends it; and a lifetime becomes a run duration in whole seconds
    rounded up (3600.4 s is 3601 s, 3600 s stays) with the same deletion for an
    on-demand instance. It catches an instance that restarts, and one that
    lingers terminated."""
    var lab = rig(live(6))
    var spot = offer_as(CPU_TYPE + "/spot", "x86_64", Purchase.Spot())
    _ = _accepted(lab.provider.acquire(ask("a1")))
    _ = _accepted(lab.provider.acquire(_asking("a2", spot)))
    var rounded = ask("a3")
    rounded.lifetime_ms = Optional[UInt64](UInt64(3_600_400))
    _ = _accepted(lab.provider.acquire(rounded))
    var exact = ask("a4")
    exact.lifetime_ms = Optional[UInt64](UInt64(3_600_000))
    _ = _accepted(lab.provider.acquire(exact))
    var spot_for_a_while = _asking("a5", spot)
    spot_for_a_while.lifetime_ms = Optional[UInt64](UInt64(60_000))
    _ = _accepted(lab.provider.acquire(spot_for_a_while))
    var sent = lab.fake.inserts()
    assert_equal(len(sent), 5)
    var delete = Optional[TerminationAction](TerminationAction.Delete)
    var none = Optional[TerminationAction]()
    var no_run = Optional[UInt64]()
    assert_true(_scheduled(sent[0].scheduling, ProvisioningModel.Standard, none, no_run))
    assert_true(_scheduled(sent[1].scheduling, ProvisioningModel.Spot, delete, no_run))
    assert_true(_scheduled(sent[2].scheduling, ProvisioningModel.Standard, delete, Optional[UInt64](UInt64(3601))))
    assert_true(_scheduled(sent[3].scheduling, ProvisioningModel.Standard, delete, Optional[UInt64](UInt64(3600))))
    assert_true(_scheduled(sent[4].scheduling, ProvisioningModel.Spot, delete, Optional[UInt64](UInt64(60))))


def test_the_disk_size_is_the_offers_disk_in_whole_gib() raises:
    """The boot disk size is the offer's disk in whole GiB rounded up, and the
    image's own when the offer asks for none: 0 bytes is none, 1 byte is 1 GiB,
    exactly 10 GiB is 10 and one byte more is 11. It catches a size that rounds
    down."""
    var lab = rig(live(6))
    var gib = UInt64(1) << 30
    var bytes: List[UInt64] = [UInt64(0), UInt64(1), gib, 10 * gib, 10 * gib + 1]
    var want: List[UInt64] = [UInt64(0), UInt64(1), UInt64(1), UInt64(10), UInt64(11)]
    for n in range(len(bytes)):
        var sized = candidate()
        sized.disk_bytes = bytes[n]
        _ = _accepted(lab.provider.acquire(_asking("d" + String(n), sized)))
    var got = lab.fake.inserts()
    assert_equal(len(got), len(want))
    for n in range(len(want)):
        if want[n] == 0:
            assert_false(Bool(got[n].disk_size_gb), "size " + String(n))
        else:
            assert_true(Bool(got[n].disk_size_gb), "size " + String(n))
            assert_equal(got[n].disk_size_gb.value(), want[n], "size " + String(n))


def test_the_launched_instance_carries_the_scheduler_labels() raises:
    """The launched instance carries the scheduler, the acquire and then the
    acquire's own labels (`js-label-` and the key) as labels, in the order
    given, is named by the host name, of the offer's type in the offer's zone
    from the configured image, in the project and on the network of the
    configuration, and the answer names it as booting, with the offer, the zone
    and the name."""
    var lab = rig(live(2))
    var request = ask("a1")
    request.labels.append(("team", "infra"))
    request.labels.append(("tier", "gpu"))
    var held = _accepted(lab.provider.acquire(request))
    var expected = marks(SCHEDULER, "a1")
    expected.append(label("js-label-team", "infra"))
    expected.append(label("js-label-tier", "gpu"))
    var launched = lab.fake.instances()[0].copy()
    assert_true(_same_labels(launched.labels, expected))
    assert_equal(launched.name, name_of(SCHEDULER, "a1"))
    assert_true(held.id == launched.host_ref())
    assert_equal(held.acquire, "a1")
    assert_equal(held.name.value(), request.name.as_str())
    assert_equal(held.offer, CPU_TYPE + "/on-demand")
    assert_equal(held.zone.value(), ZONE)
    assert_true(held.status == HostStatus.Booting())
    var insert = lab.fake.inserts()[0].copy()
    assert_true(_same_labels(insert.labels, expected))
    assert_equal(insert.project.as_str(), PROJECT)
    assert_equal(insert.zone.as_str(), ZONE)
    assert_equal(insert.machine_type.as_str(), CPU_TYPE)
    assert_equal(insert.image.as_str(), X86_IMAGE)
    assert_true(insert.network == network())
    assert_equal(insert.network.network, NETWORK)
    assert_equal(insert.network.subnetwork, SUBNETWORK)


def main() raises:
    test_acquire_is_idempotent_on_the_acquire_id()
    test_a_name_already_taken_by_our_instance_is_answered_with_it()
    test_a_name_taken_by_a_suspect_is_refused_as_half_marked()
    test_a_name_taken_whose_instance_cannot_be_read_is_unknown()
    test_the_image_is_selected_by_offer_architecture()
    test_an_offer_the_provider_does_not_launch_is_refused_as_shape()
    test_attached_accelerators_come_from_the_offer_id()
    test_a_machine_type_outside_the_allow_list_is_refused()
    test_a_host_name_of_another_scheduler_is_refused()
    test_every_instance_is_created_without_restart_and_a_spot_one_deletes_on_termination()
    test_the_disk_size_is_the_offers_disk_in_whole_gib()
    test_the_launched_instance_carries_the_scheduler_labels()
    print("test_acquire: PASS")
