# =============================================================================
# test_sizes_base.mojo: the paths of the sizing helpers that the other tests of the sizes leave
# out: the class of a job that names none and runs a command of several words, what a kill
# held when its exact peak is above its series', the kill of a job that has no attempt, and the
# flat memory read from the history a teaching holds.
# Covers `class_hash` of js_placer/sizes_base.mojo, `Kill.held` of js_placer/sizes_kill.mojo,
# `retried_kill_of` of js_placer/sizes_retried.mojo and `mean_memory_under` and
# `class_mean_memory_of` of js_placer/sizes_mean_on.mojo.
#
# The tests are not in the Rust test files; each asserts a behaviour of the Rust code that its
# tests reach by other paths.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import Bounds, Day, GIB
from js_types import MemorySeries

from js_placer import ColdSize, JobSizes, observe, set_bounds
from js_placer.sizes_base import class_hash, text_hash
from js_placer.sizes_kill import Kill, _kill_run
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_mean_on import class_mean_memory_of, mean_memory_under
from js_placer.sizes_retried import retried_kill_of
from js_placer.sizes_teach import Held
from js_placer.testing import Tables, spec_of
from js_placer.testing_sizes import booked, exited, needs, of_class, queued, ran

comptime SEC: UInt64 = 1_000_000_000


# Asserts that the class of a job that names none is the hash of `run`, its image's name and
# each word of its command, NUL between them: one with a command of two words differs from one
# of the two words joined and from one of the first word alone. Catches words of a command run
# together, so that two commands share a history.
def test_the_class_of_a_job_with_a_command_of_two_words_joins_them_by_nul() raises:
    var tables = Tables()
    var two = spec_of(needs(0, 0), 600)
    two.command = ["a", "b"]
    var joined = spec_of(needs(0, 0), 600)
    joined.command = ["ab"]
    var first = spec_of(needs(0, 0), 600)
    first.command = ["a"]
    var of_two = class_hash(tables.submit_with("two", two^))
    var of_joined = class_hash(tables.submit_with("joined", joined^))
    var of_first = class_hash(tables.submit_with("first", first^))
    var nul = chr(0)
    assert_equal(of_two, text_hash("run" + nul + "team/app" + nul + "a" + nul + "b"))
    assert_equal(of_joined, text_hash("run" + nul + "team/app" + nul + "ab"))
    assert_equal(of_first, text_hash("run" + nul + "team/app" + nul + "a"))


def _kill_of(series_mib: UInt32, exact: Optional[UInt64]) -> Kill:
    """A kill whose series ran up to `series_mib` MiB and whose group held `exact`."""
    var points = List[UInt32]()
    points.append(series_mib // 2)
    points.append(series_mib)
    return Kill(
        run=_kill_run(Optional[UInt64](), 0, 2_000_000, GIB),
        day=Day(0),
        ended_ms=0,
        series=MemorySeries.new(1, points^, 2_000_000, False),
        exact_peak=exact.copy(),
    )


# Asserts that a kill held the larger of its series' peak and its exact peak: the exact one when
# it is above the series', the series' when it is not, the series' alone when there is no exact
# peak. Catches a kill held at its series' peak when the group's own peak was higher.
def test_a_kill_held_the_larger_of_its_series_peak_and_its_exact_peak() raises:
    var above = _kill_of(1024, Optional[UInt64](2 * GIB)).held()
    assert_true(Bool(above) and above.value() == 2 * GIB, "the exact peak is above")
    var below = _kill_of(2048, Optional[UInt64](GIB)).held()
    assert_true(Bool(below) and below.value() == 2 * GIB, "the series is above")
    var alone = _kill_of(1024, Optional[UInt64]()).held()
    assert_true(Bool(alone) and alone.value() == GIB, "no exact peak")


# Asserts that a job that never ran an attempt teaches no kill. Catches a queued job read as the
# kill of an attempt it does not have.
def test_a_job_with_no_attempt_teaches_no_retried_kill() raises:
    var job = queued("never", of_class("link", needs(0, 0)))
    assert_false(Bool(retried_kill_of(job, booked(2000, 4 * GIB))))


def _sizes() -> JobSizes:
    """A history whose cold memory is 1 GiB, under hosts of 64 GiB."""
    var sizes = JobSizes.with_cold(ColdSize(2_000, GIB))
    set_bounds(sizes, Optional[Bounds](Bounds(4 * GIB, 64 * GIB, 32_000)))
    return sizes^


# Asserts that while a teaching is held the flat memory of a class and the mean of a class are
# read from the interim history: a class taught a 3 GiB run is charged 3 GiB and its mean is
# 3 GiB; with a teaching held over an empty interim history the class is charged what a class
# with no run is and has no mean. Catches a flat memory read from the history the teaching will
# replace.
def test_the_flat_memory_is_read_from_the_interim_history_while_a_teaching_is_held() raises:
    var tables = Tables()
    var sizes = _sizes()
    var wide = booked(2_000, 32 * GIB)
    var job = ran(
        tables, "own-0", Optional[String](), of_class("own", needs(0, 0)), wide, exited(0, 3 * GIB, 10 * SEC)
    )
    assert_true(observe(sizes, job, wide))
    var next = tables.submit_with("own-next", of_class("own", needs(0, 0)))
    var keys = mean_keys_of(next)
    var bounds = sizes.bounds.value()
    var cold = mean_memory_under(_sizes(), keys, Day(0), bounds)
    assert_equal(mean_memory_under(sizes, keys, Day(0), bounds), 3 * GIB)
    assert_true(class_mean_memory_of(sizes, keys.own, Day(0)) == Optional[UInt64](3 * GIB))
    sizes.held = Optional[Held](Held.empty())
    assert_equal(mean_memory_under(sizes, keys, Day(0), bounds), cold)
    assert_false(Bool(class_mean_memory_of(sizes, keys.own, Day(0))))


def main() raises:
    test_the_class_of_a_job_with_a_command_of_two_words_joins_them_by_nul()
    test_a_kill_held_the_larger_of_its_series_peak_and_its_exact_peak()
    test_a_job_with_no_attempt_teaches_no_retried_kill()
    test_the_flat_memory_is_read_from_the_interim_history_while_a_teaching_is_held()
    print("test_sizes_base: PASS")
