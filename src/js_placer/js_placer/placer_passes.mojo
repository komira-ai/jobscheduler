# =============================================================================
# placer_passes.mojo: the passes of the placer over the queued jobs: one pass over the job tables, the pass that runs only when something it depends on changed, the whole-host writes, and what a commit tells.
#
# The port of crates/js-sched-placer/src/jobs.rs (`place_jobs`, `place_jobs_with`, `place_queued`, `write_step`, `told`, `open_to_jobs`, and the test-support `booked_on`, `outcomes_noted`, `job_rounds`, `waiting` of `impl SchedPlacer`) and of the pass half of jobs_seen.rs (`place_jobs_if_changed`, `taken`, `pass_seen`).
#
# A pass reads the job tables as they stand (`taken`), brings the engine's bookings to the live allocations (`sync_jobs`), queues the jobs that need the whole host and writes what the engine decides for them, walks the queue (`walk_from`), commits each placement with `JobStore.place_claimed`, and records why each job that waits waits (`Noted`). A write that fails is logged, counted and let go: a placement whose commit fails leaves its job queued for the next pass.
#
# Differences from Rust:
#
#   - Free functions that take the placer first. The sinks are generic parameters (`T: JobStarts`, `M: PassMetrics`), each a shared handle, where Rust has trait objects. `place_jobs` takes the open hosts and no `JobHosts`.
#   - The pass's lock and the engine's are guards (`PassGuard`, `EngineGuard`) released where Rust's drop; the engine is read as `guard.cell[].engine`.
#   - `sync_jobs` takes the jobs of the allocations the engine does not hold that run in a VM as a list, read from the store before the call (see `engine_jobs`).
#   - The warnings Rust's `tracing` says are said to the engine's `PlaceLog`, targets `js_placer::jobs`.
#   - `Placement.prepare_timeout_ns` is the pool's `prepare_timeout_ms` in nanoseconds.
#   - `booked_on` is the placer's `booked_on` of the tests, named `placer_booked_on`, since `room.booked_on` has the name.
#   - `open_to_jobs` is in this module; the hosts a cordon of the store holds are left out of the walk's hosts as Rust does, judged against the pass's own time.
# =============================================================================

from clock import Clock
from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, IdSource, Isolation, JobRecord, JobStore, JobStoreError, Placement
from js_jobs._ordered import OrderedSet
from js_registry import HostView
from js_sched.ordered import OrderedMap, set_contains, set_of
from js_sched.queue_status import Outcome
from js_sched.scheduler.view import booked as sched_booked
from js_sched.scheduler.view import queued_len
from js_sizing import JobCurve
from js_state import Store
from js_types import HostId, HostState, JobId, Timestamp
from js_types.sched import FarmTime
from js_types.sched import Resources as SchedResources
from js_types.sched import WorkerId
from js_whole import WholeNodeConfig
from js_wire import Phase

from .engine import Engine
from .engine_jobs import job_failed, rank_hosts, still_held, sync_jobs
from .engine_curve import take_oldest_room, watch_oldest
from .engine_predict import take_refused
from .engine_walk import walk_from
from .engine_whole_jobs import whole_job_failed, whole_job_placed, whole_jobs
from .log import LogField, LogLevel
from .map import worker
from .oldest import read as oldest_read
from .pass_sinks import JobHosts, JobStarts, PassMetrics
from .placer import SchedPlacer
from .placer_seen import seen_now, tables_of
from .placer_sizes import commit_capacity_of, learn_freed, log_sized, read_live_curves, sized_from_of, write_sizes
from .jobs_retry import placeable
from .room import OpenHost, Pictured, Room, booked_on
from .seen import Noted, Seen, Tables, Watched
from .sizes_budget_on import release_profiles, retain_in_use
from .walk_end import Resume, WalkEnd
from .walk_notes import LastWalk
from .walker import Walker
from .whole_jobs import WholeJobStep, WholeJobs

# The target of the lines this module says.
comptime TARGET: String = "js_placer::jobs"


