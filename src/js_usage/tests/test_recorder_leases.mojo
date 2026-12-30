# =============================================================================
# test_recorder_leases.mojo: what the recorder does with the lease side of a
# reading: the lease minutes it deduplicates, the tail minute it merges, the
# leases it counts and the clocks it reads back.
#
# The port of the tests of crates/js-usage/tests/recorder.rs:
# a_resent_lease_minute_is_not_counted_twice,
# repeats_of_the_tail_minute_merge_by_maximum, a_minute_past_the_tail_is_invalid,
# the_lease_count_is_distinct_and_the_busiest_reading, elapsed_minutes_round_down,
# elapsed_minutes_saturate and forgetting_a_node_forgets_everything_about_it.
#
# Catches: a key of the minute alone, of the lease alone, or no deduplication;
# first-wins, last-wins or a merge that returns an unchanged record for the tail
# minute; a bound of `>=` on the tail; a lease count with duplicates or from one
# list only; elapsed minutes rounded up, read from a wall clock or wrapped;
# a forgotten node whose state lingers or whose forgetting reaches another node.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage import (
    ClockIn,
    DropReason,
    MINUTE_USEC,
    MinuteIn,
    Observed,
    Recorder,
    TAIL_MINUTE,
)
from js_usage.recorder_kit import (
    SEC,
    based,
    big,
    due,
    lease,
    load,
    minute_in,
    one,
    secs,
    unknown,
    verdict,
    with_minutes,
)
from js_usage.testkit import host


def test_a_resent_lease_minute_is_not_counted_twice() raises:  # (ported)
    var r = based()
    var h = host("h")
    var batch = List[MinuteIn]()
    batch.append(minute_in(1, 3, 10, 20, 30))
    batch.append(minute_in(2, 3, 11, 21, 31))
    batch.append(minute_in(1, 4, 12, 22, 32))
    var first = r.observe(
        h, 7, with_minutes(load(2, secs(110), 0, 0), batch.copy()), big(), 500
    )
    assert_true(first.fresh == batch)
    var again = r.observe(
        h, 7, with_minutes(load(3, secs(120), 0, 0), batch.copy()), big(), 500
    )
    assert_true(len(again.fresh) == 0)
    assert_equal(r.counters().minutes_deduped, UInt64(3))
    # A resend with different figures is still a resend: the first report stands.
    var none = r.observe(
        h,
        7,
        with_minutes(load(4, secs(130), 0, 0), one(minute_in(1, 3, 99, 99, 99))),
        big(),
        500,
    )
    assert_true(len(none.fresh) == 0)


def _send(mut r: Recorder, seq: UInt64, m: MinuteIn) -> List[MinuteIn]:
    """Sends the minute `m` in reading `seq` and answers the fresh minutes."""
    var got = r.observe(
        host("h"),
        7,
        with_minutes(load(seq, secs(100 + 10 * seq), 0, 0), one(m)),
        big(),
        500,
    )
    return got.fresh.copy()


def test_repeats_of_the_tail_minute_merge_by_maximum() raises:  # (ported)
    var r = based()
    var tail = TAIL_MINUTE
    var got = _send(r, 2, minute_in(1, tail, 5, 9, 100))
    assert_true(got == one(minute_in(1, tail, 5, 9, 100)))
    got = _send(r, 3, minute_in(1, tail, 7, 8, 50))
    assert_true(got == one(minute_in(1, tail, 7, 9, 100)))
    assert_true(len(_send(r, 4, minute_in(1, tail, 6, 9, 100))) == 0)
    got = _send(r, 5, minute_in(1, tail, 7, 9, 101))
    assert_true(got == one(minute_in(1, tail, 7, 9, 101)))
    assert_equal(r.counters().minutes_deduped, UInt64(1))


