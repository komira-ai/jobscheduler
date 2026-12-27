# =============================================================================
# test_admission_totals.mojo: `Entry`, `Ended`, `Lanes`, `Totals` and `Left`,
# the per-lease records and the sums of one worker's ledger.
#
# crates/js-sched/src/admission/ledger.rs and profile.rs hold no test of these
# types alone (their sums are tested through `WorkerLoad` in ledger_tests.rs,
# ported in test_admission_ledger.mojo). Every test here is added to reach each
# line and branch of totals.mojo: the arms of `Entry.observe`, the covered,
# uncovered, seen, VM, curve and life cases of `Lanes.shift` and
# `Totals.shift`, the `_at` sums and `Left.charged_cpu`, and the equality of
# each struct field by field.
#
# Catches: a minute taken in twice or out of order, a misfit counted on the
# wrong resource, a flat-charged lease that can misfit, a lease counted in the
# wrong lane or twice or not given back, a VM or an unaged covered lease put in
# a lane, a sum that wraps where it must saturate, a floor that rounds down, a
# lease charged less than the floor a worker holds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import LoadConfig, LoadCounters
from js_sched.admission.profile import Choice, Lane, Profile
from js_sched.admission.totals import (
    Ended,
    Entry,
    Lanes,
    Left,
    Totals,
    UNMEASURED_CPU_FLOOR_MILLIS,
)
from js_sched.load import SLOTS
from js_types.sched import LeaseId
from js_types.sched.usage import Curve, LeaseCost, LeaseMinute, MinutePoint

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


def _pt(cores_milli: UInt32, working_set_bytes: UInt64) -> MinutePoint:
    return MinutePoint(
        cores_milli=cores_milli, working_set_bytes=working_set_bytes
    )


def _curve2(
    c0: UInt32, w0: UInt64, c1: UInt32, w1: UInt64
) raises -> Curve:
    var points = List[MinutePoint]()
    points.append(_pt(c0, w0))
    points.append(_pt(c1, w1))
    return Curve.new(points^, 5)


def _profile(
    var curve: Optional[Curve],
    cpu: Bool,
    mem: Bool,
    life: Optional[UInt32],
    cost: LeaseCost,
) -> Profile:
    return Profile.new(
        Choice(
            curve=curve^,
            cpu=cpu,
            mem=mem,
            demoted_cpu=False,
            demoted_mem=False,
            life=life,
            floor_permille=750,
            guard_key=1,
        ),
        cost,
    )


def _curved(cpu: Bool, mem: Bool) raises -> Optional[Profile]:
    """A profile of a lease of `_cost(20_000, 2 GiB)`: the curve of cores 10
    then 60 and working set 4 GiB then 1 GiB, by curve in the resources asked
    for; its CPU floor is 15 cores."""
    var curve = Optional[Curve](_curve2(10_000, 4 * GIB, 60_000, GIB))
    return Optional[Profile](
        _profile(curve^, cpu, mem, Optional[UInt32](), _cost(20_000, 2 * GIB))
    )


def _timed_flat(life: UInt32) -> Optional[Profile]:
    """A profile of the same lease with no curve and a life of `life` minutes."""
    return Optional[Profile](
        _profile(
            Optional[Curve](),
            True,
            True,
            Optional[UInt32](life),
            _cost(20_000, 2 * GIB),
        )
    )


def _entry(
    cpu: UInt64, mem: UInt64, vm: Bool, covered: Bool, seen: Bool
) -> Entry:
    var e = Entry.new(_cost(cpu, mem), vm, Optional[Profile]())
    e.covered = covered
    e.seen = seen
    return e^


def _timed_entry(
    var profile: Optional[Profile], covered: Bool, seen: Bool, age: UInt32
) -> Entry:
    var e = Entry.new(_cost(20_000, 2 * GIB), False, profile^)
    e.covered = covered
    e.seen = seen
    e.age = age
    return e^


