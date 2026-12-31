# =============================================================================
# test_recorder_readings.mojo: what the recorder accepts of a node's counters,
# what it refuses, and the node minutes it hands out.
#
# The port of the first tests of crates/js-usage/tests/recorder.rs:
# the_first_reading_is_only_a_baseline, node_cpu_is_total_cpu_over_total_time,
# the_working_set_is_the_maximum, a_minute_is_due_once_after_it_ends,
# nodes_with_different_clocks_are_independent,
# a_sequence_that_does_not_rise_is_refused,
# a_clock_that_does_not_advance_rebaselines,
# a_counter_that_goes_back_rebaselines,
# a_node_claiming_more_than_four_times_its_threads_is_refused,
# a_node_claiming_more_than_four_times_its_memory_is_refused,
# unknown_capacity_skips_the_checks, an_epoch_change_starts_over and
# lease_minutes_ride_a_baseline_reading_but_not_a_refused_one.
#
# Catches: a baseline of zero that books the whole counter since boot to one
# minute; a mean of rates for a rate of sums; a last or first working set for the
# largest; a minute handed out while open or twice; clocks of two nodes mixed;
# a missing or wrong check of the sequence, the clock, the counter, the threads
# or the memory (`>=` for `>`, a factor other than four, a refused reading that
# moves the baseline); a zero limit taken as real; an epoch change that keeps the
# baseline; lease minutes dropped with a baseline reading.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage import (
    ClockIn,
    DropReason,
    IMPLAUSIBLE_FACTOR,
    Limits,
    MinuteIn,
    Observed,
    Recorder,
)
from js_usage.recorder_kit import (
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


def test_the_first_reading_is_only_a_baseline() raises:  # (ported)
    var r = Recorder()
    var first = load(1, secs(100), secs(9000), 5)
    assert_equal(
        verdict(r, "h", 7, first, big(), 500),
        Observed.dropped(DropReason.NoBaseline),
    )
    assert_true(len(due(r, 501)) == 0)
    var second = load(2, secs(110), secs(9005), 6)
    assert_equal(verdict(r, "h", 7, second, big(), 500), Observed.Accepted)
    var rows = due(r, 501)
    assert_equal(len(rows), 1)
    assert_equal(rows[0].cpu_millis, UInt32(500))


def test_node_cpu_is_total_cpu_over_total_time() raises:  # (ported)
    var r = based()
    _ = verdict(r, "h", 7, load(2, secs(110), secs(5), 1), big(), 500)
    _ = verdict(r, "h", 7, load(3, secs(140), secs(35), 1), big(), 500)
    var rows = due(r, 501)
    assert_equal(rows[0].cpu_millis, UInt32(875))


def test_the_working_set_is_the_maximum() raises:  # (ported)
    var r = based()
    var seqs = List[UInt64]()
    seqs.append(2)
    seqs.append(3)
    seqs.append(4)
    var sets = List[UInt64]()
    sets.append(5)
    sets.append(9)
    sets.append(3)
    for i in range(3):
        _ = verdict(
            r,
            "h",
            7,
            load(seqs[i], secs(100 + 10 * seqs[i]), 0, sets[i]),
            big(),
            500,
        )
    assert_equal(due(r, 501)[0].ws_max_bytes, UInt64(9))


def test_a_minute_is_due_once_after_it_ends() raises:  # (ported)
    var r = based()
    _ = verdict(r, "h", 7, load(2, secs(110), secs(5), 1), big(), 500)
    _ = verdict(r, "h", 7, load(3, secs(120), secs(10), 1), big(), 501)
    assert_true(len(due(r, 500)) == 0)
    var first = r.node_minutes_due(501)
    assert_equal(len(first), 1)
    assert_true(first[0].host == host("h"))
    assert_equal(first[0].minute.minute, UInt64(500))
    assert_true(len(due(r, 501)) == 0)
    var second = due(r, 502)
    assert_equal(len(second), 1)
    assert_equal(second[0].minute, UInt64(501))
    assert_true(len(due(r, 999)) == 0)


def test_nodes_with_different_clocks_are_independent() raises:  # (ported)
    var r = Recorder()
    var hours = secs(3600)
    _ = verdict(r, "b", 1, load(1, 40 * hours, 0, 0), big(), 10)
    _ = verdict(r, "a", 1, load(1, secs(5), 0, 0), big(), 10)
    _ = verdict(
        r, "b", 1, load(2, 40 * hours + secs(10), secs(10), 1), big(), 10
    )
    _ = verdict(r, "a", 1, load(2, secs(15), secs(5), 1), big(), 11)
    var rows = r.node_minutes_due(12)
    assert_equal(len(rows), 2)
    assert_equal(String(rows[0].host), "a")
    assert_equal(rows[0].minute.minute, UInt64(11))
    assert_equal(rows[0].minute.cpu_millis, UInt32(500))
    assert_equal(String(rows[1].host), "b")
    assert_equal(rows[1].minute.minute, UInt64(10))
    assert_equal(rows[1].minute.cpu_millis, UInt32(1000))


def test_a_sequence_that_does_not_rise_is_refused() raises:  # (ported)
    var r = based()
    var ok = load(2, secs(110), secs(5), 1)
    assert_equal(verdict(r, "h", 7, ok, big(), 500), Observed.Accepted)
    var again = with_minutes(ok.copy(), one(minute_in(1, 0, 1, 2, 3)))
    var got = r.observe(host("h"), 7, again, big(), 500)
    assert_equal(got.observed, Observed.dropped(DropReason.SeqNotAbove))
    assert_true(len(got.fresh) == 0)
    var older = load(1, secs(120), secs(6), 1)
    assert_equal(
        verdict(r, "h", 7, older, big(), 500),
        Observed.dropped(DropReason.SeqNotAbove),
    )
    # The baseline is still the accepted reading at 110 s: 10 s later, 5 s more
    # CPU.
    _ = verdict(r, "h", 7, load(3, secs(120), secs(10), 1), big(), 500)
    assert_equal(due(r, 501)[0].cpu_millis, UInt32(500))


def test_a_clock_that_does_not_advance_rebaselines() raises:  # (ported)
    var r = based()
    var seqs = List[UInt64]()
    seqs.append(2)
    seqs.append(3)
    var monos = List[UInt64]()
    monos.append(secs(100))
    monos.append(secs(50))
    for i in range(2):
        var got = r.observe(
            host("h"), 7, load(seqs[i], monos[i], 0, 1), big(), 500
        )
        assert_equal(got.observed, Observed.dropped(DropReason.ClockBack))
        assert_true(len(got.fresh) == 0)
    _ = verdict(r, "h", 7, load(4, secs(60), secs(5), 1), big(), 500)
    assert_equal(due(r, 501)[0].cpu_millis, UInt32(500))


def test_a_counter_that_goes_back_rebaselines() raises:  # (ported)
    var r = based()
    _ = verdict(r, "h", 7, load(2, secs(110), secs(50), 1), big(), 500)
    var got = r.observe(
        host("h"),
        7,
        with_minutes(
            load(3, secs(120), secs(4), 1), one(minute_in(1, 0, 1, 2, 3))
        ),
        unknown(),
        500,
    )
    assert_equal(got.observed, Observed.dropped(DropReason.CounterBack))
    assert_true(len(got.fresh) == 0)
    var next = verdict(r, "h", 7, load(4, secs(130), secs(9), 1), big(), 500)
    assert_equal(next, Observed.Accepted)
    # 50 s of CPU over the first 10 s window and 5 s over the last: 55 s over 20
    # s. The refused window (3) contributed nothing.
    assert_equal(due(r, 501)[0].cpu_millis, UInt32(2750))


def test_a_node_claiming_more_than_four_times_its_threads_is_refused() raises:  # (ported)
    assert_equal(IMPLAUSIBLE_FACTOR, UInt64(4))
    var r = based()
    var at_limit = secs(100) + secs(10)
    # 8 threads x 4 = 32 cores for 10 s = 320 s of CPU.
    var lie = load(2, at_limit, secs(320) + 1, 1)
    assert_equal(
        verdict(r, "h", 7, lie, big(), 500),
        Observed.dropped(DropReason.ImpliedCoresOverFourXThreads),
    )
    var exact = load(3, at_limit, secs(320), 1)
    assert_equal(verdict(r, "h", 7, exact, big(), 500), Observed.Accepted)
    assert_equal(due(r, 501)[0].cpu_millis, UInt32(32_000))


def test_a_node_claiming_more_than_four_times_its_memory_is_refused() raises:  # (ported)
    var r = based()
    var limit = Limits(threads=8, memory_bytes=1000)
    assert_equal(
        verdict(r, "h", 7, load(2, secs(110), 0, 4001), limit, 500),
        Observed.dropped(DropReason.MemoryOverFourXCapacity),
    )
    assert_equal(
        verdict(r, "h", 7, load(3, secs(110), 0, 4000), limit, 500),
        Observed.Accepted,
    )


def test_unknown_capacity_skips_the_checks() raises:  # (ported)
    var r = based()
    var got = verdict(
        r,
        "h",
        7,
        load(2, secs(100) + 1, UInt64.MAX, UInt64.MAX),
        unknown(),
        500,
    )
    assert_equal(got, Observed.Accepted)
    var rows = due(r, 501)
    assert_equal(rows[0].cpu_millis, UInt32.MAX)
    assert_equal(rows[0].ws_max_bytes, UInt64.MAX)


def test_an_epoch_change_starts_over() raises:  # (ported)
    var r = based()
    var h = host("h")
    var l = load(2, secs(110), secs(5), 1)
    l.clocks.append(ClockIn(lease=lease(1, 1), started_mono_usec=secs(40)))
    l.minutes.append(minute_in(1, 0, 1, 2, 3))
    _ = r.observe(h, 7, l, big(), 500)
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(1))
    var fresh = with_minutes(load(1, secs(3), 0, 0), one(minute_in(1, 0, 1, 2, 3)))
    var got = r.observe(h, 8, fresh, big(), 501)
    assert_equal(got.observed, Observed.dropped(DropReason.EpochChanged))
    # The old epoch's memory of the minute is gone.
    assert_equal(len(got.fresh), 1)
    var next = verdict(r, "h", 8, load(2, secs(13), secs(1), 1), big(), 501)
    assert_equal(next, Observed.Accepted)
    assert_equal(r.counters().dropped_count(DropReason.EpochChanged), UInt64(1))
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(0))


