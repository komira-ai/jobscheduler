# =============================================================================
# test_admission_horizon.mojo: the predicate over the horizon: `cpu_left`,
# `mem_left`, `new_charge`, `refusal` and `flat_memory_refusal`.
#
# crates/js-sched/src/admission/horizon.rs has no test of its own; its two
# behaviours are tested through `WorkerLoad` in ledger_tests.rs and ported in
# test_admission_ledger.mojo (`leases_placed_before_a_reading_are_added_to_the_
# window_before_it` for `cpu_left`, `the_horizon_skips_its_memory_inequality_on_
# a_memory_judged_worker` for `refusal`). Every test here is added to reach each
# line and branch of horizon.mojo with the sums set directly.
#
# Catches: a measurement that counts at a later slot, a seen lease added to the
# measurement instead of the window before it, a VM left out of a sum, a new
# lease charged by profile on a worker charged by prediction, a profile figure
# above the worker, a CPU or memory inequality judged when the caller judges it,
# judged at the wrong slot, the wrong side of its boundary, or reporting the
# wrong figures, and a flat-memory guard that is on when it is off or off when
# it is on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Charge, LoadConfig
from js_sched.admission.horizon import (
    cpu_left,
    flat_memory_refusal,
    mem_left,
    new_charge,
    refusal,
)
from js_sched.admission.profile import Choice, Profile
from js_sched.admission.totals import Left, Totals
from js_sched.refusal import Refusal, RefusalKind
from js_types.sched import Resources
from js_types.sched.usage import Curve, LeaseCost, MinutePoint

comptime GIB: UInt64 = 1 << 30


def _eq(got: UInt64, want: UInt64) raises:
    assert_equal(got, want)


def _cost(cpu: UInt64, mem: UInt64) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=mem,
        limit_bytes=mem,
        cold=False,
        retry=False,
        key_hash=0,
    )


def _left(
    measured: UInt64,
    before: UInt64,
    working_set: UInt64,
    fallback: Bool,
    floor_cpu: UInt64,
) -> Left:
    return Left(
        cpu=0,
        mem=0,
        fallback=fallback,
        floor_cpu=floor_cpu,
        measured=measured,
        before=before,
        working_set=working_set,
    )


def _fresh(measured: UInt64) -> Left:
    return _left(measured, 0, 0, False, 0)


def _curved() raises -> Optional[Profile]:
    """A profile of a lease of `_cost(20_000, 2 GiB)` charged by a curve of
    cores 10 then 60 and working set 4 GiB then 1 GiB; a new lease is charged
    60 cores at every slot and 4 GiB at slot 0, then 1 GiB."""
    var points = List[MinutePoint]()
    points.append(MinutePoint(cores_milli=10_000, working_set_bytes=4 * GIB))
    points.append(MinutePoint(cores_milli=60_000, working_set_bytes=GIB))
    return Optional[Profile](
        Profile.new(
            Choice(
                curve=Optional[Curve](Curve.new(points^, 5)),
                cpu=True,
                mem=True,
                demoted_cpu=False,
                demoted_mem=False,
                life=Optional[UInt32](),
                floor_permille=750,
                guard_key=1,
            ),
            _cost(20_000, 2 * GIB),
        )
    )


def _lived(cost: LeaseCost, life: UInt32) -> Optional[Profile]:
    """A flat profile of a lease of `cost` charged for `life` minutes."""
    return Optional[Profile](
        Profile.new(
            Choice(
                curve=Optional[Curve](),
                cpu=True,
                mem=True,
                demoted_cpu=False,
                demoted_mem=False,
                life=Optional[UInt32](life),
                floor_permille=750,
                guard_key=1,
            ),
            cost,
        )
    )


def _some(o: Optional[UInt64], v: UInt64) -> Bool:
    return Bool(o) and o.value() == v


