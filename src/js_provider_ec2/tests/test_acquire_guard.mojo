# =============================================================================
# test_acquire_guard.mojo: the launch guard of an acquire: one launch per
# acquire id, the hold on a launch that got no answer, the cap on machines, the
# instances that are half marked, a failed read, extras a launch names, and the
# answers a refused launch makes.
#
# The port of acquire_is_idempotent_on_the_acquire_id,
# throttle_is_unknown_and_never_a_second_launch, the_cap_counts_launched_and_
# unanswered_machines, an_unresolved_launch_and_the_machine_it_made_count_once,
# a_half_marked_instance_blocks_its_acquire_and_counts_toward_the_cap,
# a_failed_read_before_the_launch_is_unknown_and_sends_no_launch,
# a_terminated_instance_of_the_acquire_is_not_its_machine,
# a_launch_that_answers_no_instance_is_unknown_and_found_again and
# a_launch_that_started_extra_instances_releases_them
# (crates/js-provider-ec2/tests/offline/acquire.rs) and of
# a_refused_launch_frees_the_room_and_an_unknown_one_keeps_it
# (offline/refusal.rs). The checks that refuse an acquire before the guard are
# test_acquire.mojo.
#
# The rig is js_provider_ec2.rig, whose API test_acquire.mojo lists. The time of
# a hold is the rig's ManualClock, moved by `advance_ns`; `Acquired.Deferred`
# counts milliseconds, so the ten-minute hold is HOLD_MS.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    Acquired,
    Capacity,
    Extra,
    Held,
    HostStatus,
    Observed,
    Reason,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
)

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.launch import ClientToken, InstanceId, InstanceState
from js_provider_ec2.rig import (
    HOLD_MS,
    SCHEDULER,
    Account,
    Rig,
    ask,
    host,
    id,
    live,
    marks,
    ours,
    rig,
    rig_over,
    row,
    stranger,
    tag,
)

comptime _SECOND_NS: UInt64 = 1_000_000_000


def _refused(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _accepted(answer: Acquired) raises -> Held:
    if not answer.is_accepted():
        raise Error("not accepted: " + String(answer))
    return answer.held.value().copy()


def _at_max(held: Int, max_machines: Int) -> Acquired:
    return _refused(RefusalCode.Denied, Reason.AtMaxMachines(held, max_machines))


def _runs(account: Account) -> Int:
    """How many times the account was asked to launch."""
    var count = 0
    for action in account.fake.actions():
        if action == Action.RunInstances():
            count += 1
    return count


def _unresolved(r: Rig) -> List[String]:
    var out = List[String]()
    for acquire in r.provider.unresolved():
        out.append(acquire.as_str())
    return out^


def _capacity(supplied: UInt32, can_add: UInt32) -> Capacity:
    return Capacity(supplied=supplied, can_add=Optional[UInt32](can_add))


def test_acquire_is_idempotent_on_the_acquire_id() raises:
    """Two acquires with one id answer the same machine and the account
    launches once, with one client token derived from the scheduler and the
    acquire; and when the account's window for the token has passed, a provider
    that remembers nothing finds the machine again by its tags and launches
    nothing. It catches a retry that launches a second machine."""
    var first_rig = rig(live(2))
    var request = ask("a1")
    var first = _accepted(first_rig.provider.acquire(request))
    var second = _accepted(first_rig.provider.acquire(request))
    assert_true(first.id == second.id)
    assert_equal(first.name.value(), request.name.as_str())
    assert_equal(second.name.value(), first.name.value())
    assert_equal(first_rig.account.fake.launched(), 1)
    var sent = first_rig.account.fake.run_requests()
    assert_equal(len(sent), 1)
    assert_true(sent[0].client_token == ClientToken.derive(request.acquire, SchedulerId.new(SCHEDULER)))

    first_rig.account.fake.forget_client_tokens()
    var restarted = rig_over(first_rig.account.copy(), live(2))
    var third = _accepted(restarted.provider.acquire(request))
    assert_true(third.id == first.id)
    assert_equal(third.acquire, "a1")
    assert_equal(first_rig.account.fake.launched(), 1)
    assert_equal(_runs(first_rig.account), 1)


def test_throttle_is_unknown_and_never_a_second_launch() raises:
    """A launch that is throttled answers Unknown, sends no second launch while
    the hold lasts (a retry is deferred by the time that is left of it), lists
    the acquire as unresolved; and a throttle after the launch landed is settled
    by the next try finding the machine, so the account launched once. It
    catches a throttle read as a refusal, which would let a retry launch
    twice."""
    var r = rig(live(2))
    var throttle = ApiError.answered("RequestLimitExceeded")
    r.account.fake.fail_next(Action.RunInstances(), throttle.copy())
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.account.fake.launched(), 0)
    var waiting = _unresolved(r)
    assert_equal(len(waiting), 1)
    assert_equal(waiting[0], "a1")
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Deferred(HOLD_MS))
    r.clock.advance_ns(100 * _SECOND_NS)
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Deferred(HOLD_MS - 100_000))
    assert_equal(_runs(r.account), 1)  # The retries sent no launch.

    r.account.fake.lose_after_next(Action.RunInstances(), throttle^)
    assert_equal(r.provider.acquire(ask("a2")), Acquired.Unknown())
    assert_equal(r.account.fake.launched(), 1)
    var landed = _accepted(r.provider.acquire(ask("a2")))
    assert_equal(landed.id.as_str(), r.account.fake.instances()[0].id.as_str())
    assert_equal(r.account.fake.launched(), 1)
    var still = _unresolved(r)
    assert_equal(len(still), 1)
    assert_equal(still[0], "a1")


