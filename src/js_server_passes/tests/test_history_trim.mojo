# =============================================================================
# test_history_trim.mojo: the tick's prune of the job store's usage history
# (`HistoryTrim`): the oldest rows past the window, at most `HISTORY_PAGES`
# pages of `HISTORY_PAGE` rows a pass.
#
# The port of crates/js-lease-server/src/job_store/history_trim_tests.rs: the
# tests `a_pass_deletes_the_oldest_pages_past_the_window_and_no_more`, `a_pass_
# that_fails_part_way_keeps_its_first_pages` and `a_trim_logs_the_records_it_
# deleted_and_warns_when_the_store_fails`.
#
# Differences from the Rust tests: the store is the rig's (`tables()`), a
# `Duration` is a number of nanoseconds, the `tracing` lines are those of the
# `LogSink` the trim is given (`LogSink.capturing()`), which keeps every line
# said, so the second and third checks read the lines after the ones before.
#
# Catches a pass that deletes the whole backlog at once (one long run of the
# tick), one that deletes the newest rows first, an index entry left behind, a
# window read in days for milliseconds or the other way round, a failure
# swallowed as success, a failed pass that loses or undoes what it deleted, a
# failure the trim swallows without a word, and a line on every pass of an idle
# store.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_jobs._log import LogSink
from js_jobs_suite.interfere import INJECTED, Interfere
from js_jobs_suite.shared import Shared
from js_state import Cond, StoreTime, Txn
from js_state_conformance import FakeBackend
from js_types import HostId
from js_usage import (
    AllocationId,
    DrainOutcome,
    ENDED_ID_PREFIX,
    ENDED_PREFIX,
    EndedReason,
    EndedRow,
    ended_writes,
)

from js_server_passes.history_trim import (
    HISTORY_PAGE,
    HISTORY_PAGES,
    HistoryTrim,
)
from js_server_passes.testing import Tables, tables

comptime _DAY_MS: UInt64 = 86_400_000
"""Milliseconds in a day."""

comptime _DAYS: UInt64 = 90
"""The window of the tests, in days."""

comptime _NOW_MS: UInt64 = 100 * _DAY_MS
"""The store's time of the passes: a hundred days in."""

comptime _Trim = HistoryTrim[Interfere[Shared[FakeBackend.S]]]


def _ended(id: String, end: UInt64) raises -> EndedRow:
    """The record of the allocation of job `id`, ended at `end` ms."""
    return EndedRow(
        id=AllocationId.parse(id),
        profile=None,
        host=Optional[HostId](HostId.new("host-a")),
        booked=None,
        queued_ms=Optional[UInt64](0),
        run_ms=Optional[UInt64](1),
        ended_reason=EndedReason.Released,
        drain_outcome=DrainOutcome.None_,
        give_up_outcome=None,
        estimated_end=None,
        actual_end=end,
        error_ms=None,
        used=None,
        cpu_series=None,
        class_=None,
        attempt=None,
        memory_series=None,
        started_ms=None,
        prediction=None,
        end=None,
    )


def _pad(n: Int) -> String:
    """`n` as five digits."""
    var text = String(n)
    while text.byte_length() < 5:
        var joined = "0" + text
        text = joined^
    return text


def _store_with(old: Int) raises -> Tables:
    """A store holding `old` records that ended before the window (at 0 ms to
    `old - 1` ms), the one that ended exactly at its edge (`edge`) and one
    inside it (`recent`), each with its index entry, as the free of a job's
    allocation writes them."""
    var r = tables()
    var rows = List[EndedRow]()
    for n in range(old):
        rows.append(_ended("old-" + _pad(n), UInt64(n)))
    rows.append(_ended("edge", _NOW_MS - _DAYS * _DAY_MS))
    rows.append(_ended("recent", _NOW_MS - 1))
    for i in range(len(rows)):
        var writes = ended_writes(rows[i])
        var txn = Txn()
        for k in range(len(writes)):
            txn = txn^.put(writes[k].key.copy(), writes[k].value.copy(), Cond.any())
        var outcome = r.store[].txn(txn^)
        assert_true(outcome.is_ok(), "a history row commits")
    return r^


def _kept(r: Tables) raises -> List[String]:
    """The ids the record keys of the store name, in key order (oldest end
    first)."""
    var out = List[String]()
    var rows = r.store[].scan_prefix(ENDED_PREFIX)
    for i in range(len(rows)):
        var parts = rows[i].key.split("/")
        out.append(String(parts[len(parts) - 1]))
    return out^


def _entries(r: Tables) raises -> Int:
    """How many index entries the store holds."""
    return len(r.store[].scan_prefix(ENDED_ID_PREFIX))


def _at(ms: UInt64) -> StoreTime:
    """The store's time `ms` milliseconds after its origin."""
    return StoreTime(ms * 1_000_000)


