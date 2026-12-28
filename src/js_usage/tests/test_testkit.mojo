# =============================================================================
# test_testkit.mojo: the store wrapper the tests of this package drive their
# failures with, and its helpers.
#
# Not a port of a Rust test: the Rust `common::Wrapped` is test support with no
# test of its own. The wrapper is part of this package's library, so the forwards
# it makes are checked here: a wrapper that dropped a call, or whose switches did
# not turn off, would make the failure tests above read as passes.
#
# Catches: a switch that stays on, one that turns the wrong call off, a one-shot
# write that runs twice or not at all, and a forward that does not reach the inner
# store.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_state import Cond, Notice, Revision, ScanRange, Txn
from js_usage.testkit import Wrapped, fresh_fake, fresh_sqlite, host, keys_under, put, row, series


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def test_each_switch_fails_its_own_call_and_turns_off() raises:
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    put(inner, "k", _bytes("v"))

    wrapped.set_fail_get(True)
    var failed = False
    try:
        _ = store[].get("k")
    except:
        failed = True
    assert_true(failed)
    wrapped.set_fail_get(False)
    assert_true(Bool(store[].get("k")))

    wrapped.set_fail_scan(True)
    failed = False
    try:
        _ = store[].scan_range(ScanRange.new("k", 5))
    except:
        failed = True
    assert_true(failed)
    assert_equal(len(store[].scan_prefix("k")), 1)
    wrapped.set_fail_scan(False)
    assert_equal(len(store[].scan_range(ScanRange.new("k", 5)).rows), 1)

    wrapped.set_fail_batch(True)
    failed = False
    try:
        _ = store[].txn(Txn().put("j", _bytes("w"), Cond.any()))
    except:
        failed = True
    assert_true(failed)
    wrapped.set_fail_batch(False)
    assert_true(store[].txn(Txn().put("j", _bytes("w"), Cond.any())).is_ok())
    assert_equal(len(keys_under(inner, "")), 2)


def test_a_one_shot_write_runs_once_after_its_read() raises:
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    wrapped.write_after_get("a", _bytes("1"))
    assert_false(Bool(inner[].get("a")))
    _ = store[].get("zzz")
    assert_true(Bool(inner[].get("a")))
    # Spent: a second read does not write again.
    assert_true(inner[].txn(Txn().delete("a", Cond.any())).is_ok())
    _ = store[].get("zzz")
    assert_false(Bool(inner[].get("a")))

    wrapped.write_after_scan("b", _bytes("2"))
    assert_false(Bool(inner[].get("b")))
    _ = store[].scan_range(ScanRange.new("q", 5))
    assert_true(Bool(inner[].get("b")))
    assert_true(inner[].txn(Txn().delete("b", Cond.any())).is_ok())
    _ = store[].scan_range(ScanRange.new("q", 5))
    assert_false(Bool(inner[].get("b")))


def test_the_other_calls_reach_the_inner_store() raises:
    var inner = fresh_fake()
    var wrapped = Wrapped(inner)
    var store = ArcPointer(wrapped.copy())
    put(inner, "a", _bytes("1"))
    put(inner, "b", _bytes("2"))
    var keys = List[String]()
    keys.append("a")
    keys.append("b")
    assert_equal(len(store[].get_many(keys)), 2)
    assert_equal(len(store[].scan_prefix("")), 2)
    assert_true(Bool(store[].head()))
    var changes = store[].changes(Revision(0), 10)
    assert_true(len(changes.rows) >= 2)
    assert_equal(store[].reap_expired(), 0)
    _ = store[].trim_feed(Revision(0))
    assert_equal(store[].commit_stats().txns, inner[].commit_stats().txns)
    _ = store[].now()
    store[].notify(List[Notice]())


def test_the_helpers_build_what_the_tests_expect() raises:
    assert_equal(host("n1").as_str(), "n1")
    var r = row(61)
    assert_equal(r.minute, UInt64(61))
    assert_equal(r.cpu_millis, UInt32(62))
    assert_equal(r.ws_max_bytes, UInt64(61_007))
    assert_equal(r.leases, UInt32(13))
    var pairs = List[Tuple[UInt32, UInt64]]()
    pairs.append((UInt32(1), UInt64(2)))
    pairs.append((UInt32(3), UInt64(4)))
    var s = series(pairs)
    assert_equal(len(s.minutes), 2)
    assert_equal(s.minutes[1].minute, UInt32(1))
    assert_equal(s.minutes[1].cores_milli, UInt32(3))
    assert_equal(s.flags, UInt8(0))
    var sqlite = fresh_sqlite()
    put(sqlite, "x", _bytes("y"))
    assert_equal(len(keys_under(sqlite, "")), 1)


def main() raises:
    test_each_switch_fails_its_own_call_and_turns_off()
    test_a_one_shot_write_runs_once_after_its_read()
    test_the_other_calls_reach_the_inner_store()
    test_the_helpers_build_what_the_tests_expect()
    print("test_testkit: PASS")
