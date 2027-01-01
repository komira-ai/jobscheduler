# =============================================================================
# expiry.mojo: the time rules of the job pass (design sections 3.2, "What
# bounds a job", and 6.1, step 1): a queued job that waits past its pool's
# `max_queue_wait` fails to start with `no-capacity`, and a placed or starting
# job that has not started within its pool's `start_timeout` fails to start
# with `start-timeout`, except a placed whole-host job, which its prepare
# deadline bounds instead.
#
# The port of `deadline`, `due` and `expire` of
# crates/js-lease-server/src/job_expiry.rs (`JobLimits` is in limits.mojo).
#
# Each limit is counted from an instant the job's record stores: the queue
# wait from when the job's current attempt became placeable (its submit, or
# the end of the backoff its retry set), the start timeout from its placement
# commit (a starting whole-host job's from its allocation's prepare deadline).
# Each deadline is held to at least the job's deadline floor. A job ends at its
# deadline, not after it, except that a start that timed out retries when the
# job's retry policy leaves another attempt. The end of a placed or starting
# job moves its allocation to releasing in the same commit. A running job is
# never touched here. Nothing here reads a clock: `now` is given.
#
# Differences from the Rust code:
# - `deadline` answers an `Optional[Deadline]` (a struct of the instant and the
#   failure) where Rust answers `Option<(StoreTime, StartFailure)>`; `expire`
#   answers a `List[Expired]` of the job and its failure.
# - `due` answers `Optional[StartFailure]`.
# - `metrics` is a `PassMetrics`, the last argument.
# =============================================================================

from js_jobs import (
    IdSource,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    StartFailure,
)
from js_state import Store, StoreTime

from .limits import JobLimits
from .metrics import PassMetrics
from .retry import end_or_retry


@fieldwise_init
struct Deadline(Copyable, Equatable, Movable, Writable):
    """When a job runs out of time and how it then fails to start."""

    var at: StoreTime
    """The instant the job's time runs out."""
    var failure: StartFailure
    """How it fails to start then."""

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.failure == other.failure

    def write_to(self, mut writer: Some[Writer]):
        """Writes the instant's nanoseconds and the failure."""
        writer.write("Deadline(", self.at.ns, ", ", self.failure, ")")


@fieldwise_init
struct Expired(Copyable, Equatable, Movable, Writable):
    """A job `expire` ended, with how."""

    var job: JobId
    """The job."""
    var failure: StartFailure
    """How it failed to start."""

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job and self.failure == other.failure

    def write_to(self, mut writer: Some[Writer]):
        """Writes the job's id and the failure."""
        writer.write("Expired(", self.job.as_str(), ", ", self.failure, ")")


def deadline(
    job: JobRecord, prepared: Optional[StoreTime], limits: JobLimits
) -> Optional[Deadline]:
    """When `job` runs out of time under `limits`, and how it then fails to
    start: for a queued job its queue-wait deadline, for a placed or starting
    one its start deadline, each held to at least its deadline floor; nothing
    for a job in any other state, which no limit here ends, and for a placed
    whole-host job, which the prepare deadline governs. `prepared` is the
    prepare deadline of the job's allocation, when it records one: a starting
    job's start counts from it."""
    var from_at = job.submitted_at
    var limit: UInt64
    var failure: StartFailure
    if job.state == JobState.Queued:
        var not_before = job.attempt.retry_not_before()
        if not_before:
            from_at = not_before.value()
        limit = limits.max_queue_wait_ns
        failure = StartFailure.NoCapacity
    elif job.state == JobState.Placed and job.spec.needs.is_whole_host():
        return None
    elif job.state == JobState.Placed or job.state == JobState.Starting:
        # A placed job always has its placement time; a record without one
        # counts from its submit, the earlier instant.
        if prepared:
            from_at = prepared.value()
        elif job.placed_at:
            from_at = job.placed_at.value()
        limit = limits.start_timeout_ns
        failure = StartFailure.StartTimeout
    else:
        return None
    var at = from_at.saturating_add(limit)
    if job.deadline_floor and job.deadline_floor.value() > at:
        at = job.deadline_floor.value()
    return Optional[Deadline](Deadline(at, failure))


def due(
    job: JobRecord,
    prepared: Optional[StoreTime],
    limits: JobLimits,
    now: StoreTime,
) -> Optional[StartFailure]:
    """How `job` (whose allocation records the prepare deadline `prepared`, if
    any) fails to start at `now` under `limits`, when its deadline is at or
    before `now`; nothing while it is not out of time, or when no limit here
    ends it."""
    var found = deadline(job, prepared, limits)
    if found and now >= found.value().at:
        return Optional[StartFailure](found.value().failure)
    return None


@fieldwise_init
struct _Waiting(Copyable, Movable):
    """A job `expire` reads with its allocation's prepare deadline."""

    var job: JobRecord
    var prepared: Optional[StoreTime]


def expire[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    limits: JobLimits,
    now: StoreTime,
    metrics: PassMetrics,
) raises JobStoreError -> List[Expired]:
    """Ends each job of `jobs` that is out of time at `now` under `limits`,
    each in one commit with its allocation's move to releasing (a queued
    whole-host job's with its mark's delete), or retries it when its start
    timed out and its retry policy leaves another attempt, and returns those it
    ended with how. The jobs read are the queued ones and those of every live
    allocation that is not queued (read once, as queued), each with its
    allocation's prepare deadline. A job that moved on between the read and its
    commit is left for the next pass; a job that another writer ended in
    between keeps that end and is not returned. Each job it ends is told to
    `metrics` as its commit lands.

    Raises the first error of a read, or of a commit that failed for another
    reason than a change to the job; what was committed before it stays."""
    var waiting = List[_Waiting]()
    var queued = jobs.queued()
    for i in range(len(queued)):
        waiting.append(_Waiting(queued[i].copy(), Optional[StoreTime]()))
    var allocations = jobs.live_allocations()
    for i in range(len(allocations)):
        var found = jobs.get_job(allocations[i].job)
        if found and found.value().state != JobState.Queued:
            waiting.append(
                _Waiting(found.value().copy(), allocations[i].prepare_deadline)
            )
    var ended = List[Expired]()
    for i in range(len(waiting)):
        ref job = waiting[i].job
        var failure_opt = due(job, waiting[i].prepared, limits, now)
        if not failure_opt:
            continue
        var failure = failure_opt.value()
        var end = JobEnd.failed_to_start(failure)
        var unmark = job.state == JobState.Queued and job.spec.needs.is_whole_host()
        var record: Optional[JobRecord]
        try:
            if unmark:
                record = Optional[JobRecord](jobs.end_and_unmark(job.id, end))
            else:
                var settled = end_or_retry(jobs, job, end, metrics)
                if settled.is_retried():
                    continue
                record = Optional[JobRecord](settled.record.copy())
        except e:
            if e.is_illegal_transition() or e.is_stale():
                continue
            raise e^
        if record.value().state == JobState.failed_to_start(failure):
            metrics.start_failed(failure)
            ended.append(Expired(job.id.copy(), failure))
    return ended^
