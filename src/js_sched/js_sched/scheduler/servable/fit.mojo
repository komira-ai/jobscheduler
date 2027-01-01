# =============================================================================
# fit.mojo: the pick of a worker for a request, and its booking there.
#
# The port of the parts of crates/js-sched/src/servable.rs that place a request:
# `Servable::fit`, `pool_of`, `probe`, `vm_within_flat_memory`, `admitted`,
# `booked_with`, `loads` and `scored`, `charged`.
#
# Differences from the Rust code:
# - `fit` and the rest are free functions taking the `Servable` first; `profile_on`
#   and `avoided` are in `servable.mojo`, beside `Servable.matching`, because
#   `heads.mojo` reads them too.
# - `fit` takes the curve book of the scheduler (`CurveBook`), which
#   `Admission.count_admitted` reads, where Rust's `Admission` holds the source.
# - `workers` is mutated in place (`OrderedMap.value_mut`). A candidate list is a
#   `List[WorkerId]` of names (Rust borrows them).
# - `probe` answers an `Optional[ProbeRefusal]` for Rust's `Result<(), ProbeRefusal>`.
# - `charged` answers a `Charged` for Rust's pair.
# - `of_first_provider` is applied through the indices `first_provider_indices`
#   answers (`worker.mojo`).
# =============================================================================

from js_sched.admission.counters import Blocked
from js_sched.admission.horizon import new_charge
from js_sched.admission.ledger import clamped
from js_sched.admission.profile import Profile
from js_sched.admission.state import Admission
from js_sched.admission.totals import Left
from js_sched.cordon import Cordons
from js_sched.curve_book import CurveBook
from js_sched.input import Request
from js_sched.load import Charge, LoadedWorker, SLOTS, least_loaded
from js_sched.ordered import OrderedMap, set_insert
from js_sched.probe import ProbeHost, ProbeRefusal, admit_probe
from js_sched.refusal import RefusalKind
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.servable.attempt import Attempt
from js_sched.scheduler.servable.servable import (
    Fit,
    Passed,
    Placed,
    Servable,
    avoided,
    profile_on,
)
from js_sched.scheduler.worker import Worker, first_provider_indices
from js_sched.score import HostFacts, LeaseFacts
from js_sched.scorer import SlotHost, SlotLoad, scorer_of
from js_types.sched import FarmTime, LeaseKind, WorkerId
from js_types.sched.usage import LeaseCost


struct Charged(Copyable, Movable):
    """The cost an attempt is charged on a worker, and what the worker is
    charged before it."""

    var cost: LeaseCost
    var left: Left

    def __init__(out self, cost: LeaseCost, left: Left):
        """A cost and a left side."""
        self.cost = cost
        self.left = left


struct Admitted(Copyable, Movable):
    """The candidates the predicate admitted, and why none was, if none."""

    var passed: List[Passed]
    var why: Optional[Blocked]

    def __init__(out self, var passed: List[Passed], why: Optional[Blocked]):
        """The admitted candidates and the reason."""
        self.passed = passed^
        self.why = why


