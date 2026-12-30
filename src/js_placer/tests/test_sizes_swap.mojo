# Ported from crates/js-sched-placer/src/sizes_swap_tests.rs (both of its tests are here).
#
# A success whose host pushed part of it into swap held more than its peak shows: its class
# books its peak plus its swap peak (with the margin) next. The runs here go through the
# job store, so the swap peak is read back from the stored row before it is taught. The host
# is 16 GiB. A run whose memory series counts its pages in swap holds them in its series'
# peak already, and its swap peak is not added to it.

from std.testing import assert_equal, assert_true

from js_jobs import JobEnd
from js_sizing import Bounds
from js_types import MemorySeries

from js_placer import JobSizes, observe, set_bounds
from js_placer.testing import Tables
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    booked,
    bounds,
    needs,
    of_class,
    output,
    queued,
    ran,
    size,
)


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# The memory the next job of a class books after five successes booked 8 GiB that each peaked
# at 3 GiB and reported `swap` as their swap peak.
def _next_after(swap: Optional[UInt64]) raises -> UInt64:
    return _next_with_series(swap, Optional[MemorySeries]())


# `_next_after` for runs that also reported the memory series `series`.
def _next_with_series(
    swap: Optional[UInt64], series: Optional[MemorySeries]
) raises -> UInt64:
    var tables = Tables()
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    for n in range(5):
        var out = output(3 * GIB, _secs(30))
        if out.usage:
            var usage = out.usage.value().copy()
            usage.peak_swap_bytes = swap.copy()
            out.usage = Optional(usage^)
        out.memory_series = series.copy()
        var at = booked(2000, 8 * GIB)
        var ended = ran(
            tables,
            String("run-", n),
            Optional[String](),
            of_class("compile", needs(0, 0)),
            at,
            JobEnd.exited(0, out^),
        )
        var stored = tables.jobs.get_job(ended.id)
        assert_true(Bool(stored))
        var job = stored.value().copy()
        assert_true(Bool(job.result), "the stored run has its result")
        assert_true(Bool(job.result.value().usage), "the stored run has its usage")
        assert_true(
            job.result.value().usage.value().peak_swap_bytes == swap,
            "the stored run keeps its swap peak",
        )
        assert_true(observe(sizes, job, at), String("run-", n, " teaches a run"))
    var next = size(sizes, queued("next", of_class("compile", needs(0, 0))))
    return next[1]


# Asserts that a class whose runs peaked at 3 GiB and swapped 1 GiB books 5 GiB next
# (`1.2 x 4 GiB + 128 MiB`, rounded up to 256 MiB), while the same runs with a swap peak of 0,
# or with none reported (an agent from before the field), book 3840 MiB, from the peak alone.
# Catches a swap peak lost between the job's result and the estimator (the placer then books a
# class squeezed into swap what its host could not hold, run after run), and a swap peak of 0
# or an absent one counted as a swap.
def test_a_class_whose_runs_swapped_books_their_peak_plus_their_swap() raises:
    assert_equal(_next_after(Optional[UInt64](GIB)), 5 * GIB, "swapped 1 GiB")
    assert_equal(_next_after(Optional[UInt64](0)), 3840 * MIB, "a swap peak of 0")
    assert_equal(_next_after(Optional[UInt64]()), 3840 * MIB, "no swap peak reported")


# Asserts that a class whose runs' whole memory series counts their pages in swap, at most
# 4 GiB in memory and in swap together, with a swap peak of 1 GiB beside it, books 5 GiB next
# (`1.2 x 4 GiB + 128 MiB`, rounded up to 256 MiB), from the series' peak alone, with or
# without the swap peak reported; while the same series from an agent from before the flag,
# which counts no swap, books 6400 MiB (`1.2 x 5 GiB + 128 MiB`, rounded up), its peak plus
# its swap peak, as before. Each run is read back from the stored row, so the flag goes
# through the job store. Catches a run's swap counted twice, in its series and as its swap
# peak, which books its class above what it used, and an older series taught without its swap.
def test_a_class_whose_series_counts_swap_books_the_series_peak_with_no_swap_added() raises:
    var plain = MemorySeries.new(
        1, [UInt32(2048), UInt32(4096)], 2_000_000, False
    ).value().copy()
    var counting = plain.copy()
    counting.counts_swap = True
    var counted = _next_with_series(
        Optional[UInt64](GIB), Optional[MemorySeries](counting.copy())
    )
    assert_equal(counted, 5 * GIB, "a series that counts swap")
    var unreported = _next_with_series(
        Optional[UInt64](), Optional[MemorySeries](counting^)
    )
    assert_equal(unreported, 5 * GIB, "and no swap peak reported")
    var older = _next_with_series(
        Optional[UInt64](GIB), Optional[MemorySeries](plain^)
    )
    assert_equal(older, 6400 * MIB, "a series that counts no swap")


def main() raises:
    test_a_class_whose_runs_swapped_books_their_peak_plus_their_swap()
    test_a_class_whose_series_counts_swap_books_the_series_peak_with_no_swap_added()
    print("test_sizes_swap: PASS")
