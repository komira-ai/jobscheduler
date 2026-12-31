# =============================================================================
# test_hold_refusal.mojo: taking back a refusal for want of a worker
# (`hold_refusal`), and the test of whether a worker could run a request
# (`Request.runnable_on`) that a caller applies to the workers of other
# schedulers sharing its state store.
#
# The port of crates/js-sched/tests/hold_refusal.rs.
#
# Differences from the Rust tests:
# - The answer for the workers elsewhere is one struct, `_Elsewhere`, with a
#   `kind`; every test goes through `_hold`, so `hold_refusal` has one
#   instantiation in this binary and that one runs every branch. Rust's `never`
#   panics when asked; `_Elsewhere.could_run` cannot raise, so the kind that
#   must not be asked answers `True`, which fails the tests that expect no
#   hold.
# - Durations are milliseconds in the test's calls (`apply_at`).
# =============================================================================

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import DaemonInstance, Event, Request
from js_sched.scheduler.core import (
    Scheduler,
    with_loss_requeues,
    with_unservable_wait,
)
from js_sched.scheduler.hold import Elsewhere, hold_refusal
from js_sched.scheduler.view import queued_len, state, waiting
from js_sched.testing import (
    GIB,
    apply_at,
    is_queued,
    linux_caps,
    mac_native_caps,
    needs_os,
    request_kind,
    work_key,
)
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    ControlRecord,
    Effect,
    LeaseId,
    LeaseKind,
    OperationId,
    Refusal,
    RefusalRecord,
    Resources,
    WaiterId,
    WorkerId,
)

comptime _WAIT_SECS: UInt64 = 30
# `_Elsewhere` kinds.
comptime _NEVER: Int = 0
comptime _MAC: Int = 1
comptime _NO: Int = 2
comptime _YES: Int = 3


def _request(tag: UInt8, os: String) raises -> Request:
    """Action `tag`, one core and 1 GiB, for a worker of operating system `os`."""
    var request = request_kind(
        work_key("main", tag), LeaseKind.Action, Resources.new(1_000, GIB)
    )
    request.needs = needs_os(os)
    return request^


struct _Elsewhere(Elsewhere):
    """The answer of a caller about the workers elsewhere."""

    var kind: Int
    var caps: NodeCaps
    var capacity: Resources

    def __init__(out self, kind: Int, var caps: NodeCaps, var capacity: Resources):
        self.kind = kind
        self.caps = caps^
        self.capacity = capacity^

    def could_run(self, request: Request) -> Bool:
        if self.kind == _MAC:
            return request.runnable_on(self.caps, self.capacity)
        if self.kind == _NO:
            return False
        return True


def _answer(kind: Int) raises -> _Elsewhere:
    return _Elsewhere(kind, mac_native_caps(), Resources.new(4_000, 8 * GIB))


def _hold(mut s: Scheduler, operation: OperationId, elsewhere: _Elsewhere) -> Bool:
    """Asks `s` to take back the refusal of `operation`, `elsewhere` answering for
    the workers of other schedulers."""
    return hold_refusal(s, operation, elsewhere)


def _with_a_linux_worker() raises -> Scheduler:
    """A scheduler with the short unservable wait and one Linux worker, named
    `linux`."""
    var s = Scheduler(1)
    with_unservable_wait(s, _WAIT_SECS * 1_000_000_000)
    var up = Event.WorkerUp(
        WorkerId.new("linux"),
        DaemonInstance.new("linux"),
        False,
        Resources.new(4_000, 8 * GIB),
        linux_caps(),
    )
    assert_equal(len(apply_at(s, 0, up^)), 0)
    return s^


def _submit(mut s: Scheduler, tag: UInt8, os: String) raises:
    """Submits the action `tag` for `os` to `s` as caller 1."""
    var submit = Event.Submit(WaiterId(1), _request(tag, os))
    assert_equal(len(apply_at(s, 0, submit^)), 0)


def _proposed_refusal(mut s: Scheduler) raises -> RefusalRecord:
    """Submits a macOS action to `s` and answers the refusal it proposes once the
    wait is up."""
    _submit(s, 1, "macos")
    var waiting_effects = apply_at(s, 0, Event.Tick())
    assert_equal(len(waiting_effects), 1)
    assert_true(waiting_effects[0].is_waiting())
    var proposed = apply_at(s, _WAIT_SECS * 1_000, Event.Tick())
    assert_equal(len(proposed), 1)
    assert_true(proposed[0].is_commit())
    assert_true(proposed[0].record.value().is_refusal())
    return proposed[0].record.value().refusal.value().copy()


