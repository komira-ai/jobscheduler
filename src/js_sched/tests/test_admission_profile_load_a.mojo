# =============================================================================
# test_admission_profile_load_a.mojo: admission by per-minute profiles through
# the scheduler's public inputs, one rule each: how a lease with a learned curve
# is charged over the next minutes, what the predicate checks at each of them
# and at the horizon.
#
# The port of the first eleven tests of crates/js-sched/tests/admission_profile.rs
# under their Rust names: a_lease_with_a_curve_is_charged_per_minute,
# a_covered_lease_without_a_clock_is_charged_flat,
# the_measurement_enters_at_minute_zero_only,
# the_predicate_is_checked_at_every_minute_of_the_horizon,
# the_h_plus_check_sees_a_busy_phase_beyond_the_horizon,
# the_new_leases_memory_is_judged_at_its_first_minute,
# a_leases_age_is_whole_minutes_of_the_agents_clock,
# memory_is_held_until_the_peak_is_behind_the_lease,
# a_lease_above_its_curve_is_charged_its_working_set,
# a_curve_larger_than_the_node_is_clamped_to_it and
# a_new_session_forgets_what_the_old_one_said_of_a_working_set. The rest are in
# test_admission_profile_load_b. (test_admission_profile is the file of the
# profile unit tests.)
#
# Differences from the Rust tests: the curves are those of the rig's scheduler
# (`Rig.set_curve`); a reading's lease clocks are set through a local helper; the
# charge of a lease is read with `assert_ahead`.
#
# Catches: a curve not read at the minute ahead, the floor missing, the in-flight
# rule missing, the memory taken as the point and not the remaining maximum, the
# H+ slot and the tail not holding the last point; a covered lease with no clock
# charged by its curve; the measurement entering at later minutes; the predicate
# checking minute 0 only or only the peak; a busy phase beyond the horizon not
# seen; a new lease's memory judged at the wrong minute; an age that is not whole
# minutes; a peak not held until it is behind the lease; a lease above its curve
# charged the curve; a curve larger than the node refused for good; a working set
# remembered across sessions.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.profile import HORIZON_MINUTES
from js_sched.input import DaemonInstance, Event
from js_sched.scheduler.view import load_counters, take_refusals
from js_sched.testing_load import (
    GIB,
    LeaseAge,
    Point,
    Rig,
    W_MS,
    ahead,
    quiet_busy_at,
    cluster,
    caps,
    cluster_on,
    flat_ws,
    holding_busy_at,
    minute,
    node,
    place,
    w,
    warm,
)
from js_sched.testing_profile_load import assert_ahead, cores, gib_points, ids
from js_types.sched import LeaseId, Resources
from js_types.sched.usage import LeaseClock, LeaseMinute, NodeLoad


def _clocked(
    mut r: Rig,
    busy: UInt64,
    ws: UInt64,
    covered: List[LeaseId],
    ages: List[LeaseAge],
    minutes: List[LeaseMinute],
):
    """One window on worker `a`, as `Rig.window_clocked` has it."""
    r.window_clocked("a", busy, ws, covered, ages, minutes)


def _age(lease: LeaseId, age: UInt32) -> List[LeaseAge]:
    """The one lease `lease` at `age` whole minutes."""
    var out = List[LeaseAge]()
    out.append(LeaseAge(lease, age))
    return out^


def _age2(a: LeaseId, a_age: UInt32, b: LeaseId, b_age: UInt32) -> List[LeaseAge]:
    """Two leases and their ages."""
    var out = _age(a, a_age)
    out.append(LeaseAge(b, b_age))
    return out^


def _none() -> List[LeaseMinute]:
    """No closed minutes."""
    return List[LeaseMinute]()


def test_a_lease_with_a_curve_is_charged_per_minute() raises:
    var r = cluster(LoadConfig())
    var cpus = cores(10_000, 10_000, 60_000, 10_000)
    var pts = List[Point]()
    var ws = List[UInt64]()
    ws.append(GIB)
    ws.append(4 * GIB)
    ws.append(4 * GIB)
    ws.append(GIB)
    for i in range(4):
        pts.append(Point(cpus[i], ws[i]))
    r.set_curve("p", pts, 5)
    var start = place(r, "p", warm(20_000, 2 * GIB))
    # Uncovered: the first two minutes are the larger of minutes 0 and 1, floored
    # at 0.75 * 20 cores = 15 cores.
    assert_ahead(r, 0, 15_000, 4 * GIB)
    assert_ahead(r, 1, 15_000, 4 * GIB)
    assert_ahead(r, 2, 60_000, 4 * GIB)
    # The peak is behind.
    assert_ahead(r, 3, 15_000, GIB)
    # The tail is the last point.
    assert_ahead(r, 4, 15_000, GIB)
    assert_ahead(r, HORIZON_MINUTES, 15_000, GIB)
    # The H+ slot.
    assert_ahead(r, HORIZON_MINUTES + 1, 15_000, GIB)
    assert_true(ahead(r, 500) == ahead(r, HORIZON_MINUTES + 1))
    # Covered, its own clock says 1 minute: the curve is read from minute 1.
    _clocked(r, 5_000, GIB, ids(start.lease), _age(start.lease, 1), _none())
    # Covered: minute 1, no in-flight rule.
    assert_ahead(r, 0, 15_000, 4 * GIB)
    assert_ahead(r, 1, 60_000, 4 * GIB)
    assert_ahead(r, 2, 15_000, GIB)
    var c = load_counters(r.s)
    assert_equal(c.profile_cpu, 1)
    assert_equal(c.profile_memory, 1)
    assert_equal(c.curve_flat, 0)


