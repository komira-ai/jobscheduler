# =============================================================================
# engine_whole_jobs.mojo: the whole-host jobs in the engine: one pass of them,
# the commit that lands or fails, and the marks it writes.
#
# The port of the `impl Engine` of crates/js-sched-placer/src/whole_jobs.rs
# (`whole_jobs`, `whole_job_placed`, `whole_job_failed`, `cancel_jobs`,
# `queue_jobs`, `hello_wait`, `submit_job`, `decide_jobs`, `job_mark`). The input,
# the steps and the pure helpers (`unmark`, `mark_step`, `bars_of`, `farm_of`,
# `store_of`...) are in `whole_jobs`.
#
# Differences from Rust:
#
#   - Free functions that take the engine first.
#   - A scheduler that refuses `restore_whole` raises `WholeError`; both calls
#     are caught as the `is_err` tests of Rust are.
#   - A job whose constraints are no platform requirements is logged at warn
#     through the engine's log (`sizes.log`), target `js_sched_placer::whole_jobs`.
# =============================================================================

from js_caps import Request as CapsRequest
from js_jobs import JobRecord, MarkRecord
from js_sched import Request
from js_sched.input import Event
from js_sched.ordered import OrderedMap, set_contains
from js_sched.scheduler.cancel import cancel_whole
from js_sched.scheduler.ids import unplace_keeping_queued_at
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.view import state as sched_state
from js_sched.scheduler.whole_api import set_max_wall, whole_mark
from js_sched.scheduler.whole_restore import (
    RestoredMark,
    RestoredWhole,
    restore_whole,
    whole_barred,
)
from js_state import StoreTime
from js_types import HostId, JobId, Resources
from js_types.sched import FarmTime, LeaseKind, OperationId, Qos, WaiterId, WorkKey
from js_types.sched import Resources as SchedResources

from .engine import Engine, Placed
from .engine_jobs import hold_job
from .engine_whole import feed, pending, sync_taints, take_settings, whole_tick
from .log import LogField, LogLevel, quoted
from .map import host_id, needs_of, worker
from .walker import job_capabilities
from .whole_jobs import (
    WholeJobStep,
    WholeJobs,
    bars_of,
    excluded,
    farm_of,
    mark_step,
    stored_marks,
    store_of,
    unmark,
)


def whole_jobs(mut engine: Engine, input: WholeJobs, now: FarmTime) -> List[WholeJobStep]:
    """One pass of the whole-host jobs at `now` (see `whole_jobs`'s header): the
    writes it makes, in order."""
    if input.settings:
        take_settings(engine, input.settings.value())
    var queue = List[JobRecord]()
    var wanted = List[JobId]()
    for job in input.queued:
        if job.spec.needs.is_whole_host():
            queue.append(job.copy())
            wanted.append(job.id.copy())
    wanted = _sorted(wanted^)
    var steps = List[WholeJobStep]()
    for mark in input.marks:
        if not set_contains(wanted, mark.job):
            steps.append(unmark(mark.job.copy()))
    if not engine.whole_settings:
        return steps^
    sync_taints(engine, input.tainted, now)
    cancel_jobs(engine, wanted)
    for step in queue_jobs(engine, input, queue, now):
        steps.append(step.copy())
    whole_tick(engine, now)
    for step in decide_jobs(engine, input, queue, now):
        steps.append(step.copy())
    return steps^


def _sorted(var jobs: List[JobId]) -> List[JobId]:
    """`jobs` as a sorted set."""
    var out = List[JobId]()
    for job in jobs:
        var at = len(out)
        for i in range(len(out)):
            if job < out[i]:
                at = i
                break
        if at < len(out) and out[at] == job:
            continue
        if at > 0 and out[at - 1] == job:
            continue
        out.insert(at, job.copy())
    return out^


def whole_job_placed(mut engine: Engine, job: JobId, host: HostId, var host_ports: List[UInt16]):
    """The commit of `job` on `host` landed: its pending grant becomes the job's
    hold, booking the whole host and the host ports `host_ports` the allocation
    holds, and the job leaves the queue. A job whose grant is gone or is on
    another host (a host the registry forgot since the pass decided) leaves the
    queue without a hold; the next pass takes the allocation up from the table.
    A job the engine does not queue changes nothing."""
    var found = engine.whole_jobs.remove(job)
    if not found:
        return
    var operation = found.value()
    var on = worker(host)
    var grant = pending(engine, operation)
    if grant and grant.value().worker == on:
        var placed = Placed(grant.value().lease, operation)
        hold_job(engine, job, host, host_ports^, placed)
    else:
        _ = cancel_whole(engine.sched, operation)


