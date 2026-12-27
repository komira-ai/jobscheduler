# =============================================================================
# test_admission_head.mojo: the head-of-queue headroom reservation: the exact
# ratio a worker is ranked by, and the first instant a blocked request fits.
#
# Ports the nine tests of crates/js-sched/src/admission/head.rs under their
# Rust names: `the_binding_ratio_is_the_larger_share`, `ratios_compare_exactly`,
# `a_lease_that_fits_now_starts_now`, `the_start_is_when_enough_is_released_
# not_when_the_worker_empties`, `a_fit_that_depends_on_an_unknown_end_has_no_
# start_time`, `an_overdue_lease_is_released_at_now`, `the_measured_load_stays_
# while_leases_end`, `memory_binds_as_well_as_cores` and `the_projected_start_
# is_no_later_than_the_start_the_full_predicate_allows`. None is left for a
# later step. Then tests of what those leave unrun: every comparison operator
# of `Ratio` each way, a worker without a resource, the largest operands, the
# first entry of a lease winning when it has two ends, a lease with no end
# never released, an end equal to now, leases listed out of order, the
# working set binding memory, and saturating sums and differences.
#
# Catches: a ratio compared inexactly or with a wrong operator; a start time
# that releases a lease early, late or never when it should; a duplicate end
# that lets the later entry win; a measured load or working set released with
# the leases; a sum or difference that wraps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.head import LeaseEnd, Ratio, binding, start_time
from js_sched.admission.ledger import LeaseCharge, WorkerLoad
from js_sched.admission.config import LoadConfig
from js_sched.admission.totals import Left
from js_types.sched import FarmTime, LeaseId, Resources
from js_types.sched.usage import LeaseCost

comptime GIB: UInt64 = 1 << 30
comptime CAP_CPU: UInt64 = 8_800
comptime CAP_MEM: UInt64 = 32 * GIB
comptime MAX: UInt64 = UInt64.MAX


def _r(num: UInt64, den: UInt64) -> Ratio:
    return Ratio.new(num, den)


def _left(
    cpu: UInt64, mem: UInt64, measured: UInt64, working_set: UInt64
) -> Left:
    return Left(
        cpu=cpu,
        mem=mem,
        fallback=measured == 0,
        floor_cpu=0,
        measured=measured,
        before=measured,
        working_set=working_set,
    )


def _lease(n: UInt64) -> LeaseId:
    return LeaseId.new(1, n)


def _some(v: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](v)


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


# Four leases of a core each.
def _four() -> List[LeaseCharge]:
    var out = List[LeaseCharge]()
    for n in range(1, 5):
        out.append(
            LeaseCharge(lease=_lease(UInt64(n)), cpu_millis=1_000, memory_bytes=0)
        )
    return out^


def _ends(
    a: Optional[UInt64],
    b: Optional[UInt64],
    c: Optional[UInt64],
    d: Optional[UInt64],
) -> List[LeaseEnd]:
    var out = List[LeaseEnd]()
    out.append(LeaseEnd(lease=_lease(1), end=a))
    out.append(LeaseEnd(lease=_lease(2), end=b))
    out.append(LeaseEnd(lease=_lease(3), end=c))
    out.append(LeaseEnd(lease=_lease(4), end=d))
    return out^


def _start(
    left: Left,
    leases: List[LeaseCharge],
    ends: List[LeaseEnd],
    need_cpu: UInt64,
    need_mem: UInt64,
    now: UInt64,
) -> Optional[UInt64]:
    return start_time(
        left, leases, ends, CAP_CPU, CAP_MEM, need_cpu, need_mem, now
    )


def _is(got: Optional[UInt64], expected: UInt64) -> Bool:
    return Bool(got) and got.value() == expected


# Catches: a binding ratio that takes the CPU share alone or the memory share
# alone, or a worker without a resource dividing by zero.
def test_the_binding_ratio_is_the_larger_share() raises:
    assert_true(binding(50, 100, 10, 100) == _r(1, 2))
    assert_true(binding(10, 100, 75, 100) == _r(3, 4))
    assert_true(binding(9, 0, 1, 4) == _r(1, 4))
    assert_true(binding(9, 0, 9, 0) == _r(0, 1))


