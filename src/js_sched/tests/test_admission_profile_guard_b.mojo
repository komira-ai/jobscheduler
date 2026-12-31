# =============================================================================
# test_admission_profile_guard_b.mojo: the settings left to the owner, through
# the scheduler's public inputs: the node guard on flat memory, the memory
# misfit of a kill at a lease's own limit, the end of a new lease's charge at
# its expected life, and the hold for a blocked head.
#
# The port of the last twelve tests of
# crates/js-sched/tests/admission_profile_guard.rs under their Rust names (the
# first nine are in test_admission_profile_guard_a.mojo):
# `the_flat_memory_guard_holds_a_flat_charged_lease_too`,
# `a_kill_at_the_leases_own_limit_is_a_memory_misfit`,
# `a_working_set_above_the_curve_marks_the_run`,
# `the_size_key_is_the_key_the_guard_judges_under`,
# `the_flat_memory_guard_bounds_the_sum_of_flat_costs`,
# `the_flat_memory_guard_is_on_at_zero_slack_by_default`,
# `a_charge_can_end_at_the_expected_life`,
# `an_expected_life_ends_a_curve_too`, `the_booked_rule_reads_no_curve`,
# `a_blocked_head_holds_the_worker_by_its_charge_now`,
# `a_blocked_head_holds_the_worker_by_its_memory_now` and
# `a_blocked_head_holds_the_worker_by_its_cores_now`.
#
# Differences from the Rust tests: the helpers are `js_sched.testing_profile`
# and `js_sched.testing_load`; the closures `admitted`, `flat_30`, `second`,
# `try_it` and `hold` are the functions `_admitted`, `_flat_30`, `_second`,
# `_try_it` and `_hold`; the curves are the scheduler's own `CurveBook`, set
# through the rig.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.scheduler.view import head_hold, lease_cost, load_counters
from js_sched.testing_load import (
    GIB,
    LeaseAge,
    Point,
    Rig,
    ahead,
    caps,
    cluster,
    cold,
    flat_ws,
    minute,
    node,
    place,
    quiet_busy_at,
    w,
    warm,
    HOUR,
)
from js_sched.testing_profile import (
    assert_pair,
    assert_runs,
    cores,
    guarded,
    place_sized,
    reading_of,
    run,
    shape_key,
)
from js_types.sched import Failure, LeaseId, LeaseKind, Outcome, WorkerId
from js_types.sched.usage import LeaseMinute
from js_sched.scheduler.memory import set_size_key
from js_sched.scheduler.view import next_operation


def _none() -> Optional[Outcome]:
    return Optional[Outcome]()


def _admitted(slack: Optional[UInt32]) raises -> List[Int]:
    """How many of four leases of 30 GiB each, one after the other, a worker of
    64 GiB admits with the memory switch off and the flat memory guard at
    `slack` (the predicate's slack is 50%)."""
    var config = LoadConfig()
    config.s_mem_permille = 500
    config.profile_memory = False
    config.flat_memory_slack_permille = slack
    var r = cluster(config)
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    var out = List[Int]()
    for i in range(4):
        _ = r.keyed("p" + String(i), 1_000, 8 * GIB, warm(1_000, 30 * GIB))
        out.append(len(r.tick()))
    return out^


def _assert_counts(got: List[Int], a: Int, b: Int, c: Int, d: Int) raises:
    assert_equal(len(got), 4)
    assert_equal(got[0], a)
    assert_equal(got[1], b)
    assert_equal(got[2], c)
    assert_equal(got[3], d)


def test_the_flat_memory_guard_holds_a_flat_charged_lease_too() raises:
    _assert_counts(_admitted(Optional[UInt32](UInt32(250))), 1, 1, 0, 0)
    _assert_counts(_admitted(Optional[UInt32]()), 1, 1, 1, 0)


def test_a_kill_at_the_leases_own_limit_is_a_memory_misfit() raises:
    var r = cluster(LoadConfig())
    r.set_curve("k", flat_ws(cores(10_000, 10_000), 2 * GIB), 5)
    var k = shape_key("k")
    for kill in range(2):
        var start = place(r, "k", warm(20_000, 2 * GIB))
        r.end(start, Outcome.Failed(Failure.OutOfMemory()))
        var retry = r.tick()
        assert_equal(len(retry), 1, "run again one rung up")
        var cost = lease_cost(r.s, retry[0].lease)
        assert_true(Bool(cost), "held")
        # The key floor of the first kill starts the second run at 16 GiB.
        var rung = 16 * GIB if kill == 0 else 32 * GIB
        assert_equal(cost.value().memory_bytes, rung, "charged flat at the rung")
        assert_equal(ahead(r, 5).memory_bytes, rung)
        r.finish(retry[0])
        if kill == 0:
            assert_runs(r, k, 0, 0, "kill 0")
        else:
            assert_runs(r, k, 0, 8, "kill 1")
    var c = load_counters(r.s)
    assert_equal(c.demotions_memory, UInt64(1))
    assert_equal(c.demotions_cpu, UInt64(0))
    assert_equal(c.profile_cpu, UInt64(2), "the retries were flat")
    assert_equal(c.profile_memory, UInt64(2), "the retries were flat")
    _ = place(r, "k", warm(20_000, 2 * GIB))
    assert_equal(ahead(r, 5).memory_bytes, 2 * GIB, "charged flat, which is its flat cost")
    c = load_counters(r.s)
    assert_equal(c.profile_cpu, UInt64(3))
    assert_equal(c.profile_memory, UInt64(2))


