# =============================================================================
# test_whole_node_view.mojo: the view of a whole-machine request's waiting state
# (`whole_state`) and of the caps' numbers (`whole_summary`): one test per state,
# each driven into it and on to the next, and the summary checked against what
# the caps decide. Every time is farm time fed to the scheduler; nothing waits.
#
# The port of crates/js-sched/tests/whole_node_view.rs: the tests
# `a_request_holds_in_its_first_round_whatever_drain_after_is`,
# `an_early_state_still_maps_to_the_early_reason`,
# `a_hold_shows_its_worker_deadline_and_whether_it_is_draining_until_granted`,
# `a_backed_off_worker_is_barred_until_the_backoff_ends_then_holds_again`,
# `a_hold_is_kept_on_its_worker_past_its_deadline`,
# `a_request_over_max_whole_node_is_stopped_by_the_ceiling_and_then_holds`,
# `the_draining_and_keep_caps_show_as_stops_and_in_the_summary`,
# `the_last_capable_worker_of_an_older_request_stops_the_hold_until_it_is_gone`,
# `a_request_behind_another_holder_is_queued_and_then_holds`,
# `a_request_no_worker_could_hold_is_unservable_until_one_registers`,
# `no_settings_or_no_queued_whole_machine_request_means_no_view`,
# `the_summary_matches_the_caps_at_the_boundary`,
# `the_summary_follows_the_capable_hosts`,
# `an_ended_backoff_shows_queued_until_the_next_round`,
# `a_request_both_barred_and_stopped_shows_the_stop` and
# `an_unservable_request_is_not_shown_as_early`.
#
# Differences from the Rust tests: a `WholeState` has no `==`, so a state is
# read through `_is_holding` and the fields of the state, and a summary's
# reasons through `_waiting`, a list of (reason, count) in the order of the
# reasons; the rigs are `js_sched.testing_whole`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import DaemonInstance, Event
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.view import next_operation, unservable
from js_sched.scheduler.view import waiting as waiting_reason
from js_sched.scheduler.whole_api import whole_mark, whole_wait
from js_sched.scheduler.whole_restore import bar_whole
from js_sched.scheduler.whole_view import WholeReason, WholeState, WholeSummary, whole_state, whole_summary
from js_sched.testing_whole import GIB, Farm, booked, caps, request, secs, t, w
from js_sched.unservable import Unservable
from js_sched.whole.bar import Bar
from js_sched.whole.drain import WholeWait
from js_types.sched import LeaseGrant, LeaseKind, NodePhase, OperationId, Resources
from js_whole import WholeNodeConfig
from js_whole.caps import Blocked


def _cfg(drain_after_ms: UInt64, attempts: UInt32) -> WholeNodeConfig:
    """Whole-node settings: a drain deadline of a minute, a back-off of ten
    seconds, room everywhere, and `drain_after_ms` and `attempts` as given."""
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(9)))
    config.drain_after_ms = drain_after_ms
    config.drain_deadline_ms = Optional[UInt64](UInt64(60_000))
    config.reserve_backoff_ms = 10_000
    config.max_reserve_attempts = attempts
    config.max_draining = 9
    return config^


struct _Busy(Movable):
    var f: Farm
    var grants: List[LeaseGrant]

    def __init__(out self, var f: Farm, var grants: List[LeaseGrant]):
        self.f = f^
        self.grants = grants^


def _busy(var config: WholeNodeConfig, names: List[String], walls: List[UInt64]) raises -> _Busy:
    """A farm of the workers `names` with an action each that may run its wall in
    seconds (the actions go to the least loaded worker, so each worker has
    one)."""
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, config^)
    var f = Farm(s^)
    var grants = List[LeaseGrant]()
    for i in range(len(names)):
        f.worker(names[i])
        var grant = f.lease(secs(walls[i]))
        assert_true(grant.worker == w(names[i]), "one action on each worker")
        grants.append(grant^)
    return _Busy(f^, grants^)


