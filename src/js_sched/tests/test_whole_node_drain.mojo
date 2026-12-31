# =============================================================================
# test_whole_node_drain.mojo: how a blocked whole-machine request holds a busy
# worker: the mark made at once in the first round whatever the deprecated
# `drain_after_ms` is, the deadline that gives up nothing, the settings that do
# nothing now, the mark's life through placement, cancel and a worker that goes
# away, and a back-off against the only worker. Every time is farm time fed to
# the scheduler; nothing waits.
#
# The port of crates/js-sched/tests/whole_node_drain.rs: the tests
# `without_settings_a_blocked_request_holds_at_once_and_has_no_mark`,
# `a_busy_worker_is_held_in_the_first_round_whatever_drain_after`,
# `a_later_action_is_held_back_from_the_worker_a_request_holds_from_the_start`,
# `a_quiet_worker_is_taken_at_once_whatever_drain_after`,
# `a_whole_request_waits_past_the_old_deadline_without_giving_up`,
# `past_its_deadline_a_mark_is_not_moved_to_another_busy_worker`,
# `past_its_deadline_a_marked_worker_takes_no_later_ordinary_work`,
# `deprecated_max_reserve_attempts_does_nothing`,
# `deprecated_drain_after_does_nothing`,
# `with_no_drain_deadline_the_deadline_is_the_wall_limit`,
# `a_request_with_no_wall_time_and_no_drain_deadline_has_no_end`,
# `placement_clears_the_mark`, `a_cancelled_request_has_no_mark`,
# `a_worker_that_goes_away_moves_the_mark`, `the_deadline_stops_nothing`,
# `a_backed_off_worker_that_empties_is_taken_only_after_the_backoff` and
# `the_only_worker_is_taken_when_it_empties_during_a_backoff`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; a `WholeState` has no `==`, so
# the hold is checked field by field; the runs a test compares are structs with
# an `_equal` function.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.view import leases_held
from js_sched.scheduler.whole_api import whole_mark
from js_sched.scheduler.whole_restore import bar_whole, whole_barred
from js_sched.scheduler.whole_view import WholeReason, whole_state, whole_summary
from js_sched.testing_whole import Farm, request, rules, secs, t, w
from js_sched.whole.bar import Bar
from js_sched.whole.drain import WholeMark
from js_types.sched import FarmTime, LeaseGrant, LeaseKind, OperationId, WorkerId
from js_whole import WholeNodeConfig

comptime MAX_WALL: UInt64 = 600


def _cfg(drain_after_ms: UInt64, attempts: UInt32) -> WholeNodeConfig:
    """Whole-node settings: a drain deadline of a minute, a back-off of ten
    seconds, and the deprecated `drain_after_ms` and `attempts` as given."""
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    config.drain_after_ms = drain_after_ms
    config.drain_deadline_ms = Optional[UInt64](UInt64(60_000))
    config.reserve_backoff_ms = 10_000
    config.max_reserve_attempts = attempts
    return config^


def _farm(rule: LoadConfig, var config: Optional[WholeNodeConfig]) -> Farm:
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    if config:
        with_whole_node(s, config.take())
    return Farm(s^)


def _busy(rule: LoadConfig, var config: Optional[WholeNodeConfig]) raises -> Farm:
    """One worker `a` with a lease that may run ten minutes, from farm time
    zero."""
    var f = _farm(rule, config^)
    f.worker("a")
    _ = f.lease(secs(MAX_WALL))
    return f^


def _ask(mut f: Farm) raises -> OperationId:
    """Submits a whole-machine request with the ten-minute wall time at the
    current farm time and ticks."""
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    assert_equal(len(f.grants()), 0)
    return op


def _tick_at(mut f: Farm, ms: UInt64) raises:
    assert_equal(len(f.advance(ms)), 0)


def _mark(f: Farm, op: OperationId) -> Optional[WholeMark]:
    return whole_mark(f.s, op)


