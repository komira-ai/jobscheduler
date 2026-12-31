# =============================================================================
# test_memory_ladder.mojo: the memory ladder: the rungs an action climbs after
# it passes its own memory limit, and the lists of rungs it refuses.
#
# The port of the tests of crates/js-sched/src/scheduler/memory/tests.rs that
# read no scheduler and test the ladder:
# `the_ladder_climbs_its_rungs_then_books_the_whole_host`,
# `the_default_ladder_is_4_16_32_gib` and `a_ladder_must_ascend_and_be_positive`.
#
# Differences from the Rust tests: `from_gib` raises `LadderError` where Rust
# returns `Err`, so a test reads the error through a helper; `Some(x)` and
# `None` are compared through `_is` and `_none`; the message of every error is
# asserted by equality, where Rust checks only that it is not empty;
# `MemoryLadder.DEFAULT_GIB` is the list `default_gib()` answers.
#
# Catches: a ladder that skips a rung, climbs by doubling, passes the cap,
# books a rung at or past the cap instead of the whole host (a node cannot
# give it), or offers a rung at the cap (a kill at the largest node would run
# again); a default that is not 4, 16, 32 GiB, and one that differs from what
# the flag's default builds; a ladder that accepts an empty list, a 0, a rung
# equal to or below the one before it, or a rung that wraps in bytes, and one
# that refuses a good list.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.scheduler import GIB, LadderError, MemoryLadder


def _is(got: Optional[UInt64], want: UInt64) -> Bool:
    return Bool(got) and got.value() == want


def _none(got: Optional[UInt64]) -> Bool:
    return not Bool(got)


def _gib(*rungs: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for rung in rungs:
        out.append(rung)
    return out^


def _refused(gib: List[UInt64]) -> Optional[LadderError]:
    try:
        _ = MemoryLadder.from_gib(gib)
    except e:
        return Optional[LadderError](e)
    return Optional[LadderError]()


def test_the_ladder_climbs_its_rungs_then_books_the_whole_host() raises:
    var ladder = MemoryLadder.default()
    var cap = 64 * GIB
    assert_equal(ladder.first(), 4 * GIB)
    assert_true(_is(ladder.raised(4 * GIB, cap), 16 * GIB))
    assert_true(_is(ladder.raised(16 * GIB, cap), 32 * GIB))
    assert_true(_is(ladder.raised(32 * GIB, cap), cap), "the whole host")
    assert_true(_none(ladder.raised(cap, cap)), "killed at the cap")
    assert_true(_none(ladder.raised(65 * GIB, cap)), "past the cap")
    # A size the platform named climbs from where it is.
    assert_true(_is(ladder.raised(GIB, cap), 4 * GIB))
    assert_true(_is(ladder.raised(5 * GIB, cap), 16 * GIB))
    assert_true(_is(ladder.raised(16 * GIB + 1, cap), 32 * GIB))
    assert_true(_is(ladder.raised(0, cap), 4 * GIB))
    # A rung not below the largest node skips to the whole host.
    assert_true(_is(ladder.raised(4 * GIB, 16 * GIB), 16 * GIB))
    assert_true(_is(ladder.raised(4 * GIB, 10 * GIB), 10 * GIB))
    assert_true(_is(ladder.raised(4 * GIB, 5 * GIB), 5 * GIB))
    assert_true(_is(ladder.raised(16 * GIB, 24 * GIB), 24 * GIB))
    assert_true(_is(ladder.raised(32 * GIB, 32 * GIB + 1), 32 * GIB + 1))


def test_the_default_ladder_is_4_16_32_gib() raises:
    assert_true(MemoryLadder.default() == MemoryLadder.from_gib(_gib(4, 16, 32)))
    assert_true(MemoryLadder.default_gib() == _gib(4, 16, 32))


def test_a_ladder_must_ascend_and_be_positive() raises:
    assert_equal(_refused(List[UInt64]()).value(), LadderError.empty())
    assert_equal(_refused(_gib(0, 4)).value(), LadderError.zero())
    assert_equal(_refused(_gib(4, 0)).value(), LadderError.zero())
    assert_equal(_refused(_gib(4, 4)).value(), LadderError.not_ascending(1))
    assert_equal(_refused(_gib(4, 16, 8)).value(), LadderError.not_ascending(2))
    assert_equal(
        _refused(_gib(4, UInt64(1) << 40)).value(), LadderError.too_large(1)
    )
    assert_false(Bool(_refused(_gib(1))), "one rung is a ladder")
    var two = MemoryLadder.from_gib(_gib(2, 8))
    assert_equal(two.first(), 2 * GIB)
    assert_true(_is(two.raised(2 * GIB, 64 * GIB), 8 * GIB))
    assert_equal(
        String(LadderError.empty()), "a memory ladder needs at least one rung"
    )
    assert_equal(String(LadderError.zero()), "a memory rung must be at least 1 GiB")
    assert_equal(
        String(LadderError.not_ascending(1)),
        "memory rung 1 does not rise above the one before it",
    )
    assert_equal(
        String(LadderError.too_large(1)), "memory rung 1 is too large to book"
    )


def test_the_error_names_its_kind() raises:
    """Each error answers only its own `is_*`, and the two with a position
    differ by it."""
    assert_true(LadderError.empty().is_empty())
    assert_true(LadderError.zero().is_zero())
    assert_true(LadderError.not_ascending(3).is_not_ascending())
    assert_true(LadderError.too_large(3).is_too_large())
    assert_false(LadderError.empty().is_zero())
    assert_false(LadderError.zero().is_not_ascending())
    assert_false(LadderError.not_ascending(3).is_too_large())
    assert_false(LadderError.too_large(3).is_empty())
    assert_true(LadderError.not_ascending(1) != LadderError.not_ascending(2))
    assert_true(LadderError.not_ascending(1) != LadderError.too_large(1))


def test_the_ladder_writes_its_rungs_in_bytes() raises:
    assert_equal(
        String(MemoryLadder.from_gib(_gib(1, 2))),
        "MemoryLadder { rungs: [1073741824, 2147483648] }",
    )
    assert_true(MemoryLadder.from_gib(_gib(1, 2)) != MemoryLadder.from_gib(_gib(1, 3)))


def main() raises:
    test_the_ladder_climbs_its_rungs_then_books_the_whole_host()
    test_the_default_ladder_is_4_16_32_gib()
    test_a_ladder_must_ascend_and_be_positive()
    test_the_error_names_its_kind()
    test_the_ladder_writes_its_rungs_in_bytes()
