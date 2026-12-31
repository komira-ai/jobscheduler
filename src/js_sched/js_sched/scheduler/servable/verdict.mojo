# =============================================================================
# verdict.mojo: whether any live worker could run a request, and if none could,
# why.
#
# The port of the parts of crates/js-sched/src/servable.rs that judge a request
# against the workers: `Servable::verdict`, `cordoned_could` and
# `uncordoned_verdict`.
#
# Differences from the Rust code:
# - The functions are free functions taking the `Servable` first (`cordoned_could`
#   builds its own, as Rust does).
# - The workers `Verdict.Cordoned` names are `HeldWorker`s (a worker with its
#   phase).
# - The closest worker of a platform mismatch is the first by name among those
#   lacking the fewest requirements, as `Iterator::min_by_key` finds it.
# =============================================================================

from js_sched.cordon import Cordons
from js_sched.input import Request, serves
from js_sched.ordered import OrderedMap
from js_sched.scheduler.servable.servable import Servable, Verdict
from js_sched.scheduler.worker import Worker
from js_sched.unservable import HeldWorker, Unservable
from js_types.sched import FarmTime, WorkerId


def verdict(
    mut servable: Servable, workers: OrderedMap[WorkerId, Worker], request: Request
) -> Verdict:
    """Whether any live worker could run `request` once its bookings end, and if
    none could, why. When only cordoned workers could, that is the verdict; the
    cordoned workers are looked at only then."""
    var first = uncordoned_verdict(servable, workers, request)
    if first.is_servable():
        return first^
    var demand = request.demand()
    var could = List[HeldWorker]()
    for name in servable.cordoned:
        ref w = workers.value_ref(workers.index_of(name))
        if (
            serves(w.caps, request.kind)
            and request.needs.matches(w.caps)
            and w.capacity.fits(demand)
        ):
            could.append(HeldWorker(name.copy(), w.phase.copy()))
    if len(could) == 0:
        return first^
    return Verdict.Cordoned(Unservable.Cordoned(could^))


def cordoned_could(
    workers: OrderedMap[WorkerId, Worker],
    cordons: Cordons,
    now: FarmTime,
    request: Request,
) -> List[WorkerId]:
    """The cordoned or not serving live workers that could run `request` (serve
    its kind, satisfy its platform, fit its size): the ones `Verdict.Cordoned`
    names. Empty when none could."""
    var servable = Servable(workers, cordons, now)
    var demand = request.demand()
    var out = List[WorkerId]()
    for name in servable.cordoned:
        ref w = workers.value_ref(workers.index_of(name))
        if (
            serves(w.caps, request.kind)
            and request.needs.matches(w.caps)
            and w.capacity.fits(demand)
        ):
            out.append(name.copy())
    return out^


def uncordoned_verdict(
    mut servable: Servable, workers: OrderedMap[WorkerId, Worker], request: Request
) -> Verdict:
    """`verdict` over the workers placement may use."""
    if len(servable.live) == 0:
        if len(servable.cordoned) == 0:
            return Verdict.Unservable(Unservable.NoWorker())
        var all_serving = True
        for name in servable.cordoned:
            if not workers.value_ref(workers.index_of(name)).phase.is_serving():
                all_serving = False
                break
        if all_serving:
            return Verdict.Unservable(Unservable.EveryWorkerCordoned())
        return Verdict.Unservable(Unservable.EveryWorkerHeldBack())
    var kind = request.kind
    var serving = 0
    for name in servable.live:
        if serves(workers.value_ref(workers.index_of(name)).caps, kind):
            serving += 1
    if serving == 0:
        return Verdict.Unservable(Unservable.NoDriver(len(servable.live), kind))
    var at = servable.matching(workers, request)
    var matching = servable.memo.listed(at)
    if len(matching) == 0:
        var closest = Optional[WorkerId]()
        var fewest = 0
        var lacks = List[String]()
        for name in servable.live:
            ref caps = workers.value_ref(workers.index_of(name)).caps
            if not serves(caps, kind):
                continue
            var unmet = request.needs.unmet(caps)
            if not closest or len(unmet) < fewest:
                closest = Optional[WorkerId](name.copy())
                fewest = len(unmet)
                lacks = List[String]()
                for u in unmet:
                    lacks.append(String(u))
        return Verdict.Unservable(
            Unservable.PlatformMismatch(
                serving,
                serving != len(servable.live),
                kind,
                closest.take(),
                lacks^,
            )
        )
    var demand = request.demand()
    for i in matching:
        if workers.value_ref(workers.index_of(servable.live[i])).capacity.fits(demand):
            return Verdict.Servable()
    return Verdict.Unservable(
        Unservable.TooLarge(len(matching), request.resources.copy())
    )
