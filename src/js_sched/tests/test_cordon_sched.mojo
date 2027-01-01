# =============================================================================
# test_cordon_sched.mojo: cordon and drain through the scheduler's inputs: what
# work that only cordoned workers can run is told, when it is refused, and which
# cordoned workers could run an operation.
#
# The port of the four tests of crates/js-sched/tests/cordon.rs that
# test_cordon.mojo leaves to the scheduler, under their Rust names:
# `work_only_cordoned_workers_can_run_waits_and_is_never_refused`,
# `work_a_busy_uncordoned_worker_can_run_does_not_wait_for_a_cordon`,
# `work_no_worker_could_run_is_refused_even_with_cordons` and
# `the_cordoned_workers_that_could_run_an_operation_are_named`.
#
# Differences from the Rust tests: the harness is `js_sched.testing_cordon`; the
# scheduler's methods are free functions of `js_sched.scheduler.*`; a Rust
# `matches!` on a state or an effect list is an equality or a check of each
# effect.
#
# Catches: work that only a cordoned worker can run told that no worker is
# connected (or given another wrong reason), refused because only cordoned
# workers could run it, given the cordoned reason when an uncordoned worker could
# run it, or left queued by an uncordon until the next tick; the cordoned workers
# consulted when an uncordoned worker could run the work once its bookings end;
# the unservable wait dropped for work no worker could run, or time spent waiting
# for a cordon counted toward the refusal; `cordoned_could` naming a worker that
# could not run the operation, missing one that could, or naming an uncordoned
# worker.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event, Request
from js_sched.scheduler.view import cordoned_could, queued, waiting
from js_sched.state import OpState
from js_sched.testing import GIB, linux_caps, needs_os, request_of
from js_sched.testing_cordon import CordonHarness
from js_types.sched import (
    Effect,
    LeaseKind,
    OperationId,
    Resources,
    WaiterId,
    WorkerId,
)

comptime _CORDONED_A_B = "every live worker that can run it is cordoned: a, b"
comptime _CORDONED_A = "every live worker that can run it is cordoned: a"
comptime _ALL_CORDONED = "every connected worker is cordoned"


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _huge(n: UInt8) -> Request:
    """The request numbered `n`, larger than any worker."""
    var request = request_of(n)
    request.resources = Resources.new(64_000, GIB)
    return request^


def _the_waiting(effects: List[Effect]) raises -> Effect:
    """The one effect of `effects`, which is a `Waiting`."""
    if len(effects) != 1 or not effects[0].is_waiting():
        raise Error(String("expected a reason, got ") + String(len(effects)) + " effects")
    return effects[0].copy()


def _reason_of(effect: Effect) -> String:
    """The reason of a `Waiting` effect, empty for none."""
    var reason = effect.waiting.value().reason
    if reason:
        return reason.value()
    return String()


def _has_waiting(effects: List[Effect], op: OperationId, reason: String) -> Bool:
    for e in effects:
        if e.is_waiting() and e.waiting.value().operation == op:
            var got = e.waiting.value().reason
            if got and got.value() == reason:
                return True
    return False


def _has_refusal(effects: List[Effect], op: OperationId) -> Bool:
    for e in effects:
        if e.is_commit() and e.record.value().is_refusal():
            if e.record.value().refusal.value().operation == op:
                return True
    return False


def _is_queued(h: CordonHarness, op: OperationId) raises -> Bool:
    return h.state(op) == OpState.Queued()


def test_work_only_cordoned_workers_can_run_waits_and_is_never_refused() raises:
    var h = CordonHarness.waiting_ten_seconds()
    h.worker("a")
    h.worker("b")
    h.cordon("a")
    h.cordon("b")
    h.submit(1)
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    var effect = _the_waiting(ticked.other)
    assert_equal(_reason_of(effect), String(_CORDONED_A_B))
    assert_true(Bool(effect.waiting.value().reason))
    var op = effect.waiting.value().operation
    var times: List[UInt64] = [5, 10, 100, 10_000]
    for t in times:
        h.at(t)
        h.heartbeat("a")
        h.heartbeat("b")
        var again = h.tick()
        assert_true(len(again.grants) == 0 and len(again.other) == 0)
        assert_true(_is_queued(h, op))
    var why = waiting(h.s, op)
    assert_true(Bool(why) and why.value() == String(_CORDONED_A_B))
    # The uncordon itself places the work: no tick in between.
    var grants = h.uncordon("b")
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == _w("b"))
    assert_false(Bool(waiting(h.s, op)))

    # A request no worker is large enough for keeps its own reason, cordoned or not.
    var h2 = CordonHarness()
    h2.worker("a")
    h2.cordon("a")
    _ = h2.feed(Event.Submit(WaiterId(9), _huge(2)))
    assert_equal(_reason_of(_the_waiting(h2.tick_other())), String(_ALL_CORDONED))

    # So does a request whose platform the cordoned worker does not satisfy.
    var mac = request_of(3)
    mac.needs = needs_os("Darwin")
    _ = h2.feed(Event.Submit(WaiterId(10), mac^))
    assert_equal(_reason_of(_the_waiting(h2.tick_other())), String(_ALL_CORDONED))

    # An uncordoned worker too small for it: the size is the reason, not the cordon.
    h2.worker("small")
    _ = h2.feed(
        Event.Capacity(_w("small"), Resources.new(1_000, GIB), linux_caps())
    )
    var last = h2.tick_other()
    assert_equal(len(last), 2)
    assert_true(last[0].is_waiting() and last[1].is_waiting())
    assert_true("are all smaller than" in _reason_of(last[0]))


