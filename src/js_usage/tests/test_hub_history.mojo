# =============================================================================
# test_hub_history.mojo: the hub as the log of ended allocations: what it measured
# of a lease goes into the row, and the rows reach the sink at the next tick, in
# order, without loss while the sink fails.
#
# The port of crates/js-usage/src/hub/tests/history.rs:
# an_ended_lease_takes_the_highest_minute_measured_of_it,
# a_row_that_brings_its_own_use_keeps_it,
# minutes_of_a_lease_the_server_does_not_hold_are_not_measured,
# at_most_max_tracks_leases_are_measured,
# a_measurement_idle_for_a_day_is_forgotten,
# rows_reach_the_sink_at_the_next_tick_oldest_first,
# a_row_the_sink_refuses_stays_queued_with_the_ones_after_it,
# at_most_max_pending_ended_rows_wait_and_the_oldest_are_dropped,
# the_folded_tail_minute_is_one_minute_of_the_mean,
# writes_take_turns_and_keep_the_order,
# rows_arriving_past_the_limit_during_a_held_write_drop_the_oldest_once and
# a_sink_that_panics_on_a_record_leaves_it_queued_and_counts_the_failure.
#
# Re-expressed: Mojo has no threads in these tests and no panic to catch. The held
# write of the last three is a sink that, while it writes its first record, queues
# more rows through the hub's log (`FakeState.during_write`), which is what the
# second thread did while the first was held; the mutual exclusion of two writers is
# the `writing` lock, which a single thread cannot contend. The sink that panicked
# raises a fault.
#
# Catches: the row of a lease left without what the hub measured of it, a highest
# figure that is the last minute's or a sum, a mean that is not the minutes' average,
# the minutes of another lease mixed in, a measurement kept after its row took it, what
# a row's writer measured replaced by the hub's figures, a host that charges another's
# lease, measurements that grow past the bound, a lease idle for a day kept for ever, a
# row written at the hand-off, rows out of order, a tick that does not write them, a
# refused row lost or written out of order, a queue that grows without bound or drops
# the newest in place of the oldest, a tail minute counted again each time it is sent,
# a second write that runs beside the first, a row dropped twice, a sink that fails on
# a record taking the queue with it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import LeaseId
from js_usage import (
    AcceptedResult,
    AllocationId,
    BeatLoad,
    EndedRow,
    HubLog,
    HistoryWritten,
    MAX_PENDING_ENDED,
    MAX_TRACKS,
    TAIL_MINUTE,
    TRACK_IDLE_MINUTES,
    UsageFault,
    Used,
)
from js_usage.hub_kit import (
    FakeSink,
    Keys,
    Minute,
    Nobody,
    T0,
    ended_row,
    hub_over,
    lease_of,
    minutes,
    reading,
    send,
    send_held,
    usage,
    whole,
)
from js_usage.sink import NoKeys


def _none() -> List[AcceptedResult]:
    return List[AcceptedResult]()


def _ok(written: UInt64) -> HistoryWritten:
    return HistoryWritten(written=written, fault=Optional[UsageFault]())


def _ids(rows: List[EndedRow]) -> List[String]:
    var out = List[String]()
    for i in range(len(rows)):
        out.append(rows[i].id.as_str())
    return out^


def _is(got: Optional[HistoryWritten], want: HistoryWritten) -> Bool:
    return Bool(got) and got.value() == want


def test_an_ended_lease_takes_the_highest_minute_measured_of_it() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send(hub, "a", whole(1, minutes(Minute(1, 0, 1000, 500), Minute(2, 0, 9000, 9000))), _none())
    send(hub, "a", whole(2, minutes(Minute(1, 1, 700, 900))), _none())
    hub.ended(ended_row(1, 50))
    hub.ended(ended_row(1, 60))
    assert_true(_is(hub.write_history(), _ok(2)))
    var used = Used(cpu_milli=1000, memory_bytes=900, cpu_mean_milli=850)
    assert_true(Bool(fs[].history[0].used) and fs[].history[0].used.value() == used)
    assert_false(Bool(fs[].history[1].used))


def test_a_row_that_brings_its_own_use_keeps_it() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send(hub, "a", whole(1, minutes(Minute(1, 0, 1000, 500))), _none())
    var own = Used(cpu_milli=1, memory_bytes=2, cpu_mean_milli=1)
    var row = ended_row(1, 50)
    row.used = Optional[Used](own)
    hub.ended(row^)
    _ = hub.write_history()
    assert_true(fs[].history[0].used.value() == own)


def test_minutes_of_a_lease_the_server_does_not_hold_are_not_measured() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send_held(hub, "a", whole(1, minutes(Minute(1, 0, 1000, 500))), _none(), Nobody())
    hub.ended(ended_row(1, 50))
    _ = hub.write_history()
    assert_false(Bool(fs[].history[0].used))