def test_lease_minutes_ride_a_baseline_reading_but_not_a_refused_one() raises:  # (ported)
    var r = Recorder()
    var h = host("h")
    var first = with_minutes(
        load(1, secs(100), 0, 0), one(minute_in(1, 0, 1, 2, 3))
    )
    assert_equal(len(r.observe(h, 7, first, big(), 500).fresh), 1)
    var lie = with_minutes(
        load(2, secs(101), secs(9999), 0), one(minute_in(2, 0, 1, 2, 3))
    )
    var got = r.observe(h, 7, lie, big(), 500)
    assert_equal(
        got.observed, Observed.dropped(DropReason.ImpliedCoresOverFourXThreads)
    )
    assert_true(len(got.fresh) == 0)
    var heavy = with_minutes(
        load(3, secs(102), 0, UInt64(1) << 50), one(minute_in(3, 0, 1, 2, 3))
    )
    assert_true(len(r.observe(h, 7, heavy, big(), 500).fresh) == 0)


def main() raises:
    test_the_first_reading_is_only_a_baseline()
    test_node_cpu_is_total_cpu_over_total_time()
    test_the_working_set_is_the_maximum()
    test_a_minute_is_due_once_after_it_ends()
    test_nodes_with_different_clocks_are_independent()
    test_a_sequence_that_does_not_rise_is_refused()
    test_a_clock_that_does_not_advance_rebaselines()
    test_a_counter_that_goes_back_rebaselines()
    test_a_node_claiming_more_than_four_times_its_threads_is_refused()
    test_a_node_claiming_more_than_four_times_its_memory_is_refused()
    test_unknown_capacity_skips_the_checks()
    test_an_epoch_change_starts_over()
    test_lease_minutes_ride_a_baseline_reading_but_not_a_refused_one()
    print("test_recorder_readings: PASS")
