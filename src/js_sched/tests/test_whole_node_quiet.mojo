# =============================================================================
# test_whole_node_quiet.mojo: whole-machine requests that take a quiet worker at
# once, against the caps: `max_whole_node`, `keep_for_ordinary`, `max_draining`
# and the platforms that share them, and the probes pinned to a worker. Every
# time is farm time fed to the scheduler; nothing waits.
#
# The port of crates/js-sched/tests/whole_node_quiet.rs: the tests
# `a_quiet_worker_is_not_taken_at_max_whole_node`,
# `one_below_max_whole_node_a_quiet_worker_is_taken`,
# `with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones`,
# `max_whole_node_caps_a_pool_with_more_workers`,
# `two_requests_in_one_round_are_one_grant_at_cap_one`,
# `a_refused_quiet_take_is_granted_when_a_whole_lease_ends`,
# `a_marked_request_takes_a_quiet_worker_at_the_ceiling`,
# `nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling`,
# `a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds`,
# `workers_of_every_platform_count_toward_one_ceiling`,
# `workers_of_every_platform_count_toward_max_draining`,
# `max_draining_does_not_stop_a_quiet_take`,
# `a_whole_machine_probe_is_held_to_max_whole_node` and
# `a_whole_machine_probe_counts_against_the_cap_in_its_round`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; the settings a test edits are
# set on the `WholeNodeConfig` after `_cfg()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report, request_from_platform
from js_sched.admission.config import LoadConfig
from js_sched.input import DaemonInstance, Event, Request
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.view import state as op_state
from js_sched.scheduler.whole_api import whole_mark, whole_wait
from js_sched.scheduler.whole_view import whole_summary
from js_sched.state import OpState
from js_sched.testing_whole import Farm, capacity, request, rules, secs, w
from js_sched.whole.drain import WholeWait
from js_types.sched import LeaseGrant, LeaseKind, NodePhase, OperationId, WorkerId
from js_whole import WholeNodeConfig
from js_whole.caps import Blocked


def _cfg() -> WholeNodeConfig:
    var c = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(9)))
    c.max_draining = 9
    c.drain_deadline_ms = Optional[UInt64](UInt64(3_600_000))
    return c^


def _scheduler(rule: LoadConfig, var config: WholeNodeConfig) -> Scheduler:
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    with_whole_node(s, config^)
    return s^


def _quiet(rule: LoadConfig, var config: WholeNodeConfig, names: List[String]) raises -> Farm:
    """A farm of quiet workers `names` (no lease on any)."""
    var f = Farm(_scheduler(rule, config^))
    for name in names:
        f.worker(name)
    return f^


def _ask(mut f: Farm) raises -> Optional[WorkerId]:
    """Submits a whole-machine request and runs a round: the worker it is
    granted, if any."""
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    for grant in f.grants():
        if grant.operation == op:
            f.start(grant)
            return Optional[WorkerId](grant.worker.copy())
    return Optional[WorkerId]()


def _last(f: Farm) -> OperationId:
    """The operation of the last request `_ask` made."""
    return OperationId(next_operation(f.s).value - 1)


