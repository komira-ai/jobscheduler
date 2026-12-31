# =============================================================================
# test_accounting_planned.mojo: when a launch the provider told to wait is sent:
# never in plan mode, not before its time, not past a cap,
# and once for each call.
#
# The port of the last seven tests of crates/js-scaler/tests/accounting.rs: the
# launches the provider told to wait. The tests of the day cap's window are in
# test_accounting_day.mojo.
#
# Catches: a planned launch that is kept for nobody, one that is forgotten while
# a call of it is unresolved, a retry that skips a cap, a replayed answer of an
# earlier attempt that plans the launch again, and a pool that launches beside
# a launch waiting for its time.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import AcquireId
from js_scaler import Blocked, LaunchMode, Millis, Phase, Settings
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, host, pool, record, request, settings
from js_scaler.record import Record
from js_scaler.testing import Rig, acquires, answered, deferred, kind_text, launched


def _forgotten_for(mode: LaunchMode) raises:
    var made = launched(settings("gpu"))
    made.rig.input.acquired.append(answered(made.plan, deferred(10)))
    _ = made.rig.tick(at(SECOND))
    assert_equal(made.rig.phase(0), Phase.Planned)
    made.rig.input.pools[0].settings.launch = mode
    made.rig.input.waiting.clear()
    var actions = made.rig.tick(at(2 * SECOND))
    assert_equal(kind_text(actions), "Save,ForgetNetwork")
    assert_equal(len(made.rig.state.records.instances), 0)
    assert_equal(len(made.rig.tick(at(20 * SECOND))), 0)


# (ported)
def test_a_planned_launch_no_request_waits_for_is_forgotten() raises:
    _forgotten_for(LaunchMode.Live)
    _forgotten_for(LaunchMode.Plan)


# (ported)
def test_a_planned_launch_with_an_unresolved_call_is_kept_and_retried() raises:
    var made = launched(settings("gpu"))
    made.rig.input.acquired.append(answered(made.plan, deferred(10)))
    _ = made.rig.tick(at(SECOND))
    made.rig.input.waiting.clear()
    made.rig.input.pools[0].unresolved = List[AcquireId]()
    made.rig.input.pools[0].unresolved.append(made.plan.acquire.copy())

    assert_equal(len(made.rig.tick(at(2 * SECOND))), 0)
    assert_equal(made.rig.phase(0), Phase.Planned)
    assert_equal(len(made.rig.state.records.instances), 1)

    var retried = acquires(made.rig.tick(at(20 * SECOND)))
    assert_equal(len(retried), 1)
    assert_true(retried[0].acquire == made.plan.acquire)
    assert_equal(made.rig.phase(0), Phase.Launching)


# (ported)
def test_a_planned_launch_is_forgotten_when_the_unresolved_call_is_another_acquire() raises:
    var made = launched(settings("gpu"))
    made.rig.input.acquired.append(answered(made.plan, deferred(10)))
    _ = made.rig.tick(at(SECOND))
    made.rig.input.waiting.clear()
    made.rig.input.pools[0].unresolved = List[AcquireId]()
    made.rig.input.pools[0].unresolved.append(AcquireId.new("another-1"))

    var actions = made.rig.tick(at(2 * SECOND))
    assert_equal(kind_text(actions), "Save,ForgetNetwork")
    assert_equal(len(made.rig.state.records.instances), 0)


# (ported)
def test_a_planned_launch_is_kept_for_the_request_that_waits_for_it() raises:
    var made = launched(settings("gpu"))
    made.rig.input.acquired.append(answered(made.plan, deferred(600)))
    _ = made.rig.tick(at(SECOND))
    assert_equal(made.rig.phase(0), Phase.Planned)
    assert_equal(len(made.rig.tick(at(2 * SECOND))), 0)

    made.rig.input.hosts.append(host("h1", "gpu"))
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(kind_text(actions), "Save,ForgetNetwork")
    assert_equal(len(made.rig.state.records.instances), 0)


def _caps_again(
    var limits: Settings, var other: Record, now: UInt64, expected: Blocked
) raises:
    var planned = record(Phase.Planned, 60, 0)
    planned.retry_at = Optional[Millis](at(0))
    var rig = Rig(limits^)
    rig.state.records.instances.append(planned^)
    rig.state.records.instances.append(other^)
    rig.input.waiting.append(request("r1"))
    var actions = rig.tick(at(now))
    assert_equal(len(acquires(actions)), 0, String(expected))
    assert_equal(rig.phase(0), Phase.Planned, String(expected))
    assert_true(rig.state.blocked.get("gpu").value() == expected)

    rig.input.pools[0] = pool(settings("gpu"))
    var again = rig.tick(at(now + SECOND))
    assert_equal(len(acquires(again)), 1, String(expected))
    assert_equal(rig.phase(0), Phase.Launching)