def whole_job_failed(mut engine: Engine, job: JobId):
    """The commit of `job` failed: its grant is put back and it stays queued,
    keeping its queue time. A job with no grant, or one the engine does not
    queue, changes nothing."""
    var operation = engine.whole_jobs.get(job)
    if not operation:
        return
    var grant = pending(engine, operation.value())
    if grant:
        _ = unplace_keeping_queued_at(engine.sched, grant.value().lease)


def cancel_jobs(mut engine: Engine, wanted: List[JobId]):
    """Cancels and forgets the operation of every job that is not in `wanted`,
    the queued whole-host jobs, and of every one the scheduler no longer holds
    unfinished: the pass queues that job again."""
    var gone = List[JobId]()
    for i in range(len(engine.whole_jobs)):
        var job = engine.whole_jobs.key_at(i)
        var operation = engine.whole_jobs.value_at(i)
        var state = sched_state(engine.sched, operation)
        var live = state and not state.value().is_done()
        var keep = set_contains(wanted, job) and live
        if not keep:
            _ = cancel_whole(engine.sched, operation)
            gone.append(job^)
    for job in gone:
        _ = engine.whole_jobs.remove(job)


def queue_jobs(
    mut engine: Engine, input: WholeJobs, queue: List[JobRecord], now: FarmTime
) -> List[WholeJobStep]:
    """Queues each of `queue` the engine does not queue yet and answers the
    marks it deletes."""
    var stored = stored_marks(input)
    var steps = List[WholeJobStep]()
    for job in queue:
        if engine.whole_jobs.contains(job.id):
            continue
        # A host of another platform cannot run it: the job asks for its `os`,
        # `arch` and `exec` as a queued job does. One whose constraints are no
        # platform requirements is not queued, as a queued job of such
        # constraints is not placed.
        var needs: CapsRequest
        try:
            needs = needs_of(job_capabilities(job), Resources.default())
        except error:
            engine.sizes.log.say(
                LogLevel.Warn,
                "js_sched_placer::whole_jobs",
                "a whole-host job's constraints are no platform requirements; it is not placed",
                [
                    LogField(name="job", value=String(job.id)),
                    LogField(name="error", value=String(error)),
                ],
            )
            continue
        var held = Optional[MarkRecord]()
        var mark = stored.get(job.id)
        if mark:
            if set_contains(input.hello, mark.value().host):
                held = mark.copy()
            else:
                var wait = hello_wait(engine, mark.value(), input.store_now)
                if wait:
                    if wait.value():
                        steps.append(wait.value().value().copy())
                    continue
                steps.append(unmark(job.id.copy()))
        var operation = submit_job(engine, job, needs^, held, now)
        engine.whole_jobs.insert(job.id.copy(), operation)
    return steps^


def hello_wait(
    engine: Engine, mark: MarkRecord, store_now: Optional[StoreTime]
) -> Optional[Optional[WholeJobStep]]:
    """What a pass at `store_now` does with `mark`, stored for a job the engine
    does not queue, whose host has not said hello: an outer value while the mark
    waits, holding the write that gives it its wait when it has none yet; none
    once its wait has ended, and the mark is deleted. With no reading of the
    store's clock the mark waits and nothing is written."""
    if not store_now:
        return Optional[Optional[WholeJobStep]](Optional[WholeJobStep]())
    var now = store_now.value()
    if mark.hello_by:
        if now < mark.hello_by.value():
            return Optional[Optional[WholeJobStep]](Optional[WholeJobStep]())
        return Optional[Optional[WholeJobStep]]()
    var grace = UInt64(0)
    if engine.whole_settings:
        grace = engine.whole_settings.value().regain_grace_ms
    var by = now.saturating_add(grace * 1_000_000)
    return Optional[Optional[WholeJobStep]](
        Optional[WholeJobStep](WholeJobStep.WaitForHello(mark.job.copy(), mark.host.copy(), by))
    )