def test_a_refused_launch_frees_the_room_and_an_unknown_one_keeps_it() raises:
    """A launch the account refuses with a code of the table is refused with
    the table's constant and the code as the reason, launches nothing, leaves
    the acquire resolved and the room free; a missing credential is denied; a
    code the table does not list, a throttle and a timeout are Unknown and leave
    the acquire unresolved and the room taken. It catches a refusal that holds
    a room, or an unknown that frees it."""
    var codes: List[String] = [
        "InsufficientInstanceCapacity",
        "InstanceLimitExceeded",
        "InvalidParameterValue",
        "UnauthorizedOperation",
    ]
    var constants: List[RefusalCode] = [
        RefusalCode.Capacity,
        RefusalCode.Quota,
        RefusalCode.Shape,
        RefusalCode.Denied,
    ]
    for i in range(len(codes)):
        var r = rig(live(1))
        r.account.fake.fail_next(Action.RunInstances(), ApiError.answered(codes[i]))
        assert_equal(r.provider.acquire(ask("a1")), _refused(constants[i], Reason.Api(codes[i])))
        assert_equal(r.account.fake.launched(), 0)
        assert_equal(len(_unresolved(r)), 0)
        assert_equal(r.provider.capacity().can_add.value(), UInt32(1))
    var credential = rig(live(1))
    credential.account.fake.fail_next(Action.RunInstances(), ApiError.NoCredential())
    assert_equal(
        credential.provider.acquire(ask("a1")),
        _refused(RefusalCode.Denied, Reason.Api("NoCredential")),
    )
    var errors = List[ApiError]()
    errors.append(ApiError.answered("SomethingNew"))
    errors.append(ApiError.answered("ServiceUnavailable"))
    errors.append(ApiError.Timeout())
    for error in errors:
        var r = rig(live(1))
        r.account.fake.fail_next(Action.RunInstances(), error.copy())
        assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
        var waiting = _unresolved(r)
        assert_equal(len(waiting), 1)
        assert_equal(waiting[0], "a1")
        assert_equal(r.provider.capacity().can_add.value(), UInt32(0))


def test_the_cap_counts_launched_and_unanswered_machines() raises:
    """When the cap is reached the acquire is denied with the count and the
    cap and nothing is launched; a launch with no answer counts toward the cap
    while it is unresolved; the cap is the number of machines, not of
    acquires."""
    var r = rig(live(1))
    assert_true(r.provider.acquire(ask("a1")).is_accepted())
    assert_equal(r.provider.acquire(ask("a2")), _at_max(1, 1))
    assert_equal(r.account.fake.launched(), 1)

    var lost = rig(live(1))
    lost.account.fake.fail_next(Action.RunInstances(), ApiError.Timeout())
    assert_equal(lost.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(lost.provider.acquire(ask("a2")), _at_max(1, 1))
    assert_equal(_runs(lost.account), 1)


def test_an_unresolved_launch_and_the_machine_it_made_count_once() raises:
    """A launch whose answer was lost after it landed counts toward the cap
    once: while it is unresolved and no list shows its machine the launch is
    counted; once a list shows the machine, the machine is counted and the
    unresolved launch of the same acquire is not counted again. It catches a
    count that adds the unresolved launch beside the machine it made, which
    would refuse an acquire the cap still has room for."""
    var r = rig(live(2))
    r.account.fake.lose_after_next(Action.RunInstances(), ApiError.Timeout())
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.account.fake.launched(), 1)
    assert_equal(r.provider.capacity().can_add.value(), UInt32(1))
    var listed = r.provider.list()
    assert_equal(len(listed), 1)
    assert_equal(listed[0].acquire, "a1")
    assert_equal(r.provider.capacity(), _capacity(1, 1))
    assert_true(r.provider.acquire(ask("a2")).is_accepted())
    assert_equal(r.account.fake.launched(), 2)