def _minute(
    minute: UInt32, cpu_mean: UInt32, ws_max: UInt64
) -> LeaseMinute:
    return LeaseMinute(
        lease=LeaseId.new(1, 1),
        minute=minute,
        cpu_mean_millis=cpu_mean,
        cpu_peak_window_millis=cpu_mean,
        ws_max_bytes=ws_max,
    )


def _lane_is(lane: Lane, want: UInt64) -> Bool:
    for slot in range(SLOTS):
        if lane.at(slot) != want:
            return False
    return True


def _some(o: Optional[UInt32], v: UInt32) -> Bool:
    return Bool(o) and o.value() == v


# ---- Entry ----------------------------------------------------------------


# Catches: a new entry that starts covered, seen or clocked, that is not aged
# (a lease no reading covers is as old as it was placed), or that carries a
# misfit, a working set, an admission time or a CPU time it has not had.
def test_a_new_entry_is_uncovered_unseen_and_aged() raises:
    var e = Entry.new(_cost(500, GIB), True, Optional[Profile]())
    assert_true(e.cost == _cost(500, GIB))
    assert_true(e.vm)
    assert_false(e.covered)
    assert_false(e.seen)
    assert_false(Bool(e.profile))
    _eq(UInt64(e.age), 0)
    assert_false(e.clocked)
    assert_true(e.aged)
    _eq(e.ws_over, 0)
    assert_false(Bool(e.seen_minute))
    assert_false(e.cpu_misfit)
    assert_false(e.mem_misfit)
    assert_false(Bool(e.admitted))
    assert_false(Bool(e.cpu_used))
    var plain = Entry.new(_cost(1, 2), False, _curved(True, True))
    assert_false(plain.vm)
    assert_true(Bool(plain.profile))


# Catches: a minute of a lease with no profile that does not clear the
# working set held from an older minute, that is not remembered, or that
# counts a misfit.
def test_a_minute_of_a_lease_with_no_profile_is_remembered_and_counts_nothing() raises:
    var e = Entry.new(_cost(500, GIB), False, Optional[Profile]())
    e.ws_over = 7
    var counters = LoadCounters()
    e.observe(_minute(4, 9_999_999, 99 * GIB), counters)
    assert_true(_some(e.seen_minute, 4))
    _eq(e.ws_over, 0)
    assert_false(e.cpu_misfit)
    assert_false(e.mem_misfit)
    assert_true(counters == LoadCounters())


# Catches: a minute taken in again (a record repeated by a later reading counted
# twice, or its working set cleared), an older minute taken in after a newer
# one, and the first minute after the newest refused (`<=` for `<`).
def test_a_minute_not_after_the_newest_seen_is_ignored() raises:
    var e = Entry.new(_cost(500, GIB), False, Optional[Profile]())
    var counters = LoadCounters()
    e.observe(_minute(3, 0, 0), counters)
    e.ws_over = 9
    e.observe(_minute(3, 0, 0), counters)
    _eq(e.ws_over, 9)
    assert_true(_some(e.seen_minute, 3))
    e.observe(_minute(2, 0, 0), counters)
    _eq(e.ws_over, 9)
    assert_true(_some(e.seen_minute, 3))
    e.observe(_minute(4, 0, 0), counters)
    _eq(e.ws_over, 0)
    assert_true(_some(e.seen_minute, 4))


