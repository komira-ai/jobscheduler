# =============================================================================
# testing_backfill.mojo: what the backfill tests share: a farm that places by the
# booked rule with whole-node settings and backfill, jobs of a given wall time,
# the reservation records of a recording scheduler, and the rig of the head
# tests.
#
# The port of the helpers of crates/js-sched/tests/backfill.rs (`farm`,
# `enforced`, `marked`, `job_of`, `job`, `full_on`), backfill/reservation_record.rs
# (`recording`, `marked`, `job`, `released`, `marked_record`) and
# backfill_head.rs (`node`, `backfilling`, `place_four`, `head_on_b`, `small`).
#
# Differences from the Rust helpers:
# - A `Duration` is `UInt64` nanoseconds; a wall time that may be absent is an
#   `Optional[UInt64]`.
# - A tuple a helper returns is a small struct (`Marked`, `JobOf`, `Ending`).
# - The curves are the scheduler's own `CurveBook` (`Scheduler.curves`), set by
#   the test after the farm is made.
# - Rust asserts inside a helper with `assert!`; here the helper uses the
#   `std.testing` asserts, which raise.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.counters import Prediction
from js_sched.backfill import Backfill
from js_sched.input import Event, Request
from js_sched.reservation import (
    LeaseRelease,
    ReservationEnd,
    ReservationEvent,
    ReservationRecord,
)
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.gate_ops import with_backfill
from js_sched.scheduler.reservation_ops import recording_reservations, take_reservations
from js_sched.scheduler.view import head_hold, next_operation
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_load import GIB, Rig, warm
from js_sched.testing_whole import DAY, Farm, Running, booked, request, secs, t, w
from js_types.sched import (
    FarmTime,
    LeaseGrant,
    LeaseKind,
    OperationId,
    Qos,
    Resources,
    StartLease,
    WorkerId,
)
from js_whole import WholeNodeConfig


def farm_with(backfill: Optional[Backfill]) -> Farm:
    """A scheduler with whole-node settings, placing by the booked rule, with
    `backfill` (none: the default settings)."""
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    if backfill:
        with_backfill(s, backfill.value())
    return Farm(s^)


def farm_of(var s: Scheduler) -> Farm:
    """A farm of `s` with the whole-node settings of the backfill tests."""
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    return Farm(s^)


def enforced() -> Farm:
    """`farm_with` bounds enforced up to a day."""
    return farm_with(Optional[Backfill](Backfill.enforced(DAY)))


@fieldwise_init
struct Marked(Copyable, Movable):
    """The lease and the whole-machine request `marked` made."""

    var lease: LeaseGrant
    var whole: OperationId


def marked(mut f: Farm) raises -> Marked:
    """Worker `a` with one lease that may run 600 s, from 0, and a
    whole-machine request that holds `a`: its tail ends at 600 s."""
    f.worker("a")
    var lease = f.lease_on("a", secs(600))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    return Marked(lease^, whole)


def held_on(f: Farm, operation: OperationId, name: String) -> Bool:
    """Whether `operation` holds the worker `name`."""
    var held = f.held_for(operation)
    return Bool(held) and held.value() == w(name)


def is_on(got: Optional[WorkerId], name: String) -> Bool:
    """Whether `got` is the worker `name`."""
    return Bool(got) and got.value() == w(name)


def grant_on(got: Optional[LeaseGrant], name: String) -> Bool:
    """Whether `got` is a grant on the worker `name`."""
    return Bool(got) and got.value().worker == w(name)


@fieldwise_init
struct JobOf(Copyable, Movable):
    """A submitted job: its operation and its grant, started, if it was
    placed."""

    var operation: OperationId
    var grant: Optional[LeaseGrant]


def job_of(mut f: Farm, qos: Qos, wall: Optional[UInt64]) raises -> JobOf:
    """Submits an action of `qos` that may run `wall` (none: no wall time) at the
    farm time now and runs a round: its grant, started, if it was placed."""
    f.next_n += 1
    var operation = next_operation(f.s)
    if wall:
        set_max_wall(f.s, operation, wall.value())
    var r = request(f.next_n, LeaseKind.Action)
    r.qos = qos.copy()
    f.submit(r^)
    for grant in f.grants():
        if grant.operation == operation:
            f.start(grant)
            return JobOf(operation, Optional[LeaseGrant](grant.copy()))
    return JobOf(operation, Optional[LeaseGrant]())


