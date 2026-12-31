# =============================================================================
# test_sizes_teach_pages.mojo: a teaching holds none of the pages it read. The
# job tables on the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_teach_tests.rs (one of its
# thirteen tests; the others are in test_sizes_teach.mojo,
# test_sizes_teach_more.mojo, test_sizes_teach_farm.mojo and
# test_sizes_teach_bridge.mojo). It has a file of its own because it builds a
# store of two thousand five hundred ended jobs, and a test file runs whole
# under coverage. The helpers and the differences from the Rust code are those
# of test_sizes_teach_more.mojo, whose helpers this file repeats.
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


# Asserts that a teaching keeps none of the ended jobs it read: over 2,500 freed jobs (three
# pages), what it holds after its second page (every field, as its `Debug` shows it) is as long
# as what it held after its first, and it is read through in three pages. Catches a
# teaching that keeps each page's jobs until it is taught, which held a farm's seven days of
# ended jobs, about 6.9 GiB, until its last page.
def test_a_teaching_holds_none_of_the_pages_it_read() raises:
    var tables = Tables()
    cancelled(tables, 2500)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    var held = List[String]()
    while read_page(teaching, tables.jobs, sizes):
        held.append(teaching_text(teaching))
    assert_equal(teaching.pages(), 3)
    assert_equal(len(held), 2)
    assert_equal(held[1].byte_length(), held[0].byte_length(), "a page's jobs are not kept")
    assert_equal(teach(sizes, teaching^, at(0)), 0)


def main() raises:
    test_a_teaching_holds_none_of_the_pages_it_read()
    print("test_sizes_teach_pages: PASS")
