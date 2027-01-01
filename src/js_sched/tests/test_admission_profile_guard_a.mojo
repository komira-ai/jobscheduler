# =============================================================================
# test_admission_profile_guard_a.mojo: the shape guard through the scheduler's
# public inputs: when a key's curve is charged flat for eight runs, and which
# ends of a run count.
#
# The port of the first nine tests of
# crates/js-sched/tests/admission_profile_guard.rs under their Rust names (the
# other twelve are in test_admission_profile_guard_b.mojo):
# `two_cpu_misfit_runs_in_three_demote_the_cpu_curve_for_eight_runs`,
# `a_misfit_every_third_run_demotes_and_every_fifth_does_not`,
# `only_runs_that_end_on_their_own_or_at_their_limit_are_judged`,
# `a_run_of_a_demoted_key_counts_off_only_if_it_ran`,
# `runs_that_did_not_end_are_left_out_of_the_window`,
# `a_run_that_ends_after_the_demotion_is_not_judged`,
# `a_lone_lease_is_charged_to_its_life_or_flat_when_its_profile_charges_nothing`,
# `a_run_lost_for_good_is_not_judged` and
# `a_lease_given_back_before_it_started_is_not_a_run`.
#
# Differences from the Rust tests: the helpers are `js_sched.testing_profile`
# and `js_sched.testing_load`; a `Failure` or an `Outcome` is built where it is
# used; the runs left of a key are asserted figure by figure, with the message
# of the Rust assertion; the closure `mem_run` is the function `_mem_run`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.`guard` import RunsLeft
from js_sched.scheduler.ids import unplace
from js_sched.scheduler.view import load_counters, shape_demoted_runs
from js_sched.testing_load import (
    GIB,
    LeaseAge,
    Rig,
    ahead,
    cluster,
    flat_ws,
    minute,
    place,
    warm,
)
from js_sched.testing_profile import (
    assert_pair,
    assert_runs,
    cores,
    finish_again,
    guarded,
    place_sized,
    reading_of,
    run,
    shape_key,
)
from js_types.sched import Failure, LeaseId, LostWhy, Outcome, StartLease
from js_types.sched.usage import LeaseMinute


def _none() -> Optional[Outcome]:
    return Optional[Outcome]()


def _ended(var outcome: Outcome) -> Optional[Outcome]:
    return Optional[Outcome](outcome^)


def _lost() -> Outcome:
    return Outcome.Failed(Failure.Lost(LostWhy.Fenced))


def _timed_out() -> Optional[Outcome]:
    return _ended(Outcome.Failed(Failure.Timeout()))


def test_two_cpu_misfit_runs_in_three_demote_the_cpu_curve_for_eight_runs() raises:
    var r = guarded()
    var g = shape_key("g")
    _ = run(r, "g", 30_000, _none())
    assert_equal(
        load_counters(r.s).misfit_cpu_minutes,
        UInt64(0),
        "twice the charge is not above it",
    )
    _ = run(r, "g", 30_001, _none())
    assert_equal(load_counters(r.s).misfit_cpu_minutes, UInt64(1))
    assert_runs(r, g, 0, 0)
    _ = run(r, "g", 5_000, _none())
    _ = run(r, "g", 31_000, _none())
    var c = load_counters(r.s)
    assert_equal(c.demotions_cpu, UInt64(1), "[miss, ok, miss]")
    assert_equal(c.misfit_cpu_minutes, UInt64(2), "[miss, ok, miss]")
    assert_runs(r, g, 8, 0)
    # Charged flat now: the 70 cores of minute 2 are not charged, the flat 20 are.
    var flat = place(r, "g", warm(20_000, 2 * GIB))
    assert_equal(ahead(r, 2).cpu_millis, UInt64(20_000))
    # The 1 GiB working set last read, and the curve's 1 GiB (its flat cost is 2 GiB).
    assert_equal(ahead(r, 2).memory_bytes, 2 * GIB, "memory is still by curve")
    c = load_counters(r.s)
    assert_equal(c.profile_cpu, UInt64(4))
    assert_equal(c.profile_memory, UInt64(5))
    r.finish(flat)
    assert_runs(r, g, 7, 0, "one flat run done")
    for left in range(6, -1, -1):
        _ = run(r, "g", 5_000, _none())
        assert_runs(r, g, UInt32(left), 0)
    _ = place(r, "g", warm(20_000, 2 * GIB))
    assert_equal(ahead(r, 2).cpu_millis, UInt64(70_000), "the curve is back")


