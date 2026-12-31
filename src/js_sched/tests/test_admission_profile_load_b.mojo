# =============================================================================
# test_admission_profile_load_b.mojo: admission by per-minute profiles through
# the scheduler's public inputs: which leases stay flat, the two switches, and
# the figures the score reads.
#
# The port of the last eleven tests of crates/js-sched/tests/admission_profile.rs
# under their Rust names: minutes_of_strangers_and_of_flat_leases_change_nothing,
# profiles_admit_what_the_flat_rule_refuses_and_the_switch_turns_them_off,
# the_memory_switch_is_apart_from_the_cpu_one,
# the_cpu_switch_is_apart_from_the_memory_one,
# with_both_switches_off_the_curves_change_nothing,
# cold_young_empty_retried_and_unpredicted_leases_are_charged_flat,
# a_worker_charged_by_prediction_alone_charges_flat,
# a_vm_is_charged_what_it_books_whatever_curve_its_key_has,
# an_action_at_the_whole_hosts_memory_is_charged_flat,
# a_recovered_lease_is_charged_flat and
# the_score_reads_the_load_and_the_charge_by_slot. The first eleven are in
# test_admission_profile_load_a.
#
# Differences from the Rust tests: the curves are those of the rig's scheduler
# (`Rig.set_curve`, `Rig.set_curve_all`), which a recovered scheduler takes by
# copy; `busy_pair` answers its count through `busy_pair_placed`; a slot is an
# `Int` and a charge is read with `assert_charge`; the run of
# `with_both_switches_off_the_curves_change_nothing` is the struct `_Run`.
#
# Catches: a minute record for a stranger or a flat lease being counted or
# changing a charge; the profile layer not letting two leases whose busy minutes
# differ share a worker, and the switches not restoring the flat rule; the memory
# switch turning the CPU profile off, or the CPU switch the memory one; both off
# not being the flat rule exactly; a cold key, a young key, an empty curve, a
# retry or an unpredicted lease charged by a curve; a worker charged by
# prediction alone, a VM, an action at the whole host's memory or a recovered
# lease charged by a curve; the score's figures not being the predicate's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import LoadCounters
from js_sched.admission.profile import HORIZON_MINUTES
from js_sched.input import Event
from js_sched.load import Charge, H_PLUS
from js_sched.scheduler.core import Scheduler, with_curves, with_load_config
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import (
    charge_at,
    charged_ahead,
    lease_cost,
    load_at,
    load_counters,
    request,
    set_cost,
)
from js_sched.testing_load import (
    GIB,
    HOUR,
    LeaseAge,
    Point,
    Rig,
    ahead,
    caps,
    cluster,
    cluster_on,
    cold,
    flat_ws,
    minute,
    node,
    place,
    quiet_busy_at,
    w,
    warm,
)
from js_sched.testing_profile_load import (
    assert_ahead,
    assert_charge,
    busy_pair_placed,
    cores,
    gib_points,
    ids,
)
from js_types.sched import (
    Failure,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Resources,
    WaiterId,
    WorkKey,
)
from js_types.sched.usage import LeaseMinute


def _age(lease: LeaseId, age: UInt32) -> List[LeaseAge]:
    """The one lease `lease` at `age` whole minutes."""
    var out = List[LeaseAge]()
    out.append(LeaseAge(lease, age))
    return out^


def _off() -> LoadConfig:
    """Both profile switches off."""
    var c = LoadConfig()
    c.profile = False
    c.profile_memory = False
    return c^


def test_minutes_of_strangers_and_of_flat_leases_change_nothing() raises:
    var r = cluster(LoadConfig())
    var flat = place(r, "flat", warm(1_000, 2 * GIB))
    var seen = List[LeaseMinute]()
    seen.append(minute(flat.lease, 0, 9_000, 30 * GIB))
    seen.append(minute(LeaseId.new(9, 9), 0, 9_000, 30 * GIB))
    r.window_clocked("a", 2_000, 3 * GIB, ids(flat.lease), _age(flat.lease, 1), seen)
    var c = load_counters(r.s)
    assert_equal(c.misfit_cpu_minutes, 0)
    assert_equal(c.misfit_memory_minutes, 0)
    # The working set, not a held floor of 30.
    assert_equal(ahead(r, 3).memory_bytes, 3 * GIB)