# Catches: a CPU misfit counted for a memory misfit or the reverse, a misfit
# flag that does not stay once set, a working set held for a minute that fits,
# and counters that move for a minute that fits. The curve is 10 cores and 4
# GiB at minute 0, then 0.4 cores and 2 GiB from minute 1 on.
def test_a_minute_that_misfits_the_curve_is_counted_by_resource() raises:
    var curve = Optional[Curve](_curve2(10_000, GIB, 400, 2 * GIB))
    var p = _profile(curve^, True, True, Optional[UInt32](), _cost(100, 2 * GIB))
    var e = Entry.new(_cost(100, 2 * GIB), False, Optional[Profile](p^))
    var counters = LoadCounters()
    # Minute 0: more than twice its 10 cores, memory within.
    e.observe(_minute(0, 20_001, GIB), counters)
    assert_true(e.cpu_misfit)
    assert_false(e.mem_misfit)
    _eq(e.ws_over, 0)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 0)
    # Minute 1: CPU within (exactly twice its 400 m), memory one byte over.
    e.observe(_minute(1, 800, 2 * GIB + 1), counters)
    assert_true(e.mem_misfit)
    _eq(e.ws_over, 2 * GIB + 1)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 1)
    # Minute 2 fits: the working set held is let go, the flags stay.
    e.observe(_minute(2, 400, GIB), counters)
    _eq(e.ws_over, 0)
    assert_true(e.cpu_misfit)
    assert_true(e.mem_misfit)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 1)


# Catches: a lease charged flat that counts a misfit (a flat charge has no curve
# to misfit), or that holds a working set.
def test_a_lease_charged_flat_never_misfits() raises:
    var curve = Optional[Curve](_curve2(100, GIB, 100, GIB))
    var p = _profile(curve^, False, False, Optional[UInt32](), _cost(100, GIB))
    var e = Entry.new(_cost(100, GIB), False, Optional[Profile](p^))
    var counters = LoadCounters()
    e.observe(_minute(0, 9_999_999, 99 * GIB), counters)
    assert_false(e.cpu_misfit)
    assert_false(e.mem_misfit)
    _eq(e.ws_over, 0)
    assert_true(counters == LoadCounters())


# Catches: `Ended` that loses a field it carries to the shape guard.
def test_ended_carries_the_profile_and_both_misfit_flags() raises:
    var ended = Ended(profile=_curved(True, True), cpu_misfit=True, mem_misfit=False)
    assert_true(Bool(ended.profile))
    assert_true(ended.cpu_misfit)
    assert_false(ended.mem_misfit)
    var none = Ended(profile=Optional[Profile](), cpu_misfit=False, mem_misfit=True)
    assert_false(Bool(none.profile))
    assert_false(none.cpu_misfit)
    assert_true(none.mem_misfit)


# Catches: the floor of a worker that never measured changed from one core.
def test_the_unmeasured_floor_is_one_core() raises:
    _eq(UNMEASURED_CPU_FLOOR_MILLIS, 1000)


# ---- Lanes ----------------------------------------------------------------


# Catches: an uncovered unseen lease counted in a covered lane or not in the
# unseen lane, its quiet start (minute 0) not raised to the larger of minutes
# 0 and 1, its memory not the remaining maximum, its flat figures not marked
# as counted here, and a shift down that does not give all of it back.
def test_an_uncovered_unseen_curve_lease_fills_the_uncovered_and_unseen_lanes() raises:
    var e = _timed_entry(_curved(True, True), False, False, 0)
    var l = Lanes()
    l.shift(e, True)
    assert_true(_lane_is(l.cpu_unc, 60_000))
    assert_true(_lane_is(l.cpu_unseen, 60_000))
    assert_true(_lane_is(l.cpu_cov_p, 0))
    assert_true(_lane_is(l.cpu_cov_c, 0))
    _eq(l.mem_all.at(0), 4 * GIB)
    _eq(l.mem_unc.at(0), 4 * GIB)
    for slot in range(1, SLOTS):
        _eq(l.mem_all.at(slot), GIB)
        _eq(l.mem_unc.at(slot), GIB)
    _eq(l.timed_cpu_unc_p, 20_000)
    _eq(l.timed_cpu_unseen_p, 20_000)
    _eq(l.timed_cpu_cov_p, 0)
    _eq(l.timed_mem_unc, 2 * GIB)
    _eq(l.timed_mem_cov, 0)
    assert_equal(l.timed, 1)
    l.shift(e, True)
    assert_equal(l.timed, 2)
    _eq(l.timed_cpu_unc_p, 40_000)
    assert_true(_lane_is(l.cpu_unc, 120_000))
    l.shift(e, False)
    assert_equal(l.timed, 1)
    assert_true(_lane_is(l.cpu_unc, 60_000))
    l.shift(e, False)
    assert_true(l == Lanes())


