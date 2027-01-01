# =============================================================================
# test_host_end.mojo: a worker whose host is taken back at a given time
# (`Event.HostEnd`): work is placed on it only if its max wall time ends by then,
# its wall time is cut to the time left, and a whole-machine hold on it is
# bounded by the end. Every time is farm time fed to the scheduler; nothing
# waits.
#
# The port of crates/js-sched/tests/host_end.rs: the tests
# `a_job_that_would_outlast_the_host_is_not_placed_on_it`,
# `a_job_ending_exactly_at_the_end_of_the_host_is_placed`,
# `the_time_left_counts_from_now`, `a_job_with_no_wall_time_gets_the_time_left`,
# `an_end_of_none_clears_the_end`, `an_end_for_an_unknown_worker_is_ignored`,
# `a_registration_and_a_change_of_capacity_keep_the_end`,
# `a_probe_is_placed_on_its_worker_only_if_it_ends_by_the_end`,
# `the_deadline_of_a_hold_is_cut_to_the_end_of_the_host`,
# `the_end_bound_of_a_lease_is_cut_to_the_end_of_the_host`,
# `a_host_that_ends_too_soon_is_not_held_for_a_whole_machine_request`,
# `a_request_no_host_can_finish_holds_nothing`,
# `a_job_run_again_has_the_wall_time_given_again`,
# `a_job_run_again_keeps_the_time_it_was_given` and
# `a_job_placed_again_on_an_ending_host_is_cut_anew`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; an action's placement is the
# worker name, empty when it is not placed.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event, Request
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import host_end, max_wall, next_operation
from js_sched.scheduler.whole_api import set_max_wall, whole_mark
from js_sched.testing_whole import Farm, Running, caps, capacity, request, rules, secs, t, w
from js_types.sched import (
    Failure,
    FarmTime,
    LeaseKind,
    LostWhy,
    OperationId,
    Outcome,
    WorkerId,
)
from js_whole import WholeNodeConfig


def _farm(rule: LoadConfig, names: List[String]) raises -> Farm:
    """A farm of the workers `names` under the rule of the suite, the host of `a`
    ending at 100 s."""
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    var f = Farm(s^)
    for name in names:
        f.worker(name)
    _end_a(f, Optional[UInt64](UInt64(100_000)))
    return f^


def _end_a(mut f: Farm, ends_at: Optional[UInt64]) raises:
    """Sets the end of the host of `a`, at the farm time now."""
    var at = Optional[FarmTime]()
    if ends_at:
        at = Optional[FarmTime](t(ends_at.value()))
    var effects = f.feed(Event.HostEnd(w("a"), at^))
    assert_equal(len(effects), 0)


