# =============================================================================
# test_cpu_judged.mojo: leaving the CPU of an operation on some workers to the
# caller (`set_cpu_judged`): a placer that packs CPU curves slot by slot makes
# the CPU check itself, so the scheduler makes none of its own there, while memory
# and every other check stay. Logical time only.
#
# The port of crates/js-sched/tests/cpu_judged.rs: the tests
# a_worker_full_of_cpu_takes_the_lease_once_the_caller_judges_it,
# a_judged_worker_is_still_refused_by_memory,
# a_worker_the_map_does_not_name_is_still_refused_by_cpu,
# an_empty_map_restores_the_cpu_test,
# the_horizon_cpu_test_is_skipped_on_a_judged_worker,
# without_load_admission_only_a_judged_worker_skips_the_booked_cpu_sum,
# the_pack_limit_follows_the_figures_given and the_cpu_curve_kind_has_its_name.
#
# Differences from the Rust tests: the map of judged workers is an
# `OrderedMap[WorkerId, UInt64]`; the scheduler's methods are free functions of
# `js_sched.scheduler.*`; the rig is `js_sched.testing_load`.
#
# Catches: a hook that names a worker and is not read by the load predicate's flat
# CPU inequality; a refusal that carries on after the worker is named; a hook that
# skips the whole predicate, memory included, or the flat-memory guard; a hook read
# as covering every worker of the operation; a second call that adds to the first,
# or an empty map read as every worker; a hook read at minute 0 only; a hook that
# skips the booked sum on every worker or on none; a pack limit still reading the
# bookings' sum.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.input import Event
from js_sched.ordered import OrderedMap
from js_sched.refusal import HostRefusal, Refusal, RefusalKind, Refusals
from js_sched.scheduler.gate_ops import set_cpu_judged
from js_sched.scheduler.view import booked, load_counters, take_refusals
from js_sched.testing_load import GIB, Rig, holding_busy_at, quiet_busy_at, w, warm
from js_types.sched import OperationId, Resources, WorkerId


def _node() -> Resources:
    """An 8-core worker with 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def _wide() -> Resources:
    """A host with cores to spare and 32 GiB."""
    return Resources.new(100_000, 32 * GIB)


def _judged(name: String, cpu: UInt64) -> OrderedMap[WorkerId, UInt64]:
    """The worker `name` with its figure, as the hook takes it."""
    var out = OrderedMap[WorkerId, UInt64]()
    out.insert(w(name), cpu)
    return out^


def _judged2(a: String, a_cpu: UInt64, b: String, b_cpu: UInt64) -> OrderedMap[WorkerId, UInt64]:
    var out = OrderedMap[WorkerId, UInt64]()
    out.insert(w(a), a_cpu)
    out.insert(w(b), b_cpu)
    return out^


def _only(refusals: Refusals) raises -> HostRefusal:
    """The one refusal in `refusals`, nothing dropped."""
    assert_equal(refusals.dropped, UInt64(0))
    assert_equal(len(refusals.kept), 1)
    return refusals.kept[0].copy()


def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    """A refusal of `kind` with no measurement."""
    return Refusal.of(kind, counted, new, limit)


def _fill(mut r: Rig, worker: String, others: List[String], count: Int, cpu: UInt64) raises:
    """Fills `worker` with `count` actions of `cpu` millicores, the other
    workers cordoned for the rounds so the placement is forced there."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    for _ in range(count):
        _ = r.action(cpu, GIB, Optional(warm(cpu, 0)))
    var placed = r.tick()
    assert_equal(len(placed), count)
    for s in placed:
        assert_true(s.worker.as_str() == worker)
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _full_of_cpu(mut r: Rig) raises -> OperationId:
    """A host `a` whose four leases of two cores fill it to its CPU limit
    (8 800 m), and the operation of a fifth, queued."""
    r.up("a", _node())
    _fill(r, "a", List[String](), 4, 2_000)
    return r.action(2_000, GIB, Optional(warm(2_000, 0)))


