# =============================================================================
# test_lifecycle.mojo: what happens to a machine after its launch: a release
# (it terminates an instance only when it is ours and reports what a read of it
# found afterwards), a list of the machines of the scheduler, and a read of one
# machine by id, and what each tells the provider's records.
#
# The port of the four tests of crates/js-provider-ec2/tests/offline/release.rs,
# the five of list.rs and the three of observe.rs. The matching of a hello is
# test_verify.mojo.
#
# The rig is js_provider_ec2.rig, whose API test_acquire.mojo lists. The words of
# the errors a failed list raises are those of `ApiError`'s text, which a
# `ProviderError` carries as its message.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    Capacity,
    Claim,
    Held,
    Hello,
    HostRef,
    HostStatus,
    Observed,
    ProviderError,
    Released,
)

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.launch import InstanceState, Tag
from js_provider_ec2.rig import (
    SCHEDULER,
    Rig,
    ask,
    host,
    id,
    live,
    marks,
    name_of,
    ours,
    rig,
    row,
    stranger,
    tag,
)


def _launch(r: Rig, acquire: String) raises -> Held:
    """Launches the machine of `acquire` on the rig."""
    var answer = r.provider.acquire(ask(acquire))
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().copy()


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def _list_error(r: Rig) -> Optional[ProviderError]:
    try:
        _ = r.provider.list()
    except e:
        return Optional[ProviderError](e^)
    return Optional[ProviderError]()


def _only_scheduler_tag() -> List[Tag]:
    var tags = List[Tag]()
    tags.append(tag("js-scheduler", SCHEDULER))
    return tags^


