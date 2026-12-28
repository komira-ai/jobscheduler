# =============================================================================
# test_admission_profile.mojo: how a lease is charged over time: the slots,
# the lane of one sum per slot, and the profile of a lease.
#
# Ports the six tests of crates/js-sched/src/admission/profile.rs under their
# Rust names, in Rust order: `cpu_is_the_curve_above_the_floor_at_the_minute_
# ahead`, `an_uncovered_lease_is_charged_the_larger_of_its_first_two_minutes`,
# `memory_is_the_remaining_maximum_never_below_what_is_held`, `a_charge_ends_at_
# the_expected_life_but_the_present_minute_is_always_charged`, `misfits_are_
# over_twice_the_charge_by_250_m_and_over_the_remaining_maximum` and `a_curve_
# without_cores_charges_the_requests_cores_and_the_learned_memory`. None of the
# six touches `Lanes`, which lives in totals.mojo and has its tests in the
# totals test file. Then tests of what those leave unrun: `slot_minute` at its
# edges, the saturating shifts of a lane and of a cell, the equality of a lane,
# the fields a profile keeps, which resources are charged by curve and which
# are timed, each arm of the CPU and the memory charge (a charge past the life,
# flat, the H+ slot, the first two minutes of an uncovered lease, the floor and
# its rounding, a missing or empty curve, saturation of the minute) and each
# edge of the two misfit tests.
#
# Catches: a charge computed at the wrong slot or minute, below its floor, past
# its life, or at the wrong arm; a lane that wraps instead of saturating; a
# profile that forgets a choice or charges by curve a resource it was not told
# to; a misfit test with a wrong edge.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.profile import (
    HORIZON_MINUTES,
    MIN_RUNS,
    PROFILE_H_PLUS,
    PROFILE_HORIZON,
    PROFILE_SLOTS,
    Choice,
    Lane,
    Profile,
    shift_cell,
    slot_minute,
)
from js_types.sched.usage import Curve, LeaseCost, MinutePoint

comptime GIB: UInt64 = 1 << 30


def _pt(cores_milli: UInt32, working_set_bytes: UInt64) -> MinutePoint:
    return MinutePoint(
        cores_milli=cores_milli, working_set_bytes=working_set_bytes
    )


def _curve(var points: List[MinutePoint]) raises -> Curve:
    return Curve.new(points^, 5)


def _cost(cpu: UInt64, mem: UInt64) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=mem,
        limit_bytes=mem,
        cold=False,
        retry=False,
        key_hash=7,
    )


def _no_life() -> Optional[UInt32]:
    return Optional[UInt32]()


def _choice(
    var curve: Optional[Curve],
    cpu: Bool,
    mem: Bool,
    life: Optional[UInt32],
    floor_permille: UInt32 = 750,
) -> Choice:
    return Choice(
        curve=curve^,
        cpu=cpu,
        mem=mem,
        demoted_cpu=False,
        demoted_mem=False,
        life=life,
        floor_permille=floor_permille,
        guard_key=7,
    )


def _profile(
    var points: List[MinutePoint], cpu: UInt64, mem: UInt64
) raises -> Profile:
    return Profile.new(
        _choice(Optional[Curve](_curve(points^)), True, True, _no_life()),
        _cost(cpu, mem),
    )


def _curveless(
    cpu: Bool,
    mem: Bool,
    life: Optional[UInt32],
    cost_cpu: UInt64,
    cost_mem: UInt64,
) -> Profile:
    return Profile.new(
        _choice(Optional[Curve](), cpu, mem, life), _cost(cost_cpu, cost_mem)
    )


def _is(got: UInt64, want: UInt64) raises:
    assert_equal(got, want)


def _cpu(p: Profile, covered: Bool, age: UInt32, slot: Int) -> UInt64:
    return p.cpu_charge(10_000, covered, True, age, slot)


# Catches: the floor missing (a quiet minute charged below `g * p_bar`), the
# curve not read at `age + tau`, a lease past the curve not charged the tail,
# and the `H+` slot taking the point instead of the largest from minute
# `HORIZON` on.
def test_cpu_is_the_curve_above_the_floor_at_the_minute_ahead() raises:
    # p_bar 10 cores, floor 7.5 cores; busy 40 cores at minutes 2 and 40.
    var points = List[MinutePoint]()
    for _ in range(42):
        points.append(_pt(1_000, 0))
    points[2] = _pt(40_000, 0)
    points[40] = _pt(40_000, 0)
    var p = _profile(points^, 10_000, GIB)
    _is(_cpu(p, True, 0, 0), 7_500)  # quiet minute is floored
    _is(_cpu(p, True, 0, 2), 40_000)
    _is(_cpu(p, True, 1, 1), 40_000)  # age plus tau
    _is(_cpu(p, True, 5, 0), 7_500)
    _is(_cpu(p, True, 0, 30), 7_500)  # minute 30 is quiet
    _is(_cpu(p, True, 0, PROFILE_H_PLUS), 40_000)  # minute 40 is in H+
    _is(_cpu(p, True, 12, PROFILE_H_PLUS), 7_500)  # from minute 42 the tail
    _is(_cpu(p, True, 100, 0), 7_500)  # past the curve: the last point