def test_a_misfit_every_third_run_demotes_and_every_fifth_does_not() raises:
    var r = guarded()
    var g = shape_key("g")
    var pattern = List[Bool]()
    pattern.append(True)
    pattern.append(False)
    pattern.append(False)
    pattern.append(True)
    pattern.append(False)
    pattern.append(False)
    pattern.append(True)
    for i in range(len(pattern)):
        assert_runs(r, g, 0, 0, "run " + String(i))
        _ = run(r, "g", UInt32(40_000) if pattern[i] else UInt32(5_000), _none())
    assert_runs(r, g, 8, 0)
    r = guarded()
    for i in range(20):
        _ = run(r, "g", UInt32(40_000) if i % 5 == 0 else UInt32(5_000), _none())
    assert_runs(r, g, 0, 0)
    assert_equal(load_counters(r.s).misfit_cpu_minutes, UInt64(4))
    assert_equal(load_counters(r.s).demotions_cpu, UInt64(0))


def test_only_runs_that_end_on_their_own_or_at_their_limit_are_judged() raises:
    var r = guarded()
    var g = shape_key("g")
    # Killed by the node under pressure; lost; timed out: not judged.
    var outcomes = List[Outcome]()
    outcomes.append(Outcome.Failed(Failure.NodeMemoryPressure()))
    outcomes.append(Outcome.Failed(Failure.Lost(LostWhy.DaemonRestarted)))
    outcomes.append(Outcome.Failed(Failure.Timeout()))
    for outcome in outcomes:
        _ = run(r, "g", 40_000, _ended(outcome.copy()))
        # A run that is run again ends here, not judged either way.
        finish_again(r)
        assert_runs(r, g, 0, 0)
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 0, 0, "one misfit that counts")
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 8, 0, "two")
    assert_equal(load_counters(r.s).demotions_cpu, UInt64(1))


def test_a_run_of_a_demoted_key_counts_off_only_if_it_ran() raises:
    var r = guarded()
    var g = shape_key("g")
    _ = run(r, "g", 40_000, _none())
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 8, 0)
    _ = run(r, "g", 5_000, _ended(_lost()))
    assert_runs(r, g, 8, 0, "lost")
    finish_again(r)
    assert_runs(r, g, 7, 0, "its run again ran")

    r = cluster(LoadConfig())
    r.set_curve("k", flat_ws(cores(10_000, 10_000), 2 * GIB), 5)
    var k = shape_key("k")
    for _ in range(2):
        var start = place(r, "k", warm(20_000, 2 * GIB))
        r.end(start, Outcome.Failed(Failure.OutOfMemory()))
        finish_again(r)
    assert_runs(r, k, 0, 8)
    var node_killed = place(r, "k", warm(20_000, 2 * GIB))
    r.end(node_killed, Outcome.Failed(Failure.NodeMemoryPressure()))
    finish_again(r)
    assert_runs(r, k, 0, 8, "killed by the node")
    var at_limit = place(r, "k", warm(20_000, 2 * GIB))
    r.end(at_limit, Outcome.Failed(Failure.OutOfMemory()))
    assert_runs(r, k, 0, 7, "killed at its own limit")


def _mem_run(mut r: Rig, ws: UInt64, end: Optional[Outcome], w_key: UInt64) raises -> RunsLeft:
    """A run of `w` whose minute 0 held `ws`, ended as `end`: the runs left of
    its key after."""
    var start = place(r, "w", warm(20_000, 2 * GIB))
    reading_of(r, start.lease, 1_000, ws, 1_000, ws)
    if end:
        r.end(start, end.value().copy())
    else:
        r.finish(start)
    return shape_demoted_runs(r.s, w_key)


def test_runs_that_did_not_end_are_left_out_of_the_window() raises:
    var r = guarded()
    var g = shape_key("g")
    _ = run(r, "g", 40_000, _none())
    _ = run(r, "g", 40_000, _timed_out())
    _ = run(r, "g", 5_000, _timed_out())
    _ = run(r, "g", 5_000, _timed_out())
    assert_runs(r, g, 0, 0)
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 8, 0, "CPU")

    r = cluster(LoadConfig())
    r.set_curve("w", flat_ws(cores(10_000, 10_000), 2 * GIB), 5)
    var w_key = shape_key("w")
    _ = _mem_run(r, 3 * GIB, _none(), w_key)
    _ = _mem_run(r, 3 * GIB, _timed_out(), w_key)
    _ = _mem_run(r, GIB, _timed_out(), w_key)
    assert_pair(_mem_run(r, GIB, _timed_out(), w_key), 0, 0)
    assert_pair(_mem_run(r, 3 * GIB, _none(), w_key), 0, 8, "memory")