def test_profiles_admit_what_the_flat_rule_refuses_and_the_switch_turns_them_off() raises:
    var placed = 0
    var r = busy_pair_placed(LoadConfig(), 56_000, placed)
    assert_equal(placed, 2)
    var c = load_counters(r.s)
    assert_equal(c.profile_cpu, 2)
    assert_equal(c.profile_memory, 2)
    var r2 = busy_pair_placed(_off(), 56_000, placed)
    # The flat rule: 56 + 56 > 110.
    assert_equal(placed, 1)
    var c2 = load_counters(r2.s)
    assert_equal(c2.profile_cpu, 0)
    assert_equal(c2.profile_memory, 0)
    # A key with a curve charged flat is counted.
    assert_equal(c2.curve_flat, 1)


def test_the_memory_switch_is_apart_from_the_cpu_one() raises:
    var mem = LoadConfig()
    mem.profile_memory = False
    var placed = 0
    var r = busy_pair_placed(mem, 56_000, placed)
    # CPU is still by curve.
    assert_equal(placed, 2)
    var c = load_counters(r.s)
    assert_equal(c.profile_cpu, 2)
    assert_equal(c.profile_memory, 0)
    var r2 = cluster_on(mem, Resources.new(100_000, 15 * GIB))
    r2.set_curve("m1", gib_points(1_000, 2, 8, 8, 1), 5)
    r2.set_curve("m2", gib_points(1_000, 2, 8, 8, 1), 5)
    var first = place(r2, "m1", warm(1_000, 8 * GIB))
    r2.window_clocked("a", 1_000, GIB, ids(first.lease), _age(first.lease, 3), List[LeaseMinute]())
    _ = r2.keyed("m2", 1_000, 8 * GIB, warm(1_000, 8 * GIB))
    # Memory held flat: 8 + 8 > 15 for good.
    assert_equal(len(r2.tick()), 0)
    assert_equal(ahead(r2, 9).memory_bytes, 8 * GIB)


def test_the_cpu_switch_is_apart_from_the_memory_one() raises:
    # The node guard on flat memory is off: the flat 8 + 8 > 15 would refuse the
    # second.
    var cpu_off = LoadConfig()
    cpu_off.profile = False
    cpu_off.flat_memory_slack_permille = Optional[UInt32]()
    var placed = 0
    var r = busy_pair_placed(cpu_off, 56_000, placed)
    # CPU is flat: 56 + 56 > 110.
    assert_equal(placed, 1)
    var c = load_counters(r.s)
    assert_equal(c.profile_cpu, 0)
    assert_equal(c.profile_memory, 1)
    var r2 = cluster_on(cpu_off, Resources.new(100_000, 15 * GIB))
    r2.set_curve("m1", gib_points(1_000, 2, 8, 8, 1), 5)
    r2.set_curve("m2", gib_points(1_000, 2, 8, 8, 1), 5)
    var first = place(r2, "m1", warm(1_000, 8 * GIB))
    r2.window_clocked("a", 1_000, GIB, ids(first.lease), _age(first.lease, 3), List[LeaseMinute]())
    # Past its peak: the curve's tail.
    assert_equal(ahead(r2, 9).memory_bytes, GIB)
    _ = r2.keyed("m2", 1_000, 8 * GIB, warm(1_000, 8 * GIB))
    # Memory by curve: 1 + 8 <= 15.
    assert_equal(len(r2.tick()), 1)


struct _Run(Movable):
    """What six actions do on a worker: how many one round placed each, what
    `a` is charged at each of 40 minutes, and the counters."""

    var placed: List[Int]
    var charges: List[Charge]
    var counters: LoadCounters

    def __init__(out self, with_curves: Bool) raises:
        """Runs the six actions, with a curve for every key or none."""
        var r = cluster(_off())
        if with_curves:
            r.set_curve_all(flat_ws(cores(10_000, 90_000, 10_000), 4 * GIB), 5)
        self.placed = List[Int]()
        for i in range(6):
            _ = r.keyed("k" + String(i), 1_000, 8 * GIB, warm(30_000, 6 * GIB))
            self.placed.append(len(r.tick()))
        self.charges = List[Charge]()
        for m in range(40):
            self.charges.append(ahead(r, UInt32(m)))
        self.counters = load_counters(r.s)
        self.counters.curve_flat = 0


def test_with_both_switches_off_the_curves_change_nothing() raises:
    var with_curves = _Run(True)
    var without = _Run(False)
    assert_equal(len(with_curves.placed), len(without.placed))
    for i in range(len(with_curves.placed)):
        assert_equal(with_curves.placed[i], without.placed[i])
    for m in range(40):
        assert_true(with_curves.charges[m] == without.charges[m])
    assert_true(with_curves.counters == without.counters)