def _names(a: String, b: String = "", c: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    if c != "":
        out.append(c)
    return out^


def _walls(a: UInt64, b: UInt64 = 0, c: UInt64 = 0) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(a)
    if b != 0:
        out.append(b)
    if c != 0:
        out.append(c)
    return out^


def _ask(mut f: Farm) raises -> OperationId:
    """Asks for a whole machine that may run ten minutes, ten seconds after the
    last ask, and runs a round: the operation. Nothing is placed: every worker is
    busy."""
    _ = f.advance(f.now + 10_000)
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    assert_equal(len(f.grants()), 0, "no worker is empty")
    return op


def _state(f: Farm, op: OperationId) -> WholeState:
    var state = whole_state(f.s, op)
    return state.take()


def _summary(f: Farm) -> WholeSummary:
    var summary = whole_summary(f.s)
    return summary.take()


def _tick_at(mut f: Farm, ms: UInt64) raises:
    """A round at `ms` with nothing granted."""
    assert_equal(len(f.advance(ms)), 0)


def _next_round(mut f: Farm) raises:
    """A round a second later with nothing granted."""
    _tick_at(f, f.now + 1_000)


def _is_holding(state: WholeState, worker: String, tail_end: UInt64, made: UInt64, deadline: UInt64) -> Bool:
    """Whether `state` is a hold of `worker` made at `made` ms, due at `deadline`
    ms, draining, with a tail ending at `tail_end` ms."""
    return (
        state.is_holding()
        and state.worker.value() == w(worker)
        and state.made == t(made)
        and state.deadline == t(deadline)
        and state.draining
        and Bool(state.tail_end)
        and state.tail_end.value() == t(tail_end)
    )


@fieldwise_init
struct _Count(Copyable, Movable):
    var reason: WholeReason
    var count: Int


def _waiting(f: Farm, expected: List[_Count]) -> Bool:
    """Whether the summary's reasons are `expected`, in the order of the reasons."""
    var got = _summary(f).waiting.copy()
    if len(got) != len(expected):
        return False
    for i in range(len(got)):
        if not (got[i].reason == expected[i].reason) or got[i].count != expected[i].count:
            return False
    return True


def _counts() -> List[_Count]:
    return List[_Count]()


def _counts1(var a: WholeReason, n: Int) -> List[_Count]:
    var out = List[_Count]()
    out.append(_Count(a^, n))
    return out^


def _counts2(var a: WholeReason, n: Int, var b: WholeReason, m: Int) -> List[_Count]:
    var out = List[_Count]()
    out.append(_Count(a^, n))
    out.append(_Count(b^, m))
    return out^


def test_a_request_holds_in_its_first_round_whatever_drain_after_is() raises:
    var b = _busy(_cfg(30_000, 2), _names("a"), _walls(600))
    ref f = b.f
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    assert_equal(len(f.grants()), 0)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 0, 60_000))
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.worker == w("a") and mark.made == t(0) and mark.deadline == t(60_000))
    assert_true(_waiting(f, _counts1(WholeReason.Holding(), 1)))
    _tick_at(f, 30_000)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 0, 60_000))
    assert_true(_waiting(f, _counts1(WholeReason.Holding(), 1)))


def test_an_early_state_still_maps_to_the_early_reason() raises:
    assert_true(WholeState.Early(t(30_000)).reason_of() == WholeReason.Early())


def test_a_hold_shows_its_worker_deadline_and_whether_it_is_draining_until_granted() raises:
    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref f = b.f
    var op = _ask(f)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 10_000, 70_000))
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.made == t(10_000) and mark.deadline == t(70_000))
    f.finish(b.grants[0])
    var state = _state(f, op)
    assert_true(state.is_holding())
    assert_true(state.worker.value() == w("a"))
    assert_true(state.made == t(10_000) and state.deadline == t(70_000))
    assert_true(state.tail_end.value() == t(600_000))
    assert_false(state.draining)
    var s = _summary(f)
    assert_true(s.marks == 1 and s.draining == 0, "a mark on a worker with no lease")
    var granted = f.advance(20_000)
    assert_equal(len(granted), 1)
    assert_false(Bool(whole_state(f.s, op)))
    assert_true(_waiting(f, _counts()))


def test_a_backed_off_worker_is_barred_until_the_backoff_ends_then_holds_again() raises:
    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref f = b.f
    var op = _ask(f)
    bar_whole(f.s, op, w("a"), Bar.Backoff(t(80_000)))
    _tick_at(f, 70_000)
    var barred = _state(f, op)
    assert_true(barred.is_barred())
    assert_equal(len(barred.workers), 1)
    assert_true(barred.workers.value_ref(0) == t(80_000))
    assert_true(_waiting(f, _counts1(WholeReason.Barred(), 1)))
    _tick_at(f, 79_999)
    assert_true(_state(f, op).is_barred())
    _tick_at(f, 80_000)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 80_000, 140_000))
    f.finish(b.grants[0])
    assert_equal(len(f.advance(90_000)), 1)
    assert_false(Bool(whole_state(f.s, op)))