# Catches: ratios compared by float division, or by a product that overflows.
def test_ratios_compare_exactly() raises:
    assert_true(_r(MAX - 1, MAX) < _r(MAX, MAX))
    assert_true(_r(1, 3) == _r(2_000, 6_000))
    assert_true(_r(1, 3) < _r(34, 100))


# Catches: a start time later than now for a lease that fits now.
def test_a_lease_that_fits_now_starts_now() raises:
    var l = _left(1_000, 0, 0, 0)
    var got = _start(l, _four(), _ends(_none(), _none(), _none(), _none()), 6_000, 0, 50)
    assert_true(_is(got, 50))


# Catches: the start taken when the worker empties instead of when enough is
# free: 6 cores fit once two of four leases have ended (at 900), not at the
# first end (100) and not at the last.
def test_the_start_is_when_enough_is_released_not_when_the_worker_empties() raises:
    var l = _left(4_000, 0, 0, 0)
    var early = _ends(_some(100), _some(100), _some(900), _some(900))
    assert_true(_is(_start(l, _four(), early, 6_000, 0, 0), 100))
    var spread = _ends(_some(100), _some(900), _some(900), _some(2_000))
    assert_true(_is(_start(l, _four(), spread, 6_000, 0, 0), 900))


# Catches: a lease with no end treated as released at once or at the end of
# time: the fit that depends on it has no start time, and one that does not
# depend on it has.
def test_a_fit_that_depends_on_an_unknown_end_has_no_start_time() raises:
    var l = _left(4_000, 0, 0, 0)
    var one_known = _ends(_some(100), _none(), _none(), _none())
    assert_false(Bool(_start(l, _four(), one_known, 6_000, 0, 0)))
    var two_known = _ends(_some(100), _some(200), _none(), _none())
    assert_true(_is(_start(l, _four(), two_known, 6_000, 0, 0), 200))
    var nothing = List[LeaseEnd]()
    assert_false(Bool(_start(l, _four(), nothing, 6_000, 0, 0)))


# Catches: an overdue lease (its end already past) kept charged, or released in
# the past: both overdue leases are released at now, so the lease starts at
# now.
def test_an_overdue_lease_is_released_at_now() raises:
    var l = _left(4_000, 0, 0, 0)
    var overdue = _ends(_some(100), _some(200), _some(900), _some(900))
    assert_true(_is(_start(l, _four(), overdue, 6_000, 0, 500), 500))


# Catches: the measured load released with the leases: it binds at 7 cores
# however many leases end, so the lease never fits and has no start time.
def test_the_measured_load_stays_while_leases_end() raises:
    var l = _left(7_000, 0, 7_000, 0)
    var all = _ends(_some(100), _some(100), _some(100), _some(100))
    assert_false(Bool(_start(l, _four(), all, 6_000, 0, 0)))


# Catches: memory left out of the fit: the leases release 8 GiB each and 16 GiB
# are needed on a worker charged 28 of 32, so two must end.
def test_memory_binds_as_well_as_cores() raises:
    var l = _left(0, 28 * GIB, 0, 0)
    var leases = List[LeaseCharge]()
    var known = List[LeaseEnd]()
    var ends = List[UInt64]()
    ends.append(100)
    ends.append(200)
    ends.append(300)
    for i in range(3):
        leases.append(
            LeaseCharge(lease=_lease(UInt64(i + 1)), cpu_millis=0, memory_bytes=8 * GIB)
        )
        known.append(LeaseEnd(lease=_lease(UInt64(i + 1)), end=_some(ends[i])))
    assert_true(_is(_start(l, leases, known, 0, 16 * GIB, 0), 200))


def _cost(cpu: UInt64, cold: Bool) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=0,
        limit_bytes=0,
        cold=cold,
        retry=False,
        key_hash=0,
    )


# A worker of 8 cores holding four leases of a core, one cold lease already
# admitted in this window, and the first of `releases` leases taken off.
def _worker(releases: UInt64) -> WorkerLoad:
    var at = FarmTime.from_millis(0)
    var load = WorkerLoad()
    for n in range(1, 5):
        load.insert(_lease(UInt64(n)), _cost(1_000, False), False, None)
    load.note_cold(at, LoadConfig())
    var next = UInt64(1)
    while next <= releases:
        _ = load.remove(_lease(next))
        next += 1
    return load^


