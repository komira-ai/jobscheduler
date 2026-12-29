# =============================================================================
# test_cloud_crash.mojo: a crash and a restart at each point where the scaler
# and the cloud can disagree, against the elastic fake: after the records are
# written and before the call is sent, after the call is sent and before the
# answer is read, after the answer is lost, and after the list is read. Each
# test restarts the scaler from the records on disk and runs three simulated
# hours with one request waiting, and checks the two things that cost money: no
# machine is launched twice for one demand, and every machine the cloud runs is
# a record or an orphan.
#
# The port of crates/js-scaler/tests/cloud_crash.rs.
#
# Catches: a restart that launches twice or never, one that launches again at
# once for a record it already wrote or never gives the record up, a scaler that
# forgets a call it sent, an Unknown read as nothing launched, a record that
# waits forever for a machine never made, a scaler that launches again because
# the list lags, a machine lost without an orphan record, an orphan released,
# and an orphan left out of the day's sum.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic_fake import Billing, Call, Step
from js_scaler import Blocked, Phase, Records, Settings
from js_scaler.fixtures import settings
from js_scaler.testing_cloud import Crash, Sim, minutes, phase_text, pool_name


def _pool() -> Settings:
    var made = settings(pool_name())
    made.idle = minutes(5)
    return made^


def _crash_until(mut sim: Sim, crash: Crash) raises:
    var crashed = False
    for _ in range(20):
        if sim.tick_crash(crash):
            crashed = True
            break
    assert_true(crashed)


def _crash_and_restart(crash: Crash, acquire: List[Step], lag_ms: UInt64) raises -> Sim:
    """Runs one waiting request until the process dies at `crash` (on the first
    launch), with the cloud scripted to answer the acquires as `acquire` says
    and its list lagging by `lag_ms`, then restarts it and runs three hours."""
    var sim = Sim(_pool(), Billing.Lambda)
    sim.lag_list(lag_ms)
    sim.fake.script(Call.Acquire, acquire)
    sim.waiting = 1
    _crash_until(sim, crash)
    sim.restart()
    sim.run(180)
    return sim^


def _assert_accounted(sim: Sim) raises:
    """Every machine the cloud runs is accounted for by a record, no record says
    gone while its machine runs, and no two machines carry one acquire id."""
    assert_equal(len(sim.unrecorded()), 0)
    assert_equal(len(sim.gone_but_running()), 0)
    var truth = sim.fake.truth()
    var seen = List[String]()
    for i in range(len(truth)):
        assert_true(truth[i].acquire not in seen)
        seen.append(truth[i].acquire)


def _lost(landed: Bool) -> List[Step]:
    var steps = List[Step]()
    steps.append(Step.Lost(landed))
    return steps^


# (ported)
def test_a_crash_before_the_record_write_launches_the_demand_once_after_the_restart() raises:
    var sim = _crash_and_restart(Crash.BeforeSave, List[Step](), 0)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    _assert_accounted(sim)


# (ported)
def test_a_crash_between_the_record_write_and_the_call_gives_the_record_up_and_launches_once() raises:
    var sim = _crash_and_restart(Crash.AfterSave, List[Step](), 0)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 1)
    assert_true(sim.has_phase(Phase.Registered))
    assert_true(sim.has_phase(Phase.Failed))
    _assert_accounted(sim)


# (ported)
def test_a_crash_after_the_call_is_sent_finds_the_machine_in_the_list_and_launches_nothing_more() raises:
    var sim = _crash_and_restart(Crash.AfterCall, List[Step](), 0)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    _assert_accounted(sim)


# (ported)
def test_a_crash_after_a_lost_answer_that_landed_leaves_one_machine_and_one_record() raises:
    var sim = _crash_and_restart(Crash.AfterCall, _lost(True), 0)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    _assert_accounted(sim)