def test_a_covered_lease_without_a_clock_is_charged_flat() raises:
    var r = cluster(LoadConfig())
    r.set_curve("p", flat_ws(cores(10_000, 10_000, 60_000, 10_000), GIB), 5)
    var start = place(r, "p", warm(20_000, 2 * GIB))
    r.window("a", 5_000, GIB, ids(start.lease))
    # Covered flat: f * 20 cores at every minute; memory its flat 2 GiB.
    for m in [0, 1, 2, 3, 40]:
        assert_ahead(r, UInt32(m), 20_000, 2 * GIB)
    _clocked(r, 5_000, GIB, ids(start.lease), _age(start.lease, 0), _none())
    assert_ahead(r, 2, 60_000, GIB)


def test_the_measurement_enters_at_minute_zero_only() raises:
    var r = cluster(LoadConfig())
    r.set_curve("q", flat_ws(cores(10_000), GIB), 5)
    var q = place(r, "q", warm(20_000, 2 * GIB))
    _clocked(r, 70_000, 3 * GIB, ids(q.lease), _age(q.lease, 0), _none())
    assert_equal(ahead(r, 0).cpu_millis, 70_000)
    assert_equal(ahead(r, 1).cpu_millis, 15_000)
    assert_equal(ahead(r, 31).cpu_millis, 15_000)
    # 70 + 45 = 115 > 110 at minute 0; 15 + 45 = 60 everywhere else.
    _ = r.keyed("big", 1_000, 8 * GIB, warm(45_000, GIB))
    _ = take_refusals(r.s)
    # Refused by the measurement.
    assert_equal(len(r.tick()), 0)
    # The refusal over the horizon carries the measurement it used.
    var taken = take_refusals(r.s)
    assert_true(len(taken.kept) > 0)
    var figures = taken.kept[len(taken.kept) - 1].refusal.copy()
    assert_equal(figures.counted, 70_000)
    assert_equal(figures.new, 45_000)
    assert_true(Bool(figures.measured_cpu_millis))
    assert_equal(figures.measured_cpu_millis.value(), 70_000)
    _clocked(r, 40_000, 3 * GIB, ids(q.lease), _age(q.lease, 0), _none())
    _clocked(r, 40_000, 3 * GIB, ids(q.lease), _age(q.lease, 0), _none())
    # 40 + 45 = 85 fits once the measurement falls.
    assert_equal(len(r.tick()), 1)


def test_the_predicate_is_checked_at_every_minute_of_the_horizon() raises:
    var r = holding_busy_at(5, 14)
    r.set_curve("same", quiet_busy_at(5, 14), 5)
    # Minute 5: 90 + 90. Everywhere else 15 (the floor) or 90 beside 15: within
    # 110.
    _ = r.keyed("same", 1_000, 8 * GIB, warm(20_000, GIB))
    assert_equal(len(r.tick()), 0)
    assert_equal(load_counters(r.s).blocked, 1)
    var r2 = holding_busy_at(5, 14)
    r2.set_curve("later", quiet_busy_at(10, 14), 5)
    _ = r2.keyed("later", 1_000, 8 * GIB, warm(20_000, GIB))
    # Busy at minute 10: 15 + 90, then 90 + 15.
    assert_equal(len(r2.tick()), 1)


