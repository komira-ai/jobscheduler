# =============================================================================
# testing_rig.mojo: the helpers the scheduler's tests share.
#
# The port of the helpers that crates/js-sched/tests/ files each define for
# themselves, and of tests/digest/mod.rs (the stand-in for an action digest,
# which only its text form is used from): times, worker names, the Linux
# capabilities of a worker, the digest text a work key carries, a request
# builder, and readers of the grants and starts in a list of effects.
#
# Differences from the Rust tests:
# - A digest is its text form `<64 lowercase hex digits>/<size>`; `repeat_hash`
#   and `prefix_hash` make the two byte patterns the tests use.
# - `Harness` is the scheduler with the farm time of the next input in whole
#   seconds, as the tests of snapshot.rs, probe.rs and others drive it.
# =============================================================================

from std.testing import assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_caps import Request as Needs
from js_sched.harness import feed as feed_committing
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import leases_on
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    Outcome,
    Qos,
    ResultRef,
    Resources,
    StartLease,
    WaiterId,
    WorkKey,
    WorkerId,
)

comptime GIB: UInt64 = 1 << 30


def at(ms: UInt64) -> FarmTime:
    """The farm time `ms` milliseconds in."""
    return FarmTime.from_millis(ms)


def secs(s: UInt64) -> FarmTime:
    """The farm time `s` seconds in."""
    return FarmTime.from_millis(s * 1_000)


def w(name: String) -> WorkerId:
    """The worker named `name`."""
    return WorkerId.new(name)


def entry(key: String, value: String) -> CapEntry:
    """A `(key, value)` capability or property."""
    return CapEntry(key.copy(), value.copy())


def drivers_of(names: List[String]) -> List[String]:
    """`names` as the list `with_drivers` takes."""
    return names.copy()


def linux() raises -> NodeCaps:
    """A Linux x86_64 worker that runs containers."""
    var entries = List[CapEntry]()
    entries.append(entry("arch", "x86_64"))
    entries.append(entry("os", "linux"))
    var drivers = List[String]()
    drivers.append("container")
    return node_caps_from_report(entries).with_drivers(drivers)


def caps_of(entries: List[CapEntry], drivers: List[String]) raises -> NodeCaps:
    """The capabilities of a worker whose report is `entries`, running
    `drivers`."""
    return node_caps_from_report(entries).with_drivers(drivers)


def needs_of(entries: List[CapEntry]) raises -> Needs:
    """The platform request of `entries`."""
    return Needs.parse(entries)


def _nibble(n: UInt8) -> String:
    if n < 10:
        return chr(Int(48 + n))
    return chr(Int(87 + n))


def hex_of(bytes: List[UInt8]) -> String:
    """`bytes` as lowercase hex digits."""
    var out = String()
    for b in bytes:
        out += _nibble(b >> 4) + _nibble(b & 15)
    return out^


def repeat_hash(n: UInt8) -> List[UInt8]:
    """The hash of 32 bytes that all are `n`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(n)
    return out^


def prefix_hash(n: UInt64, width: Int) -> List[UInt8]:
    """The hash whose first `width` bytes are `n` big-endian, and the rest
    zero."""
    var out = List[UInt8]()
    for i in range(32):
        out.append(0)
    for i in range(width):
        out[width - 1 - i] = UInt8((n >> UInt64(8 * i)) & 255)
    return out^


def digest_text(hash: List[UInt8], size: UInt64) -> String:
    """The text form of a digest of `size` bytes hashing to `hash`."""
    return hex_of(hash) + "/" + String(size)


def work_key(hash: List[UInt8], size: UInt64) -> WorkKey:
    """The key of the action digest of `hash` and `size` on the instance
    `main`."""
    return WorkKey.new("main", digest_text(hash, size))


def key_n(n: UInt8) -> WorkKey:
    """The key of the action whose digest is 32 bytes of `n`, `n` bytes long."""
    return work_key(repeat_hash(n), UInt64(n))


def result_of(n: UInt8) -> ResultRef:
    """The stored result whose identity is 32 bytes of `n`, `n` bytes long."""
    return ResultRef.new(repeat_hash(n), UInt64(n))


def action_request(var key: WorkKey, qos: Qos, resources: Resources) -> Request:
    """A hermetic cached action of `resources` that asks for nothing of its
    worker."""
    var r = Request.new(key^, LeaseKind.Action, resources.copy())
    r.qos = qos.copy()
    return r^


def request_n(n: UInt8, qos: Qos) -> Request:
    """Action `n`: one core and 1 GiB."""
    return action_request(key_n(n), qos, Resources.new(1_000, GIB))


def worker_up(name: String, capacity: Resources, caps: NodeCaps) -> Event:
    """A worker coming up with its own name as its daemon instance."""
    return Event.WorkerUp(
        w(name), DaemonInstance.new(name), False, capacity.copy(), caps.copy()
    )


def grants_in(effects: List[Effect]) -> List[LeaseGrant]:
    """The lease grants the commit effects among `effects` propose, in order."""
    var out = List[LeaseGrant]()
    for e in effects:
        if e.is_commit() and e.record.value().lease:
            out.append(e.record.value().lease.value().copy())
    return out^


def starts_in(effects: List[Effect]) -> List[StartLease]:
    """The `Start` effects among `effects`, in order."""
    var out = List[StartLease]()
    for e in effects:
        if e.is_start():
            out.append(e.start.value().copy())
    return out^


def apply_at(mut s: Scheduler, now: FarmTime, var event: Event) -> List[Effect]:
    """Applies `event` at `now` as the state machine does, without feeding
    back its commits."""
    return apply(s, Input.new(now, event^))


struct Harness(Movable):
    """A scheduler of term 7 and the farm time, in whole seconds, of the next
    input, with the calls the snapshot and probe tests make."""

    var s: Scheduler
    var now: UInt64

    def __init__(out self, term: UInt64 = 7):
        """A scheduler of `term` at second 0."""
        self.s = Scheduler(term)
        self.now = 0

    def feed(mut self, var event: Event) -> List[Effect]:
        """Applies `event` at the current second."""
        return apply(self.s, Input.new(secs(self.now), event^))

    def worker(mut self, name: String, cpus: UInt64) raises:
        """A Linux worker of `cpus` cores and 64 GiB comes up; it answers no
        effect."""
        var effects = self.feed(
            worker_up(name, Resources.new(cpus * 1_000, 64 * GIB), linux())
        )
        assert_true(len(effects) == 0)

    def submit(mut self, n: UInt8, qos: Qos) raises:
        """Action `n` at `qos` is submitted; it answers no effect."""
        var effects = self.feed(Event.Submit(WaiterId(value=UInt64(n)), request_n(n, qos)))
        assert_true(len(effects) == 0)

    def tick(mut self) -> List[LeaseGrant]:
        """A tick; the grants it proposed."""
        return grants_in(self.feed(Event.Tick()))

    def commit(mut self, grant: LeaseGrant) raises:
        """The grant is committed; the one effect is its `Start`."""
        var effects = self.feed(Event.Committed(ControlRecord.Lease(grant.copy())))
        assert_true(len(effects) == 1 and effects[0].is_start())

    def start(mut self, grant: LeaseGrant) raises:
        """The worker says the grant's run started; no effect."""
        var effects = self.feed(Event.Started(grant.operation, grant.lease))
        assert_true(len(effects) == 0)

    def heartbeat(mut self, name: String):
        """The worker heartbeats listing the leases the scheduler holds for
        it."""
        var running = leases_on(self.s, w(name))
        _ = self.feed(Event.Heartbeat(w(name), running^, Optional[NodeLoad]()))