def fit(
    mut servable: Servable,
    mut workers: OrderedMap[WorkerId, Worker],
    mut adm: Admission,
    curves: CurveBook,
    attempt: Attempt,
) -> Fit:
    """The least loaded live worker not in `reserved` that serves `request`'s
    kind, satisfies its platform and has room for it now. Books it there and
    returns the worker with what was booked: the request vector for an action,
    the worker's whole capacity for a whole-machine lease; the iOS device, for a
    request that asks for one (`Worker.free_device`); and what the lease is
    charged (`LeaseCost`).

    The platform and room are decided first and the load only ranks the workers
    that pass: a Mac is never the least loaded worker for Linux work. A worker
    in `reserved` (held for a whole-machine lease or for a blocked head), one
    that a whole-machine lease holds, and one that is draining or cordoned
    (`Servable` construction) are out before the load predicate is read and
    before any ranking, so a worker that is being emptied for someone is never
    the least loaded one for small work. The one exception is backfill: a worker
    in `reserved` stays in when the request ends, with the margin to spare, by
    that worker's start time in `starts` (`backfill`); the request is then
    judged and ranked there as on any other worker.

    For an action under `PlacementLoad.On`, room is the load predicate
    (`Admission`) and the ranking is by what the worker is charged
    (`Worker.load_charged`); under `Off` (the rollback switch) the booked rule
    and the booked ranking decide (`Worker.has_room`, `Worker.load`). A
    whole-machine lease, an action that owns its worker and an action at the
    whole host's memory go only to a worker with no lease, so every candidate
    has nothing booked and the first by name is taken. Such an action waits until
    some worker's free memory meets its request; nothing reserves a worker for
    it.

    With `not_whole` (a request a key floor raised) a worker whose memory the
    request equals is skipped: there it would own the host. `roomy` tells whether
    any worker is left.

    Of the workers that pass all of that (and, for an action under load
    admission, the load predicate), only those of the first machine provider in
    their platform's order (`set_provider_rank`) are ranked: the provider is the
    first key, and the score or the load decides within it, its tie-break
    unchanged. A worker of an earlier provider that has no room now never keeps
    the request off a later one's.

    A worker in `avoid` (one the operation's earlier runs ended on as the farm's
    fault) is skipped while a worker placement may use outside it could run the
    request once its bookings end: the request waits for that one. Only when none
    could is a worker in `avoid` taken, so a farm of one node still runs it."""
    var now = servable.now
    var wall = servable.wall
    ref request = attempt.request
    var pool = pool_of(servable, workers, request, attempt.avoid, attempt.barred)
    var by_load = adm.by_load() and request.kind == LeaseKind.Action
    # A VM is placed by its booking, and under load admission also held to the
    # flat-memory guard.
    var vm_by_load = adm.by_load() and request.kind == LeaseKind.Vm
    # The workers that pass everything but the load predicate.
    var candidates = List[WorkerId]()
    for name in pool:
        if not attempt.may_use(name, now):
            continue
        ref w = workers.value_ref(workers.index_of(name))
        if not w.has_room(request, by_load or Bool(attempt.judged_on(name))):
            continue
        if not w.fits_before_end(now, wall):
            continue
        if attempt.not_whole and w.exclusive(request):
            continue
        if vm_by_load and not vm_within_flat_memory(adm, w, attempt):
            continue
        candidates.append(name.copy())
    var blocked = Optional[Blocked]()
    # Pass 1 takes the first machine provider in order that has a worker that
    # can take the request now, and ranks only that provider's workers: the
    # provider is the first key, never a weight.
    var chosen = Optional[WorkerId]()
    if by_load:
        var taken = admitted(adm, workers, candidates, attempt, now)
        blocked = taken.why.copy()
        var names = List[WorkerId]()
        for p in taken.passed:
            names.append(p.name.copy())
        var keep = List[Passed]()
        for at in first_provider_indices(workers, names):
            keep.append(taken.passed[at].copy())
        chosen = scored(adm, workers, keep, attempt, now)
    else:
        # The first of the least loaded: `live` is in name order.
        var first = List[WorkerId]()
        for at in first_provider_indices(workers, candidates):
            first.append(candidates[at].copy())
        for name in first:
            if not chosen:
                chosen = Optional[WorkerId](name.copy())
                continue
            var best = workers.value_ref(workers.index_of(chosen.value())).load()
            if workers.value_ref(workers.index_of(name)).load() < best:
                chosen = Optional[WorkerId](name.copy())
    if not chosen:
        if blocked:
            adm.count_blocked(blocked.value())
        return Fit(Optional[Placed](), blocked^)
    var name = chosen.take()
    var at = workers.index_of(name)
    var done = charged(adm, workers.value_ref(at), attempt, now)
    var profile = profile_on(workers.value_ref(at), attempt.profile, request)
    ref worker = workers.value_mut(at)
    if request.kind == LeaseKind.Action:
        if by_load:
            adm.count_admitted(
                curves, request.key, done.cost, done.left.fallback, profile.copy()
            )
        if done.cost.cold:
            worker.load_state.note_cold(now, adm.cfg)
    var booked = worker.booking(request)
    if request.kind == LeaseKind.WholeMachine:
        worker.whole = True
    else:
        worker.whole = worker.exclusive(request)
    worker.booked = worker.booked.saturating_add(booked)
    worker.leases += 1
    if request.kind == LeaseKind.Action:
        worker.load_state.admit(attempt.lease, done.cost, profile^, now)
    elif request.kind == LeaseKind.Vm:
        worker.load_state.insert(attempt.lease, done.cost, True, Optional[Profile]())
    else:
        worker.load_state.note_lease()
    var device = worker.free_device(request.needs)
    if device:
        _ = set_insert(worker.devices, device.value().copy())
    return Fit(
        Optional[Placed](
            Placed(name^, booked^, device^, done.cost, Placement.default())
        ),
        Optional[Blocked](),
    )