def test_the_h_plus_check_sees_a_busy_phase_beyond_the_horizon() raises:
    var r = holding_busy_at(40, 60)
    r.set_curve("same", quiet_busy_at(40, 60), 5)
    # Nothing busy inside the horizon.
    assert_equal(ahead(r, 10).cpu_millis, 15_000)
    # The H+ slot holds the later peak.
    assert_equal(ahead(r, 31).cpu_millis, 90_000)
    # Minute 30 is slot 30, not the H+ slot.
    assert_equal(ahead(r, HORIZON_MINUTES).cpu_millis, 15_000)
    _ = r.keyed("same", 1_000, 8 * GIB, warm(20_000, GIB))
    # 90 + 90 from minute 30 on.
    assert_equal(len(r.tick()), 0)
    var r2 = holding_busy_at(40, 60)
    r2.set_curve("early", quiet_busy_at(10, 60), 5)
    _ = r2.keyed("early", 1_000, 8 * GIB, warm(20_000, GIB))
    # Its own tail is quiet: 90 + 15.
    assert_equal(len(r2.tick()), 1)


def test_the_new_leases_memory_is_judged_at_its_first_minute() raises:
    var r = cluster_on(LoadConfig(), Resources.new(100_000, 15 * GIB))
    _ = r.keyed("held", 1_000, GIB, warm(1_000, 8 * GIB))
    assert_equal(len(r.tick()), 1)
    r.set_curve("peak", gib_points(1_000, 10, 1, 1), 5)
    _ = r.keyed("peak", 1_000, GIB, warm(1_000, 10 * GIB))
    # 8 + 10 > 15 at minute 0.
    assert_equal(len(r.tick()), 0)
    assert_equal(load_counters(r.s).blocked, 1)


def _show(mut r: Rig, p: LeaseId, age_usec: UInt64) raises -> UInt64:
    """What `a` is charged at minute 0 after a reading whose clock for `p` is
    `age_usec` before it."""
    var load = r.reading("a", 5_000, GIB, ids(p))
    var clocks = List[LeaseClock]()
    clocks.append(LeaseClock(lease=p, started_mono_usec=load.mono_usec - age_usec))
    load.lease_clocks = clocks^
    r.ms += W_MS
    _ = r.beat("a", Optional[NodeLoad](load^))
    return ahead(r, 0).cpu_millis


def test_a_leases_age_is_whole_minutes_of_the_agents_clock() raises:
    var r = cluster(LoadConfig())
    r.set_curve("p", flat_ws(cores(10_000, 90_000, 10_000, 10_000), GIB), 5)
    var p = place(r, "p", warm(40_000, GIB))
    # Minute 0, floored.
    assert_equal(_show(r, p.lease, 59_999_999), 30_000)
    # Minute 1.
    assert_equal(_show(r, p.lease, 60_000_000), 90_000)
    # Still minute 1.
    assert_equal(_show(r, p.lease, 119_999_999), 90_000)
    # Minute 3: the tail.
    assert_equal(_show(r, p.lease, 180_000_000), 30_000)
    # Far past the curve.
    assert_equal(_show(r, p.lease, 3_000_000_000), 30_000)


def test_memory_is_held_until_the_peak_is_behind_the_lease() raises:
    # The node guard on flat memory is off: it would refuse by the flat 8 + 8 >
    # 15, and this shows the curve alone.
    var curve_only = LoadConfig()
    curve_only.flat_memory_slack_permille = Optional[UInt32]()
    var r = cluster_on(curve_only, Resources.new(100_000, 15 * GIB))
    r.set_curve("m1", gib_points(1_000, 2, 8, 8, 1), 5)
    r.set_curve("m2", gib_points(1_000, 2, 8, 8, 1), 5)
    var first = place(r, "m1", warm(1_000, 8 * GIB))
    _clocked(r, 1_000, 2 * GIB, ids(first.lease), _age(first.lease, 0), _none())
    _ = r.keyed("m2", 1_000, 8 * GIB, warm(1_000, 8 * GIB))
    # 8 + 8 > 15 while the peak is ahead.
    assert_equal(len(r.tick()), 0)
    _clocked(r, 1_000, 8 * GIB, ids(first.lease), _age(first.lease, 2), _none())
    # Minute 2 still has the peak ahead.
    assert_equal(len(r.tick()), 0)
    _clocked(r, 1_000, GIB, ids(first.lease), _age(first.lease, 3), _none())
    # 1 + 8 fits once the peak is behind.
    assert_equal(len(r.tick()), 1)


