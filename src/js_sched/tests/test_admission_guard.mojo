# =============================================================================
# test_admission_guard.mojo: the shape guard: a key whose curve keeps being
# wrong is charged flat for a while.
#
# Ports the four tests of crates/js-sched/src/admission/guard.rs under their
# Rust names: `two_of_the_last_three_demote`,
# `three_of_the_last_ten_demote_and_five_apart_never_do`,
# `a_demotion_lasts_eight_flat_runs_then_starts_clean` and
# `the_table_forgets_the_keys_touched_longest_ago`. The Rust test reads the key
# table directly; here a key is remembered when its history survives, which a
# second misfit shows (a remembered key with one misfit demotes, a forgotten
# one starts clean). Then tests of what those leave unrun: the runs left of an
# unknown key, the equality of RunsLeft, the memory track on its own, the
# saturating count-off of memory, the number of keys remembered, and the
# ten-run window at its edges.
#
# Catches: a trigger of 2 of the last 3 wrong at either edge; a second trigger
# missing or firing on two misfits in ten or counting more than the last ten; a
# demotion that does not last eight flat runs, does not clear the history,
# counts runs charged by curve while demoted, or lets one resource demote the
# other; a key table that grows without bound or forgets the newest keys.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.`guard` import (
    DEMOTED_RUNS,
    MAX_KEYS,
    Resource,
    RunsLeft,
    ShapeGuard,
)


def _feed(mut g: ShapeGuard, what: Resource, runs: List[Bool]) -> List[Bool]:
    var out = List[Bool]()
    for i in range(len(runs)):
        out.append(g.record(1, what, runs[i]))
    return out^


def _hits(at: List[Int], runs: Int) -> List[Bool]:
    var out = List[Bool]()
    for i in range(1, runs + 1):
        var found = False
        for j in range(len(at)):
            if at[j] == i:
                found = True
        out.append(found)
    return out^


def _bools(count: Int, mask: Int) -> List[Bool]:
    """`count` flags; flag `i` is set when bit `i` of `mask` is set."""
    var out = List[Bool]()
    for i in range(count):
        out.append(((mask >> i) & 1) == 1)
    return out^


def _none_true(values: List[Bool]) -> Bool:
    for i in range(len(values)):
        if values[i]:
            return False
    return True


