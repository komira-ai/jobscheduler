# =============================================================================
# test_recorder_bounds.mojo: what the recorder remembers is bounded, and a
# recorder that keeps lease series only answers as a normal one on the lease
# side.
#
# The port of the tests of crates/js-usage/tests/recorder.rs:
# a_remembered_minute_expires_by_age, a_resend_keeps_a_minute_remembered,
# remembered_minutes_are_capped, lease_clocks_are_bounded,
# leases_only_gives_the_same_lease_output, leases_only_gives_no_node_minutes and
# leases_only_holds_no_node_minute_state.
#
# Catches: `<` for `<=` on the age, an age taken from the first sighting, an
# uncapped map, clocks kept for ever, a leases-only mode that changes a drop path,
# a counter or the lease side, and node minutes still booked or held by it.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_usage import (
    ClockIn,
    DropReason,
    IMPLAUSIBLE_FACTOR,
    MAX_CLOCKS_PER_HOST,
    MAX_SEEN_PER_HOST,
    MinuteIn,
    Observation,
    Observed,
    Recorder,
    SEEN_RETENTION_MINUTES,
)
from js_usage.recorder_kit import (
    SEC,
    based,
    big,
    lease,
    load,
    minute_in,
    one,
    secs,
    unknown,
    with_minutes,
)
from js_usage.testkit import host


def test_a_remembered_minute_expires_by_age() raises:  # (ported)
    assert_equal(SEEN_RETENTION_MINUTES, UInt64(30))
    var r = based()
    var h = host("h")
    var m = one(minute_in(1, 3, 1, 2, 3))
    _ = r.observe(
        h, 7, with_minutes(load(2, secs(110), 0, 0), m.copy()), big(), 600
    )
    _ = r.observe(h, 7, load(3, secs(120), 0, 0), big(), 630)
    assert_equal(r.counters().seen_evicted, UInt64(0))
    _ = r.observe(h, 7, load(4, secs(130), 0, 0), big(), 631)
    assert_equal(r.counters().seen_evicted, UInt64(1))
    var again = r.observe(
        h, 7, with_minutes(load(5, secs(140), 0, 0), m.copy()), big(), 631
    )
    assert_equal(len(again.fresh), 1)


def test_a_resend_keeps_a_minute_remembered() raises:  # (ported)
    var r = based()
    var h = host("h")
    var m = one(minute_in(1, 3, 1, 2, 3))
    var seqs = List[UInt64]()
    seqs.append(2)
    seqs.append(3)
    seqs.append(4)
    var walls = List[UInt64]()
    walls.append(600)
    walls.append(630)
    walls.append(660)
    for i in range(3):
        var l = with_minutes(
            load(seqs[i], secs(100 + 10 * seqs[i]), 0, 0), m.copy()
        )
        var got = r.observe(h, 7, l, big(), walls[i])
        var want = 0
        if seqs[i] == 2:
            want = 1
        assert_equal(len(got.fresh), want)
    assert_equal(r.counters().seen_evicted, UInt64(0))


def test_remembered_minutes_are_capped() raises:  # (ported)
    var r = based()
    var h = host("h")
    var leases = UInt64(MAX_SEEN_PER_HOST // 64) + 1
    var all = List[MinuteIn]()
    for l in range(Int(leases)):
        for m in range(64):
            all.append(minute_in(UInt64(l), UInt16(m), 1, 2, 3))
    var first = r.observe(
        h, 7, with_minutes(load(2, secs(110), 0, 0), all^), big(), 500
    )
    assert_equal(len(first.fresh), MAX_SEEN_PER_HOST + 64)
    assert_equal(r.counters().seen_evicted, UInt64(64))
    var probe = List[MinuteIn]()
    probe.append(minute_in(0, 5, 1, 2, 3))
    probe.append(minute_in(leases - 1, 5, 1, 2, 3))
    var again = r.observe(
        h, 7, with_minutes(load(3, secs(120), 0, 0), probe^), big(), 500
    )
    assert_true(again.fresh == one(minute_in(0, 5, 1, 2, 3)))


def test_lease_clocks_are_bounded() raises:  # (ported)
    var r = based()
    var h = host("h")
    var l = load(2, secs(110), 0, 0)
    l.clocks.append(ClockIn(lease=lease(1, 1), started_mono_usec=secs(10)))
    _ = r.observe(h, 7, l, big(), 600)
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(1))
    _ = r.observe(h, 7, load(3, secs(120), 0, 0), big(), 630)
    assert_equal(r.counters().clocks_evicted, UInt64(0))
    _ = r.observe(h, 7, load(4, secs(130), 0, 0), big(), 631)
    assert_equal(r.counters().clocks_evicted, UInt64(1))
    assert_equal(r.elapsed_minute(h, lease(1, 1)), UInt32(0))

    var count = UInt64(MAX_CLOCKS_PER_HOST) + 16
    var many = load(5, secs(140) + secs(600), 0, 0)
    for n in range(Int(count)):
        many.clocks.append(
            ClockIn(lease=lease(2, UInt64(n)), started_mono_usec=secs(100))
        )
    _ = r.observe(h, 7, many, unknown(), 700)
    assert_equal(r.counters().clocks_evicted, UInt64(17))
    assert_equal(r.elapsed_minute(h, lease(2, 0)), UInt32(0))
    assert_equal(r.elapsed_minute(h, lease(2, count - 1)), UInt32(10))


