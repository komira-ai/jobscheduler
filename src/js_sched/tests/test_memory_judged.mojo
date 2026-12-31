# =============================================================================
# test_memory_judged.mojo: leaving the memory tests of an operation on some
# workers to the caller (`set_memory_judged`): the scheduler makes neither the
# load predicate's memory inequality nor the flat memory guard there, while CPU and
# every other check stay. Logical time only.
#
# The port of crates/js-sched/tests/memory_judged.rs: the tests
# a_judged_worker_takes_what_its_predicted_memory_would_refuse,
# the_horizon_memory_test_is_skipped_on_a_judged_worker,
# a_judged_worker_takes_what_the_flat_memory_guard_would_refuse,
# an_unjudged_worker_or_operation_is_still_refused_by_memory,
# an_empty_set_restores_the_memory_tests, a_judged_worker_is_still_refused_by_cpu
# and the_memory_curve_kind_has_its_name.
#
# Differences from the Rust tests: the set of judged workers is a sorted list of
# `WorkerId`; the scheduler's methods are free functions of `js_sched.scheduler.*`;
# the rig is `js_sched.testing_load`.
#
# Catches: a hook that is not read by the load predicate's flat memory inequality,
# read on the flat path only, or that skips the flat memory guard, the whole
# predicate or CPU; a set read as covering every worker or every operation; a
# second call that adds to the first, or an empty set read as every worker; a kind
# left out of `ALL`, or spelled otherwise in logs and metrics.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.ordered import set_insert
from js_sched.refusal import HostRefusal, RefusalKind, Refusals
from js_sched.scheduler.gate_ops import set_memory_judged
from js_sched.scheduler.view import take_refusals
from js_sched.testing_load import GIB, Rig, holding_busy_at, w, warm
from js_types.sched import OperationId, Resources, WorkerId


def _named(name: String) -> List[WorkerId]:
    """The worker `name`, as the hook takes it."""
    var out = List[WorkerId]()
    _ = set_insert(out, w(name))
    return out^


def _only(refusals: Refusals) raises -> HostRefusal:
    """The one refusal in `refusals`, nothing dropped."""
    assert_equal(refusals.dropped, UInt64(0))
    assert_equal(len(refusals.kept), 1)
    return refusals.kept[0].copy()


def _full_of_memory(mut r: Rig) raises -> OperationId:
    """A host `a` of 8 GiB holding one action predicted at 8 GiB, and the
    operation of a second, predicted at 4 GiB, queued: the flat path of the
    predicate refuses it for predicted memory."""
    r.up("a", Resources.new(100_000, 8 * GIB))
    _ = r.action(1_000, GIB, Optional(warm(1_000, 8 * GIB)))
    assert_equal(len(r.tick()), 1)
    return r.action(1_000, GIB, Optional(warm(1_000, 4 * GIB)))


def _booked_rig() -> Rig:
    var config = LoadConfig()
    config.s_mem_permille = 500
    return Rig(config)


def _full_of_booked_memory(mut r: Rig) raises -> OperationId:
    """A host `a` of 32 GiB with a memory slack of 50% holding one action
    predicted at 20 GiB, and the operation of a second predicted at 16 GiB: the
    predicate passes it and the flat memory guard refuses it."""
    r.up("a", Resources.new(100_000, 32 * GIB))
    _ = r.action(1_000, GIB, Optional(warm(1_000, 20 * GIB)))
    assert_equal(len(r.tick()), 1)
    return r.action(1_000, GIB, Optional(warm(1_000, 16 * GIB)))


def test_a_judged_worker_takes_what_its_predicted_memory_would_refuse() raises:
    var r = Rig.on()
    var op = _full_of_memory(r)
    assert_equal(len(r.tick()), 0)
    var refused = _only(take_refusals(r.s)).refusal
    assert_true(refused.kind == RefusalKind.PredictedMemory)
    assert_equal(refused.counted, 8 * GIB)
    assert_equal(refused.new, 4 * GIB)
    assert_equal(refused.limit, 8 * GIB)
    set_memory_judged(r.s, op, _named("a"))
    var started = r.tick()
    assert_equal(len(started), 1)
    assert_true(started[0].worker == w("a"))
    assert_true(take_refusals(r.s) == Refusals())