# The first instant of `instants` (with the leases released by then in
# `released`) at which the full predicate admits a head of 6 cores, `cold` or
# not; empty when it never does.
def _full_start(
    cold: Bool, instants: List[UInt64], released: List[UInt64]
) -> Optional[UInt64]:
    var cfg = LoadConfig()
    var capacity = Resources.new(8_000, 32 * GIB)
    var at = FarmTime.from_millis(0)
    for i in range(len(instants)):
        var load = _worker(released[i])
        var left = load.left(at, capacity, cfg)
        var refused = load.admits(
            _cost(6_000, cold), None, left, capacity, at, False, False, cfg
        )
        if not Bool(refused):
            return Optional[UInt64](instants[i])
    return Optional[UInt64]()


# Catches: a start time later than the one the full predicate allows. The
# leases end two at 100 and two at 900; a cold head is also held by the cold
# cap, which refuses it however many leases end (the cap is full in this
# window), so its real start is later (here, never), and the projected start
# (100) is no later than that: a gate that admits only work ending by 100
# never delays it. A head that is not cold has no other limit, and its
# projected start is the real one.
def test_the_projected_start_is_no_later_than_the_start_the_full_predicate_allows() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(8_000, 32 * GIB)
    var load = _worker(0)
    var left = load.left(FarmTime.from_millis(0), capacity, cfg)
    var ends = _ends(_some(100), _some(100), _some(900), _some(900))
    var projected = start_time(
        left,
        load.charges(left),
        ends,
        cfg.cpu_limit(capacity),
        cfg.mem_limit(capacity),
        6_000,
        0,
        0,
    )
    var instants = List[UInt64]()
    instants.append(0)
    instants.append(100)
    instants.append(900)
    var released = List[UInt64]()
    released.append(0)
    released.append(2)
    released.append(4)
    var plain = _full_start(False, instants, released)
    var cold = _full_start(True, instants, released)
    assert_true(_is(projected, 100))
    assert_true(_is(plain, 100))
    assert_false(Bool(cold))
    assert_true(projected.value() <= plain.value())


# Catches: a comparison operator that is wrong for one side, or two equal
# ratios that differ in `<=`, `>=`, `==` or `!=`.
def test_every_ratio_comparison_each_way() raises:
    var small = _r(1, 3)
    var large = _r(1, 2)
    var same = _r(2, 6)
    assert_true(small < large)
    assert_false(large < small)
    assert_false(small < same)
    assert_true(large > small)
    assert_false(small > large)
    assert_false(small > same)
    assert_true(small <= large)
    assert_false(large <= small)
    assert_true(small <= same)
    assert_true(large >= small)
    assert_false(small >= large)
    assert_true(small >= same)
    assert_true(small == same)
    assert_false(small == large)
    assert_false(small != same)
    assert_true(small != large)
    assert_true(large != small)


# Catches: a worker without a resource ranked as short of it: den 0 is the
# ratio 0 whatever the numerator, equal to 0/1 and below any positive ratio.
def test_a_ratio_with_den_zero_is_zero() raises:
    assert_true(_r(5, 0) == _r(0, 1))
    assert_true(_r(MAX, 0) == _r(0, 7))
    assert_true(_r(5, 0) < _r(1, MAX))
    assert_false(_r(1, MAX) < _r(5, 0))
    assert_true(_r(0, 0) == _r(5, 0))
    assert_true(_r(0, 5) == _r(0, 1))


# Catches: a cross product narrower than 128 bits, so that the largest
# operands wrap and rank wrongly.
def test_ratios_of_the_largest_operands_rank_exactly() raises:
    assert_true(_r(MAX, 1) > _r(MAX - 1, 1))
    assert_true(_r(1, MAX) < _r(1, MAX - 1))
    assert_true(_r(MAX, MAX) == _r(1, 1))
    assert_true(_r(MAX, MAX - 1) < _r(MAX - 1, MAX - 2))
    assert_true(_r(MAX, MAX - 1) > _r(1, 1))
    assert_true(_r(MAX, 1) > _r(1, MAX))


# Catches: a binding ratio that breaks a tie wrongly or reads the pair in the
# wrong order: equal shares give that share, and the larger comes from either
# side.
def test_the_binding_ratio_of_equal_shares_is_that_share() raises:
    assert_true(binding(1, 2, 2, 4) == _r(1, 2))
    assert_true(binding(3, 4, 1, 4) == _r(3, 4))
    assert_true(binding(0, 1, 0, 1) == _r(0, 1))


