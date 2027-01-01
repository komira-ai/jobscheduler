# =============================================================================
# placer_sizes.mojo: the sizing of the queued jobs a pass decided, and the curve the live allocations are read into.
#
# The port of crates/js-sched-placer/src/place.rs (`sized_from_of`), curve_room.rs (`impl SchedPlacer`: `read_live_curves`, `commit_capacity_of`), the `impl SchedPlacer` blocks of sizes.rs (`log_sized`, `learn_freed`), sizes_stored.rs (`load_sizes`, `write_sizes`) and sizes_teach.rs (`begin_teaching`, `teach`, `learn_ended`), and of the `impl SchedPlacer` of last_walk.rs (`last_walk`, `memory_terms`, in placer_passes.mojo).
#
# The placer's calls take the engine's lock a step at a time, as Rust's do: the
# reads and writes of the job store in `learn_freed`, `write_sizes` and
# `read_live_curves` are made with the engine let go, so the registry's calls are
# told at once meanwhile. The calls of a server's start (`load_sizes`,
# `begin_teaching`, `teach`, `learn_ended`) hold the engine while they run: nothing
# else reads it before the server listens.
#
# Differences from Rust:
#
#   - Free functions that take the placer first.
#   - `begin_teaching`, `teach` and `learn_ended` pass the placer's farm time to
#     the `JobSizes` functions of sizes_teach_on.mojo, which take it as an
#     argument where Rust reads `SchedPlacer::now()`.
#   - A freed job's CPU time (`ResourceUsage.cpu_time_ns`) is handed on in whole
#     microseconds.
#   - `read_live_curves` says the warning of a live job that was not read to the
#     log of the engine's sizes (`PlaceLog`), where Rust's `tracing` has a global
#     subscriber; its target is `js_placer::curve_room`.
# =============================================================================

from clock import Clock
from js_jobs import AllocationRecord, Capacity, IdSource, JobRecord, JobStore, JobStoreError, SizedFrom, StoredHead
from js_jobs.store.sizes import SizesOutcome
from js_sched.ordered import OrderedMap, set_contains, set_of
from js_state import Store
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .engine_curve import commit_capacity, read_live_curve, sync_live_curves
from .engine_jobs import job_cpu_used
from .engine_memory_shadow import placed_memory
from .engine_open_files import learn_open_files
from .log import LogField, LogLevel, quoted
from .pass_sinks import JobHosts
from .placer import SchedPlacer
from .sizes_base import class_name, day_of
from .sizes_observe_on import freed, freed_run
from .sizes_on import sized_from
from .sizes_stored import LoadedSizes, Rows
from .sizes_stored_on import (
    heard,
    load_sizes as sizes_load,
    read_rows,
    take_write,
    unwritten,
    written,
)
from .sizes_teach import Teaching
from .sizes_teach_on import (
    begin_teaching as sizes_begin_teaching,
    learn_ended as sizes_learn_ended,
    teach as sizes_teach,
)
from .walker import Decided

# The target of the line `read_live_curves` logs.
comptime TARGET: String = "js_placer::curve_room"


def sized_from_of[C: Clock & Copyable](placer: SchedPlacer[C], queued: List[JobRecord], decided: List[Decided], now: FarmTime) -> List[Decided]:
    """The placements `decided` with what sized each job written into its commit (`sized_from_of`): which history sized the job, read from its record in `queued` (what the walk that decided it sized it from) as that walk saw the history on the day of `now`; none for a job that named both its CPU and its memory."""
    var ids = List[JobId]()
    for entry in decided:
        ids.append(entry.job.copy())
    ids = set_of(ids)
    var day = day_of(now)
    var `guard` = placer.engine()
    var sized = OrderedMap[JobId, SizedFrom]()
    for record in queued:
        if not set_contains(ids, record.id):
            continue
        var from_ = sized_from(`guard`.cell[].engine.sizes, record, day)
        if from_:
            sized.insert(record.id.copy(), from_.value())
    `guard`.release()
    var out = List[Decided]()
    for entry in decided:
        var placement = entry.placement.copy()
        placement.sized_from = sized.get(entry.job)
        out.append(Decided(entry.job.copy(), entry.host.copy(), entry.booked.copy(), placement^))
    return out^