def _refused(
    r: Optional[Refusal],
    kind: RefusalKind,
    counted: UInt64,
    new: UInt64,
    limit: UInt64,
) raises:
    assert_true(Bool(r))
    var got = r.value()
    assert_true(got.kind == kind)
    _eq(got.counted, counted)
    _eq(got.new, new)
    _eq(got.limit, limit)
    assert_false(Bool(got.terms))


# The sums of the ported test: a covered lease of 30 cores, uncovered leases of
# 160 cores of which 80 are unseen, and a VM of 10 cores.
def _sums() -> Totals:
    var t = Totals()
    t.cpu_covered = 30_000
    t.cpu_uncovered = 160_000
    t.cpu_unseen = 80_000
    t.vm_cpu = 10_000
    return t^


# ---- cpu_left -------------------------------------------------------------


# Catches: slot 0 taking the measurement as the covered charge's floor only (the
# larger of covered and before), the seen leases added to the measurement
# rather than to that larger figure, the unseen leases or the VMs left out, and
# any of the three comparisons flipped. Seen is 80 cores, unseen 80, VM 10.
def test_cpu_at_slot_zero_adds_the_seen_leases_to_the_larger_of_before_and_covered() raises:
    var t = _sums()
    var cfg = LoadConfig()
    # The covered charge is above the window before.
    _eq(cpu_left(t, 0, 30_000, 0, cfg), 30_000 + 80_000 + 80_000 + 10_000)
    # The window before is above it.
    _eq(cpu_left(t, 0, 60_000, 50_000, cfg), 50_000 + 80_000 + 80_000 + 10_000)
    # The measurement is above both: it holds the seen leases' use.
    _eq(cpu_left(t, 0, 150_000, 10_000, cfg), 150_000 + 80_000 + 10_000)
    # The measurement at the figure it is compared with is either way.
    _eq(cpu_left(t, 0, 110_000, 0, cfg), 110_000 + 80_000 + 10_000)
    _eq(cpu_left(t, 0, 110_001, 0, cfg), 110_001 + 80_000 + 10_000)
    _eq(cpu_left(t, 0, 0, 30_000, cfg), 30_000 + 80_000 + 80_000 + 10_000)


# Catches: a measurement or the window before counted at a later slot, where
# only the curves count: the sum of the covered, the uncovered and the VMs.
def test_cpu_at_a_later_slot_is_the_covered_plus_the_uncovered_plus_the_vms() raises:
    var t = _sums()
    var cfg = LoadConfig()
    _eq(cpu_left(t, 1, 150_000, 10_000, cfg), 30_000 + 160_000 + 10_000)
    _eq(cpu_left(t, 5, 150_000, 10_000, cfg), 200_000)
    _eq(cpu_left(t, 31, 0, 0, cfg), 200_000)


# Catches: more unseen than uncovered (a sum not rebuilt yet) read as a wrapped
# figure.
def test_cpu_at_slot_zero_with_more_unseen_than_uncovered_has_no_seen_part() raises:
    var t = Totals()
    t.cpu_uncovered = 10
    t.cpu_unseen = 50
    _eq(cpu_left(t, 0, 7, 0, LoadConfig()), 57)


# Catches: the floor missing from the covered part, or the lanes read at the
# wrong slot.
def test_cpu_reads_the_lanes_and_the_floor_at_its_slot() raises:
    var t = Totals()
    t.cpu_covered = 1_000
    t.lanes.cpu_cov_c.set(4, 500)
    t.lanes.cpu_unc.set(4, 9_000)
    var cfg = LoadConfig()
    cfg.cpu_floor_permille = 750
    _eq(cpu_left(t, 4, 0, 0, cfg), 750 + 500 + 9_000)
    _eq(cpu_left(t, 3, 0, 0, cfg), 750)
    _eq(cpu_left(t, 0, 0, 0, cfg), 750)


