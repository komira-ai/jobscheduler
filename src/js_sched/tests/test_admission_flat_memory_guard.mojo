# =============================================================================
# test_admission_flat_memory_guard.mojo: the node guard on flat memory holds for
# every admission that adds memory: the sum of the flat memory costs of the leases
# on a worker, with the new lease's, stays within `(1 + d) * C_mem`, whether the
# new lease is charged by a curve or flat (a retry up the memory ladder, a cold
# key, a key with no curve), on a worker charged by measurement or by prediction
# alone.
#
# The port of crates/js-sched/tests/admission_flat_memory_guard.rs under its Rust
# names: a_flat_retry_beside_a_curved_lease_waits_for_it,
# the_same_pair_in_the_other_order_gives_the_same_outcome,
# a_cold_key_that_would_pass_the_flat_sum_is_refused,
# a_flat_charged_pair_is_held_to_the_flat_sum,
# a_worker_charged_by_prediction_alone_is_held_to_the_flat_sum,
# with_the_guard_off_both_are_admitted,
# whole_machine_and_exclusive_leases_keep_their_rules,
# a_vm_beside_actions_whose_flat_costs_exceed_their_bookings_waits,
# a_vm_fits_the_flat_sum_exactly_and_a_byte_more_is_refused,
# with_the_guard_off_a_vm_is_admitted_by_its_booking_alone,
# a_vm_at_the_whole_host_memory_on_an_idle_worker_is_admitted and
# a_vm_on_a_worker_whose_memory_the_caller_judges_keeps_the_flat_guard.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`, whose
# `cluster_on` answers the rig alone because the rig holds the curves (the Rust
# `Curves::new("load")` is an empty `CurveBook`); a closure of a test is a
# private `def`; the scheduler's methods are free functions of
# `js_sched.scheduler.*`.
#
# Catches: the guard skipped for a lease charged flat; the outcome depending on
# which of two leases came first; a cold key outside the guard; the guard held
# only where memory is charged by curve; the guard left out on a worker charged by
# prediction alone; the setting off still refusing; a lease that owns the worker
# whole held to the guard; a VM judged by bookings alone; the VM's memory off by a
# byte in the flat sum; a VM let past the guard because the caller judges memory on
# its worker.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import NodeCaps
from js_sched.admission.config import LoadConfig
from js_sched.scheduler.gate_ops import set_memory_judged
from js_sched.scheduler.view import lease_cost
from js_sched.testing_load import (
    GIB,
    HOUR,
    Rig,
    caps,
    cluster_on,
    cold,
    flat_ws,
    place,
    w,
    warm,
)
from js_types.sched import (
    Failure,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Resources,
    StartLease,
    WorkerId,
)


def _small() -> Resources:
    """The worker of these tests: 32 GiB, memory slack of the predicate 0."""
    return Resources.new(100_000, 32 * GIB)


def _one_ms() -> List[UInt32]:
    var out = List[UInt32]()
    out.append(1_000)
    return out^


def _rig(config: LoadConfig) raises -> Rig:
    """A worker `a` with 32 GiB under `config` and curves of 1 GiB for the keys
    `o` and `k`."""
    var r = cluster_on(config, _small())
    r.set_curve("o", flat_ws(_one_ms(), GIB), 5)
    r.set_curve("k", flat_ws(_one_ms(), GIB), 5)
    return r^


def _killed_and_retried(mut r: Rig, key: String) raises -> Optional[StartLease]:
    """Runs `key`, killed at its limit, and the retry that follows: its start if
    it was placed (charged flat at the 16 GiB rung)."""
    var first = place(r, key, warm(1_000, 2 * GIB))
    r.end(first, Outcome.Failed(Failure.OutOfMemory()))
    var started = r.tick()
    if len(started) == 0:
        return Optional[StartLease]()
    return Optional[StartLease](started[0].copy())


def _starts(mut r: Rig) -> Int:
    return len(r.tick())


def _vm_caps(drivers: List[String]) raises -> NodeCaps:
    return caps("container").with_drivers(drivers)


def test_a_flat_retry_beside_a_curved_lease_waits_for_it() raises:
    var r = _rig(LoadConfig())
    var o = place(r, "o", warm(1_000, 20 * GIB))
    # 20 + 16 > 32.
    assert_true(not Bool(_killed_and_retried(r, "k")))
    # And it keeps waiting.
    assert_equal(_starts(r), 0)
    r.finish(o)
    var started = r.tick()
    var cost = lease_cost(r.s, started[0].lease)
    assert_true(Bool(cost))
    # The retry, at its rung.
    assert_equal(cost.value().memory_bytes, 16 * GIB)


