# =============================================================================
# heads.mojo: the workers a blocked head of the queue, a whole-machine request
# or an action that owns its worker could hold, and the pick among them.
#
# The port of the parts of crates/js-sched/src/servable.rs that hold a worker:
# `HeadCandidate`, `head_candidates`, `hold_for_head_by_start`, `pool`, `roomy`,
# `reserve`, `holdable` and `capable`. (`avoided` is in `servable.mojo`.)
#
# Differences from the Rust code:
# - The functions are free functions taking the `Servable` first. A candidate
#   holds its worker's name by value.
# - `HeadCandidate.need` is the pair `need_cpu`, `need_mem`; the ends of the
#   leases (`ends`) are a `List[LeaseEnd]`, as `start_time` of `admission.head`
#   takes them; `hold_for_head_by_start` answers a `HeadHold` for Rust's
#   `(WorkerId, Option<u64>)`.
# - The pick of the least `(start is none, start, ratio)` is a loop that keeps
#   the first of equals, as `Iterator::min_by_key` does.
# =============================================================================

from js_sched.admission.head import LeaseEnd, Ratio, binding, start_time
from js_sched.admission.ledger import clamped
from js_sched.admission.state import Admission
from js_sched.admission.totals import Left
from js_sched.input import Request
from js_sched.ordered import OrderedMap, set_contains
from js_sched.scheduler.servable.attempt import Attempt
from js_sched.scheduler.servable.servable import Servable, avoided, profile_on
from js_sched.scheduler.worker import Worker
from js_types.sched import WorkerId
from js_whole.cost import DrainCost


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64.MAX - b:
        return UInt64.MAX
    return a + b


struct HeadCandidate(Copyable, Movable):
    """A worker a blocked head could hold."""

    var name: WorkerId
    # What the worker is charged before the head.
    var left: Left
    # The cores (millicores) the head is charged on the worker at the present
    # minute.
    var need_cpu: UInt64
    # The memory (bytes) the head is charged on the worker at the present minute.
    var need_mem: UInt64
    # The binding ratio the worker would be at with the head on it.
    var ratio: Ratio

    def __init__(
        out self,
        var name: WorkerId,
        left: Left,
        need_cpu: UInt64,
        need_mem: UInt64,
        ratio: Ratio,
    ):
        """A candidate with its figures."""
        self.name = name^
        self.left = left
        self.need_cpu = need_cpu
        self.need_mem = need_mem
        self.ratio = ratio


struct HeadHold(Copyable, Movable):
    """The worker a blocked head holds, with the start time that ranked it
    (farm milliseconds; empty: not known)."""

    var worker: WorkerId
    var start: Optional[UInt64]

    def __init__(out self, var worker: WorkerId, start: Optional[UInt64]):
        """A hold."""
        self.worker = worker^
        self.start = start


def head_candidates(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    adm: Admission,
    attempt: Attempt,
) -> List[HeadCandidate]:
    """The workers a blocked head could hold, in name order: those `attempt`'s
    request could run on but for the load, not in `reserved` or skipped for
    `avoid` and not owned whole by the request, each with its left side, the
    charge of the new lease at the present minute and the binding ratio it
    would be at."""
    ref request = attempt.request
    var at = servable.matching(workers, request)
    var skip = avoided(servable, at, workers, request, attempt.avoid, attempt.barred)
    var now = servable.now
    var wall = servable.wall
    var out = List[HeadCandidate]()
    for i in servable.memo.listed(at):
        ref name = servable.live[i]
        ref w = workers.value_ref(workers.index_of(name))
        if (
            set_contains(attempt.reserved, name)
            or not w.fits_before_end(now, wall)
            or set_contains(skip, name)
            or w.exclusive(request)
            or not w.has_room(request, True)
        ):
            continue
        var cost = clamped(attempt.cost, w.capacity)
        var left = w.load_state.left(now, w.capacity, adm.cfg)
        # The charge of the new lease at the present minute.
        var profile = profile_on(w, attempt.profile, request)
        var new_cpu: UInt64
        var new_mem: UInt64
        if profile:
            new_cpu = min(profile.value().new_cpu(0), w.capacity.cpu_millis)
            new_mem = min(profile.value().new_mem(0), w.capacity.memory_bytes)
        else:
            new_cpu = left.charged_cpu(cost)
            new_mem = cost.memory_bytes
        var ratio = binding(
            _sat_add(left.cpu, new_cpu),
            w.capacity.cpu_millis,
            _sat_add(left.mem, new_mem),
            w.capacity.memory_bytes,
        )
        out.append(HeadCandidate(name.copy(), left, new_cpu, new_mem, ratio))
    return out^


def _earlier(
    start: Optional[UInt64], ratio: Ratio, best: Optional[UInt64], best_ratio: Ratio
) -> Bool:
    """Whether `(start is none, start, ratio)` is below that of `best`."""
    if Bool(start) != Bool(best):
        return Bool(start)
    if start and start.value() != best.value():
        return start.value() < best.value()
    return ratio < best_ratio