# Catches: a wrap where the sums are above the largest figure.
def test_cpu_left_saturates() raises:
    var t = Totals()
    t.cpu_covered = UInt64.MAX
    t.cpu_uncovered = UInt64.MAX
    t.vm_cpu = 5
    _eq(cpu_left(t, 0, UInt64.MAX, UInt64.MAX, LoadConfig()), UInt64.MAX)
    _eq(cpu_left(t, 2, 0, 0, LoadConfig()), UInt64.MAX)


# ---- mem_left -------------------------------------------------------------


# Catches: the working set added to every lease's memory instead of to the
# uncovered leases', the larger of the two not taken, the VMs left out.
def test_memory_is_the_larger_of_the_predictions_and_the_working_set_plus_the_uncovered() raises:
    var t = Totals()
    t.mem_covered = 2 * GIB
    t.mem_uncovered = 3 * GIB
    t.vm_mem = GIB
    _eq(mem_left(t, 0, GIB), 5 * GIB + GIB)
    _eq(mem_left(t, 0, 2 * GIB), 5 * GIB + GIB)
    _eq(mem_left(t, 0, 4 * GIB), 7 * GIB + GIB)
    _eq(mem_left(t, 0, 0), 6 * GIB)


# Catches: the memory read at the wrong slot, or a wrap.
def test_memory_reads_its_lanes_at_the_slot_and_saturates() raises:
    var t = Totals()
    t.mem_covered = 10
    t.lanes.timed_mem_cov = 10
    t.lanes.mem_all.set(6, 50)
    t.lanes.mem_unc.set(6, 20)
    _eq(mem_left(t, 6, 0), 50)
    _eq(mem_left(t, 6, 40), 60)
    _eq(mem_left(t, 0, 0), 0)
    var big = Totals()
    big.mem_covered = UInt64.MAX
    big.vm_mem = 1
    _eq(mem_left(big, 0, 0), UInt64.MAX)


# ---- new_charge -----------------------------------------------------------


# Catches: a new lease with no profile charged less than the floor of the
# worker, or the floor charged over a larger prediction; memory not its own.
def test_a_new_lease_with_no_profile_is_charged_flat_with_the_floor() raises:
    var capacity = Resources.new(100_000, 64 * GIB)
    var left = _left(0, 0, 0, False, 1_000)
    var low = new_charge(_cost(500, 3 * GIB), Optional[Profile](), left, capacity, 5)
    assert_true(low == Charge(cpu_millis=1_000, memory_bytes=3 * GIB))
    var high = new_charge(_cost(1_500, 3 * GIB), Optional[Profile](), left, capacity, 0)
    assert_true(high == Charge(cpu_millis=1_500, memory_bytes=3 * GIB))


# Catches: a profile's figure read at the wrong slot, or not clamped to the
# worker in either resource (a figure at the worker's capacity is not cut).
def test_a_new_lease_with_a_profile_is_charged_its_figure_at_the_slot_clamped_to_the_worker() raises:
    var left = _fresh(0)
    var roomy = Resources.new(100_000, 64 * GIB)
    var at0 = new_charge(_cost(20_000, 2 * GIB), _curved(), left, roomy, 0)
    assert_true(at0 == Charge(cpu_millis=60_000, memory_bytes=4 * GIB))
    var at5 = new_charge(_cost(20_000, 2 * GIB), _curved(), left, roomy, 5)
    assert_true(at5 == Charge(cpu_millis=60_000, memory_bytes=GIB))
    var exact = Resources.new(60_000, 4 * GIB)
    var kept = new_charge(_cost(20_000, 2 * GIB), _curved(), left, exact, 0)
    assert_true(kept == Charge(cpu_millis=60_000, memory_bytes=4 * GIB))
    var small = Resources.new(50_000, 3 * GIB)
    var cut = new_charge(_cost(20_000, 2 * GIB), _curved(), left, small, 0)
    assert_true(cut == Charge(cpu_millis=50_000, memory_bytes=3 * GIB))


