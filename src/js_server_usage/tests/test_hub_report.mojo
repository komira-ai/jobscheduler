# =============================================================================
# test_hub_report.mojo: the lines the usage side logs: a node minute for each
# closed minute, a warning for the readings dropped, and the sink's failures.
#
# The port of the tests beats_log_no_node_minute_and_a_flush_logs_one_for_each_closed
# and a_flush_logs_the_dropped_readings_and_the_failures of
# crates/js-lease-server/src/usage_hub/tests.rs, with new tests of `report` and
# `prune_line`, which the Rust log calls are in Rust.
#
# Differences from the Rust tests: Rust installs a subscriber and counts the lines
# that contain a text. `Usage.tick`, `Usage.finish` and `report` return the lines, so
# each test asserts them whole, by exact equality, and a beat is shown to log
# nothing by `on_beat` returning no line.
#
# Catches: a line for each heartbeat, which would drown the log; a tally that is not
# reported and a failure swallowed without a line; reasons listed in an order that
# depends on the process; a line that echoes more than the host, the minute and the
# counts.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_usage import DropReason, DroppedReadings, Flushed, HostMinute, NodeMinute, PruneRan, UsageFault
from js_usage._ordered import OrderedMap
from js_usage.hub_kit import FakeSink, T0
from js_usage.testkit import host
from js_wire import NodeLoad

from js_server_usage.hub import Usage
from js_server_usage.report import Line, LineLevel, prune_line, report
from js_server_usage.testing import WireMinute, limits, wire_load


def _usage(fake: FakeSink) -> Usage[FakeSink]:
    return Usage[FakeSink](ArcPointer[FakeSink](fake.copy()), limits(), T0)


def _closed(name: String) raises -> HostMinute:
    return HostMinute(
        host=host(name),
        minute=NodeMinute(minute=15, cpu_millis=1500, ws_max_bytes=4096, leases=2),
    )


def test_beats_log_no_node_minute_and_a_flush_logs_one_for_each_closed() raises:
    var fake = FakeSink()
    var st = fake.state()
    st[].closed.append(_closed("h1"))
    st[].closed.append(_closed("h2"))
    var usage = _usage(fake)
    for seq in range(1, 13):
        for name in ["h1", "h2"]:
            var minutes = List[WireMinute]()
            minutes.append(WireMinute("1-1", UInt16(seq), 1000, 100))
            usage.on_beat(
                String(name),
                3,
                Optional[NodeLoad](wire_load(UInt64(seq), minutes)),
                T0,
            )
    var lines = usage.finish(17)
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0].rendered(),
        "INFO node minute host=h1 minute=15 cpu_millis=1500 ws_bytes=4096 leases=2",
    )
    assert_equal(
        lines[1].rendered(),
        "INFO node minute host=h2 minute=15 cpu_millis=1500 ws_bytes=4096 leases=2",
    )
    assert_true(lines[0].level == LineLevel.Info)


def test_a_flush_logs_the_dropped_readings_and_the_failures() raises:
    var fake = FakeSink()
    var st = fake.state()
    st[].drop_with = Optional[DropReason](DropReason.ClockBack)
    var usage = _usage(fake)
    for seq in range(1, 3):
        usage.on_beat(
            "h1",
            3,
            Optional[NodeLoad](wire_load(UInt64(seq), List[WireMinute]())),
            T0,
        )
    var dropped = usage.finish(17)
    assert_equal(len(dropped), 1)
    assert_equal(
        dropped[0].rendered(),
        "WARN node readings dropped host=h1 minute=16 dropped=2 reasons=clock-back=2",
    )
    st[].fail = True
    var written = usage.finish(17)
    assert_equal(len(written), 1)
    assert_equal(
        written[0].rendered(),
        "ERROR cannot write the usage rows error=usage store: down",
    )
    var pruned = usage.tick(17)
    assert_equal(len(pruned), 1)
    assert_equal(
        pruned[0].rendered(),
        "ERROR cannot prune the usage store error=usage store: down",
    )
    assert_true(pruned[0].level == LineLevel.Error)


def test_a_dropped_line_lists_each_reason_in_the_order_of_the_reasons() raises:
    var reasons = OrderedMap[DropReason, UInt32]()
    _ = reasons.insert(DropReason.MemoryOverFourXCapacity, 1)
    _ = reasons.insert(DropReason.NoBaseline, 4)
    _ = reasons.insert(DropReason.ClockBack, 2)
    var flushed = Flushed(
        closed=List[HostMinute](),
        fault=Optional[UsageFault](),
        dropped=List[DroppedReadings](),
    )
    flushed.dropped.append(
        DroppedReadings(minute=9, host=host("h2"), reasons=reasons^)
    )
    var lines = report(flushed)
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0].rendered(),
        "WARN node readings dropped host=h2 minute=9 dropped=7"
        " reasons=no-baseline=4,clock-back=2,memory-over-4x-capacity=1",
    )


def test_a_prune_that_did_not_fail_logs_nothing() raises:
    assert_false(Bool(prune_line(PruneRan(fault=Optional[UsageFault]()))))
    var line = prune_line(PruneRan(fault=Optional[UsageFault](UsageFault("gone"))))
    assert_equal(
        line.value().rendered(),
        "ERROR cannot prune the usage store error=usage store: gone",
    )


def test_a_line_renders_its_level_and_its_text() raises:
    var line = Line(LineLevel.Warn, "something happened n=1")
    assert_equal(line.rendered(), "WARN something happened n=1")
    assert_equal(String(line), "WARN something happened n=1")
    assert_equal(String(LineLevel.Info), "INFO")
    assert_equal(LineLevel.Error.name(), "ERROR")
    assert_true(line == Line(LineLevel.Warn, "something happened n=1"))
    assert_true(line != Line(LineLevel.Info, "something happened n=1"))
    assert_true(LineLevel.Info != LineLevel.Warn)


def main() raises:
    test_beats_log_no_node_minute_and_a_flush_logs_one_for_each_closed()
    test_a_flush_logs_the_dropped_readings_and_the_failures()
    test_a_dropped_line_lists_each_reason_in_the_order_of_the_reasons()
    test_a_prune_that_did_not_fail_logs_nothing()
    test_a_line_renders_its_level_and_its_text()
    print("test_hub_report: PASS")
