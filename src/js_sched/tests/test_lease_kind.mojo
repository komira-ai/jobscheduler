# =============================================================================
# test_lease_kind.mojo: lease kinds in placement: a request goes only to a worker
# whose node report lists a driver serving its kind, and a whole-machine lease
# books its worker alone. One that fits nowhere holds a worker (the first in
# queue order holds one per pool), so less urgent work stops landing there until
# it has emptied.
#
# The port of crates/js-sched/tests/lease_kind.rs: the tests
# `each_kind_goes_only_to_a_worker_whose_driver_serves_it`,
# `a_whole_machine_lease_waits_while_no_live_worker_serves_it`,
# `a_platform_miss_is_explained_among_the_workers_that_serve_the_kind`,
# `only_the_first_waiting_whole_machine_lease_holds_a_worker_of_its_pool`,
# `a_whole_machine_lease_runs_alone_on_its_worker`,
# `a_reservation_holds_back_only_less_urgent_work` and
# `a_reservation_holds_one_worker_and_moves_when_it_cannot_run_there`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`, and `is_booked(rule)` is
# `booked::is_booked()`; the harness is a struct holding the scheduler.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, Request as Needs, node_caps_from_report
from js_sched.admission.config import LoadConfig
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import booked, queued, reservation
from js_sched.testing_whole import GIB, done_ref, is_booked, rules, w, work_key
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseKind,
    Outcome,
    Qos,
    Resources,
    StartLease,
    WaiterId,
)


def _capacity() -> Resources:
    return Resources.new(8_000, 16 * GIB)


def _request(n: UInt8, kind: LeaseKind, qos: Qos) -> Request:
    """Action `n` of `kind` at `qos`, one core and 1 GiB."""
    var r = Request.new(work_key(n), kind, Resources.new(1_000, GIB))
    r.qos = qos.copy()
    return r^


def _action(n: UInt8) -> Request:
    return _request(n, LeaseKind.Action, Qos.Ci())


def _whole(n: UInt8) -> Request:
    return _request(n, LeaseKind.WholeMachine, Qos.Ci())


def _drivers(a: String = "", b: String = "") -> List[String]:
    var out = List[String]()
    if a != "":
        out.append(a)
    if b != "":
        out.append(b)
    return out^


def _linux() -> List[CapEntry]:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    return entries^


struct _Ticked(Movable):
    var grants: List[LeaseGrant]
    var reasons: List[String]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.reasons = List[String]()


struct _Harness(Movable):
    """A scheduler at a fixed farm time: nothing here waits on a grace period."""

    var s: Scheduler

    def __init__(out self, rule: LoadConfig):
        self.s = Scheduler(1)
        with_load_config(self.s, rule.copy())

    def feed(mut self, var event: Event) -> List[Effect]:
        return apply(self.s, Input.new(FarmTime.from_millis(1_000), event^))

    def worker(mut self, name: String, var drivers: List[String]) raises:
        """Registers `name` with 8 cores and 16 GiB, running `drivers`."""
        self.worker_of(name, drivers^, _capacity())

    def worker_of(mut self, name: String, var drivers: List[String], var capacity: Resources) raises:
        """Registers `name` with `capacity`, running `drivers`."""
        var caps = node_caps_from_report(_linux()).with_drivers(drivers)
        _ = self.feed(
            Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity^, caps^)
        )

    def submit(mut self, waiter: UInt64, var request: Request) raises:
        assert_equal(len(self.feed(Event.Submit(WaiterId(waiter), request^))), 0)

    def tick(mut self) raises -> _Ticked:
        """Ticks; the grants proposed, and the reasons given to waiting
        operations."""
        var out = _Ticked()
        for effect in self.feed(Event.Tick()):
            if effect.is_commit() and effect.record.value().is_lease():
                out.grants.append(effect.record.value().lease.value().copy())
            elif effect.is_waiting():
                if effect.waiting.value().reason:
                    out.reasons.append(effect.waiting.value().reason.value())
            else:
                raise Error("a tick proposed another effect")
        return out^

    def grants(mut self) raises -> List[LeaseGrant]:
        return self.tick().grants.copy()

    def start(mut self, grant: LeaseGrant) raises -> StartLease:
        """Commits `grant`; the `Start` it emits."""
        var effects = self.feed(Event.Committed(ControlRecord.Lease(grant.copy())))
        assert_equal(len(effects), 1)
        assert_true(effects[0].is_start())
        _ = self.feed(Event.Started(grant.operation, grant.lease))
        return effects[0].start.value().copy()

    def finish(mut self, grant: LeaseGrant) raises:
        """Reports `grant` completed and commits the result."""
        var proposed = self.feed(
            Event.Report(grant.operation, grant.lease, Outcome.Completed(done_ref()))
        )
        assert_equal(len(proposed), 1)
        assert_true(proposed[0].is_commit())
        var answered = self.feed(Event.Committed(proposed[0].record.value().copy()))
        assert_equal(len(answered), 1)
        assert_true(answered[0].is_answer())