# Catches: a worker charged by prediction alone charging a lease by its profile.
def test_a_worker_charged_by_prediction_charges_a_lease_flat_whatever_its_profile() raises:
    var capacity = Resources.new(100_000, 64 * GIB)
    var left = _left(0, 0, 0, True, 1_000)
    var got = new_charge(_cost(20_000, 2 * GIB), _curved(), left, capacity, 0)
    assert_true(got == Charge(cpu_millis=20_000, memory_bytes=2 * GIB))


# ---- refusal --------------------------------------------------------------


# Catches: a lease that fits refused, and the refusal not empty.
def test_a_lease_that_fits_at_every_slot_is_not_refused() raises:
    var capacity = Resources.new(8_000, 8 * GIB)
    var r = refusal(
        Totals(),
        _cost(1_000, GIB),
        Optional[Profile](),
        _fresh(0),
        capacity,
        LoadConfig(),
        False,
        False,
    )
    assert_false(Bool(r))


# Catches: the CPU limit not `C * (1 + s)`, the comparison at its boundary
# (equal fits), the figures reported wrong (counted, new, limit) or the
# measurement dropped from the refusal, and a judged CPU still refused. The
# worker of 8 cores has a limit of 8.8 and holds 8.
def test_a_lease_over_the_cpu_limit_is_refused_with_the_figures_and_the_measurement() raises:
    var capacity = Resources.new(8_000, 8 * GIB)
    var t = Totals()
    t.cpu_uncovered = 8_000
    var left = _fresh(1_234)
    var cfg = LoadConfig()
    var fits = refusal(t, _cost(800, GIB), Optional[Profile](), left, capacity, cfg, False, False)
    assert_false(Bool(fits))
    var over = refusal(t, _cost(900, GIB), Optional[Profile](), left, capacity, cfg, False, False)
    _refused(over, RefusalKind.Cpu, 8_000, 900, 8_800)
    assert_true(_some(over.value().measured_cpu_millis, 1_234))
    assert_true(
        over.value() == Refusal.of(RefusalKind.Cpu, 8_000, 900, 8_800).measured(Optional[UInt64](1_234))
    )
    var judged = refusal(t, _cost(900, GIB), Optional[Profile](), left, capacity, cfg, True, False)
    assert_false(Bool(judged))


# Catches: a profile that is not tested at each slot (a rise at one of them
# missed), the first slot over not the one named, the last slot (the `H+` one)
# left out, and a new lease charged flat on a lease with a life where its profile
# says otherwise. A lease charged 900 for 100 minutes on a worker of limit 8.8
# cores, with 8 cores in one lane at one slot.
def test_the_refusal_names_the_first_slot_over_and_tests_every_slot_to_the_last() raises:
    var capacity = Resources.new(8_000, 8 * GIB)
    var cost = _cost(900, GIB)
    var left = _fresh(0)
    var cfg = LoadConfig()
    var at5 = Totals()
    at5.lanes.cpu_unc.set(5, 8_000)
    at5.lanes.timed = 1
    var r5 = refusal(at5, cost, _lived(cost, 100), left, capacity, cfg, False, False)
    _refused(r5, RefusalKind.Cpu, 8_000, 900, 8_800)
    var at31 = Totals()
    at31.lanes.cpu_unc.set(31, 8_000)
    at31.lanes.timed = 1
    var r31 = refusal(at31, cost, _lived(cost, 100), left, capacity, cfg, False, False)
    _refused(r31, RefusalKind.Cpu, 8_000, 900, 8_800)
    var at0 = Totals()
    at0.cpu_uncovered = 8_000
    var r0 = refusal(at0, cost, _lived(cost, 100), left, capacity, cfg, False, False)
    _refused(r0, RefusalKind.Cpu, 8_000, 900, 8_800)
    var judged = refusal(at5, cost, _lived(cost, 100), left, capacity, cfg, True, False)
    assert_false(Bool(judged))