# Catches: a covered lease at an age counted from minute 0 (its curve read at
# `age + tau`), counted in the unseen lane when it was seen, or in the
# uncovered memory lane, and the flat covered figures not marked.
def test_a_covered_seen_curve_lease_fills_the_covered_curve_lane_by_its_age() raises:
    var e = _timed_entry(_curved(True, True), True, True, 1)
    var l = Lanes()
    l.shift(e, True)
    assert_true(_lane_is(l.cpu_cov_c, 60_000))
    assert_true(_lane_is(l.cpu_cov_p, 0))
    assert_true(_lane_is(l.cpu_unc, 0))
    assert_true(_lane_is(l.cpu_unseen, 0))
    assert_true(_lane_is(l.mem_all, GIB))
    assert_true(_lane_is(l.mem_unc, 0))
    _eq(l.timed_cpu_cov_p, 20_000)
    _eq(l.timed_cpu_unc_p, 0)
    _eq(l.timed_cpu_unseen_p, 0)
    _eq(l.timed_mem_cov, 2 * GIB)
    _eq(l.timed_mem_unc, 0)
    assert_equal(l.timed, 1)
    l.shift(e, False)
    assert_true(l == Lanes())


# Catches: a flat lease with an expected life charged past its life or not
# until it, in either resource, and put in the curve lane or the uncovered one.
# The present minute is always charged: slots 0 to 2 of a life of 3.
def test_a_covered_flat_lease_with_a_life_fills_the_flat_lane_until_its_life_ends() raises:
    var e = _timed_entry(_timed_flat(3), True, True, 0)
    var l = Lanes()
    l.shift(e, True)
    for slot in range(SLOTS):
        var want = UInt64(20_000)
        var want_mem = 2 * GIB
        if slot >= 3:
            want = 0
            want_mem = 0
        _eq(l.cpu_cov_p.at(slot), want)
        _eq(l.mem_all.at(slot), want_mem)
    assert_true(_lane_is(l.cpu_cov_c, 0))
    assert_true(_lane_is(l.cpu_unc, 0))
    assert_true(_lane_is(l.mem_unc, 0))
    _eq(l.timed_cpu_cov_p, 20_000)
    _eq(l.timed_mem_cov, 2 * GIB)
    assert_equal(l.timed, 1)


# Catches: a lease charged by curve in CPU alone that fills memory lanes or
# counts memory as timed, and the reverse; either one not counted in `timed`.
def test_a_lease_timed_in_one_resource_fills_only_that_resource() raises:
    var cpu_only = _timed_entry(_curved(True, False), False, True, 0)
    var l = Lanes()
    l.shift(cpu_only, True)
    assert_true(_lane_is(l.cpu_unc, 60_000))
    assert_true(_lane_is(l.mem_all, 0))
    assert_true(_lane_is(l.mem_unc, 0))
    _eq(l.timed_mem_unc, 0)
    _eq(l.timed_mem_cov, 0)
    _eq(l.timed_cpu_unc_p, 20_000)
    assert_equal(l.timed, 1)
    var mem_only = _timed_entry(_curved(False, True), False, True, 0)
    var m = Lanes()
    m.shift(mem_only, True)
    assert_true(_lane_is(m.cpu_unc, 0))
    assert_true(_lane_is(m.cpu_cov_p, 0))
    assert_true(_lane_is(m.cpu_cov_c, 0))
    _eq(m.timed_cpu_unc_p, 0)
    _eq(m.timed_cpu_cov_p, 0)
    _eq(m.mem_all.at(0), 4 * GIB)
    _eq(m.mem_unc.at(5), GIB)
    _eq(m.timed_mem_unc, 2 * GIB)
    assert_equal(m.timed, 1)


