# =============================================================================
# test_whole_worker.mojo: requests that ask for a whole worker
# (`Request.whole_worker`): placed on an idle worker and booking all of it,
# waiting for a worker to empty, holding it from later work, servable by any
# worker, failing without climbing the memory ladder, and the kinds and settings
# the flag changes nothing for.
#
# The port of crates/js-sched/tests/whole_worker.rs: the tests
# `a_whole_worker_request_places_on_an_idle_worker_and_books_all_of_it`,
# `a_whole_worker_request_waits_for_the_worker_to_empty`,
# `a_worker_held_for_a_whole_worker_request_takes_no_later_work`,
# `a_whole_worker_request_is_servable_by_any_worker_and_takes_an_idle_one`,
# `an_own_limit_kill_of_a_whole_worker_request_fails_without_climbing`,
# `without_the_flag_a_request_shares_its_worker_as_before`,
# `the_flag_changes_nothing_for_a_vm_or_a_whole_machine_lease`,
# `a_small_whole_worker_request_still_owns_its_worker`,
# `a_whole_worker_request_larger_than_the_worker_still_places`,
# `a_whole_worker_request_holds_a_worker_beside_a_whole_node_pool`,
# `a_whole_worker_lease_is_charged_the_whole_worker`,
# `runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request`,
# `a_whole_worker_rerun_avoids_the_worker_it_was_lost_on` and
# `a_whole_worker_request_waits_for_a_cordoned_worker`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; `[start] = ...try_into()` is a
# length check and an index.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report
from js_sched.admission.config import LoadConfig
from js_sched.harness import feed
from js_sched.input import DaemonInstance, Event, Request
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import booked, cordoned_could, load_at, reservation, unservable
from js_sched.testing_whole import GIB, done_ref, request, rules, w
from js_types.sched import (
    Effect,
    Failure,
    FarmTime,
    LeaseKind,
    LostWhy,
    OperationId,
    Outcome,
    Resources,
    StartLease,
    WaiterId,
    WorkerId,
)
from js_whole import WholeNodeConfig


def _small() -> Resources:
    return Resources.new(4_000, 8 * GIB)


def _large() -> Resources:
    return Resources.new(16_000, 64 * GIB)


def _action(n: UInt8) -> Request:
    """Action `n`: one core and 1 GiB."""
    return request(n, LeaseKind.Action)


def _whole(n: UInt8) -> Request:
    """Action `n`, asking for a whole worker. Its memory is a size no worker
    has."""
    var r = _action(n)
    r.whole_worker = True
    r.pin = Optional[WorkerId]()
    r.resources = Resources.new(1_000, UInt64.MAX)
    return r^


def _whole_small(n: UInt8) -> Request:
    """Action `n` asking for a whole worker, with a size every worker holds."""
    var r = _action(n)
    r.whole_worker = True
    r.pin = Optional[WorkerId]()
    return r^


struct _Rig(Movable):
    var s: Scheduler

    def __init__(out self, rule: LoadConfig):
        self.s = Scheduler(1)
        with_load_config(self.s, rule.copy())

    def __init__(out self, rule: LoadConfig, var config: WholeNodeConfig):
        self.s = Scheduler(1)
        with_load_config(self.s, rule.copy())
        with_whole_node(self.s, config^)

    def feed(mut self, var event: Event) -> List[Effect]:
        return feed(self.s, FarmTime.from_millis(1_000), event^)

    def worker(mut self, name: String, var capacity: Resources) raises:
        var drivers = List[String]()
        drivers.append("container")
        self.worker_with(name, capacity^, drivers^)

    def worker_with(mut self, name: String, var capacity: Resources, var drivers: List[String]) raises:
        var entries = List[CapEntry]()
        entries.append(CapEntry(String("arch"), String("x86_64")))
        entries.append(CapEntry(String("os"), String("linux")))
        var caps = node_caps_from_report(entries).with_drivers(drivers)
        var up = Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity^, caps^)
        assert_equal(len(self.feed(up^)), 0)

    def submit(mut self, waiter: UInt64, var request: Request):
        _ = self.feed(Event.Submit(WaiterId(waiter), request^))

    def starts(mut self) -> List[StartLease]:
        """A placement round: the leases it starts."""
        return _starts(self.feed(Event.Tick()))

    def end(mut self, start: StartLease, var outcome: Outcome) -> List[Effect]:
        """`start`'s lease ends with `outcome`; the effects of that and of a
        placement round."""
        var effects = self.feed(Event.Report(start.operation, start.lease, outcome^))
        for e in self.feed(Event.Tick()):
            effects.append(e.copy())
        return effects^

    def completes(mut self, start: StartLease) -> List[StartLease]:
        return _starts(self.end(start, Outcome.Completed(done_ref())))