def test_at_most_max_tracks_leases_are_measured() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    var n = UInt64(MAX_TRACKS)
    var all = List[Minute]()
    for i in range(1, Int(n) + 2):
        all.append(Minute(UInt64(i), 0, 5, 5))
    send(hub, "a", whole(1, all), _none())
    send(hub, "a", whole(2, minutes(Minute(1, 1, 9, 9))), _none())
    hub.ended(ended_row(1, 1))
    hub.ended(ended_row(n + 1, 1))
    _ = hub.write_history()
    assert_equal(fs[].history[0].used.value().cpu_milli, UInt64(9))
    assert_false(Bool(fs[].history[1].used))


def test_a_measurement_idle_for_a_day_is_forgotten() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    send(hub, "a", whole(1, minutes(Minute(1, 0, 1000, 500), Minute(2, 0, 1000, 500))), _none())
    _ = hub.finish(T0 + TRACK_IDLE_MINUTES)
    hub.ended(ended_row(1, 1))
    _ = hub.finish(T0 + TRACK_IDLE_MINUTES + 1)
    hub.ended(ended_row(2, 1))
    _ = hub.write_history()
    assert_true(Bool(fs[].history[0].used))
    assert_false(Bool(fs[].history[1].used))


def test_rows_reach_the_sink_at_the_next_tick_oldest_first() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    hub.ended(ended_row(2, 20))
    hub.ended(ended_row(1, 10))
    assert_equal(len(fs[].history), 0)
    var ticked = hub.tick(T0 + 1)
    assert_true(_is(ticked.history, _ok(2)))
    var got = _ids(fs[].history)
    assert_equal(len(got), 2)
    assert_equal(got[0], "1-2")
    assert_equal(got[1], "1-1")
    assert_equal(hub.counters().history_written, UInt64(2))
    assert_false(Bool(hub.tick(T0 + 2).history))


def test_a_row_the_sink_refuses_stays_queued_with_the_ones_after_it() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    fs[].refuse = Optional[AllocationId](AllocationId.of_lease(lease_of(2)))
    for n in range(1, 4):
        hub.ended(ended_row(UInt64(n), UInt64(n)))
    var refused = HistoryWritten(written=1, fault=Optional[UsageFault](UsageFault("refused")))
    assert_true(_is(hub.write_history(), refused))
    var again = HistoryWritten(written=0, fault=Optional[UsageFault](UsageFault("refused")))
    assert_true(_is(hub.write_history(), again))
    hub.ended(ended_row(4, 4))
    fs[].refuse = Optional[AllocationId]()
    assert_true(_is(hub.write_history(), _ok(3)))
    var got = _ids(fs[].history)
    assert_equal(len(got), 4)
    for i in range(4):
        assert_equal(got[i], "1-" + String(i + 1))
    var counts = hub.counters()
    assert_equal(counts.history_written, UInt64(4))
    assert_equal(counts.history_failed, UInt64(2))
    assert_equal(counts.history_dropped, UInt64(0))


def test_at_most_max_pending_ended_rows_wait_and_the_oldest_are_dropped() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    var total = UInt64(MAX_PENDING_ENDED) + 2
    for n in range(1, Int(total) + 1):
        hub.ended(ended_row(UInt64(n), UInt64(n)))
    assert_equal(hub.counters().history_dropped, UInt64(2))
    assert_true(_is(hub.write_history(), _ok(UInt64(MAX_PENDING_ENDED))))
    assert_equal(fs[].history[0].actual_end, UInt64(3))
    assert_equal(fs[].history[len(fs[].history) - 1].actual_end, total)


def _ends(rows: List[EndedRow]) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(rows)):
        out.append(rows[i].actual_end)
    return out^


def test_the_folded_tail_minute_is_one_minute_of_the_mean() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    fs[].real_recorder = True
    var hub = hub_over(fake, NoKeys())
    var tail = UInt16(TAIL_MINUTE)
    var first = List[Minute]()
    first.append(Minute(0, 0, 1000, 10))
    first.append(Minute(0, tail, 2000, 20))
    send(hub, "a", reading(1, 1, first), _none())
    send(hub, "a", reading(2, 1, minutes(Minute(1, tail, 2000, 50))), _none())
    send(hub, "a", reading(3, 2, first), _none())
    send(hub, "a", reading(4, 2, minutes(Minute(2, tail, 3000, 20))), _none())
    var tail_first = List[Minute]()
    tail_first.append(Minute(3, tail, 2000, 20))
    tail_first.append(Minute(3, 0, 1000, 10))
    send(hub, "a", reading(5, 3, tail_first), _none())
    send(hub, "a", reading(6, 3, minutes(Minute(3, tail, 2000, 50))), _none())
    hub.ended(ended_row(1, 1))
    hub.ended(ended_row(2, 2))
    hub.ended(ended_row(3, 3))
    _ = hub.write_history()
    var expected = Used(cpu_milli=2000, memory_bytes=50, cpu_mean_milli=1500)
    assert_true(fs[].history[0].used.value() == expected)
    assert_equal(fs[].history[1].used.value().cpu_mean_milli, UInt64(2000))
    assert_true(fs[].history[2].used.value() == expected)


