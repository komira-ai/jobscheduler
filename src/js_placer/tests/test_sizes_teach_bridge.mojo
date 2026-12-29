# =============================================================================
# test_sizes_teach_bridge.mojo: a begin of a teaching reads at most its pages of
# the newest freed allocations, whatever the store holds. The job tables on the
# in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_teach_tests.rs (one of its
# thirteen tests; the others are in test_sizes_teach.mojo,
# test_sizes_teach_more.mojo, test_sizes_teach_farm.mojo and
# test_sizes_teach_pages.mojo). It has a file of its own because it builds
# three stores of a thousand ended jobs, and a test file runs whole under
# coverage. The helpers and the differences from the Rust code are those of
# test_sizes_teach_more.mojo, whose helpers this file repeats.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked
from js_sizing import Bounds
from js_types import JobId

from js_placer import (
    BRIDGE_PAGES,
    JobSizes,
    begin_teaching,
    freed,
    learn_ended,
    observe,
    set_bounds,
    teach,
)
from js_placer.sizes_teach_on import read_page
from js_placer.testing import Tables, at
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    allocation,
    bounds,
    booked,
    exited,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    cancelled,
    held_history,
    history,
    read_through,
    summaries,
    teaching_text,
)

comptime SECOND_NS: UInt64 = 1_000_000_000


def _placer() -> JobSizes:
    """Sizes of the cold size of this module's tests, with no host known: the
    bounds come with a pass."""
    return JobSizes.with_cold(MODULE_COLD)


def _pass(mut tables: Tables, mut sizes: JobSizes) raises -> List[JobId]:
    """One pass of `sizes` over `tables` with the host `a` open: its bounds are
    set as the walk sets them, and the jobs it placed are answered."""
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes_pass(tables, sizes, at(0))


struct _Bridged(Movable):
    """What a begin of some pages read, and what the next job of `build` then
    booked."""

    var bridged: Int
    var sized: Booked

    def __init__(out self, bridged: Int, sized: Booked):
        self.bridged = bridged
        self.sized = sized


def _bridge(pages: Int) raises -> _Bridged:
    """A store of four 2 GiB runs of `build` and then a thousand jobs cancelled
    before they ran, a begin of `pages` pages, and a pass that books the next
    job of `build`."""
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    var later = tables.clock.now_ns() // 1_000_000
    tables.set_ms(later + 60_000)
    cancelled(tables, 1000)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), pages)
    submit(tables, "next", "build")
    _ = _pass(tables, sizes)
    return _Bridged(teaching.bridged(), allocation(tables, "next"))


# Asserts that a begin reads at most its pages of the newest freed allocations, whatever the
# store holds: over four 2 GiB runs of `build` and then a thousand jobs cancelled before they
# ran, a begin of no page reads none and books the next job of `build` cold, one of one page
# reads the thousand cancelled jobs alone (which teach nothing, so still cold), and one of two
# pages reads the four runs too and books it from them. Catches a begin that reads the store's
# whole history, as the start did before it answered ready, and one that reads oldest first.
def test_a_begin_reads_the_newest_runs_up_to_its_pages_whatever_the_store_holds() raises:
    var cold = booked(2000, 4 * GIB)
    var learned = booked(3000, 11 * 256 * MIB)
    var none = _bridge(0)
    assert_equal(none.bridged, 0, "none read")
    assert_true(none.sized == cold, "none read")
    var one = _bridge(1)
    assert_equal(one.bridged, 1000, "the cancelled jobs alone")
    assert_true(one.sized == cold, "the cancelled jobs alone")
    var two = _bridge(2)
    assert_equal(two.bridged, 1004, "and the runs before them")
    assert_true(two.sized == learned, "and the runs before them")


def main() raises:
    test_a_begin_reads_the_newest_runs_up_to_its_pages_whatever_the_store_holds()
    print("test_sizes_teach_bridge: PASS")