# (ported)
def test_a_planned_retry_is_checked_against_the_caps_again() raises:
    var one = settings("gpu")
    one.max_instances = 1
    _caps_again(one^, record(Phase.Booting, 60, MINUTE), 5 * MINUTE, Blocked.MaxInstances)

    var hourly = settings("gpu")
    hourly.max_spend_per_hour = 159
    _caps_again(hourly^, record(Phase.Booting, 100, MINUTE), 5 * MINUTE, Blocked.MaxSpend)

    var daily = settings("gpu")
    daily.max_spend_per_day = 74
    var gone = record(Phase.Gone, 60, MINUTE)
    gone.registered = True
    gone.gone_at = Optional[Millis](at(MINUTE + HOUR))
    _caps_again(daily^, gone^, 2 * HOUR, Blocked.MaxSpendDay)


# (ported)
def test_a_replayed_deferral_for_an_earlier_attempt_is_ignored() raises:
    var made = launched(settings("gpu"))
    assert_equal(made.plan.attempt, 0)
    made.rig.input.acquired.append(answered(made.plan, deferred(12)))
    _ = made.rig.tick(at(SECOND))
    assert_equal(made.rig.phase(0), Phase.Planned)

    var retry = acquires(made.rig.tick(at(13 * SECOND)))[0].copy()
    assert_true(retry.acquire == made.plan.acquire)
    assert_equal(retry.attempt, 1)
    assert_equal(made.rig.record(0).attempt, 1)

    made.rig.input.acquired.append(answered(made.plan, deferred(12)))
    var actions = made.rig.tick(at(14 * SECOND))
    assert_equal(len(actions), 0, kind_text(actions))
    assert_equal(made.rig.phase(0), Phase.Launching)
    assert_equal(made.rig.state.refused, 0)

    made.rig.input.acquired.append(answered(retry, deferred(12)))
    _ = made.rig.tick(at(15 * SECOND))
    assert_equal(made.rig.phase(0), Phase.Planned)
    assert_true(made.rig.record(0).retry_at.value() == at(27 * SECOND))


# (ported)
def test_a_pool_with_a_launch_waiting_for_its_time_launches_nothing_else() raises:
    var limits = settings("gpu")
    limits.max_step = 5
    var made = launched(limits^)
    made.rig.input.acquired.append(answered(made.plan, deferred(600)))
    made.rig.input.waiting.append(request("r2"))
    assert_equal(len(acquires(made.rig.tick(at(5 * SECOND)))), 0)
    assert_true(made.rig.state.blocked.get("gpu").value() == Blocked.Deferred)

    var actions = made.rig.tick(at(605 * SECOND))
    assert_equal(len(acquires(actions)), 2)
    assert_equal(len(made.rig.state.blocked), 0)


def main() raises:
    test_a_planned_launch_no_request_waits_for_is_forgotten()
    print("test_a_planned_launch_no_request_waits_for_is_forgotten: PASS")
    test_a_planned_launch_with_an_unresolved_call_is_kept_and_retried()
    print("test_a_planned_launch_with_an_unresolved_call_is_kept_and_retried: PASS")
    test_a_planned_launch_is_forgotten_when_the_unresolved_call_is_another_acquire()
    print("test_a_planned_launch_is_forgotten_when_the_unresolved_call_is_another_acquire: PASS")
    test_a_planned_launch_is_kept_for_the_request_that_waits_for_it()
    print("test_a_planned_launch_is_kept_for_the_request_that_waits_for_it: PASS")
    test_a_planned_retry_is_checked_against_the_caps_again()
    print("test_a_planned_retry_is_checked_against_the_caps_again: PASS")
    test_a_replayed_deferral_for_an_earlier_attempt_is_ignored()
    print("test_a_replayed_deferral_for_an_earlier_attempt_is_ignored: PASS")
    test_a_pool_with_a_launch_waiting_for_its_time_launches_nothing_else()
    print("test_a_pool_with_a_launch_waiting_for_its_time_launches_nothing_else: PASS")