def _listed(
    machine: HostRef,
    acquire: String,
    status: HostStatus,
) raises -> Held:
    return Held(
        id=machine.copy(),
        acquire=acquire,
        name=Optional[String](name_of(SCHEDULER, acquire)),
        offer="m9.large",
        zone=Optional[String]("zone-a1"),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


# --- release -----------------------------------------------------------------


def test_release_reports_what_it_read_back() raises:
    """A release of an instance of ours that is up terminates it and reports
    it as terminating, as a later read of it agrees, with one terminate sent;
    the supply no longer counts it. It catches a release that reports from the
    terminate call alone."""
    var r = rig(live(2))
    var held = _launch(r, "a1")
    assert_equal(r.provider.capacity().supplied, UInt32(1))
    assert_equal(r.provider.release(held.id), Released.Terminating(HostStatus.Terminating()))
    assert_equal(r.account.fake.terminates(), 1)
    assert_equal(r.provider.observe(held.id), Observed.Present(HostStatus.Terminating()))
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    assert_true(r.account.fake.instances()[0].state == InstanceState.ShuttingDown)


def test_a_release_is_gone_only_on_a_not_found_answer() raises:
    """An instance the account says it does not know is released as gone with
    no terminate sent, and one the account stops knowing right after the
    terminate is gone too, the machine being forgotten: it is no longer
    supplied and a hello by its name is matched to nothing. It catches gone read
    from anything but a not-found answer."""
    var r = rig(live(3))
    var before = _launch(r, "a1")
    r.account.fake.remove_instance(id(before.id.as_str()))
    assert_equal(r.provider.release(before.id), Released.Gone())
    assert_equal(r.account.fake.terminates(), 0)
    assert_equal(r.provider.capacity().supplied, UInt32(0))

    var after = _launch(r, "a2")
    r.account.forget_after_terminate()
    assert_equal(r.provider.release(after.id), Released.Gone())
    assert_equal(r.account.fake.terminates(), 1)
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    var hello = Hello(name=after.name.value(), instance_id=Optional[String](), identity=None)
    assert_false(Bool(r.provider.verify_instance(hello^)))


def test_a_release_that_gets_no_answer_is_unknown_and_keeps_the_machine() raises:
    """A release that gets no answer, at the first read, at the terminate or at
    the read after it, is Unknown and the machine stays supplied; a terminate
    whose answer was lost, which took effect, is Unknown too and is seen as
    terminating by the next read. It catches a failure read as gone or as
    terminated."""
    var r = rig(live(4))
    var held = _launch(r, "a1")
    r.account.fake.fail_next(Action.DescribeInstances(), ApiError.answered("RequestLimitExceeded"))
    assert_equal(r.provider.release(held.id), Released.Unknown())
    assert_equal(r.account.fake.terminates(), 0)

    r.account.fake.fail_next(Action.TerminateInstances(), ApiError.Timeout())
    assert_equal(r.provider.release(held.id), Released.Unknown())
    assert_equal(r.account.fake.terminates(), 0)
    assert_true(r.account.fake.instances()[0].state == InstanceState.Pending)

    r.account.fake.fail_read_after_next_terminate(ApiError.Timeout())
    assert_equal(r.provider.release(held.id), Released.Unknown())
    assert_equal(r.account.fake.terminates(), 1)
    assert_equal(r.provider.capacity().supplied, UInt32(1))

    var lost = _launch(r, "a2")
    r.account.fake.lose_after_next(Action.TerminateInstances(), ApiError.Timeout())
    assert_equal(r.provider.release(lost.id), Released.Unknown())
    assert_equal(r.account.fake.terminates(), 2)
    assert_equal(r.provider.observe(lost.id), Observed.Present(HostStatus.Terminating()))


def test_a_release_of_what_is_not_ours_sends_no_terminate() raises:
    """A release of an instance that is not entirely ours is refused with the
    claim its marks make and nothing is terminated: one with no marks is
    foreign, one that carries the scheduler tag and no acquire tag is a suspect,
    one of another scheduler is foreign; and text which is no instance id is
    foreign with nothing asked of the account. It catches a terminate of an
    instance the provider cannot prove it launched."""
    var r = rig(live(1))
    var loose = stranger(1)
    var half = stranger(2)
    r.account.fake.add_instance(row(loose, InstanceState.Running, List[Tag]()))
    r.account.fake.add_instance(row(half, InstanceState.Running, _only_scheduler_tag()))
    assert_equal(r.provider.release(host(loose)), Released.Refused(Claim.Foreign))
    assert_equal(r.provider.release(host(half)), Released.Refused(Claim.Suspect))
    var reads = len(r.account.fake.actions())
    assert_equal(r.provider.release(HostRef("not an id")), Released.Refused(Claim.Foreign))
    assert_equal(len(r.account.fake.actions()), reads)
    assert_equal(r.account.fake.terminates(), 0)
    r.account.fake.add_instance(row(stranger(3), InstanceState.Running, marks("sched-two", "a9")))
    assert_equal(r.provider.release(host(stranger(3))), Released.Refused(Claim.Foreign))
    assert_equal(r.account.fake.terminates(), 0)


# --- list --------------------------------------------------------------------


def test_a_list_holds_the_machines_this_scheduler_launched() raises:
    """A list holds the instances this scheduler launched that are not
    terminated, each with its acquire id, name, instance type as the offer,
    zone and status, in the order the account gave them; instances of another
    scheduler, instances with no marks, instances with only some of ours and
    terminated instances are not in it."""
    var r = rig(live(5))
    var first = _launch(r, "a1")
    r.account.fake.add_instance(ours(stranger(1), InstanceState.Running, "a2"))
    r.account.fake.add_instance(ours(stranger(2), InstanceState.Terminated, "a3"))
    r.account.fake.add_instance(row(stranger(3), InstanceState.Running, marks("sched-two", "a4")))
    r.account.fake.add_instance(row(stranger(4), InstanceState.Running, _only_scheduler_tag()))
    var listed = r.provider.list()
    assert_equal(len(listed), 2)
    assert_true(listed[0] == _listed(first.id, "a1", HostStatus.Booting()))
    assert_true(listed[1] == _listed(host(stranger(1)), "a2", HostStatus.Active()))


def test_a_page_failure_in_list_is_an_error() raises:
    """A list whose walk fails on a page is an error and not a shorter list,
    with the words of the failure, and the provider's count does not change; and
    so is a list that fails outright."""
    var r = rig(live(5))
    _ = _launch(r, "a1")
    _ = _launch(r, "a2")
    r.account.fake.paginate(1)
    r.account.fake.fail_page(2)
    var paged = _list_error(r)
    assert_true(Bool(paged))
    assert_true(paged.value() == ProviderError("the answer is not complete"))
    assert_equal(len(r.provider.list()), 2)
    r.account.fake.fail_next(Action.DescribeInstances(), ApiError.Transport("reset"))
    var failed = _list_error(r)
    assert_true(Bool(failed))
    assert_true(failed.value() == ProviderError("cannot talk to the cloud: reset"))
    assert_equal(r.provider.capacity().supplied, UInt32(2))


def test_a_list_that_lags_a_launch_does_not_drop_it() raises:
    """A list which does not show a machine this provider launched yet (a read
    right after a write can lag it) does not drop it from the count; a list
    which shows it is believed from then on; a list that no longer shows it
    drops it. It catches a count that falls when a read lags, which would let
    the cap be passed."""
    var r = rig(live(2))
    var held = _launch(r, "a1")
    var shown = r.account.fake.instances()[0].copy()
    r.account.fake.remove_instance(shown.id)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity(), _capacity(1, 1))
    r.account.fake.add_instance(shown.copy())
    assert_equal(len(r.provider.list()), 1)
    r.account.fake.remove_instance(shown.id)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    assert_true(held.id == shown.id.host_ref())