def _one(grants: List[LeaseGrant]) raises -> LeaseGrant:
    assert_equal(len(grants), 1)
    return grants[0].copy()


def _on(grants: List[LeaseGrant], name: String) -> Int:
    var count = 0
    for g in grants:
        if g.worker == w(name):
            count += 1
    return count


def _each_kind_goes_only_to_a_worker_whose_driver_serves_it(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("native-whole-machine"))
    h.worker("b", _drivers("container"))

    h.submit(1, _action(1))
    var grant = _one(h.grants())
    assert_true(grant.worker == w("b"), "an action on a whole-machine-only worker")
    var start = h.start(grant)
    assert_true(start.kind == LeaseKind.Action)
    assert_true(start.resources == Resources.new(1_000, GIB))

    h.submit(2, _whole(2))
    grant = _one(h.grants())
    assert_true(grant.worker == w("a"))
    start = h.start(grant)
    assert_true(start.kind == LeaseKind.WholeMachine)
    assert_true(start.resources == _capacity(), "a whole-machine lease books it all")
    assert_true(booked(h.s, w("a")).value() == _capacity())


def _a_whole_machine_lease_waits_while_no_live_worker_serves_it(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("container"))
    h.worker("b", _drivers("native"))
    h.worker("c", _drivers())
    _ = h.feed(Event.Cordon(w("a")))
    h.submit(1, _whole(1))
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    assert_equal(len(ticked.reasons), 1)
    assert_equal(
        ticked.reasons[0],
        "none of the 2 live worker(s) serves lease kind whole_machine: that needs a driver"
        " among native-whole-machine",
    )

    h.submit(2, _action(2))
    var grant = _one(h.grants())
    assert_true(grant.worker == w("b"), "an action on a worker with no driver")


def _a_platform_miss_is_explained_among_the_workers_that_serve_the_kind(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("container"))
    h.worker("b", _drivers("native-whole-machine"))
    var props = List[CapEntry]()
    props.append(CapEntry(String("os"), String("macos")))
    var r = _whole(1)
    r.needs = Needs.parse(props)
    h.submit(1, r^)
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    assert_equal(len(ticked.reasons), 1)
    assert_equal(
        ticked.reasons[0],
        "none of the 1 live worker(s) serving lease kind whole_machine satisfies the action's"
        " platform; the closest, b, lacks os=macos",
    )


