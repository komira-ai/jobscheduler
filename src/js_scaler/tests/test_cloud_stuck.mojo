# =============================================================================
# test_cloud_stuck.mojo: the stuck states of a cloud, against the elastic fake,
# run for simulated days on a clock the test moves: a list that never works, a
# release that is never accepted, an answer that is never given, a cloud that
# throttles everything, and a list that lags the truth. What each must not do is
# spend: launch blind, launch twice, or read "no answer" as "gone".
#
# The port of crates/js-scaler/tests/cloud_stuck.rs.
#
# Catches: a launch made blind, a failed list read as an empty one, an Unknown
# read as gone or as nothing, a count released with a machine still billing, a
# release that stops being tried, a retry that makes a record per attempt or
# changes the acquire id, a launch made again because the list lags, a late
# machine left running, and a phantom released.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Billing, Call, Step
from js_scaler import Blocked, Phase, Settings
from js_scaler.fixtures import settings
from js_scaler.testing_cloud import DAY_MS, Sim, minutes, phase_text, pool_name

comptime DAY_TICKS: Int = 24 * 60


def _pool() -> Settings:
    var made = settings(pool_name())
    made.idle = minutes(5)
    return made^


def _list_fails_for_a_day(failure: Step) raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(sim.acquires(), 1)

    sim.fake.script_forever(Call.List, failure)
    sim.waiting = 2
    for _ in range(DAY_TICKS):
        _ = sim.tick()
        assert_true(sim.is_blocked(Blocked.ListFailed))
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))

    sim.fake.script_forever(Call.List, Step.Pass())
    sim.run(5)
    assert_equal(sim.fake.launched(), 2)


# (ported)
def test_a_list_that_fails_forever_blocks_every_launch_and_says_why() raises:
    _list_fails_for_a_day(Step.Refuse(RefusalCode.Denied))
    _list_fails_for_a_day(Step.Lost(False))
    _list_fails_for_a_day(Step.Throttled())


def _release_stuck_for_a_day(step: Step) raises:
    var capped = _pool()
    capped.max_instances = 1
    var sim = Sim(capped^, Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))

    sim.fake.script_forever(Call.Release, step)
    sim.waiting = 0
    sim.run(DAY_TICKS)
    assert_equal(sim.phase_text(), phase_text(Phase.Releasing))
    assert_equal(len(sim.fake.running()), 1)
    assert_equal(len(sim.gone_but_running()), 0)
    assert_true(sim.fake.count(Call.Release) > DAY_TICKS - 30)

    sim.waiting = 1
    sim.run(60)
    assert_equal(sim.fake.launched(), 1)
    assert_true(sim.is_blocked(Blocked.MaxInstances))
    var now = sim.clock.now_ms()
    assert_equal(sim.fake.bill_between(now - DAY_MS, now).cents_up(), UInt64(24 * 60))

    sim.fake.script_forever(Call.Release, Step.Pass())
    sim.run(3)
    assert_true(sim.has_phase(Phase.Gone))
    assert_equal(sim.fake.launched(), 2)
    assert_equal(len(sim.fake.running()), 1)
    assert_equal(len(sim.gone_but_running()), 0)


# (ported)
def test_a_release_that_is_never_accepted_keeps_the_count_held_and_the_machine_billing() raises:
    _release_stuck_for_a_day(Step.Refuse(RefusalCode.Denied))
    _release_stuck_for_a_day(Step.Throttled())
    _release_stuck_for_a_day(Step.Lost(False))


def _unknown_storm(landed: Bool) raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.fake.script_forever(Call.Acquire, Step.Lost(landed))
    sim.waiting = 4
    for _ in range(DAY_TICKS):
        _ = sim.tick()
        var counted = 0
        for i in range(sim.instances()):
            if sim.rig.state.records.instances[i].counts():
                counted += 1
        assert_true(counted <= 4)
        assert_true(len(sim.fake.running()) <= 4)
        assert_equal(len(sim.gone_but_running()), 0)
    if landed:
        assert_equal(sim.fake.launched(), 4)
        assert_equal(sim.acquires(), 4)
        assert_equal(len(sim.fake.running()), 4)
        assert_equal(len(sim.unrecorded()), 0)
    else:
        assert_equal(sim.fake.launched(), 0)
        assert_true(sim.acquires() > 4)
        assert_true(sim.acquires() <= 4 * 48)


# (ported)
def test_an_unknown_storm_never_runs_more_than_the_cap_and_never_reads_a_machine_as_gone() raises:
    _unknown_storm(True)
    _unknown_storm(False)