def _names(a: String, b: String = "", c: String = "", d: String = "", e: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    for n in [b, c, d, e]:
        if n != "":
            out.append(n)
    return out^


def _waits(f: Farm, op: OperationId, why: Blocked) -> Bool:
    var wait = whole_wait(f.s, op)
    return Bool(wait) and wait.value() == WholeWait.Cap(why.copy())


def _a_quiet_worker_is_not_taken_at_max_whole_node(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("a", "b"))
    assert_true(Bool(_ask(f)))
    assert_false(Bool(_ask(f)))
    var second = _last(f)
    assert_true(_waits(f, second, Blocked.Ceiling()))
    assert_false(Bool(f.held_for(second)))
    assert_false(Bool(whole_mark(f.s, second)))


def _one_below_max_whole_node_a_quiet_worker_is_taken(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(2))
    var f = _quiet(rule, c^, _names("a", "b", "c"))
    var a = _ask(f).value().copy()
    var b = _ask(f).value().copy()
    assert_false(a == b)
    assert_false(Bool(_ask(f)))


def _with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64]()
    var f = _quiet(rule, c^, _names("a", "b", "c"))
    var granted = List[LeaseGrant]()
    for _ in range(3):
        var op = f.submit_whole(Optional[UInt64](secs(600)))
        var found = Optional[LeaseGrant]()
        for g in f.grants():
            if g.operation == op:
                found = Optional[LeaseGrant](g.copy())
        var grant = found.value().copy()
        f.start(grant)
        granted.append(grant^)
    assert_false(granted[0].worker == granted[1].worker)
    assert_false(granted[0].worker == granted[2].worker)
    assert_false(granted[1].worker == granted[2].worker)
    assert_false(Bool(_ask(f)))
    var fourth = _last(f)
    assert_false(Bool(f.held_for(fourth)))
    assert_false(Bool(whole_mark(f.s, fourth)))
    var summary = whole_summary(f.s).value().copy()
    assert_false(Bool(summary.max_whole_node))
    assert_equal(summary.whole, 3)
    assert_equal(summary.ceiling, 3)
    f.finish(granted[0])
    var grants = f.advance(f.now + 1_000)
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == fourth)
    assert_true(grants[0].worker == granted[0].worker)
    f.start(grants[0])
    assert_false(Bool(_ask(f)))
    var fifth = _last(f)
    f.worker("d")
    grants = f.advance(f.now + 1_000)
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == fifth and grants[0].worker == w("d"))


def _max_whole_node_caps_a_pool_with_more_workers(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(2))
    var f = _quiet(rule, c^, _names("a", "b", "c", "d"))
    assert_true(Bool(_ask(f)))
    assert_true(Bool(_ask(f)))
    assert_false(Bool(_ask(f)))
    assert_true(_waits(f, _last(f), Blocked.Ceiling()))


def _two_requests_in_one_round_are_one_grant_at_cap_one(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("a", "b"))
    var first = f.submit_whole(Optional[UInt64](secs(600)))
    var second = f.submit_whole(Optional[UInt64](secs(600)))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first)
    assert_true(_waits(f, second, Blocked.Ceiling()))


def _a_refused_quiet_take_is_granted_when_a_whole_lease_ends(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("a", "b"))
    var first = f.submit_whole(Optional[UInt64](secs(600)))
    var granted = f.grants()
    var grant = granted[len(granted) - 1].copy()
    assert_true(grant.operation == first)
    f.start(grant)
    assert_false(Bool(_ask(f)))
    f.finish(grant)
    var grants = f.advance(f.now + 1_000)
    assert_equal(len(grants), 1)


def _a_marked_request_takes_a_quiet_worker_at_the_ceiling(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = Farm(_scheduler(rule, c^))
    f.worker("a")
    _ = f.lease(secs(600))
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    assert_equal(len(f.grants()), 0)
    assert_true(Bool(whole_mark(f.s, op)))
    f.worker("b")
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].worker == w("b"))


def _nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling(rule: LoadConfig) raises:
    for kept in range(2, 4):
        var c = _cfg()
        c.keep_for_ordinary = UInt64(kept)
        var f = _quiet(rule, c^, _names("a", "b"))
        assert_false(Bool(_ask(f)))
        var op = _last(f)
        assert_true(_waits(f, op, Blocked.KeepForOrdinary()))
        assert_false(Bool(f.held_for(op)))
        assert_false(Bool(whole_mark(f.s, op)))
    var c = _cfg()
    c.keep_for_ordinary = 2
    var f = Farm(_scheduler(rule, c^))
    for name in _names("a", "b"):
        f.worker(name)
        _ = f.lease_on(name, secs(600))
    var op = f.submit_whole(Optional[UInt64](secs(600)))
    assert_equal(len(f.grants()), 0)
    assert_true(_waits(f, op, Blocked.KeepForOrdinary()))
    assert_false(Bool(f.held_for(op)))
    assert_false(Bool(whole_mark(f.s, op)))


