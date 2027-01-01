# =============================================================================
# test_hub.mojo: the server's side of the usage hub without a socket: a recording
# sink stands in for the measuring crate, and heartbeats are the wire's.
#
# The port of the tests of crates/js-lease-server/src/usage_hub/tests.rs that read
# the wire, the schedule and the reads: a_bad_load_is_counted_and_a_load_with_dropped_records_is_still_read,
# a_heartbeat_with_no_valid_host_records_nothing,
# a_result_a_heartbeat_carries_teaches_the_usage_side_nothing,
# ticks_call_the_sink_on_the_schedule,
# the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally,
# a_failing_flush_or_prune_is_counted_and_survived and
# reads_pass_the_sinks_answer_and_failure_on. The two tests of the log lines are in
# test_hub_report.mojo.
# a_panic_in_the_sink_is_a_fault_and_the_hook_returns is not ported: Mojo has no
# panic, and `UsageSink.observe` does not raise, so there is nothing to catch
# (the same reason js_usage's hub gives for its two panic tests).
#
# Differences from the Rust tests: the recording sink is `js_usage.hub_kit.FakeSink`;
# the wall minute is an argument of `on_beat`, `tick` and `finish` (the Rust tests
# set a manual clock); a beat has no results to carry, so in
# a_result_a_heartbeat_carries_teaches_the_usage_side_nothing the second beat is one
# more load.
#
# Catches: a bad load handed on, a rejection that is not counted, and an epoch taken
# from the wrong place; a heartbeat of no host recorded; a tick that reads the
# schedule but does not call the sink, one that calls it every time, and one that
# reads the wrong minute; a final flush that waits for its schedule and a tally that
# is never reported; a failure that stops the tick; a wrapper that answers a read
# from somewhere else or loses a failure.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_usage import DropReason, HostMinute, ProfileKey
from js_usage.hub_kit import FakeSink, Seen, T0
from js_wire import NodeLoad
from js_usage.testkit import host, row

from js_server_usage.hub import Usage, wall_minute
from js_server_usage.testing import WireMinute, limits, wire_load


def _usage(fake: FakeSink) -> Usage[FakeSink]:
    """The usage side over `fake`, made at wall minute `T0`."""
    return Usage[FakeSink](ArcPointer[FakeSink](fake.copy()), limits(), T0)


def _minutes(*items: WireMinute) -> List[WireMinute]:
    var out = List[WireMinute]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _beat(usage: Usage[FakeSink], name: String, var load: NodeLoad):
    usage.on_beat(name, 3, Optional[NodeLoad](load^), T0)


def test_a_bad_load_is_counted_and_a_load_with_dropped_records_is_still_read() raises:
    var fake = FakeSink()
    var seen = fake.state()
    var usage = _usage(fake)
    var bad = wire_load(1, _minutes(WireMinute("1-1", 0, 1, 1)))
    bad.working_set_bytes = UInt64.MAX
    _beat(usage, "h1", bad^)
    assert_equal(len(seen[].observed), 0)
    assert_equal(usage.counters().loads_rejected, UInt64(1))
    var partial = wire_load(2, List[WireMinute]())
    partial.covered = List[String]()
    partial.covered.append("1-1")
    partial.covered.append("junk")
    partial.dropped.over_cap = 2
    _beat(usage, "h1", partial^)
    assert_equal(len(seen[].observed), 1)
    assert_true(seen[].observed[0] == Seen("h1", 3, 2))
    var counts = usage.counters()
    assert_equal(counts.records_dropped, UInt64(3))
    assert_equal(counts.loads_rejected, UInt64(1))


def test_a_heartbeat_with_no_load_is_not_a_rejected_load() raises:
    var fake = FakeSink()
    var seen = fake.state()
    var usage = _usage(fake)
    usage.on_beat("h1", 3, Optional[NodeLoad](), T0)
    assert_equal(len(seen[].observed), 0)
    assert_equal(usage.counters().loads_rejected, UInt64(0))
    assert_equal(usage.counters().records_dropped, UInt64(0))


def test_a_heartbeat_with_no_valid_host_records_nothing() raises:
    var fake = FakeSink()
    var seen = fake.state()
    var usage = _usage(fake)
    _beat(usage, "UPPER", wire_load(1, List[WireMinute]()))
    assert_equal(len(seen[].observed), 0)
    assert_equal(usage.counters().records_dropped, UInt64(1))