def _say[C: Clock & Copyable](placer: SchedPlacer[C], message: String, var fields: List[LogField]):
    """Says a warning to the engine's log."""
    var `guard` = placer.engine()
    var log = `guard`.cell[].engine.sizes.log.copy()
    `guard`.release()
    log.say(LogLevel.Warn, TARGET, message, fields)


def place_jobs[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], open: OrderedMap[HostId, OpenHost], starts: T, metrics: M
) raises JobStoreError -> List[JobId]:
    """One pass over the queued jobs of `jobs`, on `open`, the hosts that may take a job now: `place_jobs_with` for a pool with no whole-node settings and no host that said hello, so no job that needs the whole host is placed (`SchedPlacer::place_jobs`)."""
    var hosts = JobHosts(open.copy(), List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    return place_jobs_with(placer, jobs, hosts, starts, metrics)


def place_jobs_with[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], hosts: JobHosts, starts: T, metrics: M
) raises JobStoreError -> List[JobId]:
    """One pass over the queued jobs of `jobs`, on `hosts`, handing each committed placement to `starts`: the jobs it placed, in queue order, those that need the whole host first. A write that fails is logged and let go, and a placement whose commit fails leaves its job queued for the next pass. The tables are taken again only when the job store wrote since the last pass read them, and then brought up to date from the store's feed; what the pass found is kept for the next `place_jobs_if_changed` (`SchedPlacer::place_jobs_with`). Raises the error of a failed read of the tables: nothing is placed."""
    var `guard` = placer.pass_lock()
    var read = taken(placer, jobs, hosts, metrics)
    var out = pass_seen(placer, jobs, hosts, starts, metrics, read[0].copy(), read[1].copy(), Optional[Resume[Walker]]())
    `guard`.release()
    return out^


def place_jobs_if_changed[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], hosts: JobHosts, starts: T, metrics: M
) raises JobStoreError -> Optional[List[JobId]]:
    """`place_jobs_with`, unless nothing the pass depends on changed since the last pass that ran: then nothing is placed, and the answer is none. When the only changes were jobs newly queued, the pass walks those alone, from where the last pass's walk ended, when it can (`SchedPlacer::place_jobs_if_changed`)."""
    var `guard` = placer.pass_lock()
    var read = taken(placer, jobs, hosts, metrics)
    ref cell = placer.cell[]
    cell.leaf.lock()
    var told_ = len(cell.outcomes) > 0
    var last = cell.seen.copy()
    cell.leaf.unlock()
    if not told_ and last and last.value() == read[1]:
        placer.count_skipped()
        `guard`.release()
        return Optional[List[JobId]]()
    # Only jobs newly queued since the last pass: its walk goes on behind them.
    var added = not told_ and last and last.value().but_added(read[1])
    cell.leaf.lock()
    var kept = cell.resume.take() if cell.resume else Optional[Resume[Walker]]()
    cell.resume = Optional[Resume[Walker]]()
    cell.leaf.unlock()
    var resume = Optional[Resume[Walker]]()
    if added:
        resume = kept^
    var out = pass_seen(placer, jobs, hosts, starts, metrics, read[0].copy(), read[1].copy(), resume^)
    `guard`.release()
    return Optional[List[JobId]](out^)


def taken[C: Clock & Copyable, S: Store, I: IdSource, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], hosts: JobHosts, metrics: M
) raises JobStoreError -> Tuple[Tables, Seen]:
    """The job tables brought up to date, and what a pass on `hosts` would depend on as it stands now. A failed read forgets what the last pass found, so the next pass after a heartbeat runs (`taken`)."""
    var read: Tuple[Tables, UInt64]
    try:
        read = tables_of(placer, jobs, metrics)
    except error:
        ref cell = placer.cell[]
        cell.leaf.lock()
        cell.seen = Optional[Seen]()
        cell.leaf.unlock()
        raise error.copy()
    var now = seen_now(placer, read[1], hosts)
    return Tuple[Tables, Seen](read[0].copy(), now^)


