# =============================================================================
# test_sizes_stored_cover.mojo: the row names of the stored sizes and the paths of a write that
# does not commit, which the other tests of the stored sizes leave out.
# Covers `parse_name` of js_placer/sizes_stored.mojo and `unwritten`, `all_changed` and
# `_take_head` of js_placer/sizes_stored_on.mojo.
#
# Ported from the same Rust file as test_sizes_stored.mojo, crates/js-sched-placer/src/
# sizes_stored_tests.rs, for the behaviour of its write that finds the head moved; the tests
# here are not in it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesChange, SizesHead, SizesWrite
from js_sizing import StoredRunCurves, StoredTailSpans
from js_state import Version
from js_types import JobId

from js_placer import Curves, LoadedSizes, load_sizes, observe
from js_placer import teach as teach_history
from js_placer.sizes_stored import (
    CLASS,
    MEMORY_CHECKS,
    RUN_CURVES,
    SUMMARY,
    TAIL_SPANS,
    parse_name,
    row_name,
)
from js_placer.testing import Tables, at
from js_placer.testing_sizes import (
    GIB,
    booked,
    exited,
    runs,
    sizes_pass,
)
from js_placer.testing_stored import (
    HEAD,
    NOW_MS,
    class_row,
    memory_checks,
    moved_under,
    put,
    row_key,
    row_names,
    secs,
    sizes_in,
    start,
    summaries_of,
    summary_row,
    writer_secs,
)

comptime SECOND_NS: UInt64 = 1_000_000_000


# Asserts that a row name is read back to its kind and key, and that an empty name, one whose
# first byte is not ASCII, one of an odd number of hex digits and one with an upper-case digit
# name no row. Catches a name read as a row it is not, and one that fails on a damaged name.
def test_a_row_name_that_is_not_a_kind_and_the_hex_of_a_key_names_no_row() raises:
    var key = summary_row("good")[0].copy()
    var name = row_name(SUMMARY, key)
    var parsed = parse_name(name)
    assert_true(Bool(parsed), "a name of this build")
    assert_equal(parsed.value()[0], SUMMARY)
    assert_true(parsed.value()[1] == key)
    assert_false(Bool(parse_name(String(""))), "an empty name")
    assert_false(Bool(parse_name(String(chr(233)) + "a")), "a first byte past ASCII")
    assert_false(Bool(parse_name(SUMMARY + "abc")), "an odd number of digits")
    assert_false(Bool(parse_name(SUMMARY + "AB")), "an upper-case digit")


# Asserts that a write another server's write moved the head under, whose rows hold a summary, a
# class, its memory checks, its spans and its series, takes every one of those rows as stored:
# the next write deletes them, as this server holds none of them, and writes the head over the
# other server's. Catches a take of the other server's head that forgets which rows it holds,
# which leaves them beside this server's for ever.
def test_a_write_that_finds_rows_of_every_kind_deletes_those_it_does_not_hold() raises:
    var tables = Tables()
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.On)
    var begun = start(sizes, tables)
    assert_true(Bool(begun))
    _ = teach_history(sizes, begun.take(), at(NOW_MS))
    tables.store[].fail_next()
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_false(Bool(tables.jobs.sizes_head()), "the write failed")
    var good_row = summary_row("good")
    var good = good_row[0].copy()
    var rows = List[SizesChange]()
    rows.append(SizesChange(row_name(SUMMARY, good), Optional[List[UInt8]](good_row[1].copy())))
    rows.append(SizesChange(row_name(CLASS, good), Optional[List[UInt8]](class_row())))
    rows.append(
        SizesChange(
            row_name(MEMORY_CHECKS, good), Optional[List[UInt8]](memory_checks().encode())
        )
    )
    rows.append(
        SizesChange(
            row_name(TAIL_SPANS, good), Optional[List[UInt8]](StoredTailSpans().encode())
        )
    )
    rows.append(
        SizesChange(
            row_name(RUN_CURVES, good), Optional[List[UInt8]](StoredRunCurves().encode())
        )
    )
    var other = SizesWrite(
        rows^,
        SizesHead(secs(1), JobsMap[JobId, Booked]()),
        Optional[Version](),
    )
    assert_true(tables.jobs.write_sizes(other).is_ok())
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    var job = runs(tables, "build", 1, "build", booked(2000, 4 * GIB), end)[0].copy()
    _ = observe(sizes, job, booked(2000, 4 * GIB))
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 1, "a conflict: the head is the other server's")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 10, "written over the other server's head")
    var names = row_names(tables)
    assert_false(row_name(SUMMARY, good) in names, "the summary row is deleted")
    assert_false(row_name(CLASS, good) in names, "the class row is deleted")


# Asserts that a write the head moved under, while a teaching is begun and not taught, counts
# every key of the interim history changed, so the next write writes them all over the other
# server's head, and that the teaching is still held. Catches a take of the head that reads the
# history the teaching will replace, and a next write that leaves the interim rows out.
def test_a_write_the_head_moved_under_during_a_teaching_writes_the_interim_history_again() raises:
    var tables = Tables()
    var end = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 3, "build", booked(2000, 4 * GIB), end)
    tables.set_ms(600_000)
    var sizes = sizes_in(Curves.Off)
    var begun = start(sizes, tables)
    assert_true(Bool(begun), "no sizes kept")
    moved_under(tables.store.copy(), 1)
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 1, "a conflict: the head is the other server's")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_equal(writer_secs(tables), 600, "written over the other server's head")
    assert_true(Bool(sizes.held), "the teaching is still held")
    var interim = summaries_of(sizes.held.value().interim)
    assert_true(len(interim) > 0, "the interim history holds a summary")
    assert_equal(len(row_names(tables)), len(interim), "a row for each key")


# Asserts that a write that fails counts the rows it would have deleted for a row a load could
# not read as still to delete: the row stays in the store after the failed write, and is deleted
# by the next one. Catches a failed write that forgets the unread rows, which stay for ever.
def test_a_write_that_fails_deletes_the_rows_a_load_could_not_read_the_next_time() raises:
    var tables = Tables()
    var head = SizesHead(secs(1), JobsMap[JobId, Booked]())
    put(tables, HEAD, head.encode())
    put(tables, row_key("x"), List[UInt8]())
    tables.set_ms(10_000)
    var sizes = sizes_in(Curves.Off)
    var loaded = load_sizes(tables.jobs, sizes)
    var expected = LoadedSizes(0, 0, 1, 0, True)
    assert_true(Bool(loaded))
    assert_true(loaded.value() == expected)
    tables.store[].fail_next()
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_true(String("x") in row_names(tables), "the failed write deleted nothing")
    _ = sizes_pass(tables, sizes, at(NOW_MS))
    assert_false(String("x") in row_names(tables), "the next write deletes the row")
    assert_equal(writer_secs(tables), 10)


def main() raises:
    test_a_row_name_that_is_not_a_kind_and_the_hex_of_a_key_names_no_row()
    test_a_write_that_finds_rows_of_every_kind_deletes_those_it_does_not_hold()
    test_a_write_the_head_moved_under_during_a_teaching_writes_the_interim_history_again()
    test_a_write_that_fails_deletes_the_rows_a_load_could_not_read_the_next_time()
    print("test_sizes_stored_cover: PASS")