# Catches: a VM lease, a lease with no profile, a covered lease with no clock
# (charged flat) or a lease charged flat for its whole life put in a lane.
def test_a_lease_charged_flat_for_its_whole_life_is_in_no_lane() raises:
    var l = Lanes()
    var vm = _timed_entry(_curved(True, True), False, False, 0)
    vm.vm = True
    l.shift(vm, True)
    l.shift(_entry(500, GIB, False, False, False), True)
    var unaged = _timed_entry(_curved(True, True), True, True, 0)
    unaged.aged = False
    l.shift(unaged, True)
    assert_true(l == Lanes())
    assert_false(unaged.aged)


# Catches: a shift down of what was never counted that wraps: the lanes and
# sums stop at 0, and the count of timed leases at 0.
def test_taking_a_lease_off_empty_lanes_leaves_them_empty() raises:
    var l = Lanes()
    l.shift(_timed_entry(_curved(True, True), False, False, 0), False)
    assert_true(l == Lanes())
    assert_equal(l.timed, 0)


# Catches: an equality that ignores a field.
def test_lanes_are_equal_when_every_lane_and_sum_is() raises:
    var a = Lanes()
    assert_true(a == Lanes())
    var b = Lanes()
    b.cpu_cov_p.set(0, 1)
    assert_false(a == b)
    b = Lanes()
    b.cpu_cov_c.set(31, 1)
    assert_false(a == b)
    b = Lanes()
    b.cpu_unc.set(5, 1)
    assert_false(a == b)
    b = Lanes()
    b.cpu_unseen.set(7, 1)
    assert_false(a == b)
    b = Lanes()
    b.mem_all.set(9, 1)
    assert_false(a == b)
    b = Lanes()
    b.mem_unc.set(11, 1)
    assert_false(a == b)
    b = Lanes()
    b.timed_cpu_cov_p = 1
    assert_false(a == b)
    b = Lanes()
    b.timed_cpu_unc_p = 1
    assert_false(a == b)
    b = Lanes()
    b.timed_cpu_unseen_p = 1
    assert_false(a == b)
    b = Lanes()
    b.timed_mem_cov = 1
    assert_false(a == b)
    b = Lanes()
    b.timed_mem_unc = 1
    assert_false(a == b)
    b = Lanes()
    b.timed = 1
    assert_false(a == b)
    b = Lanes()
    assert_true(a == b)
    assert_false(a != b)
    b.timed = 1
    assert_true(a != b)


# ---- Totals ---------------------------------------------------------------


# Catches: a lease counted in the wrong sum (a VM in the actions, a covered
# lease in the uncovered sum), the unseen sum taking a seen or a VM lease, a
# covered lease that no reading has seen left out of it, and an action count
# that moves for a VM.
def test_totals_put_each_kind_of_lease_in_its_own_sum() raises:
    var t = Totals()
    t.shift(_entry(1_000, 100, False, False, False), True)
    assert_equal(t.actions, 1)
    _eq(t.cpu_uncovered, 1_000)
    _eq(t.mem_uncovered, 100)
    _eq(t.cpu_unseen, 1_000)
    t.shift(_entry(2_000, 200, False, True, True), True)
    _eq(t.cpu_covered, 2_000)
    _eq(t.mem_covered, 200)
    _eq(t.cpu_unseen, 1_000)
    t.shift(_entry(4_000, 400, False, False, True), True)
    _eq(t.cpu_uncovered, 5_000)
    _eq(t.mem_uncovered, 500)
    _eq(t.cpu_unseen, 1_000)
    # A VM is in neither sum of the actions, covered or seen as it may be.
    t.shift(_entry(8_000, 800, True, True, False), True)
    _eq(t.vm_cpu, 8_000)
    _eq(t.vm_mem, 800)
    _eq(t.cpu_covered, 2_000)
    _eq(t.cpu_unseen, 1_000)
    assert_equal(t.actions, 3)
    t.shift(_entry(16_000, 1_600, False, True, False), True)
    _eq(t.cpu_covered, 18_000)
    _eq(t.mem_covered, 1_800)
    _eq(t.cpu_unseen, 17_000)
    assert_equal(t.actions, 4)
    t.shift(_entry(1_000, 100, False, False, False), False)
    _eq(t.cpu_uncovered, 4_000)
    _eq(t.cpu_unseen, 16_000)
    assert_equal(t.actions, 3)
    t.shift(_entry(2_000, 200, False, True, True), False)
    t.shift(_entry(4_000, 400, False, False, True), False)
    t.shift(_entry(8_000, 800, True, True, False), False)
    t.shift(_entry(16_000, 1_600, False, True, False), False)
    assert_true(t == Totals())


