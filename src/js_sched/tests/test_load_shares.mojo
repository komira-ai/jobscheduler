# =============================================================================
# test_load_shares.mojo: the previous ranking, `Load`, its exact shares, and
# `least_loaded`, `Choice` and `Charge`.
#
# Ports the six tests of crates/js-sched/src/load/shares.rs under their Rust
# names (`shares_compare_exactly`,
# `the_larger_of_the_cpu_and_memory_shares_is_the_load`,
# `a_share_past_one_still_ranks`,
# `a_resource_without_capacity_counts_for_nothing`,
# `a_capped_node_is_ranked_by_its_lease_share_too`,
# `a_tie_in_shares_goes_to_fewer_leases`) and `the_slots_are_the_predicates_slots`
# from crates/js-sched/src/load/tests.rs. Then tests of what those leave
# unrun: `least_loaded` (none, one, the least loaded at any position, the first
# of equals, a tie in shares falling to fewer leases), each comparison operator
# of `Load` on a lower, an equal and a higher pair, `Choice` equality and
# inequality when each single field differs, and `Charge` default and
# equality.
#
# Catches: a share compared by float division or an overflowing product; one
# resource alone ranking a worker; a share capped at 1; a zero capacity
# dividing or counting; a lease cap ignored or applied when absent or 0; leases
# ignored on a tie or counted before the shares; `least_loaded` choosing the
# last of equals, the first element unconditionally, or failing on an empty
# list; a comparison operator wired to the wrong direction or to strictness; a
# `Choice` equality that overlooks a field; the slot constants drifting from the
# predicate's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.profile import (
    HORIZON_MINUTES,
    PROFILE_H_PLUS,
    PROFILE_SLOTS,
)
from js_sched.load import (
    Charge,
    Choice,
    H_PLUS,
    HORIZON,
    Load,
    LoadedWorker,
    SLOTS,
    least_loaded,
)
from js_types.sched import Resources, WorkerId

comptime GIB: UInt64 = 1 << 30
comptime U64_MAX: UInt64 = 0xFFFFFFFFFFFFFFFF


def _load(
    cpu_booked: UInt64,
    cpu_capacity: UInt64,
    mem_booked: UInt64,
    mem_capacity: UInt64,
    leases: Int,
) -> Load:
    return Load.new(
        Resources.new(cpu_booked, mem_booked),
        Resources.new(cpu_capacity, mem_capacity),
        leases,
    )


def _capped(has_cap: Bool, cap: UInt64, leases: Int) -> Load:
    var capacity = Resources.new(32000, 0)
    if has_cap:
        capacity = capacity.with_lease_cap(cap)
    return Load.new(Resources.new(UInt64(leases) * 1000, 0), capacity, leases)


def _entry(name: String, load: Load) -> LoadedWorker:
    return LoadedWorker(worker=WorkerId.new(name), load=load)


def _choice(
    name: String,
    scored: Bool,
    slack_used: Bool,
    distrusted: Bool,
    concentrated: Bool,
    tie_break: Bool,
) -> Choice:
    return Choice(
        worker=WorkerId.new(name),
        scored=scored,
        slack_used=slack_used,
        distrusted=distrusted,
        concentrated=concentrated,
        tie_break=tie_break,
    )


# Catches: the slots of the load drifting from the predicate's: the slots
# (minutes `0..=HORIZON` then `H+`) must be the same set with the same numbers
# on both sides.
def test_the_slots_are_the_predicates_slots() raises:
    assert_equal(HORIZON, Int(HORIZON_MINUTES))
    assert_equal(H_PLUS, PROFILE_H_PLUS)
    assert_equal(SLOTS, PROFILE_H_PLUS + 1)
    assert_equal(SLOTS, PROFILE_SLOTS)


# Catches: a share compared by division in floats, or by a product that
# overflows: the shares one part in `u64::MAX` apart must differ, and equal
# fractions of different capacities must be equal (a tie falls to the lease
# count and the name, not to rounding).
def test_shares_compare_exactly() raises:
    var just_under = _load(U64_MAX - 1, U64_MAX, 0, GIB, 0)
    var full = _load(U64_MAX, U64_MAX, 0, GIB, 0)
    assert_true(just_under < full)
    assert_true(_load(1, 3, 0, GIB, 0) == _load(2000, 6000, 0, GIB, 0))
    assert_true(_load(1, 3, 0, GIB, 0) < _load(34, 100, 0, GIB, 0))