def test_the_horizon_memory_test_is_skipped_on_a_judged_worker() raises:
    var r = holding_busy_at(5, 14)
    var op = r.keyed("big", 1_000, 8 * GIB, warm(1_000, 64 * GIB))
    assert_equal(len(r.tick()), 0)
    var refused = _only(take_refusals(r.s)).refusal
    assert_true(refused.kind == RefusalKind.PredictedMemory)
    assert_equal(refused.new, 64 * GIB)
    assert_equal(refused.limit, 64 * GIB)
    set_memory_judged(r.s, op, _named("a"))
    assert_equal(len(r.tick()), 1)
    assert_true(take_refusals(r.s) == Refusals())


def test_a_judged_worker_takes_what_the_flat_memory_guard_would_refuse() raises:
    var r = _booked_rig()
    var op = _full_of_booked_memory(r)
    assert_equal(len(r.tick()), 0)
    var refused = _only(take_refusals(r.s)).refusal
    assert_true(refused.kind == RefusalKind.BookedMemory)
    assert_equal(refused.counted, 20 * GIB)
    assert_equal(refused.new, 16 * GIB)
    assert_equal(refused.limit, 32 * GIB)
    set_memory_judged(r.s, op, _named("a"))
    assert_equal(len(r.tick()), 1)
    assert_true(take_refusals(r.s) == Refusals())


def test_an_unjudged_worker_or_operation_is_still_refused_by_memory() raises:
    var r = Rig.on()
    var op = _full_of_memory(r)
    set_memory_judged(r.s, op, _named("b"))
    assert_equal(len(r.tick()), 0)
    assert_true(_only(take_refusals(r.s)).refusal.kind == RefusalKind.PredictedMemory)

    var r2 = _booked_rig()
    var op2 = _full_of_booked_memory(r2)
    set_memory_judged(r2.s, op2, _named("b"))
    assert_equal(len(r2.tick()), 0)
    assert_true(_only(take_refusals(r2.s)).refusal.kind == RefusalKind.BookedMemory)

    # Another operation's set: the second operation here stays refused.
    var r3 = Rig.on()
    var first = _full_of_memory(r3)
    var other = r3.action(1_000, GIB, Optional(warm(1_000, 4 * GIB)))
    assert_true(first != other)
    set_memory_judged(r3.s, first, _named("a"))
    # Only the operation named is placed.
    assert_equal(len(r3.tick()), 1)


def test_an_empty_set_restores_the_memory_tests() raises:
    var r = Rig.on()
    var op = _full_of_memory(r)
    set_memory_judged(r.s, op, _named("a"))
    set_memory_judged(r.s, op, List[WorkerId]())
    assert_equal(len(r.tick()), 0)
    assert_true(_only(take_refusals(r.s)).refusal.kind == RefusalKind.PredictedMemory)
    set_memory_judged(r.s, op, _named("b"))
    # A set that names another worker.
    assert_equal(len(r.tick()), 0)
    set_memory_judged(r.s, op, _named("a"))
    assert_equal(len(r.tick()), 1)


def test_a_judged_worker_is_still_refused_by_cpu() raises:
    var r = Rig.on()
    r.up("a", Resources.new(8_000, 32 * GIB))
    for _ in range(4):
        _ = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    assert_equal(len(r.tick()), 4)
    var op = r.action(2_000, GIB, Optional(warm(2_000, 0)))
    set_memory_judged(r.s, op, _named("a"))
    assert_equal(len(r.tick()), 0)
    assert_true(_only(take_refusals(r.s)).refusal.kind == RefusalKind.Cpu)


def test_the_memory_curve_kind_has_its_name() raises:
    assert_equal(String(RefusalKind.MemoryCurve.as_str()), "memory-curve")
    var all = RefusalKind.all()
    assert_true(all[len(all) - 1] == RefusalKind.MemoryCurve)
    var count = 0
    for kind in all:
        if kind == RefusalKind.MemoryCurve:
            count += 1
    assert_equal(count, 1)


def main() raises:
    test_a_judged_worker_takes_what_its_predicted_memory_would_refuse()
    test_the_horizon_memory_test_is_skipped_on_a_judged_worker()
    test_a_judged_worker_takes_what_the_flat_memory_guard_would_refuse()
    test_an_unjudged_worker_or_operation_is_still_refused_by_memory()
    test_an_empty_set_restores_the_memory_tests()
    test_a_judged_worker_is_still_refused_by_cpu()
    test_the_memory_curve_kind_has_its_name()
    print("test_memory_judged: PASS")