def _same_mark(a: Optional[WholeMark], b: Optional[WholeMark]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _held(f: Farm, op: OperationId, name: String) -> Bool:
    var held = f.held_for(op)
    return Bool(held) and held.value() == w(name)


def _is_holding(f: Farm, op: OperationId, made: UInt64, deadline: UInt64, tail_end: UInt64) -> Bool:
    var state = whole_state(f.s, op)
    if not state:
        return False
    var s = state.value().copy()
    return (
        s.is_holding()
        and s.worker.value() == w("a")
        and s.made == t(made)
        and s.deadline == t(deadline)
        and s.draining
        and Bool(s.tail_end)
        and s.tail_end.value() == t(tail_end)
    )


def _without_settings_a_blocked_request_holds_at_once_and_has_no_mark(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig]())
    var op = _ask(f)
    assert_true(_held(f, op, "a"))
    assert_false(Bool(_mark(f, op)))
    _ = f.advance(10_000_000)
    assert_true(_held(f, op, "a"))


def _a_busy_worker_is_held_in_the_first_round_whatever_drain_after(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(30_000, 2)))
    _ = f.advance(1_000)
    var op = _ask(f)
    assert_true(_held(f, op, "a"))
    var m = _mark(f, op).value().copy()
    assert_true(m.worker == w("a") and m.made == t(1_000) and m.deadline == t(61_000))
    assert_true(_is_holding(f, op, 1_000, 61_000, 600_000))
    var waiting = whole_summary(f.s).value().waiting.copy()
    var holding = 0
    var early = False
    for entry in waiting:
        if entry.reason == WholeReason.Holding():
            holding = entry.count
        if entry.reason == WholeReason.Early():
            early = True
    assert_equal(holding, 1)
    assert_false(early)
    _tick_at(f, 30_999)
    _tick_at(f, 31_000)
    assert_true(_mark(f, op).value() == m)
    assert_true(_is_holding(f, op, 1_000, 61_000, 600_000))


def _a_later_action_is_held_back_from_the_worker_a_request_holds_from_the_start(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(30_000, 2)))
    var op = _ask(f)
    assert_true(_held(f, op, "a"))
    f.next_n += 1
    f.submit(request(f.next_n, LeaseKind.Action))
    assert_equal(len(f.grants()), 0)
    assert_true(_held(f, op, "a"))


def _a_quiet_worker_is_taken_at_once_whatever_drain_after(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(30_000, 2)))
    f.worker("b")
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("b"))
    assert_false(Bool(_mark(f, op)))


def _a_whole_request_waits_past_the_old_deadline_without_giving_up(rule: LoadConfig) raises:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    _ = f.advance(5_000)
    var op = _ask(f)
    var first = _mark(f, op).value().copy()
    assert_true(first.made == t(5_000) and first.deadline == t(65_000))
    var times = List[UInt64]()
    times.append(64_999)
    times.append(65_000)
    times.append(75_000)
    times.append(500_000)
    for at in times:
        _tick_at(f, at)
        assert_true(_mark(f, op).value() == first, "at " + String(at))
        assert_true(_held(f, op, "a"), "at " + String(at))
        assert_equal(len(whole_barred(f.s, op, t(at))), 0)
    f.finish(lease)
    var grants = f.advance(500_001)
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("a"))
    assert_false(Bool(_mark(f, op)))


def _past_its_deadline_a_mark_is_not_moved_to_another_busy_worker(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("b")
    _ = f.lease_on("b", secs(MAX_WALL * 2))
    var op = _ask(f)
    var m = _mark(f, op).value().copy()
    assert_true(m.worker == w("a") and m.deadline == t(60_000))
    _tick_at(f, 60_000)
    _tick_at(f, 70_000)
    _tick_at(f, 300_000)
    assert_true(_held(f, op, "a"))
    assert_true(_mark(f, op).value() == m)


def _past_its_deadline_a_marked_worker_takes_no_later_ordinary_work(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    var op = _ask(f)
    _tick_at(f, 60_000)
    f.next_n += 1
    f.submit(request(f.next_n, LeaseKind.Action))
    assert_equal(len(f.grants()), 0)
    assert_true(_held(f, op, "a"))


struct _Attempts(Movable):
    var made: Optional[WholeMark]
    var later: Optional[WholeMark]
    var held: Optional[WorkerId]

    def __init__(
        out self,
        var made: Optional[WholeMark],
        var later: Optional[WholeMark],
        var held: Optional[WorkerId],
    ):
        self.made = made^
        self.later = later^
        self.held = held^


def _attempts_run(rule: LoadConfig, attempts: UInt32) raises -> _Attempts:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(0, attempts)))
    var op = _ask(f)
    var made = _mark(f, op)
    _tick_at(f, 60_000)
    _tick_at(f, 400_000)
    return _Attempts(made^, _mark(f, op), f.held_for(op))