# Catches: only one resource ranking a worker: the load is the larger share,
# so a worker at half its cores and three quarters of its memory is as loaded
# as one at three quarters of its cores and a sixteenth of its memory, and
# more than one at half of each.
def test_the_larger_of_the_cpu_and_memory_shares_is_the_load() raises:
    var cpu_bound = _load(750, 1000, GIB, 16 * GIB, 0)
    var memory_bound = _load(500, 1000, 12 * GIB, 16 * GIB, 0)
    var both_half = _load(500, 1000, 8 * GIB, 16 * GIB, 0)
    assert_true(cpu_bound == memory_bound)
    assert_true(both_half < memory_bound)


# Catches: a share capped at 1, which ties every worker booked past its
# memory.
def test_a_share_past_one_still_ranks() raises:
    var a = _load(1000, 8000, 24 * GIB, 16 * GIB, 4)
    var b = _load(1000, 8000, 16 * GIB, 16 * GIB, 4)
    assert_true(b < a)


# Catches: a resource with no capacity dividing by zero, or counting: a worker
# that reports no memory is ranked by its cores.
def test_a_resource_without_capacity_counts_for_nothing() raises:
    var no_memory = _load(500, 1000, 7 * GIB, 0, 1)
    assert_true(no_memory == _load(500, 1000, 0, 0, 1))
    assert_true(no_memory < _load(501, 1000, 0, 0, 1))
    assert_true(_load(9, 0, 9, 0, 0) == _load(0, 5, 0, 5, 0))


# Catches: a capped node ranked by its CPUs alone: a 32-core node capped at 2
# leases that holds 1 is half used, more than a peer at 10 of 32 cores, and a
# node at its cap is more loaded than any under it. A node without a cap, or
# with a cap of 0, is ranked as before.
def test_a_capped_node_is_ranked_by_its_lease_share_too() raises:
    var peer = _load(10000, 32000, 0, 0, 10)
    assert_true(peer < _capped(True, 2, 1))
    assert_true(_capped(True, 2, 1) < _capped(True, 2, 2))
    assert_true(_capped(False, 0, 1) == _load(1000, 32000, 0, 0, 1))
    assert_true(_capped(True, 0, 1) == _capped(False, 0, 1))


# Catches: leases ignored when the shares tie, or counted before the shares.
def test_a_tie_in_shares_goes_to_fewer_leases() raises:
    var few = _load(500, 1000, GIB, 16 * GIB, 1)
    var many = _load(250, 500, GIB, 16 * GIB, 2)
    assert_true(few < many)
    assert_true(_load(1, 10, 0, GIB, 9) < _load(2, 10, 0, GIB, 0))


# Catches: `least_loaded` of no worker answering one, or failing.
def test_least_loaded_of_none_is_empty() raises:
    var none = List[LoadedWorker]()
    assert_false(Bool(least_loaded(none)))


# Catches: the only candidate not being returned.
def test_least_loaded_of_one_is_that_one() raises:
    var one = List[LoadedWorker]()
    one.append(_entry("a", _load(900, 1000, 0, 0, 3)))
    var got = least_loaded(one)
    assert_true(Bool(got))
    assert_true(got.value() == WorkerId.new("a"))


# Catches: the first element returned whatever its load, or a scan that stops
# early: the least loaded wins at the first, middle and last position.
def test_least_loaded_wins_at_any_position() raises:
    var low = _load(100, 1000, 0, 0, 1)
    var mid = _load(500, 1000, 0, 0, 1)
    var high = _load(900, 1000, 0, 0, 1)

    var first = List[LoadedWorker]()
    first.append(_entry("a", low))
    first.append(_entry("b", mid))
    first.append(_entry("c", high))
    assert_true(least_loaded(first).value() == WorkerId.new("a"))

    var middle = List[LoadedWorker]()
    middle.append(_entry("a", mid))
    middle.append(_entry("b", low))
    middle.append(_entry("c", high))
    assert_true(least_loaded(middle).value() == WorkerId.new("b"))

    var last = List[LoadedWorker]()
    last.append(_entry("a", high))
    last.append(_entry("b", mid))
    last.append(_entry("c", low))
    assert_true(least_loaded(last).value() == WorkerId.new("c"))


# Catches: the last of equals chosen instead of the first.
def test_least_loaded_takes_the_first_of_equals() raises:
    var same = _load(500, 1000, 0, 0, 2)
    var list = List[LoadedWorker]()
    list.append(_entry("z", _load(900, 1000, 0, 0, 2)))
    list.append(_entry("b", same))
    list.append(_entry("a", same))
    assert_true(least_loaded(list).value() == WorkerId.new("b"))


