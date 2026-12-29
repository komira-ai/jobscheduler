# =============================================================================
# test_recorder_ended.mojo: the leases a recorder is told have ended, and the
# plain values of the recorder.
#
# The port of the tests of crates/js-usage/tests/recorder.rs:
# an_ended_lease_forgets_its_minutes_and_others_keep_theirs,
# an_ended_lease_is_forgotten_on_every_host,
# a_late_minute_of_an_ended_lease_is_refused_and_counted,
# ending_an_unknown_lease_changes_nothing_else and
# the_ended_lease_memory_is_bounded_oldest_first. Each of the first, third and
# fourth runs over a normal recorder and a leases-only one, as the Rust tests do.
# The rest tests what Rust gets from its derives and its integer types: the
# order and names of `DropReason`, the forms of `Observed`, the equality of
# `Counters` and the CPU of a minute at the ends of its range.
#
# Catches: an end that clears too much, nothing, or only one host; a late repeat
# counted as new; a panic or stray removal for an unknown lease; an unbounded
# ended set, a lease taking two places, or the wrong end forgotten; a rate that
# wraps or does not saturate; reasons that compare out of declaration order.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage import (
    Counters,
    DropReason,
    MAX_ENDED_LEASES,
    MinuteIn,
    Observed,
    Recorder,
)
from js_usage._recorder_host import millis_of
from js_usage.recorder_kit import (
    based,
    big,
    lease,
    load,
    minute_in,
    secs,
    with_minutes,
)
from js_usage.testkit import host


def _both(k: Int) raises -> Recorder:
    """The recorder of kind `k`: 0 is a normal one, 1 a leases-only one, each with
    node `h` based."""
    if k == 0:
        return based()
    var lean = Recorder.leases_only()
    _ = lean.observe(host("h"), 7, load(1, secs(100), 0, 0), big(), 500)
    return lean^


def _give(mut r: Recorder, seq: UInt64, var minutes: List[MinuteIn]) -> List[MinuteIn]:
    """Feeds node `h` reading `seq` (mono 100 s + 10 s per seq) carrying
    `minutes`, and answers the fresh lease minutes."""
    var l = with_minutes(load(seq, secs(100) + seq * secs(10), 0, 0), minutes^)
    var got = r.observe(host("h"), 7, l, big(), 500)
    return got.fresh.copy()


def _two(a: MinuteIn, b: MinuteIn) -> List[MinuteIn]:
    var out = List[MinuteIn]()
    out.append(a)
    out.append(b)
    return out^


def _one(a: MinuteIn) -> List[MinuteIn]:
    var out = List[MinuteIn]()
    out.append(a)
    return out^


def test_an_ended_lease_forgets_its_minutes_and_others_keep_theirs() raises:  # (ported)
    for k in range(2):
        var r = _both(k)
        _ = _give(r, 2, _two(minute_in(1, 3, 1, 2, 3), minute_in(1, 4, 1, 2, 3)))
        _ = _give(r, 3, _one(minute_in(2, 3, 1, 2, 3)))
        assert_equal(r.remembered_minutes(lease(1, 1)), 2)
        r.lease_ended(lease(1, 1))
        assert_equal(r.remembered_minutes(lease(1, 1)), 0)
        assert_equal(r.remembered_minutes(lease(1, 2)), 1)
        assert_true(len(_give(r, 4, _one(minute_in(2, 3, 1, 2, 3)))) == 0)
        assert_equal(r.counters().minutes_deduped, UInt64(1))


def test_an_ended_lease_is_forgotten_on_every_host() raises:  # (ported)
    var r = based()
    var other = host("g")
    _ = r.observe(other, 7, load(1, secs(100), 0, 0), big(), 500)
    _ = _give(r, 2, _one(minute_in(1, 3, 1, 2, 3)))
    var l = with_minutes(load(2, secs(110), 0, 0), _one(minute_in(1, 3, 1, 2, 3)))
    _ = r.observe(other, 7, l, big(), 500)
    assert_equal(r.remembered_minutes(lease(1, 1)), 2)
    r.lease_ended(lease(1, 1))
    assert_equal(r.remembered_minutes(lease(1, 1)), 0)


def test_a_late_minute_of_an_ended_lease_is_refused_and_counted() raises:  # (ported)
    for k in range(2):
        var r = _both(k)
        _ = _give(r, 2, _one(minute_in(1, 3, 1, 2, 3)))
        r.lease_ended(lease(1, 1))
        var batch = List[MinuteIn]()
        batch.append(minute_in(1, 3, 1, 2, 3))
        batch.append(minute_in(1, 9, 1, 2, 3))
        batch.append(minute_in(2, 3, 1, 2, 3))
        var late = _give(r, 3, batch^)
        assert_true(late == _one(minute_in(2, 3, 1, 2, 3)))
        assert_equal(r.counters().minutes_after_end, UInt64(2))
        assert_equal(r.remembered_minutes(lease(1, 1)), 0)


