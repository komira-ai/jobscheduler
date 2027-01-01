# =============================================================================
# whole_round.mojo: the caps of whole-node settings in one placement round: what
# the round counts, which worker a whole-machine request holds, and whether it may
# take a quiet worker at once.
#
# The port of the parts of crates/js-sched/src/scheduler/whole.rs that run in a
# round (lines 255-310 and 517-810): `Round`, `ceiling_of`, `capability`,
# `whole_held`, `whole_limits`, `whole_round`, `hold_whole`, `quiet_take`,
# `marked_workers`, `off_marks`, `whole_at_rest`, `whole_counts` and
# `last_capable`.
#
# Mark names use the operation number zero-padded to 20 digits, so that their
# string order is their numeric order.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first. The Rust slice
#   `&[(OperationId, Placed)]` is a `List[PlacedOp]`; `(id, position)` is two
#   arguments.
# - `hold_whole` answers a `WholeHold` for
#   `Result<Option<(WorkerId, WholeMark, Option<u64>)>, WholeWait>`;
#   `whole_at_rest` answers an `AtRest` for the triple `(Limits, Counts, usize)`.
# =============================================================================

from js_sched.backfill import kept as backfill_kept
from js_sched.input import serves
from js_sched.ordered import OrderedMap, set_contains, set_insert, set_of, set_union
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.gate import tail_of
from js_sched.scheduler.servable.heads import capable, reserve
from js_sched.scheduler.servable.servable import Servable
from js_sched.scheduler.whole_order import PlacedOp, drain_order, end_bounded
from js_sched.scheduler.worker import Worker
from js_sched.whole.drain import Drain, Turn, WholeMark, WholeWait
from js_sched.whole.tie import kept_first
from js_types.sched import FarmTime, LeaseKind, OperationId, WorkerId
from js_whole import WholeNodeConfig
from js_whole.caps import (
    Capability,
    Counts,
    Limits,
    Mark,
    OrdinaryRequest,
    capable_hosts,
    ceiling,
    ceiling_excess,
    last_capable_blocks,
    may_reserve,
)

comptime _HELD: UInt8 = 0
comptime _NOTHING: UInt8 = 1
comptime _STOPPED: UInt8 = 2


@fieldwise_init
struct Ordinary(ImplicitlyCopyable, Copyable, Movable):
    """A queued ordinary request that fits nowhere and waits at a queue position."""

    var position: UInt64
    var operation: OperationId


struct Round(Copyable, Movable):
    """What one placement round knows for the caps: the limits, the whole leases it
    counts, the ordinary requests ahead that wait, and the marks and waits it
    makes."""

    # Whether whole-node settings are on.
    var on: Bool
    # The limits of the caps.
    var limits: Limits
    # Workers held by a whole-machine lease at the start of the round, and the
    # whole-machine requests placed since.
    var held: Int
    # The queued ordinary requests not placed so far, with their queue positions.
    var ordinary: List[Ordinary]
    # The marks of this round, new and kept.
    var marks: OrderedMap[OperationId, WholeMark]
    # The waits of this round.
    var waits: OrderedMap[OperationId, WholeWait]

    def __init__(out self, on: Bool, var limits: Limits, held: Int):
        """A round with no ordinary request, mark or wait yet."""
        self.on = on
        self.limits = limits^
        self.held = held
        self.ordinary = List[Ordinary]()
        self.marks = OrderedMap[OperationId, WholeMark]()
        self.waits = OrderedMap[OperationId, WholeWait]()

    def placed_whole(mut self):
        """Counts a whole-machine request placed this round as a whole worker."""
        self.held += 1

    def waiting_ordinary(mut self, position: UInt64, operation: OperationId):
        """Notes an ordinary request that fits nowhere and waits at queue
        `position`."""
        if self.on:
            self.ordinary.append(Ordinary(position, operation))


struct WholeHold(Copyable, Movable):
    """What `hold_whole` found: the worker a request holds with its mark and the
    start expected there (`Held`), no worker to hold (`Nothing`), or the cap that
    stopped it (`Stopped`)."""

    var _tag: UInt8
    var worker: Optional[WorkerId]
    var mark: Optional[WholeMark]
    var start: Optional[UInt64]
    var wait: Optional[WholeWait]

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag
        self.worker = Optional[WorkerId]()
        self.mark = Optional[WholeMark]()
        self.start = Optional[UInt64]()
        self.wait = Optional[WholeWait]()

    @staticmethod
    def Held(var worker: WorkerId, var mark: WholeMark, start: Optional[UInt64]) -> Self:
        """The request holds `worker` under `mark`, expected to start there at
        `start` (farm milliseconds)."""
        var out = Self(_tag=_HELD)
        out.worker = Optional[WorkerId](worker^)
        out.mark = Optional[WholeMark](mark^)
        out.start = start
        return out^

    @staticmethod
    def Nothing() -> Self:
        """No worker could be held."""
        return Self(_tag=_NOTHING)

    @staticmethod
    def Stopped(var wait: WholeWait) -> Self:
        """A cap, or the last-capable rule, stopped the hold."""
        var out = Self(_tag=_STOPPED)
        out.wait = Optional[WholeWait](wait^)
        return out^

    def is_held(self) -> Bool:
        """Whether this is `Held`."""
        return self._tag == _HELD

    def is_nothing(self) -> Bool:
        """Whether this is `Nothing`."""
        return self._tag == _NOTHING

    def is_stopped(self) -> Bool:
        """Whether this is `Stopped`."""
        return self._tag == _STOPPED