def test_a_working_set_above_the_curve_marks_the_run() raises:
    var r = cluster(LoadConfig())
    r.set_curve("w", flat_ws(cores(10_000, 10_000), 2 * GIB), 5)
    for _ in range(2):
        var start = place(r, "w", warm(20_000, 2 * GIB))
        reading_of(r, start.lease, 5_000, 3 * GIB, 1_000, 3 * GIB)
        r.finish(start)
    assert_runs(r, shape_key("w"), 0, 8)
    var c = load_counters(r.s)
    assert_equal(c.misfit_memory_minutes, UInt64(2))
    assert_equal(c.demotions_memory, UInt64(1))


def test_the_size_key_is_the_key_the_guard_judges_under() raises:
    var r = cluster(LoadConfig())
    r.set_curve("s1", flat_ws(cores(10_000, 10_000, 70_000), GIB), 5)
    r.set_curve("s2", flat_ws(cores(10_000, 10_000, 70_000), GIB), 5)
    var keys = List[String]()
    keys.append("s1")
    keys.append("s2")
    for key in keys:
        var operation = next_operation(r.s)
        set_size_key(r.s, operation, 99)
        _ = run(r, key, 40_000, _none())
    assert_runs(r, 99, 8, 0)
    assert_runs(r, shape_key("s1"), 0, 0)
    assert_runs(r, shape_key("s2"), 0, 0)


def _flat_30(mut r: Rig, key: String) raises -> Int:
    """Submits an action of `key` that books 1 core and 8 GiB and is predicted
    at 30 GiB; how many leases the next round starts."""
    _ = r.keyed(key, 1_000, 8 * GIB, warm(1_000, 30 * GIB))
    return len(r.tick())


def _guard(slack: Optional[UInt32]) -> LoadConfig:
    var config = LoadConfig()
    config.flat_memory_slack_permille = slack
    return config^


def test_the_flat_memory_guard_bounds_the_sum_of_flat_costs() raises:
    var on = Optional[UInt32](UInt32(250))
    var r = cluster(_guard(on))
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    assert_equal(_flat_30(r, "p1"), 1)
    assert_equal(_flat_30(r, "p2"), 1)
    assert_equal(_flat_30(r, "p3"), 0, "30 + 30 + 30 > 80")
    # Off: the curves alone decide.
    r = cluster(_guard(Optional[UInt32]()))
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    assert_equal(_flat_30(r, "p1"), 1)
    assert_equal(_flat_30(r, "p2"), 1)
    assert_equal(_flat_30(r, "p3"), 1)
    # A cold lease of 30 is charged flat and passes the guard (30 + 30 <= 80)...
    r = cluster(_guard(on))
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    assert_equal(_flat_30(r, "p1"), 1)
    _ = r.keyed("c1", 1_000, 8 * GIB, cold(1_000, 30 * GIB))
    assert_equal(len(r.tick()), 1)
    # ...and it counts in the sum: 30 + 30 + 30 > 80.
    assert_equal(_flat_30(r, "p2"), 0)
    # The same for a VM that books 40 GiB: 40 + 30 fits, 40 + 30 + 30 does not.
    r = Rig(_guard(on))
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    r.up_with("a", node().with_vms(2), caps("container").with_drivers(drivers^))
    r.set_clock("a", HOUR)
    r.baseline("a")
    r.window("a", 0, 0, List[LeaseId]())
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    var vm = r.request(LeaseKind.Vm, 4_000, 40 * GIB)
    vm.resources = vm.resources.with_vms(1)
    _ = r.submit(vm^)
    assert_equal(len(r.tick()), 1)
    assert_equal(_flat_30(r, "p1"), 1)
    assert_equal(_flat_30(r, "p2"), 0)


def _second(config: LoadConfig, flat: UInt64) raises -> Int:
    """A lease charged by a curve of 1 GiB beside a flat 30 GiB: how many of the
    second one, whose flat cost is `flat`, the next round starts."""
    var r = cluster(config)
    r.set_curve_all(flat_ws(cores(1_000), GIB), 5)
    _ = r.keyed("p1", 1_000, 8 * GIB, warm(1_000, 30 * GIB))
    assert_equal(len(r.tick()), 1)
    _ = r.keyed("p2", 1_000, 8 * GIB, warm(1_000, flat))
    return len(r.tick())