# Catches: an uncovered lease counted at its quiet start: its first two
# minutes are charged the larger of minutes 0 and 1, a covered lease is not,
# and from minute 2 on it is charged the curve.
def test_an_uncovered_lease_is_charged_the_larger_of_its_first_two_minutes() raises:
    var p = _profile(
        [_pt(1_000, 0), _pt(30_000, 0), _pt(1_000, 0)], 10_000, GIB
    )
    _is(_cpu(p, False, 0, 0), 30_000)
    _is(_cpu(p, False, 0, 1), 30_000)
    _is(_cpu(p, False, 0, 2), 7_500)
    _is(_cpu(p, True, 0, 0), 7_500)
    _is(_cpu(p, False, 1, 0), 30_000)  # age 1 is still the first two minutes
    _is(_cpu(p, False, 2, 0), 7_500)


# Catches: memory charged the point instead of the remaining maximum (a lease
# past its peak still counted at it, or one before its peak not), the `held`
# floor ignored, and the tail not held.
def test_memory_is_the_remaining_maximum_never_below_what_is_held() raises:
    var p = _profile(
        [_pt(0, 2 * GIB), _pt(0, 8 * GIB), _pt(0, 8 * GIB), _pt(0, GIB)],
        1_000,
        8 * GIB,
    )
    _is(p.mem_charge(8 * GIB, True, 0, 0, 0), 8 * GIB)  # the peak is ahead
    _is(p.mem_charge(8 * GIB, True, 0, 3, 0), GIB)  # from minute 3 on
    _is(p.mem_charge(8 * GIB, True, 0, 4, 0), GIB)  # the tail holds the last
    _is(p.mem_charge(8 * GIB, True, 3, 0, 0), GIB)
    _is(p.mem_charge(8 * GIB, True, 3, 0, 3 * GIB), 3 * GIB)  # held above
    _is(p.mem_charge(8 * GIB, True, 0, 3, 3 * GIB), 3 * GIB)  # for later slots
    _is(p.mem_remaining(1), 8 * GIB)


# Catches: the flat form of a lease with a life ending late or never (the
# present minute is always charged), and a charge that outlives its life in
# either resource.
def test_a_charge_ends_at_the_expected_life_but_the_present_minute_is_always_charged() raises:
    var p = _curveless(True, True, Optional[UInt32](3), 2_000, GIB)
    assert_true(p.timed())
    _is(p.new_cpu(0), 2_000)
    _is(p.new_cpu(2), 2_000)
    _is(p.new_cpu(3), 0)
    _is(p.new_cpu(PROFILE_H_PLUS), 0)
    _is(p.new_mem(2), GIB)
    _is(p.new_mem(3), 0)
    _is(p.cpu_charge(2_000, True, False, 2, 0), 2_000)  # present minute
    _is(p.cpu_charge(2_000, True, False, 2, 1), 0)


# Catches: the misfit test at the wrong edge: twice the charge exactly is not
# a misfit, nor is a jump under 250 m, and a flat-charged resource cannot
# misfit.
def test_misfits_are_over_twice_the_charge_by_250_m_and_over_the_remaining_maximum() raises:
    var p = _profile([_pt(10_000, GIB), _pt(400, 2 * GIB)], 100, 2 * GIB)
    # minute 0: charge max(10000, 75) = 10000; minute 1: floor 75 vs 400 = 400.
    assert_false(p.cpu_misfit(0, 20_000))  # exactly twice
    assert_true(p.cpu_misfit(0, 20_001))
    assert_false(p.cpu_misfit(1, 800))  # exactly twice
    assert_true(p.cpu_misfit(1, 801))  # twice and 250 m over
    var small = _profile([_pt(100, GIB)], 100, GIB)
    assert_false(small.cpu_misfit(0, 349))  # under 250 m over the charge
    assert_true(small.cpu_misfit(0, 350))
    assert_false(p.mem_misfit(1, 2 * GIB))
    assert_true(p.mem_misfit(1, 2 * GIB + 1))
    assert_false(p.mem_misfit(0, 2 * GIB))  # the maximum from minute 0 is 2 GiB
    var flat = Profile.new(
        Choice(
            curve=Optional[Curve](_curve([_pt(100, GIB)])),
            cpu=False,
            mem=False,
            demoted_cpu=True,
            demoted_mem=True,
            life=_no_life(),
            floor_permille=750,
            guard_key=7,
        ),
        _cost(100, GIB),
    )
    assert_false(flat.cpu_misfit(0, 9_999_999))
    assert_false(flat.mem_misfit(0, UInt64.MAX))
    assert_false(flat.timed())


