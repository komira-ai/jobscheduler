# =============================================================================
# test_sim_aa_whole_node_exclusion_a.mojo: sim aa, whole-node exclusion comes
# before the predicate and before the score. A worker marked for a drain, or held
# for a whole-machine request, takes no small action even when it is the best fit
# by a wide margin, and the score is never evaluated for it.
#
# The port of the first five tests of
# crates/js-sched/tests/sim_aa_whole_node_exclusion.rs:
# a_draining_worker_takes_no_small_action_and_is_not_scored,
# a_worker_that_is_not_serving_takes_no_small_action_and_is_not_scored,
# an_action_exclusive_on_one_worker_is_still_scored_over_the_others,
# a_worker_held_for_a_whole_machine_request_takes_no_small_action_and_is_not_scored
# and when_every_other_worker_is_infeasible_the_action_waits. The other three, the
# demand bounds with the order and the hashes changed, are in
# test_sim_aa_whole_node_exclusion_b.mojo.
#
# Exercises: the exclusion of marked workers before the predicate and before
# scoring.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; a worker's
# mark is an integer of `MARK_*` named by `mark_name`; the loops over marks are
# loops over integers.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.counters import Prediction
from js_sched.input import Event
from js_sched.scheduler.view import load_counters, reservation
from js_sched.score import EVALUATIONS_PER_WORKER
from js_sched.testing_load import GIB, Rig, caps, w, warm
from js_sched.testing_score_pool import on
from js_types.sched import FarmTime, LeaseKind, NodePhase, OperationId, Resources, StartLease

# How a worker is marked.
# A drain with a deadline far off.
comptime MARK_DRAIN: Int = 0
# Held for a whole-machine request queued ahead of the small actions.
comptime MARK_RESERVED: Int = 1
# Not serving: it reports memory pressure, so it takes no new lease and keeps its
# own.
comptime MARK_PRESSURE: Int = 2
# Not serving: its cleanup failed and it is quarantined.
comptime MARK_QUARANTINE: Int = 3

# Three one-core leases: room for more.
comptime FEW_COUNT: Int = 3
comptime FEW_CPU: UInt64 = 1_000
# Four leases of 2.1 cores: 8.4 cores, and a half core more is over the 8.8 cap.
comptime FULL_COUNT: Int = 4
comptime FULL_CPU: UInt64 = 2_100
comptime SMALL_CPU: UInt64 = 500
comptime SMALL_MEMORY: UInt64 = 2 * GIB


def mark_name(mark: Int) -> String:
    """The name of `mark` for a failure message."""
    if mark == MARK_DRAIN:
        return "Drain"
    if mark == MARK_RESERVED:
        return "Reserved"
    if mark == MARK_PRESSURE:
        return "Pressure"
    return "Quarantine"


def _node() -> Resources:
    return Resources.new(8_000, 32 * GIB)


def _phase(mark: Int) -> NodePhase:
    if mark == MARK_PRESSURE:
        return NodePhase.MemoryPressure()
    if mark == MARK_QUARANTINE:
        return NodePhase.Quarantined("cleanup failed")
    return NodePhase.Serving()


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _is_only(starts: List[StartLease], worker: String, count: Int) -> Bool:
    var names = on(starts)
    if len(names) != count:
        return False
    for n in names:
        if n != worker:
            return False
    return True


def _place(
    mut r: Rig, worker: String, outs: List[String], count: Int, cpu: UInt64, memory: UInt64
) raises -> List[StartLease]:
    for other in outs:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(count):
        _ = r.action(cpu, GIB, Optional[Prediction](warm(cpu, memory)))
    var starts = r.tick()
    assert_true(_is_only(starts, worker, count), "forced onto " + worker)
    for other in outs:
        _ = r.feed(Event.Uncordon(w(other)))
    return starts^


struct Fixture(Movable):
    """Three 8-core, 32 GiB workers. `a` holds two one-core leases predicted at 14
    GiB each: it has the fewest leases (no lease has an end known, so every tail is
    unknown and the drain order, which a whole-machine request holds the first of,
    falls to the fewest leases: it holds `a`) and its memory is nearly full, so a
    small action of a core and 2 GiB leaves almost no memory on it and is the
    tightest fit there (a leftover of 2 GiB), where `b` and `c` leave 30 GiB. Its
    future load is the lowest, since two leases are all it holds. `b` and `c` hold
    `others` one-core leases each."""

    var r: Rig
    var a_leases: List[StartLease]
    var b_leases: List[StartLease]
    var head: Optional[OperationId]
    var submitted_at: UInt64

    def __init__(out self, var r: Rig, var a_leases: List[StartLease], var b_leases: List[StartLease]):
        self.submitted_at = r.ms // 1_000
        self.r = r^
        self.a_leases = a_leases^
        self.b_leases = b_leases^
        self.head = Optional[OperationId]()

    def small(mut self, count: Int):
        """Submits `count` small actions."""
        for _ in range(count):
            _ = self.r.action(SMALL_CPU, GIB, Optional[Prediction](warm(SMALL_CPU, SMALL_MEMORY)))