def hold_for_head_by_start(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    adm: Admission,
    attempt: Attempt,
    ends: List[LeaseEnd],
) -> Optional[HeadHold]:
    """The worker a blocked head of the queue holds, with or without whole-node
    settings: of the workers `request` could run on but for the load, not in
    `reserved` or skipped for `avoid` and not owned whole by the request, the
    one it can start on first (`start_time`, with the lease ends in `ends`), a
    worker with no start time after every worker with one; among equals the
    smallest binding ratio, then the first by name. Nothing is kept from the
    last round. With the worker comes the start time that ranked it (empty: not
    known). Empty when no worker could take it at all.

    Two choices are deliberate. Ties among workers whose start time is unknown
    or equal use the binding ratio, the order the hold had before start times.
    And the start time is projected against the flat predicate (CPU and memory
    caps), not the horizon curves, the flat-memory guard or the cold cap: those
    can only make the real start later, so the projection is a lower bound in
    the cap dimension only. The measured load is held constant: if the real
    measured load falls, the real start can come earlier than projected, and
    backfill that fits the projected tail can then delay the head by up to that
    gap. The delay is bounded and is not starvation."""
    var now = servable.now.as_millis()
    var candidates = head_candidates(servable, workers, adm, attempt)
    var best = Optional[HeadHold]()
    var best_ratio = Ratio.new(0, 1)
    for c in candidates:
        ref w = workers.value_ref(workers.index_of(c.name))
        var charges = w.load_state.charges(c.left)
        var start = start_time(
            c.left,
            charges,
            ends,
            adm.cfg.cpu_limit(w.capacity),
            adm.cfg.mem_limit(w.capacity),
            c.need_cpu,
            c.need_mem,
            now,
        )
        if not best or _earlier(start, c.ratio, best.value().start, best_ratio):
            best = Optional[HeadHold](HeadHold(c.name.copy(), start))
            best_ratio = c.ratio
    return best^


def pool(
    mut servable: Servable, workers: OrderedMap[WorkerId, Worker], request: Request
) -> Int:
    """The pool `request` is run from: the platform and kind it needs, shared by
    every request that needs the same."""
    return servable.matching(workers, request)


def roomy(
    mut servable: Servable, workers: OrderedMap[WorkerId, Worker], request: Request
) -> Bool:
    """Whether some live worker placement may use that serves `request` could
    take it without being owned whole: one with more memory than the request
    asks for."""
    var at = servable.matching(workers, request)
    var demand = request.demand()
    for i in servable.memo.listed(at):
        ref w = workers.value_ref(workers.index_of(servable.live[i]))
        if w.capacity.fits(demand) and w.capacity.memory_bytes > request.resources.memory_bytes:
            return True
    return False


def reserve(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    request: Request,
    reserved: List[WorkerId],
    avoid: List[WorkerId],
    kept: Optional[WorkerId],
    drain: List[DrainCost],
) -> Optional[WorkerId]:
    """The worker to hold for a request that fits nowhere now: `kept` while it
    still could run it, else the first of `drain` (the workers by drain cost,
    the least tail first) that could. A whole-machine mark passes `kept` only
    when the caps refuse it a move, so that it stays on its worker; otherwise it
    is picked again by the least tail every round (`hold_whole`). Never one in
    `reserved`, nor one in `avoid` while `fit` skips it. Only a whole-machine
    lease or an action that owns its worker (`Request.owns_worker`) holds a
    worker (the caller asks only for one; an action, and a whole-machine
    request without whole-node settings, keeps nothing and passes no `kept`);
    an action at a worker's whole memory waits until some worker has no lease,
    and nothing reserves one for it."""
    var candidates = holdable(servable, workers, request, reserved, avoid)
    if kept and set_contains(candidates, kept.value()):
        return kept.copy()
    for cost in drain:
        for name in candidates:
            if name.as_str() == cost.id:
                return Optional[WorkerId](name.copy())
    return Optional[WorkerId]()


def holdable(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    request: Request,
    reserved: List[WorkerId],
    avoid: List[WorkerId],
) -> List[WorkerId]:
    """The live workers a request that waits for a worker to empty could hold:
    not in `reserved`, not skipped for `avoid`, and big enough for the request's
    demand. In name order."""
    var at = servable.matching(workers, request)
    var skip = avoided(servable, at, workers, request, avoid, List[WorkerId]())
    var now = servable.now
    var wall = servable.wall
    var demand = request.demand()
    var out = List[WorkerId]()
    for i in servable.memo.listed(at):
        ref name = servable.live[i]
        ref w = workers.value_ref(workers.index_of(name))
        if (
            not set_contains(reserved, name)
            and w.fits_before_end(now, wall)
            and not set_contains(skip, name)
            and w.capacity.fits(demand)
        ):
            out.append(name.copy())
    return out^


def capable(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    request: Request,
    reserved: List[WorkerId],
) -> List[WorkerId]:
    """The live workers placement may use that could run `request` once their
    bookings end and that are not in `reserved`: where an ordinary request that
    waits could go. In name order."""
    var at = servable.matching(workers, request)
    var demand = request.demand()
    var out = List[WorkerId]()
    for i in servable.memo.listed(at):
        ref name = servable.live[i]
        ref w = workers.value_ref(workers.index_of(name))
        if not set_contains(reserved, name) and w.capacity.fits(demand):
            out.append(name.copy())
    return out^