def test_a_lease_above_its_curve_is_charged_its_working_set() raises:
    var r = cluster(LoadConfig())
    r.set_curve("over", flat_ws(cores(1_000), 4 * GIB), 5)
    r.set_curve("p", flat_ws(cores(1_000), 8 * GIB), 5)
    r.set_curve("n", flat_ws(cores(1_000), 48 * GIB), 5)
    var over = place(r, "over", warm(1_000, 4 * GIB))
    var p = place(r, "p", warm(1_000, 8 * GIB))
    var covered = ids(over.lease, p.lease)
    var ages = _age2(over.lease, 1, p.lease, 1)
    _clocked(r, 2_000, 5 * GIB, covered, ages, _none())
    # 4 + 8 by the curves.
    assert_equal(ahead(r, 5).memory_bytes, 12 * GIB)
    # The minute that has just closed: `over` used 9 GiB against a curve of 4.
    var seen = List[LeaseMinute]()
    seen.append(minute(over.lease, 0, 1_000, 9 * GIB))
    seen.append(minute(p.lease, 0, 1_000, GIB))
    _clocked(r, 2_000, 10 * GIB, covered, ages, seen)
    # 9 held + 8.
    assert_equal(ahead(r, 5).memory_bytes, 17 * GIB)
    assert_equal(ahead(r, 0).memory_bytes, 17 * GIB)
    # The next minute is back within the curve: the lease is charged the curve
    # again.
    var calm = List[LeaseMinute]()
    calm.append(minute(over.lease, 1, 1_000, 4 * GIB))
    calm.append(minute(p.lease, 1, 1_000, GIB))
    _clocked(r, 2_000, 5 * GIB, covered, _age2(over.lease, 2, p.lease, 2), calm)
    # 4 + 8 again.
    assert_equal(ahead(r, 5).memory_bytes, 12 * GIB)
    var again = List[LeaseMinute]()
    again.append(minute(over.lease, 2, 1_000, 9 * GIB))
    again.append(minute(p.lease, 2, 1_000, GIB))
    _clocked(r, 2_000, 10 * GIB, covered, _age2(over.lease, 3, p.lease, 3), again)
    # Above it again.
    assert_equal(ahead(r, 5).memory_bytes, 17 * GIB)
    # The same minute again, and an older one, change nothing and are not counted
    # again.
    var old = List[LeaseMinute]()
    old.append(minute(over.lease, 0, 1_000, 9 * GIB))
    old.append(minute(over.lease, 2, 1_000, 9 * GIB))
    _clocked(r, 2_000, 10 * GIB, covered, _age2(over.lease, 3, p.lease, 3), old)
    assert_equal(load_counters(r.s).misfit_memory_minutes, 2)
    _ = r.keyed("n", 1_000, 8 * GIB, warm(1_000, 48 * GIB))
    # 17 + 48 > 64, where 12 + 48 would fit.
    assert_equal(len(r.tick()), 0)


def test_a_curve_larger_than_the_node_is_clamped_to_it() raises:
    var r = cluster(LoadConfig())
    var pts = List[Point]()
    pts.append(Point(10_000, 80 * GIB))
    pts.append(Point(10_000, 80 * GIB))
    pts.append(Point(10_000, 80 * GIB))
    pts.append(Point(150_000, 80 * GIB))
    r.set_curve("huge", pts, 5)
    _ = place(r, "huge", warm(20_000, 8 * GIB))
    _ = r.keyed("other", 1_000, 8 * GIB, warm(20_000, GIB))
    # Nothing fits beside it.
    assert_equal(len(r.tick()), 0)


def test_a_new_session_forgets_what_the_old_one_said_of_a_working_set() raises:
    var r = cluster(LoadConfig())
    r.set_curve("over", flat_ws(cores(1_000), 4 * GIB), 5)
    var over = place(r, "over", warm(1_000, 4 * GIB))
    var seen = List[LeaseMinute]()
    seen.append(minute(over.lease, 0, 1_000, 9 * GIB))
    _clocked(r, 2_000, 9 * GIB, ids(over.lease), _age(over.lease, 1), seen)
    assert_equal(ahead(r, 5).memory_bytes, 9 * GIB)
    _ = r.feed(
        Event.WorkerUp(
            w("a"), DaemonInstance.new("a"), False, node(), caps("container")
        )
    )
    r.baseline("a")
    _clocked(r, 2_000, GIB, ids(over.lease), _age(over.lease, 1), _none())
    # The curve again.
    assert_equal(ahead(r, 5).memory_bytes, 4 * GIB)


def main() raises:
    test_a_lease_with_a_curve_is_charged_per_minute()
    test_a_covered_lease_without_a_clock_is_charged_flat()
    test_the_measurement_enters_at_minute_zero_only()
    test_the_predicate_is_checked_at_every_minute_of_the_horizon()
    test_the_h_plus_check_sees_a_busy_phase_beyond_the_horizon()
    test_the_new_leases_memory_is_judged_at_its_first_minute()
    test_a_leases_age_is_whole_minutes_of_the_agents_clock()
    test_memory_is_held_until_the_peak_is_behind_the_lease()
    test_a_lease_above_its_curve_is_charged_its_working_set()
    test_a_curve_larger_than_the_node_is_clamped_to_it()
    test_a_new_session_forgets_what_the_old_one_said_of_a_working_set()
    print("test_admission_profile_load_a: PASS")