def test_a_list_replaces_what_the_provider_held() raises:
    """A list believes the instances it shows over what the provider held: a
    machine listed terminated is not supplied or counted, and one of ours listed
    again as a suspect (retagged) is counted once, as a suspect."""
    var r = rig(live(3))
    var held = _launch(r, "a1")
    var machine = r.account.fake.instances()[0].copy()
    r.account.fake.set_state(machine.id, InstanceState.Terminated)
    _ = r.provider.list()
    assert_equal(r.provider.capacity(), _capacity(0, 3))

    var second = _launch(r, "a2")
    assert_equal(r.provider.capacity().supplied, UInt32(1))
    var twin = r.account.fake.instances()[1].copy()
    r.account.fake.remove_instance(twin.id)
    twin.tags = _only_scheduler_tag()
    r.account.fake.add_instance(twin^)
    assert_equal(len(r.provider.list()), 0)
    assert_equal(r.provider.capacity(), _capacity(0, 2))
    assert_true(held.id != second.id)


def test_a_list_ignores_instances_the_cloud_returns_that_are_not_ours() raises:
    """An account which answers instances whatever tags were asked for does not
    make a stranger's instance ours: the list holds only ours, and the
    acquire that was launched is still answered."""
    var r = rig(live(2))
    _ = _launch(r, "a1")
    r.account.ignore_tag_filters()
    r.account.fake.add_instance(row(stranger(1), InstanceState.Running, List[Tag]()))
    r.account.fake.add_instance(row(stranger(2), InstanceState.Running, marks("sched-two", "a9")))
    var listed = r.provider.list()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].acquire, "a1")
    assert_equal(r.provider.capacity().can_add.value(), UInt32(1))
    assert_true(r.provider.acquire(ask("a1")).is_accepted())


# --- observe -----------------------------------------------------------------


def test_observe_maps_instance_states() raises:
    """Every state an instance can be in reads as its status: pending as
    booting, running as active, shutting-down and stopping as terminating,
    terminated and stopped as terminated, each present; and a machine the
    account does not know is absent and gone."""
    var r = rig(live(1))
    var held = _launch(r, "a1")
    var machine = id(held.id.as_str())
    var states = List[InstanceState]()
    states.append(InstanceState.Pending)
    states.append(InstanceState.Running)
    states.append(InstanceState.ShuttingDown)
    states.append(InstanceState.Terminated)
    states.append(InstanceState.Stopping)
    states.append(InstanceState.Stopped)
    var statuses = List[HostStatus]()
    statuses.append(HostStatus.Booting())
    statuses.append(HostStatus.Active())
    statuses.append(HostStatus.Terminating())
    statuses.append(HostStatus.Terminated())
    statuses.append(HostStatus.Terminating())
    statuses.append(HostStatus.Terminated())
    for i in range(len(states)):
        r.account.fake.set_state(machine, states[i])
        assert_equal(r.provider.observe(held.id), Observed.Present(statuses[i].copy()), states[i].name())
    r.account.fake.remove_instance(machine)
    assert_equal(r.provider.observe(held.id), Observed.Absent())
    assert_true(r.provider.is_gone(held.id))