# Catches: a sum that wraps when more is taken off than is on it.
def test_totals_stop_at_zero_when_more_is_taken_off_than_was_put_on() raises:
    var t = Totals()
    t.shift(_entry(100, 10, False, False, False), True)
    t.shift(_entry(100, 10, True, False, False), True)
    t.shift(_entry(1_000, 200, False, False, False), False)
    _eq(t.cpu_uncovered, 0)
    _eq(t.mem_uncovered, 0)
    _eq(t.cpu_unseen, 0)
    assert_equal(t.actions, 0)
    t.shift(_entry(800, 800, True, False, False), False)
    _eq(t.vm_cpu, 0)
    _eq(t.vm_mem, 0)


# Catches: a total that takes the lanes of the entry in, or not.
def test_totals_keep_the_lanes_of_the_leases_charged_over_time() raises:
    var t = Totals()
    var e = _timed_entry(_curved(True, True), False, True, 0)
    t.shift(e, True)
    assert_true(t.has_timed())
    assert_equal(t.lanes.timed, 1)
    _eq(t.cpu_uncovered, 20_000)
    t.shift(e, False)
    assert_false(t.has_timed())
    assert_true(t == Totals())


# Catches: the sum of all action leases taking the VMs in, or wrapping.
def test_the_sums_of_all_action_leases_saturate() raises:
    var t = Totals()
    t.cpu_covered = 3
    t.cpu_uncovered = 4
    t.mem_covered = 5
    t.mem_uncovered = 6
    t.vm_cpu = 100
    t.vm_mem = 100
    _eq(t.cpu_all(), 7)
    _eq(t.mem_all(), 11)
    t.cpu_covered = UInt64.MAX
    t.mem_uncovered = UInt64.MAX
    _eq(t.cpu_all(), UInt64.MAX)
    _eq(t.mem_all(), UInt64.MAX)


# Catches: the floor applied to the curve-charged part or not to the flat part,
# rounded down, left out when the flat part is nothing, or the flat part
# wrapping when more leases are timed than the sum holds.
def test_covered_cpu_at_a_slot_is_the_floor_on_the_flat_part_plus_the_curve_part() raises:
    var t = Totals()
    t.cpu_covered = 100_000
    t.lanes.timed_cpu_cov_p = 20_000
    t.lanes.cpu_cov_p.set(3, 5_000)
    t.lanes.cpu_cov_c.set(3, 7_000)
    var floored = LoadConfig()
    floored.cpu_floor_permille = 750
    _eq(t.cpu_covered_at(3, floored), 63_750 + 7_000)
    _eq(t.cpu_covered_at(4, floored), 60_000)
    _eq(t.cpu_covered_at(3, LoadConfig()), 85_000 + 7_000)
    var round_up = Totals()
    round_up.cpu_covered = 1_001
    _eq(round_up.cpu_covered_at(0, floored), 751)
    var more_timed = Totals()
    more_timed.cpu_covered = 25_000
    more_timed.lanes.timed_cpu_cov_p = 30_000
    more_timed.lanes.cpu_cov_p.set(0, 4_000)
    _eq(more_timed.cpu_covered_at(0, floored), 3_000)