struct Farm(Movable):
    """A scheduler of term 1 and the farm time, in milliseconds, its inputs are
    applied at, with the calls the placement tests share. Inputs are applied as
    the state machine does, one at a time: a `Commit` effect is fed back by the
    caller."""

    var s: Scheduler
    var now: FarmTime

    def __init__(out self, ms: UInt64 = 0, term: UInt64 = 1):
        """A scheduler of `term` at farm time `ms`."""
        self.s = Scheduler(term)
        self.now = FarmTime.from_millis(ms)

    def feed(mut self, var event: Event) -> List[Effect]:
        """Applies `event` at the current time."""
        return apply(self.s, Input.new(self.now, event^))

    def up(mut self, name: String, capacity: Resources, caps: NodeCaps) raises:
        """Registers `name`, daemon instance `name`, with `capacity` and `caps`;
        it answers no effect."""
        var effects = self.feed(worker_up(name, capacity, caps))
        assert_true(len(effects) == 0)

    def submit(mut self, waiter: UInt64, var request: Request):
        """Submits `request` for `waiter`; the effects it answers are dropped."""
        _ = self.feed(Event.Submit(WaiterId(value=waiter), request^))

    def submit_quiet(mut self, waiter: UInt64, var request: Request) raises:
        """Submits `request` for `waiter`; it answers no effect."""
        var effects = self.feed(Event.Submit(WaiterId(value=waiter), request^))
        assert_true(len(effects) == 0)

    def grants(mut self) -> List[LeaseGrant]:
        """A tick; the grants it proposed."""
        return grants_in(self.feed(Event.Tick()))

    def commit(mut self, grant: LeaseGrant) raises -> StartLease:
        """Commits `grant`, which answers one `Start`; the `Start`."""
        var effects = self.feed(Event.Committed(ControlRecord.Lease(grant.copy())))
        assert_true(len(effects) == 1 and effects[0].is_start())
        return effects[0].start.value().copy()

    def started(mut self, grant: LeaseGrant):
        """The worker says the run of `grant` started."""
        _ = self.feed(Event.Started(grant.operation, grant.lease))

    def start(mut self, grant: LeaseGrant) raises -> StartLease:
        """Commits `grant` and reports it started; its `Start`."""
        var start = self.commit(grant)
        self.started(grant)
        return start^

    def finish(mut self, grant: LeaseGrant, var outcome: Outcome) raises:
        """Reports `grant` finished with `outcome` and commits the result: the
        report proposes one record, and committing it answers the waiters."""
        var proposed = self.feed(Event.Report(grant.operation, grant.lease, outcome^))
        assert_true(len(proposed) == 1 and proposed[0].is_commit())
        var answered = self.feed(Event.Committed(proposed[0].record.value().copy()))
        assert_true(len(answered) == 1 and answered[0].is_answer())

    def heartbeat(mut self, name: String, running: List[LeaseId]) -> List[Effect]:
        """The worker heartbeats listing `running`, with no load."""
        return self.feed(Event.Heartbeat(w(name), running.copy(), Optional[NodeLoad]()))