def _only_the_first_waiting_whole_machine_lease_holds_a_worker_of_its_pool(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker_of("a", _drivers("container", "native-whole-machine"), Resources.new(500, GIB))
    h.worker("b", _drivers("container", "native-whole-machine"))
    h.worker("c", _drivers("container", "native-whole-machine"))
    for n in range(1, 10):
        h.submit(UInt64(n), _action(UInt8(n)))
    # `a` is too small for an action; the rest go to `b` and `c`, one of which ends
    # with fewer leases (nine is odd): the emptier.
    var grants = h.grants()
    assert_equal(len(grants), 9)
    assert_equal(_on(grants, "a"), 0)
    var emptier = String("c") if _on(grants, "c") < _on(grants, "b") else String("b")
    var fuller = String("b") if emptier == "c" else String("c")
    assert_true(_on(grants, emptier) < _on(grants, fuller))
    if is_booked(rule):
        # The spread: five and four. Under load the split is the packing's (the
        # first worker takes eight of the nine before its cores run out), so only
        # the inequality holds there.
        assert_equal(_on(grants, fuller), 5)
        assert_equal(_on(grants, emptier), 4)

    for n in range(10, 13):
        h.submit(UInt64(n), _whole(UInt8(n)))
    assert_equal(len(h.grants()), 0)
    var waiting = queued(h.s)
    assert_equal(len(waiting), 3)
    assert_true(reservation(h.s, waiting[0]).value() == w(emptier))
    assert_false(Bool(reservation(h.s, waiting[1])))
    assert_false(Bool(reservation(h.s, waiting[2])))


def _a_whole_machine_lease_runs_alone_on_its_worker(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("container", "native-whole-machine"))

    h.submit(1, _action(1))
    var first = _one(h.grants())
    _ = h.start(first)

    h.submit(2, _whole(2))
    h.submit(3, _action(3))
    assert_equal(
        len(h.grants()), 0, "a whole-machine lease beside an action, or work past its reservation"
    )
    var waiting = queued(h.s)[0]
    assert_true(reservation(h.s, waiting).value() == w("a"))

    h.finish(first)
    var lease = _one(h.grants())
    assert_true(lease.operation == waiting)
    assert_false(Bool(reservation(h.s, waiting)))
    var start = h.start(lease)
    assert_true(start.resources == _capacity())

    # The daemon reports more room while it runs: still nothing beside it.
    var caps = node_caps_from_report(_linux()).with_drivers(_drivers("container", "native-whole-machine"))
    _ = h.feed(Event.Capacity(w("a"), Resources.new(16_000, 32 * GIB), caps^))
    h.submit(4, _action(4))
    assert_equal(len(h.grants()), 0, "an action beside a whole-machine lease")

    h.finish(lease)
    assert_true(booked(h.s, w("a")).value() == Resources.default())
    assert_equal(len(h.grants()), 2, "the actions run once it ends")


def _a_reservation_holds_back_only_less_urgent_work(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("container", "native-whole-machine"))
    h.submit(1, _request(1, LeaseKind.Action, Qos.Batch()))
    var first = _one(h.grants())
    _ = h.start(first)

    h.submit(2, _request(2, LeaseKind.WholeMachine, Qos.Batch()))
    h.submit(3, _request(3, LeaseKind.Action, Qos.Batch()))
    assert_equal(len(h.grants()), 0, "batch work past a batch reservation")

    h.submit(4, _request(4, LeaseKind.Action, Qos.Ci()))
    var ci = _one(h.grants())
    assert_true(ci.worker == w("a"), "CI work held back by a batch reservation")


def _a_reservation_holds_one_worker_and_moves_when_it_cannot_run_there(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a", _drivers("container", "native-whole-machine"))
    h.worker("b", _drivers("container", "native-whole-machine"))
    for n in range(1, 10):
        h.submit(UInt64(n), _action(UInt8(n)))
    # One worker ends with fewer leases (nine is odd): the emptier.
    var grants = h.grants()
    assert_equal(len(grants), 9)
    var emptier = String("a") if _on(grants, "a") < _on(grants, "b") else String("b")
    var fuller = String("b") if emptier == "a" else String("a")
    assert_true(_on(grants, emptier) < _on(grants, fuller))
    if is_booked(rule):
        # The spread: five and four; under load the split is the packing's.
        assert_equal(_on(grants, fuller), 5)
        assert_equal(_on(grants, emptier), 4)

    h.submit(10, _whole(10))
    assert_equal(len(h.grants()), 0)
    var waiting = queued(h.s)[0]
    assert_true(reservation(h.s, waiting).value() == w(emptier), "the emptier worker")

    # The hold is picked again every round (it is not sticky): when a lease on the
    # other worker ends, the worker with the fewest leases holds (every tail is
    # unknown), the first by name on a tie.
    var done_at = 0
    for i in range(len(grants)):
        if grants[i].worker == w(fuller):
            done_at = i
            break
    var a_done = grants[done_at].copy()
    _ = h.start(a_done)
    h.finish(a_done)
    assert_equal(len(h.grants()), 0)
    var after_a = _on(grants, "a") - (1 if fuller == "a" else 0)
    var after_b = _on(grants, "b") - (1 if fuller == "b" else 0)
    var held = String("a") if after_a <= after_b else String("b")
    var other = String("b") if held == "a" else String("a")
    assert_true(reservation(h.s, waiting).value() == w(held), "the fewest leases")

    h.submit(11, _action(11))
    var next = _one(h.grants())
    assert_true(next.worker == w(other), "work past a reservation goes elsewhere")

    _ = h.feed(Event.Cordon(w(held)))
    assert_equal(len(h.grants()), 0)
    assert_true(reservation(h.s, waiting).value() == w(other), "moved off a cordon")


def test_each_kind_goes_only_to_a_worker_whose_driver_serves_it() raises:
    for rule in rules():
        _each_kind_goes_only_to_a_worker_whose_driver_serves_it(rule)


def test_a_whole_machine_lease_waits_while_no_live_worker_serves_it() raises:
    for rule in rules():
        _a_whole_machine_lease_waits_while_no_live_worker_serves_it(rule)


def test_a_platform_miss_is_explained_among_the_workers_that_serve_the_kind() raises:
    for rule in rules():
        _a_platform_miss_is_explained_among_the_workers_that_serve_the_kind(rule)


def test_only_the_first_waiting_whole_machine_lease_holds_a_worker_of_its_pool() raises:
    for rule in rules():
        _only_the_first_waiting_whole_machine_lease_holds_a_worker_of_its_pool(rule)


def test_a_whole_machine_lease_runs_alone_on_its_worker() raises:
    for rule in rules():
        _a_whole_machine_lease_runs_alone_on_its_worker(rule)


def test_a_reservation_holds_back_only_less_urgent_work() raises:
    for rule in rules():
        _a_reservation_holds_back_only_less_urgent_work(rule)


def test_a_reservation_holds_one_worker_and_moves_when_it_cannot_run_there() raises:
    for rule in rules():
        _a_reservation_holds_one_worker_and_moves_when_it_cannot_run_there(rule)


def main() raises:
    test_each_kind_goes_only_to_a_worker_whose_driver_serves_it()
    test_a_whole_machine_lease_waits_while_no_live_worker_serves_it()
    test_a_platform_miss_is_explained_among_the_workers_that_serve_the_kind()
    test_only_the_first_waiting_whole_machine_lease_holds_a_worker_of_its_pool()
    test_a_whole_machine_lease_runs_alone_on_its_worker()
    test_a_reservation_holds_back_only_less_urgent_work()
    test_a_reservation_holds_one_worker_and_moves_when_it_cannot_run_there()
    print("test_lease_kind: PASS")
