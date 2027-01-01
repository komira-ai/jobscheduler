# =============================================================================
# test_sizes_stored_bounds.mojo: the lower bounds of the learned sizes a server
# keeps in its store (`sizes::stored`): a `b` row beside a summary's `s` row,
# written with it, deleted once its key has no bound, and given back to the
# summary a start loads, so a restart charges a class whose runs were cancelled
# what they held. The job tables on the in-memory fake, every clock the test's.
#
# The port of crates/js-sched-placer/src/sizes_stored_bounds_tests.rs: all six
# of its tests, under the names the Rust file gives them.
#
# Differences from Rust:
#
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes` and
#     a pass is `sizes_pass` (learn the freed runs, size and place the queued
#     jobs, write the sizes), over the `Tables` of `js_placer.testing`.
#   - The Rust `teach(placer, teaching)` is `teach_history`.
#   - Tuple arguments of the Rust helpers are flat arguments, and the end a
#     `runs` gives each run is the value `end` (Rust passed a closure that made
#     one).
#   - The loader of the build before the `b` kind is `_previous_release_reads`,
#     which matches the row kinds as strings.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobRecord
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesHead
from js_sizing import (
    Basis,
    Bounds,
    Day,
    Key,
    Outcome,
    Run,
    StoredClass,
    StoredMemoryChecks,
    StoredRunCurves,
    StoredTailSpans,
    Summaries,
    encode_bounds,
    encode_summary,
)
from js_state import ResumeToken
from js_types import JobId

from js_placer import (
    Curves,
    JobSizes,
    LoadedSizes,
    client_key_of,
    key_of,
    load_sizes,
    observe,
)
from js_placer import teach as teach_history
from js_placer.sizes_base import day_of
from js_placer.sizes_stored import (
    BOUNDS,
    CLASS,
    MEMORY_CHECKS,
    RUN_CURVES,
    SUMMARY,
    TAIL_SPANS,
    parse_name,
    row_name,
)
from js_placer.testing import Tables, at
from js_placer.testing_curves import cancelled_of
from js_placer.testing_sizes import GIB, booked, exited, needs, of_class, runs, sizes_pass
from js_placer.testing_stored import (
    HEAD,
    NOW_MS,
    put,
    row_key,
    row_names,
    secs,
    sizes_in,
    start,
    summary_row,
)


def _today() -> Day:
    # The day the servers size on.
    return day_of(at(NOW_MS))


def _started(tables: Tables) raises -> JobSizes:
    # A server that started on an empty store and taught what it found.
    var sizes = sizes_in(Curves.On)
    var begun = start(sizes, tables)
    assert_true(Bool(begun), "an empty store keeps no sizes")
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    return sizes^


def _cancel(
    mut sizes: JobSizes, mut tables: Tables, id: String, class_: String, peak: UInt64
) raises -> JobRecord:
    # Teaches `sizes` a run of `class_` cancelled after it held `peak`: the run.
    var job = cancelled_of(tables, id, of_class(class_, needs(0, 0)), peak, Optional[UInt64](), 60)
    assert_false(observe(sizes, job, booked(2000, 4 * GIB)))
    return job^


def _bound_of(sizes: JobSizes, key: Key) -> Optional[UInt64]:
    # The lower bound `sizes`' history reads for `key` today.
    return sizes.summaries.memory_lower_bound(key, _today())


def _bounds_rows(tables: Tables) raises -> List[String]:
    # The names of the `b` rows the store holds.
    var out = List[String]()
    var names = row_names(tables)
    for i in range(len(names)):
        if names[i].startswith(BOUNDS):
            out.append(names[i].copy())
    return out^


def _sorted(var names: List[String]) -> List[String]:
    # `names` in ascending order (insertion sort).
    for i in range(1, len(names)):
        var at_ = i
        while at_ > 0 and names[at_] < names[at_ - 1]:
            var held = names[at_].copy()
            names[at_] = names[at_ - 1].copy()
            names[at_ - 1] = held^
            at_ -= 1
    return names^


def _pair(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return _sorted(out^)


def _same_rows(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _records(sizes: JobSizes) -> List[List[UInt8]]:
    # Every key `sizes` holds with the stored form of its summary and of its bounds, in key order.
    var out = List[List[UInt8]]()
    var keys = sizes.summaries.keys()
    for i in range(len(keys)):
        var row = keys[i].encode()
        var found = sizes.summaries.get(keys[i])
        if found:
            row.extend(encode_summary(found.value()))
            var bounds = encode_bounds(found.value())
            if bounds:
                row.append(1)
                row.extend(bounds.take())
            else:
                row.append(0)
        out.append(row^)
    return out^


def _same_records(a: List[List[UInt8]], b: List[List[UInt8]]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


# Asserts a class's bound is written beside its summary and a start loads it back: a run of
# `cov` cancelled at 20 GiB writes a `b` row for the class and one for its client's history, each
# taught the run, and the next start reads 20 GiB for the class, its summaries' rows the same as
# the last server's. Catches a bound lost at a restart (the class charged as if it had never run
# until it ends another), and a `b` row written for a key with no bound.
def test_a_class_s_bound_is_written_beside_its_summary_and_loaded_with_it() raises:
    var tables = Tables()
    var first = _started(tables)
    var job = _cancel(first, tables, "cancel", "cov", 20 * GIB)
    var key = key_of(job)
    var client = client_key_of(job)
    _ = sizes_pass(tables, first, at(NOW_MS))
    var expected = _pair(row_name(BOUNDS, key), row_name(BOUNDS, client))
    assert_true(_same_rows(_bounds_rows(tables), expected))
    tables.set_ms(600_000)
    var second = sizes_in(Curves.On)
    assert_false(Bool(start(second, tables)), "the sizes were loaded")
    var bound = _bound_of(second, key)
    assert_true(Bool(bound) and bound.value() == 20 * GIB)
    assert_true(_same_records(_records(second), _records(first)))


def _previous_release_reads(tables: Tables, mut summaries: Summaries) raises -> List[String]:
    # What the release before the `b` kind reads of the store's rows: its loader takes each `s` row by the summary decoder this build keeps unchanged (version 3), each `c`, `m`, `t` and `r` row by the decoders of its kind, which this build does not change, and counts a row of any other kind unread, to delete it with the next write. Fills `summaries` with the summaries it holds and answers the names it counts unread.
    var unread = List[String]()
    var page = tables.jobs.sizes_rows(Optional[ResumeToken]())
    for i in range(len(page.rows)):
        var name = page.rows[i].name.copy()
        var bytes = page.rows[i].bytes.copy()
        var parsed = parse_name(name)
        if not parsed:
            unread.append(name^)
            continue
        var kind = parsed.value()[0].copy()
        var key = parsed.value()[1].copy()
        if kind == SUMMARY:
            summaries.insert_encoded(key, bytes)
        elif kind == CLASS:
            assert_true(Bool(StoredClass.decode(bytes)), "a class")
        elif kind == MEMORY_CHECKS:
            assert_true(Bool(StoredMemoryChecks.decode(bytes)), "memory checks")
        elif kind == TAIL_SPANS:
            assert_true(Bool(StoredTailSpans.decode(bytes)), "spans")
        elif kind == RUN_CURVES:
            assert_true(Bool(StoredRunCurves.decode(bytes)), "series")
        else:
            unread.append(name^)
    return unread^


# Asserts that the release before the `b` kind, which a rollback starts on this build's store,
# reads every summary this build writes and loses only the bounds: after three runs of `cov`
# that held 2 GiB and one cancelled at 20 GiB, every `s`, `c`, `m`, `t` and `r` row decodes by
# the decoders that release has, the class's mean and most memory read 2 GiB there as this build's
# samples do, with no bound, and the only rows it counts unread (and so deletes with its next
# write) are the class's and its client's `b` rows. Catches a bound kept inside the summary
# record, which the release before would refuse (the key cold) or read as another figure, and a
# load that fails on the new kind.
def test_the_release_before_reads_the_summaries_and_deletes_the_bounds_rows() raises:
    var tables = Tables()
    var first = _started(tables)
    var end = exited(0, 2 * GIB, 30_000_000_000)
    for job in runs(tables, "ok", 3, "cov", booked(2000, 4 * GIB), end):
        assert_true(observe(first, job, booked(2000, 4 * GIB)))
    var job = _cancel(first, tables, "cancel", "cov", 20 * GIB)
    var key = key_of(job)
    var client = client_key_of(job)
    _ = sizes_pass(tables, first, at(NOW_MS))
    var summaries = Summaries()
    var unread = _previous_release_reads(tables, summaries)
    assert_true(_same_rows(unread, _pair(row_name(BOUNDS, key), row_name(BOUNDS, client))))
    var held_max = first.summaries.max_memory(key, _today())
    assert_true(Bool(held_max) and held_max.value() == 20 * GIB)
    var old_mean = summaries.mean_memory(key, _today())
    assert_true(Bool(old_mean) and old_mean.value() == 2 * GIB)
    var new_mean = first.summaries.mean_memory(key, _today())
    assert_true(Bool(new_mean) and new_mean.value() == old_mean.value())
    var old_max = summaries.max_memory(key, _today())
    assert_true(Bool(old_max) and old_max.value() == 2 * GIB)
    assert_false(Bool(summaries.memory_lower_bound(key, _today())))


# Asserts a `b` row is deleted once its key has no bound: a cancel at 20 GiB followed by 32
# successes of the class (the bound leaves their ring) leaves no `b` row after the next write,
# though the class's summary row is written again. Catches a bound kept in the store after it
# left the history, which a restart would charge again.
def test_a_bounds_row_is_deleted_once_its_key_has_no_bound() raises:
    var tables = Tables()
    var sizes = _started(tables)
    var key = key_of(_cancel(sizes, tables, "cancel", "cov", 20 * GIB))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_true(row_name(BOUNDS, key) in _bounds_rows(tables))
    var end = exited(0, 2 * GIB, 30_000_000_000)
    for job in runs(tables, "ok", 32, "cov", booked(2000, 4 * GIB), end):
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)))
    assert_false(Bool(_bound_of(sizes, key)))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(len(_bounds_rows(tables)), 0)
    assert_true(row_name(SUMMARY, key) in row_names(tables))


# Asserts a delete of a `b` row that did not commit is written by a next pass: the store fails
# the write that deletes it, and the pass after deletes it. Catches a delete counted done when the
# write failed, which would leave the bound in the store for the next start to charge.
def test_a_bounds_delete_that_did_not_commit_is_written_by_a_next_pass() raises:
    var tables = Tables()
    var sizes = _started(tables)
    var key = key_of(_cancel(sizes, tables, "cancel", "cov", 20 * GIB))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var end = exited(0, 2 * GIB, 30_000_000_000)
    for job in runs(tables, "ok", 32, "cov", booked(2000, 4 * GIB), end):
        _ = observe(sizes, job, booked(2000, 4 * GIB))
    tables.store[].fail_next()
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_true(row_name(BOUNDS, key) in _bounds_rows(tables), "the write failed")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(len(_bounds_rows(tables)), 0)


def _bound_row(name: String, peak: UInt64) raises -> Tuple[Key, List[UInt8], List[UInt8]]:
    # A key of the client `kbf` on the platform `name`, and its summary's record and lower bounds record after a run cancelled at `peak` on day 3.
    var key = summary_row(name)[0].copy()
    var summaries = Summaries()
    var run = Run(Outcome.Cancelled, 60_000_000, peak, 4 * GIB, None, 0, 0, 0, None, None, False)
    _ = summaries.observe(key, run, Day(3), Bounds.default())
    var summary = summaries.get(key).value().copy()
    return Tuple[Key, List[UInt8], List[UInt8]](
        key^, encode_summary(summary), encode_bounds(summary).value().copy()
    )


# Asserts a `b` row is given to the summary of its key once every row is read, whatever their
# order (its name sorts before the summary's), and one of a key with no summary row, or one that
# does not decode, is left out and deleted by the next write: the store then holds the good
# key's `s` and `b` rows alone. Catches a bound dropped because its row came first, a bound read
# for a key whose summary is gone, and a damaged row read as a bound.
def test_a_bounds_row_of_a_key_with_no_summary_or_that_does_not_decode_is_unread_and_deleted() raises:
    var tables = Tables()
    var head = SizesHead(secs(1), JobsMap[JobId, Booked]())
    put(tables, HEAD, head.encode())
    var good_row = _bound_row("good", 12 * GIB)
    var good = good_row[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(BOUNDS, good)), good_row[2].copy())
    var bad_row = _bound_row("bad", 12 * GIB)
    var bad = bad_row[0].copy()
    put(tables, row_key(row_name(SUMMARY, bad)), bad_row[1].copy())
    var damaged = List[UInt8]()
    damaged.append(1)
    damaged.append(2)
    put(tables, row_key(row_name(BOUNDS, bad)), damaged^)
    var lone_row = _bound_row("lone", 12 * GIB)
    var lone = lone_row[0].copy()
    put(tables, row_key(row_name(BOUNDS, lone)), lone_row[2].copy())
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(2, 0, 2, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    var bound = _bound_of(sizes, good)
    assert_true(Bool(bound) and bound.value() == 12 * GIB)
    assert_false(Bool(_bound_of(sizes, bad)))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    var kept = List[String]()
    kept.append(row_name(BOUNDS, good))
    kept.append(row_name(SUMMARY, bad))
    kept.append(row_name(SUMMARY, good))
    assert_true(_same_rows(row_names(tables), _sorted(kept^)))


# Asserts the `b` rows written beside a head this build cannot read are deleted with the rest of
# its rows: nothing is loaded, the start teaches from the ended jobs, and its first write keeps no
# `b` row of the rows it found. Catches bounds loaded from a later build's sizes.
def test_the_bounds_rows_beside_a_head_this_build_cannot_read_are_deleted() raises:
    var tables = Tables()
    var junk = List[UInt8]()
    junk.append(9)
    junk.append(9)
    put(tables, HEAD, junk^)
    var good_row = _bound_row("good", 12 * GIB)
    var good = good_row[0].copy()
    put(tables, row_key(row_name(SUMMARY, good)), good_row[1].copy())
    put(tables, row_key(row_name(BOUNDS, good)), good_row[2].copy())
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var begun = start(sizes, tables)
    assert_true(Bool(begun), "nothing loaded: a teaching")
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_false(Bool(_bound_of(sizes, good)))
    assert_equal(len(row_names(tables)), 0)


def main() raises:
    test_a_class_s_bound_is_written_beside_its_summary_and_loaded_with_it()
    test_the_release_before_reads_the_summaries_and_deletes_the_bounds_rows()
    test_a_bounds_row_is_deleted_once_its_key_has_no_bound()
    test_a_bounds_delete_that_did_not_commit_is_written_by_a_next_pass()
    test_a_bounds_row_of_a_key_with_no_summary_or_that_does_not_decode_is_unread_and_deleted()
    test_the_bounds_rows_beside_a_head_this_build_cannot_read_are_deleted()
    print("test_sizes_stored_bounds: PASS")