# (ported)
def test_a_429_storm_on_launches_retries_one_record_under_one_acquire_id() raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.fake.script_forever(Call.Acquire, Step.Throttled())
    sim.waiting = 1
    sim.run(2)
    var id = sim.rig.state.records.instances[0].acquire.value().copy()
    for _ in range(DAY_TICKS):
        _ = sim.tick()
        assert_equal(sim.instances(), 1)
        assert_true(sim.rig.state.records.instances[0].acquire.value() == id)
    assert_equal(sim.fake.launched(), 0)
    assert_true(sim.acquires() > DAY_TICKS // 3)
    assert_true(sim.acquires() <= DAY_TICKS + 2)

    sim.fake.script_forever(Call.Acquire, Step.Pass())
    sim.run(8)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.fake.truth()[0].acquire, id.as_str())
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))


def _lags_less_than_the_hold(lag: UInt64) raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.lag_list(lag * 60000)
    var steps = List[Step]()
    steps.append(Step.Lost(True))
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1
    sim.run(120)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(len(sim.unrecorded()), 0)


# (ported)
def test_a_list_that_lags_less_than_the_hold_does_not_make_a_second_machine() raises:
    for lag in [0, 5, 10, 25]:
        _lags_less_than_the_hold(UInt64(lag))


# (ported)
def test_a_list_that_lags_longer_than_the_hold_launches_a_second_machine_and_releases_the_first() raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.lag_list(45 * 60000)
    var steps = List[Step]()
    steps.append(Step.Lost(True))
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1
    _ = sim.tick()
    var first = sim.fake.truth()[0].id.copy()
    sim.run(180)
    assert_equal(sim.fake.launched(), 2)
    assert_equal(len(sim.fake.running()), 1)
    assert_true(first not in sim.fake.running())
    assert_true(sim.fake.count(Call.Release) >= 1)
    assert_equal(len(sim.unrecorded()), 0)
    assert_equal(len(sim.gone_but_running()), 0)


# (ported)
def test_a_list_that_lags_a_release_shows_a_phantom_orphan_until_two_lists_settle_it() raises:
    var capped = _pool()
    capped.max_instances = 1
    var sim = Sim(capped^, Billing.Lambda)
    sim.lag_list(10 * 60000)
    sim.waiting = 1
    sim.run(20)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))

    sim.waiting = 0
    var released = False
    for _ in range(60):
        _ = sim.tick()
        if sim.instances() > 0 and sim.phase_at(0) == Phase.Gone:
            released = True
            break
    assert_true(released)
    var releases = sim.fake.count(Call.Release)
    var phantom = False
    for _ in range(20):
        _ = sim.tick()
        if sim.has_phase(Phase.Orphan):
            phantom = True
            break
    assert_true(phantom)

    sim.waiting = 1
    _ = sim.tick()
    assert_true(sim.is_blocked(Blocked.MaxInstances))
    assert_equal(sim.fake.launched(), 1)
    sim.run(120)
    assert_equal(sim.fake.launched(), 2)
    assert_equal(sim.fake.count(Call.Release), releases)
    assert_equal(len(sim.unrecorded()), 0)


def main() raises:
    test_a_list_that_fails_forever_blocks_every_launch_and_says_why()
    print("test_a_list_that_fails_forever_blocks_every_launch_and_says_why: PASS")
    test_a_release_that_is_never_accepted_keeps_the_count_held_and_the_machine_billing()
    print("test_a_release_that_is_never_accepted_keeps_the_count_held_and_the_machine_billing: PASS")
    test_an_unknown_storm_never_runs_more_than_the_cap_and_never_reads_a_machine_as_gone()
    print("test_an_unknown_storm_never_runs_more_than_the_cap_and_never_reads_a_machine_as_gone: PASS")
    test_a_429_storm_on_launches_retries_one_record_under_one_acquire_id()
    print("test_a_429_storm_on_launches_retries_one_record_under_one_acquire_id: PASS")
    test_a_list_that_lags_less_than_the_hold_does_not_make_a_second_machine()
    print("test_a_list_that_lags_less_than_the_hold_does_not_make_a_second_machine: PASS")
    test_a_list_that_lags_longer_than_the_hold_launches_a_second_machine_and_releases_the_first()
    print("test_a_list_that_lags_longer_than_the_hold_launches_a_second_machine_and_releases_the_first: PASS")
    test_a_list_that_lags_a_release_shows_a_phantom_orphan_until_two_lists_settle_it()
    print("test_a_list_that_lags_a_release_shows_a_phantom_orphan_until_two_lists_settle_it: PASS")