# Catches: the memory limit not `C * (1 + s)`, the boundary (equal fits), the
# figures wrong, a memory refusal that carries a measurement, memory judged
# after all, and the working set not counted in the left side. The worker has
# 8 GiB.
def test_a_lease_over_the_memory_limit_is_refused_with_the_figures() raises:
    var capacity = Resources.new(100_000, 8 * GIB)
    var t = Totals()
    t.mem_uncovered = 6 * GIB
    var cfg = LoadConfig()
    var fits = refusal(t, _cost(1_000, 2 * GIB), Optional[Profile](), _fresh(0), capacity, cfg, False, False)
    assert_false(Bool(fits))
    var over = refusal(t, _cost(1_000, 2 * GIB + 1), Optional[Profile](), _fresh(0), capacity, cfg, False, False)
    _refused(over, RefusalKind.PredictedMemory, 6 * GIB, 2 * GIB + 1, 8 * GIB)
    assert_false(Bool(over.value().measured_cpu_millis))
    var judged = refusal(t, _cost(1_000, 2 * GIB + 1), Optional[Profile](), _fresh(0), capacity, cfg, False, True)
    assert_false(Bool(judged))
    var seen = Totals()
    var held = _left(0, 0, 7 * GIB, False, 0)
    var by_ws = refusal(seen, _cost(1_000, 2 * GIB), Optional[Profile](), held, capacity, cfg, False, False)
    _refused(by_ws, RefusalKind.PredictedMemory, 7 * GIB, 2 * GIB, 8 * GIB)
    var slack = LoadConfig()
    slack.s_mem_permille = 500
    var loose = refusal(t, _cost(1_000, 2 * GIB + 1), Optional[Profile](), _fresh(0), capacity, slack, False, False)
    assert_false(Bool(loose))


# Catches: the memory of a new lease charged flat where its profile asks for
# more at minute 0, and a worker charged by prediction alone judged by the
# profile. The lease is 2 GiB flat and 4 GiB by its curve at minute 0.
def test_the_memory_inequality_uses_the_profile_figure_at_minute_zero() raises:
    var capacity = Resources.new(100_000, 8 * GIB)
    var t = Totals()
    t.mem_uncovered = 5 * GIB
    var cfg = LoadConfig()
    var by_curve = refusal(t, _cost(20_000, 2 * GIB), _curved(), _fresh(0), capacity, cfg, False, False)
    _refused(by_curve, RefusalKind.PredictedMemory, 5 * GIB, 4 * GIB, 8 * GIB)
    var flat = refusal(t, _cost(20_000, 2 * GIB), _curved(), _left(0, 0, 0, True, 0), capacity, cfg, False, False)
    assert_false(Bool(flat))


# Catches: memory judged before CPU (the first refusal named is the CPU one),
# and a judged CPU hiding a memory refusal.
def test_cpu_is_judged_before_memory() raises:
    var capacity = Resources.new(8_000, 8 * GIB)
    var t = Totals()
    t.cpu_uncovered = 8_000
    t.mem_uncovered = 8 * GIB
    var cfg = LoadConfig()
    var both = refusal(t, _cost(900, GIB), Optional[Profile](), _fresh(0), capacity, cfg, False, False)
    _refused(both, RefusalKind.Cpu, 8_000, 900, 8_800)
    var memory = refusal(t, _cost(900, GIB), Optional[Profile](), _fresh(0), capacity, cfg, True, False)
    _refused(memory, RefusalKind.PredictedMemory, 8 * GIB, GIB, 8 * GIB)
    var neither = refusal(t, _cost(900, GIB), Optional[Profile](), _fresh(0), capacity, cfg, True, True)
    assert_false(Bool(neither))


# ---- flat_memory_refusal --------------------------------------------------


