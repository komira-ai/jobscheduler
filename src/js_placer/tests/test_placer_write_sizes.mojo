# =============================================================================
# test_placer_write_sizes.mojo: the write of the learned sizes that follows each pass of a placer (`placer_sizes.write_sizes`), on the job tables over the in-memory fake.
#
# Covers js_placer/placer_sizes.mojo (`load_sizes`, `write_sizes`); the placer-level form of test_a_write_that_did_not_commit_is_written_by_a_next_pass of test_sizes_stored_more.mojo (port of crates/js-sched-placer/src/sizes_stored_tests.rs), where the pass is a `SchedPlacer`'s and the sizes are its engine's.
#
# Differences from Rust: the first pass places a queued job, so that a walk has known a host and the bounds are set; the clock of the placer and the clock of the store are two (a `SchedPlacer` holds a copy of its clock), and the store's is set to 10 s.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked
from js_placer import BRIDGE_PAGES, observe
from js_placer.placer import SchedPlacer
from js_placer.placer_sizes import begin_teaching, load_sizes, teach
from js_placer.testing_placer import farm_placer, pass_of
from js_placer.testing_sizes import GIB, MODULE_COLD, booked, exited, runs, submit
from js_placer.testing import Tables
from js_placer.testing_stored import (
    head_of,
    held_rows,
    moved_under,
    read_fails_before_next_commit,
    row_names,
    writer_secs,
)

from clock import ManualClock

comptime SECOND_NS: UInt64 = 1_000_000_000


def _started(mut tables: Tables) raises -> SchedPlacer[ManualClock]:
    # A placer on an empty store that took the head over, taught what it found and placed one job, so that it knows its host and writes.
    tables.set_ms(10_000)
    var placer = farm_placer(MODULE_COLD)
    assert_false(Bool(load_sizes(placer, tables.jobs)))
    var teaching = begin_teaching(placer, tables.jobs, BRIDGE_PAGES)
    _ = teach(placer, teaching^)
    submit(tables, "first", "build")
    assert_equal(len(pass_of(placer, tables)), 1)
    return placer^


def _learn(placer: SchedPlacer[ManualClock], mut tables: Tables, id: String) raises:
    # The placer's sizes learn a run of the class `build` that held 2 GiB.
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var job = runs(tables, id, 1, "build", booked(2000, 4 * GIB), end)[0].copy()
    var `guard` = placer.engine()
    _ = observe(`guard`.cell[].engine.sizes, job, booked(2000, 4 * GIB))
    `guard`.release()


# Behaviour: a pass writes the sizes it learned to the store; a write that did not commit is
# written by the next pass. Catches a write counted done when the store failed it, which loses
# what the pass learned.
def test_a_pass_whose_write_did_not_commit_is_written_by_the_next_pass() raises:
    var tables = Tables()
    var placer = _started(tables)
    var written = head_of(tables)
    _learn(placer, tables, "one")
    tables.store[].fail_next()
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_true(head_of(tables)[1] == written[1], "the write failed")
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_false(head_of(tables)[1] == written[1], "the next pass wrote it")


# Behaviour: a write the head moved under, by a server that started earlier, reads the head again
# (a read that fails is let go and the next pass reads again), then the placer, which started
# later, writes every row it holds over the other's. Catches a write that goes on after the head
# moved, and a failed read that ends the placer's writes.
def test_a_write_the_head_moved_under_reads_it_again_and_then_writes_over_it() raises:
    var tables = Tables()
    var placer = _started(tables)
    _learn(placer, tables, "one")
    moved_under(tables.store.copy(), 1)
    read_fails_before_next_commit(tables.store.copy(), 0)
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_equal(writer_secs(tables), 1, "a conflict, then a read that failed")
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_equal(writer_secs(tables), 1, "a conflict, the rows read again")
    assert_equal(len(pass_of(placer, tables)), 0)
    assert_equal(writer_secs(tables), 10)
    var `guard` = placer.engine()
    var held = held_rows(`guard`.cell[].engine.sizes)
    `guard`.release()
    assert_true(row_names(tables) == held)


def main() raises:
    test_a_pass_whose_write_did_not_commit_is_written_by_the_next_pass()
    test_a_write_the_head_moved_under_reads_it_again_and_then_writes_over_it()
    print("test_placer_write_sizes: PASS")