def _trim(r: Tables, log: LogSink) -> _Trim:
    """The trim of the rig's store with the window of the tests."""
    return _Trim(r.store.copy(), _DAYS, log)


def test_a_pass_deletes_the_oldest_pages_past_the_window_and_no_more() raises:
    """A pass over a backlog deletes exactly the oldest `HISTORY_PAGES` pages
    of `HISTORY_PAGE` rows, each with its index entry; the next pass deletes
    the rest of the backlog and then a pass deletes nothing; and the row that
    ended exactly at the window's edge, and the one inside it, are kept."""
    var per_pass = HISTORY_PAGES * HISTORY_PAGE
    var r = _store_with(per_pass + 3)
    var trim = _trim(r, LogSink())
    assert_equal(trim.pass_once(_at(_NOW_MS)), UInt64(per_pass))
    var left = _kept(r)
    assert_equal(len(left), 3 + 2)
    assert_equal(left[0], "old-" + _pad(per_pass))
    assert_equal(_entries(r), 3 + 2)
    assert_equal(trim.pass_once(_at(_NOW_MS)), UInt64(3))
    left = _kept(r)
    assert_equal(len(left), 2)
    assert_equal(left[0], "edge")
    assert_equal(left[1], "recent")
    assert_equal(_entries(r), 2)
    assert_equal(
        trim.pass_once(_at(_NOW_MS)),
        UInt64(0),
        "a pass with nothing past the window",
    )
    assert_equal(
        trim.pass_once(_at(_NOW_MS + 1)),
        UInt64(1),
        "the edge goes a millisecond on",
    )
    left = _kept(r)
    assert_equal(len(left), 1)
    assert_equal(left[0], "recent")


def test_a_pass_that_fails_part_way_keeps_its_first_pages() raises:
    """A pass whose second page's batch fails answers the store's error and
    keeps the first page's deletes, and the next pass finishes the backlog."""
    var r = _store_with(2 * HISTORY_PAGE)
    var trim = _trim(r, LogSink())
    r.store[].fail_after(1)
    var failed = False
    try:
        _ = trim.pass_once(_at(_NOW_MS))
    except:
        failed = True
    assert_true(failed, "the failed page was not answered")
    assert_equal(len(_kept(r)), HISTORY_PAGE + 2)
    assert_equal(trim.pass_once(_at(_NOW_MS)), UInt64(HISTORY_PAGE))
    var left = _kept(r)
    assert_equal(len(left), 2)
    assert_equal(left[0], "edge")
    assert_equal(left[1], "recent")


def test_a_trim_logs_the_records_it_deleted_and_warns_when_the_store_fails() raises:
    """What the job pass's trim logs: nothing when nothing is past the window,
    one line with the count when it deleted records, and a warning that carries
    the store's error when the store failed, after which the next trim still
    deletes the rest."""
    var log = LogSink.capturing()
    var r = _store_with(2 * HISTORY_PAGE)
    var trim = _trim(r, log)
    r.store[].fail_after(0)
    trim.trim(_at(_NOW_MS))
    var failed = log.lines()
    assert_equal(len(failed), 1)
    assert_true(failed[0].startswith("WARN "), failed[0])
    assert_true(
        "deleting usage history past its retention failed" in failed[0],
        failed[0],
    )
    assert_true(String(INJECTED) in failed[0], failed[0])
    assert_equal(len(_kept(r)), 2 * HISTORY_PAGE + 2)

    trim.trim(_at(_NOW_MS))
    var deleted = log.lines()
    assert_equal(len(deleted), 2)
    assert_true(deleted[1].startswith("INFO "), deleted[1])
    assert_equal(
        deleted[1],
        "INFO usage history past its retention deleted pruned="
        + String(2 * HISTORY_PAGE),
    )
    var left = _kept(r)
    assert_equal(len(left), 2)
    assert_equal(left[0], "edge")
    assert_equal(left[1], "recent")

    trim.trim(_at(_NOW_MS))
    assert_equal(len(log.lines()), 2, "a trim with nothing past the window")


def test_a_window_too_long_to_count_in_milliseconds_deletes_nothing() raises:
    """A window of more days than a count of milliseconds holds keeps every
    row, whatever its age."""
    var r = _store_with(3)
    var trim = _Trim(r.store.copy(), UInt64.MAX, LogSink())
    assert_equal(trim.pass_once(_at(_NOW_MS)), UInt64(0))
    assert_equal(len(_kept(r)), 5)
    assert_equal(_entries(r), 5)


def main() raises:
    test_a_pass_deletes_the_oldest_pages_past_the_window_and_no_more()
    test_a_pass_that_fails_part_way_keeps_its_first_pages()
    test_a_trim_logs_the_records_it_deleted_and_warns_when_the_store_fails()
    test_a_window_too_long_to_count_in_milliseconds_deletes_nothing()
    print("test_history_trim: PASS")