def test_ending_an_unknown_lease_changes_nothing_else() raises:  # (ported)
    for k in range(2):
        var r = _both(k)
        _ = _give(r, 2, _one(minute_in(2, 3, 1, 2, 3)))
        r.lease_ended(lease(9, 9))
        assert_equal(r.remembered_minutes(lease(1, 2)), 1)
        assert_equal(r.counters().seen_evicted, UInt64(0))
        assert_equal(r.counters().minutes_after_end, UInt64(0))
        assert_true(len(_give(r, 3, _one(minute_in(2, 3, 1, 2, 3)))) == 0)


def test_the_ended_lease_memory_is_bounded_oldest_first() raises:  # (ported)
    var r = based()
    var most = UInt64(MAX_ENDED_LEASES)
    for n in range(Int(most) + 3):
        r.lease_ended(lease(1, UInt64(n) + 1000))
        r.lease_ended(lease(1, UInt64(n) + 1000))
    assert_equal(r.remembered_ended(), MAX_ENDED_LEASES)
    var probes = List[MinuteIn]()
    probes.append(minute_in(1000, 1, 1, 2, 3))
    probes.append(minute_in(1003, 1, 1, 2, 3))
    probes.append(minute_in(1000 + most + 2, 1, 1, 2, 3))
    var out = _give(r, 2, probes^)
    assert_true(out == _one(minute_in(1000, 1, 1, 2, 3)))
    assert_equal(r.counters().minutes_after_end, UInt64(2))


def test_drop_reasons_order_by_declaration_and_have_names() raises:
    """The reasons compare in declaration order, are equal only to themselves
    and write their names; an `Observed` is accepted or dropped for a reason."""
    var all = List[DropReason]()
    all.append(DropReason.NoBaseline)
    all.append(DropReason.EpochChanged)
    all.append(DropReason.SeqNotAbove)
    all.append(DropReason.ClockBack)
    all.append(DropReason.CounterBack)
    all.append(DropReason.ImpliedCoresOverFourXThreads)
    all.append(DropReason.MemoryOverFourXCapacity)
    for i in range(len(all)):
        for j in range(len(all)):
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)
    var names = List[String]()
    for i in range(len(all)):
        names.append(String(all[i]))
    assert_equal(names[0], "NoBaseline")
    assert_equal(names[1], "EpochChanged")
    assert_equal(names[2], "SeqNotAbove")
    assert_equal(names[3], "ClockBack")
    assert_equal(names[4], "CounterBack")
    assert_equal(names[5], "ImpliedCoresOverFourXThreads")
    assert_equal(names[6], "MemoryOverFourXCapacity")
    assert_equal(String(Observed.Accepted), "Accepted")
    assert_equal(
        String(Observed.dropped(DropReason.ClockBack)), "Dropped(ClockBack)"
    )
    assert_true(Observed.Accepted.is_accepted())
    assert_false(Bool(Observed.Accepted.reason()))
    assert_false(Observed.dropped(DropReason.ClockBack).is_accepted())
    assert_equal(
        Observed.dropped(DropReason.ClockBack).reason().value(),
        DropReason.ClockBack,
    )
    assert_true(Observed.Accepted != Observed.dropped(DropReason.NoBaseline))
    assert_true(
        Observed.dropped(DropReason.ClockBack)
        != Observed.dropped(DropReason.CounterBack)
    )


def test_counters_count_and_compare() raises:
    """Counters start at zero, count drops by reason and total them, and equal
    counters hold the same of every figure."""
    var a = Counters()
    assert_equal(a.dropped_total(), UInt64(0))
    assert_equal(a.dropped_count(DropReason.ClockBack), UInt64(0))
    a.count_drop(DropReason.ClockBack)
    a.count_drop(DropReason.ClockBack)
    a.count_drop(DropReason.NoBaseline)
    assert_equal(a.dropped_count(DropReason.ClockBack), UInt64(2))
    assert_equal(a.dropped_total(), UInt64(3))
    var b = a.copy()
    assert_true(a == b)
    b.minutes_deduped += 1
    assert_true(a != b)
    b = a.copy()
    b.count_drop(DropReason.CounterBack)
    assert_true(a != b)


def test_the_cpu_of_a_minute_saturates_at_both_ends() raises:
    """No time gives 0, a rate past 32 bits is the largest, and a product past
    128 bits saturates before the division."""
    assert_equal(millis_of(5, 0), UInt32(0))
    assert_equal(millis_of(UInt128(875), UInt128(1000)), UInt32(875))
    assert_equal(millis_of(UInt128(UInt64.MAX), UInt128(1)), UInt32.MAX)
    var most = UInt128(UInt64.MAX)
    most = most * (most + UInt128(2))
    assert_equal(millis_of(most, UInt128(1)), UInt32.MAX)
    # The product saturates at the largest value, so a rate of the largest
    # over the largest is one millicore.
    assert_equal(millis_of(most, most), UInt32(1))


def main() raises:
    test_an_ended_lease_forgets_its_minutes_and_others_keep_theirs()
    test_an_ended_lease_is_forgotten_on_every_host()
    test_a_late_minute_of_an_ended_lease_is_refused_and_counted()
    test_ending_an_unknown_lease_changes_nothing_else()
    test_the_ended_lease_memory_is_bounded_oldest_first()
    test_drop_reasons_order_by_declaration_and_have_names()
    test_counters_count_and_compare()
    test_the_cpu_of_a_minute_saturates_at_both_ends()
    print("test_recorder_ended: PASS")