def _deprecated_max_reserve_attempts_does_nothing(rule: LoadConfig) raises:
    var one = _attempts_run(rule, 1)
    assert_true(one.made.value().deadline == t(60_000))
    assert_true(_same_mark(one.later, one.made))
    assert_true(one.held.value() == w("a"))
    var five = _attempts_run(rule, 5)
    assert_true(_same_mark(five.made, one.made))
    assert_true(_same_mark(five.later, one.later))
    assert_true(five.held.value() == one.held.value())


struct _Drain(Movable):
    var made: Optional[WholeMark]
    var seen: List[Optional[WholeMark]]
    var held: List[Optional[WorkerId]]
    var granted: List[LeaseGrant]
    var granted_op: List[Bool]
    var after: Optional[WholeMark]

    def __init__(out self):
        self.made = Optional[WholeMark]()
        self.seen = List[Optional[WholeMark]]()
        self.held = List[Optional[WorkerId]]()
        self.granted = List[LeaseGrant]()
        self.granted_op = List[Bool]()
        self.after = Optional[WholeMark]()


def _drain_run(rule: LoadConfig, drain_after_ms: UInt64) raises -> _Drain:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(drain_after_ms, 2)))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    _ = f.advance(5_000)
    var op = _ask(f)
    var run = _Drain()
    run.made = _mark(f, op)
    var times = List[UInt64]()
    times.append(6_000)
    times.append(34_999)
    times.append(35_000)
    times.append(65_000)
    times.append(500_000)
    for at in times:
        _tick_at(f, at)
        run.seen.append(_mark(f, op))
        run.held.append(f.held_for(op))
    f.finish(lease)
    var grants = f.advance(500_001)
    for g in grants:
        run.granted_op.append(g.operation == op)
        run.granted.append(g.copy())
    run.after = _mark(f, op)
    return run^


def _same_drain(a: _Drain, b: _Drain) -> Bool:
    if not _same_mark(a.made, b.made) or not _same_mark(a.after, b.after):
        return False
    if len(a.seen) != len(b.seen) or len(a.granted) != len(b.granted):
        return False
    for i in range(len(a.seen)):
        if not _same_mark(a.seen[i], b.seen[i]):
            return False
        if Bool(a.held[i]) != Bool(b.held[i]):
            return False
        if a.held[i] and not (a.held[i].value() == b.held[i].value()):
            return False
    for i in range(len(a.granted)):
        if a.granted_op[i] != b.granted_op[i] or not (a.granted[i].worker == b.granted[i].worker):
            return False
    return True


def _deprecated_drain_after_does_nothing(rule: LoadConfig) raises:
    var zero = _drain_run(rule, 0)
    var expected = Optional[WholeMark](
        WholeMark(
            worker=w("a"),
            made=t(5_000),
            deadline=t(65_000),
            tail_end=Optional[FarmTime](t(600_000)),
        )
    )
    assert_true(_same_mark(zero.made, expected))
    assert_equal(len(zero.seen), 5)
    for i in range(5):
        assert_true(_same_mark(zero.seen[i], expected))
        assert_true(zero.held[i].value() == w("a"))
    assert_equal(len(zero.granted), 1)
    assert_true(zero.granted_op[0] and zero.granted[0].worker == w("a"))
    assert_false(Bool(zero.after))
    assert_true(_same_drain(_drain_run(rule, 30_000), zero))
    assert_true(_same_drain(_drain_run(rule, UInt64.MAX), zero))


def _with_no_drain_deadline_the_deadline_is_the_wall_limit(rule: LoadConfig) raises:
    var c = _cfg(0, 2)
    c.drain_deadline_ms = Optional[UInt64]()
    var f = _busy(rule, Optional[WholeNodeConfig](c^))
    _ = f.advance(2_000)
    var op = _ask(f)
    var m = _mark(f, op).value().copy()
    assert_true(m.deadline == t(2_000 + MAX_WALL * 1_000))
    _tick_at(f, 2_000 + MAX_WALL * 3_000)
    assert_true(_mark(f, op).value() == m)


