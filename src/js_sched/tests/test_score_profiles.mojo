# =============================================================================
# test_score_profiles.mojo: placement by load scoring hosts with the per-minute
# figures of profile admission, through the scheduler's inputs: a lease charged
# by a curve whose peak comes late is kept off the host that would be over its
# capacity at that minute, though it fits now, and what the score reads is what
# `load_at` and `charge_at` give.
#
# Two 100-core hosts that have measured, each holding one lease charged by a
# curve that no reading covers yet (so it is charged whole): `a` holds 70 cores
# and 90 at minute 10, `b` holds 60 cores throughout. The CPU limit is 110 cores;
# memory is the same on both.
#
# The port of crates/js-sched/tests/score_profiles.rs: the tests
# a_late_peak_keeps_a_curved_lease_off_the_host_that_is_over_then,
# a_peak_past_the_horizon_keeps_a_lease_off_the_host_that_is_over_then,
# a_flat_twin_of_the_same_size_goes_to_the_tighter_host and
# the_score_reads_the_figures_the_view_gives.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`, whose
# curves are the scheduler's own `CurveBook`, set with `Rig.set_curve`; the
# scorer's model over the view, `_Viewed`, reads `load_at` and `charge_at` for
# every worker and slot when it is built and answers from that table, where Rust
# reads the scheduler on each call.
#
# Catches: the score reading the new lease and the left side at minute 0 only; the
# `H+` slot left out of what the score reads; a flat twin kept off the tighter
# host; the figures the score reads drifting from `load_at` and `charge_at` for a
# curved lease, or the evaluations drifting from 2 resources times 32 slots per
# candidate.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.load import Charge, H_PLUS, HORIZON, SLOTS
from js_sched.score import HostFacts, LeaseFacts, PredictedLoad, ScoreConfig
from js_sched.scorer import Scorer
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.view import capacity, charge_at, load_at, load_counters
from js_sched.testing_load import GIB, HOUR, Point, Rig, flat_ws, w, warm
from js_types.sched import LeaseId, OperationId, Resources, WorkerId

comptime CORES: UInt64 = 100_000
# Minutes of every curve in the rig.
comptime MINUTES: Int = 14
# The minute the held lease of `a` and the new lease peak at.
comptime PEAK: Int = 10
# The working set of a held lease: half of a host's memory is left beside the two.
comptime HELD_WS: UInt64 = 28 * GIB
# The working set of the new lease.
comptime NEW_WS: UInt64 = 4 * GIB
# Minutes of the curves whose peak comes after the horizon.
comptime LONG_MINUTES: Int = 45
# The minute those curves peak at: past `HORIZON`, so only the `H+` slot sees it.
comptime LATE: Int = 40


def _node() -> Resources:
    return Resources.new(CORES, 64 * GIB)


def _peaking(quiet: UInt32, peak: UInt32, ws: UInt64) -> List[Point]:
    """A curve of `quiet` millicores for `MINUTES` minutes except `peak` at minute
    `PEAK`, with the working set `ws` throughout."""
    var cores = List[UInt32]()
    for _ in range(MINUTES):
        cores.append(quiet)
    cores[PEAK] = peak
    return flat_ws(cores, ws)


def _peaking_late(quiet: UInt32, peak: UInt32, ws: UInt64) -> List[Point]:
    """A curve of `quiet` millicores for `LONG_MINUTES` minutes except `peak` at
    minute `LATE`, with the working set `ws` throughout."""
    var cores = List[UInt32]()
    for _ in range(LONG_MINUTES):
        cores.append(quiet)
    cores[LATE] = peak
    return flat_ws(cores, ws)


def _hold(mut r: Rig, worker: String, other: String, key: String, p_bar: UInt64) raises:
    """Places one action of `key` on `worker` alone, by cordoning the other for
    the round."""
    _ = r.feed(Event.Cordon(w(other)))
    _ = r.keyed(key, 1_000, 8 * GIB, warm(p_bar, HELD_WS))
    var started = r.tick()
    assert_equal(len(started), 1, key + " is placed")
    assert_true(started[0].worker == w(worker))
    _ = r.feed(Event.Uncordon(w(other)))


def _measured_pair(mut r: Rig) raises:
    """Registers `a` and `b`, each with a baseline and a window."""
    var both: List[String] = ["a", "b"]
    for name in both:
        r.up(name, _node())
        r.set_clock(name, HOUR)
        r.baseline(name)
        r.window(name, 0, 0, List[LeaseId]())