def pass_seen[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], hosts: JobHosts, starts: T, metrics: M, tables: Tables, now: Seen, var resume: Optional[Resume[Walker]]
) raises JobStoreError -> List[JobId]:
    """One pass over `tables`, under the pass's lock, that began when it found `now`, walking from `resume` when it is given and still holds: what it found is kept for the next `place_jobs_if_changed` when the pass failed no write, and forgotten otherwise, so the next pass runs; where its walk ended is kept with it when it placed nothing. The sizes it changed are then written to the store (`pass_seen`)."""
    ref cell = placer.cell[]
    cell.leaf.lock()
    cell.seen = Optional[Seen]()
    cell.resume = Optional[Resume[Walker]]()
    cell.leaf.unlock()
    var watched = Watched[M](metrics.copy())
    var done = place_queued(placer, jobs, hosts, starts, watched, tables, resume^)
    # The class profiles idle past the history retention are released before the
    # write, so it deletes their rows.
    var at = placer.now()
    var `guard` = placer.engine()
    release_profiles(`guard`.cell[].engine.sizes, at)
    `guard`.release()
    # What the pass taught and placed is kept for the next server.
    write_sizes(placer, jobs)
    if not watched.failed():
        cell.leaf.lock()
        cell.seen = Optional[Seen](now.copy())
        cell.resume = done[1].copy()
        cell.leaf.unlock()
    return done[0].copy()