# Catches: a lease with two ends where the later entry wins instead of the
# first, or a first entry with no end overridden by a later one.
def test_the_first_end_of_a_lease_wins() raises:
    var l = _left(4_000, 0, 0, 0)
    var first_known = _ends(_some(100), _some(100), _some(900), _some(900))
    first_known.append(LeaseEnd(lease=_lease(1), end=_some(5_000)))
    first_known.append(LeaseEnd(lease=_lease(3), end=_none()))
    assert_true(_is(_start(l, _four(), first_known, 6_000, 0, 0), 100))
    var first_none = _ends(_none(), _some(100), _some(200), _some(300))
    first_none.append(LeaseEnd(lease=_lease(1), end=_some(50)))
    assert_true(_is(_start(l, _four(), first_none, 6_000, 0, 0), 200))
    var first_none_alone = _ends(_none(), _none(), _none(), _none())
    first_none_alone.append(LeaseEnd(lease=_lease(1), end=_some(50)))
    assert_false(Bool(_start(l, _four(), first_none_alone, 6_000, 0, 0)))


# Catches: a lease with no end released at once: only the leases with ends are
# released, and the sum of the freed charges must reach the need.
def test_a_lease_with_no_end_is_never_released() raises:
    var l = _left(4_000, 0, 0, 0)
    var three = _ends(_some(10), _some(20), _some(30), _none())
    assert_true(_is(_start(l, _four(), three, 7_000, 0, 0), 30))
    assert_false(Bool(_start(l, _four(), three, 8_000, 0, 0)))
    var missing = List[LeaseEnd]()
    missing.append(LeaseEnd(lease=_lease(9), end=_some(1)))
    assert_false(Bool(_start(l, _four(), missing, 6_000, 0, 0)))


# Catches: leases released in the order they are listed rather than by end
# time, or an end equal to now not released at now.
def test_releases_are_taken_in_end_order_and_an_end_at_now_is_released() raises:
    var l = _left(4_000, 0, 0, 0)
    var shuffled = _ends(_some(900), _some(300), _some(600), _some(100))
    assert_true(_is(_start(l, _four(), shuffled, 6_000, 0, 0), 300))
    var at_now = _ends(_some(500), _some(500), _none(), _none())
    assert_true(_is(_start(l, _four(), at_now, 6_000, 0, 500), 500))
    var just_after = _ends(_some(501), _some(501), _none(), _none())
    assert_true(_is(_start(l, _four(), just_after, 6_000, 0, 500), 501))


# Catches: leases that end at the same instant released one at a time, so that
# a fit that needs both is reported at a later end, or ties ordered by memory
# or cores wrongly.
def test_leases_ending_together_are_released_together() raises:
    var l = _left(0, 20 * GIB, 0, 0)
    var leases = List[LeaseCharge]()
    leases.append(LeaseCharge(lease=_lease(1), cpu_millis=500, memory_bytes=4 * GIB))
    leases.append(LeaseCharge(lease=_lease(2), cpu_millis=100, memory_bytes=9 * GIB))
    leases.append(LeaseCharge(lease=_lease(3), cpu_millis=100, memory_bytes=1 * GIB))
    leases.append(LeaseCharge(lease=_lease(4), cpu_millis=0, memory_bytes=0))
    var ends = _ends(_some(70), _some(70), _some(70), _some(80))
    var l2 = _left(700, 20 * GIB, 0, 0)
    assert_true(_is(_start(l2, leases, ends, 0, 22 * GIB, 0), 70))
    assert_false(Bool(_start(l, leases, ends, 0, 33 * GIB, 0)))


# Catches: the working set released with the leases, or the measured load
# floor applied to memory (or the working set to cores): each holds its own
# resource.
def test_the_working_set_stays_while_leases_end() raises:
    var l = _left(0, 0, 0, 30 * GIB)
    var all = _ends(_some(100), _some(100), _some(100), _some(100))
    assert_false(Bool(_start(l, _four(), all, 0, 3 * GIB, 0)))
    assert_true(_is(_start(l, _four(), all, 0, 2 * GIB, 0), 0))
    assert_true(_is(_start(l, _four(), all, 8_800, 0, 0), 0))
    var measured = _left(0, 0, 8_000, 0)
    assert_true(_is(_start(measured, _four(), all, 0, 32 * GIB, 0), 0))
    assert_false(Bool(_start(measured, _four(), all, 1_000, 0, 0)))