def _same(a: List[Bool], b: List[Bool]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _runs(cpu: UInt32, mem: UInt32) -> RunsLeft:
    return RunsLeft(cpu=cpu, mem=mem)


# Catches: the trigger of 2 of the last 3 wrong at either edge: two misfits in a
# row and two with one run between demote; two with two runs between do not.
def test_two_of_the_last_three_demote() raises:
    var g = ShapeGuard()
    assert_true(_same(_feed(g, Resource.Cpu, _bools(2, 0b11)), _bools(2, 0b10)))
    assert_true(g.runs_left(1) == _runs(DEMOTED_RUNS, 0))
    var h = ShapeGuard()
    assert_true(
        _same(
            _feed(h, Resource.Cpu, _bools(3, 0b101)),
            _bools(3, 0b100),
        )
    )
    var k = ShapeGuard()
    assert_true(
        _same(
            _feed(k, Resource.Cpu, _bools(4, 0b1001)),
            _bools(4, 0),
        )
    )


# Catches: the second trigger missing (a misfit every third run never demotes),
# or firing on two misfits in ten, or counting more than the last ten.
def test_three_of_the_last_ten_demote_and_five_apart_never_do() raises:
    var g = ShapeGuard()
    var every_third = _bools(7, 0b1001001)
    assert_true(
        _same(
            _feed(g, Resource.Memory, every_third),
            _bools(7, 0b1000000),
        )
    )
    assert_true(g.runs_left(1) == _runs(0, DEMOTED_RUNS))
    var h = ShapeGuard()
    var fifth = List[Bool]()
    for i in range(30):
        fifth.append(i % 5 == 0)
    assert_true(_none_true(_feed(h, Resource.Memory, fifth)))
    # The window is ten runs: misfits at runs 1, 5 and 11 are two in the last
    # ten at the third, at 1, 5 and 10 three.
    var late_at = List[Int]()
    late_at.append(1)
    late_at.append(5)
    late_at.append(11)
    var k = ShapeGuard()
    assert_true(_none_true(_feed(k, Resource.Cpu, _hits(late_at, 11))))
    var inside_at = List[Int]()
    inside_at.append(1)
    inside_at.append(5)
    inside_at.append(10)
    var m = ShapeGuard()
    var inside = _feed(m, Resource.Cpu, _hits(inside_at, 10))
    assert_true(inside[len(inside) - 1])


# Catches: a demotion that does not last eight flat runs, does not clear the
# history (a second demotion right after), counts runs charged by curve while
# demoted, or one resource demoting the other.
def test_a_demotion_lasts_eight_flat_runs_then_starts_clean() raises:
    var g = ShapeGuard()
    _ = _feed(g, Resource.Cpu, _bools(2, 0b11))
    assert_true(g.runs_left(1) == _runs(8, 0))
    assert_false(g.record(1, Resource.Cpu, True))
    assert_true(g.runs_left(1) == _runs(8, 0))
    var left: UInt32 = 8
    for _ in range(8):
        left -= 1
        g.flat_run(1, Resource.Cpu)
        assert_equal(g.runs_left(1).cpu, left)
    g.flat_run(1, Resource.Cpu)
    assert_equal(g.runs_left(1).cpu, UInt32(0))
    assert_false(g.record(1, Resource.Cpu, True))
    g.flat_run(99, Resource.Memory)
    assert_true(g.runs_left(99) == _runs(0, 0))


# Catches: the key table growing without bound, and forgetting the keys touched
# most recently instead of the ones touched longest ago.
def test_the_table_forgets_the_keys_touched_longest_ago() raises:
    var g = ShapeGuard()
    for key in range(MAX_KEYS):
        _ = g.record(UInt64(key), Resource.Cpu, True)
    assert_equal(g.len(), MAX_KEYS)
    _ = g.record(5, Resource.Cpu, False)
    assert_equal(g.len(), MAX_KEYS)
    _ = g.record(UInt64.MAX, Resource.Cpu, True)
    # Key k was touched at clock k + 1, but for key 5, touched again last. Of
    # the 65 536 clocks the median is that of key 32 769: it and every key
    # older than it go, so the new key and 32 767 others stay.
    assert_equal(g.len(), MAX_KEYS // 2)
    # A remembered key holding one misfit demotes on a second; a forgotten one
    # starts clean and does not. Probing a key never grows past MAX_KEYS here.
    assert_false(g.record(32_769, Resource.Cpu, True))
    assert_true(g.record(32_770, Resource.Cpu, True))
    assert_true(g.record(UInt64.MAX, Resource.Cpu, True))
    assert_true(g.record(UInt64(MAX_KEYS - 1), Resource.Cpu, True))
    assert_false(g.record(0, Resource.Cpu, True))
    assert_true(g.record(5, Resource.Cpu, True))


# Catches: an unknown key reporting runs left, or a lookup that records the key.
def test_runs_left_of_an_unknown_key_is_zero_and_remembers_nothing() raises:
    var g = ShapeGuard()
    assert_true(g.runs_left(42) == _runs(0, 0))
    assert_equal(g.len(), 0)
    _ = g.record(1, Resource.Cpu, False)
    assert_true(g.runs_left(42) == _runs(0, 0))
    assert_equal(g.len(), 1)
    # A key below the only one held is still unknown.
    assert_true(g.runs_left(0) == _runs(0, 0))


# Catches: a Resource that equals the other one, or differs from itself.
def test_resource_equality() raises:
    assert_true(Resource.Cpu == Resource.Cpu)
    assert_false(Resource.Cpu == Resource.Memory)
    assert_true(Resource.Cpu != Resource.Memory)
    assert_false(Resource.Memory != Resource.Memory)


# Catches: RunsLeft equal when only one of its two counts differs, or unequal
# when both match.
def test_runs_left_is_equal_only_when_both_counts_match() raises:
    assert_true(_runs(3, 4) == _runs(3, 4))
    assert_false(_runs(3, 4) == _runs(3, 5))
    assert_false(_runs(3, 4) == _runs(2, 4))
    assert_false(_runs(3, 4) == _runs(4, 3))
    assert_true(_runs(0, 0) == RunsLeft(cpu=0, mem=0))
    assert_true(_runs(3, 4) != _runs(3, 5))
    assert_true(_runs(3, 4) != _runs(2, 4))
    assert_false(_runs(3, 4) != _runs(3, 4))


# Catches: memory sharing the CPU track: memory demoted by CPU misfits, memory
# not demoting on its own, a flat run of memory counting off CPU, and memory
# not saturating at zero.
def test_the_memory_track_is_its_own() raises:
    var g = ShapeGuard()
    assert_false(g.record(7, Resource.Cpu, True))
    assert_false(g.record(7, Resource.Memory, True))
    assert_true(g.record(7, Resource.Memory, True))
    assert_true(g.runs_left(7) == _runs(0, DEMOTED_RUNS))
    assert_false(g.record(7, Resource.Memory, True))
    g.flat_run(7, Resource.Memory)
    assert_true(g.runs_left(7) == _runs(0, DEMOTED_RUNS - 1))
    for _ in range(20):
        g.flat_run(7, Resource.Memory)
    assert_true(g.runs_left(7) == _runs(0, 0))
    # The CPU track kept its single misfit: a second one demotes it.
    assert_true(g.record(7, Resource.Cpu, True))
    assert_true(g.runs_left(7) == _runs(DEMOTED_RUNS, 0))


# Catches: a key count that does not grow by one per new key, or that counts a
# key again.
def test_len_counts_each_key_once() raises:
    var g = ShapeGuard()
    assert_equal(g.len(), 0)
    _ = g.record(1, Resource.Cpu, False)
    _ = g.record(1, Resource.Memory, False)
    g.flat_run(1, Resource.Cpu)
    assert_equal(g.len(), 1)
    g.flat_run(2, Resource.Memory)
    assert_equal(g.len(), 2)


# Catches: a window of ten runs that is off by one at its older edge: three
# misfits at runs 1, 4 and 10 are inside it, at 1, 4 and 11 are not.
def test_the_ten_run_window_has_its_edge_at_ten() raises:
    var in_at = List[Int]()
    in_at.append(1)
    in_at.append(4)
    in_at.append(10)
    var g = ShapeGuard()
    var inside = _feed(g, Resource.Memory, _hits(in_at, 10))
    assert_true(inside[len(inside) - 1])
    var out_at = List[Int]()
    out_at.append(1)
    out_at.append(4)
    out_at.append(11)
    var h = ShapeGuard()
    assert_true(_none_true(_feed(h, Resource.Memory, _hits(out_at, 11))))


def main() raises:
    test_two_of_the_last_three_demote()
    test_three_of_the_last_ten_demote_and_five_apart_never_do()
    test_a_demotion_lasts_eight_flat_runs_then_starts_clean()
    test_the_table_forgets_the_keys_touched_longest_ago()
    test_runs_left_of_an_unknown_key_is_zero_and_remembers_nothing()
    test_resource_equality()
    test_runs_left_is_equal_only_when_both_counts_match()
    test_the_memory_track_is_its_own()
    test_len_counts_each_key_once()
    test_the_ten_run_window_has_its_edge_at_ten()
    print("test_admission_guard: PASS")
