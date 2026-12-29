# =============================================================================
# test_recovery_lists.mojo: a machine the records do not know or know as failed,
# seen in the provider's list, and a restart between a record and its call.
#
# The port of six tests of crates/js-scaler/tests/recovery.rs: the lists and the
# restarts of a failed or a just launched record.
#
# Catches: a machine launched twice across a restart, a machine never listed that
# is never failed or is uncounted early, a failed machine listed late that is not
# released and uncounted before it is gone, an unknown machine released instead
# of reported, and an orphan that is made gone by a list that stops showing it.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Held, HostRef, HostStatus, Released
from js_scaler import (
    AcquirePlan,
    Action,
    Blocked,
    Phase,
    ReleaseResult,
    Settings,
    State,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import MINUTE, SECOND, at, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, accepted, acquires, count, kind_text, listed


def one_machine(var limits: Settings) -> Settings:
    limits.max_instances = 1
    return limits^


def launched(var limits: Settings, mut plans: List[AcquirePlan]) raises -> Rig:
    var rig = Rig(limits^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    plans.append(acquires(rig.tick(at(0)))[0].copy())
    return rig^


def held_of(var one: Held) -> Optional[List[Held]]:
    var all = List[Held]()
    all.append(one^)
    return Optional[List[Held]](all^)


def stray(id: String, acquire: String, status: HostStatus) -> Held:
    return Held(
        id=HostRef(id),
        acquire=acquire,
        name=Optional[String](String("stray-", id)),
        offer=String("a10"),
        zone=Optional[String]("z1"),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


# (ported)
def test_a_restart_between_the_record_and_the_call_launches_nothing_twice() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    var text = encode_records(rig.state.records)
    var fresh = Rig(settings("gpu"))
    fresh.input = rig.input.copy()
    fresh.state = State.new(decode_records(text))
    assert_equal(len(fresh.tick(at(5 * SECOND))), 0)

    fresh.input.pools[0].held = held_of(listed(plans[0], "i-1", HostStatus.Booting()))
    assert_equal(kind_text(fresh.tick(at(10 * SECOND))), "Save")
    assert_equal(fresh.phase(0), Phase.Booting)
    assert_equal(fresh.record(0).cloud_id.value(), "i-1")


# (ported)
def test_a_machine_never_listed_fails_after_the_hold_and_counts_until_two_clean_lists() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(one_machine(settings("gpu")), plans)
    assert_equal(len(rig.tick(at(30 * MINUTE - 1))), 0)
    assert_equal(rig.phase(0), Phase.Launching)

    assert_equal(kind_text(rig.tick(at(30 * MINUTE))), "Save,ForgetNetwork")
    assert_equal(rig.phase(0), Phase.Failed)
    assert_equal(Int(rig.record(0).clean_lists), 1)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxInstances)

    assert_equal(len(rig.tick(at(60 * MINUTE - 1))), 0)
    assert_equal(Int(rig.record(0).clean_lists), 1)

    assert_equal(kind_text(rig.tick(at(60 * MINUTE))), "Save,Acquire")
    assert_equal(Int(rig.record(0).clean_lists), 2)
    assert_equal(len(rig.state.records.instances), 2)
    assert_equal(len(rig.tick(at(61 * MINUTE))), 0)


# (ported)
def test_a_machine_listed_after_failing_is_released_and_stays_counted() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(one_machine(settings("gpu")), plans)
    _ = rig.tick(at(30 * MINUTE))
    assert_equal(rig.phase(0), Phase.Failed)

    rig.input.pools[0].held = held_of(listed(plans[0], "i-late", HostStatus.Active()))
    var actions = rig.tick(at(31 * MINUTE))
    assert_equal(kind_text(actions), "Save,Release")
    assert_true(actions[1] == Action.Release(plans[0].name.copy(), HostRef("i-late")))
    assert_equal(rig.phase(0), Phase.Releasing)

    rig.input.pools[0].held = Optional[List[Held]](List[Held]())
    assert_equal(count(rig.tick(at(32 * MINUTE)), "Acquire"), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxInstances)

    rig.input.released.append(ReleaseResult(host=plans[0].name.copy(), answer=Released.Gone()))
    var gone = rig.tick(at(33 * MINUTE))
    assert_equal(count(gone, "RemoveHost"), 1)
    assert_equal(count(gone, "Acquire"), 1)


# (ported)
def test_unknown_machines_are_adopted_as_orphans_and_never_released() raises:
    var rig = Rig(settings("gpu"))
    var all = List[Held]()
    all.append(stray("i-a", "", HostStatus.Active()))
    all.append(stray("i-b", "old-acquire-1", HostStatus.Unhealthy()))
    all.append(stray("i-dead", "", HostStatus.Terminated()))
    rig.input.pools[0].held = Optional[List[Held]](all^)
    assert_equal(kind_text(rig.tick(at(0))), "Save")
    assert_equal(len(rig.state.records.instances), 2)
    assert_equal(rig.phase(0), Phase.Orphan)
    assert_true(not rig.record(0).acquire)
    assert_equal(rig.record(0).price_cents_per_hour, 60)
    assert_equal(rig.record(0).cloud_id.value(), "i-a")
    assert_equal(rig.record(1).acquire.value().as_str(), "old-acquire-1")

    var steps: List[UInt64] = [5, 10, 15]
    for each in steps:
        assert_equal(len(rig.tick(at(each * SECOND))), 0)

    rig.input.pools[0].held = held_of(stray("i-b", "old-acquire-1", HostStatus.Terminated()))
    var actions = rig.tick(at(20 * SECOND))
    assert_equal(kind_text(actions), "Save")
    assert_equal(rig.phase(0), Phase.Orphan)
    assert_equal(Int(rig.record(0).clean_lists), 1)
    assert_true(rig.record(0).counts())
    assert_equal(rig.phase(1), Phase.Gone)
    assert_true(rig.record(1).gone_at.value() == at(20 * SECOND))
    assert_equal(count(actions, "Release"), 0)


def _restored_failed(late: Bool) raises:
    var plans = List[AcquirePlan]()
    var rig = launched(one_machine(settings("gpu")), plans)
    _ = rig.tick(at(30 * MINUTE))
    assert_equal(rig.phase(0), Phase.Failed)
    var text = encode_records(rig.state.records)
    var fresh = Rig(one_machine(settings("gpu")))
    fresh.state = State.new(decode_records(text))
    if late:
        fresh.input.acquired.append(accepted(plans[0], "i-late"))
    else:
        fresh.input.pools[0].held = held_of(listed(plans[0], "i-late", HostStatus.Active()))
    assert_equal(kind_text(fresh.tick(at(31 * MINUTE))), "Save,Release")
    assert_equal(fresh.phase(0), Phase.Releasing)
    assert_equal(fresh.state.refused, 0)


# (ported)
def test_a_failed_record_restarted_from_records_is_released() raises:
    _restored_failed(False)
    _restored_failed(True)


def main() raises:
    test_a_restart_between_the_record_and_the_call_launches_nothing_twice()
    test_a_machine_never_listed_fails_after_the_hold_and_counts_until_two_clean_lists()
    test_a_machine_listed_after_failing_is_released_and_stays_counted()
    test_unknown_machines_are_adopted_as_orphans_and_never_released()
    test_a_failed_record_restarted_from_records_is_released()
    print("test_recovery_lists: PASS")