def test_a_read_that_fails_is_unknown_never_absent() raises:
    """A read which fails in any way but a not-found answer is Unknown, never
    absent: a throttle, a denial, a timeout, a transport error and an
    incomplete answer; and text which is no instance id is Unknown with nothing
    asked of the account."""
    var r = rig(live(1))
    var kept = host(stranger(1))
    r.account.fake.add_instance(row(stranger(1), InstanceState.Running, List[Tag]()))
    var errors = List[ApiError]()
    errors.append(ApiError.answered("RequestLimitExceeded"))
    errors.append(ApiError.answered("UnauthorizedOperation"))
    errors.append(ApiError.Timeout())
    errors.append(ApiError.Transport("reset"))
    errors.append(ApiError.Incomplete())
    for error in errors:
        r.account.fake.fail_next(Action.DescribeInstances(), error.copy())
        assert_equal(r.provider.observe(kept), Observed.Unknown(), String(error))
        assert_false(r.provider.is_gone(kept))
    var reads = len(r.account.fake.actions())
    assert_equal(r.provider.observe(HostRef("not an id")), Observed.Unknown())
    assert_equal(len(r.account.fake.actions()), reads)


def test_a_read_by_id_updates_what_the_provider_holds() raises:
    """A read tells the records: a terminated machine is present and
    terminated and no longer supplied; one the account says is gone is
    forgotten, so a hello by its name is matched to nothing; and an instance
    with some of our marks, once listed, has the state a read finds it in counted
    (a terminated one no longer counts toward the cap)."""
    var r = rig(live(3))
    var held = _launch(r, "a1")
    var machine = id(held.id.as_str())
    var hello = Hello(name=held.name.value(), instance_id=Optional[String](held.id.as_str()), identity=None)
    r.account.fake.set_state(machine, InstanceState.Terminated)
    assert_equal(r.provider.observe(held.id), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity().supplied, UInt32(0))
    var found = r.provider.verify_instance(hello.copy())
    assert_true(Bool(found) and found.value() == held.id)
    r.account.fake.remove_instance(machine)
    assert_equal(r.provider.observe(held.id), Observed.Absent())
    assert_false(Bool(r.provider.verify_instance(hello^)))

    var suspect = stranger(4)
    r.account.fake.add_instance(row(suspect, InstanceState.Running, _only_scheduler_tag()))
    _ = r.provider.list()
    assert_equal(r.provider.capacity().can_add.value(), UInt32(2))
    r.account.fake.set_state(id(suspect), InstanceState.Terminated)
    assert_equal(r.provider.observe(host(suspect)), Observed.Present(HostStatus.Terminated()))
    assert_equal(r.provider.capacity().can_add.value(), UInt32(3))


def main() raises:
    test_release_reports_what_it_read_back()
    test_a_release_is_gone_only_on_a_not_found_answer()
    test_a_release_that_gets_no_answer_is_unknown_and_keeps_the_machine()
    test_a_release_of_what_is_not_ours_sends_no_terminate()
    test_a_list_holds_the_machines_this_scheduler_launched()
    test_a_page_failure_in_list_is_an_error()
    test_a_list_that_lags_a_launch_does_not_drop_it()
    test_a_list_replaces_what_the_provider_held()
    test_a_list_ignores_instances_the_cloud_returns_that_are_not_ours()
    test_observe_maps_instance_states()
    test_a_read_that_fails_is_unknown_never_absent()
    test_a_read_by_id_updates_what_the_provider_holds()
    print("test_lifecycle: PASS")