def pool_of(
    mut servable: Servable,
    workers: OrderedMap[WorkerId, Worker],
    request: Request,
    avoid: List[WorkerId],
    barred: List[WorkerId],
) -> List[WorkerId]:
    """The workers `fit` looks at for `request`, in name order: for a probe
    (`Request.pin`) the worker it names alone, which the caller has admitted
    (`probe`); else the live workers that serve its kind and satisfy its
    platform, less those of `avoid` that placement skips (`avoided`) while a
    worker neither avoided nor `barred` could run the request."""
    if request.pin:
        var one = List[WorkerId]()
        one.append(request.pin.value().copy())
        return one^
    var at = servable.matching(workers, request)
    var skip = avoided(servable, at, workers, request, avoid, barred)
    var out = List[WorkerId]()
    for i in servable.memo.listed(at):
        ref name = servable.live[i]
        var skipped = False
        for s in skip:
            if s == name:
                skipped = True
                break
        if not skipped:
            out.append(name.copy())
    return out^


def probe(
    workers: OrderedMap[WorkerId, Worker],
    cordons: Cordons,
    now: FarmTime,
    pin: WorkerId,
    request: Request,
) -> Optional[ProbeRefusal]:
    """Whether the probe `request`, which names `pin`, may run there
    (`admit_probe`), by what the scheduler knows of the worker at `now`: its
    cordon, phase, capacity (after the memory_schedulable_percent cut) and
    capabilities. A worker that is not live is not known. Empty: it may."""
    var known = Optional[ProbeHost]()
    var at = workers.index_of(pin)
    if at >= 0:
        ref w = workers.value_ref(at)
        if w.alive(now):
            known = Optional[ProbeHost](
                ProbeHost(
                    cordon=cordons.get(pin),
                    phase=w.phase.copy(),
                    capacity=w.capacity.copy(),
                    caps=w.caps.copy(),
                )
            )
    return admit_probe(pin, known^, request)


def vm_within_flat_memory(adm: Admission, worker: Worker, attempt: Attempt) -> Bool:
    """Whether a VM of `attempt` passes the flat-memory guard on `worker`: its
    booked memory is its flat cost, summed with the flat costs of the leases
    there and the other VMs' bookings."""
    return not worker.load_state.flat_memory_refusal(
        attempt.cost, worker.capacity, adm.cfg
    )


def admitted(
    mut adm: Admission,
    workers: OrderedMap[WorkerId, Worker],
    candidates: List[WorkerId],
    attempt: Attempt,
    now: FarmTime,
) -> Admitted:
    """The candidates the predicate admits, each with its load and charge, and
    why none was, if none: `Load` if any was refused on CPU or memory,
    `ColdCap` if the cold cap alone refused. Empty when there was no candidate
    to refuse."""
    var passed = List[Passed]()
    var load = False
    var cold = False
    for name in candidates:
        ref w = workers.value_ref(workers.index_of(name))
        var cost = clamped(attempt.cost, w.capacity)
        var left = w.load_state.left(now, w.capacity, adm.cfg)
        var refusal = w.load_state.admits(
            cost,
            profile_on(w, attempt.profile, attempt.request),
            left,
            w.capacity,
            now,
            Bool(attempt.judged_on(name)),
            attempt.memory_judged_on(name),
            adm.cfg,
        )
        if not refusal:
            passed.append(Passed(name.copy(), w.load_charged(left), left, cost))
        else:
            var kind = refusal.value().kind
            if kind == RefusalKind.ColdCap:
                cold = True
            else:
                load = True
            adm.note_refusal(name, refusal.value())
    var why = Optional[Blocked]()
    if len(passed) == 0:
        if load:
            why = Optional[Blocked](Blocked.Load)
        elif cold:
            why = Optional[Blocked](Blocked.ColdCap)
    return Admitted(passed^, why^)