struct AtRest(Copyable, Movable):
    """The limits and the counts the caps read between placement rounds, and the
    workers held by a whole-machine lease."""

    var limits: Limits
    var counts: Counts
    # How many workers a whole-machine lease holds.
    var held: Int

    def __init__(out self, var limits: Limits, var counts: Counts, held: Int):
        """The three figures."""
        self.limits = limits^
        self.counts = counts^
        self.held = held


def ceiling_of(limits: Limits) -> Int:
    """The ceiling of `limits`: the most workers that may be whole at once."""
    return Int(
        ceiling(limits.max_whole_node, limits.capable_hosts, limits.keep_for_ordinary)
    )


def capability(worker: Worker, now: FarmTime) -> Capability:
    """How a worker counts toward the capable hosts of the pool."""
    if not worker.alive(now):
        return Capability.Lost()
    # Needs an operator, as a tainted host does.
    if worker.phase.is_quarantined():
        return Capability.Tainted()
    # Leaving the pool.
    if worker.phase.is_draining():
        return Capability.Releasing()
    return Capability.Capable()


def whole_held(s: Scheduler) -> OrderedMap[WorkerId, FarmTime]:
    """The workers a whole-machine lease or a whole holder (`set_whole_holder`)
    holds, each with when the lease was granted."""
    var out = OrderedMap[WorkerId, FarmTime]()
    for i in range(len(s.held)):
        ref h = s.held.value_ref(i)
        var at = s.ops.index_of(h.operation)
        ref op = s.ops.value_ref(at)
        if not (
            op.request.kind == LeaseKind.WholeMachine
            or set_contains(s.drain.holders, h.operation)
        ):
            continue
        var holding = op.state.holding()
        if holding:
            out.insert(holding.value().worker.copy(), h.granted_at)
    return out^


def whole_limits(s: Scheduler, cfg: WholeNodeConfig) -> Limits:
    """The limits of the caps now, from the settings and the workers."""
    var hosts = List[Capability]()
    for i in range(len(s.workers)):
        ref w = s.workers.value_ref(i)
        if serves(w.caps, LeaseKind.WholeMachine):
            hosts.append(capability(w, s.now))
    return Limits(
        max_whole_node=cfg.max_whole_node,
        capable_hosts=capable_hosts(hosts),
        keep_for_ordinary=cfg.keep_for_ordinary,
        max_draining=cfg.max_draining,
        per_consumer=Optional[UInt64](),
    )


def _mark_name(id: OperationId) -> String:
    # Zero-padded to 20 digits, so that the order of the names is the order of the
    # ids.
    var digits = String(id.value)
    var out = String()
    for _ in range(20 - digits.byte_length()):
        out += "0"
    return out + digits


def whole_round(mut s: Scheduler) -> Round:
    """The start of a placement round: if the ceiling has fallen below the whole
    workers (a worker taken out of the pool, a cap lowered), drops the newest marks
    beyond it, never a held lease. A dropped mark bars no worker. The round's state
    for the caps."""
    if not s.whole_node:
        # Unread: no caps are checked without settings.
        return Round(
            False,
            Limits(
                max_whole_node=Optional[UInt64](UInt64(0)),
                capable_hosts=0,
                keep_for_ordinary=0,
                max_draining=0,
                per_consumer=Optional[UInt64](),
            ),
            0,
        )
    var cfg = s.whole_node.value().copy()
    var limits = whole_limits(s, cfg)
    var marks = List[Mark]()
    var held_workers = whole_held(s)
    for i in range(len(held_workers)):
        marks.append(
            Mark.Held(held_workers.key_at(i).as_str(), held_workers.value_at(i).as_millis())
        )
    var held = len(marks)
    var names = OrderedMap[String, OperationId]()
    for i in range(len(s.drain.marks)):
        var id = s.drain.marks.key_at(i)
        names.insert(_mark_name(id), id)
        marks.append(Mark.Reserved(_mark_name(id), s.drain.marks.value_ref(i).made.as_millis()))
    var bound = ceiling_of(limits)
    var excess = ceiling_excess(marks, UInt64(bound))
    for name in excess:
        var id = names.get(name)
        if id:
            _ = s.drain.marks.remove(id.value())
    return Round(True, limits^, held)


