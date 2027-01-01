# =============================================================================
# test_node_usage_history.mojo: the history side of the sink: the records of ended
# allocations, kept for the retention days.
#
# The port of the tests of crates/js-lease-server/src/usage_js/tests.rs
# the_usage_file_keeps_ended_allocations_for_the_retention_days,
# a_store_that_refuses_writes_fails_the_history_write_and_prune and
# a_page_of_the_history_is_read_from_the_store.
#
# Differences from the Rust tests: the file is a SQLite file in a scratch directory
# made for the test, on a manual clock; the store that refuses writes is
# `js_usage.testkit.Wrapped` over `Fake`; the rows are `js_usage.hub_kit.ended_row`.
#
# Catches: a sink that keeps no history, a record written twice, and a retention not
# taken from the setup (the default would keep every record here); a failure
# swallowed as success; a sink that answers the empty page a sink without history
# answers.
# =============================================================================

from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import RandomIds
from js_usage import EndedQuery, EndedRow, InstanceTag
from js_usage.hub_kit import ended_row

from js_server_usage.node_usage import MINUTES_PER_DAY
from js_server_usage.open import StoreSetup, open_file
from js_server_usage.testing import rig

comptime DAY_MS: UInt64 = 86_400_000


def _ids(rows: List[EndedRow]) -> List[String]:
    var out = List[String]()
    for i in range(len(rows)):
        out.append(rows[i].id.as_str())
    return out^


def _is(ids: List[String], *expected: String) -> Bool:
    if len(ids) != len(expected):
        return False
    for i in range(len(ids)):
        if ids[i] != expected[i]:
            return False
    return True


def test_the_usage_file_keeps_ended_allocations_for_the_retention_days() raises:
    var setup = StoreSetup(
        db=mkdtemp() + "/usage.db",
        profile_store_bytes=1 << 20,
        history_retention_days=2,
        instance=InstanceTag.started(0, 1, 0),
    )
    var sink = open_file[ManualClock, RandomIds](setup, ManualClock(), 0)
    var now_minute = 10 * MINUTES_PER_DAY
    var now = now_minute * 60_000
    var edge = now - 2 * DAY_MS
    sink.allocation_ended(ended_row(1, edge - 1))
    sink.allocation_ended(ended_row(2, edge))
    sink.allocation_ended(ended_row(3, now - 1))
    sink.allocation_ended(ended_row(3, now - 1))
    assert_true(_is(_ids(sink.ended_rows(0, UInt64.MAX, 10)), "1-1", "1-2", "1-3"))
    assert_true(_is(_ids(sink.ended_rows(edge, edge, 10)), "1-2"))
    sink.prune(now_minute)
    assert_true(_is(_ids(sink.ended_rows(0, UInt64.MAX, 10)), "1-2", "1-3"))


def test_a_store_that_refuses_writes_fails_the_history_write_and_prune() raises:
    var r = rig()
    r.sink.allocation_ended(ended_row(1, 0))
    r.flaky.set_fail_batch(True)
    var refused = False
    try:
        r.sink.allocation_ended(ended_row(2, 5))
    except e:
        refused = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(refused)
    var day_90 = 90 * MINUTES_PER_DAY
    var failed = False
    try:
        r.sink.prune(day_90 + 1)
    except:
        failed = True
    assert_true(failed)
    r.flaky.set_fail_batch(False)
    r.sink.prune(day_90)
    assert_true(_is(_ids(r.sink.ended_rows(0, UInt64.MAX, 10)), "1-1"))
    r.sink.prune(day_90 + 1)
    assert_equal(len(r.sink.ended_rows(0, UInt64.MAX, 10)), 0)


def test_a_page_of_the_history_is_read_from_the_store() raises:
    var r = rig()
    for n in range(1, 4):
        r.sink.allocation_ended(ended_row(UInt64(n), UInt64(n) * 10))
    var query = EndedQuery(
        after=None,
        from_ms=0,
        before_ms=None,
        host=None,
        id=None,
        limit=2,
    )
    var first = r.sink.ended_rows_after(query)
    assert_true(_is(_ids(first.rows), "1-1", "1-2"))
    var next = EndedQuery(
        after=first.next.copy(),
        from_ms=0,
        before_ms=None,
        host=None,
        id=None,
        limit=2,
    )
    var second = r.sink.ended_rows_after(next)
    assert_true(_is(_ids(second.rows), "1-3"))
    assert_false(Bool(second.next))


def main() raises:
    test_the_usage_file_keeps_ended_allocations_for_the_retention_days()
    test_a_store_that_refuses_writes_fails_the_history_write_and_prune()
    test_a_page_of_the_history_is_read_from_the_store()
    print("test_node_usage_history: PASS")