def place_queued[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], hosts: JobHosts, starts: T, metrics: M, tables: Tables, var resume: Optional[Resume[Walker]]
) -> Tuple[List[JobId], Optional[Resume[Walker]]]:
    """The steps of a pass on `tables`, the job tables it took, under the pass's lock; the jobs it placed. With `resume`, where the walk of the last pass ended, and when the jobs it walked are still the first of the queue, on the same hosts, and every job behind them books a shape, only those behind them are walked, from there, and the whole-host jobs are left as they are. Also answers where this pass's walk ended, when it placed nothing (`SchedPlacer::place_queued`)."""
    # A host whose cordon the job store holds takes no new job, whichever server placed the
    # cordon. Each cordon lapses by the clock, so it is judged at this pass.
    var at = placer.timestamp()
    var open = OrderedMap[HostId, OpenHost]()
    for i in range(len(hosts.open)):
        var host = hosts.open.key_at(i)
        var end = tables.cordons.get(host)
        if end and end.value() > at:
            continue
        open.insert(host^, hosts.open.value_at(i))
    var pass_hosts = JobHosts(open.copy(), hosts.hello.copy(), hosts.tainted.copy(), hosts.whole.copy())
    var read = oldest_read(jobs, tables.queued)
    # The classes of every job queued or live are in use, whether this pass walks
    # it or not, before the jobs freed teach their classes.
    var `guard` = placer.engine()
    retain_in_use(`guard`.cell[].engine.sizes, tables.queued, tables.live)
    `guard`.release()
    learn_freed(placer, jobs, tables.live)
    var now = placer.now()
    var ready = placeable(tables.queued, tables.live, open, now).jobs.copy()
    var behind = 0
    var seed = Optional[WalkEnd[Walker]]()
    if resume:
        var matched = resume.value().matching(open, now, ready)
        if matched:
            behind = matched.value().ahead
            seed = Optional[WalkEnd[Walker]](matched.value().end.copy())
    var resumed = Optional[List[JobId]]()
    if seed:
        var ids = List[JobId]()
        for i in range(behind, len(ready)):
            ids.append(ready[i].id.copy())
        resumed = Optional[List[JobId]](set_of(ids))
    if resumed:
        metrics.jobs_examined(len(resumed.value()))
    else:
        metrics.jobs_examined(len(tables.queued))
    # The whole-host engine holds a job to the capabilities it records, but not to
    # the hosts that run host jobs or to a host's port ceiling, so a whole-host job
    # with host isolation or host ports stays queued rather than drain a host it
    # could not start on.
    var whole = List[JobRecord]()
    for job in ready:
        var needs_whole = job.spec.needs.is_whole_host()
        var contained = job.spec.constraints.isolation != Isolation.Host
        if needs_whole and contained and len(job.spec.host_ports) == 0:
            whole.append(job.copy())
    var input = WholeJobs(whole.copy(), tables.marks.copy(), hosts.hello.copy(), open.keys(), hosts.tainted.copy(), hosts.whole.copy(), read.now.copy())
    var steps = List[WholeJobStep]()
    `guard` = placer.engine()
    # The job of an allocation the engine does not hold is read from the store,
    # once, after a restart; a read that fails takes it up as an action, which
    # books no VM slot, and the host's agent still refuses a VM it has no slot for.
    sync_jobs(`guard`.cell[].engine, tables.live, _vm_jobs(`guard`.cell[].engine, jobs, tables.live))
    rank_hosts(`guard`.cell[].engine, open)
    `guard`.cell[].engine.set_room(Room.of(open, tables.live))
    if not resumed:
        steps = whole_jobs(`guard`.cell[].engine, input, now)
    `guard`.release()
    read_live_curves(placer, jobs, tables.live)
    var noted = Noted()
    for job in tables.queued:
        noted.codes.insert(job.id.copy(), job.queue.code())
    noted.outcomes = placer.take_outcomes()
    var emptying = OrderedMap[JobId, HostId]()
    for mark in tables.marks:
        emptying.insert(mark.job.copy(), mark.host.copy())
    var placed = List[JobId]()
    for step in steps:
        if step.is_mark():
            emptying.insert(step.mark.value().job.copy(), step.mark.value().host.copy())
        elif step.is_unmark():
            _ = emptying.remove(step.job.value())
        try:
            var job = write_step(placer, jobs, step, pass_hosts, starts, metrics, noted)
            if job:
                placed.append(job.take())
        except error:
            var fields = List[LogField]()
            fields.append(LogField("step", String(step)))
            fields.append(LogField("error", String(error)))
            _say(placer, "a write for a whole-host job was not committed; the job stays queued", fields^)
            metrics.store_write_failed()
    `guard` = placer.engine()
    watch_oldest(`guard`.cell[].engine, read.oldest.value().job() if read.oldest else Optional[JobId]())
    var walked = walk_from(`guard`.cell[].engine, ready, behind, seed^, open, now, True)
    var curved = take_oldest_room(`guard`.cell[].engine)
    `guard`.release()
    if read.oldest:
        metrics.oldest_queued(read.oldest.value().told(open, tables.live, curved))
    var next = Optional[Resume[Walker]]()
    if len(walked[0]) == 0:
        next = Optional[Resume[Walker]](Resume[Walker](ready, open, walked[2].copy()))
    `guard` = placer.engine()
    var refused = take_refused(`guard`.cell[].engine)
    refused.announce(`guard`.cell[].engine.sizes.log, metrics)
    `guard`.release()
    var pictured = Pictured.of(tables.live)
    var sized = sized_from_of(placer, ready, walked[0], now)
    for entry in sized:
        var placement = entry.placement.copy()
        placement.queue = noted.placed(entry.job, entry.host)
        var seen_set = OrderedSet[AllocationId]()
        for allocation in pictured.on(entry.host):
            _ = seen_set.insert(allocation)
        placement.seen = Optional[OrderedSet[AllocationId]](seen_set^)
        var capacity = commit_capacity_of(placer, pass_hosts, entry.host)
        var booked = booked_on(open, entry.host, entry.booked)
        try:
            var committed = jobs.place_claimed(entry.job, entry.host, booked, placement, capacity)
            pictured.add(committed[1])
            log_sized(placer, committed[0], entry.host, now)
            told(committed[0], entry.host, starts, metrics)
            placed.append(entry.job.copy())
        except error:
            `guard` = placer.engine()
            job_failed(`guard`.cell[].engine, entry.job)
            `guard`.release()
            noted.unwritten(entry.job)
            var fields = List[LogField]()
            fields.append(LogField("job", String(entry.job.as_str())))
            fields.append(LogField("host", String(entry.host.as_str())))
            fields.append(LogField("error", String(error)))
            _say(placer, "a queued job's placement was not committed; it stays queued", fields^)
            # A store with a newer writer commits nothing more: the pass ends here
            # and answers the error, for the caller to trip the fence on.
            metrics.store_write_failed()
    var waits = OrderedMap[JobId, Outcome]()
    for entry in walked[1]:
        waits.insert(entry.job.copy(), Outcome.Waiting(entry.capable))
    for job in whole:
        waits.insert(job.id.copy(), Outcome.WholeHost(emptying.get(job.id)))
    var committed_ids = set_of(placed)
    for job in tables.queued:
        if resumed and not set_contains(resumed.value(), job.id):
            continue
        if set_contains(committed_ids, job.id):
            continue
        var notes = noted.waiting(job.id, waits.remove(job.id))
        if not job.queue.changed_by(notes):
            continue
        try:
            var written = jobs.note_queue(job.id, notes)
            # None: the job was no longer queued, or the row read changed nothing.
            if written:
                metrics.queue_status_written()
        except error:
            var fields = List[LogField]()
            fields.append(LogField("job", String(job.id.as_str())))
            fields.append(LogField("error", String(error)))
            _say(placer, "a queued job's queue status was not written; the next pass writes it", fields^)
            noted.unwritten(job.id)
            var back = OrderedMap[JobId, List[Outcome]]()
            var entry = noted.outcomes.remove(job.id)
            if entry:
                back.insert(job.id.copy(), entry.take())
            placer.restore_outcomes(back^)
            metrics.store_write_failed()
    return Tuple[List[JobId], Optional[Resume[Walker]]](placed^, next^)