def test_a_hold_is_kept_on_its_worker_past_its_deadline() raises:
    var b = _busy(_cfg(0, 2), _names("a", "b"), _walls(600, 1_200))
    ref f = b.f
    var op = _ask(f)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 10_000, 70_000))
    _tick_at(f, 70_000)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 10_000, 70_000))
    _tick_at(f, 130_000)
    assert_true(_is_holding(_state(f, op), "a", 600_000, 10_000, 70_000))
    f.finish(b.grants[0])
    var granted = f.advance(140_000)
    assert_equal(len(granted), 1)
    assert_true(granted[0].operation == op and granted[0].worker == w("a"))
    assert_false(Bool(whole_state(f.s, op)))


def test_a_request_over_max_whole_node_is_stopped_by_the_ceiling_and_then_holds() raises:
    var c = _cfg(0, 2)
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var b = _busy(c^, _names("a", "b"), _walls(600, 600))
    ref f = b.f
    var first = _ask(f)
    var second = _ask(f)
    assert_true(_state(f, first).is_holding())
    var stopped = _state(f, second)
    assert_true(stopped.is_stopped())
    assert_true(stopped.wait.value() == WholeWait.Cap(Blocked.Ceiling()))
    assert_true(whole_wait(f.s, second).value() == WholeWait.Cap(Blocked.Ceiling()))
    assert_true(Bool(forget_queued(f.s, first)))
    assert_false(Bool(whole_state(f.s, first)))
    _next_round(f)
    assert_true(_state(f, second).is_holding())
    assert_false(Bool(whole_wait(f.s, second)))


def test_the_draining_and_keep_caps_show_as_stops_and_in_the_summary() raises:
    var c = _cfg(0, 2)
    c.max_draining = 1
    var b = _busy(c^, _names("a", "b"), _walls(600, 600))
    ref f = b.f
    var first = _ask(f)
    var second = _ask(f)
    var why = WholeWait.Cap(Blocked.MaxDraining())
    var stopped = _state(f, second)
    assert_true(stopped.is_stopped() and stopped.wait.value() == why)
    assert_true(whole_wait(f.s, second).value() == why)
    var s = _summary(f)
    assert_true(s.draining == 1 and s.max_draining == 1 and s.marks == 1)
    assert_true(
        _waiting(
            f,
            _counts2(WholeReason.Holding(), 1, WholeReason.Cap(Blocked.MaxDraining()), 1),
        )
    )
    assert_true(Bool(forget_queued(f.s, first)))

    var k = _cfg(0, 2)
    k.keep_for_ordinary = 1
    var g = _busy(k^, _names("a", "b", "c"), _walls(600, 600, 600))
    ref h = g.f
    _ = _ask(h)
    _ = _ask(h)
    var third = _ask(h)
    var keep = WholeWait.Cap(Blocked.KeepForOrdinary())
    var kept = _state(h, third)
    assert_true(kept.is_stopped() and kept.wait.value() == keep)
    assert_true(whole_wait(h.s, third).value() == keep)
    var hs = _summary(h)
    assert_true(
        hs.whole == 2 and hs.ceiling == 2 and hs.capable_hosts == 3 and hs.keep_for_ordinary == 1
    )


def _worker(mut f: Farm, name: String, cores: UInt64) raises:
    _ = f.feed(
        Event.WorkerUp(
            w(name),
            DaemonInstance.new(name),
            False,
            Resources.new(cores * 1_000, 2 * cores * GIB),
            caps(),
        )
    )
    f.workers.append(w(name))


struct _LastCapable(Movable):
    var f: Farm
    var whole: OperationId
    var ordinary: OperationId

    def __init__(out self, var f: Farm, whole: OperationId, ordinary: OperationId):
        self.f = f^
        self.whole = whole
        self.ordinary = ordinary


def _last_capable_farm() raises -> _LastCapable:
    """A worker `a` of 16 cores with one action that ends sooner than the one `b`
    of 8 cores has (when there is a `b`), and an ordinary action of 16 cores,
    which only `a` can ever run, waiting ahead of the whole-machine request asked
    next: the farm, the request and the ordinary action."""
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, _cfg(0, 2))
    var f = Farm(s^)
    _worker(f, "a", 16)
    _ = f.lease(secs(60))
    f.next_n += 1
    var ordinary_op = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.Action)
    r.resources = Resources.new(16_000, GIB)
    f.submit(r^)
    assert_equal(len(f.grants()), 0, "a is not free enough for it")
    var whole = _ask(f)
    return _LastCapable(f^, whole, ordinary_op)