def _starts(effects: List[Effect]) -> List[StartLease]:
    var out = List[StartLease]()
    for e in effects:
        if e.is_start():
            out.append(e.start.value().copy())
    return out^


def _one(starts: List[StartLease]) raises -> StartLease:
    assert_equal(len(starts), 1)
    return starts[0].copy()


def _a_whole_worker_request_places_on_an_idle_worker_and_books_all_of_it(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _whole(1))
    var start = _one(r.starts())
    assert_true(start.worker == w("a"))
    assert_true(start.resources == _small())
    assert_true(booked(r.s, w("a")).value() == _small())
    assert_false(Bool(unservable(r.s, OperationId(0))))


def _a_whole_worker_request_waits_for_the_worker_to_empty(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _action(1))
    var first = _one(r.starts())

    r.submit(2, _whole(2))
    assert_equal(len(r.starts()), 0, "placed beside a lease")
    assert_true(reservation(r.s, OperationId(1)).value() == w("a"))

    var second = _one(r.completes(first))
    assert_true(second.operation == OperationId(1))
    assert_true(second.resources == _small())

    assert_equal(len(r.completes(second)), 0)
    assert_true(booked(r.s, w("a")).value() == Resources.new(0, 0))


def _a_worker_held_for_a_whole_worker_request_takes_no_later_work(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _action(1))
    var first = _one(r.starts())

    r.submit(2, _whole(2))
    r.submit(3, _action(3))
    assert_equal(len(r.starts()), 0, "work landed on a held worker")

    # The held worker empties: the whole-worker request has it, the later one waits.
    var second = _one(r.completes(first))
    assert_true(second.operation == OperationId(1))
    assert_true(second.worker == w("a"))
    assert_equal(len(r.starts()), 0, "work landed beside a whole-worker lease")

    # A second worker takes the waiting request, not the first.
    r.worker("b", _small())
    var third = _one(r.starts())
    assert_true(third.operation == OperationId(2) and third.worker == w("b"))


