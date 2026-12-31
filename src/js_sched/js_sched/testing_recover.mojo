# =============================================================================
# testing_recover.mojo: what the recover tests share: a scheduler recovered
# from a store's operations and fed events at whole seconds of farm time.
#
# The port of the helpers of crates/js-sched/tests/recover.rs (`request`, `at`,
# `feed`, `node`, `up`, `heartbeat`, `queued`, `leased`, `recovered`,
# `committed_lease`, `with_disk`, `up_with_disk`).
#
# Differences from the Rust helpers: a Rust helper asserts with `assert!` where
# the Mojo helper raises; `committed_lease` reads an `OpState` as its holding
# and its committed flag.
# =============================================================================

from js_caps import CapEntry, node_caps_from_report
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler, recording_requeues
from js_sched.scheduler.machine import apply
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.state import OpState
from js_sched.testing_whole import GIB, work_key
from js_types.sched.usage import LeaseCost, NodeLoad
from js_types.sched import (
    Effect,
    FarmTime,
    LeaseId,
    LeaseKind,
    OperationId,
    Qos,
    Resources,
    WaiterId,
    WorkerId,
)

# The term the recovering scheduler grants under.
comptime TERM: UInt64 = 7


def request(tag: UInt8) -> Request:
    """A CI action of the work `tag`: one core and 1 GiB."""
    var r = Request.new(work_key(tag), LeaseKind.Action, Resources.new(1_000, GIB))
    r.qos = Qos.Ci()
    return r^


def at(secs: UInt64) -> FarmTime:
    """Farm time `secs` seconds on."""
    return FarmTime.from_millis(secs * 1_000)


def feed(mut s: Scheduler, secs: UInt64, var event: Event) -> List[Effect]:
    """Feeds `event` at `secs`."""
    return apply(s, Input.new(at(secs), event^))


def node(name: String) -> WorkerId:
    """The worker `name`."""
    return WorkerId.new(name)


def _linux() raises -> List[CapEntry]:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    return entries^


def _register(mut s: Scheduler, secs: UInt64, name: String, var capacity: Resources) raises:
    var drivers = List[String]()
    drivers.append("container")
    var caps = node_caps_from_report(_linux()).with_drivers(drivers)
    var event = Event.WorkerUp(
        node(name), DaemonInstance.new("daemon"), False, capacity^, caps^
    )
    if len(feed(s, secs, event^)) != 0:
        raise Error("a worker coming up emits nothing")


def up(mut s: Scheduler, secs: UInt64, name: String) raises:
    """Registers `name` with 4 cores and 8 GiB at `secs`."""
    _register(s, secs, name, Resources.new(4_000, 8 * GIB))


def up_with_disk(mut s: Scheduler, secs: UInt64, name: String) raises:
    """Registers `name` with 4 cores, 8 GiB and 100 GiB of scratch disk."""
    _register(s, secs, name, Resources.new(4_000, 8 * GIB).with_disk_bytes(100 * GIB))


def heartbeat(mut s: Scheduler, secs: UInt64, name: String, var running: List[LeaseId]) raises:
    """A heartbeat of `name` at `secs` listing `running`; it emits nothing."""
    var event = Event.Heartbeat(node(name), running^, Optional[NodeLoad]())
    if len(feed(s, secs, event^)) != 0:
        raise Error("a heartbeat emits nothing")


def queued(operation: UInt64, var request: Request) -> Recovered:
    """A queued operation `operation` of `request`, its waiter numbered as it."""
    return Recovered(
        OperationId(operation),
        request^,
        WaiterId(operation),
        Optional[RecoveredLease](),
        0,
        Optional[Fate](),
    )


def leased(operation: UInt64, var request: Request, seq: UInt64, worker: String) -> Recovered:
    """As `queued`, holding the committed lease `seq` of the term on `worker`."""
    var r = queued(operation, request^)
    r.lease = Optional[RecoveredLease](
        RecoveredLease(LeaseId.new(TERM, seq), node(worker), Optional[LeaseCost]())
    )
    return r^


def recovered(var operations: List[Recovered]) -> Scheduler:
    """A scheduler recovered over `operations`, granting leases from seq 20 and
    operation ids from 10."""
    var s = Scheduler(1)
    recording_requeues(s)
    recover(s, TERM, OperationId(10), 20, operations^)
    return s^


def committed_lease(state: Optional[OpState]) -> Optional[LeaseId]:
    """The lease of a leased operation whose grant is committed."""
    if not state:
        return Optional[LeaseId]()
    if not state.value()._committed:
        return Optional[LeaseId]()
    return Optional[LeaseId](state.value().holding().value().lease)


def with_disk(var request: Request, disk: UInt64) -> Request:
    """`request` booking `disk` bytes of scratch disk."""
    request.resources = request.resources.with_disk_bytes(disk)
    return request^