def _vm_jobs[S: Store, I: IdSource](engine: Engine, mut jobs: JobStore[S, I], live: List[AllocationRecord]) -> List[JobId]:
    """The jobs of the allocations of `live` that `sync_jobs` takes up, because the engine does not hold them or no longer books them where it holds them, which run in a VM: read from the store, once each (a read that fails reads as no VM)."""
    var out = List[JobId]()
    for allocation in live:
        var hold = engine.jobs.get(allocation.job)
        if hold and hold.value().host == allocation.host and still_held(engine, hold.value()):
            continue
        try:
            var record = jobs.get_job(allocation.job)
            if record and record.value().spec.vm:
                out.append(allocation.job.copy())
        except:
            pass
    return set_of(out)


def write_step[C: Clock & Copyable, S: Store, I: IdSource, T: JobStarts, M: PassMetrics](
    placer: SchedPlacer[C], mut jobs: JobStore[S, I], step: WholeJobStep, hosts: JobHosts, starts: T, metrics: M, mut noted: Noted
) raises JobStoreError -> Optional[JobId]:
    """Writes `step`, one decision of the engine for a whole-host job: the job a commit placed, after the engine holds its allocation and `metrics` and `starts` are told. A commit that fails puts the job's grant back in the engine (`write_step`)."""
    if step.is_mark():
        _ = jobs.put_mark(step.mark.value().copy())
        return Optional[JobId]()
    if step.is_unmark():
        _ = jobs.delete_mark(step.job.value())
        return Optional[JobId]()
    if step.is_wait_for_hello():
        _ = jobs.wait_for_hello(step.job.value(), step.host.value(), step.by.value())
        return Optional[JobId]()
    var job = step.job.value().copy()
    var host = step.host.value().copy()
    var placement = Placement()
    if hosts.whole:
        var ms = hosts.whole.value().prepare_timeout_ms
        placement.prepare_timeout_ns = Optional[UInt64](UInt64.MAX if ms > UInt64.MAX // 1_000_000 else ms * 1_000_000)
    placement.queue = noted.placed(job, host)
    var capacity = Optional[Capacity]()
    var offer = hosts.open.get(host)
    if offer:
        capacity = offer.value().capacity.copy()
    var committed: Tuple[JobRecord, AllocationRecord]
    try:
        committed = jobs.place_claimed(job, host, Booked.whole_host(), placement, capacity)
    except error:
        var `guard` = placer.engine()
        whole_job_failed(`guard`.cell[].engine, job)
        `guard`.release()
        noted.unwritten(job)
        raise error.copy()
    var `guard` = placer.engine()
    whole_job_placed(`guard`.cell[].engine, job, host, committed[1].host_ports.copy())
    `guard`.cell[].engine.room.add(host, Booked.whole_host())
    `guard`.release()
    told(committed[0], host, starts, metrics)
    return Optional[JobId](job^)


def told[T: JobStarts, M: PassMetrics](record: JobRecord, host: HostId, starts: T, metrics: M):
    """Tells `metrics` and `starts` of the placement of the job `record` shows on `host`, which the store committed: its start, and for a job that runs on the host itself the host's taint (`told`)."""
    var at = record.submitted_at
    if record.placed_at:
        at = record.placed_at.value()
    metrics.job_placed_as(at.since(record.submitted_at), record.class_)
    starts.placed(record.id, host)
    if record.spec.constraints.isolation == Isolation.Host:
        starts.tainted(host, record.id)


def open_to_jobs(view: HostView, now: Timestamp) -> Bool:
    """Whether the host `view` may take a job at `now`: the registry hears it, it serves, it is not tainted, not set aside (for a whole-node request, or to be scaled away), not still clearing its last lease and not cordoned (`open_to_jobs`)."""
    var cordoned = view.cordon_until and view.cordon_until.value() > now
    return (
        view.state == HostState.Live
        and view.phase == Phase.Serving
        and not view.taint
        and not view.mark
        and not view.releasing
        and not cordoned
    )


def placer_booked_on[C: Clock & Copyable](placer: SchedPlacer[C], host: String) -> Optional[SchedResources]:
    """What the engine's scheduler books on `host`: its leases and job allocations (`SchedPlacer::booked_on`)."""
    var `guard` = placer.engine()
    var out = sched_booked(`guard`.cell[].engine.sched, WorkerId.new(host))
    `guard`.release()
    return out^


def outcomes_noted[C: Clock & Copyable](placer: SchedPlacer[C]) -> OrderedMap[JobId, List[Outcome]]:
    """What pass 2 told of each job that the next pass has still to take, left as it is (`SchedPlacer::outcomes_noted`)."""
    var taken_ = placer.take_outcomes()
    placer.restore_outcomes(taken_.copy())
    return taken_^


def job_rounds[C: Clock & Copyable](placer: SchedPlacer[C]) -> UInt64:
    """How many placement rounds the walks over the queued jobs have run in the engine built last: a job with no host left to try runs none (`SchedPlacer::job_rounds`)."""
    var `guard` = placer.engine()
    var out = `guard`.cell[].engine.job_rounds
    `guard`.release()
    return out


def waiting[C: Clock & Copyable](placer: SchedPlacer[C]) -> Int:
    """How many operations wait in the engine's scheduler: a job a pass did not place leaves none behind, so none holds or marks a host (`SchedPlacer::waiting`)."""
    var `guard` = placer.engine()
    var out = queued_len(`guard`.cell[].engine.sched)
    `guard`.release()
    return out


def last_walk[C: Clock & Copyable](placer: SchedPlacer[C]) -> LastWalk:
    """What the last walk of the queued jobs held and backfilled (`SchedPlacer::last_walk`)."""
    var `guard` = placer.engine()
    var out = `guard`.cell[].engine.walk_notes.last_walk()
    `guard`.release()
    return out^


def memory_terms[C: Clock & Copyable](placer: SchedPlacer[C], host: HostId) -> Optional[List[Tuple[JobId, JobCurve]]]:
    """Each job of `host`'s memory sum as the last walk ended, in the sum's order (its live jobs, then the walk's placements), with what the sum charges it from the walk on: its term's curve, the readings' correction left out. None when the last walk had no memory sum of `host` (`SchedPlacer::memory_terms`)."""
    var `guard` = placer.engine()
    var out = Optional[List[Tuple[JobId, JobCurve]]]()
    var at = `guard`.cell[].engine.remaining.charges.index_of(host)
    if at >= 0:
        ref charge = `guard`.cell[].engine.remaining.charges.value_ref(at)
        var ids = charge.job_ids()
        var curves = charge.curves()
        var terms = List[Tuple[JobId, JobCurve]]()
        for i in range(len(ids)):
            terms.append((ids[i].copy(), curves[i].copy()))
        out = Optional[List[Tuple[JobId, JobCurve]]](terms^)
    `guard`.release()
    return out^