def submit_job(
    mut engine: Engine,
    job: JobRecord,
    var needs: CapsRequest,
    mark: Optional[MarkRecord],
    now: FarmTime,
) -> OperationId:
    """Queues `job`, a whole-host job that requires `needs` of its host, at the
    back of the scheduler's queue as a whole-machine request held to the time it
    was submitted, with the bars its row holds and those of `mark`, and `mark`
    itself: its operation."""
    var operation = next_operation(engine.sched)
    var request = Request.new(
        WorkKey.new("job", job.id.as_str()), LeaseKind.WholeMachine, SchedResources.new(0, 0)
    )
    request.qos = Qos.Batch()
    request.needs = needs^
    request.hermetic = False
    request.do_not_cache = True
    request.whole_worker = False
    _ = feed(engine, now, Event.Submit(WaiterId(value=operation.value), request^))
    set_max_wall(engine.sched, operation, job.spec.wall_limit_secs * 1_000_000_000)
    var queued_at = farm_of(job.submitted_at)
    var restored_mark = Optional[RestoredMark]()
    if mark:
        var m = mark.value().copy()
        restored_mark = Optional[RestoredMark](
            RestoredMark(
                worker(m.host),
                farm_of(m.made),
                farm_of(m.deadline),
                _farm_opt(m.tail_end),
            )
        )
    # A mark the scheduler cannot hold (its host is not a worker, or another
    # request marks it) is let go: the pass deletes it and the job marks again.
    try:
        restore_whole(engine.sched, RestoredWhole(operation, queued_at, bars_of(job, mark), restored_mark^))
    except e:
        _ = e
        try:
            restore_whole(
                engine.sched,
                RestoredWhole(operation, queued_at, bars_of(job, mark), Optional[RestoredMark]()),
            )
        except e2:
            _ = e2
    return operation


def _farm_opt(at: Optional[StoreTime]) -> Optional[FarmTime]:
    """`at` on the scheduler's clock."""
    if at:
        return Optional[FarmTime](farm_of(at.value()))
    return Optional[FarmTime]()


def decide_jobs(
    engine: Engine, input: WholeJobs, queue: List[JobRecord], now: FarmTime
) -> List[WholeJobStep]:
    """What the round decided for each job of `queue` the engine queues."""
    var stored = stored_marks(input)
    var steps = List[WholeJobStep]()
    for job in queue:
        # A job whose stored mark waits for its host's hello is not queued.
        var found = engine.whole_jobs.get(job.id)
        if not found:
            continue
        var operation = found.value()
        var grant = pending(engine, operation)
        if grant:
            try:
                var host = host_id(grant.value().worker)
                if set_contains(input.open, host):
                    steps.append(WholeJobStep.Commit(job.id.copy(), host^))
            except e:
                _ = e
            continue
        var mark = job_mark(engine, job.id, operation, now)
        var step = mark_step(job.id, mark^, stored.get(job.id))
        if step:
            steps.append(step.take())
    return steps^


def job_mark(
    engine: Engine, job: JobId, operation: OperationId, now: FarmTime
) -> Optional[MarkRecord]:
    """The mark `operation`, the queued operation of `job`, holds now, as the
    table keeps it: the host, when it was made, its deadline and tail end, and
    the hosts the operation is barred from at `now`."""
    var held = whole_mark(engine.sched, operation)
    if not held:
        return Optional[MarkRecord]()
    var mark = held.take()
    # A worker is named for a host, so its name is a host id.
    try:
        var host = host_id(mark.worker)
        var record = MarkRecord.new(
            job.copy(), host^, store_of(mark.made), store_of(mark.deadline)
        )
        if mark.tail_end:
            record.tail_end = Optional[StoreTime](store_of(mark.tail_end.value()))
        var barred = whole_barred(engine.sched, operation, now)
        for i in range(len(barred)):
            var one = excluded(barred.key_at(i), barred.value_at(i))
            if one:
                _ = record.exclusions.insert(one.value().host.copy(), one.value().exclusion)
        return Optional[MarkRecord](record^)
    except e:
        _ = e
        return Optional[MarkRecord]()