# Catches: the flat part of the uncovered sum not reduced by the leases counted
# in the lane, the lane read at another slot, and a wrap.
def test_uncovered_and_unseen_cpu_at_a_slot_replace_the_timed_leases_flat_part() raises:
    var t = Totals()
    t.cpu_uncovered = 50_000
    t.lanes.timed_cpu_unc_p = 20_000
    t.lanes.cpu_unc.set(2, 7_000)
    t.cpu_unseen = 40_000
    t.lanes.timed_cpu_unseen_p = 15_000
    t.lanes.cpu_unseen.set(4, 9_000)
    _eq(t.cpu_uncovered_at(2), 37_000)
    _eq(t.cpu_uncovered_at(3), 30_000)
    _eq(t.cpu_unseen_at(4), 34_000)
    _eq(t.cpu_unseen_at(0), 25_000)
    var low = Totals()
    low.cpu_uncovered = 10_000
    low.lanes.timed_cpu_unc_p = 20_000
    low.lanes.cpu_unc.set(1, 3)
    low.cpu_unseen = 10_000
    low.lanes.timed_cpu_unseen_p = 20_000
    low.lanes.cpu_unseen.set(1, 4)
    _eq(low.cpu_uncovered_at(1), 3)
    _eq(low.cpu_uncovered_at(0), 0)
    _eq(low.cpu_unseen_at(1), 4)
    _eq(low.cpu_unseen_at(0), 0)


# Catches: memory at a slot taking the timed leases off the wrong sum, off one
# sum only, or wrapping.
def test_memory_at_a_slot_replaces_the_timed_leases_flat_part() raises:
    var t = Totals()
    t.mem_covered = 10_000
    t.mem_uncovered = 20_000
    t.lanes.timed_mem_cov = 4_000
    t.lanes.timed_mem_unc = 6_000
    t.lanes.mem_all.set(1, 3_000)
    t.lanes.mem_unc.set(2, 5_000)
    _eq(t.mem_all_at(1), 30_000 - 4_000 - 6_000 + 3_000)
    _eq(t.mem_all_at(0), 20_000)
    _eq(t.mem_uncovered_at(2), 20_000 - 6_000 + 5_000)
    _eq(t.mem_uncovered_at(0), 14_000)
    var low = Totals()
    low.mem_covered = 1_000
    low.mem_uncovered = 2_000
    low.lanes.timed_mem_cov = 4_000
    low.lanes.timed_mem_unc = 6_000
    low.lanes.mem_all.set(0, 3)
    low.lanes.mem_unc.set(0, 5)
    _eq(low.mem_all_at(0), 3)
    _eq(low.mem_uncovered_at(0), 5)


# Catches: a total with no lease charged over time that says it has one, or one
# with a lease that says it has none.
def test_a_total_has_timed_leases_when_the_lanes_count_one() raises:
    var t = Totals()
    assert_false(t.has_timed())
    t.lanes.timed = 1
    assert_true(t.has_timed())


# Catches: an equality that ignores a field, the lanes included.
def test_totals_are_equal_when_every_sum_and_lane_is() raises:
    var a = Totals()
    assert_true(a == Totals())
    var b = Totals()
    b.cpu_covered = 1
    assert_false(a == b)
    b = Totals()
    b.cpu_uncovered = 1
    assert_false(a == b)
    b = Totals()
    b.cpu_unseen = 1
    assert_false(a == b)
    b = Totals()
    b.mem_covered = 1
    assert_false(a == b)
    b = Totals()
    b.mem_uncovered = 1
    assert_false(a == b)
    b = Totals()
    b.vm_cpu = 1
    assert_false(a == b)
    b = Totals()
    b.vm_mem = 1
    assert_false(a == b)
    b = Totals()
    b.actions = 1
    assert_false(a == b)
    b = Totals()
    b.lanes.cpu_unc.set(3, 1)
    assert_false(a == b)
    b = Totals()
    assert_true(a == b)
    assert_false(a != b)
    b.actions = 1
    assert_true(a != b)


# ---- Left -----------------------------------------------------------------