def fixture(mark: Int, others_count: Int, others_cpu: UInt64) raises -> Fixture:
    """The three workers, `a` marked as `mark` says."""
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    var whole = caps("container").with_drivers(drivers)
    var r = Rig.on()
    for name in _names("a", "b", "c"):
        r.up_with(name, _node(), whole.copy())
        r.baseline(name)
    var a_leases = _place(r, "a", _names("b", "c"), 2, 1_000, 14 * GIB)
    var b_leases = _place(r, "b", _names("a", "c"), others_count, others_cpu, 0)
    _ = _place(r, "c", _names("a", "b"), others_count, others_cpu, 0)
    var head = Optional[OperationId]()
    if mark == MARK_DRAIN:
        _ = r.feed(Event.Drain(w("a"), FarmTime.from_millis(3_600_000)))
    elif mark == MARK_RESERVED:
        var q = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
        q.resources = _node()
        var op = r.submit(q^)
        head = Optional[OperationId](op)
        # The first round after it holds the worker.
        assert_equal(len(r.round(1_000)), 0)
        var held = reservation(r.s, op)
        assert_true(Bool(held) and held.value() == w("a"))
    else:
        _ = r.feed(Event.Phase(w("a"), _phase(mark)))
    var out = Fixture(r^, a_leases^, b_leases^)
    out.head = head^
    return out^


def _few(mark: Int) raises -> Fixture:
    return fixture(mark, FEW_COUNT, FEW_CPU)


def _full(mark: Int) raises -> Fixture:
    return fixture(mark, FULL_COUNT, FULL_CPU)


def _stream_stays_off_a(mut f: Fixture, label: String) raises:
    """Five rounds of two small actions: none goes to `a`, the score is evaluated
    for `b` and `c` alone, and `a` holds what it held."""
    var before = load_counters(f.r.s).score_evaluations
    var placed = UInt64(0)
    for _ in range(5):
        f.small(2)
        var starts = f.r.round(1_000)
        assert_equal(len(starts), 2, label)
        for n in on(starts):
            assert_true(n != "a", label + ": went to a")
        placed += UInt64(len(starts))
    var evaluations = load_counters(f.r.s).score_evaluations - before
    assert_equal(evaluations, placed * 2 * EVALUATIONS_PER_WORKER, label + ": b and c")
    assert_equal(len(f.r.held("a")), 2, label + ": a holds what it held")


def test_a_draining_worker_takes_no_small_action_and_is_not_scored() raises:
    # Shows (draining worker): worker `a`, with the lowest future load and the
    # tightest fit, is marked for a drain while a stream of small actions arrives,
    # two a round for five rounds. No action goes to it, and the score is
    # evaluated for `b` and `c` alone: 64 evaluations for each of them for each
    # action, none for `a`. Without the mark the first action goes to `a` (checked
    # on a copy of the setup), so the exclusion is what keeps it off.
    #
    # The stream without the mark goes to `a`.
    var open = _few(MARK_DRAIN)
    _ = open.r.feed(Event.Uncordon(w("a")))
    open.small(1)
    assert_true(_is_only(open.r.round(1_000), "a", 1))

    var f = _few(MARK_DRAIN)
    _stream_stays_off_a(f, "drain")


def test_a_worker_that_is_not_serving_takes_no_small_action_and_is_not_scored() raises:
    # Shows (worker not serving): `a`, the tightest fit with the lowest future
    # load, reports memory pressure, and in a second run is quarantined. It is no
    # cordon and no reservation: only its phase is not `Serving`. No small action
    # goes to it, the score is evaluated for `b` and `c` alone, and once `a`
    # reports `Serving` again the first action goes to it (so the phase is what
    # keeps it off).
    for mark in range(MARK_PRESSURE, MARK_QUARANTINE + 1):
        var open = _few(mark)
        _ = open.r.feed(Event.Phase(w("a"), NodePhase.Serving()))
        open.small(1)
        assert_true(_is_only(open.r.round(1_000), "a", 1), mark_name(mark) + ": serving again")

        var f = _few(mark)
        _stream_stays_off_a(f, mark_name(mark))


