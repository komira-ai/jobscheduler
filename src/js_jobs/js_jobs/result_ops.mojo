# =============================================================================
# result_ops.mojo: the functions of a job's result and retention that read a
# job record: `ended`, `past_retention`, `sweep`, `floored_at_boot`,
# `digested_at_boot`, `raised_at_boot`, and `closed_for`, the form of
# `AttemptTrail.closed` that takes the record.
#
# The port of the functions of crates/js-jobs/src/result.rs and the record
# form of `AttemptTrail::closed` of crates/js-jobs/src/attempt.rs. They are in
# a module of their own, above the record, because the record imports
# result.mojo and attempt.mojo.
#
# Differences from the Rust code:
# - `sweep` takes a `List[JobRecord]` and answers a `List[JobId]`; it is
#   `js_jobs.result_ops.sweep`, not `js_jobs.result.sweep`.
# - The job is taken by reference and copied where Rust consumes it
#   (`ended` answers a new record).
# - `Retention.window()` is `window_ns()`.
# =============================================================================

from js_state import StoreTime
from js_types import JobId

from .attempt import AttemptRecord, AttemptTrail, AttemptUsage
from .record_rows import JobRecord
from .result import (
    BOOT_GRACE_NS,
    JobEnd,
    JobResult,
    JobTiming,
    Retention,
    tail_of,
)
from .states import JobState


def closed_for(
    job: JobRecord, var end: AttemptRecord, ended_at: StoreTime, retried: Bool
) -> AttemptTrail:
    """The trail of `job` with its current attempt ended at `ended_at` as `end`
    says and appended to the history, its host added to the hosts, with
    `retried` saying whether another attempt follows; the trail as it is when
    the job holds no host, whose attempt ran nowhere (Rust's
    `AttemptTrail::closed`)."""
    return AttemptTrail.closed(
        job.attempt,
        job.host,
        job.placed_at,
        job.started_at,
        job.submitted_at,
        end^,
        ended_at,
        retried,
    )


def ended(
    job: JobRecord, end: JobEnd, now: StoreTime, retention: Retention
) -> JobRecord:
    """`job` ended as `end` says at `now`: its state, its end time, its result
    (none for a job that was lost or failed to start, with the tails cut to the
    cap), the agent's code of a refused start, why it was lost when its end
    says, its retention end, `now` plus `retention`, its files' contents
    replaced by their digests, and its current attempt, when it holds a host,
    appended to its attempts as the last. This is the one place a job record is
    made ended, so every write that ends a job drops the contents, and closes
    the attempt that ran, in the same write."""
    var timing = JobTiming(
        queued_at=job.submitted_at,
        placed_at=job.placed_at,
        started_at=job.started_at,
        ended_at=now,
    )
    # The attempt that ends the job leaves what it used to the job's result.
    var record = AttemptRecord.of_end(end)
    record.usage = Optional[AttemptUsage]()
    var attempt = closed_for(job, record^, now, False)
    var result = Optional[JobResult]()
    var report = end.report()
    if report:
        var rep = report.take()
        var stdout = tail_of(rep.output.stdout.copy())
        var stderr = tail_of(rep.output.stderr.copy())
        result = Optional[JobResult](
            JobResult(
                exit_code=rep.exit_code,
                reason=rep.reason,
                stdout_tail=stdout.text.copy(),
                stderr_tail=stderr.text.copy(),
                truncated=rep.output.truncated or stdout.cut or stderr.cut,
                timing=timing^,
                usage=rep.output.usage.copy(),
                logs=rep.output.logs.copy(),
                cpu_series=rep.output.cpu_series.copy(),
                memory_series=rep.output.memory_series.copy(),
                input_failure=rep.input_failure.copy(),
            )
        )
    var out = job.copy()
    out.spec = job.spec.digested()
    out.state = end.state()
    out.ended_at = Optional[StoreTime](now)
    out.result = result^
    out.start_failure_detail = end.detail()
    out.lost_cause = end.lost_cause()
    out.retention_ends = Optional[StoreTime](
        now.saturating_add(retention.window_ns())
    )
    out.attempt = attempt^
    return out^


def past_retention(job: JobRecord, now: StoreTime) -> Bool:
    """Whether `job` is past its retention end at `now`: it has one, and `now`
    is at or after it."""
    if job.retention_ends:
        return now >= job.retention_ends.value()
    return False


def sweep(jobs: List[JobRecord], now: StoreTime) -> List[JobId]:
    """The ids of the jobs among `jobs` that are past their retention end at
    `now`, in the order given. A job with no retention end (one that has not
    ended) is never listed. Pure: it reads no clock and does no I/O."""
    var ids = List[JobId]()
    for i in range(len(jobs)):
        if past_retention(jobs[i], now):
            ids.append(jobs[i].id.copy())
    return ids^


def floored_at_boot(job: JobRecord, boot: StoreTime) -> Optional[JobRecord]:
    """`job` with its deadline floor raised to `boot` plus `BOOT_GRACE_NS`,
    when it waits to be placed or to start (queued, placed or starting) and
    its floor is earlier or unset; nothing for a job in any other state, and
    for one whose floor is at least that late. The raise is a maximum, never
    the stored floor plus the grace, so boots in a loop do not stretch a wait.
    Nothing else changes."""
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var waits = (
        job.state == JobState.Queued
        or job.state == JobState.Placed
        or job.state == JobState.Starting
    )
    var lower = True
    if job.deadline_floor:
        lower = job.deadline_floor.value() < floor
    if waits and lower:
        var out = job.copy()
        out.deadline_floor = Optional[StoreTime](floor)
        return Optional[JobRecord](out^)
    return Optional[JobRecord]()


def digested_at_boot(job: JobRecord) -> Optional[JobRecord]:
    """`job` with its files' contents replaced by their digests when it has
    ended and still holds some (a row written by a build that kept them after
    the end); nothing for a job that has not ended, for one whose files are
    already digests, and for one with no files, which has nothing to drop.
    Nothing else changes."""
    var holds_contents = False
    var contents = job.spec.files.contents()
    if contents:
        holds_contents = len(contents.value()) > 0
    if job.state.is_ended() and holds_contents:
        var out = job.copy()
        out.spec = job.spec.digested()
        return Optional[JobRecord](out^)
    return Optional[JobRecord]()


def raised_at_boot(job: JobRecord, boot: StoreTime) -> Optional[JobRecord]:
    """`job` with its retention end raised to `boot` plus `BOOT_GRACE_NS`, when
    it has one that is earlier; nothing when it has none or one at least that
    late. Nothing else changes."""
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    if not job.retention_ends:
        return Optional[JobRecord]()
    if job.retention_ends.value() < floor:
        var out = job.copy()
        out.retention_ends = Optional[StoreTime](floor)
        return Optional[JobRecord](out^)
    return Optional[JobRecord]()