def test_work_a_busy_uncordoned_worker_can_run_does_not_wait_for_a_cordon() raises:
    var h = CordonHarness()
    h.worker("a")
    h.worker("b")
    h.cordon("a")
    for n in range(1, 5):
        h.submit(UInt8(n))
    assert_equal(len(h.place()), 4)
    h.submit(5)
    var ticked = h.tick()
    assert_true(len(ticked.grants) == 0 and len(ticked.other) == 0)
    var held = queued(h.s)
    assert_equal(len(held), 1)
    assert_false(Bool(waiting(h.s, held[0])))


def test_work_no_worker_could_run_is_refused_even_with_cordons() raises:
    var h = CordonHarness.waiting_ten_seconds()
    h.worker("a")
    h.cordon("a")
    _ = h.feed(Event.Submit(WaiterId(0), _huge(1)))
    var op = _the_waiting(h.tick_other()).waiting.value().operation
    h.at(10)
    h.heartbeat("a")
    var refused = h.tick_other()
    assert_true(len(refused) == 1 and _has_refusal(refused, op))
    var refusal = refused[0].record.value().refusal.value().copy()
    assert_true(refusal.reason.startswith(_ALL_CORDONED))

    # Unservable, then only a cordoned worker could run it, then unservable again:
    # the wait starts again when it becomes unservable.
    var h2 = CordonHarness.waiting_ten_seconds()
    h2.worker("a")
    h2.submit(2)
    assert_equal(len(h2.place()), 1)
    h2.submit(3)
    h2.cordon("a")
    # `a` holds a lease and is cordoned: only it could run op 3, so op 3 waits for it.
    var effect = _the_waiting(h2.tick_other())
    var op2 = effect.waiting.value().operation
    assert_equal(_reason_of(effect), String(_CORDONED_A))
    # `a` goes silent and is gone: now nothing could run it.
    h2.at(100)
    assert_true(_has_waiting(h2.tick_other(), op2, "no worker is connected"))
    assert_true(_is_queued(h2, op2))  # not refused for time spent on a cordon
    h2.at(109)
    assert_equal(len(h2.tick_other()), 0)
    h2.at(110)
    assert_true(_has_refusal(h2.tick_other(), op2))

    # Unservable, then a cordoned worker that could run it arrives: it waits for the
    # cordon from then on, past the wait it had started.
    var h3 = CordonHarness.waiting_ten_seconds()
    h3.submit(4)
    var op3 = _the_waiting(h3.tick_other()).waiting.value().operation
    h3.at(5)
    h3.cordon("a")
    h3.worker("a")
    var times3: List[UInt64] = [5, 10, 50]
    for t in times3:
        h3.at(t)
        h3.heartbeat("a")
        _ = h3.tick()
        assert_true(_is_queued(h3, op3))
    var why = waiting(h3.s, op3)
    assert_true(Bool(why) and why.value() == String(_CORDONED_A))


def _names(got: List[WorkerId], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != _w(want[i]):
            return False
    return True


def test_the_cordoned_workers_that_could_run_an_operation_are_named() raises:
    var h = CordonHarness()
    h.worker("a")
    h.worker("b")
    h.worker("c")
    h.cordon("a")
    h.cordon("b")
    var plain = request_of(1)
    var big = _huge(2)
    var mac = request_of(3)
    mac.needs = needs_os("macos")
    var vm = request_of(4)
    vm.kind = LeaseKind.Vm
    var waiter = UInt64(100)
    var requests = List[Request]()
    requests.append(plain^)
    requests.append(big^)
    requests.append(mac^)
    requests.append(vm^)
    for request in requests:
        waiter += 1
        _ = h.feed(Event.Submit(WaiterId(waiter), request.copy()))
    assert_true(_names(cordoned_could(h.s, OperationId(0)), "a", "b"))
    for n in range(1, 4):
        assert_equal(len(cordoned_could(h.s, OperationId(UInt64(n)))), 0)
    assert_equal(len(cordoned_could(h.s, OperationId(99))), 0)


def main() raises:
    test_work_only_cordoned_workers_can_run_waits_and_is_never_refused()
    test_work_a_busy_uncordoned_worker_can_run_does_not_wait_for_a_cordon()
    test_work_no_worker_could_run_is_refused_even_with_cordons()
    test_the_cordoned_workers_that_could_run_an_operation_are_named()
    print("test_cordon_sched: PASS")