def test_a_minute_past_the_tail_is_invalid() raises:  # (ported)
    var r = based()
    var batch = List[MinuteIn]()
    batch.append(minute_in(1, 64, 1, 2, 3))
    batch.append(minute_in(1, 63, 1, 2, 3))
    batch.append(minute_in(1, UInt16.MAX, 1, 2, 3))
    var got = r.observe(
        host("h"), 7, with_minutes(load(2, secs(110), 0, 0), batch^), big(), 500
    )
    assert_true(got.fresh == one(minute_in(1, 63, 1, 2, 3)))
    assert_equal(r.counters().minutes_invalid, UInt64(2))


def test_the_lease_count_is_distinct_and_the_busiest_reading() raises:  # (ported)
    var r = based()
    var l = load(2, secs(110), 0, 0)
    l.covered.append(lease(1, 1))
    l.covered.append(lease(1, 2))
    l.clocks.append(ClockIn(lease=lease(1, 2), started_mono_usec=secs(100)))
    l.clocks.append(ClockIn(lease=lease(1, 3), started_mono_usec=secs(100)))
    _ = r.observe(host("h"), 7, l, big(), 500)
    _ = r.observe(host("h"), 7, load(3, secs(120), 0, 0), big(), 500)
    assert_equal(due(r, 501)[0].leases, UInt32(3))


def test_elapsed_minutes_round_down() raises:  # (ported)
    var r = based()
    var h = host("h")
    var l = load(2, secs(160) - 1, 0, 0)
    l.clocks.append(ClockIn(lease=lease(1, 1), started_mono_usec=secs(100)))
    l.clocks.append(ClockIn(lease=lease(1, 2), started_mono_usec=secs(100) - 1))
    l.clocks.append(ClockIn(lease=lease(1, 3), started_mono_usec=secs(200)))
    _ = r.observe(h, 7, l, big(), 500)
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(0))
    assert_equal(r.elapsed_minute(h, lease(1, 2)), UInt32(1))
    assert_equal(r.elapsed_minute(h, lease(1, 3)), UInt32(0))
    assert_equal(r.elapsed_minute(h, lease(9, 9)), UInt32(0))
    assert_equal(r.elapsed_minute(host("nobody"), lease(1, 1)), UInt32(0))
    assert_equal(MINUTE_USEC, 60 * SEC)
    var later = load(3, secs(160) + secs(60) * 100, 0, 0)
    _ = r.observe(h, 7, later, unknown(), 500)
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(101))


def test_elapsed_minutes_saturate() raises:  # (ported)
    var r = Recorder()
    var h = host("h")
    var l = load(1, UInt64.MAX, 0, 0)
    l.clocks.append(ClockIn(lease=lease(1, 1), started_mono_usec=0))
    _ = r.observe(h, 1, l, big(), 500)
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32.MAX)


def test_forgetting_a_node_forgets_everything_about_it() raises:  # (ported)
    var r = based()
    var h = host("h")
    var other = host("other")
    _ = r.observe(other, 1, load(1, SEC, 0, 0), big(), 500)
    _ = r.observe(h, 7, load(2, secs(110), secs(5), 1), big(), 500)
    r.forget_host(h)
    assert_true(len(due(r, 999)) == 0)
    assert_equal(
        verdict(r, "h", 7, load(3, secs(120), secs(6), 1), big(), 501),
        Observed.dropped(DropReason.NoBaseline),
    )
    assert_equal(
        verdict(r, "other", 1, load(2, secs(2), 0, 0), big(), 501),
        Observed.Accepted,
    )
    assert_equal(r.counters().dropped_total(), UInt64(3))


def main() raises:
    test_a_resent_lease_minute_is_not_counted_twice()
    test_repeats_of_the_tail_minute_merge_by_maximum()
    test_a_minute_past_the_tail_is_invalid()
    test_the_lease_count_is_distinct_and_the_busiest_reading()
    test_elapsed_minutes_round_down()
    test_elapsed_minutes_saturate()
    test_forgetting_a_node_forgets_everything_about_it()
    print("test_recorder_leases: PASS")