# Catches: a tie in shares not falling to fewer leases in the choice.
def test_least_loaded_breaks_a_tie_in_shares_by_fewer_leases() raises:
    var list = List[LoadedWorker]()
    list.append(_entry("a", _load(500, 1000, 0, 0, 5)))
    list.append(_entry("b", _load(250, 500, 0, 0, 2)))
    list.append(_entry("c", _load(500, 1000, 0, 0, 3)))
    assert_true(least_loaded(list).value() == WorkerId.new("b"))


# Catches: a comparison operator of `Load` reversed, or strict where it is
# not, on a lower, an equal and a higher pair, by share and by lease count.
def test_load_comparison_operators() raises:
    var lower = _load(100, 1000, 0, 0, 1)
    var equal = _load(100, 1000, 0, 0, 1)
    var higher = _load(200, 1000, 0, 0, 1)

    assert_true(lower == equal)
    assert_false(lower == higher)
    assert_false(lower != equal)
    assert_true(lower != higher)
    assert_true(higher != lower)

    assert_true(lower < higher)
    assert_false(lower < equal)
    assert_false(higher < lower)

    assert_true(lower <= higher)
    assert_true(lower <= equal)
    assert_false(higher <= lower)

    assert_true(higher > lower)
    assert_false(lower > equal)
    assert_false(lower > higher)

    assert_true(higher >= lower)
    assert_true(lower >= equal)
    assert_false(lower >= higher)

    # The same share, one lease against two.
    var few = _load(100, 1000, 0, 0, 1)
    var many = _load(100, 1000, 0, 0, 2)
    assert_true(few < many)
    assert_true(many > few)
    assert_true(few != many)
    assert_false(few == many)
    assert_true(few <= many)
    assert_true(many >= few)
    assert_false(many <= few)
    assert_false(few >= many)


# Catches: a `Choice` equality that overlooks a field, or an inequality not
# its negation: it differs when any single field differs.
def test_choice_equality_and_inequality() raises:
    var base = _choice("a", True, True, True, True, True)
    var same = _choice("a", True, True, True, True, True)
    assert_true(base == same)
    assert_false(base != same)

    var worker = _choice("b", True, True, True, True, True)
    var scored = _choice("a", False, True, True, True, True)
    var slack = _choice("a", True, False, True, True, True)
    var distrusted = _choice("a", True, True, False, True, True)
    var concentrated = _choice("a", True, True, True, False, True)
    var tie_break = _choice("a", True, True, True, True, False)

    assert_true(base != worker)
    assert_false(base == worker)
    assert_true(base != scored)
    assert_false(base == scored)
    assert_true(base != slack)
    assert_false(base == slack)
    assert_true(base != distrusted)
    assert_false(base == distrusted)
    assert_true(base != concentrated)
    assert_false(base == concentrated)
    assert_true(base != tie_break)
    assert_false(base == tie_break)


# Catches: a default charge that is not zero, or an equality that overlooks
# either field.
def test_charge_default_and_equality() raises:
    var zero = Charge.default()
    assert_equal(zero.cpu_millis, UInt64(0))
    assert_equal(zero.memory_bytes, UInt64(0))
    assert_true(zero == Charge(cpu_millis=0, memory_bytes=0))
    assert_false(zero != Charge(cpu_millis=0, memory_bytes=0))

    var a = Charge(cpu_millis=5, memory_bytes=7)
    assert_true(a == Charge(cpu_millis=5, memory_bytes=7))
    assert_true(a != Charge(cpu_millis=6, memory_bytes=7))
    assert_true(a != Charge(cpu_millis=5, memory_bytes=8))
    assert_false(a == zero)
    assert_true(a != zero)


def main() raises:
    test_the_slots_are_the_predicates_slots()
    test_shares_compare_exactly()
    test_the_larger_of_the_cpu_and_memory_shares_is_the_load()
    test_a_share_past_one_still_ranks()
    test_a_resource_without_capacity_counts_for_nothing()
    test_a_capped_node_is_ranked_by_its_lease_share_too()
    test_a_tie_in_shares_goes_to_fewer_leases()
    test_least_loaded_of_none_is_empty()
    test_least_loaded_of_one_is_that_one()
    test_least_loaded_wins_at_any_position()
    test_least_loaded_takes_the_first_of_equals()
    test_least_loaded_breaks_a_tie_in_shares_by_fewer_leases()
    test_load_comparison_operators()
    test_choice_equality_and_inequality()
    test_charge_default_and_equality()
    print("test_load_shares: PASS")