def test_the_flat_memory_guard_is_on_at_zero_slack_by_default() raises:
    assert_equal(_second(LoadConfig(), 34 * GIB), 1, "exactly C_mem")
    assert_equal(_second(LoadConfig(), 34 * GIB + 1), 0, "a byte over")
    assert_equal(
        _second(_guard(Optional[UInt32]()), 34 * GIB + 1),
        1,
        "the guard alone refused it",
    )


struct Tried(Movable):
    """A rig after one try of `_try_it`, and how many leases it placed."""

    var r: Rig
    var placed: Int

    def __init__(out self, var r: Rig, placed: Int):
        self.r = r^
        self.placed = placed


def _try_it(config: LoadConfig, life: Optional[UInt32]) raises -> Tried:
    """A lease `first` busy at 90 cores at minute 10, covered at age 0, and a
    lease of 30 cores of the key `short` (with the P90 of its wall minutes
    `life` if any): the rig after the round that may place it."""
    var r = cluster(config)
    r.set_curve("first", quiet_busy_at(10, 20), 5)
    var first = place(r, "first", warm(20_000, GIB))
    var covered = List[LeaseId]()
    covered.append(first.lease)
    var ages = List[LeaseAge]()
    ages.append(LeaseAge(first.lease, 0))
    r.window_clocked("a", 5_000, GIB, covered, ages, List[LeaseMinute]())
    if life:
        r.set_life("short", life.value())
    _ = r.keyed("short", 1_000, 8 * GIB, warm(30_000, GIB))
    var placed = len(r.tick())
    return Tried(r^, placed)


def test_a_charge_can_end_at_the_expected_life() raises:
    # The default: 2 minutes past the key's P90 life.
    var ending = LoadConfig()
    var off = LoadConfig()
    off.expected_life_delta_minutes = Optional[UInt32]()
    var three = Optional[UInt32](UInt32(3))
    var tried = _try_it(ending, three)
    assert_equal(tried.placed, 1, "gone by minute 5: 90 at minute 10 is alone")
    assert_equal(
        ahead(tried.r, 4).cpu_millis,
        UInt64(15_000 + 30_000),
        "charged for its life, 3 + 2 minutes",
    )
    assert_equal(ahead(tried.r, 5).cpu_millis, UInt64(15_000))
    assert_equal(ahead(tried.r, 10).cpu_millis, UInt64(90_000))
    assert_equal(ahead(tried.r, 31).cpu_millis, UInt64(15_000), "the H+ slot")
    assert_equal(ahead(tried.r, 4).memory_bytes, 2 * GIB)
    assert_equal(ahead(tried.r, 5).memory_bytes, GIB, "its memory ends with it")
    assert_equal(_try_it(off, three).placed, 0, "off: 90 + 30 > 110")
    assert_equal(
        _try_it(ending, Optional[UInt32]()).placed,
        0,
        "no life known: charged as before",
    )
    # Covered and older than its life: the present minute is still charged, the next not.
    var again = _try_it(ending, three)
    var leases = again.r.held("a")
    var ages = List[LeaseAge]()
    for lease in leases:
        ages.append(LeaseAge(lease, 6))
    again.r.window_clocked("a", 5_000, GIB, leases, ages, List[LeaseMinute]())
    # The first lease is at minute 6 of its curve (quiet, floored); the short one is
    # over its life: 30 cores (the covered floor of 30) now, none after.
    assert_equal(ahead(again.r, 0).cpu_millis, UInt64(15_000 + 30_000))
    assert_equal(ahead(again.r, 1).cpu_millis, UInt64(15_000))
    assert_equal(ahead(again.r, 4).cpu_millis, UInt64(90_000), "minute 10 of the first lease")


def test_an_expected_life_ends_a_curve_too() raises:
    var ending = LoadConfig()
    ending.expected_life_delta_minutes = Optional[UInt32](UInt32(2))
    var r = cluster(ending)
    r.set_curve("first", quiet_busy_at(10, 20), 5)
    r.set_curve("early", quiet_busy_at(10, 20), 5)
    r.set_life("early", 3)
    var first = place(r, "first", warm(20_000, GIB))
    var covered = List[LeaseId]()
    covered.append(first.lease)
    var ages = List[LeaseAge]()
    ages.append(LeaseAge(first.lease, 0))
    r.window_clocked("a", 5_000, GIB, covered, ages, List[LeaseMinute]())
    _ = r.keyed("early", 1_000, 8 * GIB, warm(20_000, GIB))
    assert_equal(len(r.tick()), 1, "90 + 90 at minute 10 but one has ended")
    assert_equal(ahead(r, 10).cpu_millis, UInt64(90_000))


