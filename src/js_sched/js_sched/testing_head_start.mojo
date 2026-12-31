# =============================================================================
# testing_head_start.mojo: the rig of the tests of which worker a blocked head
# holds (`test_head_start_time_a.mojo` and `_b.mojo`).
#
# The port of the functions of crates/js-sched/tests/head_start_time.rs that are
# not tests: `node`, `place_four`, `configured`, `two_loaded`, `two_loaded_off`,
# `fill`, `walls`, `head`, `two_whole_loaded`, `owner` and `eight_on`. The rig
# itself is `testing_load`.
#
# Differences from the Rust code:
# - the curves of `two_loaded` are a list of the numbers `n` whose key `k<n>`
#   has a P90 of one wall minute (set through the rig, since the scheduler
#   holds the curves), where Rust passes a `Curves` fake;
# - `walls` takes a list of `Optional[UInt64]` seconds; a max wall time is
#   `UInt64` nanoseconds;
# - `configured` sets the whole-node settings on the rig's own scheduler.
# =============================================================================

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.input import Event
from js_sched.scheduler.core import with_whole_node
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_load import GIB, Rig, caps, w, warm
from js_types.sched import LeaseKind, OperationId, Resources, StartLease, WorkerId
from js_whole import WholeNodeConfig


def node() -> Resources:
    """An 8-core worker with 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def one_of(worker: String) -> List[String]:
    """The list of the name `worker`."""
    var out = List[String]()
    out.append(worker)
    return out^


def _cordon(mut r: Rig, others: List[String]):
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))


def _uncordon(mut r: Rig, others: List[String]):
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))


def place_four(mut r: Rig, worker: String, others: List[String], booked: UInt64, charge: UInt64) raises:
    """Places four actions on `worker` alone: each books `booked` millicores and
    is predicted at `charge`."""
    _cordon(r, others)
    for _ in range(4):
        _ = r.action(booked, 4 * GIB, Optional[Prediction](warm(charge, 0)))
    if len(r.tick()) != 4:
        raise Error("the four actions are placed")
    _uncordon(r, others)
    if len(r.held(worker)) != 4:
        raise Error("the worker holds the four")


def configured(mut r: Rig):
    """Puts the whole-node settings on `r`'s scheduler, keeping what it was
    given."""
    with_whole_node(r.s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))


def fill(mut r: Rig, booked: UInt64, charge: UInt64) raises:
    """Two 8-core workers, each with four leases (`a`'s operations are 0 to 3,
    `b`'s 4 to 7), charged by prediction."""
    r.up("a", node())
    r.up("b", node())
    r.baseline("a")
    r.baseline("b")
    place_four(r, "a", one_of("b"), booked, charge)
    place_four(r, "b", one_of("a"), booked, charge)


def two_loaded(lives: List[Int], booked: UInt64, charge: UInt64) raises -> Rig:
    """Two 8-core workers, each with four leases, charged by prediction, with
    whole-node settings on: the head is held by start time. The keys `k<n>` for
    the `n` of `lives` have a P90 of one wall minute."""
    var r = Rig(LoadConfig())
    for n in lives:
        r.set_life("k" + String(n), 1)
    configured(r)
    fill(r, booked, charge)
    return r^


def two_loaded_off(booked: UInt64, charge: UInt64) raises -> Rig:
    """As `two_loaded`, with no whole-node settings: the head is held by start
    time all the same."""
    var r = Rig(LoadConfig())
    fill(r, booked, charge)
    return r^


def no_lives() -> List[Int]:
    """No key has a P90 of wall minutes."""
    return List[Int]()


def lives_of(first: Int, last: Int) -> List[Int]:
    """The numbers `first` to `last`, the last one not included."""
    var out = List[Int]()
    for n in range(first, last):
        out.append(n)
    return out^


def walls(mut r: Rig, first: UInt64, secs: List[Optional[UInt64]]):
    """The max wall time, in seconds, of the operations from `first`; empty sets
    none."""
    for i in range(len(secs)):
        if secs[i]:
            set_max_wall(r.s, OperationId(first + UInt64(i)), secs[i].value() * 1_000_000_000)


def sec(n: UInt64) -> Optional[UInt64]:
    """A max wall time of `n` seconds."""
    return Optional[UInt64](n)


def four(a: UInt64, b: UInt64, c: UInt64, d: UInt64) -> List[Optional[UInt64]]:
    """Four max wall times, in seconds."""
    var out = List[Optional[UInt64]]()
    out.append(sec(a))
    out.append(sec(b))
    out.append(sec(c))
    out.append(sec(d))
    return out^


def same_four(n: UInt64) -> List[Optional[UInt64]]:
    """Four equal max wall times, in seconds."""
    return four(n, n, n, n)


def head(mut r: Rig, cpu: UInt64) -> OperationId:
    """A blocked head action of `cpu` millicores, predicted at the same."""
    return r.action(cpu, 4 * GIB, Optional[Prediction](warm(cpu, 0)))


def two_whole_loaded() raises -> Rig:
    """Two 8-core workers that also serve whole-machine leases, each with four
    leases, with whole-node settings on: `a`'s leases (operations 0 to 3) end at
    200 s, `b`'s (4 to 7) at 900 s."""
    var r = Rig(LoadConfig())
    configured(r)
    var drivers = List[String]()
    drivers.append("native-whole-machine")
    r.up_with("a", node(), caps("container").with_drivers(drivers.copy()))
    r.up_with("b", node(), caps("container").with_drivers(drivers.copy()))
    r.baseline("a")
    r.baseline("b")
    place_four(r, "a", one_of("b"), 1_000, 1_000)
    place_four(r, "b", one_of("a"), 1_000, 1_000)
    walls(r, 0, same_four(200))
    walls(r, 4, same_four(900))
    return r^


def owner(mut r: Rig) -> OperationId:
    """A request that owns its worker, queued behind nothing."""
    var request = r.request(LeaseKind.Action, 1_000, 4 * GIB)
    request.whole_worker = True
    request.pin = Optional[WorkerId]()
    return r.submit(request^)


def eight_on(mut r: Rig, worker: String, others: List[String]) raises -> List[StartLease]:
    """Eight actions of 4 cores each, placed on `worker` alone; their starts."""
    _cordon(r, others)
    for _ in range(8):
        _ = r.action(4_000, 4 * GIB, Optional[Prediction](warm(4_000, 0)))
    var starts = r.tick()
    if len(starts) != 8:
        raise Error("the eight actions are placed")
    _uncordon(r, others)
    for s in starts:
        if not (s.worker == w(worker)):
            raise Error("every lease is on " + worker)
    return starts^