def _feed(mut r: Recorder, beats: UInt64) -> List[Observation]:
    """A baseline, then `beats` accepted readings in successive wall minutes,
    each carrying a lease minute and clock."""
    var h = host("h")
    var out = List[Observation]()
    out.append(r.observe(h, 7, load(1, secs(100), 0, 0), big(), 500))
    for i in range(Int(beats)):
        var n = UInt64(i)
        var l = load(n + 2, secs(110 + 10 * n), secs(5 + 5 * n), n + 1)
        l.minutes = one(minute_in(n, 1, 2, 3, 4))
        l.clocks.append(ClockIn(lease=lease(1, n), started_mono_usec=secs(100)))
        out.append(r.observe(h, 7, l, big(), 500 + n))
    return out^


@fieldwise_init
struct _Step(Copyable, Movable):
    """One reading of the refusal feed: its epoch, sequence, node clock in
    seconds, CPU counter and working set."""

    var epoch: UInt64
    var seq: UInt64
    var mono: UInt64
    var cpu: UInt64
    var ws: UInt64


def _feed_refusals(mut r: Recorder) -> List[Observation]:
    """Readings that pass through every way a reading is refused, an epoch
    change, and accepted readings between them, each carrying a lease minute and
    clock."""
    var h = host("h")
    var over_cpu = secs(6) + secs(10) * 8 * IMPLAUSIBLE_FACTOR + 1
    var over_ws = (UInt64(64) << 30) * IMPLAUSIBLE_FACTOR + 1
    var steps = List[_Step]()
    steps.append(_Step(7, 1, 100, 0, 0))
    steps.append(_Step(7, 2, 110, secs(5), 1))
    steps.append(_Step(7, 2, 115, secs(5), 1))
    steps.append(_Step(7, 3, 110, secs(5), 1))
    steps.append(_Step(7, 4, 120, secs(10), 2))
    steps.append(_Step(7, 5, 130, SEC, 3))
    steps.append(_Step(7, 6, 140, secs(6), 4))
    steps.append(_Step(7, 7, 150, over_cpu, 5))
    steps.append(_Step(7, 8, 150, secs(7), over_ws))
    steps.append(_Step(7, 9, 160, secs(8), 6))
    steps.append(_Step(8, 1, 5, 0, 0))
    steps.append(_Step(8, 2, 15, secs(3), 7))
    var out = List[Observation]()
    for i in range(len(steps)):
        var n = UInt64(i)
        var s = steps[i].copy()
        var l = load(s.seq, secs(s.mono), s.cpu, s.ws)
        l.minutes = one(minute_in(n, 1, 2, 3, 4))
        l.clocks.append(ClockIn(lease=lease(1, n), started_mono_usec=secs(2)))
        out.append(r.observe(h, s.epoch, l, big(), 500 + n))
    return out^


def test_leases_only_gives_the_same_lease_output() raises:  # (ported)
    var normal = Recorder()
    var lean = Recorder.leases_only()
    var seen = _feed_refusals(normal)
    var lean_seen = _feed_refusals(lean)
    assert_equal(len(seen), len(lean_seen))
    for i in range(len(seen)):
        assert_true(seen[i] == lean_seen[i])
    var reasons = List[DropReason]()
    reasons.append(DropReason.NoBaseline)
    reasons.append(DropReason.EpochChanged)
    reasons.append(DropReason.SeqNotAbove)
    reasons.append(DropReason.ClockBack)
    reasons.append(DropReason.CounterBack)
    reasons.append(DropReason.ImpliedCoresOverFourXThreads)
    reasons.append(DropReason.MemoryOverFourXCapacity)
    for k in range(len(reasons)):
        var reached = False
        for i in range(len(seen)):
            if seen[i].observed == Observed.dropped(reasons[k]):
                reached = True
        assert_true(reached)
    var accepted = False
    for i in range(len(seen)):
        if seen[i].observed == Observed.Accepted:
            accepted = True
    assert_true(accepted)
    for n in range(12):
        assert_equal(
            normal.elapsed_minute(host("h"), lease(1, UInt64(n))),
            lean.elapsed_minute(host("h"), lease(1, UInt64(n))),
        )
    assert_true(normal.counters() == lean.counters())


def test_leases_only_gives_no_node_minutes() raises:  # (ported)
    var r = Recorder.leases_only()
    _ = _feed(r, 200)
    assert_true(len(r.node_minutes_due(500)) == 0)
    assert_true(len(r.node_minutes_due(701)) == 0)
    assert_true(len(r.node_minutes_due(UInt64.MAX)) == 0)


def test_leases_only_holds_no_node_minute_state() raises:  # (ported)
    var normal = Recorder()
    var lean = Recorder.leases_only()
    _ = _feed(normal, 200)
    _ = _feed(lean, 200)
    assert_equal(normal.held_node_minutes(), 200)
    assert_equal(lean.held_node_minutes(), 0)


def main() raises:
    test_a_remembered_minute_expires_by_age()
    test_a_resend_keeps_a_minute_remembered()
    test_remembered_minutes_are_capped()
    test_lease_clocks_are_bounded()
    test_leases_only_gives_the_same_lease_output()
    test_leases_only_gives_no_node_minutes()
    test_leases_only_holds_no_node_minute_state()
    print("test_recorder_bounds: PASS")