def test_an_action_exclusive_on_one_worker_is_still_scored_over_the_others() raises:
    # Shows (mixed pool): an action that books a small worker's whole memory owns
    # that worker (`s`, 8 GiB) but only a quarter of each large one (`l1`, `l2`, 32
    # GiB), and all three pass the predicate. The score ranks the two workers it
    # would share: the action goes to one of them, 64 evaluations for each of the
    # two and none for `s`. A request of a large worker's whole memory is
    # exclusive on all three, is not scored, and goes by the least loaded rule.
    var r = Rig.on()
    r.up("s", Resources.new(8_000, 8 * GIB))
    r.up("l1", Resources.new(8_000, 32 * GIB))
    r.up("l2", Resources.new(8_000, 32 * GIB))
    var before = load_counters(r.s).score_evaluations
    _ = r.action(500, 8 * GIB, Optional[Prediction](warm(500, GIB)))
    var starts = r.round(1_000)
    assert_equal(len(starts), 1)
    assert_true(starts[0].worker.as_str() != "s", "went to s")
    assert_equal(
        load_counters(r.s).score_evaluations - before,
        2 * EVALUATIONS_PER_WORKER,
        "l1 and l2 alone",
    )

    before = load_counters(r.s).score_evaluations
    _ = r.action(500, 32 * GIB, Optional[Prediction](warm(500, GIB)))
    assert_equal(len(r.round(1_000)), 1)
    assert_equal(load_counters(r.s).score_evaluations, before, "not scored")


def test_a_worker_held_for_a_whole_machine_request_takes_no_small_action_and_is_not_scored() raises:
    # Shows (worker held for a whole-machine request): `a`, the tightest fit with
    # the lowest future load, is held for a whole-machine request queued ahead of
    # the stream. Two small actions arrive each round; none goes to `a`, the score
    # is evaluated for `b` and `c` alone, and the whole-machine request starts on
    # `a` in the first round after the last lease on `a` ends, which is within the
    # reservation bound (the longest remaining lease at reservation plus one
    # round).
    var f = _few(MARK_RESERVED)
    var head = f.head.value()
    # The longest lease on `a` ends four ticks after the reservation.
    var ends_at = f.submitted_at + 4
    var before = load_counters(f.r.s).score_evaluations
    var placed = UInt64(0)
    var started = False
    var started_at = UInt64(0)
    var small_on_a = 0
    for _ in range(8):
        f.small(2)
        if f.r.ms // 1_000 + 1 == ends_at:
            for lease in f.a_leases:
                f.r.finish(lease)
        var starts = f.r.round(1_000)
        for s in starts:
            if s.operation == head:
                assert_equal(s.worker.as_str(), "a")
                started = True
                started_at = f.r.ms // 1_000
            else:
                placed += 1
                if s.worker.as_str() == "a":
                    small_on_a += 1
        if started:
            break
    assert_equal(small_on_a, 0, "no small action on the held worker")
    assert_true(started, "the whole-machine request starts")
    assert_true(
        started_at <= ends_at + 1,
        "started at " + String(started_at) + ", the last lease ended at " + String(ends_at),
    )
    assert_true(started_at >= ends_at, "not before `a` was empty")
    # Every small action was scored over `b` and `c`; the round that started the
    # whole-machine request scored its smalls over `b` and `c` as well.
    var evaluations = load_counters(f.r.s).score_evaluations - before
    assert_equal(evaluations, placed * 2 * EVALUATIONS_PER_WORKER)
    assert_true(placed >= 8, "the stream went on meanwhile: " + String(placed))


def test_when_every_other_worker_is_infeasible_the_action_waits() raises:
    # Shows: if every other worker is infeasible the small action waits. `b` and
    # `c` each hold 8.4 cores in four leases (full for another half core), `a` is
    # marked and would take it; for a drain and for a held worker the action is not
    # started, nothing is evaluated, and it is placed on `b` as soon as a lease
    # there ends (one worker left: nothing scored).
    for mark in range(MARK_DRAIN, MARK_RESERVED + 1):
        var label = mark_name(mark)
        var f = _full(mark)
        var before = load_counters(f.r.s).score_evaluations
        f.small(1)
        for _ in range(3):
            assert_equal(len(f.r.round(1_000)), 0, label + ": waits")
        assert_equal(load_counters(f.r.s).score_evaluations, before, label)
        assert_equal(len(f.r.held("a")), 2, label + ": nothing went to a")
        f.r.finish(f.b_leases[0])
        var starts = f.r.round(1_000)
        assert_true(_is_only(starts, "b", 1), label)
        assert_equal(load_counters(f.r.s).score_evaluations, before, label)


def main() raises:
    test_a_draining_worker_takes_no_small_action_and_is_not_scored()
    test_a_worker_that_is_not_serving_takes_no_small_action_and_is_not_scored()
    test_an_action_exclusive_on_one_worker_is_still_scored_over_the_others()
    test_a_worker_held_for_a_whole_machine_request_takes_no_small_action_and_is_not_scored()
    test_when_every_other_worker_is_infeasible_the_action_waits()
    print("test_sim_aa_whole_node_exclusion_a: PASS")