def _names(a: String, b: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    return out^


struct _Action(Movable):
    var operation: OperationId
    var placed: String

    def __init__(out self, operation: OperationId, var placed: String):
        self.operation = operation
        self.placed = placed^


def _action(mut f: Farm, wall_s: Optional[UInt64]) raises -> _Action:
    """Submits an action that may run `wall_s` seconds (none: no wall time) and
    ticks: the operation and where it was placed, if anywhere."""
    f.next_n += 1
    var operation = next_operation(f.s)
    if wall_s:
        set_max_wall(f.s, operation, secs(wall_s.value()))
    f.submit(request(f.next_n, LeaseKind.Action))
    var grants = f.grants()
    var placed = String()
    if len(grants) > 0:
        placed = String(grants[len(grants) - 1].worker.as_str())
    return _Action(operation, placed^)


def _wall_is(f: Farm, op: OperationId, seconds: UInt64) -> Bool:
    var wall = max_wall(f.s, op)
    return Bool(wall) and wall.value() == secs(seconds)


def _a_job_that_would_outlast_the_host_is_not_placed_on_it(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    var job = _action(f, Optional[UInt64](UInt64(101)))
    assert_equal(job.placed, "")
    assert_true(_wall_is(f, job.operation, 101))
    f.worker("b")
    f.beat()
    var grants = f.grants()
    assert_true(len(grants) > 0 and grants[len(grants) - 1].worker == w("b"))


def _a_job_ending_exactly_at_the_end_of_the_host_is_placed(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    var job = _action(f, Optional[UInt64](UInt64(100)))
    assert_equal(job.placed, "a")
    assert_true(_wall_is(f, job.operation, 100))


def _the_time_left_counts_from_now(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    f.at(10_000)
    f.beat()
    assert_equal(_action(f, Optional[UInt64](UInt64(91))).placed, "")
    var long = _action(f, Optional[UInt64](UInt64(90)))
    assert_equal(long.placed, "a")
    assert_true(_wall_is(f, long.operation, 90))
    var short = _action(f, Optional[UInt64](UInt64(40)))
    assert_equal(short.placed, "a")
    assert_true(_wall_is(f, short.operation, 40))


def _a_job_with_no_wall_time_gets_the_time_left(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    var first = _action(f, Optional[UInt64]())
    assert_equal(first.placed, "a")
    assert_true(_wall_is(f, first.operation, 100))
    f.at(10_000)
    f.beat()
    var second = _action(f, Optional[UInt64]())
    assert_equal(second.placed, "a")
    assert_true(_wall_is(f, second.operation, 90))
    var g = _farm(rule, _names("b"))
    var third = _action(g, Optional[UInt64]())
    assert_equal(third.placed, "b")
    assert_false(Bool(max_wall(g.s, third.operation)))


def _an_end_of_none_clears_the_end(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    assert_equal(_action(f, Optional[UInt64](UInt64(101))).placed, "")
    assert_true(host_end(f.s, w("a")).value() == t(100_000))
    _end_a(f, Optional[UInt64]())
    assert_false(Bool(host_end(f.s, w("a"))))
    assert_equal(len(f.grants()), 1)


def _an_end_for_an_unknown_worker_is_ignored(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    var effects = f.feed(Event.HostEnd(w("ghost"), Optional[FarmTime](t(5))))
    assert_equal(len(effects), 0)
    assert_false(Bool(host_end(f.s, w("ghost"))))
    f.worker("ghost")
    assert_false(Bool(host_end(f.s, w("ghost"))))


def _a_registration_and_a_change_of_capacity_keep_the_end(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    f.worker("a")
    assert_true(host_end(f.s, w("a")).value() == t(100_000))
    _ = f.feed(Event.Capacity(w("a"), capacity(), caps()))
    assert_true(host_end(f.s, w("a")).value() == t(100_000))
    assert_equal(_action(f, Optional[UInt64](UInt64(101))).placed, "")


def _pinned(n: UInt8) -> Request:
    var r = request(n, LeaseKind.Action)
    r.pin = Optional[WorkerId](w("a"))
    return r^


def _a_probe_is_placed_on_its_worker_only_if_it_ends_by_the_end(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    # A probe runs on a cordoned worker.
    assert_equal(len(f.feed(Event.Cordon(w("a")))), 0)
    var late = next_operation(f.s)
    set_max_wall(f.s, late, secs(101))
    f.submit(_pinned(40))
    assert_equal(len(f.grants()), 0)
    f.next_n = 41
    var on_time = next_operation(f.s)
    set_max_wall(f.s, on_time, secs(100))
    f.submit(_pinned(41))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == on_time)


def _whole_cfg() -> WholeNodeConfig:
    """Whole-node settings: a drain deadline of a minute from the first moment."""
    var c = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    c.drain_after_ms = 0
    c.drain_deadline_ms = Optional[UInt64](UInt64(60_000))
    c.reserve_backoff_ms = 10_000
    c.max_reserve_attempts = 2
    return c^


def _busy(rule: LoadConfig, names: List[String]) raises -> Farm:
    """A farm of the workers `names`, each with a lease that may run ten minutes
    from farm time zero, then the host of `a` ending at 30 s."""
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    with_whole_node(s, _whole_cfg())
    var f = Farm(s^)
    for name in names:
        f.worker(name)
        _ = f.lease_on(name, secs(600))
    _end_a(f, Optional[UInt64](UInt64(30_000)))
    return f^


def _the_deadline_of_a_hold_is_cut_to_the_end_of_the_host(rule: LoadConfig) raises:
    var f = _busy(rule, _names("a"))
    var op = f.submit_whole(Optional[UInt64](secs(20)))
    assert_equal(len(f.grants()), 0)
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.worker == w("a") and mark.made == t(0) and mark.deadline == t(30_000))


def _the_end_bound_of_a_lease_is_cut_to_the_end_of_the_host(rule: LoadConfig) raises:
    var f = _busy(rule, _names("a"))
    var op = f.submit_whole(Optional[UInt64](secs(20)))
    assert_equal(len(f.grants()), 0)
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.tail_end.value() == t(30_000))


def _a_host_that_ends_too_soon_is_not_held_for_a_whole_machine_request(rule: LoadConfig) raises:
    var f = _busy(rule, _names("a", "b"))
    var op = f.submit_whole(Optional[UInt64](secs(40)))
    assert_equal(len(f.grants()), 0)
    assert_true(f.held_for(op).value() == w("b"))
    assert_true(whole_mark(f.s, op).value().worker == w("b"))


def _a_request_no_host_can_finish_holds_nothing(rule: LoadConfig) raises:
    var f = _busy(rule, _names("a"))
    var op = f.submit_whole(Optional[UInt64](secs(40)))
    assert_equal(len(f.grants()), 0)
    assert_false(Bool(f.held_for(op)))
    assert_false(Bool(whole_mark(f.s, op)))


def _placed_then_lost(mut f: Farm, wall_s: Optional[UInt64]) raises -> OperationId:
    """Submits a job that may run `wall_s` seconds (none: no wall time), places it
    and starts it on `a`, then cordons `a` and its run is lost (the worker's
    daemon restarted), which queues it again and leaves it waiting: the
    operation."""
    f.next_n += 1
    var operation = next_operation(f.s)
    if wall_s:
        set_max_wall(f.s, operation, secs(wall_s.value()))
    f.submit(request(f.next_n, LeaseKind.Action))
    var grants = f.grants()
    var grant = grants[len(grants) - 1].copy()
    assert_true(grant.worker == w("a"), "placed on a")
    f.start(grant)
    var kept = List[Running]()
    for entry in f.running:
        if not (entry.lease == grant.lease):
            kept.append(Running(entry.worker.copy(), entry.lease))
    f.running = kept^
    _ = f.feed(Event.Cordon(w("a")))
    var proposed = f.feed(
        Event.Report(operation, grant.lease, Outcome.Failed(Failure.Lost(LostWhy.DaemonRestarted)))
    )
    for effect in proposed:
        if effect.is_commit():
            _ = f.feed(Event.Committed(effect.record.value().copy()))
    return operation


def _uncordon_a(mut f: Farm) -> List[OperationId]:
    """Uncordons `a`, which places queued work at once: the operations granted."""
    var out = List[OperationId]()
    for effect in f.feed(Event.Uncordon(w("a"))):
        if effect.is_commit() and effect.record.value().is_lease():
            out.append(effect.record.value().lease.value().operation)
    return out^


def _a_job_run_again_has_the_wall_time_given_again(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    _end_a(f, Optional[UInt64]())
    _end_a(f, Optional[UInt64](UInt64(100_000)))
    var operation = _placed_then_lost(f, Optional[UInt64]())
    assert_false(Bool(max_wall(f.s, operation)))
    _end_a(f, Optional[UInt64]())
    var granted = _uncordon_a(f)
    assert_equal(len(granted), 1)
    assert_true(granted[0] == operation)
    assert_false(Bool(max_wall(f.s, operation)))


def _a_job_run_again_keeps_the_time_it_was_given(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    _end_a(f, Optional[UInt64](UInt64(1_000_000)))
    var operation = _placed_then_lost(f, Optional[UInt64](UInt64(300)))
    _end_a(f, Optional[UInt64](UInt64(200_000)))
    assert_true(_wall_is(f, operation, 300))
    assert_equal(len(_uncordon_a(f)), 0)
    assert_true(_wall_is(f, operation, 300))


def _a_job_placed_again_on_an_ending_host_is_cut_anew(rule: LoadConfig) raises:
    var f = _farm(rule, _names("a"))
    var operation = _placed_then_lost(f, Optional[UInt64]())
    assert_false(Bool(max_wall(f.s, operation)))
    f.at(40_000)
    f.beat()
    var granted = _uncordon_a(f)
    assert_equal(len(granted), 1)
    assert_true(granted[0] == operation)
    assert_true(_wall_is(f, operation, 60))


def test_a_job_that_would_outlast_the_host_is_not_placed_on_it() raises:
    for rule in rules():
        _a_job_that_would_outlast_the_host_is_not_placed_on_it(rule)


def test_a_job_ending_exactly_at_the_end_of_the_host_is_placed() raises:
    for rule in rules():
        _a_job_ending_exactly_at_the_end_of_the_host_is_placed(rule)


def test_the_time_left_counts_from_now() raises:
    for rule in rules():
        _the_time_left_counts_from_now(rule)


def test_a_job_with_no_wall_time_gets_the_time_left() raises:
    for rule in rules():
        _a_job_with_no_wall_time_gets_the_time_left(rule)


def test_an_end_of_none_clears_the_end() raises:
    for rule in rules():
        _an_end_of_none_clears_the_end(rule)


def test_an_end_for_an_unknown_worker_is_ignored() raises:
    for rule in rules():
        _an_end_for_an_unknown_worker_is_ignored(rule)


def test_a_registration_and_a_change_of_capacity_keep_the_end() raises:
    for rule in rules():
        _a_registration_and_a_change_of_capacity_keep_the_end(rule)


def test_a_probe_is_placed_on_its_worker_only_if_it_ends_by_the_end() raises:
    for rule in rules():
        _a_probe_is_placed_on_its_worker_only_if_it_ends_by_the_end(rule)


def test_the_deadline_of_a_hold_is_cut_to_the_end_of_the_host() raises:
    for rule in rules():
        _the_deadline_of_a_hold_is_cut_to_the_end_of_the_host(rule)


def test_the_end_bound_of_a_lease_is_cut_to_the_end_of_the_host() raises:
    for rule in rules():
        _the_end_bound_of_a_lease_is_cut_to_the_end_of_the_host(rule)


def test_a_host_that_ends_too_soon_is_not_held_for_a_whole_machine_request() raises:
    for rule in rules():
        _a_host_that_ends_too_soon_is_not_held_for_a_whole_machine_request(rule)


def test_a_request_no_host_can_finish_holds_nothing() raises:
    for rule in rules():
        _a_request_no_host_can_finish_holds_nothing(rule)


def test_a_job_run_again_has_the_wall_time_given_again() raises:
    for rule in rules():
        _a_job_run_again_has_the_wall_time_given_again(rule)


def test_a_job_run_again_keeps_the_time_it_was_given() raises:
    for rule in rules():
        _a_job_run_again_keeps_the_time_it_was_given(rule)


def test_a_job_placed_again_on_an_ending_host_is_cut_anew() raises:
    for rule in rules():
        _a_job_placed_again_on_an_ending_host_is_cut_anew(rule)


def main() raises:
    test_a_job_that_would_outlast_the_host_is_not_placed_on_it()
    test_a_job_ending_exactly_at_the_end_of_the_host_is_placed()
    test_the_time_left_counts_from_now()
    test_a_job_with_no_wall_time_gets_the_time_left()
    test_an_end_of_none_clears_the_end()
    test_an_end_for_an_unknown_worker_is_ignored()
    test_a_registration_and_a_change_of_capacity_keep_the_end()
    test_a_probe_is_placed_on_its_worker_only_if_it_ends_by_the_end()
    test_the_deadline_of_a_hold_is_cut_to_the_end_of_the_host()
    test_the_end_bound_of_a_lease_is_cut_to_the_end_of_the_host()
    test_a_host_that_ends_too_soon_is_not_held_for_a_whole_machine_request()
    test_a_request_no_host_can_finish_holds_nothing()
    test_a_job_run_again_has_the_wall_time_given_again()
    test_a_job_run_again_keeps_the_time_it_was_given()
    test_a_job_placed_again_on_an_ending_host_is_cut_anew()
    print("test_host_end: PASS")