def test_the_booked_rule_reads_no_curve() raises:
    var off = LoadConfig()
    off.mode = PlacementLoad.Off
    var r = cluster(off)
    r.set_curve("p", flat_ws(cores(10_000, 90_000), GIB), 5)
    _ = place(r, "p", warm(20_000, 2 * GIB))
    assert_equal(ahead(r, 1).cpu_millis, UInt64(20_000))
    assert_equal(ahead(r, 1).memory_bytes, 2 * GIB)


def _two_workers(mut r: Rig) raises:
    """Registers the workers `a` and `b`, each having measured."""
    var names = List[String]()
    names.append("a")
    names.append("b")
    for name in names:
        r.up(name, node())
        r.set_clock(name, HOUR)
        r.baseline(name)
        r.window(name, 0, 0, List[LeaseId]())


def _assert_hold(got: Optional[WorkerId], name: String, msg: String = "") raises:
    assert_true(Bool(got), msg)
    assert_true(got.value() == w(name), msg)


def _hold(profile: Bool) raises -> Optional[WorkerId]:
    """The worker a blocked head holds when the profile switches are `profile`."""
    var config = LoadConfig()
    config.profile = profile
    config.profile_memory = profile
    var r = Rig(config)
    _two_workers(r)
    _ = r.keyed("ha", 1_000, 8 * GIB, warm(60_000, 40 * GIB))
    _ = r.keyed("hb", 1_000, 8 * GIB, warm(20_000, 55 * GIB))
    assert_equal(len(r.tick()), 2)
    assert_equal(len(r.held("a")), 1)
    r.set_curve("head", flat_ws(cores(10_000, 10_000, 10_000, 100_000), GIB), 5)
    var head = r.keyed("head", 1_000, 8 * GIB, warm(56_000, 20 * GIB))
    assert_equal(len(r.tick()), 0)
    return head_hold(r.s, head)


def test_a_blocked_head_holds_the_worker_by_its_charge_now() raises:
    _assert_hold(_hold(False), "a", "flat: a 1.16 against b 1.17")
    _assert_hold(_hold(True), "b", "by the charge now: a 1.02 against b 0.88")


def test_a_blocked_head_holds_the_worker_by_its_memory_now() raises:
    var r = Rig(LoadConfig())
    _two_workers(r)
    _ = r.keyed("ha", 1_000, GIB, warm(60_000, 40 * GIB))
    _ = r.keyed("hb", 1_000, GIB, warm(20_000, 55 * GIB))
    assert_equal(len(r.tick()), 2)
    assert_equal(len(r.held("a")), 1)
    var points = List[Point]()
    points.append(Point(30_000, 38 * GIB))
    points.append(Point(30_000, GIB))
    points.append(Point(30_000, GIB))
    points.append(Point(100_000, GIB))
    r.set_curve("head", points^, 5)
    var head = r.keyed("head", 1_000, GIB, warm(30_000, 38 * GIB))
    assert_equal(len(r.tick()), 0)
    _assert_hold(head_hold(r.s, head), "a")


def test_a_blocked_head_holds_the_worker_by_its_cores_now() raises:
    var config = LoadConfig()
    config.expected_life_delta_minutes = Optional[UInt32](UInt32(0))
    var r = Rig(config)
    _two_workers(r)
    _ = r.keyed("ha", 1_000, GIB, warm(45_000, 29 * GIB))
    _ = r.keyed("hb", 1_000, GIB, warm(70_000, 10 * GIB))
    assert_equal(len(r.tick()), 2)
    assert_equal(len(r.held("a")), 1, "45 + 70 cores is over the limit")
    r.set_life("head", 1)
    var head = r.keyed("head", 1_000, GIB, warm(60_000, 38 * GIB))
    assert_equal(len(r.tick()), 0)
    _assert_hold(head_hold(r.s, head), "a")


def main() raises:
    test_the_flat_memory_guard_holds_a_flat_charged_lease_too()
    test_a_kill_at_the_leases_own_limit_is_a_memory_misfit()
    test_a_working_set_above_the_curve_marks_the_run()
    test_the_size_key_is_the_key_the_guard_judges_under()
    test_the_flat_memory_guard_bounds_the_sum_of_flat_costs()
    test_the_flat_memory_guard_is_on_at_zero_slack_by_default()
    test_a_charge_can_end_at_the_expected_life()
    test_an_expected_life_ends_a_curve_too()
    test_the_booked_rule_reads_no_curve()
    test_a_blocked_head_holds_the_worker_by_its_charge_now()
    test_a_blocked_head_holds_the_worker_by_its_memory_now()
    test_a_blocked_head_holds_the_worker_by_its_cores_now()
    print("test_admission_profile_guard_b: PASS")