def test_a_run_that_ends_after_the_demotion_is_not_judged() raises:
    var r = cluster(LoadConfig())
    var keys = List[String]()
    keys.append("s1")
    keys.append("s2")
    keys.append("s3")
    for key in keys:
        r.set_curve(key, flat_ws(cores(10_000, 10_000), GIB), 5)
    var starts = List[StartLease]()
    for key in keys:
        starts.append(place_sized(r, key, 99, warm(20_000, 2 * GIB)))
    var leases = List[LeaseId]()
    var ages = List[LeaseAge]()
    var seen = List[LeaseMinute]()
    for s in starts:
        leases.append(s.lease)
        ages.append(LeaseAge(s.lease, 1))
        seen.append(minute(s.lease, 0, 40_000, GIB))
    r.window_clocked("a", 5_000, GIB, leases, ages, seen)
    r.finish(starts[0])
    assert_runs(r, 99, 0, 0)
    r.finish(starts[1])
    assert_runs(r, 99, 8, 0)
    r.finish(starts[2])
    assert_runs(r, 99, 8, 0, "charged by curve before, says nothing")
    for i in range(8):
        var flat = place_sized(r, "s1", 99, warm(20_000, 2 * GIB))
        r.finish(flat)
        assert_equal(shape_demoted_runs(r.s, 99).cpu, UInt32(7 - i), "flat run " + String(i))
    var one = place_sized(r, "s1", 99, warm(20_000, 2 * GIB))
    reading_of(r, one.lease, 5_000, GIB, 40_000, GIB)
    r.finish(one)
    assert_runs(r, 99, 0, 0, "one misfit with a clean history")


def test_a_lone_lease_is_charged_to_its_life_or_flat_when_its_profile_charges_nothing() raises:
    var ending = LoadConfig()
    ending.expected_life_delta_minutes = Optional[UInt32](UInt32(2))
    var r = cluster(ending)
    r.set_life("short", 3)
    _ = place(r, "short", warm(30_000, GIB))
    assert_equal(ahead(r, 4).cpu_millis, UInt64(30_000))
    assert_equal(ahead(r, 5).cpu_millis, UInt64(0), "3 minutes and the 2 of delta")

    var no_memory = LoadConfig()
    no_memory.profile_memory = False
    r = cluster(no_memory)
    r.set_curve("g", flat_ws(cores(10_000, 10_000, 70_000), GIB), 5)
    var g = shape_key("g")
    _ = run(r, "g", 40_000, _none())
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 8, 0)
    _ = place(r, "g", warm(20_000, 2 * GIB))
    # Flat in both: 20 cores, and 2 GiB beside the 1 GiB working set the last reading saw.
    assert_equal(ahead(r, 2).cpu_millis, UInt64(20_000))
    assert_equal(ahead(r, 2).memory_bytes, 3 * GIB)
    assert_equal(ahead(r, 31).cpu_millis, UInt64(20_000))
    assert_equal(ahead(r, 31).memory_bytes, 3 * GIB)


def test_a_run_lost_for_good_is_not_judged() raises:
    var r = guarded()
    var g = shape_key("g")
    _ = run(r, "g", 40_000, _none())
    var start = place(r, "g", warm(20_000, 2 * GIB))
    for round in range(3):
        reading_of(r, start.lease, 5_000, GIB, 40_000, GIB)
        r.end(start, _lost())
        if round < 2:
            start = r.tick()[0].copy()
    assert_equal(len(r.tick()), 0, "the operation failed with the third")
    assert_runs(r, g, 0, 0)
    _ = run(r, "g", 40_000, _none())
    assert_runs(r, g, 8, 0)


def test_a_lease_given_back_before_it_started_is_not_a_run() raises:
    var r = guarded()
    var g = shape_key("g")
    _ = run(r, "g", 40_000, _none())
    var first = place(r, "g", warm(20_000, 2 * GIB))
    assert_true(Bool(unplace(r.s, first.lease)))
    var second = r.tick()[0].copy()
    assert_true(Bool(unplace(r.s, second.lease)))
    var third = r.tick()[0].copy()
    reading_of(r, third.lease, 5_000, GIB, 40_000, GIB)
    r.finish(third)
    assert_runs(r, g, 8, 0)


def main() raises:
    test_two_cpu_misfit_runs_in_three_demote_the_cpu_curve_for_eight_runs()
    test_a_misfit_every_third_run_demotes_and_every_fifth_does_not()
    test_only_runs_that_end_on_their_own_or_at_their_limit_are_judged()
    test_a_run_of_a_demoted_key_counts_off_only_if_it_ran()
    test_runs_that_did_not_end_are_left_out_of_the_window()
    test_a_run_that_ends_after_the_demotion_is_not_judged()
    test_a_lone_lease_is_charged_to_its_life_or_flat_when_its_profile_charges_nothing()
    test_a_run_lost_for_good_is_not_judged()
    test_a_lease_given_back_before_it_started_is_not_a_run()
    print("test_admission_profile_guard_a: PASS")