def job(mut f: Farm, wall: Optional[UInt64]) raises -> Optional[WorkerId]:
    """`job_of` at the request's QoS, `ci`: the worker it was placed on."""
    var got = job_of(f, Qos.Ci(), wall)
    if got.grant:
        return Optional[WorkerId](got.grant.value().worker.copy())
    return Optional[WorkerId]()


def ms_list(*values: UInt64) -> List[UInt64]:
    """`values`, as a list."""
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def secs_opt(n: UInt64) -> Optional[UInt64]:
    """`n` seconds in nanoseconds, as an optional wall time."""
    return Optional[UInt64](secs(n))


def millis_ns(ms: UInt64) -> UInt64:
    """`ms` milliseconds in nanoseconds."""
    return ms * 1_000_000


def advance_none(mut f: Farm, ms: UInt64) raises:
    """Moves the farm time to `ms`, asserting no round grants anything."""
    assert_equal(len(f.advance(ms)), 0)


def ops_of(grants: List[LeaseGrant]) -> List[OperationId]:
    """The operations of `grants`, in order."""
    var out = List[OperationId]()
    for g in grants:
        out.append(g.operation)
    return out^


def assert_ops(grants: List[LeaseGrant], want: OperationId) raises:
    """Asserts `grants` is one grant, of `want`."""
    var ops = ops_of(grants)
    assert_equal(len(ops), 1)
    assert_true(ops[0] == want)


@fieldwise_init
struct Ending(Copyable, Movable):
    """A running lease and the farm time its bound ends."""

    var end: UInt64
    var grant: LeaseGrant


def sort_endings(mut items: List[Ending]):
    """Sorts `items` by end, keeping the order of equal ends."""
    for i in range(1, len(items)):
        var j = i
        while j > 0 and items[j - 1].end > items[j].end:
            var held = items[j].copy()
            items[j] = items[j - 1].copy()
            items[j - 1] = held^
            j -= 1


def submit_owner(mut f: Farm) -> OperationId:
    """Submits an action that owns its worker and returns its operation."""
    f.next_n += 1
    var owner = next_operation(f.s)
    var r = request(f.next_n, LeaseKind.Action)
    r.whole_worker = True
    f.submit(r^)
    return owner


def full_on(mut f: Farm, name: String, wall: UInt64) raises -> LeaseGrant:
    """An action of 7.5 of the worker's 8 cores that may run `wall`, placed on
    `name` and started now: no job of a core fits beside it."""
    return f.place_sized_on(name, Optional[UInt64](wall), Resources.new(7_500, GIB))


def drop_worker(mut f: Farm, name: String):
    """Forgets `name` in the farm's own lists, so its heartbeats stop."""
    var workers = List[WorkerId]()
    for worker in f.workers:
        if not (worker == w(name)):
            workers.append(worker.copy())
    f.workers = workers^
    var running = List[Running]()
    for entry in f.running:
        if not (entry.worker == w(name)):
            running.append(entry.copy())
    f.running = running^


# ---- reservation records ----------------------------------------------------


def recording() -> Farm:
    """A scheduler with whole-node settings, placing by the booked rule, with
    bounds enforced up to a day, recording reservations."""
    var f = enforced()
    recording_reservations(f.s)
    return f^


def recording_marked(mut f: Farm) raises -> Marked:
    """`marked`, and the events so far are taken and none."""
    var got = marked(f)
    assert_equal(len(take_reservations(f.s)), 0)
    return got^


def released(
    grant: LeaseGrant,
    granted: UInt64,
    released_at: UInt64,
    estimate: Optional[UInt64],
    backfilled: Bool,
) -> ReservationEvent:
    """The release of `grant`, granted at `granted` and ended at `released_at`."""
    return ReservationEvent.Released(
        LeaseRelease(
            lease=grant.lease,
            operation=grant.operation,
            worker=grant.worker.copy(),
            granted_at=t(granted),
            released_at=t(released_at),
            estimate=estimate,
            backfilled=backfilled,
        )
    )


def marked_record(
    whole: OperationId,
    backfilled_core_seconds: UInt64,
    ended: UInt64,
    var end: ReservationEnd,
) -> ReservationEvent:
    """The record of the request `marked` holds on `a`: blocked and reserved at
    0 with its start expected at 600 s, never moved, ended at `ended` as `end`
    says."""
    return ReservationEvent.Ended(
        ReservationRecord(
            operation=whole,
            blocked_at=t(0),
            reserved_at=Optional[FarmTime](t(0)),
            estimated_start=Optional[FarmTime](t(600_000)),
            last_estimate=Optional[FarmTime](t(600_000)),
            moves=0,
            backfilled_core_seconds=backfilled_core_seconds,
            ended_at=t(ended),
            end=end^,
        )
    )