def _a_request_with_no_wall_time_and_no_drain_deadline_has_no_end(rule: LoadConfig) raises:
    var c = _cfg(0, 2)
    c.drain_deadline_ms = Optional[UInt64]()
    var f = _busy(rule, Optional[WholeNodeConfig](c^))
    var op = f.submit_whole(Optional[UInt64]())
    assert_equal(len(f.grants()), 0)
    assert_true(_mark(f, op).value().deadline == t(UInt64.MAX))
    _tick_at(f, 10_000_000)
    assert_true(_held(f, op, "a"))


def _placement_clears_the_mark(rule: LoadConfig) raises:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    var op = _ask(f)
    assert_true(Bool(_mark(f, op)))
    _ = f.advance(20_000)
    f.finish(lease)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op)
    assert_false(Bool(_mark(f, op)))
    assert_false(Bool(f.held_for(op)))


def _a_cancelled_request_has_no_mark(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    var op = _ask(f)
    _tick_at(f, 60_000)
    assert_true(Bool(_mark(f, op)))
    assert_true(Bool(forget_queued(f.s, op)))
    assert_false(Bool(_mark(f, op)))
    var op2 = _ask(f)
    assert_false(op == op2)
    var m = _mark(f, op2).value().copy()
    assert_true(m.worker == w("a") and m.made == t(60_000))
    assert_true(Bool(forget_queued(f.s, op2)))
    assert_false(Bool(_mark(f, op2)))


def _a_worker_that_goes_away_moves_the_mark(rule: LoadConfig) raises:
    var f = _busy(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("b")
    _ = f.lease_on("b", secs(MAX_WALL * 2))
    var op = _ask(f)
    assert_true(_held(f, op, "a"))
    _ = f.advance(20_000)
    _ = f.feed(Event.Cordon(w("a")))
    _ = f.grants()
    assert_true(_held(f, op, "b"))
    # A mark pushed off a worker that can no longer hold its request keeps the time
    # it was made (0), not the time of the move; the deadline follows the move.
    var m = _mark(f, op).value().copy()
    assert_true(m.made == t(0) and m.deadline == t(80_000))
    assert_equal(len(whole_barred(f.s, op, t(20_000))), 0)


def _the_deadline_stops_nothing(rule: LoadConfig) raises:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    var op = _ask(f)
    _ = f.advance(59_999)
    f.at(60_000)
    f.beat()
    var effects = f.feed(Event.Tick())
    assert_equal(len(effects), 0)
    assert_true(Bool(_mark(f, op)))
    assert_equal(leases_held(f.s), 1)
    f.finish(lease)
    assert_equal(leases_held(f.s), 0)


def _a_backed_off_worker_that_empties_is_taken_only_after_the_backoff(rule: LoadConfig) raises:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("a")
    var short = f.lease(secs(MAX_WALL))
    f.worker("b")
    _ = f.lease_on("b", secs(MAX_WALL * 2))
    var op = _ask(f)
    assert_true(_held(f, op, "a"))
    bar_whole(f.s, op, w("a"), Bar.Backoff(t(70_000)))
    _tick_at(f, 1_000)
    assert_true(_held(f, op, "b"))
    f.finish(short)
    _tick_at(f, 69_999)
    var grants = f.advance(70_000)
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("a"))


def _the_only_worker_is_taken_when_it_empties_during_a_backoff(rule: LoadConfig) raises:
    var f = _farm(rule, Optional[WholeNodeConfig](_cfg(0, 2)))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    var op = _ask(f)
    bar_whole(f.s, op, w("a"), Bar.Backoff(t(70_000)))
    _tick_at(f, 1_000)
    assert_false(Bool(f.held_for(op)))
    f.finish(lease)
    var grants = f.advance(65_000)
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("a"))
    assert_false(Bool(_mark(f, op)))


def test_without_settings_a_blocked_request_holds_at_once_and_has_no_mark() raises:
    for rule in rules():
        _without_settings_a_blocked_request_holds_at_once_and_has_no_mark(rule)