def test_a_worker_full_of_cpu_takes_the_lease_once_the_caller_judges_it() raises:
    var r = Rig.on()
    var op = _full_of_cpu(r)
    assert_equal(len(r.tick()), 0)
    assert_true(
        _only(take_refusals(r.s)).refusal == _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800)
    )
    set_cpu_judged(r.s, op, _judged("a", 10_000))
    var started = r.tick()
    assert_equal(len(started), 1)
    assert_true(started[0].worker == w("a"))
    assert_true(take_refusals(r.s) == Refusals())
    # Only the first round.
    assert_equal(load_counters(r.s).refused_cpu, UInt64(1))


def test_a_judged_worker_is_still_refused_by_memory() raises:
    var r = Rig.on()
    r.up("a", Resources.new(100_000, 8 * GIB))
    _ = r.action(1_000, GIB, Optional(warm(1_000, 8 * GIB)))
    assert_equal(len(r.tick()), 1)
    var op = r.action(1_000, GIB, Optional(warm(1_000, 4 * GIB)))
    set_cpu_judged(r.s, op, _judged("a", 2_000))
    assert_equal(len(r.tick()), 0)
    assert_true(
        _only(take_refusals(r.s)).refusal
        == _refusal(RefusalKind.PredictedMemory, 8 * GIB, 4 * GIB, 8 * GIB)
    )

    var config = LoadConfig()
    config.s_mem_permille = 500
    var r2 = Rig(config)
    r2.up("a", _wide())
    _ = r2.action(1_000, GIB, Optional(warm(1_000, 20 * GIB)))
    assert_equal(len(r2.tick()), 1)
    var op2 = r2.action(1_000, GIB, Optional(warm(1_000, 16 * GIB)))
    set_cpu_judged(r2.s, op2, _judged("a", 2_000))
    assert_equal(len(r2.tick()), 0)
    assert_true(
        _only(take_refusals(r2.s)).refusal
        == _refusal(RefusalKind.BookedMemory, 20 * GIB, 16 * GIB, 32 * GIB)
    )


def test_a_worker_the_map_does_not_name_is_still_refused_by_cpu() raises:
    for pass_ in range(2):
        var named = String("a")
        var other = String("b")
        if pass_ == 1:
            named = "b"
            other = "a"
        var r = Rig.on()
        r.up("a", _node())
        r.up("b", _node())
        _fill(r, "a", _names("b"), 4, 2_000)
        _fill(r, "b", _names("a"), 4, 2_000)
        var op = r.action(2_000, GIB, Optional(warm(2_000, 0)))
        set_cpu_judged(r.s, op, _judged(named, 10_000))
        var started = r.tick()
        assert_equal(len(started), 1)
        assert_true(started[0].worker == w(named))
        var refused = _only(take_refusals(r.s))
        assert_true(refused.worker == w(other))
        assert_true(refused.refusal == _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800))


def test_an_empty_map_restores_the_cpu_test() raises:
    var r = Rig.on()
    var op = _full_of_cpu(r)
    set_cpu_judged(r.s, op, _judged("a", 10_000))
    set_cpu_judged(r.s, op, OrderedMap[WorkerId, UInt64]())
    assert_equal(len(r.tick()), 0)
    assert_true(
        _only(take_refusals(r.s)).refusal == _refusal(RefusalKind.Cpu, 8_000, 2_000, 8_800)
    )
    set_cpu_judged(r.s, op, _judged("b", 1))
    # A map that names another worker.
    assert_equal(len(r.tick()), 0)
    set_cpu_judged(r.s, op, _judged("a", 1))
    assert_equal(len(r.tick()), 1)


