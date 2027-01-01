# =============================================================================
# test_node_usage.mojo: the sink the server runs on: readings become stored node
# minutes, runs become profiles and curves, and a store that cannot be opened or
# read refuses the start.
#
# The port of the tests of crates/js-lease-server/src/usage_js/tests.rs
# readings_become_a_stored_node_minute_at_a_flush,
# a_failed_write_keeps_the_minute_for_the_next_flush,
# prune_reports_a_failed_store_and_a_run_is_taken,
# three_clean_runs_under_a_supplied_name_give_its_work_keys_a_curve,
# two_work_keys_with_one_supplied_name_share_one_profile,
# the_prune_moves_the_curves_to_the_day, the_sink_reads_back_rows_and_profiles and
# a_store_that_cannot_be_opened_or_read_refuses_the_start. The history tests are in
# test_node_usage_history.mojo, the two servers' in test_node_usage_prune.mojo.
#
# Differences from the Rust tests: the store that fails on cue is
# `js_usage.testkit.Wrapped` over `Fake`; the map of work keys to profile names is
# a `KeyMap` (`ByClass`, `Named`) applied by `MappedCurves`, since Mojo's
# `ProfileCurves` is keyed by name; the directory a file cannot be opened in is a
# scratch directory made for the test.
#
# Catches: a flush that returns rows it did not write, and one that writes nothing; a
# minute lost to a failed write and one written twice; a prune that swallows a
# failure; a server that files the runs under a hash of the work key, so that the
# supplied name never finds them, or one that derives the name from the whole work
# key; curves that never learn the day and so never go stale; a fit offered early, a
# last-used day that is not the run's, and a limit or range that is not applied; a
# server that starts without usage after the operator asked for it, and a refusal
# that names another flag.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import JobStore, RandomIds
from js_state import Fake
from js_types import LeaseId
from js_types.sched import WorkKey
from js_usage import (
    DropReason,
    InstanceTag,
    MappedCurves,
    NODE_RETENTION_MINUTES,
    NodeMinute,
    Observed,
    ProfileKey,
    RunEnd,
    RunMinute,
    RunSeries,
    STALE_DAYS,
)
from js_usage.testkit import Wrapped, fresh_fake, host

from js_server_usage.node_usage import NodeUsage
from js_server_usage.open import StoreSetup, open_file, sink_over
from js_server_usage.testing import (
    ByClass,
    Named,
    finished,
    limits,
    profile,
    reading,
    rig,
    work,
)


def _range(
    sink: NodeUsage[Wrapped[Fake], RandomIds], start: UInt64, end: UInt64
) raises -> List[NodeMinute]:
    return sink.node_rows(host("h1"), start, end, 100)


def test_readings_become_a_stored_node_minute_at_a_flush() raises:
    var r = rig()
    var h1 = host("h1")
    var first = r.sink.observe(h1, 1, reading(1, 10, 10), limits(), 100)
    assert_true(first.observed == Observed.dropped(DropReason.NoBaseline))
    var second = r.sink.observe(h1, 1, reading(2, 20, 15), limits(), 100)
    assert_true(second.observed == Observed.Accepted)
    assert_equal(len(r.sink.flush(100)), 0)
    var closed = r.sink.flush(101)
    assert_equal(len(closed), 1)
    assert_true(closed[0].host == h1)
    assert_equal(closed[0].minute.minute, UInt64(100))
    assert_equal(closed[0].minute.cpu_millis, UInt32(500))
    var stored = _range(r.sink, 0, 200)
    assert_equal(len(stored), 1)
    assert_true(stored[0] == closed[0].minute)
    var counts = r.sink.counters()
    assert_equal(counts.dropped.get(DropReason.NoBaseline).value(), UInt64(1))
    assert_equal(len(r.sink.flush(102)), 0)


def test_a_failed_write_keeps_the_minute_for_the_next_flush() raises:
    var r = rig()
    var h1 = host("h1")
    _ = r.sink.observe(h1, 1, reading(1, 10, 10), limits(), 100)
    _ = r.sink.observe(h1, 1, reading(2, 20, 15), limits(), 100)
    r.flaky.set_fail_batch(True)
    var failed = False
    try:
        _ = r.sink.flush(101)
    except e:
        failed = True
        assert_true(e.text.find("boom").or_else(-1) >= 0)
    assert_true(failed)
    assert_equal(len(_range(r.sink, 0, 200)), 0)
    r.flaky.set_fail_batch(False)
    assert_equal(len(r.sink.flush(102)), 0)
    assert_equal(len(_range(r.sink, 0, 200)), 1)


def test_prune_reports_a_failed_store_and_a_run_is_taken() raises:
    var r = rig()
    var h1 = host("h1")
    _ = r.sink.observe(h1, 1, reading(1, 10, 10), limits(), 100)
    _ = r.sink.observe(h1, 1, reading(2, 20, 15), limits(), 100)
    _ = r.sink.flush(101)
    r.sink.prune(101)
    assert_equal(len(_range(r.sink, 0, 200)), 1)
    var late = 100 + NODE_RETENTION_MINUTES + 120
    r.flaky.set_fail_batch(True)
    var failed = False
    try:
        r.sink.prune(late)
    except:
        failed = True
    assert_true(failed)
    r.flaky.set_fail_batch(False)
    assert_equal(len(_range(r.sink, 0, 200)), 1)
    r.sink.prune(late)
    assert_equal(len(_range(r.sink, 0, 200)), 0)
    r.sink.run_ended(
        RunEnd(
            key=profile("k"),
            lease=LeaseId.new(1, 1),
            series=RunSeries(minutes=List[RunMinute](), flags=0),
        ),
        0,
    )


