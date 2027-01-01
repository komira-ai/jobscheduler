# =============================================================================
# test_platform.mojo: platform-aware placement: an action goes only to a worker
# whose node report satisfies its platform; work no live worker can run waits
# with a reason and is refused after the unservable wait, the refusal committed
# before it is answered.
#
# The port of crates/js-sched/tests/platform.rs: the tests
# `an_action_goes_only_to_a_worker_that_satisfies_its_platform`,
# `work_no_worker_satisfies_waits_with_a_reason_then_is_refused`,
# `a_worker_that_can_run_it_ends_the_wait_and_the_wait_restarts`,
# `work_larger_than_every_matching_worker_is_unservable`,
# `a_vm_lease_waits_for_a_node_with_a_vm_slot`,
# `a_vm_image_places_on_its_digest_and_names_it_when_missing`,
# `a_caller_joining_a_waiting_twin_is_told_why`,
# `a_stale_refusal_is_dropped`,
# `a_resent_report_changes_what_the_worker_matches`,
# `work_behind_a_full_round_still_starts_its_wait`,
# `the_default_wait_is_minutes`,
# `the_refusal_comes_at_the_deadline_through_reason_changes` and
# `the_wait_restarts_when_a_worker_that_could_run_it_leaves`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; the unservable wait is in
# nanoseconds; the Rust `placed` tuples are compared as an operation number and a
# worker name pair of lists.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, Request as Needs, node_caps_from_report, request_from_platform
from js_sched.admission.config import LoadConfig
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import PLACEMENT_ROUND, UNSERVABLE_WAIT_NS, Scheduler, with_load_config, with_unservable_wait
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import queued, state, waiters, waiting
from js_sched.state import OpState
from js_sched.testing_whole import GIB, is_booked, rules, w
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    Qos,
    Refusal,
    RefusalRecord,
    Resources,
    WaiterId,
    Waiting,
    WorkKey,
)
from js_types.sched.usage import NodeLoad

# The unservable wait these tests run with, in seconds.
comptime WAIT: UInt64 = 30
# The scheduler's lease grace G: a worker not heard from for this long is not live.
comptime GRACE: UInt64 = 60


def _hex_digit(d: Int) -> String:
    if d < 10:
        return chr(ord("0") + d)
    return chr(ord("a") + d - 10)


def _key(n: UInt64) -> WorkKey:
    """The key of the action whose digest holds `n` big-endian in its first eight
    bytes, with size `n`, on the instance `main`."""
    var text = String()
    for i in range(32):
        var byte = 0
        if i >= 24:
            byte = Int((n >> UInt64((31 - i) * 8)) & 255)
        text += _hex_digit(byte >> 4) + _hex_digit(byte & 15)
    text += "/" + String(n)
    return WorkKey.new("main", text)


def _entries(
    k1: String = "", v1: String = "", k2: String = "", v2: String = ""
) -> List[CapEntry]:
    var out = List[CapEntry]()
    if k1 != "":
        out.append(CapEntry(k1, v1))
    if k2 != "":
        out.append(CapEntry(k2, v2))
    return out^


def _request(n: UInt64, platform: List[CapEntry]) raises -> Request:
    """Action `n`, one core and 1 GiB, needing what the REAPI `platform` asks for."""
    var r = Request.new(_key(n), LeaseKind.Action, Resources.new(1_000, GIB))
    r.qos = Qos.Ci()
    r.needs = request_from_platform(platform)
    return r^


def _any(n: UInt64) raises -> Request:
    return _request(n, _entries())


def _on(n: UInt64, key: String, value: String) raises -> Request:
    return _request(n, _entries(key, value))


def _linux() raises -> NodeCaps:
    return node_caps_from_report(_entries("arch", "x86_64", "os", "linux")).with_drivers(_drivers("container"))


def _mac() raises -> NodeCaps:
    return node_caps_from_report(_entries("arch", "arm64", "os", "macos")).with_drivers(_drivers("native"))