# Catches: a curve whose cores are unknown charging its (meaningless) cores,
# or dropping the learned memory: a new lease is charged the request's cores
# and the curve's memory, and its cores never count as a misfit.
def test_a_curve_without_cores_charges_the_requests_cores_and_the_learned_memory() raises:
    var points = List[MinutePoint]()
    points.append(_pt(0, 2 * GIB))
    points.append(_pt(0, 3 * GIB))
    var p = Profile.new(
        _choice(
            Optional[Curve](Curve.memory_only(points^, 5)),
            True,
            True,
            _no_life(),
        ),
        _cost(10_000, 8 * GIB),
    )
    assert_false(p.cpu_by_curve())
    assert_true(p.mem_by_curve())
    assert_true(p.by_curve())
    _is(p.new_cpu(0), 10_000)  # the request's cores, booked
    _is(p.new_mem(0), 3 * GIB)  # the learned memory
    assert_false(p.cpu_misfit(0, 9_999_999))
    assert_true(p.mem_misfit(0, 3 * GIB + 1))


# Catches: the constants drifting from the horizon the slots are built on.
def test_the_constants_agree_with_each_other() raises:
    assert_equal(HORIZON_MINUTES, UInt32(30))
    assert_equal(PROFILE_HORIZON, UInt32(30))
    assert_equal(PROFILE_H_PLUS, 31)
    assert_equal(PROFILE_SLOTS, 32)
    assert_equal(MIN_RUNS, UInt16(3))


# Catches: a slot past the horizon standing for more than the horizon, or an
# in-range slot not standing for its own minute.
def test_slot_minute_is_the_slot_up_to_the_horizon() raises:
    assert_equal(slot_minute(0), UInt32(0))
    assert_equal(slot_minute(1), UInt32(1))
    assert_equal(slot_minute(29), UInt32(29))
    assert_equal(slot_minute(30), UInt32(30))
    assert_equal(slot_minute(PROFILE_H_PLUS), UInt32(30))
    assert_equal(slot_minute(PROFILE_SLOTS), UInt32(30))
    assert_equal(slot_minute(1_000_000), UInt32(30))


# Catches: a lane that starts non-zero in some slot.
def test_a_new_lane_is_zero_in_every_slot() raises:
    var lane = Lane()
    for slot in range(PROFILE_SLOTS):
        _is(lane.at(slot), 0)
    assert_true(lane == Lane())


# Catches: a shift that touches a neighbour slot, an up shift that does not
# add, or a down shift that does not subtract.
def test_a_lane_shifts_one_slot_up_and_down() raises:
    var lane = Lane()
    lane.shift(3, 10, True)
    _is(lane.at(3), 10)
    _is(lane.at(2), 0)
    _is(lane.at(4), 0)
    lane.shift(3, 4, True)
    _is(lane.at(3), 14)
    lane.shift(3, 4, False)
    _is(lane.at(3), 10)
    lane.shift(0, 1, True)
    lane.shift(PROFILE_SLOTS - 1, 2, True)
    _is(lane.at(0), 1)
    _is(lane.at(PROFILE_SLOTS - 1), 2)
    _is(lane.at(3), 10)


# Catches: a lane sum that wraps past the largest number (to a small one) or
# below zero (to a huge one) instead of stopping at the end.
def test_a_lane_saturates_both_ways() raises:
    var lane = Lane()
    lane.set(5, UInt64.MAX - 1)
    lane.shift(5, 5, True)
    _is(lane.at(5), UInt64.MAX)
    lane.shift(5, UInt64.MAX, False)
    _is(lane.at(5), 0)
    lane.shift(5, 1, False)
    _is(lane.at(5), 0)
    lane.set(6, 7)
    lane.shift(6, 8, False)
    _is(lane.at(6), 0)
    lane.set(6, UInt64.MAX)
    lane.shift(6, UInt64.MAX, True)
    _is(lane.at(6), UInt64.MAX)