def test_a_busy_worker_is_held_in_the_first_round_whatever_drain_after() raises:
    for rule in rules():
        _a_busy_worker_is_held_in_the_first_round_whatever_drain_after(rule)


def test_a_later_action_is_held_back_from_the_worker_a_request_holds_from_the_start() raises:
    for rule in rules():
        _a_later_action_is_held_back_from_the_worker_a_request_holds_from_the_start(rule)


def test_a_quiet_worker_is_taken_at_once_whatever_drain_after() raises:
    for rule in rules():
        _a_quiet_worker_is_taken_at_once_whatever_drain_after(rule)


def test_a_whole_request_waits_past_the_old_deadline_without_giving_up() raises:
    for rule in rules():
        _a_whole_request_waits_past_the_old_deadline_without_giving_up(rule)


def test_past_its_deadline_a_mark_is_not_moved_to_another_busy_worker() raises:
    for rule in rules():
        _past_its_deadline_a_mark_is_not_moved_to_another_busy_worker(rule)


def test_past_its_deadline_a_marked_worker_takes_no_later_ordinary_work() raises:
    for rule in rules():
        _past_its_deadline_a_marked_worker_takes_no_later_ordinary_work(rule)


def test_deprecated_max_reserve_attempts_does_nothing() raises:
    for rule in rules():
        _deprecated_max_reserve_attempts_does_nothing(rule)


def test_deprecated_drain_after_does_nothing() raises:
    for rule in rules():
        _deprecated_drain_after_does_nothing(rule)


def test_with_no_drain_deadline_the_deadline_is_the_wall_limit() raises:
    for rule in rules():
        _with_no_drain_deadline_the_deadline_is_the_wall_limit(rule)


def test_a_request_with_no_wall_time_and_no_drain_deadline_has_no_end() raises:
    for rule in rules():
        _a_request_with_no_wall_time_and_no_drain_deadline_has_no_end(rule)


def test_placement_clears_the_mark() raises:
    for rule in rules():
        _placement_clears_the_mark(rule)


def test_a_cancelled_request_has_no_mark() raises:
    for rule in rules():
        _a_cancelled_request_has_no_mark(rule)


def test_a_worker_that_goes_away_moves_the_mark() raises:
    for rule in rules():
        _a_worker_that_goes_away_moves_the_mark(rule)


def test_the_deadline_stops_nothing() raises:
    for rule in rules():
        _the_deadline_stops_nothing(rule)


def test_a_backed_off_worker_that_empties_is_taken_only_after_the_backoff() raises:
    for rule in rules():
        _a_backed_off_worker_that_empties_is_taken_only_after_the_backoff(rule)


def test_the_only_worker_is_taken_when_it_empties_during_a_backoff() raises:
    for rule in rules():
        _the_only_worker_is_taken_when_it_empties_during_a_backoff(rule)


def main() raises:
    test_without_settings_a_blocked_request_holds_at_once_and_has_no_mark()
    test_a_busy_worker_is_held_in_the_first_round_whatever_drain_after()
    test_a_later_action_is_held_back_from_the_worker_a_request_holds_from_the_start()
    test_a_quiet_worker_is_taken_at_once_whatever_drain_after()
    test_a_whole_request_waits_past_the_old_deadline_without_giving_up()
    test_past_its_deadline_a_mark_is_not_moved_to_another_busy_worker()
    test_past_its_deadline_a_marked_worker_takes_no_later_ordinary_work()
    test_deprecated_max_reserve_attempts_does_nothing()
    test_deprecated_drain_after_does_nothing()
    test_with_no_drain_deadline_the_deadline_is_the_wall_limit()
    test_a_request_with_no_wall_time_and_no_drain_deadline_has_no_end()
    test_placement_clears_the_mark()
    test_a_cancelled_request_has_no_mark()
    test_a_worker_that_goes_away_moves_the_mark()
    test_the_deadline_stops_nothing()
    test_a_backed_off_worker_that_empties_is_taken_only_after_the_backoff()
    test_the_only_worker_is_taken_when_it_empties_during_a_backoff()
    print("test_whole_node_drain: PASS")