def test_the_same_pair_in_the_other_order_gives_the_same_outcome() raises:
    var r = _rig(LoadConfig())
    var retry = _killed_and_retried(r, "k")
    # Alone on the worker.
    assert_true(Bool(retry))
    _ = r.keyed("o", 1_000, 8 * GIB, warm(1_000, 20 * GIB))
    # 20 + 16 > 32.
    assert_equal(_starts(r), 0)
    r.finish(retry.value())
    # Runs when the retry has ended.
    assert_equal(_starts(r), 1)


def test_a_cold_key_that_would_pass_the_flat_sum_is_refused() raises:
    var r = _rig(LoadConfig())
    _ = place(r, "o", warm(1_000, 20 * GIB))
    _ = r.keyed("c", 1_000, 8 * GIB, cold(1_000, 16 * GIB))
    # 20 + 16 > 32.
    assert_equal(_starts(r), 0)
    var again = _rig(LoadConfig())
    _ = place(again, "o", warm(1_000, 20 * GIB))
    _ = again.keyed("c", 1_000, 8 * GIB, cold(1_000, 12 * GIB))
    # 20 + 12 = 32.
    assert_equal(_starts(again), 1)


def _second_flat(slack: Optional[UInt32], bytes: UInt64) raises -> Int:
    var config = LoadConfig()
    config.s_mem_permille = 500
    config.flat_memory_slack_permille = slack
    var r = cluster_on(config, _small())
    _ = r.keyed("p", 1_000, 8 * GIB, warm(1_000, 20 * GIB))
    assert_equal(_starts(r), 1)
    _ = r.keyed("q", 1_000, 8 * GIB, warm(1_000, bytes))
    return _starts(r)


def test_a_flat_charged_pair_is_held_to_the_flat_sum() raises:
    # Exactly the worker's memory.
    assert_equal(_second_flat(Optional[UInt32](0), 12 * GIB), 1)
    # A byte over.
    assert_equal(_second_flat(Optional[UInt32](0), 12 * GIB + 1), 0)
    # Within 40 GiB.
    assert_equal(_second_flat(Optional[UInt32](250), 16 * GIB), 1)
    assert_equal(_second_flat(Optional[UInt32](), 16 * GIB), 1)


def _second_by_prediction(slack: Optional[UInt32]) raises -> Int:
    var config = LoadConfig()
    config.s_mem_permille = 500
    config.flat_memory_slack_permille = slack
    var r = Rig(config)
    r.up("a", _small())
    r.set_clock("a", HOUR)
    _ = r.keyed("p", 1_000, 8 * GIB, warm(1_000, 20 * GIB))
    assert_equal(_starts(r), 1)
    _ = r.keyed("q", 1_000, 8 * GIB, warm(1_000, 16 * GIB))
    return _starts(r)


def test_a_worker_charged_by_prediction_alone_is_held_to_the_flat_sum() raises:
    assert_equal(_second_by_prediction(Optional[UInt32](0)), 0)
    assert_equal(_second_by_prediction(Optional[UInt32]()), 1)


def test_with_the_guard_off_both_are_admitted() raises:
    var off = LoadConfig()
    off.flat_memory_slack_permille = Optional[UInt32]()
    var r = _rig(off)
    _ = place(r, "o", warm(1_000, 20 * GIB))
    assert_true(Bool(_killed_and_retried(r, "k")))
    var again = _rig(off)
    _ = place(again, "o", warm(1_000, 20 * GIB))
    _ = again.keyed("c", 1_000, 8 * GIB, cold(1_000, 16 * GIB))
    assert_equal(_starts(again), 1)


def test_whole_machine_and_exclusive_leases_keep_their_rules() raises:
    var r = Rig(LoadConfig())
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    r.up_with("a", _small(), _vm_caps(drivers))
    r.set_clock("a", HOUR)
    r.baseline("a")
    r.window("a", 0, 0, List[LeaseId]())
    var whole = r.request(LeaseKind.WholeMachine, 1_000, 32 * GIB)
    _ = r.submit(whole^)
    assert_equal(_starts(r), 1)
    var again = _rig(LoadConfig())
    _ = again.keyed("x", 1_000, 32 * GIB, warm(1_000, 32 * GIB))
    assert_equal(_starts(again), 1)
    _ = again.keyed("y", 1_000, GIB, warm(1_000, GIB))
    # Nothing beside it.
    assert_equal(_starts(again), 0)


