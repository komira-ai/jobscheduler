# =============================================================================
# test_load_score.mojo: the score that chooses among the workers the load
# predicate admits, through the scheduler's inputs.
#
# The port of crates/js-sched/tests/load_score.rs: the tests
# a_lease_goes_to_the_fuller_worker_that_fits,
# a_worker_the_predicate_refuses_is_not_scored,
# evaluations_are_the_feasible_workers_times_64_per_request,
# one_worker_left_is_taken_without_scoring, whole_node_leases_bypass_scoring,
# a_key_is_kept_to_its_share_of_a_worker, a_fallback_worker_loses_to_a_fresh_one,
# a_worker_measured_above_its_predictions_loses and
# the_public_least_loaded_rule_ranks_by_share_then_leases.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; the
# scheduler's methods are free functions of `js_sched.scheduler.*`; `least_loaded`
# takes a list of `LoadedWorker`; the key-share test builds its configuration with
# `LoadConfig.apply_flag`, which raises a `FlagError`.
#
# Catches: a lease placed on the least loaded worker rather than the tightest fit;
# a worker the predicate refused scored; evaluations counted for a cordoned or
# refusing worker or for a request with one worker left; a whole-node lease scored;
# a key placed past its share of a worker, or a share that cannot be raised; a
# fallback worker preferred to a fresh one; a worker measured above its predictions
# preferred; `least_loaded` ranking by anything but the larger share, then the
# lease count, taking the last of equals, or answering for no candidate.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.load import Load, LoadedWorker, least_loaded
from js_sched import EVALUATIONS_PER_WORKER
from js_sched.scheduler.view import load_counters, load_view, set_cost
from js_sched.testing_load import GIB, Rig, w, warm
from js_types.sched import LeaseKind, Resources, StartLease, WorkKey


def _node() -> Resources:
    return Resources.new(8_000, 32 * GIB)


def _all_on(starts: List[StartLease], worker: String, count: Int) -> Bool:
    """Whether `starts` are `count` leases, each on `worker`."""
    if len(starts) != count:
        return False
    for s in starts:
        if s.worker != w(worker):
            return False
    return True


def _keyed(mut r: Rig, class_: String, cpu: UInt64) raises:
    """An action of `cpu` millicores predicted the same, of the key `class_`. It
    is not joinable, so two of one key run side by side as a fan-out does."""
    var request = r.request(LeaseKind.Action, cpu, 4 * GIB)
    request.key = WorkKey.new(class_, "x")
    request.do_not_cache = True
    var op = r.submit(request^)
    set_cost(r.s, op, warm(cpu, 0))