def test_cold_young_empty_retried_and_unpredicted_leases_are_charged_flat() raises:
    var r = cluster(LoadConfig())
    r.set_curve("cold", flat_ws(cores(10_000, 90_000), GIB), 5)
    r.set_curve("young", flat_ws(cores(10_000, 90_000), GIB), 2)
    r.set_curve("empty", List[Point](), 5)
    r.set_curve("none", flat_ws(cores(10_000, 90_000), GIB), 5)
    _ = r.keyed("cold", 1_000, 8 * GIB, cold(20_000, 4 * GIB))
    var cold_start = r.tick()[0].copy()
    _ = place(r, "young", warm(20_000, 2 * GIB))
    _ = place(r, "empty", warm(20_000, 2 * GIB))
    var q = r.request(LeaseKind.Action, 20_000, 8 * GIB)
    q.key = WorkKey.new("load", "none")
    _ = r.submit(q^)
    assert_equal(len(r.tick()), 1)
    var c = load_counters(r.s)
    assert_equal(c.admitted, 4)
    assert_equal(c.profile_cpu, 0)
    assert_equal(c.profile_memory, 0)
    assert_equal(c.curve_flat, 4)
    # Flat at every minute: 20 + 20 + 20 + 20 (the unpredicted one is its
    # request's cores).
    for m in [0, 1, 2, 31]:
        assert_equal(ahead(r, UInt32(m)).cpu_millis, 80_000)
    # A retry: the cold lease is killed at its limit and runs again one rung up,
    # flat, though its key now has a curve.
    r.set_curve("cold", flat_ws(cores(10_000, 90_000), GIB), 5)
    r.end(cold_start, Outcome.Failed(Failure.OutOfMemory()))
    set_cost(r.s, cold_start.operation, warm(20_000, 2 * GIB))
    var again = r.tick()
    assert_equal(len(again), 1)
    # A retry is charged flat.
    assert_equal(load_counters(r.s).profile_cpu, 0)
    var cost = lease_cost(r.s, again[0].lease)
    assert_true(Bool(cost))
    # At the rung.
    assert_equal(cost.value().memory_bytes, 16 * GIB)


def test_a_worker_charged_by_prediction_alone_charges_flat() raises:
    var r = Rig(LoadConfig())
    r.up("a", node())
    r.set_curve("p", flat_ws(cores(10_000, 90_000), GIB), 5)
    _ = place(r, "p", warm(20_000, 2 * GIB))
    for m in [0, 1, 2, 31]:
        assert_ahead(r, UInt32(m), 20_000, 2 * GIB)
    var c = load_counters(r.s)
    assert_equal(c.admitted_fallback, 1)
    assert_equal(c.profile_cpu, 0)
    assert_equal(c.curve_flat, 1)
    assert_false(Bool(charged_ahead(r.s, w("nobody"), 0)))


def test_a_vm_is_charged_what_it_books_whatever_curve_its_key_has() raises:
    var r = Rig(LoadConfig())
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    r.up_with("a", node().with_vms(2), caps("container").with_drivers(drivers))
    r.set_clock("a", HOUR)
    r.baseline("a")
    r.window("a", 0, 0, List[LeaseId]())
    r.set_curve_all(flat_ws(cores(1_000, 1_000), GIB), 5)
    var vm = r.request(LeaseKind.Vm, 4_000, 16 * GIB)
    vm.resources = vm.resources.with_vms(1)
    _ = r.submit(vm^)
    assert_equal(len(r.tick()), 1)
    assert_ahead(r, 0, 4_000, 16 * GIB)
    assert_ahead(r, 31, 4_000, 16 * GIB)


def test_an_action_at_the_whole_hosts_memory_is_charged_flat() raises:
    var flat_guard = LoadConfig()
    flat_guard.flat_memory_slack_permille = Optional[UInt32](250)
    var r = cluster(flat_guard)
    r.set_curve("whole", flat_ws(cores(10_000, 90_000), GIB), 5)
    _ = r.keyed("whole", 1_000, 64 * GIB, warm(20_000, 64 * GIB))
    assert_equal(len(r.tick()), 1)
    # Flat, not the curve's 90 cores.
    assert_equal(ahead(r, 1).cpu_millis, 20_000)
    assert_equal(load_counters(r.s).profile_cpu, 0)


def test_a_recovered_lease_is_charged_flat() raises:
    var r = cluster(LoadConfig())
    r.set_curve("p", flat_ws(cores(10_000, 90_000), GIB), 5)
    var start = place(r, "p", warm(20_000, 2 * GIB))
    var operation = start.operation
    var req = request(r.s, operation).value().copy()
    var cost = lease_cost(r.s, start.lease)
    var again = Rig(LoadConfig())
    again.s = Scheduler(2)
    with_load_config(again.s, LoadConfig())
    with_curves(again.s, r.s.curves.copy())
    var operations = List[Recovered]()
    operations.append(
        Recovered(
            operation,
            req^,
            WaiterId(value=0),
            Optional[RecoveredLease](RecoveredLease(start.lease, w("a"), cost^)),
            0,
            Optional[Fate](),
        )
    )
    recover(again.s, 2, OperationId(value=operation.value + 1), 0, operations^)
    again.up("a", node())
    again.set_clock("a", HOUR)
    again.baseline("a")
    again.window_clocked(
        "a", 0, 0, ids(start.lease), _age(start.lease, 0), List[LeaseMinute]()
    )
    # Covered, a clock, a curve for its key: flat all the same.
    for m in [0, 1, 2, 31]:
        assert_ahead(again, UInt32(m), 20_000, 2 * GIB)