def hold_whole(
    s: Scheduler,
    mut servable: Servable,
    round: Round,
    id: OperationId,
    position: UInt64,
    reserved: List[WorkerId],
    placed: List[PlacedOp],
    var turn: Turn,
) -> WholeHold:
    """The worker whole-machine `id`, at queue `position`, holds this round, its
    mark and the start expected there; or the wait that stopped it (a cap, the
    last-capable rule), or nothing when no worker could be held.

    A mark belongs to its request until the request is placed or cancelled, past
    its deadline too, and no other request's hold or mark takes its worker
    (`off_marks`). The worker is picked again every round by the least tail: the
    mark moves to a worker whose tail has become shorter than its own worker's,
    keeping its age (`made`) and taking the new worker's tail end and a deadline
    counted from the move. On a tie (the same tail) it stays where it is
    (`kept_first`), and it moves too when its worker can no longer hold the
    request (gone, cordoned, barred to it). Staying on the kept worker needs no
    check: that mark is already counted. A move or a new mark is made only if the
    caps allow it (`may_reserve`; the request's own mark is not counted, as
    `Drain.turn` took it out) and the worker is not the last capable one of an
    older ordinary request, in which case the next worker by drain cost is tried.
    A move the caps refuse leaves the mark on its worker while that worker can
    still hold the request, so a mark is never dropped at a cap it was made
    under.

    The start time is when the request is expected to start there (empty: not
    known): the mark's tail end, or the worker's tail now if that ends sooner
    (`backfill.kept`); a known tail end is kept when the tail now is not known,
    and a mark made with no known tail end has no start, whatever the tail now, so
    nothing backfills under it.

    Head holds are not marks: `reserved` keeps a request off a worker a head
    holds, and no cap counts it. A worker a whole-machine lease holds, or a
    whole-machine request was placed on this round, is never marked: the lease is
    not touched, and the worker is counted once, as held."""
    var cfg = s.whole_node.value().copy()
    var at = s.ops.index_of(id)
    var request = s.ops.value_ref(at).request.copy()
    var out = set_union(reserved, turn.barred)
    # Another request's mark is never taken: it stays on its worker.
    var others = marked_workers(s, id)
    for worker in others:
        _ = set_insert(out, worker.copy())
    # A worker a whole-machine lease holds, granted before or placed this round,
    # is whole already: it is never marked, so no request waits behind another
    # one's whole-machine lease (that lease is never touched) and the caps count
    # the worker once, as held.
    var whole = whole_held(s)
    var whole_workers = whole.keys()
    for worker in whole_workers:
        _ = set_insert(out, worker.copy())
    for entry in placed:
        var other = s.ops.index_of(entry.operation)
        if other >= 0 and s.ops.value_ref(other).request.kind == LeaseKind.WholeMachine:
            _ = set_insert(out, entry.placed.worker.copy())
    var avoid = Drain.avoiding(s.ops.value_ref(at).avoid, turn.barred)
    var kept = Optional[WorkerId]()
    if turn.kept:
        kept = Optional[WorkerId](turn.kept.value().worker.copy())
    var drain = kept_first(drain_order(s, placed), kept.copy())
    var max_wall = s.max_walls.get(id)
    # The counts do not change while this request is picked: its own mark is out
    # of them, and no other mark is made or moved until it has its worker.
    var cap = may_reserve(whole_counts(s, round), round.limits.copy())
    # The pick is the least tail every round; only when the caps refuse a move
    # does the mark stay on its worker whatever the tails, while that worker could
    # still hold the request.
    var stay = Optional[WorkerId]()
    if cap:
        stay = kept.copy()
    var wait = Optional[WholeWait]()
    while True:
        var picked = reserve(servable, s.workers, request, out, avoid, stay.copy(), drain)
        if not picked:
            if wait:
                return WholeHold.Stopped(wait.take())
            return WholeHold.Nothing()
        var name = picked.take()
        if not kept or not (kept.value() == name):
            if cap:
                return WholeHold.Stopped(WholeWait.Cap(cap.value().copy()))
            if last_capable(s, servable, round, name, position, cfg):
                wait = Optional[WholeWait](WholeWait.LastCapable())
                _ = set_insert(out, name^)
                continue
        var tail = tail_of(drain, name)
        var mark = Drain.mark(name, tail, turn.kept.copy(), s.now, cfg, max_wall)
        mark = end_bounded(s, mark^)
        var start = Optional[UInt64]()
        if mark.tail_end:
            start = backfill_kept(Optional[UInt64](mark.tail_end.value().as_millis()), tail)
        return WholeHold.Held(name^, mark^, start)


