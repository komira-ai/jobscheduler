# =============================================================================
# test_hub_schedule.mojo: the hub's ticks: the schedule of the flush and the prune,
# what a tick and the final flush do with the sink, and a sink that fails.
#
# The port of the schedule tests of crates/js-usage/src/hub/tests.rs:
# the_schedule_is_five_minutes_for_a_flush_and_a_day_for_a_prune,
# ticks_call_the_sink_on_the_schedule,
# the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally,
# a_failing_flush_or_prune_is_counted_and_survived,
# a_run_the_sink_cannot_take_is_a_fault_and_not_a_learned_run and
# faults_on_reads_are_counted.
#
# Catches: a flush or a prune on every tick, a schedule that ignores the minute or
# restarts from the wrong one, a tick that reads the schedule and does not call the
# sink, a final flush that waits for its schedule, a tally never reported, a failure
# that vanishes or is not counted, a learned count that rises on failure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage import (
    AcceptedResult,
    DropReason,
    DroppedReadings,
    Finish,
    HostMinute,
    UsageFault,
)
from js_usage.hub import Books, Due
from js_usage._ordered import OrderedMap
from js_usage.hub_kit import (
    FakeSink,
    Minute,
    T0,
    grace,
    minutes,
    quiet_beats,
    send,
    send_result,
    usage,
    whole,
)
from js_usage.key import ProfileKey
from js_usage.testkit import host, row


def test_the_schedule_is_five_minutes_for_a_flush_and_a_day_for_a_prune() raises:  # (ported)
    var books = Books(T0)
    assert_true(books.due(16) == Due(flush=False, prune=True))
    assert_true(books.due(20) == Due(flush=False, prune=False))
    assert_true(books.due(21) == Due(flush=True, prune=False))
    assert_true(books.due(25) == Due(flush=False, prune=False))
    assert_true(books.due(26) == Due(flush=True, prune=False))
    assert_true(books.due(1439) == Due(flush=True, prune=False))
    assert_true(books.due(1440) == Due(flush=False, prune=True))
    # A minute before the last flush counts as no time passed.
    assert_true(books.due(3) == Due(flush=False, prune=True))


def test_ticks_call_the_sink_on_the_schedule() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    var first = hub.tick(T0)
    assert_false(Bool(first.flush))
    assert_true(Bool(first.prune) and not first.prune.value().fault)
    assert_equal(fs[].flushes, 0)
    assert_equal(fs[].prunes, 1)
    var quiet = hub.tick(20)
    assert_false(Bool(quiet.flush) or Bool(quiet.prune))
    assert_equal(fs[].flushes, 0)
    assert_equal(fs[].prunes, 1)
    assert_true(Bool(hub.tick(21).flush))
    assert_equal(fs[].flushes, 1)
    assert_false(Bool(hub.tick(25).flush))
    assert_equal(fs[].flushes, 1)
    assert_true(Bool(hub.tick(26).flush))
    assert_equal(fs[].flushes, 2)
    var day = hub.tick(1440)
    assert_true(Bool(day.flush) and Bool(day.prune))
    assert_equal(fs[].flushes, 3)
    assert_equal(fs[].prunes, 2)


def test_the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    fs[].drop_with = Optional[DropReason](DropReason.SeqNotAbove)
    fs[].closed.append(HostMinute(host=host("h1"), minute=row(15)))
    var hub = usage(fake)
    send(hub, "h1", whole(1, List[Minute]()), List[AcceptedResult]())
    var flushed = hub.finish(T0 + 1)
    assert_equal(fs[].flushes, 1)
    assert_equal(len(fs[].closed), 0)
    assert_false(Bool(flushed.fault))
    assert_equal(len(flushed.closed), 1)
    assert_true(flushed.closed[0] == HostMinute(host=host("h1"), minute=row(15)))
    var reasons = OrderedMap[DropReason, UInt32]()
    _ = reasons.insert(DropReason.SeqNotAbove, 1)
    assert_equal(len(flushed.dropped), 1)
    assert_true(
        flushed.dropped[0]
        == DroppedReadings(minute=T0, host=host("h1"), reasons=reasons^)
    )
    var state = hub.state()
    ref st = state[]
    assert_equal(len(st.books.drops), 0)
    assert_equal(len(hub.finish(T0 + 1).dropped), 0)


def test_a_failing_flush_or_prune_is_counted_and_survived() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    fs[].fail = True
    var hub = usage(fake)
    var ticked = hub.tick(T0)
    assert_true(
        Bool(ticked.prune) and ticked.prune.value().fault.value() == UsageFault("down")
    )
    assert_equal(hub.counters().faults, UInt64(1))
    var flushed = hub.finish(T0)
    assert_true(flushed.fault.value() == UsageFault("down"))
    assert_equal(len(flushed.closed), 0)
    _ = hub.finish(T0)
    assert_equal(hub.counters().faults, UInt64(3))
    assert_equal(fs[].flushes, 2)


def test_a_run_the_sink_cannot_take_is_a_fault_and_not_a_learned_run() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake, "run-1", "k")
    send(hub, "h1", whole(1, minutes(Minute(1, 0, 1, 1))), List[AcceptedResult]())
    send_result(hub, "h1", "run-1", 1, Finish.Clean)
    fs[].fail = True
    quiet_beats(hub, "h1", grace())
    var counts = hub.counters()
    assert_equal(counts.faults, UInt64(1))
    assert_equal(counts.runs_learned, UInt64(0))


def test_faults_on_reads_are_counted() raises:  # (ported)
    var fake = FakeSink()
    var fs = fake.state()
    var hub = usage(fake)
    var key = ProfileKey.parse("k")
    var rows = hub.node_rows(host("h1"), 5, 9, 1)
    assert_equal(len(rows), 1)
    assert_true(rows[0] == row(5))
    assert_false(Bool(hub.key_profile(key)))
    assert_equal(hub.counters().faults, UInt64(0))
    fs[].fail = True
    var rows_failed = False
    try:
        _ = hub.node_rows(host("h1"), 5, 9, 1)
    except:
        rows_failed = True
    var profile_failed = False
    try:
        _ = hub.key_profile(key)
    except:
        profile_failed = True
    assert_true(rows_failed and profile_failed)
    var counts = hub.counters()
    assert_equal(counts.faults, UInt64(2))
    assert_equal(counts.sink.minutes_deduped, UInt64(7))


def main() raises:
    test_the_schedule_is_five_minutes_for_a_flush_and_a_day_for_a_prune()
    test_ticks_call_the_sink_on_the_schedule()
    test_the_final_flush_does_not_wait_for_its_schedule_and_clears_the_tally()
    test_a_failing_flush_or_prune_is_counted_and_survived()
    test_a_run_the_sink_cannot_take_is_a_fault_and_not_a_learned_run()
    test_faults_on_reads_are_counted()
    print("test_hub_schedule: PASS")