def _hold_both(mut r: Rig, held_a: String, held_b: String) raises:
    """Places the held lease of `a` and the one of `b`, then a window each."""
    _hold(r, "a", "b", held_a, 70_000)
    _hold(r, "b", "a", held_b, 60_000)
    var both: List[String] = ["a", "b"]
    for name in both:
        r.window(name, 0, 0, List[LeaseId]())


def _farm() raises -> Rig:
    """The two hosts, each holding its lease, with fresh readings. The key `k` has
    a curve of 10 cores and 18 at the peak; the key `t` has none, so it is charged
    flat at 10 cores."""
    var r = Rig(LoadConfig())
    r.set_curve("ha", _peaking(70_000, 90_000, HELD_WS), 5)
    r.set_curve("hb", _peaking(60_000, 60_000, HELD_WS), 5)
    r.set_curve("k", _peaking(10_000, 18_000, NEW_WS), 5)
    _measured_pair(r)
    _hold_both(r, "ha", "hb")
    return r^


def _with_lease(r: Rig, op: OperationId, worker: String, slot: Int) -> Charge:
    """What `worker` is charged at `slot` with the lease of `op` on it: the left
    side and the new lease's charge from the scheduler's view."""
    var left = load_at(r.s, w(worker), slot).value()
    var new = charge_at(r.s, op, w(worker), slot).value()
    return Charge(
        cpu_millis=left.cpu_millis + new.cpu_millis,
        memory_bytes=left.memory_bytes + new.memory_bytes,
    )


def _submit(mut r: Rig, key: String) -> OperationId:
    """Submits an action of `key`, predicted at 10 cores, and returns it."""
    return r.keyed(key, 1_000, GIB, warm(10_000, NEW_WS))


def test_a_late_peak_keeps_a_curved_lease_off_the_host_that_is_over_then() raises:
    var r = _farm()
    var op = _submit(r, "k")
    var wide: List[Int] = [0, 5, 9, 11, HORIZON, H_PLUS]
    for slot in wide:
        assert_equal(_with_lease(r, op, "a", slot).cpu_millis, UInt64(80_000), "a, slot " + String(slot))
    assert_equal(_with_lease(r, op, "a", PEAK).cpu_millis, UInt64(108_000), "a at the peak")
    var some: List[Int] = [0, 5, H_PLUS]
    for slot in some:
        assert_equal(_with_lease(r, op, "b", slot).cpu_millis, UInt64(70_000), "b, slot " + String(slot))
    assert_equal(_with_lease(r, op, "b", PEAK).cpu_millis, UInt64(78_000), "b at the peak")
    var before = load_counters(r.s)
    var started = r.tick()
    assert_equal(len(started), 1)
    assert_true(started[0].worker == w("b"))
    var after = load_counters(r.s)
    assert_equal(after.scored - before.scored, UInt64(1))
    assert_equal(after.chose_slack, before.chose_slack, "the host chosen fits at every minute")


def test_a_peak_past_the_horizon_keeps_a_lease_off_the_host_that_is_over_then() raises:
    var r = Rig(LoadConfig())
    r.set_curve("la", _peaking_late(70_000, 80_000, HELD_WS), 5)
    r.set_curve("lb", _peaking_late(60_000, 60_000, HELD_WS), 5)
    r.set_curve("n", _peaking_late(10_000, 25_000, NEW_WS), 5)
    _measured_pair(r)
    _hold_both(r, "la", "lb")
    var op = _submit(r, "n")
    var some: List[Int] = [0, PEAK, HORIZON]
    for slot in some:
        assert_equal(_with_lease(r, op, "a", slot).cpu_millis, UInt64(80_000), "a, slot " + String(slot))
        assert_equal(_with_lease(r, op, "b", slot).cpu_millis, UInt64(70_000), "b, slot " + String(slot))
    assert_equal(_with_lease(r, op, "a", H_PLUS).cpu_millis, UInt64(105_000), "a from minute 30 on")
    assert_equal(_with_lease(r, op, "b", H_PLUS).cpu_millis, UInt64(85_000), "b from minute 30 on")
    var started = r.tick()
    assert_equal(len(started), 1)
    assert_true(started[0].worker == w("b"))
    assert_equal(load_counters(r.s).chose_slack, UInt64(0), "the host chosen fits at H+")


def test_a_flat_twin_of_the_same_size_goes_to_the_tighter_host() raises:
    var r = _farm()
    var op = _submit(r, "t")
    var some: List[Int] = [0, PEAK, H_PLUS]
    for slot in some:
        var want = UInt64(80_000)
        if slot == PEAK:
            want = 100_000
        assert_equal(_with_lease(r, op, "a", slot).cpu_millis, want)
        assert_equal(_with_lease(r, op, "b", slot).cpu_millis, UInt64(70_000))
    var started = r.tick()
    assert_equal(len(started), 1)
    assert_true(started[0].worker == w("a"))
    assert_equal(load_counters(r.s).chose_slack, UInt64(0))