# Catches: `set` writing another slot or no slot, and lane equality that
# ignores a slot (the first, a middle one or the last).
def test_a_lane_sets_a_slot_and_compares_every_slot() raises:
    var a = Lane()
    a.set(PROFILE_H_PLUS, 9)
    _is(a.at(PROFILE_H_PLUS), 9)
    _is(a.at(PROFILE_H_PLUS - 1), 0)
    assert_false(a == Lane())
    assert_true(a != Lane())
    assert_false(Lane() != Lane())
    var b = Lane()
    assert_false(a == b)
    b.set(PROFILE_H_PLUS, 9)
    assert_true(a == b)
    for slot in range(PROFILE_SLOTS):
        var c = Lane()
        c.set(slot, 1)
        assert_false(c == Lane())
        assert_false(Lane() == c)
        assert_true(c == c)


# Catches: a cell shift that wraps instead of saturating, in either direction.
def test_shift_cell_adds_and_subtracts_saturating() raises:
    var cell = UInt64(10)
    shift_cell(cell, 5, True)
    _is(cell, 15)
    shift_cell(cell, 6, False)
    _is(cell, 9)
    shift_cell(cell, 10, False)
    _is(cell, 0)
    cell = UInt64.MAX - 2
    shift_cell(cell, 3, True)
    _is(cell, UInt64.MAX)
    shift_cell(cell, 1, True)
    _is(cell, UInt64.MAX)


# Catches: a profile that drops a choice it was given.
def test_a_profile_keeps_the_choices_it_was_made_from() raises:
    var p = Profile.new(
        Choice(
            curve=Optional[Curve](),
            cpu=True,
            mem=False,
            demoted_cpu=True,
            demoted_mem=False,
            life=Optional[UInt32](9),
            floor_permille=500,
            guard_key=0xABCDEF,
        ),
        _cost(1_000, GIB),
    )
    assert_true(p.demoted_cpu)
    assert_false(p.demoted_mem)
    assert_equal(p.guard_key, UInt64(0xABCDEF))
    assert_true(Bool(p.life))
    assert_equal(p.life.value(), UInt32(9))
    var q = Profile.new(
        Choice(
            curve=Optional[Curve](),
            cpu=False,
            mem=True,
            demoted_cpu=False,
            demoted_mem=True,
            life=_no_life(),
            floor_permille=500,
            guard_key=1,
        ),
        _cost(1_000, GIB),
    )
    assert_false(q.demoted_cpu)
    assert_true(q.demoted_mem)
    assert_equal(q.guard_key, UInt64(1))
    assert_false(Bool(q.life))


# Catches: CPU or memory charged by curve without its setting, without a
# curve, or (for CPU) with a curve whose cores are unknown; `by_curve` and
# `timed` ignoring either resource or the life.
def test_which_resources_are_charged_by_curve_and_which_are_timed() raises:
    var pts: List[MinutePoint] = [_pt(1_000, GIB)]
    var both = Profile.new(
        _choice(Optional[Curve](_curve(pts.copy())), True, True, _no_life()),
        _cost(1_000, GIB),
    )
    assert_true(both.cpu_by_curve())
    assert_true(both.mem_by_curve())
    assert_true(both.by_curve())
    assert_true(both.timed())

    var cpu_only = Profile.new(
        _choice(Optional[Curve](_curve(pts.copy())), True, False, _no_life()),
        _cost(1_000, GIB),
    )
    assert_true(cpu_only.cpu_by_curve())
    assert_false(cpu_only.mem_by_curve())
    assert_true(cpu_only.by_curve())
    assert_true(cpu_only.timed())

    var mem_only = Profile.new(
        _choice(Optional[Curve](_curve(pts.copy())), False, True, _no_life()),
        _cost(1_000, GIB),
    )
    assert_false(mem_only.cpu_by_curve())
    assert_true(mem_only.mem_by_curve())
    assert_true(mem_only.by_curve())
    assert_true(mem_only.timed())

    var neither = Profile.new(
        _choice(Optional[Curve](_curve(pts.copy())), False, False, _no_life()),
        _cost(1_000, GIB),
    )
    assert_false(neither.cpu_by_curve())
    assert_false(neither.mem_by_curve())
    assert_false(neither.by_curve())
    assert_false(neither.timed())

    var life_only = Profile.new(
        _choice(
            Optional[Curve](_curve(pts.copy())),
            False,
            False,
            Optional[UInt32](4),
        ),
        _cost(1_000, GIB),
    )
    assert_false(life_only.by_curve())
    assert_true(life_only.timed())

    var no_curve = _curveless(True, True, _no_life(), 1_000, GIB)
    assert_false(no_curve.cpu_by_curve())
    assert_false(no_curve.mem_by_curve())
    assert_false(no_curve.by_curve())
    assert_false(no_curve.timed())

    var no_cores = Profile.new(
        _choice(
            Optional[Curve](Curve.memory_only(pts.copy(), 5)),
            True,
            False,
            _no_life(),
        ),
        _cost(1_000, GIB),
    )
    assert_false(no_cores.cpu_by_curve())
    assert_false(no_cores.by_curve())
    assert_false(no_cores.timed())