def read_live_curves[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I], live: List[AllocationRecord]):
    """Reads from `jobs` the class, the start and the end of each live job of `live` the engine has to read, under the curve mode: a read that fails is logged, and the job is charged as the last read left it, its flat number before the first (`read_live_curves`)."""
    var `guard` = placer.engine()
    var unread = sync_live_curves(`guard`.cell[].engine, live)
    var log = `guard`.cell[].engine.sizes.log.copy()
    `guard`.release()
    for id in unread:
        var found = Optional[JobRecord]()
        try:
            found = jobs.get_job(id)
        except error:
            var fields = List[LogField]()
            fields.append(LogField("job", String(id.as_str())))
            fields.append(LogField("error", String(error)))
            log.say(LogLevel.Warn, TARGET, "a live job was not read; it is charged its flat number", fields)
            continue
        if found:
            var held = placer.engine()
            read_live_curve(held.cell[].engine, found.value())
            held.release()


def commit_capacity_of[C: Clock & Copyable](placer: SchedPlacer[C], hosts: JobHosts, host: HostId) -> Optional[Capacity]:
    """The capacity the store holds a placement on `host` to: that of the host's offer in `hosts`, its CPU lifted when the host books by curve (`commit_capacity_of`)."""
    var offer = hosts.open.get(host)
    var capacity = Optional[Capacity]()
    if offer:
        capacity = offer.value().capacity.copy()
    var `guard` = placer.engine()
    var out = commit_capacity(`guard`.cell[].engine, host, capacity)
    `guard`.release()
    return out^


def log_sized[C: Clock & Copyable](placer: SchedPlacer[C], job: JobRecord, host: HostId, now: FarmTime):
    """Logs the placement of `job` on `host` at `now` with what sized it (`SizedFrom`), when the history sized it: the record of which history books the farm's jobs. When the walk that placed it held the host's memory sum, the line also says what the placement did to it (`PlacedMemory.log`) (`log_sized`)."""
    var `guard` = placer.engine()
    var from_ = sized_from(`guard`.cell[].engine.sizes, job, day_of(now))
    var memory = placed_memory(`guard`.cell[].engine, job.id)
    var log = `guard`.cell[].engine.sizes.log.copy()
    `guard`.release()
    if not from_:
        return
    var class_ = class_name(job)
    var sized = String(from_.value().as_str())
    if memory:
        memory.value().log(log, job.id, host, class_, sized)
        return
    var fields = List[LogField]()
    fields.append(LogField("job", String(job.id.as_str())))
    fields.append(LogField("host", String(host.as_str())))
    fields.append(LogField("class", class_^))
    fields.append(LogField("sized_from", quoted(sized)))
    log.say(LogLevel.Info, "js_placer::sizes", "a job the history sized was placed", fields)


def learn_freed[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I], live: List[AllocationRecord]):
    """Teaches the history the jobs whose allocations `live` (the live allocations a pass read) no longer holds since the last pass: each is read from `jobs` once, and taught what it ran, or held until the teaching of the ended jobs begun is taught. A job the store no longer holds teaches nothing; a read that fails is logged and the job's run is let go (the history is a guide, not a record). The CPU time a freed job's result reports is also handed to the scheduler for the plausibility check of its host's readings, before the pass lets the allocation go (`learn_freed`)."""
    var `guard` = placer.engine()
    var gone = freed(`guard`.cell[].engine.sizes, live)
    var log = `guard`.cell[].engine.sizes.log.copy()
    `guard`.release()
    for entry in gone:
        var found = Optional[JobRecord]()
        try:
            found = jobs.get_job(entry.job)
        except error:
            var fields = List[LogField]()
            fields.append(LogField("job", String(entry.job.as_str())))
            fields.append(LogField("error", String(error)))
            log.say(LogLevel.Warn, "js_placer::sizes", "a freed job was not read; its run teaches no size", fields)
            continue
        if found:
            var held = placer.engine()
            var job = found.take()
            if job.result and job.result.value().usage:
                job_cpu_used(held.cell[].engine, entry.job, job.result.value().usage.value().cpu_time_ns // 1000)
            learn_open_files(held.cell[].engine, job)
            freed_run(held.cell[].engine.sizes, job^, entry.booked)
            held.release()


def load_sizes[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I]) raises JobStoreError -> Optional[LoadedSizes]:
    """Loads the learned sizes `jobs` holds as this placer's history, before the server listens: takes the head over at the version read (again, at most `TAKE_TRIES` times, when another server wrote it in between), then reads every row. Answers what it loaded; none when the store holds no head, or one this build cannot read, and the server teaches its sizes from the ended jobs instead. Raises the `JobStoreError` of a read or of the take-over: nothing is loaded, and this placer writes nothing (`load_sizes`)."""
    var `guard` = placer.engine()
    try:
        var out = sizes_load(jobs, `guard`.cell[].engine.sizes)
        `guard`.release()
        return out^
    except error:
        `guard`.release()
        raise error.copy()