# Catches: the caps compared with `<` rather than `<=`: a need that exactly
# fills the cap fits, one unit over does not.
def test_a_need_that_exactly_fills_the_caps_fits() raises:
    var l = _left(0, 0, 0, 0)
    var none = List[LeaseEnd]()
    assert_true(_is(_start(l, List[LeaseCharge](), none, CAP_CPU, CAP_MEM, 7), 7))
    assert_false(Bool(_start(l, List[LeaseCharge](), none, CAP_CPU + 1, 0, 7)))
    assert_false(Bool(_start(l, List[LeaseCharge](), none, 0, CAP_MEM + 1, 7)))


# Catches: a sum or difference that wraps: freed charges that overflow, a
# charge larger than the left side, or a need near the top of the range.
def test_sums_and_differences_saturate() raises:
    var l = _left(5_000, 0, 0, 0)
    var big = List[LeaseCharge]()
    big.append(LeaseCharge(lease=_lease(1), cpu_millis=MAX, memory_bytes=MAX))
    big.append(LeaseCharge(lease=_lease(2), cpu_millis=MAX, memory_bytes=MAX))
    var ends = List[LeaseEnd]()
    ends.append(LeaseEnd(lease=_lease(1), end=_some(10)))
    ends.append(LeaseEnd(lease=_lease(2), end=_some(20)))
    assert_true(_is(_start(l, big, ends, 8_800, 0, 0), 10))
    var together = List[LeaseEnd]()
    together.append(LeaseEnd(lease=_lease(1), end=_some(10)))
    together.append(LeaseEnd(lease=_lease(2), end=_some(10)))
    assert_true(_is(_start(l, big, together, 8_800, 0, 0), 10))
    var held = _left(MAX, MAX, 0, 0)
    assert_true(
        _is(start_time(held, big, ends, 10, 10, 10, 10, 0), 10)
    )
    var top = _left(1, 0, 0, 0)
    assert_true(
        _is(
            start_time(top, List[LeaseCharge](), List[LeaseEnd](), MAX, MAX, MAX, 0, 3),
            3,
        )
    )
    assert_false(
        Bool(
            start_time(
                top, List[LeaseCharge](), List[LeaseEnd](), MAX - 1, MAX, MAX, 0, 3
            )
        )
    )


# Catches: a lease-end equality that ignores the lease, the end, or whether
# there is an end.
def test_lease_ends_are_equal_only_when_lease_and_end_are() raises:
    var e = LeaseEnd(lease=_lease(1), end=Optional[UInt64](5))
    assert_true(e == LeaseEnd(lease=_lease(1), end=Optional[UInt64](5)))
    assert_false(e != LeaseEnd(lease=_lease(1), end=Optional[UInt64](5)))
    assert_true(e != LeaseEnd(lease=_lease(2), end=Optional[UInt64](5)))
    assert_true(e != LeaseEnd(lease=_lease(1), end=Optional[UInt64](6)))
    assert_true(e != LeaseEnd(lease=_lease(1), end=Optional[UInt64]()))

def main() raises:
    test_the_binding_ratio_is_the_larger_share()
    test_ratios_compare_exactly()
    test_a_lease_that_fits_now_starts_now()
    test_the_start_is_when_enough_is_released_not_when_the_worker_empties()
    test_a_fit_that_depends_on_an_unknown_end_has_no_start_time()
    test_an_overdue_lease_is_released_at_now()
    test_the_measured_load_stays_while_leases_end()
    test_memory_binds_as_well_as_cores()
    test_the_projected_start_is_no_later_than_the_start_the_full_predicate_allows()
    test_every_ratio_comparison_each_way()
    test_a_ratio_with_den_zero_is_zero()
    test_ratios_of_the_largest_operands_rank_exactly()
    test_the_binding_ratio_of_equal_shares_is_that_share()
    test_the_first_end_of_a_lease_wins()
    test_a_lease_with_no_end_is_never_released()
    test_releases_are_taken_in_end_order_and_an_end_at_now_is_released()
    test_leases_ending_together_are_released_together()
    test_the_working_set_stays_while_leases_end()
    test_a_need_that_exactly_fills_the_caps_fits()
    test_sums_and_differences_saturate()
    test_lease_ends_are_equal_only_when_lease_and_end_are()
    print("test_admission_head: PASS")
