# =============================================================================
# test_sizes_stored_curves.mojo: the series a class keeps beside its profiles,
# as a server stores and loads them (`r` rows, `StoredRunCurves`): written with
# the class's other rows, read in preference to the profiles' own record of the
# runs, converted from the profiles when a class has none, and deleted with the
# class. The job tables on the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_stored_curves_tests.rs (all ten
# tests).
#
# Differences from the Rust code:
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes`
#     and a pass is `sizes_pass` (learn the freed runs, size and place the
#     queued jobs, write the sizes), over the `Tables` of `js_placer.testing`.
#   - `first_server` and `next_server` (helpers of `testing_stored`) answer a
#     `JobSizes`, and a `NextServer` of the sizes and what they loaded.
#   - `curves_at_0` answers a `CurvesRead` of two optional `CurveRead`s (the
#     Rust `(Option<(u16, Vec<u64>)>, Option<(u16, Vec<u64>)>)`).
#   - Rust's `rows_of` (a map of the rows' bytes by name) is `_rows_of`, the
#     rows in name order, with `_bytes_of` to find one.
#   - `previous_release_reads` answers a `_Read` struct instead of a tuple.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesHead, SizesRow
from js_sizing import (
    StoredClass,
    StoredMemoryChecks,
    StoredRunCurves,
    StoredTailSpans,
)
from js_state import Cond, ResumeToken, Txn, Version
from js_types import JobId

from js_placer import (
    Curves,
    LoadedSizes,
    load_sizes,
    observe,
    set_bounds,
    take_write,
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
    memory_run_at,
    run_booking,
    series_run,
    teach_both,
)
from js_placer.testing_sizes import sizes_pass
from js_placer.testing_stored import (
    CurveRead,
    CurvesRead,
    HEAD,
    NOW_MS,
    class_row,
    curves_at_0,
    curves_of,
    first_server,
    key_of_class,
    next_server,
    put,
    row_key,
    row_names,
    secs,
    sizes_in,
    start,
    summary_row,
)


def _head_bytes(sec: UInt64) -> List[UInt8]:
    """The bytes of a head written by the server that started at `sec`
    seconds, following no job."""
    return SizesHead(secs(sec), JobsMap[JobId, Booked]()).encode()


def _delete(tables: Tables, name: String) raises:
    """Deletes the row `name` of the sizes the store holds, as a server of a
    build that never wrote it would have left the store."""
    var txn = Txn().delete(row_key(name), Cond.any())
    _ = tables.store[].inner()[].txn(txn^)


def _rows_of(tables: Tables) raises -> List[SizesRow]:
    """The rows of the sizes the store holds, in name order."""
    return tables.jobs.sizes_rows(Optional[ResumeToken]()).rows.copy()


def _bytes_of(rows: List[SizesRow], name: String) -> List[UInt8]:
    """The bytes of the row `name` of `rows`; none when it is not there."""
    for i in range(len(rows)):
        if rows[i].name == name:
            return rows[i].bytes.copy()
    return List[UInt8]()


def _has_row(rows: List[SizesRow], name: String) -> Bool:
    """Whether `rows` holds the row `name`."""
    for i in range(len(rows)):
        if rows[i].name == name:
            return True
    return False


def _changed(before: List[SizesRow], after: List[SizesRow]) -> List[String]:
    """The names of the rows of `after` that `before` does not hold with the
    same bytes."""
    var out = List[String]()
    for i in range(len(after)):
        if not _has_row(before, after[i].name) or _bytes_of(before, after[i].name) != after[i].bytes:
            out.append(after[i].name)
    return out^


def _version(tables: Tables) raises -> Version:
    """The version of the head the store holds."""
    var stored = tables.jobs.sizes_head()
    assert_true(Bool(stored), "the store holds a head")
    return stored.value().version


def _fill16(value: UInt16, count: Int) -> List[UInt16]:
    """`count` points of `value`."""
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


def _fill32(value: UInt32, count: Int) -> List[UInt32]:
    """`count` points of `value`."""
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _fill64(value: UInt64, count: Int) -> List[UInt64]:
    """`count` points of `value`."""
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _widen(points: List[UInt32]) -> List[UInt64]:
    """`points` as the wider figure the curves are read in."""
    var out = List[UInt64]()
    for i in range(len(points)):
        out.append(UInt64(points[i]))
    return out^


def _read(period_secs: UInt16, var values: List[UInt64]) -> Optional[CurveRead]:
    """A curve read: its period in seconds and its points."""
    return Optional[CurveRead](CurveRead(period_secs, values^))


def _has_curve(found: Optional[CurveRead], period_secs: UInt16, var values: List[UInt64]) raises:
    """Asserts that `found` is the curve of `period_secs` and `values`."""
    assert_true(Bool(found), "the class has a curve")
    assert_true(found.value() == CurveRead(period_secs, values^))


# Asserts that the series a class kept are written in a row of their own beside its class row,
# and that a restarted server loads them as the last server held them: a class taught three runs
# of 20 s (a core, 1 GiB) has one series row, holding three CPU series and three memory series,
# and the next start loads the class with the same series, reads its curves as they were (CPU in
# 2 s points of 1,000 millicores, memory in 1 s points of 1,024 MiB), has nothing unread, and its
# first pass writes nothing, having nothing to convert. Catches a series row that is not
# written, a load that gives the class no series or another's, and a restart that rewrites
# every class.
def test_the_series_of_a_class_are_written_beside_its_class_row_and_loaded_with_it() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    var names = row_names(tables)
    assert_true(row_name(RUN_CURVES, key) in names)
    var held = curves_of(first, key)
    assert_equal(held.cpu.len(), 3)
    assert_equal(held.memory.len(), 3)
    var curves = curves_at_0(first, key)
    assert_true(
        curves == CurvesRead(_read(2, _fill64(1_000, 10)), _read(1, _fill64(1_024, 20)))
    )
    var second = next_server(tables, 600_000)
    assert_equal(second.loaded.classes, 1)
    assert_equal(second.loaded.unread, 0)
    assert_true(curves_of(second.sizes, key) == held)
    var head = _version(tables)
    # A curve is read once a host is known: after a pass.
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    assert_true(curves_at_0(second.sizes, key) == curves)
    assert_true(_version(tables) == head)


# Asserts that a class with no series row (a server of the build before it wrote the class) has
# its series converted from its profiles when it is loaded, and that its first pass stores them
# once: a class taught three runs of 20 s, its series row deleted, loads with its CPU series as
# the agent sent them (2 s points of a core, the profile's slots being 2 s) and its memory as the
# profile's 2 s slots (ten points of 1,024 MiB where the agent sent twenty of a second); the pass
# writes the row, and the start after it loads the same series, converts nothing and writes
# nothing. Catches a class that restarts with no curve, a conversion that is not stored, and one
# stored again by every start.
def test_a_class_with_no_series_row_has_them_converted_from_its_profiles_and_stored_once() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    var held = curves_of(first, key)
    _delete(tables, row_name(RUN_CURVES, key))
    var second = next_server(tables, 600_000)
    assert_equal(second.loaded.classes, 1)
    assert_equal(second.loaded.unread, 0)
    var converted = curves_of(second.sizes, key)
    assert_true(converted.cpu == held.cpu)
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    assert_true(
        curves_at_0(second.sizes, key)
        == CurvesRead(_read(2, _fill64(1_000, 10)), _read(2, _fill64(1_024, 10)))
    )
    var names = row_names(tables)
    assert_true(row_name(RUN_CURVES, key) in names)
    var third = next_server(tables, 1_200_000)
    assert_equal(third.loaded.classes, 1)
    assert_equal(third.loaded.unread, 0)
    assert_true(curves_of(third.sizes, key) == converted)
    var head = _version(tables)
    _ = sizes_pass(tables, third.sizes, at(NOW_MS))
    assert_true(_version(tables) == head)


# Asserts how a memory run's part after 128 s is converted when a class has no series row: a class
# taught three runs of 200 s at 2 s a point (1,024 MiB to the 128th second, 2,048 MiB to the 168th,
# then 4,096 MiB), with its series row deleted, is read from its spans row (the most in each span
# of 32 s: 2,048 in the first, 4,096 after) as 64 points of 1,024, 16 of 2,048 and 20 of 4,096, and,
# with its spans row deleted too (a build before the spans), from its peak after 128 s over the
# whole tail: 64 of 1,024 and 36 of 4,096. Catches a conversion that ignores the spans the class
# kept and one that reads a tail as flat when it has spans.
def test_a_memory_runs_tail_is_converted_from_its_spans_or_else_its_peak() raises:
    var tables = Tables()
    var first = sizes_in(Curves.On)
    var begun = start(first, tables)
    assert_true(Bool(begun))
    _ = teach_history(first, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var points = _fill32(1_024, 64)
    points.extend(_fill32(2_048, 20))
    points.extend(_fill32(4_096, 16))
    for step in range(3):
        var id = "tail-" + String(step)
        var job = memory_run_at(tables, id, "tail", 2, points)
        assert_true(observe(first, job, run_booking()), id)
    _ = sizes_pass(tables, first, at(NOW_MS))
    var key = key_of_class("tail")
    var whole = curves_at_0(first, key).memory.copy()
    _has_curve(whole, 2, _widen(points))
    _delete(tables, row_name(RUN_CURVES, key))
    var second = next_server(tables, 600_000)
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    var spans = _fill32(1_024, 64)
    spans.extend(_fill32(2_048, 16))
    spans.extend(_fill32(4_096, 20))
    _has_curve(curves_at_0(second.sizes, key).memory.copy(), 2, _widen(spans))
    _delete(tables, row_name(RUN_CURVES, key))
    _delete(tables, row_name(TAIL_SPANS, key))
    var third = next_server(tables, 1_200_000)
    _ = sizes_pass(tables, third.sizes, at(NOW_MS))
    var peak = _fill32(1_024, 64)
    peak.extend(_fill32(4_096, 36))
    _has_curve(curves_at_0(third.sizes, key).memory.copy(), 2, _widen(peak))


# Asserts that a series row of a class with no class row is unread, and so is one that does not
# decode (it is cut short): a load counts them with
# the rows it cannot read, gives no class their series, and the first write deletes them while
# the rows of the class that has all of its own stay. Catches a load that keeps the row of a
# class it does not hold, and one that fails on a damaged row.
def test_a_series_row_of_a_class_with_no_class_row_or_that_does_not_decode_is_unread_and_deleted() raises:
    var tables = Tables()
    put(tables, HEAD, _head_bytes(1))
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    var orphan = summary_row("orphan")[0].copy()
    var damaged = summary_row("damaged")[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(CLASS, good)), class_row())
    var curves = StoredRunCurves()
    put(tables, row_key(row_name(RUN_CURVES, good)), curves.encode())
    put(tables, row_key(row_name(RUN_CURVES, orphan)), curves.encode())
    put(tables, row_key(row_name(RUN_CURVES, damaged)), [UInt8(1), UInt8(2)])
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(1, 1, 2, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    assert_true(curves_of(sizes, good) == curves)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var kept: List[String] = [
        row_name(CLASS, good),
        row_name(RUN_CURVES, good),
        row_name(SUMMARY, good),
    ]
    assert_true(row_names(tables) == kept)


# Asserts that the rows of a class an eviction drops are all deleted by the next write, its
# series row among them: two classes taught three runs each, the bound then set to hold one
# class less than they hold and a run of the later class learned; the class whose last run ended
# first is dropped, and the store holds no row of its key, every kind, while the later class
# keeps its rows. Catches a series row left behind for ever by a class no server holds.
def test_the_series_row_of_a_class_an_eviction_dropped_is_deleted() raises:
    var tables = Tables()
    var first = first_server(tables, "old", 3)
    teach_both(first, tables, "new", 3, 16, 1024, 20)
    _ = sizes_pass(tables, first, at(NOW_MS))
    var old_key = key_of_class("old")
    var new_key = key_of_class("new")
    var kinds: List[String] = [CLASS, MEMORY_CHECKS, TAIL_SPANS, RUN_CURVES]
    var names = row_names(tables)
    for k in range(len(kinds)):
        assert_true(row_name(kinds[k], old_key) in names, kinds[k])
        assert_true(row_name(kinds[k], new_key) in names, kinds[k])
    first.profiles.value().bound_under_held()
    var job = series_run(tables, "new-more", "new", _fill16(16, 10), 2)
    assert_true(observe(first, job, run_booking()))
    _ = sizes_pass(tables, first, at(NOW_MS))
    names = row_names(tables)
    for k in range(len(kinds)):
        assert_false(row_name(kinds[k], old_key) in names, kinds[k])
        assert_true(row_name(kinds[k], new_key) in names, kinds[k])


struct _Read(Movable):
    """What the build before the `r` kind read of the rows of a store: its
    class rows with their names, the spans it read and the names it counted
    unread."""

    var class_names: List[String]
    var classes: List[StoredClass]
    var spans: List[StoredTailSpans]
    var unread: List[String]

    def __init__(out self):
        self.class_names = List[String]()
        self.classes = List[StoredClass]()
        self.spans = List[StoredTailSpans]()
        self.unread = List[String]()


# What the build before the `r` kind does with the rows of a store, as a mirror of its loader and
# not that build's code, which a test of this build cannot run: it reads the rows of the kinds it
# writes (`s`, `c`, `m` and `t`) by the decoders of this build, which no change here touches, and
# counts a row of any other kind unread, to delete it with the next write (the loader's arm for a
# kind it does not know is the one `rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write`
# in `sizes_stored_tests` runs). Answers what it read of each class (its profiles, its memory checks, its spans) and the
# names it counts unread.
def _previous_release_reads(tables: Tables) raises -> _Read:
    var out = _Read()
    var rows = _rows_of(tables)
    for i in range(len(rows)):
        var name = rows[i].name.copy()
        if name.startswith(CLASS):
            var class_ = StoredClass.decode(rows[i].bytes)
            assert_true(Bool(class_), "a class")
            out.class_names.append(name)
            out.classes.append(class_.take())
        elif name.startswith(TAIL_SPANS):
            var spans = StoredTailSpans.decode(rows[i].bytes)
            assert_true(Bool(spans), "spans")
            out.spans.append(spans.take())
        elif name.startswith(MEMORY_CHECKS):
            assert_true(Bool(StoredMemoryChecks.decode(rows[i].bytes)), "memory checks")
        elif name.startswith(SUMMARY):
            pass
        else:
            out.unread.append(name)
    return out^


# Asserts that the build before the `r` kind reads what this build writes and loses only the
# series: after a pass of three runs, every `c`, `m` and `t` row decodes by the decoders that
# build has (the shapes are unchanged), the profiles and spans it reads are what this build
# holds, and the one row it cannot read is the class's `r` row, which it counts unread and
# deletes. Catches a change to the shape of a row the build before reads, and a series kept in a
# row that build would take for its own.
def test_the_build_before_reads_the_class_and_spans_rows_and_deletes_the_series_row() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    var read = _previous_release_reads(tables)
    assert_equal(len(read.unread), 1)
    assert_equal(read.unread[0], row_name(RUN_CURVES, key))
    var held_class = first.profiles.value().get(key)
    assert_true(Bool(held_class), "the class is held")
    assert_equal(len(read.classes), 1)
    assert_equal(read.class_names[0], row_name(CLASS, key))
    assert_true(read.classes[0] == held_class.value().stored())
    assert_equal(len(read.spans), 1)
    assert_true(read.spans[0] == held_class.value().stored_spans())


# Asserts that a class that learns another run has its series row written again with it: a class
# taught three runs, then a fourth (a CPU run of 20 s and a memory run of 20 s of one-second
# points, which a conversion from the profile's two-second slots would read as ten points), is
# written by the next pass; the start after it holds the four series of each resource as the last
# server held them, reads the class's curves as it did (memory in one-second points) and writes
# nothing. Catches a series row that is stored once and not replaced, which would convert the
# newest run from the profile at every restart and lose what the agent recorded.
def test_a_class_that_learns_another_run_has_its_series_row_written_again() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    var cpu = series_run(tables, "both-cpu", "both", _fill16(16, 10), 2)
    assert_true(observe(first, cpu, run_booking()))
    var memory = memory_run_at(tables, "both-mem", "both", 1, _fill32(1_024, 20))
    assert_true(observe(first, memory, run_booking()))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var held = curves_of(first, key)
    assert_equal(held.cpu.len(), 4)
    assert_equal(held.memory.len(), 4)
    var read = curves_at_0(first, key)
    _has_curve(read.memory.copy(), 1, _fill64(1_024, 20))
    var second = next_server(tables, 600_000)
    assert_equal(second.loaded.classes, 1)
    assert_equal(second.loaded.unread, 0)
    assert_true(curves_of(second.sizes, key) == held)
    var head = _version(tables)
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    assert_true(curves_at_0(second.sizes, key) == read)
    assert_true(_version(tables) == head)


# Asserts that a class whose series row holds fewer runs than its profiles keep has the missing
# ones converted and stored, the others kept: a class taught two runs, whose series row is
# kept, then a third (a CPU run and a memory run of one-second points) written to its class row
# only (the series row put back as of two runs), loads with three series of each resource, the
# two the row held and the third read from the profile (CPU as the agent sent it; memory in
# two-second points, ten of 1 GiB). Its first pass writes the series row alone, no other row
# changing, and the start after it converts nothing and writes nothing. Catches a class that
# restarts without the run its row lacks, a conversion that is not stored, and one that rewrites
# the rows it did not change.
def test_a_series_row_that_holds_fewer_runs_than_the_profiles_keep_has_the_missing_ones_converted() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 2)
    var key = key_of_class("both")
    var name = row_name(RUN_CURVES, key)
    var of_two = _bytes_of(_rows_of(tables), name)
    var cpu = series_run(tables, "both-cpu", "both", _fill16(16, 10), 2)
    assert_true(observe(first, cpu, run_booking()))
    var memory = memory_run_at(tables, "both-mem", "both", 1, _fill32(1_024, 20))
    assert_true(observe(first, memory, run_booking()))
    _ = sizes_pass(tables, first, at(NOW_MS))
    var held = curves_of(first, key)
    assert_equal(held.cpu.len(), 3)
    assert_equal(held.memory.len(), 3)
    assert_true(_bytes_of(_rows_of(tables), name) != of_two)
    put(tables, row_key(name), of_two^)
    var before = _rows_of(tables)
    var second = next_server(tables, 600_000)
    assert_equal(second.loaded.classes, 1)
    assert_equal(second.loaded.unread, 0)
    var completed = curves_of(second.sizes, key)
    assert_equal(completed.cpu.len(), 3)
    assert_equal(completed.memory.len(), 3)
    assert_true(completed.cpu == held.cpu)
    assert_false(completed.memory == held.memory)
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    assert_true(
        curves_at_0(second.sizes, key)
        == CurvesRead(_read(2, _fill64(1_000, 10)), _read(2, _fill64(1_024, 10)))
    )
    var after = _rows_of(tables)
    var changed = _changed(before, after)
    assert_equal(len(changed), 1)
    assert_equal(changed[0], name)
    assert_true(_bytes_of(after, name) == completed.encode())
    var third = next_server(tables, 1_200_000)
    assert_true(curves_of(third.sizes, key) == completed)
    var head = _version(tables)
    _ = sizes_pass(tables, third.sizes, at(NOW_MS))
    assert_true(_version(tables) == head)


# Asserts that a conversion a write did not commit is stored by the next pass: a class whose
# series row is gone loads with its series converted; the pass that writes them fails, so the
# store holds no series row; the next pass writes it. Catches a converted series that is counted
# stored when its write failed, and so is lost until the class next learns a run.
def test_a_conversion_whose_write_did_not_commit_is_written_by_the_next_pass() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    var name = row_name(RUN_CURVES, key)
    _delete(tables, name)
    var second = next_server(tables, 600_000)
    tables.store[].fail_next()
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    var names = row_names(tables)
    assert_false(name in names)
    _ = sizes_pass(tables, second.sizes, at(NOW_MS))
    assert_true(_bytes_of(_rows_of(tables), name) == curves_of(second.sizes, key).encode())


# Asserts that a server that keeps no profiles deletes no series row it never read: a class
# whose series row is gone (a server of the build before wrote it) is loaded by a server with
# curves off, which keeps no class; the write it takes deletes the class's rows, and names no
# series row, as none is stored. Catches a delete for every class of the store that has no
# series row, however large it is.
def test_a_server_that_keeps_no_profiles_names_no_series_row_it_never_read() raises:
    var tables = Tables()
    var first = first_server(tables, "both", 3)
    var key = key_of_class("both")
    _delete(tables, row_name(RUN_CURVES, key))
    tables.set_ms(600_000)
    var second = sizes_in(Curves.Off)
    var loaded = load_sizes(tables.jobs, second)
    assert_true(Bool(loaded))
    assert_equal(loaded.value().classes, 1)
    assert_equal(loaded.value().unread, 0)
    set_bounds(second, second.bounds.copy())
    var taken = take_write(second)
    assert_true(Bool(taken), "a write is taken")
    var rows = taken.value().write.rows.copy()
    var deletes_class = False
    for i in range(len(rows)):
        if rows[i].name == row_name(CLASS, key) and not Bool(rows[i].bytes):
            deletes_class = True
        assert_false(rows[i].name.startswith(RUN_CURVES), "no series row is named")
    assert_true(deletes_class, "the class's row is deleted")


def main() raises:
    test_the_series_of_a_class_are_written_beside_its_class_row_and_loaded_with_it()
    test_a_class_with_no_series_row_has_them_converted_from_its_profiles_and_stored_once()
    test_a_memory_runs_tail_is_converted_from_its_spans_or_else_its_peak()
    test_a_series_row_of_a_class_with_no_class_row_or_that_does_not_decode_is_unread_and_deleted()
    test_the_series_row_of_a_class_an_eviction_dropped_is_deleted()
    test_the_build_before_reads_the_class_and_spans_rows_and_deletes_the_series_row()
    test_a_class_that_learns_another_run_has_its_series_row_written_again()
    test_a_series_row_that_holds_fewer_runs_than_the_profiles_keep_has_the_missing_ones_converted()
    test_a_conversion_whose_write_did_not_commit_is_written_by_the_next_pass()
    test_a_server_that_keeps_no_profiles_names_no_series_row_it_never_read()
    print("test_sizes_stored_curves: PASS")