def _drivers(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _waiting(op: UInt64, reason: Optional[String]) -> Effect:
    return Effect.Waiting(Waiting(OperationId(op), reason.copy()))


def _why(text: String) -> Optional[String]:
    return Optional[String](text)


struct _Split(Movable):
    var grants: List[LeaseGrant]
    var rest: List[Effect]

    def __init__(out self):
        self.grants = List[LeaseGrant]()
        self.rest = List[Effect]()


struct _Harness(Movable):
    """A scheduler for term 1 with a short unservable wait and a clock the test
    moves."""

    var s: Scheduler
    var now: FarmTime

    def __init__(out self, rule: LoadConfig):
        self.s = Scheduler(1)
        with_load_config(self.s, rule.copy())
        with_unservable_wait(self.s, WAIT * 1_000_000_000)
        self.now = FarmTime.from_millis(0)

    def at_secs(mut self, secs: UInt64):
        self.now = FarmTime.from_millis(secs * 1_000)

    def feed(mut self, var event: Event) -> List[Effect]:
        return apply(self.s, Input.new(self.now, event^))

    def worker(mut self, name: String, var caps: NodeCaps) raises:
        """Registers `name` with 4 cores, 8 GiB and `caps`."""
        self.worker_of(name, Resources.new(4_000, 8 * GIB), caps^)

    def worker_of(mut self, name: String, var capacity: Resources, var caps: NodeCaps) raises:
        var event = Event.WorkerUp(w(name), DaemonInstance.new(name), False, capacity^, caps^)
        assert_equal(len(self.feed(event^)), 0)

    def submit(mut self, waiter: UInt64, var request: Request) -> List[Effect]:
        return self.feed(Event.Submit(WaiterId(waiter), request^))

    def tick(mut self) -> List[Effect]:
        return self.feed(Event.Tick())

    def grants(mut self) -> _Split:
        """Ticks, and splits what it proposed into grants and everything else."""
        var out = _Split()
        for effect in self.tick():
            if effect.is_commit() and effect.record.value().is_lease():
                out.grants.append(effect.record.value().lease.value().copy())
            else:
                out.rest.append(effect.copy())
        return out^

    def hear(mut self, worker: String):
        _ = self.feed(Event.Heartbeat(w(worker), List[LeaseId](), Optional[NodeLoad]()))

    def tick_hearing(mut self, secs: UInt64, worker: String) -> List[Effect]:
        """Hears from `worker` at `secs`, then ticks."""
        self.at_secs(secs)
        self.hear(worker)
        return self.tick()

    def wait_through(mut self, first: UInt64, end: UInt64, worker: String, ops: List[UInt64]) raises:
        """Ticks every second of `first` up to `end`, hearing from `worker` each
        time, and checks that nothing is refused: each operation of `ops` is
        still queued after every tick."""
        for t in range(first, end):
            var effects = self.tick_hearing(t, worker)
            assert_equal(len(effects), 0, "t=" + String(t))
            for op in ops:
                var st = state(self.s, OperationId(op))
                assert_true(Bool(st) and st.value() == OpState.Queued(), "t=" + String(t))
                var found = False
                for q in queued(self.s):
                    if q == OperationId(op):
                        found = True
                assert_true(found, "t=" + String(t))


def _ops(a: UInt64, b: UInt64 = 999) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(a)
    if b != 999:
        out.append(b)
    return out^


def _refusals(effects: List[Effect]) raises -> List[UInt64]:
    """Every effect is a proposed refusal; the refused operations, in order."""
    var out = List[UInt64]()
    for e in effects:
        assert_true(e.is_commit() and e.record.value().is_refusal(), "not a refusal")
        out.append(e.record.value().refusal.value().operation.value)
    return out^


def _is_waiting_with_reason(e: Effect) -> Bool:
    return e.is_waiting() and Bool(e.waiting.value().reason)


def _an_action_goes_only_to_a_worker_that_satisfies_its_platform(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a-mac", _mac())
    h.worker("b-linux", _linux())
    _ = h.submit(1, _on(1, "OSFamily", "linux"))
    _ = h.submit(2, _on(2, "OSFamily", "Darwin"))
    _ = h.submit(3, _on(3, "ISA", "x86-64"))
    _ = h.submit(4, _any(4))
    var split = h.grants()
    assert_equal(len(split.rest), 0)
    assert_equal(len(split.grants), 4)
    # The three that name a platform go only where it is served; the one that
    # names none goes to either worker, which is placement's choice.
    assert_true(split.grants[0].operation == OperationId(0) and split.grants[0].worker == w("b-linux"))
    assert_true(split.grants[1].operation == OperationId(1) and split.grants[1].worker == w("a-mac"))
    assert_true(split.grants[2].operation == OperationId(2) and split.grants[2].worker == w("b-linux"))
    assert_true(split.grants[3].operation == OperationId(3))
    if is_booked(rule):
        assert_true(split.grants[3].worker == w("a-mac"), "the least booked, first by name")
    assert_true(split.grants[3].worker == w("a-mac") or split.grants[3].worker == w("b-linux"))


def _work_no_worker_satisfies_waits_with_a_reason_then_is_refused(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("linux", _linux())
    assert_equal(len(h.submit(1, _on(1, "OSFamily", "macos"))), 0)
    var split = h.grants()
    assert_equal(len(split.grants), 0)
    var reason = String(
        "none of the 1 live worker(s) satisfies the action's platform; the closest, linux, lacks os=macos"
    )
    assert_equal(len(split.rest), 1)
    assert_true(split.rest[0] == _waiting(0, _why(reason)))
    assert_equal(waiting(h.s, OperationId(0)).value(), reason)

    # Unchanged, it says nothing more until the wait is up.
    h.at_secs(WAIT - 1)
    assert_equal(len(h.tick()), 0)
    h.at_secs(WAIT)
    var proposed = h.tick()
    assert_equal(len(proposed), 1)
    assert_true(proposed[0].is_commit() and proposed[0].record.value().is_refusal())
    var record = proposed[0].record.value().refusal.value().copy()
    assert_true(record.operation == OperationId(0))
    assert_true(record.reason.startswith(reason), record.reason)
    assert_true("waited 30 s" in record.reason, record.reason)
    assert_true(state(h.s, OperationId(0)).value() == OpState.Queued())
    assert_equal(len(queued(h.s)), 0, "a proposed refusal leaves the queue")

    # A worker that could run it now arrives before the refusal commits: too late.
    h.worker("mac", _mac())
    assert_equal(len(h.tick()), 0)
    var answered = h.feed(Event.Committed(ControlRecord.Refusal(record.copy())))
    var waiters_of = List[WaiterId]()
    waiters_of.append(WaiterId(1))
    assert_equal(len(answered), 1)
    assert_true(answered[0] == Effect.Refuse(Refusal(OperationId(0), waiters_of^, record.reason)))
    assert_true(state(h.s, OperationId(0)).value() == OpState.Refused(record.reason))
    assert_true(state(h.s, OperationId(0)).value().is_done())
    assert_false(Bool(waiting(h.s, OperationId(0))))
    # Committed again (a duplicate in the log), it is stale.
    assert_equal(len(h.feed(Event.Committed(ControlRecord.Refusal(record.copy())))), 0)

    # The same action again is a new operation, and runs on the Mac.
    assert_equal(len(h.submit(2, _on(1, "OSFamily", "macos"))), 0)
    var again = h.grants()
    assert_equal(len(again.grants), 1)
    assert_true(again.grants[0].operation == OperationId(1) and again.grants[0].worker == w("mac"))


def _a_worker_that_can_run_it_ends_the_wait_and_the_wait_restarts(rule: LoadConfig) raises:
    var h = _Harness(rule)
    _ = h.submit(1, _on(1, "OSFamily", "macos"))
    var first = h.tick()
    assert_equal(len(first), 1)
    assert_true(first[0] == _waiting(0, _why("no worker is connected")))

    # The reason changes as workers arrive, and the wait still counts from the start.
    h.at_secs(10)
    h.worker("linux", _linux())
    var split = h.grants()
    assert_equal(len(split.rest), 1)
    assert_true(_is_waiting_with_reason(split.rest[0]))
    assert_true("lacks os=macos" in split.rest[0].waiting.value().reason.value())

    h.at_secs(20)
    h.worker("mac", _mac())
    split = h.grants()
    assert_equal(len(split.rest), 1)
    assert_true(split.rest[0] == _waiting(0, Optional[String]()))
    assert_equal(len(split.grants), 1)
    assert_true(split.grants[0].worker == w("mac"))
    assert_false(Bool(waiting(h.s, OperationId(0))))

    # The Mac goes silent; after G its lease is given up and the operation queued
    # again, with only Linux live. It waits the whole bound again from there.
    _ = h.feed(Event.Committed(ControlRecord.Lease(split.grants[0].copy())))
    h.at_secs(79)
    h.hear("linux")
    h.at_secs(80)
    var gone = h.tick()
    assert_equal(len(gone), 1)
    assert_true(_is_waiting_with_reason(gone[0]))
    h.at_secs(80 + WAIT - 1)
    h.hear("linux")
    assert_equal(len(h.tick()), 0)
    h.at_secs(80 + WAIT)
    var refused = h.tick()
    assert_equal(len(refused), 1)
    assert_true(refused[0].is_commit() and refused[0].record.value().is_refusal())


def _work_larger_than_every_matching_worker_is_unservable(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker_of("gpu", Resources.new(4_000, 8 * GIB).with_gpus(1), _linux())
    var big = _on(1, "OSFamily", "linux")
    big.resources = Resources.new(1_000, GIB).with_gpus(2)
    _ = h.submit(1, big^)
    var reason = String(
        "the 1 live worker(s) that satisfy the action's platform are all smaller than its request"
        " (1000 millicores, 1073741824 bytes of memory, 2 GPU(s), 0 VM slot(s))"
    )
    var first = h.tick()
    assert_equal(len(first), 1)
    assert_true(first[0] == _waiting(0, _why(reason)))

    # Work that only waits for room says nothing.
    var fill = _any(2)
    fill.resources = Resources.new(4_000, GIB)
    _ = h.submit(2, fill^)
    _ = h.submit(3, _any(3))
    var split = h.grants()
    assert_equal(len(split.grants), 1)
    assert_equal(len(split.rest), 0)
    assert_false(Bool(waiting(h.s, OperationId(2))))


def _a_vm_lease_waits_for_a_node_with_a_vm_slot(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("a-mac", _mac())
    var vm = _on(1, "OSFamily", "Darwin")
    vm.resources = Resources.new(1_000, GIB).with_vms(1)
    _ = h.submit(1, vm^)
    var reason = String(
        "the 1 live worker(s) that satisfy the action's platform are all smaller than its request"
        " (1000 millicores, 1073741824 bytes of memory, 0 GPU(s), 1 VM slot(s))"
    )
    var first = h.tick()
    assert_equal(len(first), 1)
    assert_true(first[0] == _waiting(0, _why(reason)))
    h.worker_of("b-mac", Resources.new(4_000, 8 * GIB).with_vms(1), _mac())
    var split = h.grants()
    assert_equal(len(split.grants), 1)
    assert_true(split.grants[0].worker == w("b-mac"))


def _holds(digest: String) raises -> NodeCaps:
    var image = "built-here@" + digest
    var report = _entries("arch", "arm64", "os", "macos")
    report.append(CapEntry(String("drivers"), String("native")))
    report.append(CapEntry(String("vm.image"), image))
    return node_caps_from_report(report)


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _a_vm_image_places_on_its_digest_and_names_it_when_missing(rule: LoadConfig) raises:
    var x = "sha256:" + _repeat("1", 64)
    var y = "sha256:" + _repeat("2", 64)
    var h = _Harness(rule)
    h.worker("a-mac", _holds(y))
    var wanted = "macos-26@" + x
    _ = h.submit(1, _request(1, _entries("OSFamily", "Darwin", "vm.image", wanted)))
    var reason = (
        "none of the 1 live worker(s) satisfies the action's platform; the closest, a-mac, lacks vm.image="
        + wanted
    )
    var first = h.tick()
    assert_equal(len(first), 1)
    assert_true(first[0] == _waiting(0, _why(reason)))
    h.worker("b-mac", _holds(x))
    var split = h.grants()
    assert_equal(len(split.grants), 1)
    assert_true(split.grants[0].worker == w("b-mac"))


def _a_caller_joining_a_waiting_twin_is_told_why(rule: LoadConfig) raises:
    var h = _Harness(rule)
    _ = h.submit(1, _on(1, "OSFamily", "macos"))
    _ = h.tick()
    var joined = h.submit(2, _on(1, "OSFamily", "macos"))
    assert_equal(len(joined), 1)
    assert_true(joined[0] == _waiting(0, _why("no worker is connected")))
    var attached = waiters(h.s, OperationId(0)).value().copy()
    assert_equal(len(attached), 2)
    assert_true(attached[0] == WaiterId(1) and attached[1] == WaiterId(2))
    # A joiner of a twin that can run says nothing.
    h.worker("mac", _mac())
    _ = h.tick()
    assert_equal(len(h.submit(3, _on(1, "OSFamily", "macos"))), 0)


def _refusal(op: UInt64) -> Event:
    return Event.Committed(ControlRecord.Refusal(RefusalRecord(OperationId(op), String("late"))))


def _a_stale_refusal_is_dropped(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("linux", _linux())
    _ = h.submit(1, _any(1))
    var split = h.grants()
    assert_equal(len(h.feed(_refusal(0))), 0)
    assert_true(Bool(state(h.s, OperationId(0)).value().holding()))
    assert_equal(len(h.feed(_refusal(9))), 0)
    assert_equal(len(split.grants), 1)

    # A networked operation is not in the in-flight table; refusing it is clean too.
    var networked = _on(2, "OSFamily", "macos")
    networked.hermetic = False
    _ = h.submit(2, networked^)
    _ = h.tick()
    h.at_secs(WAIT)
    assert_equal(len(h.tick()), 1)
    var answered = h.feed(_refusal(1))
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_refuse())


def _a_resent_report_changes_what_the_worker_matches(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("mac", _mac())
    _ = h.submit(1, _on(1, "os_image", "macos-15"))
    assert_equal(len(h.tick()), 1, "waits with a reason")
    var imaged = node_caps_from_report(
        _entries("arch", "arm64", "os", "macos") + _entries("os_image", "macos-15")
    ).with_drivers(_drivers("native"))
    assert_equal(len(h.feed(Event.Capacity(w("mac"), Resources.new(4_000, 8 * GIB), imaged^))), 0)
    var split = h.grants()
    assert_equal(len(split.grants), 1)
    assert_equal(len(split.rest), 1)
    assert_true(split.rest[0] == _waiting(0, Optional[String]()))


def _work_behind_a_full_round_still_starts_its_wait(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker_of("linux", Resources.new(1_000_000, 1_000 * GIB), _linux())
    var n = UInt64(PLACEMENT_ROUND) + 2
    for i in range(n):
        _ = h.submit(i, _on(i, "OSFamily", "linux"))
    _ = h.submit(n, _on(n, "OSFamily", "macos"))
    var split = h.grants()
    assert_equal(len(split.grants), PLACEMENT_ROUND)
    assert_equal(len(split.rest), 1)
    assert_true(_is_waiting_with_reason(split.rest[0]))
    assert_true(split.rest[0].waiting.value().operation.value == n)


def _the_default_wait_is_minutes(rule: LoadConfig) raises:
    assert_equal(UNSERVABLE_WAIT_NS, UInt64(300) * 1_000_000_000)
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    var at = FarmTime.from_millis(0)
    _ = apply(s, Input.new(at, Event.Submit(WaiterId(1), _any(1))))
    _ = apply(s, Input.new(at, Event.Tick()))
    assert_equal(len(apply(s, Input.new(FarmTime.from_millis(299_000), Event.Tick()))), 0)
    assert_equal(len(apply(s, Input.new(FarmTime.from_millis(300_000), Event.Tick()))), 1)


def _the_refusal_comes_at_the_deadline_through_reason_changes(rule: LoadConfig) raises:
    var h = _Harness(rule)
    _ = h.submit(1, _on(1, "OSFamily", "macos"))
    var first = h.tick()
    assert_equal(len(first), 1)
    assert_true(first[0] == _waiting(0, _why("no worker is connected")))

    # A worker that cannot run it arrives: the reason changes, the deadline does not.
    h.at_secs(10)
    h.worker("linux", _linux())
    var split = h.grants()
    assert_equal(len(split.grants), 0)
    assert_equal(len(split.rest), 1)
    assert_true(_is_waiting_with_reason(split.rest[0]))
    assert_true("lacks os=macos" in split.rest[0].waiting.value().reason.value())

    h.wait_through(11, WAIT, "linux", _ops(0))
    var refused = h.tick_hearing(WAIT, "linux")
    var refusing = _refusals(refused)
    assert_equal(len(refusing), 1, "refused at W after the wait began")
    assert_equal(refusing[0], 0)
    assert_equal(len(queued(h.s)), 0)


def _the_wait_restarts_when_a_worker_that_could_run_it_leaves(rule: LoadConfig) raises:
    var h = _Harness(rule)
    h.worker("linux", _linux())
    var whole_mac = _on(1, "OSFamily", "macos")
    whole_mac.resources = Resources.new(4_000, 8 * GIB)
    _ = h.submit(1, whole_mac^)
    _ = h.submit(2, _on(2, "OSFamily", "macos"))
    var split = h.grants()
    assert_equal(len(split.grants), 0)
    assert_equal(len(split.rest), 2)

    # The Mac arrives: op 0 fills it, and op 1 waits only for room, not for a worker.
    h.at_secs(10)
    h.worker("mac", _mac())
    split = h.grants()
    assert_equal(len(split.grants), 1)
    assert_true(split.grants[0].operation == OperationId(0))
    assert_equal(len(split.rest), 2)
    assert_true(split.rest[0] == _waiting(0, Optional[String]()))
    assert_true(split.rest[1] == _waiting(1, Optional[String]()))
    assert_false(Bool(waiting(h.s, OperationId(1))))
    _ = h.feed(Event.Committed(ControlRecord.Lease(split.grants[0].copy())))

    # The Mac is never heard from again; it is live until 10 + G.
    var gone = 10 + GRACE
    h.wait_through(11, gone, "linux", _ops(1))
    var effects = h.tick_hearing(gone, "linux")
    for e in effects:
        assert_true(_is_waiting_with_reason(e))
    assert_equal(len(effects), 2, "both wait again")

    h.wait_through(gone + 1, gone + WAIT, "linux", _ops(0, 1))
    var refused = h.tick_hearing(gone + WAIT, "linux")
    var refusing = _refusals(refused)
    assert_equal(len(refusing), 2, "refused at W after the Mac left")
    assert_equal(refusing[0], 0)
    assert_equal(refusing[1], 1)


def test_an_action_goes_only_to_a_worker_that_satisfies_its_platform() raises:
    for rule in rules():
        _an_action_goes_only_to_a_worker_that_satisfies_its_platform(rule)


def test_work_no_worker_satisfies_waits_with_a_reason_then_is_refused() raises:
    for rule in rules():
        _work_no_worker_satisfies_waits_with_a_reason_then_is_refused(rule)


def test_a_worker_that_can_run_it_ends_the_wait_and_the_wait_restarts() raises:
    for rule in rules():
        _a_worker_that_can_run_it_ends_the_wait_and_the_wait_restarts(rule)


def test_work_larger_than_every_matching_worker_is_unservable() raises:
    for rule in rules():
        _work_larger_than_every_matching_worker_is_unservable(rule)


def test_a_vm_lease_waits_for_a_node_with_a_vm_slot() raises:
    for rule in rules():
        _a_vm_lease_waits_for_a_node_with_a_vm_slot(rule)


def test_a_vm_image_places_on_its_digest_and_names_it_when_missing() raises:
    for rule in rules():
        _a_vm_image_places_on_its_digest_and_names_it_when_missing(rule)


def test_a_caller_joining_a_waiting_twin_is_told_why() raises:
    for rule in rules():
        _a_caller_joining_a_waiting_twin_is_told_why(rule)


def test_a_stale_refusal_is_dropped() raises:
    for rule in rules():
        _a_stale_refusal_is_dropped(rule)


def test_a_resent_report_changes_what_the_worker_matches() raises:
    for rule in rules():
        _a_resent_report_changes_what_the_worker_matches(rule)


def test_work_behind_a_full_round_still_starts_its_wait() raises:
    for rule in rules():
        _work_behind_a_full_round_still_starts_its_wait(rule)


def test_the_default_wait_is_minutes() raises:
    for rule in rules():
        _the_default_wait_is_minutes(rule)


def test_the_refusal_comes_at_the_deadline_through_reason_changes() raises:
    for rule in rules():
        _the_refusal_comes_at_the_deadline_through_reason_changes(rule)


def test_the_wait_restarts_when_a_worker_that_could_run_it_leaves() raises:
    for rule in rules():
        _the_wait_restarts_when_a_worker_that_could_run_it_leaves(rule)


def main() raises:
    test_an_action_goes_only_to_a_worker_that_satisfies_its_platform()
    test_work_no_worker_satisfies_waits_with_a_reason_then_is_refused()
    test_a_worker_that_can_run_it_ends_the_wait_and_the_wait_restarts()
    test_work_larger_than_every_matching_worker_is_unservable()
    test_a_vm_lease_waits_for_a_node_with_a_vm_slot()
    test_a_vm_image_places_on_its_digest_and_names_it_when_missing()
    test_a_caller_joining_a_waiting_twin_is_told_why()
    test_a_stale_refusal_is_dropped()
    test_a_resent_report_changes_what_the_worker_matches()
    test_work_behind_a_full_round_still_starts_its_wait()
    test_the_default_wait_is_minutes()
    test_the_refusal_comes_at_the_deadline_through_reason_changes()
    test_the_wait_restarts_when_a_worker_that_could_run_it_leaves()
    print("test_platform: PASS")