def test_the_last_capable_worker_of_an_older_request_stops_the_hold_until_it_is_gone() raises:
    var l = _last_capable_farm()
    ref f = l.f
    var stopped = _state(f, l.whole)
    assert_true(stopped.is_stopped() and stopped.wait.value() == WholeWait.LastCapable())
    assert_true(whole_wait(f.s, l.whole).value() == WholeWait.LastCapable())
    assert_true(_waiting(f, _counts1(WholeReason.LastCapable(), 1)))
    assert_false(Bool(whole_state(f.s, l.ordinary)), "not a whole-machine request")
    assert_true(Bool(forget_queued(f.s, l.ordinary)))
    _next_round(f)
    assert_true(_state(f, l.whole).is_holding())


def test_a_request_behind_another_holder_is_queued_and_then_holds() raises:
    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref f = b.f
    var first = _ask(f)
    var second = _ask(f)
    assert_true(_state(f, first).is_holding())
    assert_true(_state(f, second).is_queued())
    assert_false(Bool(whole_wait(f.s, second)))
    assert_true(_waiting(f, _counts2(WholeReason.Holding(), 1, WholeReason.Queued(), 1)))
    assert_true(Bool(forget_queued(f.s, first)))
    _next_round(f)
    assert_true(_state(f, second).is_holding())


def test_a_request_no_worker_could_hold_is_unservable_until_one_registers() raises:
    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref f = b.f
    f.next_n += 1
    var big = request(f.next_n, LeaseKind.WholeMachine)
    big.resources = Resources.new(64_000, GIB)
    var op = next_operation(f.s)
    f.submit(big^)
    assert_equal(len(f.grants()), 0)
    var reason = waiting_reason(f.s, op).value()
    var cause = unservable(f.s, op).value().copy()
    assert_equal(String(cause), reason)
    assert_true(cause == Unservable.TooLarge(1, Resources.new(64_000, GIB)))
    var state = _state(f, op)
    assert_true(state.is_unservable())
    assert_equal(state.reason, reason)
    assert_true(state.cause.value() == cause)
    assert_true(_waiting(f, _counts1(WholeReason.Unservable(), 1)))
    _ = f.feed(
        Event.WorkerUp(
            w("big"),
            DaemonInstance.new("big"),
            False,
            Resources.new(64_000, 128 * GIB),
            caps(),
        )
    )
    f.workers.append(w("big"))
    var granted = f.advance(f.now + 1_000)
    assert_equal(len(granted), 1, "the empty large worker is taken at once")
    assert_false(Bool(whole_state(f.s, op)))


def test_no_settings_or_no_queued_whole_machine_request_means_no_view() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    var f = Farm(s^)
    f.worker("a")
    _ = f.lease(secs(600))
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    assert_equal(len(f.grants()), 0)
    assert_false(Bool(whole_state(f.s, op)))
    assert_false(Bool(whole_summary(f.s)))

    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref g = b.f
    g.next_n += 1
    var ordinary = next_operation(g.s)
    var r = request(g.next_n, LeaseKind.Action)
    r.resources = Resources.new(8_000, GIB)
    g.submit(r^)
    assert_equal(len(g.grants()), 0)
    assert_false(Bool(whole_state(g.s, ordinary)))
    assert_false(Bool(whole_state(g.s, OperationId(9_999))))
    assert_true(_waiting(g, _counts()))
    var whole = _ask(g)
    assert_true(Bool(whole_state(g.s, whole)))
    assert_true(Bool(forget_queued(g.s, whole)))
    assert_false(Bool(whole_state(g.s, whole)))
    var s2 = _summary(g)
    assert_true(s2.marks == 0 and s2.whole == 0)
    assert_true(_waiting(g, _counts()))


def test_the_summary_matches_the_caps_at_the_boundary() raises:
    var c = _cfg(0, 2)
    c.max_whole_node = Optional[UInt64](UInt64(2))
    var b = _busy(c^, _names("a", "b", "c"), _walls(600, 600, 600))
    ref f = b.f
    var first = _ask(f)
    _ = _ask(f)
    var third = _ask(f)
    var stopped = _state(f, third)
    assert_true(stopped.is_stopped() and stopped.wait.value() == WholeWait.Cap(Blocked.Ceiling()))
    assert_true(
        _waiting(
            f,
            _counts2(WholeReason.Holding(), 2, WholeReason.Cap(Blocked.Ceiling()), 1),
        )
    )
    var s = _summary(f)
    assert_equal(s.held, 0)
    assert_equal(s.marks, 2)
    assert_equal(s.whole, 2)
    assert_equal(s.draining, 2)
    assert_equal(s.ceiling, 2)
    assert_equal(s.max_whole_node.value(), 2)
    assert_equal(s.capable_hosts, 3)
    assert_equal(s.keep_for_ordinary, 0)
    assert_equal(s.max_draining, 9)
    var holding = _state(f, first)
    assert_true(holding.is_holding())
    var worker = holding.worker.value().copy()
    for i in range(len(b.grants)):
        if b.grants[i].worker == worker:
            f.finish(b.grants[i])
            break
    assert_equal(len(f.advance(f.now + 1_000)), 1)
    assert_false(Bool(whole_state(f.s, first)))
    var after = _summary(f)
    assert_true(after.held == 1 and after.marks == 1 and after.whole == 2 and after.draining == 1)
    assert_equal(after.whole, after.ceiling)
    assert_true(
        _waiting(
            f,
            _counts2(WholeReason.Holding(), 1, WholeReason.Cap(Blocked.Ceiling()), 1),
        )
    )


