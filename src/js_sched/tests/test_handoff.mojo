# =============================================================================
# test_handoff.mojo: forgetting a queued operation another scheduler of the same
# state store took (`forget_queued`), and taking up a floor another scheduler
# raised (`raise_floor`, `raise_key_floor`).
#
# The port of crates/js-sched/tests/handoff.rs and of the test in
# crates/js-sched/src/scheduler/handoff.rs
# (`forgetting_a_queued_operation_drops_its_cost_hint`).
#
# Differences from the Rust tests:
# - `Request` has no struct update syntax: the networked request is built by
#   setting `hermetic`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import DaemonInstance, Event, Request
from js_sched.admission.counters import Prediction
from js_sched.scheduler.core import Scheduler, operations
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.memory import key_floor, memory_floor, raise_floor, raise_key_floor
from js_sched.scheduler.memory_state import Floor, KeyFloor
from js_sched.scheduler.view import leases_held, queued_len, set_cost, state, twin
from js_sched.testing import (
    GIB,
    apply_at,
    is_lease_commit,
    is_leased,
    is_queued,
    lease_grant_of,
    linux_caps,
    request_of,
)
from js_types.sched import OperationId, Resources, WaiterId, WorkerId

comptime _TERM: UInt64 = 4


def _node() -> WorkerId:
    return WorkerId.new("node-a")


def _with_a_worker() raises -> Scheduler:
    """A scheduler of term `_TERM` with one worker."""
    var s = Scheduler(_TERM)
    var up = Event.WorkerUp(
        _node(),
        DaemonInstance.new("daemon"),
        False,
        Resources.new(4_000, 8 * GIB),
        linux_caps(),
    )
    assert_equal(len(apply_at(s, 0, up^)), 0)
    return s^


def _submit(mut s: Scheduler, waiter: UInt64, var request: Request) raises:
    var event = Event.Submit(WaiterId(waiter), request^)
    assert_equal(len(apply_at(s, 0, event^)), 0)


def _is_waiters(got: Optional[List[WaiterId]], want: List[UInt64]) -> Bool:
    if not got:
        return False
    if len(got.value()) != len(want):
        return False
    for i in range(len(want)):
        if got.value()[i].value != want[i]:
            return False
    return True


def test_a_queued_operation_another_scheduler_took_is_forgotten_with_its_callers() raises:
    var s = _with_a_worker()
    _submit(s, 1, request_of(1))
    _submit(s, 2, request_of(1))
    assert_equal(queued_len(s), 1)
    var found = twin(s, request_of(1))
    assert_true(Bool(found) and found.value() == OperationId(0))

    var callers = forget_queued(s, OperationId(0))

    assert_true(_is_waiters(callers, [1, 2]))
    assert_false(Bool(state(s, OperationId(0))))
    assert_equal(queued_len(s), 0)
    assert_equal(operations(s), 0)
    assert_false(Bool(twin(s, request_of(1))))
    # A forgotten operation was not placed.
    assert_equal(len(apply_at(s, 0, Event.Tick())), 0)
    _submit(s, 3, request_of(1))
    assert_true(is_queued(state(s, OperationId(1))))
    var again = twin(s, request_of(1))
    assert_true(Bool(again) and again.value() == OperationId(1))


def test_a_queued_operation_that_joins_no_twin_is_forgotten_and_leaves_the_others() raises:
    var s = _with_a_worker()
    var networked = request_of(1)
    networked.hermetic = False
    _submit(s, 1, networked^)
    _submit(s, 2, request_of(1))
    var found = twin(s, request_of(1))
    assert_true(Bool(found) and found.value() == OperationId(1))

    var callers = forget_queued(s, OperationId(0))

    assert_true(_is_waiters(callers, [1]))
    var left = twin(s, request_of(1))
    assert_true(Bool(left) and left.value() == OperationId(1))
    assert_equal(queued_len(s), 1)


def test_an_operation_that_is_not_queued_is_not_forgotten() raises:
    var s = _with_a_worker()
    _submit(s, 1, request_of(1))
    var placed = apply_at(s, 0, Event.Tick())
    assert_equal(len(placed), 1)
    assert_true(is_lease_commit(placed[0]))
    var grant = lease_grant_of(placed[0])

    assert_false(Bool(forget_queued(s, grant.operation)))
    assert_false(Bool(forget_queued(s, OperationId(99))))

    assert_true(is_leased(state(s, grant.operation), False))
    assert_equal(leases_held(s), 1)


def _floor(tag: UInt8, ask: UInt64) -> Floor:
    return Floor(key=request_of(tag).key.copy(), ask=ask, stamp=7)


def test_a_floor_another_scheduler_raised_is_taken_up_when_it_is_higher() raises:
    var s = Scheduler(_TERM)
    var key = request_of(1).key.copy()

    assert_true(raise_floor(s, _floor(1, 2 * GIB)))
    assert_equal(memory_floor(s, key).value(), 2 * GIB)
    # An equal floor did not rise.
    assert_false(raise_floor(s, _floor(1, 2 * GIB)))
    # A floor did not fall.
    assert_false(raise_floor(s, _floor(1, GIB)))
    assert_equal(memory_floor(s, key).value(), 2 * GIB)
    assert_true(raise_floor(s, _floor(1, 4 * GIB)))
    assert_equal(memory_floor(s, key).value(), 4 * GIB)
    assert_false(Bool(memory_floor(s, request_of(2).key)))


def _key_floor(ask: UInt64) -> KeyFloor:
    return KeyFloor(key=9, ask=ask, stamp=3)


def test_a_key_floor_another_scheduler_raised_is_taken_up_when_it_is_higher() raises:
    var s = Scheduler(_TERM)

    assert_true(raise_key_floor(s, _key_floor(2 * GIB)))
    assert_equal(key_floor(s, 9).value(), 2 * GIB)
    assert_false(raise_key_floor(s, _key_floor(2 * GIB)))
    assert_false(raise_key_floor(s, _key_floor(GIB)))
    assert_true(raise_key_floor(s, _key_floor(4 * GIB)))
    assert_equal(key_floor(s, 9).value(), 4 * GIB)
    assert_false(Bool(key_floor(s, 8)))


def test_forgetting_a_queued_operation_drops_its_cost_hint() raises:
    var s = Scheduler(1)
    _submit(s, 1, request_of(1))
    _submit(s, 2, request_of(2))
    var hint = Prediction(
        cpu_millis=500, memory_bytes=1 << 20, cold=False, life_minutes=3
    )
    set_cost(s, OperationId(0), hint)
    set_cost(s, OperationId(1), hint)
    assert_true(s.admission.hinted(OperationId(0)))

    var callers = forget_queued(s, OperationId(0))

    assert_true(_is_waiters(callers, [1]))
    assert_false(s.admission.hinted(OperationId(0)))
    assert_true(s.admission.hinted(OperationId(1)))


def main() raises:
    test_a_queued_operation_another_scheduler_took_is_forgotten_with_its_callers()
    test_a_queued_operation_that_joins_no_twin_is_forgotten_and_leaves_the_others()
    test_an_operation_that_is_not_queued_is_not_forgotten()
    test_a_floor_another_scheduler_raised_is_taken_up_when_it_is_higher()
    test_a_key_floor_another_scheduler_raised_is_taken_up_when_it_is_higher()
    test_forgetting_a_queued_operation_drops_its_cost_hint()
