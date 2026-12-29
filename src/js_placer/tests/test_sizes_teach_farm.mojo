# =============================================================================
# test_sizes_teach_farm.mojo: a teaching of the ended jobs read after the passes
# began, taught after the passes, leaves the history of one taught first. The
# job tables on the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_teach_tests.rs (one of its
# thirteen tests; the others are in test_sizes_teach.mojo,
# test_sizes_teach_more.mojo, test_sizes_teach_bridge.mojo and
# test_sizes_teach_pages.mojo). It has a file of its own because it builds two
# stores of a thousand ended jobs, and a test file runs whole under coverage.
# The helpers and the differences from the Rust code are those of
# test_sizes_teach.mojo, whose helpers this file repeats.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    Booked,
    EndReason,
    JobEnd,
    Output,
    SizedFrom,
)
from js_placer.testing_store import Read
from js_sizing import Bounds
from js_types import JobId

from js_placer import (
    JobSizes,
    Teaching,
    begin_teaching,
    day_of,
    freed,
    observe,
    set_bounds,
    sized_from,
    teach,
)
from js_placer.sizes_observe_on import freed_run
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
    finish_at,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    held_history,
    history,
    live,
    read_through,
    summaries,
    taught_first,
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


struct _Farm(Movable):
    """What a farm left: the history held, the CPU and memory each job placed
    was booked, in order, and the pages the teaching read."""

    var history: String
    var cpu: List[UInt64]
    var memory: List[UInt64]
    var pages: Int

    def __init__(out self, var history: String, pages: Int):
        self.history = history^
        self.cpu = List[UInt64]()
        self.memory = List[UInt64]()
        self.pages = pages


def _placed(tables: Tables, id: String, mut farm: _Farm) raises:
    """Adds what the allocation of `id` booked to `farm`."""
    var booking = allocation(tables, id)
    assert_false(booking.is_whole_host(), "a share is booked as a share")
    farm.cpu.append(booking.cpu_millis)
    farm.memory.append(booking.memory_bytes)


# A start over `history` with 1000 fillers and a job live, then the passes of a farm: a job
# of `build` placed, the live job and it freed, a job of `link` placed and freed with no pass
# between, and a job of each class placed after, one pass each. When `first`, the start
# teaches every ended job before the first pass (`taught_first`); else it begins a teaching and the
# teaching is read and taught after the passes have freed those jobs. Answers the history once
# taught, what each job placed was booked, in order, and the pages the teaching read (0 when
# `first`).
def _farm(first: Bool) raises -> _Farm:
    var tables = Tables()
    var ended = history(tables, 1000)
    live(tables, "live", "build")
    var sizes = _placer()
    var teaching = Optional[Teaching]()
    if first:
        assert_equal(taught_first(sizes, tables, ended), 8)
    else:
        teaching = Optional[Teaching](begin_teaching(tables.jobs, sizes, at(0), 0))
    submit(tables, "next", "build")
    assert_equal(len(_pass(tables, sizes)), 1)
    finish_at(tables, "live", 3 * GIB)
    finish_at(tables, "next", 6 * GIB)
    submit(tables, "late", "link")
    assert_equal(len(_pass(tables, sizes)), 1, "frees live and next")
    finish_at(tables, "late", 7 * GIB)
    var pages = 0
    if teaching:
        pages = read_through(teaching.value(), tables.jobs, sizes)
        assert_false(read_page(teaching.value(), tables.jobs, sizes))
        _ = tables.store[].take_reads()
        assert_false(read_page(teaching.value(), tables.jobs, sizes))
        assert_equal(
            len(tables.store[].take_reads()), 0, "read through: reads none"
        )
    var taught = 8
    if teaching:
        taught = teach(sizes, teaching.take(), at(0))
    assert_equal(taught, 8, "the eight ended runs of the history with a sample")
    submit(tables, "after-build", "build")
    assert_equal(len(_pass(tables, sizes)), 1, "frees late")
    finish_at(tables, "after-build", 2 * GIB)
    submit(tables, "after-link", "link")
    assert_equal(len(_pass(tables, sizes)), 1)
    var farm = _Farm(held_history(sizes), pages)
    _placed(tables, "next", farm)
    _placed(tables, "late", farm)
    _placed(tables, "after-build", farm)
    _placed(tables, "after-link", farm)
    return farm^


# Asserts that a teaching read and taught after the passes leaves the history, in full, that a
# start which taught every ended job before its first pass leaves (the same summaries, the
# same live allocations, nothing held), and books the jobs placed after it the same; that its
# read pages through every job (two pages for 1000 fillers and the rest); and that a job
# placed while it is read, before any run was freed, books its cold size, where the other
# start booked it from the history. The live job at its start, a job placed and freed during
# it, and one freed after the last pass before it is taught are each taught once, after the
# ended jobs. Catches a run taught twice (by the read and by a pass), one lost between the
# read and the passes, and held runs taught before the ended jobs, each of which changes the
# history.
def test_a_teaching_taught_after_the_passes_leaves_the_history_of_one_taught_first() raises:
    var first = _farm(True)
    var later = _farm(False)
    assert_equal(later.history, first.history)
    assert_equal(later.pages, 2)
    for i in range(2, 4):
        assert_equal(later.cpu[i], first.cpu[i], "after it: the same")
        assert_equal(later.memory[i], first.memory[i], "after it: the same")
    assert_equal(first.cpu[0], 3000, "from the history")
    assert_equal(first.memory[0], 11 * 256 * MIB, "from the history")
    assert_equal(later.cpu[0], 2000, "none freed yet: cold")
    assert_equal(later.memory[0], 4 * GIB, "none freed yet: cold")


def main() raises:
    test_a_teaching_taught_after_the_passes_leaves_the_history_of_one_taught_first()
    print("test_sizes_teach_farm: PASS")