def test_the_summary_follows_the_capable_hosts() raises:
    var c = _cfg(0, 2)
    c.keep_for_ordinary = 1
    var b = _busy(c^, _names("a", "b", "c"), _walls(600, 600, 600))
    ref f = b.f
    var s = _summary(f)
    assert_true(s.capable_hosts == 3 and s.ceiling == 2 and s.whole == 0)
    assert_true(_waiting(f, _counts()))
    _ = f.feed(Event.Phase(w("c"), NodePhase.Draining()))
    var after = _summary(f)
    assert_true(after.capable_hosts == 2 and after.ceiling == 1)
    assert_equal(after.max_whole_node.value(), 9)
    assert_equal(after.max_draining, 9)


def test_an_ended_backoff_shows_queued_until_the_next_round() raises:
    var b = _busy(_cfg(0, 2), _names("a"), _walls(600))
    ref f = b.f
    var op = _ask(f)
    bar_whole(f.s, op, w("a"), Bar.Backoff(t(80_000)))
    _tick_at(f, 70_000)
    assert_true(_state(f, op).is_barred())
    f.at(85_000)
    f.beat()
    assert_true(_state(f, op).is_queued())
    _tick_at(f, 85_000)
    assert_true(_state(f, op).is_holding())


def test_a_request_both_barred_and_stopped_shows_the_stop() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, _cfg(0, 2))
    var f = Farm(s^)
    _worker(f, "a", 8)
    assert_true(f.lease(secs(60)).worker == w("a"))
    _worker(f, "b", 16)
    assert_true(f.lease(secs(600)).worker == w("b"))
    f.next_n += 1
    var r = request(f.next_n, LeaseKind.Action)
    r.resources = Resources.new(16_000, GIB)
    f.submit(r^)
    assert_equal(len(f.grants()), 0, "only b could run it, and it is busy")
    var op = _ask(f)
    assert_true(_is_holding(_state(f, op), "a", 60_000, 10_000, 70_000))
    bar_whole(f.s, op, w("a"), Bar.Backoff(t(80_000)))
    _tick_at(f, 70_000)
    assert_true(whole_wait(f.s, op).value() == WholeWait.LastCapable())
    var stopped = _state(f, op)
    assert_true(stopped.is_stopped() and stopped.wait.value() == WholeWait.LastCapable())


def test_an_unservable_request_is_not_shown_as_early() raises:
    var b = _busy(_cfg(30_000, 2), _names("a"), _walls(600))
    ref f = b.f
    f.next_n += 1
    var op = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.WholeMachine)
    r.resources = Resources.new(64_000, GIB)
    f.submit(r^)
    assert_equal(len(f.grants()), 0)
    assert_true(_state(f, op).is_unservable())


def main() raises:
    test_a_request_holds_in_its_first_round_whatever_drain_after_is()
    test_an_early_state_still_maps_to_the_early_reason()
    test_a_hold_shows_its_worker_deadline_and_whether_it_is_draining_until_granted()
    test_a_backed_off_worker_is_barred_until_the_backoff_ends_then_holds_again()
    test_a_hold_is_kept_on_its_worker_past_its_deadline()
    test_a_request_over_max_whole_node_is_stopped_by_the_ceiling_and_then_holds()
    test_the_draining_and_keep_caps_show_as_stops_and_in_the_summary()
    test_the_last_capable_worker_of_an_older_request_stops_the_hold_until_it_is_gone()
    test_a_request_behind_another_holder_is_queued_and_then_holds()
    test_a_request_no_worker_could_hold_is_unservable_until_one_registers()
    test_no_settings_or_no_queued_whole_machine_request_means_no_view()
    test_the_summary_matches_the_caps_at_the_boundary()
    test_the_summary_follows_the_capable_hosts()
    test_an_ended_backoff_shows_queued_until_the_next_round()
    test_a_request_both_barred_and_stopped_shows_the_stop()
    test_an_unservable_request_is_not_shown_as_early()
    print("test_whole_node_view: PASS")