def test_the_horizon_cpu_test_is_skipped_on_a_judged_worker() raises:
    var r = holding_busy_at(5, 14)
    r.set_curve("same", quiet_busy_at(5, 14), 5)
    var op = r.keyed("same", 1_000, 8 * GIB, warm(20_000, GIB))
    assert_equal(len(r.tick()), 0)
    var refused = _only(take_refusals(r.s))
    assert_true(refused.refusal.kind == RefusalKind.Cpu)
    assert_equal(refused.refusal.counted, UInt64(90_000))
    assert_equal(refused.refusal.new, UInt64(90_000))
    assert_equal(refused.refusal.limit, UInt64(110_000))
    set_cpu_judged(r.s, op, _judged("a", 100_000))
    assert_equal(len(r.tick()), 1)
    assert_true(take_refusals(r.s) == Refusals())


def test_without_load_admission_only_a_judged_worker_skips_the_booked_cpu_sum() raises:
    for pass_ in range(2):
        var named = String("a")
        var other = String("b")
        if pass_ == 1:
            named = "b"
            other = "a"
        var config = LoadConfig()
        config.mode = PlacementLoad.Off
        var r = Rig(config)
        r.up("a", _node())
        r.up("b", _node())
        _fill(r, "a", _names("b"), 1, 6_000)
        _fill(r, "b", _names("a"), 1, 6_000)
        var op = r.action(4_000, GIB)
        # No worker has the cores booked-free.
        assert_equal(len(r.tick()), 0)
        set_cpu_judged(r.s, op, _judged(named, 10_000))
        var started = r.tick()
        assert_equal(len(started), 1)
        assert_true(started[0].worker == w(named))
        assert_equal(booked(r.s, w(named)).value().cpu_millis, UInt64(10_000))
        assert_equal(booked(r.s, w(other)).value().cpu_millis, UInt64(6_000))


def test_the_pack_limit_follows_the_figures_given() raises:
    for pass_ in range(2):
        var heavy = String("a")
        var light = String("b")
        if pass_ == 1:
            heavy = "b"
            light = "a"
        var r = Rig.on()
        r.up("a", Resources.new(20_000, 64 * GIB))
        r.up("b", Resources.new(20_000, 64 * GIB))
        _fill(r, heavy, _names(light), 17, 1_000)
        _fill(r, light, _names(heavy), 6, 1_000)
        var op = r.action(1_000, GIB, Optional(warm(1_000, 0)))
        set_cpu_judged(r.s, op, _judged2(heavy, 2_000, light, 15_000))
        var started = r.tick()
        assert_equal(len(started), 1)
        assert_true(started[0].worker == w(heavy))
    # Control: with no figure given, the sums choose the lighter worker.
    var r2 = Rig.on()
    r2.up("a", Resources.new(20_000, 64 * GIB))
    r2.up("b", Resources.new(20_000, 64 * GIB))
    _fill(r2, "a", _names("b"), 17, 1_000)
    _fill(r2, "b", _names("a"), 6, 1_000)
    _ = r2.action(1_000, GIB, Optional(warm(1_000, 0)))
    var control = r2.tick()
    assert_true(control[0].worker == w("b"))


def test_the_cpu_curve_kind_has_its_name() raises:
    assert_equal(String(RefusalKind.CpuCurve.as_str()), "cpu-curve")
    assert_true(RefusalKind.all()[4] == RefusalKind.CpuCurve)


def main() raises:
    test_a_worker_full_of_cpu_takes_the_lease_once_the_caller_judges_it()
    test_a_judged_worker_is_still_refused_by_memory()
    test_a_worker_the_map_does_not_name_is_still_refused_by_cpu()
    test_an_empty_map_restores_the_cpu_test()
    test_the_horizon_cpu_test_is_skipped_on_a_judged_worker()
    test_without_load_admission_only_a_judged_worker_skips_the_booked_cpu_sum()
    test_the_pack_limit_follows_the_figures_given()
    test_the_cpu_curve_kind_has_its_name()
    print("test_cpu_judged: PASS")
