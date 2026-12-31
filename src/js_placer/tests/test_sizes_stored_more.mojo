# =============================================================================
# test_sizes_stored_more.mojo: the second half of the tests of the learned sizes
# a server keeps in its store (`sizes::stored`): the spans rows, the rows that do
# not decode, a head this build cannot read, a server that keeps no profiles, the
# row of an evicted summary and a write that did not commit. The job tables on
# the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_stored_tests.rs (the last eight
# of its sixteen tests; the first eight are in test_sizes_stored.mojo, none is
# left out).
#
# Differences from the Rust code:
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes`
#     and a pass is `sizes_pass` (learn the freed runs, size and place the
#     queued jobs, write the sizes), over the `Tables` of `js_placer.testing`.
#   - The Rust `teach(placer, teaching)` is `teach_history` (the name `teach`
#     is the class teacher of `testing_curves`).
#   - Tuple arguments of the Rust helpers are flat arguments, and the end a
#     `runs` gives each run is the value `end` (Rust passed a closure that
#     made one).
#   - The Rust `before_next(move || store.fail_read_after(0))` is the helper
#     `read_fails_before_next_commit`, which the rig's `TestStore` arms.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesChange, SizesHead, SizesWrite
from js_sizing import StoredMemoryChecks, StoredRunCurves, StoredTailSpans, Summaries
from js_state import Version
from js_types import JobId

from js_placer import (
    Curves,
    JobSizes,
    LoadedSizes,
    key_of,
    load_sizes,
    observe,
)
from js_placer import teach as teach_history
from js_placer.sizes_stored import (
    CLASS,
    MEMORY_CHECKS,
    RUN_CURVES,
    SUMMARY,
    TAIL_SPANS,
    row_name,
)
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    burst_at,
    failed,
    memory_run_at,
    run_booking,
    teach,
)
from js_placer.testing_sizes import (
    GIB,
    booked,
    exited,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    HEAD,
    NOW_MS,
    class_row,
    held_rows,
    key_of_class,
    memory_checks,
    memory_of,
    put,
    read_fails_before_next_commit,
    row_key,
    row_names,
    secs,
    sizes_in,
    spans_of,
    start,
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


def _pad(n: Int, width: Int) -> String:
    """`n` in decimal, padded with zeros on the left to `width` digits."""
    var digits = String(n)
    while digits.byte_length() < width:
        var joined = "0" + digits
        digits = joined^
    return digits^


def _repeat(value: UInt32, count: Int) -> List[UInt32]:
    """`count` points of `value`."""
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _any_starts_with(names: List[String], kind: String) -> Bool:
    """Whether some row of `names` is of the kind `kind`."""
    for i in range(len(names)):
        if names[i].startswith(kind):
            return True
    return False


# Asserts that what a class's memory runs held span by span after 128 s is written in a row of
# its own beside its class row, and that a restarted server loads it as the last server held it:
# a class taught 24 runs of 200 s (2 s a point: 1 GiB to their 128th second, then 4 GiB) has
# one spans row, holding a run for each memory run its profile keeps, and the next start loads
# the class with the same spans and no row unread. Catches a spans row that is not written, a
# load that gives the class no spans or another's, and spans out of step with the runs kept.
def test_a_classs_spans_are_written_beside_its_class_row_and_loaded_with_it() raises:
    var tables = Tables()
    var first = sizes_in(Curves.On)
    var begun = start(first, tables)
    assert_true(Bool(begun))
    _ = teach_history(first, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var points = _repeat(1_024, 64)
    points.extend(_repeat(4_096, 36))
    for step in range(24):
        var id = "long-" + _pad(step, 2)
        var job = memory_run_at(tables, id, "long", 2, points)
        assert_true(observe(first, job, run_booking()), id)
    _ = sizes_pass(tables, first, at(NOW_MS))
    var key = key_of_class("long")
    var names = row_names(tables)
    assert_true(row_name(TAIL_SPANS, key) in names)
    var held = spans_of(first, key)
    assert_true(held[1] > 0)
    assert_equal(held[0].spans.len(), held[1])
    tables.set_ms(600_000)
    var second = sizes_in(Curves.On)
    var loaded = _loaded(tables, second)
    assert_equal(loaded.classes, 1)
    assert_equal(loaded.unread, 0)
    var again = spans_of(second, key)
    assert_true(again[0] == held[0] and again[1] == held[1])


# Asserts that a spans row of a class with no class row is unread: a load counts it with the
# rows it cannot read and the first write deletes it while the rows of the class that has both
# stay, and that a spans row that does not decode is unread the same. Catches a load that keeps
# a spans row of a class it does not hold, and one that fails on a damaged row.
def test_a_spans_row_of_a_class_with_no_class_row_is_unread_and_deleted() raises:
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    var orphan = summary_row("orphan")[0].copy()
    var damaged = summary_row("damaged")[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(CLASS, good)), class_row())
    var spans = StoredTailSpans()
    put(tables, row_key(row_name(TAIL_SPANS, good)), spans.encode())
    put(tables, row_key(row_name(TAIL_SPANS, orphan)), spans.encode())
    put(tables, row_key(row_name(TAIL_SPANS, damaged)), [UInt8(1), UInt8(2)])
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(1, 1, 2, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    var held = spans_of(sizes, good)
    assert_true(held[0] == spans and held[1] == 0)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var kept: List[String] = [
        row_name(CLASS, good),
        row_name(RUN_CURVES, good),
        row_name(SUMMARY, good),
        row_name(TAIL_SPANS, good),
    ]
    assert_true(row_names(tables) == kept)


# Asserts that a class row with no memory checks row (a server of a build before the row kept
# none) loads with its two windows empty, with nothing unread, and the first write writes no
# memory checks row for it. Catches a load that fails on a class with no such row, and windows
# given a class from nowhere.
def test_a_class_row_with_no_memory_checks_row_loads_with_empty_windows() raises:
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(CLASS, good)), class_row())
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = _loaded(tables, sizes)
    assert_equal(loaded.classes, 1)
    assert_equal(loaded.unread, 0)
    assert_true(memory_of(sizes, good) == StoredMemoryChecks())
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    # The class has no series row either, so its first write stores the series made from its
    # profiles, in the row of that kind alone: it still writes no memory checks row.
    var kept: List[String] = [
        row_name(CLASS, good),
        row_name(RUN_CURVES, good),
        row_name(SUMMARY, good),
    ]
    assert_true(row_names(tables) == kept)


# Asserts that a load reads every row, a page at a time, takes the summaries and classes that
# decode, leaves out every other row (a summary or a class whose bytes do not decode, a name of
# no kind this build writes, one that is not hex, and 1001 more that fill a second page) and
# counts them, and that the first write deletes them while the rows that decoded stay. Catches a
# load that fails on a damaged row, stops at its first page, or keeps rows it can never read.
def test_rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write() raises:
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    var bad = summary_row("bad")[0].copy()
    put(tables, row_key(row_name(SUMMARY, bad)), [UInt8(1), UInt8(2)])
    put(tables, row_key(row_name(CLASS, good)), class_row())
    put(tables, row_key(row_name(CLASS, bad)), [UInt8(1), UInt8(2)])
    put(tables, row_key(row_name("z", good)), class_row())
    put(tables, row_key("snothex"), List[UInt8]())
    for step in range(1001):
        put(tables, row_key("x" + _pad(step, 4)), List[UInt8]())
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(1, 1, 1005, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    # The class that decoded had no series row: its first write stores the series made from its
    # profiles.
    var kept: List[String] = [
        row_name(CLASS, good),
        row_name(RUN_CURVES, good),
        row_name(SUMMARY, good),
    ]
    assert_true(row_names(tables) == kept)


# Asserts that a head this build cannot read (a later build's) loads nothing, so the start
# teaches the sizes from the ended jobs, but is taken over, and that the first write deletes
# the rows that were written beside it (a class's memory checks row and its spans row among
# them) but for the row of a key its teaching taught, which it writes again and keeps. Catches a
# start that fails on a later build's head, one that loads rows of a head it cannot read (a
# memory checks or spans row included), and a write that deletes after it puts the same row.
def test_a_head_this_build_cannot_read_is_taken_over_and_its_rows_deleted() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var built = runs(tables, "build", 1, "build", booked(2000, 4 * GIB), end)[0].copy()
    put(tables, HEAD, [UInt8(9), UInt8(9)])
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    var bytes = good_row[1].copy()
    put(tables, row_key(row_name(SUMMARY, good)), bytes.copy())
    put(tables, row_key(row_name(CLASS, good)), class_row())
    put(tables, row_key(row_name(MEMORY_CHECKS, good)), memory_checks().encode())
    put(tables, row_key(row_name(TAIL_SPANS, good)), StoredTailSpans().encode())
    put(tables, row_key(row_name(RUN_CURVES, good)), StoredRunCurves().encode())
    put(tables, row_key("x"), List[UInt8]())
    # A row of a key the start's teaching also teaches: rewritten, not deleted.
    var build = row_name(SUMMARY, key_of(built))
    put(tables, row_key(build), bytes^)
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.Off)
    var begun = start(sizes, tables)
    assert_true(Bool(begun), "nothing loaded: a teaching")
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 10)
    var held = held_rows(sizes)
    assert_true(build in held)
    assert_true(row_names(tables) == held)


# Asserts that a server with curves off, which keeps no profiles, loads the summaries and none of
# the classes, and its first write deletes the classes' rows and their memory checks rows.
# Catches rows of profiles kept that no server holds.
def test_a_server_that_keeps_no_profiles_deletes_their_rows() raises:
    var tables = Tables()
    var first = sizes_in(Curves.On)
    var begun = start(first, tables)
    assert_true(Bool(begun))
    _ = teach_history(first, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    teach(first, tables, "burst", 2, burst_at(20, 352, 140))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var names = row_names(tables)
    assert_true(_any_starts_with(names, CLASS))
    assert_true(_any_starts_with(names, MEMORY_CHECKS))
    assert_true(_any_starts_with(names, RUN_CURVES))
    tables.set_ms(600_000)
    var second = sizes_in(Curves.Off)
    var loaded = _loaded(tables, second)
    assert_equal(loaded.classes, 1)
    assert_false(Bool(second.profiles))
    submit(tables, "job", "burst")
    _ = sizes_pass(tables, second, at(NOW_MS))
    var rows = row_names(tables)
    var only_summaries = len(rows) > 0
    for i in range(len(rows)):
        if not rows[i].startswith(SUMMARY):
            only_summaries = False
    assert_true(only_summaries, "only the summaries' rows are left")


# Asserts that the row of a summary an eviction dropped is deleted by the next write, whether
# the summary changed since the last write or not, and that a key counted changed and no longer
# held writes no row, so the
# store holds a row for exactly the summaries held; and that a run that makes no class (a
# failure of a class with no profile) counts no class changed. Catches rows of keys no server
# holds kept for ever.
def test_the_row_of_a_summary_an_eviction_dropped_is_deleted() raises:
    var tables = Tables()
    var sizes = sizes_in(Curves.On)
    var begun = start(sizes, tables)
    assert_true(Bool(begun))
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var day: UInt64 = 86_400_000
    # One class a day, each a day after the last: the fifth evicts the first. The summaries hold
    # the bytes of four keys (each of this client's keys takes the same), two of them pinned.
    var classes: List[String] = ["a", "b", "c", "d", "e"]
    for step in range(len(classes)):
        tables.set_ms(UInt64(step + 10) * day)
        var job = runs(tables, classes[step], 1, classes[step], booked(2000, 4 * GIB), end)[0].copy()
        if step == 0:
            var unit = Summaries.entry_bytes(key_of(job))
            sizes.summaries = Summaries.with_limits(4 * unit, 4 * unit, 2 * unit)
        _ = observe(sizes, job, booked(2000, 4 * GIB))
        _ = sizes_pass(tables, sizes, at(NOW_MS))
    # A key counted changed that the history no longer holds by the write, as a key an eviction
    # drops between two passes is: its row is deleted, and none is written.
    var dropped = summary_row("dropped")[0].copy()
    var failure = failed(tables, "never-1", "never")
    sizes.stored.summary_changed(dropped)
    _ = observe(sizes, failure, booked(2000, 4 * GIB))
    var never = key_of(failure)
    assert_false(never in sizes.stored.changed_classes, "no class made")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var held = held_rows(sizes)
    var summaries = List[String]()
    var names = row_names(tables)
    for i in range(len(names)):
        if names[i].startswith(SUMMARY):
            summaries.append(names[i])
    assert_false(row_name(SUMMARY, dropped) in summaries)
    assert_true(summaries == held)


# Asserts that a write that fails is written by the next pass; that a write the head moved
# under, by a server that started earlier, reads the head and the rows again (a read that fails
# is let go, and the next pass reads them again), then writes every row it holds over them and
# deletes the rows it does not hold. Catches a failed write that loses what changed, and rows of
# another server's left beside this one's.
def test_a_write_that_did_not_commit_is_written_by_a_next_pass() raises:
    var tables = Tables()
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.Off)
    var begun = start(sizes, tables)
    assert_true(Bool(begun))
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    tables.store[].fail_next()
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_false(Bool(tables.jobs.sizes_head()), "the write failed")
    var rows = List[SizesChange]()
    var one: List[UInt8] = [1]
    rows.append(SizesChange("sother", Optional[List[UInt8]](one^)))
    var other = SizesWrite(
        rows^,
        SizesHead(secs(1), JobsMap[JobId, Booked]()),
        Optional[Version](),
    )
    var outcome = tables.jobs.write_sizes(other)
    assert_true(outcome.is_ok())
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var job = runs(tables, "build", 1, "build", booked(2000, 4 * GIB), end)[0].copy()
    _ = observe(sizes, job, booked(2000, 4 * GIB))
    read_fails_before_next_commit(tables.store.copy(), 0)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 1, "a conflict, then a read that failed")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 1, "a conflict, the rows read again")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 10)
    assert_true(row_names(tables) == held_rows(sizes))


def main() raises:
    test_a_classs_spans_are_written_beside_its_class_row_and_loaded_with_it()
    test_a_spans_row_of_a_class_with_no_class_row_is_unread_and_deleted()
    test_a_class_row_with_no_memory_checks_row_loads_with_empty_windows()
    test_rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write()
    test_a_head_this_build_cannot_read_is_taken_over_and_its_rows_deleted()
    test_a_server_that_keeps_no_profiles_deletes_their_rows()
    test_the_row_of_a_summary_an_eviction_dropped_is_deleted()
    test_a_write_that_did_not_commit_is_written_by_a_next_pass()
    print("test_sizes_stored_more: PASS")