struct _Viewed(PredictedLoad, Copyable, Movable):
    """The scorer's model over the scheduler's public view: the figures `load_at`
    and `charge_at` give for the operation at every slot, and the scalars of the
    rig's hosts."""

    var names: List[String]
    var lefts: List[List[Charge]]
    var news: List[List[Charge]]
    var capacities: List[Resources]

    def __init__(out self, s: Scheduler, op: OperationId, workers: List[String]):
        self.names = List[String]()
        self.lefts = List[List[Charge]]()
        self.news = List[List[Charge]]()
        self.capacities = List[Resources]()
        for name in workers:
            var left = List[Charge]()
            var new = List[Charge]()
            for slot in range(SLOTS):
                left.append(load_at(s, w(name), slot).value())
                new.append(charge_at(s, op, w(name), slot).value())
            self.names.append(name)
            self.lefts.append(left^)
            self.news.append(new^)
            self.capacities.append(capacity(s, w(name)).value().copy())

    def _at(self, worker: WorkerId) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == worker.as_str():
                return i
        return 0

    def lease(self) -> LeaseFacts:
        return LeaseFacts(lease=LeaseId.new(1, 99), cold=False, retry=False)

    def load(self, worker: WorkerId, slot: Int) -> Charge:
        return self.lefts[self._at(worker)][slot]

    def charge(self, worker: WorkerId, slot: Int) -> Charge:
        return self.news[self._at(worker)][slot]

    def host(self, worker: WorkerId) -> HostFacts:
        var cap = self.capacities[self._at(worker)].copy()
        return HostFacts(
            cpu_capacity_millis=cap.cpu_millis,
            memory_capacity_bytes=cap.memory_bytes,
            fit_minutes=1,
            fallback=False,
            measured_above_predicted=False,
            same_key_millis=0,
            new_key_millis=10_000,
            uncovered_leases=1,
            booked_with_lease=Charge.default(),
        )


def test_the_score_reads_the_figures_the_view_gives() raises:
    var r = _farm()
    var op = _submit(r, "k")
    var names: List[String] = ["a", "b"]
    var model = _Viewed(r.s, op, names)
    var a = w("a")
    var b = w("b")
    # The curved lease's own charge by slot: 10 cores, 18 at the peak, the last point from
    # the end of the curve on and at `H+`.
    var slots: List[Int] = [0, 9, PEAK, 11, H_PLUS]
    var cores: List[UInt64] = [10_000, 10_000, 18_000, 10_000, 10_000]
    for i in range(len(slots)):
        assert_equal(model.charge(a, slots[i]).cpu_millis, cores[i], "slot " + String(slots[i]))
        assert_equal(model.charge(b, slots[i]).cpu_millis, cores[i], "slot " + String(slots[i]))
    assert_equal(model.load(a, PEAK).cpu_millis, UInt64(90_000))
    assert_equal(model.load(a, H_PLUS).cpu_millis, UInt64(70_000))
    assert_equal(model.load(b, PEAK).cpu_millis, UInt64(60_000))
    var scorer = Scorer.new(ScoreConfig.default())
    var key_a = scorer.key(model, a)
    var key_b = scorer.key(model, b)
    assert_true(key_a.slack() > 0, "a is over at minute 10")
    assert_true(key_b.slack() == 0)
    var candidates = List[WorkerId]()
    candidates.append(a.copy())
    candidates.append(b.copy())
    var ranked = Scorer.new(ScoreConfig.default())
    assert_true(ranked.choose(model, candidates).value() == b)
    assert_equal(ranked.evaluations(), UInt64(2 * 2 * SLOTS))

    var before = load_counters(r.s)
    var started = r.tick()
    assert_true(started[0].worker == b, "the scheduler chose as the view's figures do")
    var spent = load_counters(r.s).score_evaluations - before.score_evaluations
    assert_equal(spent, ranked.evaluations())


def main() raises:
    test_a_late_peak_keeps_a_curved_lease_off_the_host_that_is_over_then()
    test_a_peak_past_the_horizon_keeps_a_lease_off_the_host_that_is_over_then()
    test_a_flat_twin_of_the_same_size_goes_to_the_tighter_host()
    test_the_score_reads_the_figures_the_view_gives()
    print("test_score_profiles: PASS")