# (ported)
def test_a_crash_after_a_lost_answer_that_did_not_land_launches_once_after_the_hold() raises:
    var sim = _crash_and_restart(Crash.AfterCall, _lost(False), 0)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 2)
    assert_true(sim.has_phase(Phase.Registered))
    _assert_accounted(sim)


# (ported)
def test_a_crash_after_the_list_with_a_lagging_list_does_not_launch_again() raises:
    var sim = _crash_and_restart(Crash.AfterList, List[Step](), 300 * 1000)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    _assert_accounted(sim)


# (ported)
def test_a_machine_whose_records_were_lost_is_an_orphan_and_is_never_released() raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.silent_orphans = True
    sim.waiting = 1
    _crash_until(sim, Crash.AfterCall)
    sim.saved = Records()
    sim.restart()
    sim.run(180)
    assert_equal(sim.fake.launched(), 2)
    assert_equal(len(sim.fake.running()), 2)
    assert_true(sim.has_phase(Phase.Orphan))
    assert_true(sim.has_phase(Phase.Registered))
    assert_equal(sim.fake.count(Call.Release), 0)
    _assert_accounted(sim)


def _orphan_for(minutes_run: Int) raises -> Sim:
    """A pool with a day cap of 100 cents whose one machine was launched and
    whose records were lost, run for `minutes_run` after the restart with
    nothing waiting: the machine is an orphan from the first list on."""
    var capped = _pool()
    capped.max_spend_per_day = 100
    var sim = Sim(capped^, Billing.Lambda)
    sim.silent_orphans = True
    sim.waiting = 1
    _crash_until(sim, Crash.AfterCall)
    sim.saved = Records()
    sim.restart()
    sim.waiting = 0
    sim.run(minutes_run)
    return sim^


# (ported)
def test_an_orphans_spend_counts_toward_the_day_cap_from_when_it_is_found() raises:
    var early = _orphan_for(60)
    assert_true(early.has_phase(Phase.Orphan))
    early.waiting = 1
    _ = early.tick()
    assert_equal(early.fake.launched(), 2)

    var late = _orphan_for(100)
    late.waiting = 1
    _ = late.tick()
    assert_true(late.is_blocked(Blocked.MaxSpendDay))
    assert_equal(late.fake.launched(), 1)
    assert_equal(late.acquires(), 1)


def main() raises:
    test_a_crash_before_the_record_write_launches_the_demand_once_after_the_restart()
    print("test_a_crash_before_the_record_write_launches_the_demand_once_after_the_restart: PASS")
    test_a_crash_between_the_record_write_and_the_call_gives_the_record_up_and_launches_once()
    print("test_a_crash_between_the_record_write_and_the_call_gives_the_record_up_and_launches_once: PASS")
    test_a_crash_after_the_call_is_sent_finds_the_machine_in_the_list_and_launches_nothing_more()
    print("test_a_crash_after_the_call_is_sent_finds_the_machine_in_the_list_and_launches_nothing_more: PASS")
    test_a_crash_after_a_lost_answer_that_landed_leaves_one_machine_and_one_record()
    print("test_a_crash_after_a_lost_answer_that_landed_leaves_one_machine_and_one_record: PASS")
    test_a_crash_after_a_lost_answer_that_did_not_land_launches_once_after_the_hold()
    print("test_a_crash_after_a_lost_answer_that_did_not_land_launches_once_after_the_hold: PASS")
    test_a_crash_after_the_list_with_a_lagging_list_does_not_launch_again()
    print("test_a_crash_after_the_list_with_a_lagging_list_does_not_launch_again: PASS")
    test_a_machine_whose_records_were_lost_is_an_orphan_and_is_never_released()
    print("test_a_machine_whose_records_were_lost_is_an_orphan_and_is_never_released: PASS")
    test_an_orphans_spend_counts_toward_the_day_cap_from_when_it_is_found()
    print("test_an_orphans_spend_counts_toward_the_day_cap_from_when_it_is_found: PASS")
