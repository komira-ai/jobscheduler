# =============================================================================
# test_sizes_stored.mojo: the learned sizes a server keeps in its store
# (`sizes::stored`): a start that loads what the last server wrote books every
# class from its first pass as that server would have; a start with nothing to
# load teaches as before and writes what it sizes from; of two servers only the
# one that started later writes; and every failure leaves the next write to
# write it. The job tables on the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_stored_tests.rs (the first eight
# of its sixteen tests; the other eight are in test_sizes_stored_more.mojo, none
# is left out).
#
# Differences from the Rust code:
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes`
#     and a pass is `sizes_pass` (learn the freed runs, size and place the
#     queued jobs, write the sizes), over the `Tables` of `js_placer.testing`.
#   - The Rust `teach(placer, teaching)` is `teach_history` (the name `teach`
#     is the class teacher of `testing_curves`).
#   - Tuple arguments of the Rust helpers are flat arguments.
#   - `moved_under` keeps its Rust name and meaning (another server writes the
#     head again before each of the next `left` commits); it is a helper of
#     `testing_stored` because a hook that re-arms itself is what the rig's `TestStore` gives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesChange, SizesHead, SizesWrite
from js_state import Version
from js_types import JobId

from js_placer import (
    BRIDGE_PAGES,
    Curves,
    JobSizes,
    LoadedSizes,
    begin_teaching,
    bounds_of,
    key_of,
    load_sizes,
    set_bounds,
)
from js_placer import teach as teach_history
from js_placer.sizes_stored import (
    CLASS,
    MEMORY_CHECKS,
    RUN_CURVES,
    SUMMARY,
    row_name,
)
from js_placer.sizes_teach_on import read_page
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    burst_at,
    queued_of,
    teach,
    teach_memory,
)
from js_placer.testing_sizes import (
    GIB,
    booked,
    capacity,
    exited,
    finish_at,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    HEAD,
    NOW_MS,
    booked_as,
    class_row,
    head_of,
    key_of_class,
    memory_checks,
    memory_of,
    moved_under,
    put,
    row_key,
    row_names,
    secs,
    sizes_hostless,
    sizes_in,
    start,
    summaries_of,
    summary_row,
    writer_secs,
)

comptime SECOND_NS: UInt64 = 1_000_000_000


def _loaded(tables: Tables, mut sizes: JobSizes) raises -> LoadedSizes:
    """What `load_sizes` answers, which the test needs to be something."""
    var loaded = load_sizes(tables.jobs, sizes)
    assert_true(Bool(loaded), "the load answers")
    return loaded.value().copy()


def _head_bytes(sec: UInt64) -> List[UInt8]:
    """The bytes of a head written by the server that started at `sec`
    seconds, following no job."""
    return SizesHead(secs(sec), JobsMap[JobId, Booked]()).encode()


def _of_kind(names: List[String], kind: String) -> Int:
    """How many of the row `names` are of the kind `kind`."""
    var count = 0
    for i in range(len(names)):
        if names[i].startswith(kind):
            count += 1
    return count


# Asserts that a restarted server books a class from its first pass exactly as the server before
# it would have: a class taught 24 runs of a burst, with a curve under `on`, a job of it running
# and one freed after the last server's last write; the next start loads the sizes and begins no
# teaching, and after its first pass the CPU, the memory and what sized them, the CPU and memory
# curves, the class's profiles, the summaries and the live allocations are those of the last
# server after its own next pass, which taught the same freed job. Catches a start that books
# from a history rebuilt from the newest runs with no profiles (every class flat, its sizes from
# fewer runs) until a read of every ended job ends, which releases twenty minutes apart never
# let end: a restart that changes how the farm is booked.
def test_a_restarted_server_books_a_class_from_its_first_pass_as_the_last_server_did() raises:
    var tables = Tables()
    var first = sizes_in(Curves.On)
    var started = start(first, tables)
    assert_true(Bool(started), "an empty store keeps no sizes")
    assert_equal(teach_history(first, started.take(), at(NOW_MS)), 0)
    _ = sizes_pass(tables, first, at(NOW_MS))
    teach(first, tables, "burst", 24, burst_at(20, 352, 140))
    submit(tables, "running", "burst")
    submit(tables, "freed", "burst")
    assert_equal(len(sizes_pass(tables, first, at(NOW_MS))), 2)
    finish_at(tables, "freed", 2 * GIB)
    var second = sizes_in(Curves.On)
    assert_false(Bool(start(second, tables)), "the sizes were loaded")
    _ = sizes_pass(tables, second, at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var job = queued_of(tables, "next", "burst")
    var before = booked_as(first, job)
    var after = booked_as(second, job)
    assert_true("Some(JobCurve" in before, "the class books its curve: " + before)
    assert_true("running" in before, "a job runs: " + before)
    assert_equal(after, before)


# Asserts that a start with no sizes kept teaches them as before and writes what its passes size
# from: its first pass writes the interim history (the newest runs it read) and the head, written
# by this start; the next start loads exactly that history, takes the head over and teaches
# nothing; and the server before it, whose teaching then ends, writes no more. Catches a teaching
# server that writes nothing (on a farm whose read never ends, no start would ever load a
# history), a start that rebuilds what it loaded, and two servers writing.
def test_a_start_with_no_sizes_kept_writes_what_it_sizes_from_and_the_next_start_takes_them_over() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 3, "build", booked(2000, 4 * GIB), end)
    var first = sizes_in(Curves.On)
    var started = tables.jobs.now()
    var begun = start(first, tables)
    assert_true(Bool(begun), "no sizes kept")
    var teaching = begun.take()
    _ = sizes_pass(tables, first, at(NOW_MS))
    assert_equal(writer_secs(tables), started.ns // SECOND_NS)
    var interim = summaries_of(first.held.value().interim)
    assert_equal(len(row_names(tables)), len(interim), "a row for each key")
    tables.set_ms(600_000)
    var second = sizes_in(Curves.On)
    assert_false(Bool(start(second, tables)))
    assert_true(summaries_of(second.summaries) == interim)
    assert_false(read_page(teaching, tables.jobs, first), "one page")
    _ = teach_history(first, teaching^, at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    assert_false(Bool(first.stored.writer))
    assert_equal(writer_secs(tables), 600)


# Asserts that a teaching whose read did not end (the server stopped, or a read failed) keeps the
# interim history the passes sized from as its history, the newest runs and the run a pass freed
# meanwhile, and teaches that run to the profiles. Catches a stop that drops the history the
# passes sized from, which a server's last write would then keep for the next start.
def test_a_teaching_whose_read_did_not_end_keeps_the_history_the_passes_sized_from() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 3, "build", booked(2000, 4 * GIB), end)
    var sizes = sizes_in(Curves.On)
    var teaching = begin_teaching(tables.jobs, sizes, at(NOW_MS), BRIDGE_PAGES)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    submit(tables, "late", "build")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    finish_at(tables, "late", 3 * GIB)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var interim = summaries_of(sizes.held.value().interim)
    assert_equal(len(interim), 2, "the client's history and the class's")
    assert_equal(teach_history(sizes, teaching^, at(NOW_MS)), 0, "not read through: none")
    assert_true(summaries_of(sizes.summaries) == interim)
    assert_false(Bool(sizes.held))
    var found = tables.jobs.get_job(JobId.parse("late"))
    assert_true(Bool(found), "the late job is held")
    var late = found.take()
    var held_class = sizes.profiles.value().get(key_of(late))
    assert_true(Bool(held_class), "the held run taught its class's profiles")


# Asserts that nothing is written before a host is known (runs may wait for the bounds), that a
# pass that then knows one writes the head, and that a pass that changed nothing writes nothing.
# Catches a write of runs not yet taught, and a write after every pass whatever it changed.
def test_nothing_is_written_before_a_host_is_known_or_by_a_pass_that_changed_nothing() raises:
    var tables = Tables()
    var sizes = sizes_hostless(Curves.Off)
    var begun = start(sizes, tables)
    assert_true(Bool(begun))
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_false(Bool(tables.jobs.sizes_head()), "no host known")
    set_bounds(sizes, bounds_of([capacity(8000, 16 * GIB)]))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var written = head_of(tables)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var after = head_of(tables)
    assert_true(
        after[0] == written[0] and after[1] == written[1],
        "nothing changed: nothing written",
    )


# Asserts that a start that finds the sizes a server that started after it wrote (a server
# started again late) loads them and writes nothing, its passes included. Catches a stale server
# that takes the sizes back from the newer one.
def test_a_start_that_finds_the_sizes_a_later_server_wrote_loads_them_and_writes_nothing() raises:
    var tables = Tables()
    var later = SizesWrite(
        List[SizesChange](),
        SizesHead(secs(1_000_000), JobsMap[JobId, Booked]()),
        Optional[Version](),
    )
    var outcome = tables.jobs.write_sizes(later)
    assert_true(outcome.is_ok())
    var version = outcome.version
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(0, 0, 0, 0, False)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    submit(tables, "job", "build")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var head = head_of(tables)
    assert_true(head[0] == secs(1_000_000) and head[1] == version)


def _moved(moves: Int, writes: Bool) raises:
    """One round of the take-over test: the head another server wrote at 1 s
    is moved again under the first `moves` take-overs."""
    var label = String(moves) + " moves"
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    tables.set_ms(10_000)
    moved_under(tables.store.copy(), moves)
    var sizes = sizes_in(Curves.On)
    var loaded = _loaded(tables, sizes)
    assert_equal(loaded.writes, writes, label)
    var writer: UInt64 = 10 if writes else 1
    assert_equal(writer_secs(tables), writer, label)


# Asserts that a start whose take-over of the head another server's write moved reads the head
# again and takes it over, and that one whose every take-over is moved, eight times, loads what
# the head holds and writes nothing. Catches a start that fails, or writes over a head it did not
# take over, when the server before it writes at the same moment.
def test_a_take_over_another_write_moved_is_tried_again_up_to_eight_times() raises:
    _moved(1, True)
    _moved(8, False)


# Asserts that a class's memory checks are written in a row of their own beside its class row,
# and that a restarted server loads them as the last server held them: a class taught 24 runs
# with a whole memory series (16 runs in each window) has one row of each kind, and the next
# start loads the class with the same windows and no row unread. Catches a row that is not written, a load that gives the class empty windows, and a
# window that is not kept as it was.
def test_a_classs_memory_checks_are_written_beside_its_class_row_and_loaded_with_it() raises:
    var tables = Tables()
    var first = sizes_in(Curves.On)
    var begun = start(first, tables)
    assert_true(Bool(begun))
    _ = teach_history(first, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    teach_memory(first, tables, "link", 24, [UInt32(512), UInt32(1024), UInt32(2048)])
    _ = sizes_pass(tables, first, at(NOW_MS))
    var key = key_of_class("link")
    var names = row_names(tables)
    assert_equal(_of_kind(names, CLASS), 1)
    assert_equal(_of_kind(names, MEMORY_CHECKS), 1)
    assert_true(row_name(MEMORY_CHECKS, key) in names)
    var held = memory_of(first, key)
    assert_equal(held.series.runs(), 16)
    assert_equal(held.scored.runs(), 16)
    assert_true(held.series.usable() >= 12, "the whole series is usable")
    tables.set_ms(600_000)
    var second = sizes_in(Curves.On)
    var loaded = _loaded(tables, second)
    assert_equal(loaded.classes, 1)
    assert_equal(loaded.unread, 0)
    assert_true(memory_of(second, key) == held)


# Asserts that a memory checks row of a class with no class row is unread: a load counts it
# with the rows it cannot read, gives no class its windows, and the first write deletes it while
# the rows of the class that has both stay, and that a row that does not decode is unread the
# same. Catches a load that keeps a row of a class it does not hold, one that fails on a damaged
# row, and a class given the windows of another's row.
def test_a_memory_checks_row_of_a_class_with_no_class_row_is_unread_and_deleted() raises:
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    var orphan = summary_row("orphan")[0].copy()
    var damaged = summary_row("damaged")[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(CLASS, good)), class_row())
    var checks = memory_checks()
    put(tables, row_key(row_name(MEMORY_CHECKS, good)), checks.encode())
    put(tables, row_key(row_name(MEMORY_CHECKS, orphan)), checks.encode())
    put(tables, row_key(row_name(MEMORY_CHECKS, damaged)), [UInt8(1), UInt8(2)])
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(1, 1, 2, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    assert_true(memory_of(sizes, good) == checks)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var kept: List[String] = [
        row_name(CLASS, good),
        row_name(MEMORY_CHECKS, good),
        row_name(RUN_CURVES, good),
        row_name(SUMMARY, good),
    ]
    assert_true(row_names(tables) == kept)


def main() raises:
    test_a_restarted_server_books_a_class_from_its_first_pass_as_the_last_server_did()
    test_a_start_with_no_sizes_kept_writes_what_it_sizes_from_and_the_next_start_takes_them_over()
    test_a_teaching_whose_read_did_not_end_keeps_the_history_the_passes_sized_from()
    test_nothing_is_written_before_a_host_is_known_or_by_a_pass_that_changed_nothing()
    test_a_start_that_finds_the_sizes_a_later_server_wrote_loads_them_and_writes_nothing()
    test_a_take_over_another_write_moved_is_tried_again_up_to_eight_times()
    test_a_classs_memory_checks_are_written_beside_its_class_row_and_loaded_with_it()
    test_a_memory_checks_row_of_a_class_with_no_class_row_is_unread_and_deleted()
    print("test_sizes_stored: PASS")