def test_the_score_reads_the_load_and_the_charge_by_slot() raises:
    var r = cluster(LoadConfig())
    r.set_curve("held", quiet_busy_at(5, 14), 5)
    var first = place(r, "held", warm(20_000, GIB))
    r.window_clocked("a", 5_000, GIB, ids(first.lease), _age(first.lease, 0), List[LeaseMinute]())
    var a = w("a")
    for slot in range(0, H_PLUS + 1):
        var got = load_at(r.s, a, slot)
        assert_true(Bool(got))
        assert_true(got.value() == ahead(r, UInt32(slot)))
    assert_equal(load_at(r.s, a, 4).value().cpu_millis, 15_000)
    # The busy minute.
    assert_equal(load_at(r.s, a, 5).value().cpu_millis, 90_000)

    # A curve of 10, 60 and 10 cores and 1, 4 and 1 GiB; predicted at 20 cores (a
    # floor of 15). Not yet running, so its first two minutes are the larger of
    # minutes 0 and 1.
    var pts = List[Point]()
    pts.append(Point(10_000, GIB))
    pts.append(Point(60_000, 4 * GIB))
    pts.append(Point(10_000, GIB))
    r.set_curve("curved", pts, 5)
    var curved = r.keyed("curved", 1_000, GIB, warm(20_000, 4 * GIB))
    var flat = r.keyed("flat", 1_000, GIB, warm(20_000, 2 * GIB))
    # A worker with no measurement charges every lease flat, at least a core.
    r.up("n", node())
    r.set_curve("small", pts, 5)
    var small = r.keyed("small", 1_000, GIB, warm(500, GIB))
    # An action asking for the whole host's memory runs alone and is charged flat.
    r.set_curve("whole", pts, 5)
    var whole = r.keyed("whole", 1_000, 64 * GIB, warm(20_000, 4 * GIB))
    assert_charge(charge_at(r.s, whole, a, 0), 20_000, 4 * GIB)
    assert_charge(charge_at(r.s, curved, a, 0), 60_000, 4 * GIB)
    assert_charge(charge_at(r.s, curved, a, 1), 60_000, 4 * GIB)
    assert_charge(charge_at(r.s, curved, a, 2), 15_000, GIB)
    assert_charge(charge_at(r.s, curved, a, Int(HORIZON_MINUTES)), 15_000, GIB)
    assert_charge(charge_at(r.s, curved, a, H_PLUS), 15_000, GIB)

    for slot in range(0, H_PLUS + 1):
        assert_charge(charge_at(r.s, flat, a, slot), 20_000, 2 * GIB)
    assert_false(Bool(charge_at(r.s, flat, a, H_PLUS + 1)))
    assert_false(Bool(load_at(r.s, a, H_PLUS + 1)))
    assert_false(Bool(charge_at(r.s, OperationId(value=999), a, 0)))
    assert_false(Bool(charge_at(r.s, flat, w("nobody"), 0)))
    assert_false(Bool(load_at(r.s, w("nobody"), 0)))

    for slot in range(0, H_PLUS + 1):
        assert_charge(charge_at(r.s, small, w("n"), slot), 1_000, GIB)


def main() raises:
    test_minutes_of_strangers_and_of_flat_leases_change_nothing()
    test_profiles_admit_what_the_flat_rule_refuses_and_the_switch_turns_them_off()
    test_the_memory_switch_is_apart_from_the_cpu_one()
    test_the_cpu_switch_is_apart_from_the_memory_one()
    test_with_both_switches_off_the_curves_change_nothing()
    test_cold_young_empty_retried_and_unpredicted_leases_are_charged_flat()
    test_a_worker_charged_by_prediction_alone_charges_flat()
    test_a_vm_is_charged_what_it_books_whatever_curve_its_key_has()
    test_an_action_at_the_whole_hosts_memory_is_charged_flat()
    test_a_recovered_lease_is_charged_flat()
    test_the_score_reads_the_load_and_the_charge_by_slot()
    print("test_admission_profile_load_b: PASS")