def quiet_take(s: Scheduler, round: Round, id: OperationId) -> Bool:
    """Whether whole-machine `id` may take a worker that has no lease at once this
    round. The take adds one whole worker and drains none: it is checked against
    the ceiling and the floor kept for ordinary work (`may_reserve` with no
    draining worker counted), and `max_draining` does not apply. A request that
    already holds a mark is not checked: its mark is counted, and the take only
    turns it into a lease. The last-capable rule is not read here: an older
    ordinary request that a quiet worker could run is placed on it before this
    request is reached. Narrow caveat: an older ordinary request that is capable
    by facts but blocked by admission, or left over by the round's placement
    limit, is not placed first, so a quiet take can take its last capable
    worker."""
    if not s.whole_node or s.drain.marks.contains(id):
        return True
    var counts = whole_counts(s, round)
    counts.reserved = 0
    return not may_reserve(counts, round.limits.copy())


def marked_workers(s: Scheduler, id: OperationId) -> List[WorkerId]:
    """The workers the marks of requests other than `id` are on, of the marks this
    round has not reached yet: a request's own mark leaves them when the round
    reaches it (`Drain.turn`), and is kept or moved there. In mark order, not
    sorted."""
    var out = List[WorkerId]()
    for i in range(len(s.drain.marks)):
        if s.drain.marks.key_at(i) != id:
            out.append(s.drain.marks.value_ref(i).worker.copy())
    return out^


def off_marks(s: Scheduler, reserved: List[WorkerId], id: OperationId) -> Optional[List[WorkerId]]:
    """`reserved` with the workers `marked_workers` names for `id`, which picks a
    hold or places a whole-machine request: neither takes a worker another
    request's mark is on, so a mark is never pushed off its worker before its own
    request is reached. Ordinary work is placed there as before (work ahead of a
    request in queue order is never held back). Empty when there is no such mark,
    so `reserved` stands."""
    var marked = marked_workers(s, id)
    if len(marked) == 0:
        return Optional[List[WorkerId]]()
    return Optional[List[WorkerId]](set_union(reserved, set_of(marked)))


def whole_at_rest(s: Scheduler, cfg: WholeNodeConfig) -> AtRest:
    """The limits and the counts the caps read between placement rounds: the same
    `whole_limits` and `whole_counts` a round reads, with the marks as the last
    round left them and none made yet."""
    var held = len(whole_held(s))
    var round = Round(True, whole_limits(s, cfg), held)
    var counts = whole_counts(s, round)
    return AtRest(round.limits.copy(), counts^, held)


def whole_counts(s: Scheduler, round: Round) -> Counts:
    """What the caps count now: whole workers (held leases, marks not yet reached
    this round, marks made or kept), and those marks that are on a busy worker."""
    var whole = round.held
    var reserved = 0
    for i in range(len(s.drain.marks)):
        whole += 1
        var at = s.workers.index_of(s.drain.marks.value_ref(i).worker)
        if at >= 0 and s.workers.value_ref(at).leases > 0:
            reserved += 1
    for i in range(len(round.marks)):
        whole += 1
        var at = s.workers.index_of(round.marks.value_ref(i).worker)
        if at >= 0 and s.workers.value_ref(at).leases > 0:
            reserved += 1
    return Counts(whole=UInt64(whole), reserved=UInt64(reserved), consumer_whole=0)


def last_capable(
    s: Scheduler,
    mut servable: Servable,
    round: Round,
    host: WorkerId,
    position: UInt64,
    cfg: WholeNodeConfig,
) -> Bool:
    """Whether a mark on `host` for the request at `position` would take the last
    capable worker no whole mark holds of an older ordinary request that waits."""
    if cfg.allow_last_capable:
        return False
    # Only a whole mark takes a worker from an ordinary request: a head's hold is
    # its own, and a worker it holds is one it can still run on.
    var marked = List[WorkerId]()
    for i in range(len(s.drain.marks)):
        _ = set_insert(marked, s.drain.marks.value_ref(i).worker.copy())
    for i in range(len(round.marks)):
        _ = set_insert(marked, round.marks.value_ref(i).worker.copy())
    var ordinary = List[OrdinaryRequest]()
    for entry in round.ordinary:
        var at = s.ops.index_of(entry.operation)
        var names = List[String]()
        var could = capable(servable, s.workers, s.ops.value_ref(at).request, marked)
        for name in could:
            names.append(name.as_str())
        ordinary.append(OrdinaryRequest(position=entry.position, unreserved_capable=names^))
    return last_capable_blocks(host.as_str(), position, ordinary, False)