def test_a_refusal_is_taken_back_when_a_worker_elsewhere_could_run_the_operation() raises:
    var s = _with_a_linux_worker()
    var record = _proposed_refusal(s)
    # A proposed refusal leaves the queue.
    assert_equal(queued_len(s), 0)

    var held = _hold(s, record.operation, _answer(_MAC))

    assert_true(held)
    assert_true(is_queued(state(s, record.operation)))
    assert_equal(queued_len(s), 1)
    assert_true(Bool(waiting(s, record.operation)))
    assert_equal(len(apply_at(s, _WAIT_SECS * 1_000, Event.Tick())), 0)
    var before = 2 * _WAIT_SECS * 1_000 - 1000
    var due = 2 * _WAIT_SECS * 1_000
    var beat = Event.Heartbeat(
        WorkerId.new("linux"), List[LeaseId](), Optional[NodeLoad]()
    )
    _ = apply_at(s, before, beat^)
    assert_equal(len(apply_at(s, before, Event.Tick())), 0)
    var again = apply_at(s, due, Event.Tick())
    assert_equal(len(again), 1)
    assert_true(again[0].is_commit())
    assert_true(again[0].record.value().is_refusal())
    assert_true(again[0].record.value().refusal.value().operation == record.operation)


def test_a_refusal_stands_when_no_worker_elsewhere_could_run_the_operation() raises:
    var s = _with_a_linux_worker()
    var record = _proposed_refusal(s)

    var held = _hold(s, record.operation, _answer(_NO))

    assert_false(held)
    assert_equal(queued_len(s), 0)
    var committed = apply_at(
        s,
        _WAIT_SECS * 1_000,
        Event.Committed(ControlRecord.Refusal(record.copy())),
    )
    assert_equal(len(committed), 1)
    var waiters = List[WaiterId]()
    waiters.append(WaiterId(1))
    assert_true(
        committed[0]
        == Effect.Refuse(
            Refusal(
                operation=record.operation,
                waiters=waiters^,
                reason=record.reason,
            )
        )
    )


def test_an_operation_that_is_unknown_or_not_queued_is_not_held() raises:
    var s = _with_a_linux_worker()
    # The question about the workers elsewhere is not even asked: the kind that
    # answers `True` when it is would hold the operation.
    assert_false(_hold(s, OperationId(9), _answer(_NEVER)))
    _submit(s, 1, "linux")
    var placed = apply_at(s, 0, Event.Tick())
    assert_equal(len(placed), 1)
    assert_true(placed[0].is_commit())
    assert_true(placed[0].record.value().is_lease())

    var held = _hold(s, OperationId(0), _answer(_NEVER))

    assert_false(held)
    # A leased operation was not queued again.
    assert_equal(queued_len(s), 0)


def test_a_refusal_for_lost_leases_is_not_taken_back() raises:
    var s = _with_a_linux_worker()
    with_loss_requeues(s, 0)
    _submit(s, 1, "linux")
    var proposed = apply_at(s, 0, Event.Tick())
    assert_equal(len(proposed), 1)
    assert_true(proposed[0].is_commit())
    assert_true(proposed[0].record.value().is_refusal())

    var held = _hold(s, OperationId(0), _answer(_NEVER))

    assert_false(held)
    assert_equal(queued_len(s), 0)


def test_an_operation_that_never_waited_stays_queued_once() raises:
    var s = _with_a_linux_worker()
    _submit(s, 1, "linux")
    assert_false(Bool(waiting(s, OperationId(0))))

    var held = _hold(s, OperationId(0), _answer(_YES))

    assert_true(held)
    assert_equal(queued_len(s), 1)
    assert_false(Bool(waiting(s, OperationId(0))))


def test_a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit() raises:
    var linux_action = _request(1, "linux")
    var big = Resources.new(4_000, 8 * GIB)
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var no_driver = node_caps_from_report(entries)

    assert_true(linux_action.runnable_on(linux_caps(), big))
    # A worker with no driver for the lease kind.
    assert_false(linux_action.runnable_on(no_driver, big))
    # A worker whose platform is not the action's.
    assert_false(linux_action.runnable_on(mac_native_caps(), big))
    # A worker smaller than the request.
    assert_false(linux_action.runnable_on(linux_caps(), Resources.new(500, GIB)))


def main() raises:
    test_a_refusal_is_taken_back_when_a_worker_elsewhere_could_run_the_operation()
    test_a_refusal_stands_when_no_worker_elsewhere_could_run_the_operation()
    test_an_operation_that_is_unknown_or_not_queued_is_not_held()
    test_a_refusal_for_lost_leases_is_not_taken_back()
    test_an_operation_that_never_waited_stays_queued_once()
    test_a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit()