def events_equal(got: List[ReservationEvent], want: List[ReservationEvent]) -> Bool:
    """Whether `got` and `want` hold the same events in order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def events_of(var a: ReservationEvent) -> List[ReservationEvent]:
    """A list of the one event `a`."""
    var out = List[ReservationEvent]()
    out.append(a^)
    return out^


def events_of2(var a: ReservationEvent, var b: ReservationEvent) -> List[ReservationEvent]:
    """A list of the events `a` then `b`."""
    var out = List[ReservationEvent]()
    out.append(a^)
    out.append(b^)
    return out^


# ---- the head tests ---------------------------------------------------------


def head_node() -> Resources:
    """A worker of 8 cores and 32 GiB."""
    return Resources.new(8_000, 32 * GIB)


def backfilling(mut r: Rig, whole_node: Bool):
    """`r`'s scheduler with bounds enforced up to a day, and whole-node
    settings if `whole_node`, keeping what the scheduler was given."""
    with_backfill(r.s, Backfill.enforced(DAY))
    if whole_node:
        with_whole_node(r.s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))


def place_four(
    mut r: Rig, worker: String, others: List[String], walls: List[UInt64]
) raises -> List[StartLease]:
    """Places four actions of a core on `worker`, each charged a core, with
    `walls` as their max wall times in seconds, the other workers cordoned for
    the round: their starts, in the order of `walls`."""
    for other in others:
        _ = r.feed(Event.Cordon(w(other)))
    var ops = List[OperationId]()
    for _ in range(4):
        ops.append(r.action(1_000, 4 * GIB, Optional[Prediction](warm(1_000, 0))))
    for i in range(4):
        set_max_wall(r.s, ops[i], secs(walls[i]))
    var starts = r.tick()
    assert_equal(len(starts), 4)
    for other in others:
        _ = r.feed(Event.Uncordon(w(other)))
    assert_equal(len(r.held(worker)), 4)
    var out = List[StartLease]()
    for op in ops:
        for s in starts:
            if s.operation == op:
                out.append(s.copy())
    return out^


@fieldwise_init
struct HeadOnB(Movable):
    """The head and the four starts on `b`, from `head_on_b`."""

    var head: OperationId
    var on_b: List[StartLease]


def head_on_b(mut r: Rig, early: Bool) raises -> HeadOnB:
    """Workers `a` (four leases ending at 200 s) and `b` (two ending at 100 s,
    two at 900 s), and a head needing 6 cores that holds `b`: where they free up
    first, at 100 s, or the only worker left when `a` is cordoned `early`, before
    the head. `a` is cordoned after, if not before, so later work can go to `b`
    or nowhere. The head, and `b`'s four starts (the two of 100 s first)."""
    r.up("a", head_node())
    r.up("b", head_node())
    r.baseline("a")
    r.baseline("b")
    var only_b = List[String]()
    only_b.append("b")
    var only_a = List[String]()
    only_a.append("a")
    var w200 = ms_list(200, 200, 200, 200)
    _ = place_four(r, "a", only_b, w200)
    var w_b = ms_list(100, 100, 900, 900)
    var on_b = place_four(r, "b", only_a, w_b)
    if early:
        _ = r.feed(Event.Cordon(w("a")))
    var head = r.action(6_000, 4 * GIB, Optional[Prediction](warm(6_000, 0)))
    _ = r.round(1_000)
    var hold = head_hold(r.s, head)
    assert_true(Bool(hold) and hold.value() == w("b"))
    if not early:
        _ = r.feed(Event.Cordon(w("a")))
    return HeadOnB(head, on_b^)


def small(mut r: Rig, wall_s: UInt64) raises -> Optional[String]:
    """Submits an action of a core that may run `wall_s`, and runs a round at the
    time now: the worker it was placed on, if any."""
    var op = r.action(1_000, GIB, Optional[Prediction](warm(1_000, 0)))
    set_max_wall(r.s, op, secs(wall_s))
    for s in r.tick():
        if s.operation == op:
            return Optional[String](String(s.worker.as_str()))
    return Optional[String]()