def _load(mut r: Rig, worker: String, others: List[String], count: Int) raises:
    """Loads `worker` with `count` one-core actions by cordoning the others for
    the round."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(count):
        _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), worker, count))
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def _others(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def test_a_lease_goes_to_the_fuller_worker_that_fits() raises:
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    _load(r, "a", _others("b"), 3)
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), "a", 1))


def test_a_worker_the_predicate_refuses_is_not_scored() raises:
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    _load(r, "a", _others("b"), 8)
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), "b", 1))
    assert_equal(load_counters(r.s).score_evaluations, UInt64(0))


def test_evaluations_are_the_feasible_workers_times_64_per_request() raises:
    assert_equal(EVALUATIONS_PER_WORKER, UInt64(64))
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    r.up("c", _node())
    r.up("d", _node())
    # `d` is full for a one-core lease; `c` is cordoned.
    _load(r, "d", _others("a", "b", "c"), 8)
    _ = r.feed(Event.Cordon(w("c")))
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_equal(len(r.tick()), 1)
    var c = load_counters(r.s)
    assert_equal(c.score_evaluations, UInt64(2 * 64))  # a and b only
    assert_equal(c.scored, UInt64(1))
    # Three requests in one round: the placed lease changes the figures, but the
    # count is still two scored workers per request.
    for _ in range(3):
        _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_equal(len(r.tick()), 3)
    assert_equal(load_counters(r.s).score_evaluations, UInt64((2 + 3 * 2) * 64))


def test_one_worker_left_is_taken_without_scoring() raises:
    var r = Rig.on()
    r.up("a", _node())
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), "a", 1))
    assert_equal(load_counters(r.s).score_evaluations, UInt64(0))
    assert_equal(load_counters(r.s).scored, UInt64(0))


def test_whole_node_leases_bypass_scoring() raises:
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    _load(r, "a", _others("b"), 2)
    var evaluations = load_counters(r.s).score_evaluations
    _ = r.action(1_000, 32 * GIB, Optional(warm(1_000, 0)))
    # The less loaded worker.
    assert_true(_all_on(r.tick(), "b", 1))
    var q = r.request(LeaseKind.WholeMachine, 8_000, 32 * GIB)
    q.resources = _node()
    _ = r.submit(q^)
    _ = r.tick()
    assert_equal(load_counters(r.s).score_evaluations, evaluations)


def _key_is_kept_to_its_share(share: String, want: String) raises:
    var cfg = LoadConfig()
    cfg.apply_flag("--placement-key-share", share)
    var r = Rig(cfg)
    r.up("a", _node())
    r.up("b", _node())
    _ = r.feed(Event.Cordon(w("b")))
    _keyed(r, "fan", 1_000)
    assert_true(_all_on(r.tick(), "a", 1))
    _ = r.feed(Event.Uncordon(w("b")))
    _keyed(r, "fan", 1_500)
    assert_true(_all_on(r.tick(), want, 1))
    # Neither choice was a concentrated worker.
    assert_equal(load_counters(r.s).chose_concentrated, UInt64(0))


def test_a_key_is_kept_to_its_share_of_a_worker() raises:
    _key_is_kept_to_its_share("25", "b")
    _key_is_kept_to_its_share("100", "a")


def test_a_fallback_worker_loses_to_a_fresh_one() raises:
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    _load(r, "a", _others("b"), 2)
    _load(r, "b", _others("a"), 2)
    # Two windows of readings for `b` only, covering its leases at a quarter of a core
    # each: `b` is charged by measurement (its cpu is lower), `a` by prediction.
    var covered = r.held("b")
    r.window("b", 500, GIB, covered)
    r.window("b", 500, GIB, covered)
    var a = load_view(r.s, w("a")).value().copy()
    var b = load_view(r.s, w("b")).value().copy()
    assert_true(a.fallback and not b.fallback)
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), "b", 1))


def test_a_worker_measured_above_its_predictions_loses() raises:
    var r = Rig.on()
    r.up("a", _node())
    r.up("b", _node())
    _load(r, "a", _others("b"), 2)
    _load(r, "b", _others("a"), 2)
    var held_a = r.held("a")
    var held_b = r.held("b")
    for _ in range(2):
        r.window("a", 2_500, GIB, held_a)
        r.window("b", 2_000, GIB, held_b)
    assert_false(load_view(r.s, w("a")).value().fallback)
    assert_false(load_view(r.s, w("b")).value().fallback)
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 0)))
    assert_true(_all_on(r.tick(), "b", 1))
    assert_equal(load_counters(r.s).chose_distrusted, UInt64(0))


def _ranked(name: String, load: Load) -> LoadedWorker:
    return LoadedWorker(worker=w(name), load=load)


def test_the_public_least_loaded_rule_ranks_by_share_then_leases() raises:
    var small = Resources.new(4_000, 16 * GIB)
    var large = Resources.new(16_000, 64 * GIB)
    # `a` holds 2 of 4 cores, `b` 4 of 16, `c` 4 of 16 in more leases.
    var held = Resources.new(2_000, 0)
    var held_large = Resources.new(4_000, 0)
    var ranked = List[LoadedWorker]()
    ranked.append(_ranked("a", Load.new(held, small, 2)))
    ranked.append(_ranked("b", Load.new(held_large, large, 4)))
    ranked.append(_ranked("c", Load.new(held_large, large, 5)))
    # The smaller share.
    assert_true(least_loaded(ranked).value() == w("b"))
    var tail = List[LoadedWorker]()
    tail.append(ranked[2].copy())
    assert_true(least_loaded(tail).value() == w("c"))
    var tied = List[LoadedWorker]()
    tied.append(_ranked("a", Load.new(held_large, large, 4)))
    tied.append(_ranked("b", Load.new(held_large, large, 4)))
    # The first of equals.
    assert_true(least_loaded(tied).value() == w("a"))
    # Memory 0.5 below CPU 0.75.
    var memory = List[LoadedWorker]()
    memory.append(_ranked("a", Load.new(Resources.new(0, 8 * GIB), small, 1)))
    memory.append(_ranked("b", Load.new(Resources.new(3_000, 0), small, 1)))
    assert_true(least_loaded(memory).value() == w("a"))
    assert_false(Bool(least_loaded(List[LoadedWorker]())))


def main() raises:
    test_a_lease_goes_to_the_fuller_worker_that_fits()
    test_a_worker_the_predicate_refuses_is_not_scored()
    test_evaluations_are_the_feasible_workers_times_64_per_request()
    test_one_worker_left_is_taken_without_scoring()
    test_whole_node_leases_bypass_scoring()
    test_a_key_is_kept_to_its_share_of_a_worker()
    test_a_fallback_worker_loses_to_a_fresh_one()
    test_a_worker_measured_above_its_predictions_loses()
    test_the_public_least_loaded_rule_ranks_by_share_then_leases()
    print("test_load_score: PASS")