# Catches: the stored new-lease lanes differing from the charge of a lease of
# age 0, uncovered, at any slot, for a curve profile or a flat one.
def test_a_new_lease_is_charged_the_charge_function_at_age_zero() raises:
    var p = _profile(
        [_pt(30_000, 2 * GIB), _pt(1_000, 5 * GIB), _pt(2_000, GIB)],
        10_000,
        8 * GIB,
    )
    _is(p.new_cpu(0), 30_000)  # uncovered: the larger of minutes 0 and 1
    for slot in range(PROFILE_SLOTS):
        _is(p.new_cpu(slot), p.cpu_charge(10_000, False, True, 0, slot))
        _is(p.new_mem(slot), p.mem_charge(8 * GIB, True, 0, slot, 0))
    _is(p.new_mem(0), 5 * GIB)
    _is(p.new_mem(2), GIB)
    var flat = _curveless(True, True, _no_life(), 4_000, 3 * GIB)
    for slot in range(PROFILE_SLOTS):
        _is(flat.new_cpu(slot), 4_000)
        _is(flat.new_mem(slot), 3 * GIB)


# Catches: a charge that outlives its life by one minute or ends one early, a
# present minute that is dropped once the age passes the life, and an age plus
# tau that wraps instead of saturating.
def test_cpu_charge_is_zero_from_the_life_on_except_the_present_minute() raises:
    var p = Profile.new(
        _choice(
            Optional[Curve](_curve([_pt(9_000, 0)])),
            True,
            True,
            Optional[UInt32](5),
        ),
        _cost(10_000, GIB),
    )
    _is(p.cpu_charge(10_000, True, True, 0, 4), 9_000)  # 0 + 4 < 5
    _is(p.cpu_charge(10_000, True, True, 0, 5), 0)  # 0 + 5 is not < 5
    _is(p.cpu_charge(10_000, True, True, 3, 1), 9_000)
    _is(p.cpu_charge(10_000, True, True, 3, 2), 0)
    _is(p.cpu_charge(10_000, True, True, 50, 0), 9_000)  # present minute
    _is(p.cpu_charge(10_000, True, True, 50, 1), 0)
    _is(p.cpu_charge(10_000, True, True, UInt32.MAX, 1), 0)  # saturated
    _is(p.cpu_charge(10_000, True, False, 0, 4), 10_000)  # flat, alive
    _is(p.cpu_charge(10_000, True, False, 0, 5), 0)  # flat, past the life
    _is(p.cpu_charge(10_000, False, True, 0, PROFILE_H_PLUS), 0)
    var forever = _curveless(True, True, _no_life(), 10_000, GIB)
    _is(forever.cpu_charge(10_000, True, False, UInt32.MAX, 1), 10_000)
    _is(forever.cpu_charge(10_000, True, False, 0, PROFILE_H_PLUS), 10_000)


# Catches: the memory charge ending at the wrong minute, a present minute not
# charged, `held` raising a charge that has ended, and an age plus tau that
# wraps.
def test_mem_charge_is_zero_from_the_life_on_except_the_present_minute() raises:
    var p = Profile.new(
        _choice(
            Optional[Curve](_curve([_pt(0, 6 * GIB)])),
            True,
            True,
            Optional[UInt32](5),
        ),
        _cost(1_000, 8 * GIB),
    )
    _is(p.mem_charge(8 * GIB, True, 0, 4, 0), 6 * GIB)
    _is(p.mem_charge(8 * GIB, True, 0, 5, 0), 0)
    _is(p.mem_charge(8 * GIB, True, 0, 5, 7 * GIB), 0)  # held does not revive
    _is(p.mem_charge(8 * GIB, True, 3, 1, 0), 6 * GIB)
    _is(p.mem_charge(8 * GIB, True, 3, 2, 0), 0)
    _is(p.mem_charge(8 * GIB, True, 50, 0, 0), 6 * GIB)  # present minute
    _is(p.mem_charge(8 * GIB, True, 50, 1, 0), 0)
    _is(p.mem_charge(8 * GIB, True, UInt32.MAX, 1, 0), 0)  # saturated
    _is(p.mem_charge(8 * GIB, False, 0, 4, 0), 8 * GIB)  # flat, alive
    _is(p.mem_charge(8 * GIB, False, 0, 5, 0), 0)  # flat, past the life
    var forever = _curveless(True, True, _no_life(), 1_000, 8 * GIB)
    _is(forever.mem_charge(8 * GIB, False, UInt32.MAX, 1, 0), 8 * GIB)