def test_a_result_a_heartbeat_carries_teaches_the_usage_side_nothing() raises:
    var fake = FakeSink()
    var seen = fake.state()
    var usage = _usage(fake)
    _beat(
        usage,
        "h1",
        wire_load(
            1,
            _minutes(
                WireMinute("1-1", 0, 1000, 100), WireMinute("1-1", 1, 2000, 300)
            ),
        ),
    )
    _beat(usage, "h1", wire_load(2, List[WireMinute]()))
    assert_equal(len(seen[].ended), 0)
    var counts = usage.counters()
    assert_equal(counts.runs_learned, UInt64(0))
    assert_equal(counts.runs_without_series, UInt64(0))
    assert_equal(len(seen[].observed), 2)


def test_ticks_call_the_sink_on_the_schedule() raises:
    var fake = FakeSink()
    var st = fake.state()
    var usage = _usage(fake)
    _ = usage.tick(16)
    assert_equal(st[].flushes, 0)
    assert_equal(st[].prunes, 1)
    _ = usage.tick(20)
    assert_equal(st[].flushes, 0)
    assert_equal(st[].prunes, 1)
    _ = usage.tick(21)
    assert_equal(st[].flushes, 1)
    assert_equal(st[].prunes, 1)
    _ = usage.tick(25)
    assert_equal(st[].flushes, 1)
    assert_equal(st[].prunes, 1)
    _ = usage.tick(26)
    assert_equal(st[].flushes, 2)
    assert_equal(st[].prunes, 1)
    _ = usage.tick(1440)
    assert_equal(st[].flushes, 3)
    assert_equal(st[].prunes, 2)


def test_the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally() raises:
    var fake = FakeSink()
    var st = fake.state()
    st[].drop_with = Optional[DropReason](DropReason.SeqNotAbove)
    st[].closed.append(HostMinute(host=host("h1"), minute=row(15)))
    var usage = _usage(fake)
    _beat(usage, "h1", wire_load(1, List[WireMinute]()))
    _ = usage.finish(17)
    assert_equal(st[].flushes, 1)
    assert_equal(len(st[].closed), 0)
    assert_equal(usage.counters().loads_dropped, UInt64(1))


def test_a_failing_flush_or_prune_is_counted_and_survived() raises:
    var fake = FakeSink()
    var st = fake.state()
    st[].fail = True
    var usage = _usage(fake)
    _ = usage.tick(16)
    assert_equal(usage.counters().faults, UInt64(1))
    _ = usage.finish(17)
    _ = usage.finish(17)
    assert_equal(usage.counters().faults, UInt64(3))
    assert_equal(st[].flushes, 2)


def test_reads_pass_the_sinks_answer_and_failure_on() raises:
    var fake = FakeSink()
    var st = fake.state()
    var usage = _usage(fake)
    var h1 = host("h1")
    var key = ProfileKey.parse("k")
    var rows = usage.node_rows(h1, 5, 9, 1)
    assert_equal(len(rows), 1)
    assert_true(rows[0] == row(5))
    assert_false(Bool(usage.key_profile(key)))
    st[].fail = True
    var rows_failed = False
    try:
        _ = usage.node_rows(h1, 5, 9, 1)
    except:
        rows_failed = True
    assert_true(rows_failed)
    var profile_failed = False
    try:
        _ = usage.key_profile(key)
    except:
        profile_failed = True
    assert_true(profile_failed)
    assert_equal(usage.counters().faults, UInt64(2))


def test_the_sink_the_usage_side_was_made_over_is_handed_back() raises:
    var fake = FakeSink()
    var st = fake.state()
    var usage = _usage(fake)
    assert_equal(usage.sink()[].counters().minutes_deduped, UInt64(7))
    assert_false(Bool(usage.curves()))
    assert_equal(st[].flushes, 0)


def test_a_wall_minute_is_a_clock_reading_over_sixty_seconds() raises:
    assert_equal(wall_minute(0), UInt64(0))
    assert_equal(wall_minute(59_999_999_999), UInt64(0))
    assert_equal(wall_minute(60_000_000_000), UInt64(1))
    assert_equal(wall_minute(1_000_000 * 1_000_000), UInt64(16))


def main() raises:
    test_a_bad_load_is_counted_and_a_load_with_dropped_records_is_still_read()
    test_a_heartbeat_with_no_load_is_not_a_rejected_load()
    test_a_heartbeat_with_no_valid_host_records_nothing()
    test_a_result_a_heartbeat_carries_teaches_the_usage_side_nothing()
    test_ticks_call_the_sink_on_the_schedule()
    test_the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally()
    test_a_failing_flush_or_prune_is_counted_and_survived()
    test_reads_pass_the_sinks_answer_and_failure_on()
    test_the_sink_the_usage_side_was_made_over_is_handed_back()
    test_a_wall_minute_is_a_clock_reading_over_sixty_seconds()
    print("test_hub: PASS")
