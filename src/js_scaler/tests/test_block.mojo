# =============================================================================
# test_block.mojo: a machine in a reserved block of time
# (`Held.ends_unix_seconds`): until the block ends it is neither released as
# idle nor retired at `max_age`, and when it ends the machine's going is
# expected and counts as no loss.
#
# The port of crates/js-scaler/tests/block.rs: all eleven tests. Each test
# drives the pure `step` on a time it names; none reads a clock.
#
# Catches: an idle release or a retire of a machine that is paid for to the end
# of its block, a block's planned end counted as a preemption or a failed boot,
# a block's running time that holds back the release of a machine that came up
# wrong, and an end that wraps instead of saturating.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Extra, Held, HostRef, HostStatus
from js_scaler import (
    AcquirePlan,
    AcquireResult,
    Action,
    Millis,
    Phase,
    Records,
    Settings,
    State,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import HOUR, MINUTE, SECOND, START, at, host, request, settings
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import (
    Booted,
    Registered,
    Rig,
    accepted,
    acquires,
    booting,
    count,
    kind_text,
    listed,
    shape,
    with_shape,
)


def _secs(millis: UInt64) -> UInt64:
    """The seconds since the Unix epoch of the instant `millis` after the
    start."""
    return (START + millis) // SECOND


def _in_block(plan: AcquirePlan, status: HostStatus, end: UInt64) -> Held:
    """The listing of `plan`'s machine `i-1` in `status`, in a block that ends
    `end` milliseconds after the start."""
    var held = listed(plan, "i-1", status)
    held.ends_unix_seconds = Optional[UInt64](_secs(end))
    return held^


def _held_of(var one: Held) -> Optional[List[Held]]:
    var all = List[Held]()
    all.append(one^)
    return Optional[List[Held]](all^)


def _boot_in_block(mut rig: Rig, end: UInt64) raises -> AcquirePlan:
    """Launches on `rig` a machine `i-1` that is accepted at one second in a
    block that ends `end` milliseconds after the start, and is still Booting;
    returns the plan."""
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    var actions = rig.tick(at(0))
    var plan = acquires(actions)[0].copy()
    rig.input.acquired.append(
        AcquireResult(
            acquire=plan.acquire.copy(),
            attempt=plan.attempt,
            answer=Acquired.Accepted(
                _in_block(plan, HostStatus.Booting(), end), List[Extra]()
            ),
        )
    )
    rig.input.pools[0].held = _held_of(_in_block(plan, HostStatus.Booting(), end))
    rig.input.waiting = List[Waiting]()
    _ = rig.tick(at(SECOND))
    return plan^


def _booting_in_block(var settings: Settings, end: UInt64) raises -> Booted:
    """A rig whose machine `i-1` was accepted at one second in a block that ends
    `end` milliseconds after the start, and is still Booting."""
    var rig = Rig(settings^)
    var plan = _boot_in_block(rig, end)
    return Booted(rig^, plan^, SECOND)


def _registered_in_block(var settings: Settings, end: UInt64) raises -> Registered:
    """A rig as `_booting_in_block` leaves it, then the agent's hello at two
    seconds: the machine is Registered and quiet, and the list shows it
    active."""
    var rig = Rig(settings^)
    var plan = _boot_in_block(rig, end)
    var pool = rig.input.pools[0].settings.pool.copy()
    rig.input.hosts = List[HostFacts]()
    rig.input.hosts.append(host(plan.name, pool))
    rig.input.pools[0].held = _held_of(_in_block(plan, HostStatus.Active(), end))
    _ = rig.tick(at(2 * SECOND))
    return Registered(rig^, plan^)


def _failures(rig: Rig) -> UInt32:
    """The count of the pool's failure brake, zero when it has none."""
    var brake = rig.state.records.brake.get("gpu")
    if brake:
        return brake.value().failures
    return 0


def _ends_at(rig: Rig, want: Optional[Millis]) -> Bool:
    var got = rig.record(0).ends_at
    if not got or not want:
        return not got and not want
    return got.value() == want.value()


# (ported)
def test_the_end_of_the_block_is_taken_from_the_acceptance_and_from_each_listing() raises:
    var made = _booting_in_block(settings("gpu"), HOUR)
    assert_true(_ends_at(made.rig, Optional[Millis](at(HOUR))))
    made.rig.input.pools[0].held = _held_of(_in_block(made.plan, HostStatus.Active(), 2 * HOUR))
    _ = made.rig.tick(at(2 * SECOND))
    assert_true(_ends_at(made.rig, Optional[Millis](at(2 * HOUR))))


# (ported)
def test_a_machine_in_no_block_has_no_end_and_a_huge_end_saturates() raises:
    var made = booting(settings("gpu"), "i-1")
    assert_true(_ends_at(made.rig, Optional[Millis]()))
    var far = listed(made.plan, "i-1", HostStatus.Active())
    far.ends_unix_seconds = Optional[UInt64](UInt64.MAX)
    made.rig.input.pools[0].held = _held_of(far^)
    _ = made.rig.tick(at(2 * SECOND))
    assert_true(_ends_at(made.rig, Optional[Millis](Millis.new(UInt64.MAX))))


# (ported)
def test_an_idle_host_in_a_block_is_kept_until_the_block_ends() raises:
    var made = _registered_in_block(settings("gpu"), HOUR)
    assert_equal(len(made.rig.tick(at(2 * SECOND + 10 * MINUTE))), 0)
    assert_equal(len(made.rig.tick(at(30 * MINUTE))), 0)
    assert_equal(len(made.rig.tick(at(HOUR - 1))), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    var actions = made.rig.tick(at(HOUR))
    assert_equal(kind_text(actions), "Save,Drain")
    assert_true(actions[1] == Action.Drain(made.plan.name))
    assert_equal(made.rig.phase(0), Phase.Draining)


# (ported)
def test_an_idle_host_in_no_block_is_drained_at_idle() raises:
    var made = booting(settings("gpu"), "i-1")
    var pool = made.rig.input.pools[0].settings.pool.copy()
    made.rig.input.hosts = List[HostFacts]()
    made.rig.input.hosts.append(host(made.plan.name, pool))
    _ = made.rig.tick(at(2 * SECOND))
    var actions = made.rig.tick(at(2 * SECOND + 10 * MINUTE))
    assert_equal(kind_text(actions), "Save,Drain")


# (ported)
def test_a_host_in_a_block_is_not_retired_at_max_age_before_the_block_ends() raises:
    var bounded = settings("gpu")
    bounded.max_age = Optional[UInt64](60 * 60000000000)
    var made = _registered_in_block(bounded^, 2 * HOUR)
    made.rig.input.hosts[0].busy = True
    assert_equal(len(made.rig.tick(at(HOUR))), 0)
    assert_equal(len(made.rig.tick(at(2 * HOUR - 1))), 0)
    var actions = made.rig.tick(at(2 * HOUR))
    assert_true(actions[1] == Action.Retire(made.plan.name))
    assert_equal(made.rig.phase(0), Phase.Draining)


# (ported)
def test_a_condemned_host_in_a_block_is_still_released() raises:
    var made = _booting_in_block(settings("gpu"), HOUR)
    var small = host(made.plan.name, "gpu")
    var changed = shape(small)
    changed.cpu_millis = 1000
    with_shape(small, changed^)
    made.rig.input.hosts = List[HostFacts]()
    made.rig.input.hosts.append(small^)
    made.rig.input.pools[0].held = _held_of(_in_block(made.plan, HostStatus.Active(), HOUR))
    var actions = made.rig.tick(at(2 * SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_true(made.rig.record(0).condemned)


# (ported)
def test_a_block_host_listed_preempted_at_its_end_is_released_without_a_strike() raises:
    var made = _registered_in_block(settings("gpu"), HOUR)
    made.rig.input.pools[0].held = _held_of(_in_block(made.plan, HostStatus.Preempted(), HOUR))
    var actions = made.rig.tick(at(HOUR))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(made.rig), 0)
    assert_equal(len(made.rig.state.records.cooldowns), 0)
    assert_equal(len(made.rig.state.blocked), 0)

    var early = _registered_in_block(settings("gpu"), HOUR)
    early.rig.input.pools[0].held = _held_of(_in_block(early.plan, HostStatus.Preempted(), HOUR))
    var actions2 = early.rig.tick(at(HOUR - 1))
    assert_equal(kind_text(actions2), "Save,Release")
    assert_equal(_failures(early.rig), 1)
    assert_equal(len(early.rig.state.records.cooldowns), 0)


# (ported)
def test_a_booting_block_host_listed_terminated_at_its_end_starts_no_cooldown() raises:
    var made = _booting_in_block(settings("gpu"), 10 * SECOND)
    made.rig.input.pools[0].held = _held_of(_in_block(made.plan, HostStatus.Terminated(), 10 * SECOND))
    var actions = made.rig.tick(at(10 * SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(made.rig), 0)
    assert_equal(len(made.rig.state.records.cooldowns), 0)

    var early = _booting_in_block(settings("gpu"), 10 * SECOND)
    early.rig.input.pools[0].held = _held_of(_in_block(early.plan, HostStatus.Terminated(), 10 * SECOND))
    _ = early.rig.tick(at(10 * SECOND - 1))
    assert_equal(early.rig.phase(0), Phase.Releasing)
    assert_equal(len(early.rig.state.records.cooldowns), 1)


# (ported)
def test_a_reclaim_notice_for_a_block_host_at_its_end_is_not_a_loss() raises:
    var made = _registered_in_block(settings("gpu"), HOUR)
    made.rig.input.reclaimed = List[String]()
    made.rig.input.reclaimed.append("i-1")
    var actions = made.rig.tick(at(HOUR))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(_failures(made.rig), 0)

    var early = _registered_in_block(settings("gpu"), HOUR)
    early.rig.input.reclaimed = List[String]()
    early.rig.input.reclaimed.append("i-1")
    _ = early.rig.tick(at(HOUR - 1))
    assert_equal(_failures(early.rig), 1)


# (ported)
def test_the_end_is_not_stored_and_the_next_list_restores_it_after_a_restart() raises:
    var made = _registered_in_block(settings("gpu"), HOUR)
    var text = encode_records(made.rig.state.records)
    assert_false(text.find("ends_at").or_else(-1) >= 0, text)

    var fresh = Rig(settings("gpu"))
    fresh.input = made.rig.input.copy()
    fresh.state = State.new(decode_records(text))
    assert_true(_ends_at(fresh, Optional[Millis]()))
    assert_equal(count(fresh.tick(at(30 * MINUTE)), "Drain"), 0)
    assert_true(_ends_at(fresh, Optional[Millis](at(HOUR))))
    assert_equal(len(fresh.tick(at(HOUR - 1))), 0)
    assert_equal(kind_text(fresh.tick(at(HOUR))), "Save,Drain")


# (ported)
def test_an_adopted_orphan_takes_the_end_of_its_block_from_the_list() raises:
    var rig = Rig(settings("gpu"))
    rig.input.pools[0].held = _held_of(
        Held(
            id=HostRef("i-9"),
            acquire="stray-acquire",
            name=Optional[String]("js-stray"),
            offer="a10",
            zone=Optional[String](),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](_secs(HOUR)),
        )
    )
    _ = rig.tick(at(SECOND))
    assert_equal(rig.phase(0), Phase.Orphan)
    assert_true(_ends_at(rig, Optional[Millis](at(HOUR))))


def main() raises:
    test_the_end_of_the_block_is_taken_from_the_acceptance_and_from_each_listing()
    test_a_machine_in_no_block_has_no_end_and_a_huge_end_saturates()
    test_an_idle_host_in_a_block_is_kept_until_the_block_ends()
    test_an_idle_host_in_no_block_is_drained_at_idle()
    test_a_host_in_a_block_is_not_retired_at_max_age_before_the_block_ends()
    test_a_condemned_host_in_a_block_is_still_released()
    test_a_block_host_listed_preempted_at_its_end_is_released_without_a_strike()
    test_a_booting_block_host_listed_terminated_at_its_end_starts_no_cooldown()
    test_a_reclaim_notice_for_a_block_host_at_its_end_is_not_a_loss()
    test_the_end_is_not_stored_and_the_next_list_restores_it_after_a_restart()
    test_an_adopted_orphan_takes_the_end_of_its_block_from_the_list()
    print("test_block: PASS")
