# =============================================================================
# engine_walk.mojo: the walk over the queued jobs.
#
# The port of crates/js-sched-placer/src/engine/jobs.rs (`walk_jobs`, `walk_holding`, `walk_from`).
#
# One walk of the queued jobs, in queue order, over the hosts open to jobs: each
# open host the engine knows by a shape it can describe is heard from now with
# its capacity; the scheduler is told each host's provider rank; the walk's
# sizes, curves and oldest room are begun; each job is sized, offered as a
# walker and shaped; the hosts each walker could run on with room are found (a
# host that could run it but for a provider it names that is down there is said
# to be so); then `js_sched.walk_on` places the jobs, one placement round each,
# with the backfill of `job_walk`. Each placement is held in the engine from
# there on. The order of these steps is the order of the Rust code: it is
# observable (the scheduler's operations are numbered, its logs say the rounds).
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#   - `JobWalk` owns the engine for the walk: it is moved in and moved back.
#   - `walk_from` takes `from_` and `seed` as separate arguments and answers
#     `Waiting` structs; where the Rust walk ends at `Walked`, the walk's parts
#     (`open`, `held`, `waited`) are copied in and out of `Walked[JobWalk]`.
#   - The walk notes of the last walk (`note_walk_end`) are always made.
# =============================================================================

from js_jobs import JobRecord
from js_sched.ceiling import within_ceiling
from js_sched.input import Event
from js_sched.ordered import OrderedMap, set_contains, set_of
from js_sched.queue import Walked, walk_on
from js_sched.scheduler.matches import drop_matches, hold_matches
from js_sched.scheduler.view import capacity as sched_capacity
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .engine import Engine, Node
from .engine_curve import note_oldest, shaped
from .engine_curve_walk import begin_curve_walk, end_curve_walk
from .engine_jobs import Waiting, rank_hosts
from .engine_open_files import open_bounds, sized_job
from .engine_predict import book_provider_down, decided
from .engine_whole import feed
from .job_walk import JobWalk, hold_again, job_end
from .map import host as map_host
from .map import worker
from .room import OpenHost
from .sizes_base import bounds_of, day_of
from .sizes_mean_on import set_bounds
from .walk_end import WalkEnd
from .walker import Decided, Walker, walker as walker_of


def walk_jobs(mut engine: Engine, queued: List[JobRecord], open: OrderedMap[HostId, OpenHost], now: FarmTime) -> Tuple[List[Decided], List[Waiting]]:
    """One walk of `queued`, the queued jobs in queue order, over `open` at `now`: the placements it decides, each held in the engine from here on, and each walked job placed nowhere with whether some open host could run it (`Engine::walk_jobs`)."""
    return walk_holding(engine, queued, open, now, True)


def walk_holding(mut engine: Engine, queued: List[JobRecord], open: OrderedMap[HostId, OpenHost], now: FarmTime, hold: Bool) -> Tuple[List[Decided], List[Waiting]]:
    """`walk_jobs`, with the scheduler's platform matches held over the walk's rounds if `hold` says so (`Engine::walk_holding`)."""
    var walked = walk_from(engine, queued, 0, Optional[WalkEnd[Walker]](), open, now, hold)
    return Tuple[List[Decided], List[Waiting]](walked[0].copy(), walked[1].copy())