def _vm_worker(config: LoadConfig) raises -> Rig:
    """A measured worker `a` of 32 GiB with one VM slot, which runs VMs."""
    var r = Rig(config)
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    r.up_with("a", _small().with_vms(1), _vm_caps(drivers))
    r.set_clock("a", HOUR)
    r.baseline("a")
    r.window("a", 0, 0, List[LeaseId]())
    return r^


def _submit_vm(mut r: Rig, vm_bytes: UInt64) raises -> OperationId:
    var vm = r.request(LeaseKind.Vm, 4_000, vm_bytes)
    vm.resources = vm.resources.with_vms(1)
    return r.submit(vm^)


def _vm_beside_an_action(slack: Optional[UInt32], flat: UInt64, vm_bytes: UInt64) raises -> Int:
    """A worker with one VM slot holding an action that books 8 GiB and is charged
    `flat` bytes flat (a retry up the ladder is charged above its booking), then a
    VM of `vm_bytes`: how many leases start for the VM, 0 or 1."""
    var config = LoadConfig()
    config.flat_memory_slack_permille = slack
    var r = _vm_worker(config)
    _ = r.keyed("p", 1_000, 8 * GIB, warm(1_000, flat))
    # The action is placed.
    assert_equal(_starts(r), 1)
    _ = _submit_vm(r, vm_bytes)
    return _starts(r)


def test_a_vm_beside_actions_whose_flat_costs_exceed_their_bookings_waits() raises:
    assert_equal(_vm_beside_an_action(Optional[UInt32](0), 20 * GIB, 16 * GIB), 0)


def test_a_vm_fits_the_flat_sum_exactly_and_a_byte_more_is_refused() raises:
    assert_equal(_vm_beside_an_action(Optional[UInt32](0), 20 * GIB, 12 * GIB), 1)
    assert_equal(_vm_beside_an_action(Optional[UInt32](0), 20 * GIB, 12 * GIB + 1), 0)


def test_with_the_guard_off_a_vm_is_admitted_by_its_booking_alone() raises:
    assert_equal(_vm_beside_an_action(Optional[UInt32](), 20 * GIB, 16 * GIB), 1)


def test_a_vm_at_the_whole_host_memory_on_an_idle_worker_is_admitted() raises:
    var r = _vm_worker(LoadConfig())
    _ = _submit_vm(r, 32 * GIB)
    assert_equal(_starts(r), 1)


def test_a_vm_on_a_worker_whose_memory_the_caller_judges_keeps_the_flat_guard() raises:
    var r = _vm_worker(LoadConfig())
    _ = r.keyed("p", 1_000, 8 * GIB, warm(1_000, 20 * GIB))
    # The action is placed.
    assert_equal(_starts(r), 1)
    var operation = _submit_vm(r, 16 * GIB)
    var judged = List[WorkerId]()
    judged.append(w("a"))
    set_memory_judged(r.s, operation, judged^)
    assert_equal(_starts(r), 0)


def main() raises:
    test_a_flat_retry_beside_a_curved_lease_waits_for_it()
    test_the_same_pair_in_the_other_order_gives_the_same_outcome()
    test_a_cold_key_that_would_pass_the_flat_sum_is_refused()
    test_a_flat_charged_pair_is_held_to_the_flat_sum()
    test_a_worker_charged_by_prediction_alone_is_held_to_the_flat_sum()
    test_with_the_guard_off_both_are_admitted()
    test_whole_machine_and_exclusive_leases_keep_their_rules()
    test_a_vm_beside_actions_whose_flat_costs_exceed_their_bookings_waits()
    test_a_vm_fits_the_flat_sum_exactly_and_a_byte_more_is_refused()
    test_with_the_guard_off_a_vm_is_admitted_by_its_booking_alone()
    test_a_vm_at_the_whole_host_memory_on_an_idle_worker_is_admitted()
    test_a_vm_on_a_worker_whose_memory_the_caller_judges_keeps_the_flat_guard()
    print("test_admission_flat_memory_guard: PASS")