# Catches: a guard that refuses when it is off.
def test_the_flat_memory_guard_is_off_when_its_slack_is_none() raises:
    var t = Totals()
    t.mem_uncovered = 100 * GIB
    var cfg = LoadConfig()
    cfg.flat_memory_slack_permille = Optional[UInt32]()
    var r = flat_memory_refusal(t, _cost(1, 100 * GIB), Resources.new(1_000, GIB), cfg)
    assert_false(Bool(r))


# Catches: the guard's sum leaving out the covered leases, the uncovered ones or
# the VMs, the limit not `C * (1 + d)`, the boundary (equal fits), and the
# figures wrong. The worker has 8 GiB, 7 of them held flat.
def test_the_flat_memory_guard_refuses_over_the_workers_memory_by_its_slack() raises:
    var t = Totals()
    t.mem_covered = 3 * GIB
    t.mem_uncovered = 2 * GIB
    t.vm_mem = 2 * GIB
    var capacity = Resources.new(100_000, 8 * GIB)
    var cfg = LoadConfig()
    var fits = flat_memory_refusal(t, _cost(1, GIB), capacity, cfg)
    assert_false(Bool(fits))
    var over = flat_memory_refusal(t, _cost(1, GIB + 1), capacity, cfg)
    _refused(over, RefusalKind.BookedMemory, 7 * GIB, GIB + 1, 8 * GIB)
    var slack = LoadConfig()
    slack.flat_memory_slack_permille = Optional[UInt32](500)
    var fits_slack = flat_memory_refusal(t, _cost(1, 5 * GIB), capacity, slack)
    assert_false(Bool(fits_slack))
    var over_slack = flat_memory_refusal(t, _cost(1, 5 * GIB + 1), capacity, slack)
    _refused(over_slack, RefusalKind.BookedMemory, 7 * GIB, 5 * GIB + 1, 12 * GIB)


# Catches: a charge equality that ignores the CPU or the memory.
def test_charges_are_equal_only_when_both_figures_are() raises:
    var c = Charge(cpu_millis=1, memory_bytes=2)
    assert_true(c == Charge(cpu_millis=1, memory_bytes=2))
    assert_false(c != Charge(cpu_millis=1, memory_bytes=2))
    assert_true(c != Charge(cpu_millis=9, memory_bytes=2))
    assert_true(c != Charge(cpu_millis=1, memory_bytes=9))
    assert_true(Charge.default() == Charge(cpu_millis=0, memory_bytes=0))

def main() raises:
    test_cpu_at_slot_zero_adds_the_seen_leases_to_the_larger_of_before_and_covered()
    test_cpu_at_a_later_slot_is_the_covered_plus_the_uncovered_plus_the_vms()
    test_cpu_at_slot_zero_with_more_unseen_than_uncovered_has_no_seen_part()
    test_cpu_reads_the_lanes_and_the_floor_at_its_slot()
    test_cpu_left_saturates()
    test_memory_is_the_larger_of_the_predictions_and_the_working_set_plus_the_uncovered()
    test_memory_reads_its_lanes_at_the_slot_and_saturates()
    test_a_new_lease_with_no_profile_is_charged_flat_with_the_floor()
    test_a_new_lease_with_a_profile_is_charged_its_figure_at_the_slot_clamped_to_the_worker()
    test_a_worker_charged_by_prediction_charges_a_lease_flat_whatever_its_profile()
    test_a_lease_that_fits_at_every_slot_is_not_refused()
    test_a_lease_over_the_cpu_limit_is_refused_with_the_figures_and_the_measurement()
    test_the_refusal_names_the_first_slot_over_and_tests_every_slot_to_the_last()
    test_a_lease_over_the_memory_limit_is_refused_with_the_figures()
    test_the_memory_inequality_uses_the_profile_figure_at_minute_zero()
    test_cpu_is_judged_before_memory()
    test_the_flat_memory_guard_is_off_when_its_slack_is_none()
    test_the_flat_memory_guard_refuses_over_the_workers_memory_by_its_slack()
    test_charges_are_equal_only_when_both_figures_are()
    print("test_admission_horizon: PASS")