def _left(
    cpu: UInt64,
    mem: UInt64,
    fallback: Bool,
    floor_cpu: UInt64,
    measured: UInt64,
    before: UInt64,
    working_set: UInt64,
) -> Left:
    return Left(
        cpu=cpu,
        mem=mem,
        fallback=fallback,
        floor_cpu=floor_cpu,
        measured=measured,
        before=before,
        working_set=working_set,
    )


# Catches: a new lease charged less than the floor of the worker, or the floor
# charged over a larger prediction; the equal case is either.
def test_a_new_lease_is_charged_the_larger_of_its_cores_and_the_floor() raises:
    var left = _left(0, 0, True, 1_000, 0, 0, 0)
    _eq(left.charged_cpu(_cost(500, 0)), 1_000)
    _eq(left.charged_cpu(_cost(1_000, 0)), 1_000)
    _eq(left.charged_cpu(_cost(1_500, 0)), 1_500)
    _eq(_left(0, 0, False, 0, 0, 0, 0).charged_cpu(_cost(0, 0)), 0)


# Catches: an equality that ignores a field.
def test_left_is_equal_when_every_figure_is() raises:
    var base = _left(1, 2, False, 3, 4, 5, 6)
    assert_true(base == _left(1, 2, False, 3, 4, 5, 6))
    assert_false(base != _left(1, 2, False, 3, 4, 5, 6))
    assert_true(base != _left(0, 2, False, 3, 4, 5, 6))
    assert_false(base == _left(0, 2, False, 3, 4, 5, 6))
    assert_false(base == _left(1, 0, False, 3, 4, 5, 6))
    assert_false(base == _left(1, 2, True, 3, 4, 5, 6))
    assert_false(base == _left(1, 2, False, 0, 4, 5, 6))
    assert_false(base == _left(1, 2, False, 3, 0, 5, 6))
    assert_false(base == _left(1, 2, False, 3, 4, 0, 6))
    assert_false(base == _left(1, 2, False, 3, 4, 5, 0))


def main() raises:
    test_a_new_entry_is_uncovered_unseen_and_aged()
    test_a_minute_of_a_lease_with_no_profile_is_remembered_and_counts_nothing()
    test_a_minute_not_after_the_newest_seen_is_ignored()
    test_a_minute_that_misfits_the_curve_is_counted_by_resource()
    test_a_lease_charged_flat_never_misfits()
    test_ended_carries_the_profile_and_both_misfit_flags()
    test_the_unmeasured_floor_is_one_core()
    test_an_uncovered_unseen_curve_lease_fills_the_uncovered_and_unseen_lanes()
    test_a_covered_seen_curve_lease_fills_the_covered_curve_lane_by_its_age()
    test_a_covered_flat_lease_with_a_life_fills_the_flat_lane_until_its_life_ends()
    test_a_lease_timed_in_one_resource_fills_only_that_resource()
    test_a_lease_charged_flat_for_its_whole_life_is_in_no_lane()
    test_taking_a_lease_off_empty_lanes_leaves_them_empty()
    test_lanes_are_equal_when_every_lane_and_sum_is()
    test_totals_put_each_kind_of_lease_in_its_own_sum()
    test_totals_stop_at_zero_when_more_is_taken_off_than_was_put_on()
    test_totals_keep_the_lanes_of_the_leases_charged_over_time()
    test_the_sums_of_all_action_leases_saturate()
    test_covered_cpu_at_a_slot_is_the_floor_on_the_flat_part_plus_the_curve_part()
    test_uncovered_and_unseen_cpu_at_a_slot_replace_the_timed_leases_flat_part()
    test_memory_at_a_slot_replaces_the_timed_leases_flat_part()
    test_a_total_has_timed_leases_when_the_lanes_count_one()
    test_totals_are_equal_when_every_sum_and_lane_is()
    test_a_new_lease_is_charged_the_larger_of_its_cores_and_the_floor()
    test_left_is_equal_when_every_figure_is()
    print("test_admission_totals: PASS")