def _a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(2))
    var f = Farm(_scheduler(rule, c^))
    var names = _names("a", "b", "c", "d", "e")
    for name in names:
        f.worker(name)
        _ = f.lease_on(name, secs(600))
    var first = f.submit_whole(Optional[UInt64](secs(600)))
    _ = f.advance(10_000)
    var second = f.submit_whole(Optional[UInt64](secs(600)))
    _ = f.advance(20_000)
    var held_first = f.held_for(first).value().copy()
    var held_second = f.held_for(second).value().copy()
    var quarantined = 0
    for name in names:
        if quarantined == 2:
            break
        var worker = w(name)
        if worker == held_first or worker == held_second:
            continue
        _ = f.feed(Event.Phase(worker^, NodePhase.Quarantined("scan dirty")))
        quarantined += 1
    var third = f.submit_whole(Optional[UInt64](secs(600)))
    _ = f.advance(30_000)
    assert_true(Bool(whole_mark(f.s, first)))
    assert_true(Bool(whole_mark(f.s, second)))
    assert_true(_waits(f, third, Blocked.Ceiling()))


def _mac(mut f: Farm, name: String) raises:
    """A mac worker, which serves whole machines like the linux ones."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("arm64")))
    entries.append(CapEntry(String("os"), String("macos")))
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native-whole-machine")
    _ = f.feed(
        Event.WorkerUp(
            w(name),
            DaemonInstance.new(name),
            False,
            capacity(),
            node_caps_from_report(entries).with_drivers(drivers),
        )
    )
    f.workers.append(w(name))


def _on_mac(n: UInt8, kind: LeaseKind) raises -> Request:
    var r = request(n, kind)
    var platform = List[CapEntry]()
    platform.append(CapEntry(String("OSFamily"), String("macos")))
    r.needs = request_from_platform(platform)
    return r^


def _workers_of_every_platform_count_toward_one_ceiling(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("linux"))
    _mac(f, "mac")
    assert_true(_ask(f).value() == w("linux"))
    f.next_n += 1
    var on_mac = next_operation(f.s)
    f.submit(_on_mac(f.next_n, LeaseKind.WholeMachine))
    assert_equal(len(f.grants()), 0)
    assert_true(_waits(f, on_mac, Blocked.Ceiling()))


def _workers_of_every_platform_count_toward_max_draining(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_draining = 1
    var f = Farm(_scheduler(rule, c^))
    f.worker("linux")
    _ = f.lease(secs(600))
    _mac(f, "mac")
    f.next_n += 1
    f.submit(_on_mac(f.next_n, LeaseKind.Action))
    var grants = f.grants()
    assert_equal(len(grants), 1, "the action is placed on the mac")
    f.start(grants[0])
    var on_linux = f.submit_whole(Optional[UInt64](secs(600)))
    _ = f.advance(10_000)
    assert_true(f.held_for(on_linux).value() == w("linux"))
    f.next_n += 1
    var on_mac = next_operation(f.s)
    f.submit(_on_mac(f.next_n, LeaseKind.WholeMachine))
    _ = f.advance(20_000)
    assert_true(_waits(f, on_mac, Blocked.MaxDraining()))


def _max_draining_does_not_stop_a_quiet_take(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_draining = 1
    var f = Farm(_scheduler(rule, c^))
    f.worker("linux")
    _ = f.lease(secs(600))
    var draining = f.submit_whole(Optional[UInt64](secs(600)))
    _ = f.advance(10_000)
    assert_true(f.held_for(draining).value() == w("linux"))
    _mac(f, "mac")
    f.next_n += 1
    f.submit(_on_mac(f.next_n, LeaseKind.WholeMachine))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].worker == w("mac"))


def _probe(n: UInt8, kind: LeaseKind, host: String) -> Request:
    """`request` `n` of `kind`, a probe pinned to `host`."""
    var r = request(n, kind)
    r.pin = Optional[WorkerId](w(host))
    return r^


def _a_whole_machine_probe_is_held_to_max_whole_node(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("a", "b"))
    _ = f.submit_whole(Optional[UInt64](secs(600)))
    var taken = f.grants()
    var held = taken[len(taken) - 1].copy()
    assert_true(held.worker == w("a"), "a is taken whole")
    f.start(held)
    _ = f.feed(Event.Cordon(w("b")))
    var op = next_operation(f.s)
    f.submit(_probe(90, LeaseKind.WholeMachine, "b"))
    assert_equal(len(f.grants()), 0)
    assert_true(op_state(f.s, op).value() == OpState.Queued())
    f.finish(held)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("b"))


def _a_whole_machine_probe_counts_against_the_cap_in_its_round(rule: LoadConfig) raises:
    var c = _cfg()
    c.max_whole_node = Optional[UInt64](UInt64(1))
    var f = _quiet(rule, c^, _names("a", "b"))
    _ = f.feed(Event.Cordon(w("a")))
    var probing = next_operation(f.s)
    f.submit(_probe(90, LeaseKind.WholeMachine, "a"))
    var other = f.submit_whole(Optional[UInt64](secs(600)))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == probing and grants[0].worker == w("a"))
    assert_true(_waits(f, other, Blocked.Ceiling()))


def test_a_quiet_worker_is_not_taken_at_max_whole_node() raises:
    for rule in rules():
        _a_quiet_worker_is_not_taken_at_max_whole_node(rule)


def test_one_below_max_whole_node_a_quiet_worker_is_taken() raises:
    for rule in rules():
        _one_below_max_whole_node_a_quiet_worker_is_taken(rule)


def test_with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones() raises:
    for rule in rules():
        _with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones(rule)


def test_max_whole_node_caps_a_pool_with_more_workers() raises:
    for rule in rules():
        _max_whole_node_caps_a_pool_with_more_workers(rule)


def test_two_requests_in_one_round_are_one_grant_at_cap_one() raises:
    for rule in rules():
        _two_requests_in_one_round_are_one_grant_at_cap_one(rule)


def test_a_refused_quiet_take_is_granted_when_a_whole_lease_ends() raises:
    for rule in rules():
        _a_refused_quiet_take_is_granted_when_a_whole_lease_ends(rule)


def test_a_marked_request_takes_a_quiet_worker_at_the_ceiling() raises:
    for rule in rules():
        _a_marked_request_takes_a_quiet_worker_at_the_ceiling(rule)


def test_nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling() raises:
    for rule in rules():
        _nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling(rule)


def test_a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds() raises:
    for rule in rules():
        _a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds(rule)


def test_workers_of_every_platform_count_toward_one_ceiling() raises:
    for rule in rules():
        _workers_of_every_platform_count_toward_one_ceiling(rule)


def test_workers_of_every_platform_count_toward_max_draining() raises:
    for rule in rules():
        _workers_of_every_platform_count_toward_max_draining(rule)


def test_max_draining_does_not_stop_a_quiet_take() raises:
    for rule in rules():
        _max_draining_does_not_stop_a_quiet_take(rule)


def test_a_whole_machine_probe_is_held_to_max_whole_node() raises:
    for rule in rules():
        _a_whole_machine_probe_is_held_to_max_whole_node(rule)


def test_a_whole_machine_probe_counts_against_the_cap_in_its_round() raises:
    for rule in rules():
        _a_whole_machine_probe_counts_against_the_cap_in_its_round(rule)


def main() raises:
    test_a_quiet_worker_is_not_taken_at_max_whole_node()
    test_one_below_max_whole_node_a_quiet_worker_is_taken()
    test_with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones()
    test_max_whole_node_caps_a_pool_with_more_workers()
    test_two_requests_in_one_round_are_one_grant_at_cap_one()
    test_a_refused_quiet_take_is_granted_when_a_whole_lease_ends()
    test_a_marked_request_takes_a_quiet_worker_at_the_ceiling()
    test_nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling()
    test_a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds()
    test_workers_of_every_platform_count_toward_one_ceiling()
    test_workers_of_every_platform_count_toward_max_draining()
    test_max_draining_does_not_stop_a_quiet_take()
    test_a_whole_machine_probe_is_held_to_max_whole_node()
    test_a_whole_machine_probe_counts_against_the_cap_in_its_round()
    print("test_whole_node_quiet: PASS")