def _a_whole_worker_request_is_servable_by_any_worker_and_takes_an_idle_one(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("small", _small())
    r.submit(1, _whole(1))
    var start = _one(r.starts())
    assert_true(start.resources == _small())

    # The same size asked as a booking is not servable by the small worker.
    var sized = _whole(2)
    sized.whole_worker = False
    sized.pin = Optional[WorkerId]()
    r.submit(2, sized^)
    assert_equal(len(r.starts()), 0)
    assert_true(Bool(unservable(r.s, OperationId(1))))

    # A large worker joins; a whole-worker request takes it, whole.
    r.worker("large", _large())
    r.submit(3, _whole(3))
    var starts = r.starts()
    var on_large = List[StartLease]()
    for s in starts:
        if s.operation == OperationId(2):
            on_large.append(s.copy())
    assert_equal(len(on_large), 1)
    assert_true(on_large[0].worker == w("large") and on_large[0].resources == _large())


def _an_own_limit_kill_of_a_whole_worker_request_fails_without_climbing(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("small", _small())
    r.submit(1, _whole(1))
    var start = _one(r.starts())
    # A larger worker that could run it is live when it is killed.
    r.worker("large", _large())

    var effects = r.end(start, Outcome.Failed(Failure.OutOfMemory()))
    for e in effects:
        assert_false(e.is_start())
    var answers = List[Outcome]()
    for e in effects:
        if e.is_answer():
            answers.append(e.answer.value().outcome.copy())
    assert_equal(len(answers), 1)
    assert_true(answers[0] == Outcome.Failed(Failure.OutOfMemory()))


def _without_the_flag_a_request_shares_its_worker_as_before(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _action(1))
    r.submit(2, _action(2))
    var starts = r.starts()
    assert_equal(len(starts), 2)
    for s in starts:
        assert_true(s.resources == Resources.new(1_000, GIB))
    assert_false(Bool(reservation(r.s, OperationId(0))))


def _the_flag_changes_nothing_for_a_vm_or_a_whole_machine_lease(rule: LoadConfig) raises:
    var r = _Rig(rule)
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    drivers.append("native-whole-machine")
    r.worker_with("a", _small(), drivers^)
    r.submit(1, _action(1))
    var first = _one(r.starts())
    var vm = _action(2)
    vm.kind = LeaseKind.Vm
    vm.whole_worker = True
    vm.pin = Optional[WorkerId]()
    r.submit(2, vm.copy())
    var beside = _one(r.starts())
    assert_true(beside.worker == first.worker)
    assert_true(beside.resources == Resources.new(1_000, GIB))

    var huge = Resources.new(1_000_000, GIB)
    var big_vm = vm.copy()
    big_vm.resources = huge.copy()
    big_vm.key = _action(5).key.copy()
    r.submit(3, big_vm^)
    var whole_machine = _action(4)
    whole_machine.kind = LeaseKind.WholeMachine
    whole_machine.whole_worker = True
    whole_machine.pin = Optional[WorkerId]()
    whole_machine.resources = huge^
    r.submit(4, whole_machine^)
    assert_equal(len(r.starts()), 0)
    for n in range(2, 4):
        var cause = unservable(r.s, OperationId(UInt64(n)))
        assert_true(Bool(cause) and cause.value().is_too_large())


def _a_small_whole_worker_request_still_owns_its_worker(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _action(1))
    var first = _one(r.starts())
    r.submit(2, _whole_small(2))
    assert_equal(len(r.starts()), 0, "placed beside a lease")

    var owner = _one(r.completes(first))
    assert_true(owner.resources == _small())
    r.submit(3, _action(3))
    assert_equal(len(r.starts()), 0, "placed beside a whole-worker lease")


def _a_whole_worker_request_larger_than_the_worker_still_places(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    var big = _whole_small(1)
    big.resources = Resources.new(1_000_000, 1_000 * GIB)
    r.submit(1, big^)
    var start = _one(r.starts())
    assert_true(start.resources == _small())


def _a_whole_worker_request_holds_a_worker_beside_a_whole_node_pool(rule: LoadConfig) raises:
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    config.drain_after_ms = 600_000
    config.drain_deadline_ms = Optional[UInt64](UInt64(60_000))
    config.reserve_backoff_ms = 10_000
    config.max_reserve_attempts = 2
    var r = _Rig(rule, config^)
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    r.worker_with("a", _small(), drivers^)
    r.submit(1, _action(1))
    var first = _one(r.starts())
    r.submit(2, _whole(2))
    r.submit(3, _action(3))
    assert_equal(len(r.starts()), 0)
    assert_true(reservation(r.s, OperationId(1)).value() == w("a"))
    var owner = _one(r.completes(first))
    assert_true(owner.operation == OperationId(1))


def _a_whole_worker_lease_is_charged_the_whole_worker(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.submit(1, _whole_small(1))
    _ = _one(r.starts())
    var charge = load_at(r.s, w("a"), 0).value()
    assert_equal(charge.cpu_millis, _small().cpu_millis)
    assert_equal(charge.memory_bytes, _small().memory_bytes)


def _runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request(rule: LoadConfig) raises:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    var drivers = List[String]()
    drivers.append("container")
    var caps = node_caps_from_report(entries).with_drivers(drivers)
    assert_true(_whole(1).runnable_on(caps, _small()))
    var plain = _whole(1)
    plain.whole_worker = False
    plain.pin = Optional[WorkerId]()
    assert_false(plain.runnable_on(caps, _small()))
    var gpu = _whole_small(2)
    gpu.resources = Resources.new(1_000, GIB).with_gpus(1)
    assert_false(gpu.runnable_on(caps, _small()), "GPUs are still compared")


def _a_whole_worker_rerun_avoids_the_worker_it_was_lost_on(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    r.worker("b", _small())
    r.submit(1, _whole(1))
    var first = _one(r.starts())
    var effects = r.end(first, Outcome.Failed(Failure.Lost(LostWhy.Fenced)))
    var again = _starts(effects)
    var second = _one(again)
    assert_false(second.worker == first.worker)


def _a_whole_worker_request_waits_for_a_cordoned_worker(rule: LoadConfig) raises:
    var r = _Rig(rule)
    r.worker("a", _small())
    _ = r.feed(Event.Cordon(w("a")))
    r.submit(1, _whole(1))
    assert_equal(len(r.starts()), 0)
    var cause = unservable(r.s, OperationId(0))
    assert_true(Bool(cause) and cause.value().is_cordoned())
    var could = cordoned_could(r.s, OperationId(0))
    assert_equal(len(could), 1)
    assert_true(could[0] == w("a"))


def test_a_whole_worker_request_places_on_an_idle_worker_and_books_all_of_it() raises:
    for rule in rules():
        _a_whole_worker_request_places_on_an_idle_worker_and_books_all_of_it(rule)


def test_a_whole_worker_request_waits_for_the_worker_to_empty() raises:
    for rule in rules():
        _a_whole_worker_request_waits_for_the_worker_to_empty(rule)


def test_a_worker_held_for_a_whole_worker_request_takes_no_later_work() raises:
    for rule in rules():
        _a_worker_held_for_a_whole_worker_request_takes_no_later_work(rule)


def test_a_whole_worker_request_is_servable_by_any_worker_and_takes_an_idle_one() raises:
    for rule in rules():
        _a_whole_worker_request_is_servable_by_any_worker_and_takes_an_idle_one(rule)


def test_an_own_limit_kill_of_a_whole_worker_request_fails_without_climbing() raises:
    for rule in rules():
        _an_own_limit_kill_of_a_whole_worker_request_fails_without_climbing(rule)


def test_without_the_flag_a_request_shares_its_worker_as_before() raises:
    for rule in rules():
        _without_the_flag_a_request_shares_its_worker_as_before(rule)


def test_the_flag_changes_nothing_for_a_vm_or_a_whole_machine_lease() raises:
    for rule in rules():
        _the_flag_changes_nothing_for_a_vm_or_a_whole_machine_lease(rule)


def test_a_small_whole_worker_request_still_owns_its_worker() raises:
    for rule in rules():
        _a_small_whole_worker_request_still_owns_its_worker(rule)


def test_a_whole_worker_request_larger_than_the_worker_still_places() raises:
    for rule in rules():
        _a_whole_worker_request_larger_than_the_worker_still_places(rule)


def test_a_whole_worker_request_holds_a_worker_beside_a_whole_node_pool() raises:
    for rule in rules():
        _a_whole_worker_request_holds_a_worker_beside_a_whole_node_pool(rule)


def test_a_whole_worker_lease_is_charged_the_whole_worker() raises:
    for rule in rules():
        _a_whole_worker_lease_is_charged_the_whole_worker(rule)


def test_runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request() raises:
    for rule in rules():
        _runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request(rule)


def test_a_whole_worker_rerun_avoids_the_worker_it_was_lost_on() raises:
    for rule in rules():
        _a_whole_worker_rerun_avoids_the_worker_it_was_lost_on(rule)


def test_a_whole_worker_request_waits_for_a_cordoned_worker() raises:
    for rule in rules():
        _a_whole_worker_request_waits_for_a_cordoned_worker(rule)


def main() raises:
    test_a_whole_worker_request_places_on_an_idle_worker_and_books_all_of_it()
    test_a_whole_worker_request_waits_for_the_worker_to_empty()
    test_a_worker_held_for_a_whole_worker_request_takes_no_later_work()
    test_a_whole_worker_request_is_servable_by_any_worker_and_takes_an_idle_one()
    test_an_own_limit_kill_of_a_whole_worker_request_fails_without_climbing()
    test_without_the_flag_a_request_shares_its_worker_as_before()
    test_the_flag_changes_nothing_for_a_vm_or_a_whole_machine_lease()
    test_a_small_whole_worker_request_still_owns_its_worker()
    test_a_whole_worker_request_larger_than_the_worker_still_places()
    test_a_whole_worker_request_holds_a_worker_beside_a_whole_node_pool()
    test_a_whole_worker_lease_is_charged_the_whole_worker()
    test_runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request()
    test_a_whole_worker_rerun_avoids_the_worker_it_was_lost_on()
    test_a_whole_worker_request_waits_for_a_cordoned_worker()
    print("test_whole_worker: PASS")