def write_sizes[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I]):
    """Writes what changed in the sizes since the last write to `jobs`, after a pass. A write that does not commit writes nothing, and the next one writes it; one that finds the head written by a server that started later ends this placer's writes. Neither, nor a store that fails, changes the pass: the write is logged and let go (`write_sizes`)."""
    var `guard` = placer.engine()
    var taken = take_write(`guard`.cell[].engine.sizes)
    var log = `guard`.cell[].engine.sizes.log.copy()
    `guard`.release()
    if not taken:
        return
    var attempt = taken.take()
    var outcome = Optional[SizesOutcome]()
    var failure = Optional[JobStoreError]()
    try:
        outcome = Optional[SizesOutcome](jobs.write_sizes(attempt.write))
    except error:
        failure = Optional[JobStoreError](error.copy())
    if outcome:
        if outcome.value().is_ok():
            var held = placer.engine()
            written(held.cell[].engine.sizes, attempt, outcome.value().version)
            held.release()
            return
        var head = Optional[StoredHead]()
        var rows = Rows()
        var unread_again = Optional[JobStoreError]()
        try:
            head = jobs.sizes_head()
            rows = read_rows(jobs)
        except error:
            unread_again = Optional[JobStoreError](error.copy())
        var held = placer.engine()
        unwritten(held.cell[].engine.sizes, attempt)
        if unread_again:
            var fields = List[LogField]()
            fields.append(LogField("error", String(unread_again.value())))
            log.say(LogLevel.Warn, "js_placer::sizes", "the stored job sizes were not read again", fields)
        else:
            heard(held.cell[].engine.sizes, attempt.started, head, rows^)
        held.release()
        return
    var fields = List[LogField]()
    fields.append(LogField("error", String(failure.value())))
    log.say(LogLevel.Warn, "js_placer::sizes", "the job sizes were not written to the store; the next pass writes them", fields)
    var held = placer.engine()
    unwritten(held.cell[].engine.sizes, attempt)
    held.release()


def begin_teaching[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I], bridge: Int) raises JobStoreError -> Teaching:
    """Begins a teaching of the ended jobs `jobs` holds: reads the live allocations, takes them as those of the last pass, and holds from now on every run a pass frees, until the teaching is taught (`teach`). It reads the runs of the newest `bridge` pages of freed allocations at most and teaches them the interim history the passes size from. Raises the `JobStoreError` of the read of the live allocations: nothing is begun (`begin_teaching`)."""
    var `guard` = placer.engine()
    try:
        var out = sizes_begin_teaching(jobs, `guard`.cell[].engine.sizes, placer.now(), bridge)
        `guard`.release()
        return out^
    except error:
        `guard`.release()
        raise error.copy()


def teach[C: Clock & Copyable](placer: SchedPlacer[C], var teaching: Teaching) -> Int:
    """Teaches the history `teaching`: from then on each pass teaches what it frees. Answers how many of the ended jobs read taught a class a memory sample (`teach`)."""
    var `guard` = placer.engine()
    var out = sizes_teach(`guard`.cell[].engine.sizes, teaching^, placer.now())
    `guard`.release()
    return out


def learn_ended[C: Clock & Copyable, S: Store, I: IdSource](placer: SchedPlacer[C], mut jobs: JobStore[S, I]) raises JobStoreError -> Int:
    """Teaches the history every ended job `jobs` holds whose allocation is freed, oldest free first: a teaching begun, read through and taught. Answers how many runs taught a class a memory sample. Raises the first `JobStoreError` of a read, after the teaching it began is taught (`learn_ended`)."""
    var `guard` = placer.engine()
    try:
        var out = sizes_learn_ended(jobs, `guard`.cell[].engine.sizes, placer.now())
        `guard`.release()
        return out
    except error:
        `guard`.release()
        raise error.copy()