# Catches: the flat arm applying the floor, the covered flag, the curve or
# `held`: a flat charge is the number it is given.
def test_a_flat_charge_is_the_number_given_whatever_the_curve_says() raises:
    var p = _profile([_pt(40_000, 9 * GIB)], 10_000, 8 * GIB)
    _is(p.cpu_charge(100, True, False, 0, 0), 100)  # below the floor of 7500
    _is(p.cpu_charge(100, False, False, 0, 0), 100)
    _is(p.cpu_charge(0, False, False, 4, PROFILE_H_PLUS), 0)
    _is(p.cpu_charge(123_456, True, False, 9, 7), 123_456)
    _is(p.mem_charge(5, False, 0, 0, 99), 5)  # held does not apply
    _is(p.mem_charge(0, False, 0, 3, 99), 0)
    _is(p.mem_charge(77, False, 12, PROFILE_H_PLUS, 0), 77)


# Catches: the H+ slot reading the point at minute `age + 30` instead of the
# largest from there on, or giving the uncovered lease its first-minutes
# charge there.
def test_the_h_plus_slot_is_the_largest_from_the_horizon_on() raises:
    var points = List[MinutePoint]()
    for _ in range(35):
        points.append(_pt(1_000, 0))
    points[0] = _pt(50_000, 0)
    points[33] = _pt(20_000, 0)
    var p = _profile(points^, 10_000, GIB)
    _is(_cpu(p, True, 0, PROFILE_H_PLUS), 20_000)  # minute 30: max of 33 on
    _is(_cpu(p, False, 0, PROFILE_H_PLUS), 20_000)  # no first-minutes charge
    _is(_cpu(p, True, 3, PROFILE_H_PLUS), 20_000)  # minute 33 is still ahead
    _is(_cpu(p, True, 4, PROFILE_H_PLUS), 7_500)  # minute 34 on: 1000 floored
    _is(_cpu(p, True, 0, 30), 7_500)  # slot 30 reads minute 30's point only


# Catches: the first-two-minutes rule applying to a covered lease, past minute
# 1, or reading only minute 0 or only minute 1; the floor missing there.
def test_the_first_minutes_rule_takes_the_larger_of_minutes_zero_and_one() raises:
    var rising = _profile(
        [_pt(1_000, 0), _pt(30_000, 0), _pt(1_000, 0)], 10_000, GIB
    )
    _is(_cpu(rising, False, 0, 0), 30_000)  # minute 1 is larger
    var falling = _profile(
        [_pt(30_000, 0), _pt(1_000, 0), _pt(1_000, 0)], 10_000, GIB
    )
    _is(_cpu(falling, False, 0, 0), 30_000)  # minute 0 is larger
    _is(_cpu(falling, False, 0, 1), 30_000)  # minute 1 reads both too
    _is(_cpu(falling, False, 1, 0), 30_000)
    _is(_cpu(falling, False, 1, 1), 7_500)  # minute 2: the curve
    _is(_cpu(falling, False, 2, 0), 7_500)
    _is(_cpu(falling, True, 0, 0), 30_000)  # covered: minute 0 is the curve
    _is(_cpu(falling, True, 0, 1), 7_500)  # covered: minute 1 is the curve
    var quiet = _profile([_pt(100, 0), _pt(200, 0)], 10_000, GIB)
    _is(_cpu(quiet, False, 0, 0), 7_500)  # the floor holds there too


# Catches: a floor rounded down, a floor that ignores its permille, and a
# floor above the charge when the curve is higher.
def test_the_floor_is_the_flat_cores_scaled_up_to_the_next_millicore() raises:
    var quiet: List[MinutePoint] = [_pt(0, 0)]
    var p = Profile.new(
        _choice(Optional[Curve](_curve(quiet.copy())), True, True, _no_life()),
        _cost(10, GIB),
    )
    _is(p.cpu_charge(10, True, True, 0, 0), 8)  # 7.5 rounds up
    var zero = Profile.new(
        _choice(
            Optional[Curve](_curve(quiet.copy())),
            True,
            True,
            _no_life(),
            floor_permille=0,
        ),
        _cost(10, GIB),
    )
    _is(zero.cpu_charge(10, True, True, 0, 0), 0)
    var whole = Profile.new(
        _choice(
            Optional[Curve](_curve(quiet.copy())),
            True,
            True,
            _no_life(),
            floor_permille=1000,
        ),
        _cost(10, GIB),
    )
    _is(whole.cpu_charge(10, True, True, 0, 0), 10)
    var tiny = Profile.new(
        _choice(
            Optional[Curve](_curve(quiet.copy())),
            True,
            True,
            _no_life(),
            floor_permille=1,
        ),
        _cost(10, GIB),
    )
    _is(tiny.cpu_charge(10, True, True, 0, 0), 1)  # 0.01 rounds up
    var huge = Profile.new(
        _choice(
            Optional[Curve](_curve(quiet.copy())),
            True,
            True,
            _no_life(),
            floor_permille=1000,
        ),
        _cost(UInt64.MAX, GIB),
    )
    _is(huge.cpu_charge(UInt64.MAX, True, True, 0, 0), UInt64.MAX)
    var above = _profile([_pt(9_000, 0)], 10_000, GIB)
    _is(_cpu(above, True, 0, 0), 9_000)  # the curve above the floor
    var equal = _profile([_pt(7_500, 0)], 10_000, GIB)
    _is(_cpu(equal, True, 0, 0), 7_500)