def test_writes_take_turns_and_keep_the_order() raises:  # (ported)
    # Re-expressed: the second row is queued while the first is being written.
    var fake = FakeSink()
    var fs = fake.state()
    var hub = hub_over(fake, NoKeys())
    fs[].log = Optional[HubLog](hub.log())
    fs[].during_write.append(ended_row(2, 2))
    hub.ended(ended_row(1, 1))
    assert_true(_is(hub.write_history(), _ok(2)))
    assert_false(Bool(hub.write_history()))
    var ends = _ends(fs[].history)
    assert_equal(len(ends), 2)
    assert_equal(ends[0], UInt64(1))
    assert_equal(ends[1], UInt64(2))


def test_rows_arriving_past_the_limit_during_a_held_write_drop_the_oldest_once() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = hub_over(fake, NoKeys())
    fs[].log = Optional[HubLog](hub.log())
    var total = UInt64(MAX_PENDING_ENDED) + 1
    for n in range(2, Int(total) + 2):
        fs[].during_write.append(ended_row(UInt64(n), UInt64(n)))
    hub.ended(ended_row(1, 1))
    assert_true(_is(hub.write_history(), _ok(UInt64(MAX_PENDING_ENDED) + 1)))
    var ends = _ends(fs[].history)
    assert_equal(len(ends), MAX_PENDING_ENDED + 1)
    assert_equal(ends[0], UInt64(1))
    assert_equal(ends[1], UInt64(3))
    assert_equal(hub.counters().history_dropped, UInt64(2))


def test_a_sink_that_panics_on_a_record_leaves_it_queued_and_counts_the_failure() raises:  # (ported)
    # Re-expressed: the sink raises the fault the Rust hub made of the panic.
    var fake = FakeSink()
    var fs = fake.state()
    var hub = hub_over(fake, NoKeys())
    hub.ended(ended_row(1, 1))
    hub.ended(ended_row(2, 2))
    var fault = UsageFault("the sink panicked on a record")
    fs[].fail_history = Optional[UsageFault](fault.copy())
    assert_true(_is(hub.write_history(), HistoryWritten(written=0, fault=Optional[UsageFault](fault^))))
    assert_equal(hub.counters().history_failed, UInt64(1))
    fs[].fail_history = Optional[UsageFault]()
    assert_true(_is(hub.write_history(), _ok(2)))
    var ends = _ends(fs[].history)
    assert_equal(len(ends), 2)
    assert_equal(ends[0], UInt64(1))
    assert_equal(ends[1], UInt64(2))


def test_a_log_handle_and_the_hub_queue_into_the_same_rows() raises:
    """A row handed to `log()` is queued behind the hub's own, in order."""
    var fake = FakeSink()
    var fs = fake.state()
    var hub = hub_over(fake, NoKeys())
    var log = hub.log()
    hub.ended(ended_row(1, 1))
    log.ended(ended_row(2, 2))
    assert_true(_is(hub.write_history(), _ok(2)))
    assert_equal(len(fs[].history), 2)
    assert_false(Bool(hub.write_history()))


def main() raises:
    test_an_ended_lease_takes_the_highest_minute_measured_of_it()
    test_a_row_that_brings_its_own_use_keeps_it()
    test_minutes_of_a_lease_the_server_does_not_hold_are_not_measured()
    test_at_most_max_tracks_leases_are_measured()
    test_a_measurement_idle_for_a_day_is_forgotten()
    test_rows_reach_the_sink_at_the_next_tick_oldest_first()
    test_a_row_the_sink_refuses_stays_queued_with_the_ones_after_it()
    test_at_most_max_pending_ended_rows_wait_and_the_oldest_are_dropped()
    test_the_folded_tail_minute_is_one_minute_of_the_mean()
    test_writes_take_turns_and_keep_the_order()
    test_rows_arriving_past_the_limit_during_a_held_write_drop_the_oldest_once()
    test_a_sink_that_panics_on_a_record_leaves_it_queued_and_counts_the_failure()
    test_a_log_handle_and_the_hub_queue_into_the_same_rows()
    print("test_hub_history: PASS")