def walk_from(mut engine: Engine, queued: List[JobRecord], from_: Int, var seed: Optional[WalkEnd[Walker]], open: OrderedMap[HostId, OpenHost], now: FarmTime, hold: Bool) -> Tuple[List[Decided], List[Waiting], WalkEnd[Walker]]:
    """`walk_holding` of the jobs of `queued` from `from_` on, behind those before it, which a walk that ended at `seed` walked; also answers where this walk ends (`Engine::walk_from`)."""
    var node_hosts = List[HostId]()
    var nodes = List[Node]()
    for i in range(len(open)):
        var shape = engine.hosts.get(open.key_at(i))
        if not shape:
            continue
        try:
            var made = map_host(shape.value())
            nodes.append(Node(made[0].copy(), made[1].copy()))
            node_hosts.append(open.key_at(i))
        except:
            continue
    for i in range(len(nodes)):
        var heard = Event.Capacity(worker(node_hosts[i]), nodes[i].capacity.copy(), nodes[i].caps.copy())
        _ = feed(engine, now, heard^)
    rank_hosts(engine, open)
    # From here to the walk's end no worker's capabilities are written: what the
    # hosts match is held over the rounds.
    if hold:
        hold_matches(engine.sched)
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    var day = day_of(now)
    begin_curve_walk(engine, node_hosts, queued, now)
    note_oldest(engine, queued, open, now)
    var bounds = open_bounds(open)
    var walkers = List[Walker]()
    for j in range(from_, len(queued)):
        var sized = sized_job(engine, queued[j], day, bounds)
        var made = walker_of(sized, now, engine.sizes.log)
        if made:
            walkers.append(shaped(engine, made.take(), queued[j], now))
    # Each host that could run a job but for a provider it names that is down there.
    var down_jobs = List[JobId]()
    var down_hosts = List[HostId]()
    var down_named = List[List[String]]()
    var usable = List[List[HostId]]()
    for w in range(len(walkers)):
        ref walker = walkers[w]
        var served = List[HostId]()
        for i in range(len(nodes)):
            var host = node_hosts[i].copy()
            ref offer = open.value_ref(open.index_of(host))
            var found = sched_capacity(engine.sched, worker(host))
            var covered = not within_ceiling(offer.ceiling, walker.network, walker.host_ports)
            var allowed = (
                (not walker.host_isolation or offer.host_jobs)
                and not set_contains(walker.barred, host)
                and offer.takes_open_files(walker.booked)
            )
            if not found:
                continue
            var runnable = walker.request.runnable_on(nodes[i].caps, found.value())
            if not (runnable and covered and allowed):
                continue
            var named = List[String]()
            for provider in set_of(offer.providers_down):
                if set_contains(walker.providers, provider):
                    named.append(provider.copy())
            if len(named) == 0:
                served.append(host.copy())
            else:
                down_jobs.append(walker.job.copy())
                down_hosts.append(host.copy())
                down_named.append(named^)
        usable.append(served^)
    for k in range(len(down_jobs)):
        book_provider_down(engine, down_jobs[k], down_hosts[k], down_named[k])
    var ends = List[Optional[UInt64]]()
    for w in range(len(walkers)):
        ends.append(job_end(engine, walkers[w], now))
    var start: WalkEnd[Walker]
    if seed:
        start = seed.take()
    else:
        start = WalkEnd[Walker].start(node_hosts, now)
    var began = start.began()
    var behind = start.behind(walkers^, usable^, ends^)
    var walked = Walked[JobWalk](List[HostId]())
    walked.open = behind.open.copy()
    walked.held = behind.held.copy()
    walked.waited = behind.waited.copy()
    hold_again(engine, walked, behind.holders)
    var ahead = len(walked.waited)
    var order = List[Int]()
    for i in range(ahead, len(behind.walkers)):
        order.append(i)
    var walk = JobWalk(engine^, behind.walkers.copy(), behind.usable.copy(), behind.ends.copy(), behind.holders.copy(), now)
    var placed = walk_on[JobWalk](order, walked, walk)
    var left_walkers = List[Walker]()
    var left_usable = List[List[HostId]]()
    var left_ends = List[Optional[UInt64]]()
    var left_holders = OrderedMap[HostId, Walker]()
    engine = walk^.finish(left_walkers, left_usable, left_ends, left_holders)
    var holder_jobs = OrderedMap[HostId, JobId]()
    for i in range(len(left_holders)):
        holder_jobs.insert(left_holders.key_at(i), left_holders.value_at(i).job.copy())
    engine.walk_notes.note_walk_end(walked.held, holder_jobs)
    drop_matches(engine.sched)
    end_curve_walk(engine)
    var end = WalkEnd[Walker].of(began, walked.open, walked.held, walked.waited, left_walkers, left_ends, left_holders)
    var placements = List[Decided]()
    var waiting = List[Waiting]()
    for i in range(ahead, len(left_walkers)):
        var host = placed[i - ahead].copy()
        if host:
            placements.append(decided(engine, left_walkers[i].copy(), host.take()))
        else:
            waiting.append(Waiting(left_walkers[i].job.copy(), len(left_usable[i]) > 0))
    return Tuple[List[Decided], List[Waiting], WalkEnd[Walker]](placements^, waiting^, end^)
