# =============================================================================
# test_sink.mojo: the sink that records nothing, the key source that knows
# nothing, and the names of the drop reasons.
#
# The port of the tests of crates/js-usage/src/sink.rs:
# the_empty_sink_and_the_empty_key_source_do_nothing and
# every_drop_reason_has_its_own_name, with the history calls of the Rust test
# (`allocation_ended`, `ended_rows`, `ended_rows_after`); the values the seam
# carries (`RunEnd`, `SinkCounters`, `UsageFault`) are tested here too.
#
# Catches: a default sink that errors (and so counts a fault on every beat) or
# invents rows; two reasons sharing a name, which would merge their counts in the
# log; a fault text that changes the Rust wording.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import LeaseId
from js_usage import (
    DropReason,
    EndedKey,
    EndedPage,
    Limits,
    NoKeys,
    NoUsage,
    Observed,
    ProfileKey,
    RunEnd,
    RunSeries,
    SinkCounters,
    UsageFault,
    drop_name,
)
from js_usage.history_kit import query, row
from js_usage.recorder_kit import load
from js_usage.testkit import host


def test_the_empty_sink_and_the_empty_key_source_do_nothing() raises:  # (ported)
    var h = host("h")
    var l = load(1, 1, 1, 1)
    var limits = Limits(threads=1, memory_bytes=1)
    var sink = NoUsage()
    var seen = sink.observe(h, 1, l, limits, 0)
    assert_equal(seen.observed, Observed.Accepted)
    assert_equal(len(seen.fresh), 0)
    var end = RunEnd(
        key=ProfileKey.parse("k"),
        lease=LeaseId.new(1, 1),
        series=RunSeries.default(),
    )
    sink.run_ended(end, 0)
    assert_equal(len(sink.flush(0)), 0)
    sink.prune(0)
    assert_equal(len(sink.node_rows(h, 0, 9, 1)), 0)
    assert_false(Bool(sink.key_profile(end.key)))
    assert_false(Bool(sink.curves()))
    assert_false(Bool(sink.tail()))
    sink.allocation_ended(row(5))
    assert_equal(len(sink.ended_rows(0, UInt64.MAX, 1)), 0)
    assert_true(sink.ended_rows_after(query(Optional[EndedKey](), 1)) == EndedPage.empty())
    assert_true(sink.counters() == SinkCounters())
    assert_false(Bool(NoKeys().key_of("run-1-1")))


def test_every_drop_reason_has_its_own_name() raises:  # (ported)
    var all = List[DropReason]()
    all.append(DropReason.NoBaseline)
    all.append(DropReason.EpochChanged)
    all.append(DropReason.SeqNotAbove)
    all.append(DropReason.ClockBack)
    all.append(DropReason.CounterBack)
    all.append(DropReason.ImpliedCoresOverFourXThreads)
    all.append(DropReason.MemoryOverFourXCapacity)
    var want = List[String]()
    want.append("no-baseline")
    want.append("epoch-changed")
    want.append("seq-not-above")
    want.append("clock-back")
    want.append("counter-back")
    want.append("implied-cores-over-4x-threads")
    want.append("memory-over-4x-capacity")
    for i in range(len(all)):
        assert_equal(drop_name(all[i]), want[i])
        for j in range(i):
            assert_true(drop_name(all[i]) != drop_name(all[j]))


def test_the_values_of_the_seam() raises:
    """A fault writes its text after `usage store: `; run ends and sink counters
    equal only what they equal in every field."""
    assert_equal(String(UsageFault("disk")), "usage store: disk")
    assert_true(UsageFault("a") == UsageFault("a"))
    assert_true(UsageFault("a") != UsageFault("b"))
    var key = ProfileKey.parse("k")
    var a = RunEnd(key=key.copy(), lease=LeaseId.new(1, 1), series=RunSeries.default())
    var b = RunEnd(key=key.copy(), lease=LeaseId.new(1, 2), series=RunSeries.default())
    assert_true(a == a.copy())
    assert_true(a != b)
    var other_key = RunEnd(
        key=ProfileKey.parse("j"), lease=LeaseId.new(1, 1), series=RunSeries.default()
    )
    assert_true(a != other_key)
    var counters = SinkCounters()
    var again = SinkCounters()
    assert_true(counters == again)
    again.minutes_deduped = 1
    assert_true(counters != again)
    var third = SinkCounters()
    _ = third.dropped.insert(DropReason.ClockBack, 1)
    assert_true(counters != third)


def main() raises:
    test_the_empty_sink_and_the_empty_key_source_do_nothing()
    test_every_drop_reason_has_its_own_name()
    test_the_values_of_the_seam()
    print("test_sink: PASS")