# Catches: an age plus tau that wraps past the largest minute back to the
# first points of the curve.
def test_the_minute_of_a_charge_saturates() raises:
    var p = _profile(
        [
            _pt(1_000, GIB),
            _pt(2_000, 2 * GIB),
            _pt(3_000, 3 * GIB),
            _pt(9_000, 4 * GIB),
        ],
        10_000,
        8 * GIB,
    )
    # floor 7500: the last point 9000 shows, a wrapped minute 2 (3000) would not.
    _is(_cpu(p, True, UInt32.MAX, 3), 9_000)
    _is(_cpu(p, False, UInt32.MAX, 3), 9_000)
    _is(p.mem_charge(8 * GIB, True, UInt32.MAX, 3, 0), 4 * GIB)
    _is(p.mem_charge(8 * GIB, True, UInt32.MAX, 3, 5 * GIB), 5 * GIB)


# Catches: a curve that is missing, or has no points, reading a stale or
# invalid value: CPU falls to the floor, memory to `held` and zero.
def test_a_missing_or_empty_curve_charges_the_floor_and_what_is_held() raises:
    var none = _curveless(True, True, _no_life(), 1_000, GIB)
    _is(none.cpu_charge(1_000, True, True, 0, 0), 750)
    _is(none.cpu_charge(1_000, False, True, 0, 0), 750)  # first minutes
    _is(none.cpu_charge(1_000, True, True, 5, PROFILE_H_PLUS), 750)
    _is(none.mem_charge(GIB, True, 0, 0, 0), 0)
    _is(none.mem_charge(GIB, True, 0, 0, 5), 5)
    _is(none.mem_remaining(0), 0)
    _is(none.mem_remaining(100), 0)
    assert_false(none.cpu_misfit(0, 9_999_999))
    assert_false(none.mem_misfit(0, UInt64.MAX))

    var empty = _profile(List[MinutePoint](), 1_000, GIB)
    assert_true(empty.cpu_by_curve())
    assert_true(empty.mem_by_curve())
    _is(empty.new_cpu(0), 750)
    _is(empty.new_cpu(PROFILE_H_PLUS), 750)
    _is(empty.new_mem(0), 0)
    _is(empty.cpu_charge(1_000, False, True, 0, 0), 750)
    _is(empty.mem_remaining(0), 0)
    assert_true(empty.mem_misfit(0, 1))
    assert_false(empty.mem_misfit(0, 0))


# Catches: the remaining maximum read from the wrong minute or ignoring the
# tail past the end of the curve.
def test_mem_remaining_is_the_largest_from_the_minute_on() raises:
    var p = _profile(
        [_pt(0, GIB), _pt(0, 4 * GIB), _pt(0, 2 * GIB)], 1_000, GIB
    )
    _is(p.mem_remaining(0), 4 * GIB)
    _is(p.mem_remaining(1), 4 * GIB)
    _is(p.mem_remaining(2), 2 * GIB)
    _is(p.mem_remaining(3), 2 * GIB)  # past the end: the last point
    _is(p.mem_remaining(UInt32.MAX), 2 * GIB)