def test_a_half_marked_instance_blocks_its_acquire_and_counts_toward_the_cap() raises:
    """An instance of the acquire that carries some of this scheduler's marks,
    not all (the right tags and another name), denies the acquire as half
    marked with nothing launched; and the provider counts such an instance, once
    a list has shown it, toward the cap for every other acquire."""
    var r = rig(live(1))
    var tags = marks(SCHEDULER, "a1")
    tags[2] = tag("Name", "renamed")
    r.account.fake.add_instance(row(stranger(8), InstanceState.Running, tags^))
    assert_equal(
        r.provider.acquire(ask("a1")),
        _refused(RefusalCode.Denied, Reason.HalfMarked(1)),
    )
    assert_equal(r.account.fake.launched(), 0)
    assert_equal(r.provider.capacity().can_add.value(), UInt32(0))
    assert_equal(r.provider.acquire(ask("a2")), _at_max(1, 1))


def test_a_failed_read_before_the_launch_is_unknown_and_sends_no_launch() raises:
    """When the instances of the acquire cannot be read the acquire answers
    Unknown and no launch is sent, and the acquire is not left unresolved:
    nothing was sent that could have landed."""
    var r = rig(live(1))
    r.account.fake.fail_next(Action.DescribeInstances(), ApiError.Transport("reset"))
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    var actions = r.account.fake.actions()
    assert_equal(len(actions), 1)
    assert_true(actions[0] == Action.DescribeInstances())
    assert_equal(len(_unresolved(r)), 0)
    assert_true(r.provider.acquire(ask("a1")).is_accepted())


def test_a_terminated_instance_of_the_acquire_is_not_its_machine() raises:
    """A terminated instance of the acquire is not its machine: the acquire
    launches a new one."""
    var r = rig(live(2))
    var old = stranger(7)
    r.account.fake.add_instance(ours(old, InstanceState.Terminated, "a1"))
    var held = _accepted(r.provider.acquire(ask("a1")))
    assert_true(held.id != host(old))
    assert_equal(r.account.fake.launched(), 1)


def test_a_launch_that_answers_no_instance_is_unknown_and_found_again() raises:
    """A launch that took effect and answered that it started nothing is
    Unknown and unresolved, and the next try finds the machine it started and
    launches nothing."""
    var r = rig(live(1))
    r.account.answer_no_instance()
    assert_equal(r.provider.acquire(ask("a1")), Acquired.Unknown())
    assert_equal(r.account.fake.launched(), 1)
    var waiting = _unresolved(r)
    assert_equal(len(waiting), 1)
    assert_equal(waiting[0], "a1")
    var held = _accepted(r.provider.acquire(ask("a1")))
    assert_true(held.id == r.account.fake.instances()[0].id.host_ref())
    assert_equal(len(_unresolved(r)), 0)
    assert_equal(r.account.fake.launched(), 1)


def test_a_launch_that_started_extra_instances_releases_them() raises:
    """When a launch names more instances than the one asked for, the extras
    are released at once and reported with what the release read back; an extra
    the account does not know is reported as Unknown and not as gone (a read
    right after a launch can lag); all of them count toward the cap and the
    supply as they are. It catches an extra that is left running, or reported
    gone."""
    var account = Account.new()
    var extra = stranger(5)
    var lagging = stranger(6)
    account.fake.add_instance(ours(extra, InstanceState.Pending, "extra"))
    var named = List[InstanceId]()
    named.append(id(extra))
    named.append(id(lagging))
    account.name_also(named^)
    var r = rig_over(account^, live(5))
    var answer = r.provider.acquire(ask("a1"))
    assert_true(answer.is_accepted(), String(answer))
    assert_equal(len(answer.extras), 2)
    assert_true(
        answer.extras[0] == Extra(host(extra), Released.Terminating(HostStatus.Terminating()))
    )
    assert_true(answer.extras[1] == Extra(host(lagging), Released.Unknown()))
    assert_equal(r.account.fake.terminates(), 1)
    assert_true(answer.held.value().status == HostStatus.Booting())
    assert_equal(r.provider.capacity(), _capacity(2, 2))
    assert_equal(r.provider.observe(host(extra)), Observed.Present(HostStatus.Terminating()))


def main() raises:
    test_acquire_is_idempotent_on_the_acquire_id()
    test_throttle_is_unknown_and_never_a_second_launch()
    test_a_refused_launch_frees_the_room_and_an_unknown_one_keeps_it()
    test_the_cap_counts_launched_and_unanswered_machines()
    test_an_unresolved_launch_and_the_machine_it_made_count_once()
    test_a_half_marked_instance_blocks_its_acquire_and_counts_toward_the_cap()
    test_a_failed_read_before_the_launch_is_unknown_and_sends_no_launch()
    test_a_terminated_instance_of_the_acquire_is_not_its_machine()
    test_a_launch_that_answers_no_instance_is_unknown_and_found_again()
    test_a_launch_that_started_extra_instances_releases_them()
    print("test_acquire_guard: PASS")