def test_three_clean_runs_under_a_supplied_name_give_its_work_keys_a_curve() raises:
    var r = rig()
    var key = profile("est.row-1")
    var curves = MappedCurves[ByClass](
        r.sink.curves().value(), ByClass("Build/Pool-1", "est.row-1")
    )
    finished(r.sink, key, 10)
    finished(r.sink, key, 11)
    assert_false(Bool(curves.curve(work())))
    finished(r.sink, key, 12)
    assert_true(Bool(curves.curve(work())))
    assert_false(Bool(curves.curve(WorkKey.new("Other", "ab12/34"))))


def test_two_work_keys_with_one_supplied_name_share_one_profile() raises:
    var r = rig()
    var key = profile("est.row-1")
    for minute in range(3):
        finished(r.sink, key, UInt64(minute))
    var curves = MappedCurves[Named](r.sink.curves().value(), Named("est.row-1"))
    assert_true(Bool(curves.curve(WorkKey.new("Build/Pool-1", "aaaa/1"))))
    assert_true(Bool(curves.curve(WorkKey.new("Build/Pool-1", "bbbb/2"))))


def test_the_prune_moves_the_curves_to_the_day() raises:
    var r = rig()
    var key = profile("est.row-1")
    for minute in range(3):
        finished(r.sink, key, UInt64(minute))
    var curves = MappedCurves[ByClass](
        r.sink.curves().value(), ByClass("Build/Pool-1", "est.row-1")
    )
    assert_true(Bool(curves.curve(work())))
    r.sink.prune(1440 * (STALE_DAYS + 5))
    assert_false(Bool(curves.curve(work())))


def test_the_sink_reads_back_rows_and_profiles() raises:
    var r = rig()
    var key = profile("est.row-1")
    assert_false(Bool(r.sink.key_profile(key)))
    finished(r.sink, key, 10)
    finished(r.sink, key, 11)
    var two = r.sink.key_profile(key).value().copy()
    assert_equal(two.runs, UInt16(2))
    assert_false(Bool(two.fit))
    finished(r.sink, key, 12)
    var three = r.sink.key_profile(key).value().copy()
    assert_equal(three.runs, UInt16(3))
    assert_equal(three.fit.value().runs, UInt16(3))
    assert_equal(three.fit.value().points[0].cores_milli, UInt32(1500))
    assert_false(three.is_stale(three.last_used_day))
    assert_true(three.is_stale(three.last_used_day + STALE_DAYS + 1))

    var h1 = host("h1")
    _ = r.sink.observe(h1, 1, reading(1, 10, 10), limits(), 100)
    _ = r.sink.observe(h1, 1, reading(2, 20, 15), limits(), 100)
    _ = r.sink.observe(h1, 1, reading(3, 30, 20), limits(), 101)
    _ = r.sink.flush(102)
    assert_equal(len(r.sink.node_rows(h1, 0, 200, 100)), 2)
    var one = r.sink.node_rows(h1, 0, 200, 1)
    assert_equal(len(one), 1)
    assert_equal(one[0].minute, UInt64(100))
    var late = r.sink.node_rows(h1, 101, 200, 100)
    assert_equal(len(late), 1)
    assert_equal(late[0].minute, UInt64(101))
    assert_equal(len(r.sink.node_rows(h1, 150, 200, 100)), 0)


def test_a_store_that_cannot_be_opened_or_read_refuses_the_start() raises:
    # A directory is not a usage file.
    var setup = StoreSetup(
        db=mkdtemp(),
        profile_store_bytes=1 << 20,
        history_retention_days=90,
        instance=InstanceTag.started(0, 1, 0),
    )
    var refused = False
    try:
        _ = open_file[ManualClock, RandomIds](setup, ManualClock(), 0)
    except e:
        refused = True
        assert_equal(e.flag, "--usage-db")
    assert_true(refused)
    var flaky = Wrapped[Fake](fresh_fake())
    flaky.set_fail_scan_prefix(True)
    var unread = False
    try:
        _ = sink_over[Wrapped[Fake], RandomIds](
            ArcPointer[Wrapped[Fake]](flaky.copy()),
            setup,
            Optional[ArcPointer[JobStore[Wrapped[Fake], RandomIds]]](),
            0,
        )
    except e:
        unread = True
        assert_equal(e.flag, "--usage-db")
        assert_true(e.reason.find("boom").or_else(-1) >= 0)
    assert_true(unread)


def main() raises:
    test_readings_become_a_stored_node_minute_at_a_flush()
    test_a_failed_write_keeps_the_minute_for_the_next_flush()
    test_prune_reports_a_failed_store_and_a_run_is_taken()
    test_three_clean_runs_under_a_supplied_name_give_its_work_keys_a_curve()
    test_two_work_keys_with_one_supplied_name_share_one_profile()
    test_the_prune_moves_the_curves_to_the_day()
    test_the_sink_reads_back_rows_and_profiles()
    test_a_store_that_cannot_be_opened_or_read_refuses_the_start()
    print("test_node_usage: PASS")