def booked_with(worker: Worker, attempt: Attempt, name: WorkerId) -> Charge:
    """What `worker` would have booked with the lease added, as the pack limit
    reads it: the CPU the caller gave if it judges the request's CPU there, else
    the worker's own sum."""
    var booked = worker.booked_with(attempt.request)
    var judged = attempt.judged_on(name)
    if judged:
        booked.cpu_millis = judged.value()
    return booked


def loads(passed: List[Passed]) -> List[LoadedWorker]:
    """The load of each of `passed` by the previous ranking."""
    var out = List[LoadedWorker]()
    for p in passed:
        out.append(LoadedWorker(worker=p.name.copy(), load=p.load))
    return out^


def scored(
    mut adm: Admission,
    workers: OrderedMap[WorkerId, Worker],
    passed: List[Passed],
    attempt: Attempt,
    now: FarmTime,
) -> Optional[WorkerId]:
    """The worker among `passed`, the workers that passed everything including
    the predicate, that the score chooses. A worker the request would own whole
    (`Worker.exclusive`, decided per worker) keeps the previous rule and is not
    scored: the score ranks the workers that stay shared, so a mixed pool where
    the request fills a small worker but not a large one scores the large ones.
    When every admitted worker would be owned whole, the least loaded is taken.
    Nothing is scored for a single candidate. Only an action reaches here: its
    callers place by load for actions only.

    The score reads each worker's left side and the new lease's charge at every
    slot (minutes `0..=HORIZON` and `H+`), the figures `load_at` and `charge_at`
    give; at slot 0 they are what the predicate admitted the lease with. A lease
    charged flat reads the same at every slot."""
    var shared = List[Int]()
    for i in range(len(passed)):
        ref w = workers.value_ref(workers.index_of(passed[i].name))
        if not w.exclusive(attempt.request):
            shared.append(i)
    if len(shared) == 0:
        return least_loaded(loads(passed))
    if len(shared) == 1:
        return Optional[WorkerId](passed[shared[0]].name.copy())
    var model = SlotLoad(
        LeaseFacts(
            lease=attempt.lease, cold=attempt.cost.cold, retry=attempt.cost.retry
        )
    )
    var names = List[WorkerId]()
    for k in shared:
        ref p = passed[k]
        ref w = workers.value_ref(workers.index_of(p.name))
        var facts = HostFacts(
            cpu_capacity_millis=0,
            memory_capacity_bytes=0,
            fit_minutes=attempt.fit_minutes,
            fallback=p.left.fallback,
            measured_above_predicted=w.load_state.measured_above_covered(),
            same_key_millis=w.load_state.same_key_millis(attempt.cost.key_hash),
            new_key_millis=0,
            uncovered_leases=w.load_state.uncovered_leases(),
            booked_with_lease=booked_with(w, attempt, p.name),
        )
        # The figures the predicate charges at every slot; slot 0 is what it
        # admitted the lease with (`p.left`, `p.cost`).
        var left = List[Charge]()
        var new = List[Charge]()
        # What the worker is charged now, read once for every slot, and the new
        # lease as `charge_on` charges it on the worker.
        var charged_now = w.load_state.left(now, w.capacity, adm.cfg)
        var clamp = clamped(attempt.cost, w.capacity)
        var flat = profile_on(w, attempt.profile, attempt.request)
        for slot in range(SLOTS):
            left.append(w.load_state.left_at_of(charged_now, slot, adm.cfg))
            new.append(new_charge(clamp, flat, p.left, w.capacity, slot))
        model.insert(
            p.name,
            SlotHost.of(w.capacity, left, new, p.cost.cpu_millis, facts),
        )
        names.append(p.name.copy())
    var scorer = scorer_of(adm.cfg)
    var choice = scorer.choose_among(model, names)
    if not choice:
        return Optional[WorkerId]()
    adm.count_scored(scorer.evaluations(), choice.value())
    return Optional[WorkerId](choice.value().worker.copy())


def charged(
    adm: Admission, worker: Worker, attempt: Attempt, now: FarmTime
) -> Charged:
    """The cost `attempt` is charged on `worker`, and what the worker is
    charged before it."""
    var cost = attempt.cost
    if attempt.request.kind == LeaseKind.Action:
        cost = worker.charged_whole(
            attempt.request, clamped(attempt.cost, worker.capacity)
        )
    # A VM is charged what it books; a whole-machine lease is not on the
    # ledger.
    var left = worker.load_state.left(now, worker.capacity, adm.cfg)
    return Charged(cost, left)