# Catches: the CPU misfit reading the charge at the wrong minute, accepting a
# jump of exactly 250 m over a charge of 250 m or less, counting the 250 m
# alone, counting twice alone, and a charge near the largest number wrapping.
def test_cpu_misfit_needs_both_over_twice_and_250_m_over() raises:
    # A charge of 1000: twice is 2000, and 250 m over is 1250: twice binds.
    var p = _profile([_pt(1_000, 0), _pt(100, 0)], 1_000, GIB)
    assert_false(p.cpu_misfit(0, 2_000))
    assert_true(p.cpu_misfit(0, 2_001))
    assert_false(p.cpu_misfit(0, 1_000))
    assert_false(p.cpu_misfit(0, 0))
    # A charge of 750 (the floor): 250 m over binds only when twice is below.
    var q = _profile([_pt(1, 0)], 1_000, GIB)
    assert_false(q.cpu_misfit(0, 1_500))  # exactly twice of 750
    assert_true(q.cpu_misfit(0, 1_501))
    # A charge of 100 (floor 75): 250 m over binds.
    var small = _profile([_pt(100, 0)], 100, GIB)
    assert_false(small.cpu_misfit(0, 200))  # not over twice
    assert_false(small.cpu_misfit(0, 300))  # over twice, under 250 m over
    assert_false(small.cpu_misfit(0, 349))
    assert_true(small.cpu_misfit(0, 350))
    # A minute past the curve reads its last point (100), floored to 750.
    assert_false(p.cpu_misfit(100, 1_500))
    assert_true(p.cpu_misfit(100, 1_501))
    var huge = _profile([_pt(0, 0)], UInt64.MAX, GIB)
    assert_false(huge.cpu_misfit(0, UInt32.MAX))
    # A charge of exactly nothing: any 250 m is a misfit, 249 is not.
    var nothing = Profile.new(
        _choice(
            Optional[Curve](_curve([_pt(0, 0)])),
            True,
            True,
            _no_life(),
            floor_permille=0,
        ),
        _cost(1_000, GIB),
    )
    assert_false(nothing.cpu_misfit(0, 249))
    assert_true(nothing.cpu_misfit(0, 250))
    # A charge of the largest number: twice and 250 m over saturate, so
    # nothing is a misfit.
    var top = Profile.new(
        _choice(
            Optional[Curve](_curve([_pt(0, 0)])),
            True,
            True,
            _no_life(),
            floor_permille=1000,
        ),
        _cost(UInt64.MAX, GIB),
    )
    assert_false(top.cpu_misfit(0, UInt32.MAX))


# Catches: the memory misfit true for a resource not charged by curve, or at
# the remaining maximum itself; one minute earlier or later in the curve.
def test_mem_misfit_needs_a_curve_and_a_working_set_above_it() raises:
    var p = _profile([_pt(0, 2 * GIB), _pt(0, GIB)], 1_000, 8 * GIB)
    assert_false(p.mem_misfit(0, 2 * GIB))
    assert_true(p.mem_misfit(0, 2 * GIB + 1))
    assert_false(p.mem_misfit(1, GIB))
    assert_true(p.mem_misfit(1, GIB + 1))
    assert_true(p.mem_misfit(7, GIB + 1))  # past the end: the last point
    assert_false(p.mem_misfit(0, 0))
    var cpu_only = Profile.new(
        _choice(
            Optional[Curve](_curve([_pt(0, GIB)])), True, False, _no_life()
        ),
        _cost(1_000, 8 * GIB),
    )
    assert_false(cpu_only.mem_misfit(0, UInt64.MAX))


def main() raises:
    test_cpu_is_the_curve_above_the_floor_at_the_minute_ahead()
    test_an_uncovered_lease_is_charged_the_larger_of_its_first_two_minutes()
    test_memory_is_the_remaining_maximum_never_below_what_is_held()
    test_a_charge_ends_at_the_expected_life_but_the_present_minute_is_always_charged()
    test_misfits_are_over_twice_the_charge_by_250_m_and_over_the_remaining_maximum()
    test_a_curve_without_cores_charges_the_requests_cores_and_the_learned_memory()
    test_the_constants_agree_with_each_other()
    test_slot_minute_is_the_slot_up_to_the_horizon()
    test_a_new_lane_is_zero_in_every_slot()
    test_a_lane_shifts_one_slot_up_and_down()
    test_a_lane_saturates_both_ways()
    test_a_lane_sets_a_slot_and_compares_every_slot()
    test_shift_cell_adds_and_subtracts_saturating()
    test_a_profile_keeps_the_choices_it_was_made_from()
    test_which_resources_are_charged_by_curve_and_which_are_timed()
    test_a_new_lease_is_charged_the_charge_function_at_age_zero()
    test_cpu_charge_is_zero_from_the_life_on_except_the_present_minute()
    test_mem_charge_is_zero_from_the_life_on_except_the_present_minute()
    test_a_flat_charge_is_the_number_given_whatever_the_curve_says()
    test_the_h_plus_slot_is_the_largest_from_the_horizon_on()
    test_the_first_minutes_rule_takes_the_larger_of_minutes_zero_and_one()
    test_the_floor_is_the_flat_cores_scaled_up_to_the_next_millicore()
    test_the_minute_of_a_charge_saturates()
    test_a_missing_or_empty_curve_charges_the_floor_and_what_is_held()
    test_mem_remaining_is_the_largest_from_the_minute_on()
    test_cpu_misfit_needs_both_over_twice_and_250_m_over()
    test_mem_misfit_needs_a_curve_and_a_working_set_above_it()
    print("test_admission_profile: PASS")
