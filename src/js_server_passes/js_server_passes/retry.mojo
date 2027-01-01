# =============================================================================
# retry.mojo: whether an attempt that ended is followed by another, and the
# commit that settles it.
#
# The port of crates/js-lease-server/src/job_retry.rs (`docs/design/job-retry-
# and-completion-callback.md`, sections 3.2 to 3.4).
#
# An attempt is one placement of a job. Every path that ends a placed,
# starting or running job for its host's sake asks here first (`next`). The
# answer is `js_types.decide`'s, given the job's retry policy, how the attempt
# ended (`attempt_end`), the attempt's number and the job's id: only a start
# failure for a cause of the host and a lost host retry, and only while the
# policy leaves an attempt after the current one. A job with no policy of its
# own is requeued so too, under `requeue_policy`: at once, up to
# `FARM_REQUEUES` times. A job with a cancel asked for, and one that is not
# placed, starting or running, has none and ends as it did before.
#
# A retry (`retry`) is `JobStore.retry_txn`: in one commit the attempt goes
# into the job's history, its host is barred for 15 minutes, its allocation
# moves to releasing and the job is queued again, placeable once the wait has
# passed from the store's clock now. An attempt the kernel killed at its own
# memory limit (`retry_memory`) and one it ended for its host's memory
# (`retry_host_memory`) run the job again outside the policy, as the Rust
# module's header says; `end_or_retry` is the one entry the passes call.
#
# Each retry is told to the `PassMetrics` the caller passes, by how the attempt
# ended (`RetryOutcome`), and an end whose policy's attempts ran out is told
# as `attempts_exhausted` when the commit that made it is the one that ended
# the job.
#
# Differences from the Rust code:
# - The `MetricsSink` is a `PassMetrics` (metrics.mojo), the last argument of
#   `retry` and `end_or_retry`.
# - No `tracing` line is written (the server's log comes with the passes'
#   tick).
# - `Duration` is a `UInt64` of nanoseconds (`wait_ns`).
# - `Next` and `Settled` are tagged structs; `Settled.record` is the record
#   either answer carries, `is_ended` and `is_retried` tell which.
# - `requeues_by_design` (crates/js-lease-server/src/job_held.rs) is in
#   held_refusal.mojo, which this module imports.
# - `retry_memory` and `retry_host_memory` are private, as in Rust.
# =============================================================================

from js_jobs import (
    AttemptRecord,
    FARM_REQUEUES,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    StartFailure,
    IdSource,
    host_memory_retry,
    memory_retry,
)
from js_jobs.attempt import requeue_policy
from js_state import Store
from js_types import AttemptEnd, Decision, RetryPolicy, decide

from .held_refusal import requeues_by_design
from .metrics import PassMetrics, RetryOutcome


@fieldwise_init
struct Next(Copyable, Equatable, Movable, Writable):
    """What follows an attempt that ended: another attempt, placeable
    `wait_ns` after the retry (`Next.retry`), or the job's end (`Next.end`),
    which is `exhausted` when the end is one that retries but the job's
    policy left no attempt after this one."""

    # True: another attempt follows.
    var is_retry: Bool
    # The wait before the next attempt may be placed, in nanoseconds (a retry).
    var wait_ns: UInt64
    # Whether the policy's attempts ran out (an end).
    var exhausted: Bool

    @staticmethod
    def retry(wait_ns: UInt64) -> Self:
        """Another attempt, placeable `wait_ns` after the retry."""
        return Self(is_retry=True, wait_ns=wait_ns, exhausted=False)

    @staticmethod
    def end(exhausted: Bool) -> Self:
        """The job ends; `exhausted` when the policy's attempts ran out."""
        return Self(is_retry=False, wait_ns=0, exhausted=exhausted)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.is_retry == other.is_retry
            and self.wait_ns == other.wait_ns
            and self.exhausted == other.exhausted
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Retry { wait_ns: <n> }` or `End { exhausted: <bool> }`."""
        if self.is_retry:
            writer.write("Retry { wait_ns: ", self.wait_ns, " }")
        else:
            writer.write("End { exhausted: ", self.exhausted, " }")


struct Settled(Copyable, Movable):
    """What `end_or_retry` made of an attempt: the job ended (the record
    `JobStore.end_job` answered; a job another writer ended first keeps that
    end), or its next attempt was queued."""

    # Whether the job ended; else its next attempt was queued.
    var ended: Bool
    # The job's record after the commit.
    var record: JobRecord

    def __init__(out self, ended: Bool, var record: JobRecord):
        """A settlement of `record`."""
        self.ended = ended
        self.record = record^

    @staticmethod
    def ended_as(var record: JobRecord) -> Self:
        """The job ended; `record` is its record."""
        return Self(True, record^)

    @staticmethod
    def retried_as(var record: JobRecord) -> Self:
        """The job's next attempt was queued; `record` is its record."""
        return Self(False, record^)

    def is_ended(self) -> Bool:
        """Whether the job ended."""
        return self.ended

    def is_retried(self) -> Bool:
        """Whether the job's next attempt was queued."""
        return not self.ended


def _start_failed(failure: StartFailure, code: String) -> AttemptEnd:
    """How a start that failed for `failure`, refused with the agent's `code`
    (empty for none), ended."""
    if failure == StartFailure.NoCapacity:
        return AttemptEnd.NoCapacity()
    if failure == StartFailure.StartTimeout:
        return AttemptEnd.StartTimeout()
    if failure == StartFailure.ExclusiveNotReady:
        return AttemptEnd.ExclusiveNotReady()
    if failure == StartFailure.InputUnavailable:
        return AttemptEnd.InputUnavailable()
    return AttemptEnd.AgentRefused(code)


def _failure_of(end: JobEnd) -> StartFailure:
    """The failure of an end that is a start failure or a refusal."""
    return end.state().failure().or_else(StartFailure.AgentRefused)


def attempt_end(end: JobEnd) -> AttemptEnd:
    """How an attempt that ended as `end` ended, as the retry decision classes
    it: an agent's refusal by its code, the part of the job's detail before its
    first `:` (a refusal that sent a job back too often names its hosts after
    the code); a refusal without a code is the host's, as a code this server
    does not know is."""
    var tag = end.tag()
    if tag == JobEnd.EXITED:
        if end.exit_code().value() == 0:
            return AttemptEnd.Succeeded()
        return AttemptEnd.Exited()
    if tag == JobEnd.WALL_LIMIT:
        return AttemptEnd.WallLimit()
    if tag == JobEnd.MEMORY:
        return AttemptEnd.Memory()
    if tag == JobEnd.HOST_MEMORY:
        return AttemptEnd.HostMemory()
    if tag == JobEnd.INPUT_FAILED:
        return AttemptEnd.InputFailed()
    if tag == JobEnd.CANCELLED:
        return AttemptEnd.Cancelled()
    if tag == JobEnd.LOST or tag == JobEnd.HOST_SILENT:
        return AttemptEnd.HostLost()
    if tag == JobEnd.FAILED_TO_START:
        return _start_failed(_failure_of(end), String(""))
    return _start_failed(_failure_of(end), _code_of(end.detail().value()))


def _code_of(detail: String) -> String:
    """The part of `detail` before its first `:`."""
    var at = detail.find(":").or_else(-1)
    if at < 0:
        return detail.copy()
    return String(detail[byte=:at])


def _every_attempt() -> RetryPolicy:
    """A policy that leaves every attempt."""
    return RetryPolicy(
        max_attempts=UInt32.MAX,
        initial_backoff_ns=Optional[UInt64](),
        max_backoff_ns=Optional[UInt64](),
    )


def host_refused(end: JobEnd, job: JobId) -> Bool:
    """Whether `end` is a start its host refused for a cause of the host: a
    start failure that a policy of every attempt would retry. A start refused
    for the job's own fault, which every host would refuse, is not; nor is a
    start refused for capacity, nor one of the refusals that send a job back to
    the queue by design, even when it ends the job, nor any end of a job that
    started (`job` is the job's id, which the decision reads)."""
    var start = False
    if end.tag() == JobEnd.FAILED_TO_START:
        start = True
    elif end.tag() == JobEnd.REFUSED:
        start = not requeues_by_design(end.detail().value())
    return start and not decide(
        _every_attempt(), attempt_end(end), 1, job
    ).is_end()


def _open(job: JobRecord) -> Bool:
    """Whether `job` may start another attempt: it is placed, starting or
    running, and no cancel was asked for (a cancel wins)."""
    var live = (
        job.state == JobState.Placed
        or job.state == JobState.Starting
        or job.state == JobState.Running
    )
    return live and not job.cancel_requested


def next(job: JobRecord, end: JobEnd) -> Next:
    """What follows the current attempt of `job` when it ends as `end`:
    `Next.retry` when the job is placed, starting or running with no cancel
    asked for and either `end` is a kill for its host's memory (no wait,
    however many such attempts were retried before), or its policy (its own,
    else the farm's requeue) retries the end and leaves an attempt after this
    one (its attempts counted by `policy_number`, without those run again
    outside it; the wait the policy gives); `Next.end` otherwise, `exhausted`
    when only the policy's attempts ran out."""
    if end.tag() == JobEnd.HOST_MEMORY:
        if _open(job):
            return Next.retry(0)
        return Next.end(False)
    if not _open(job):
        return Next.end(False)
    var policy = requeue_policy(job.spec)
    var class_ = attempt_end(end)
    var number = job.attempt.policy_number()
    var decision = decide(policy, class_, number, job.id)
    if decision.is_retry():
        return Next.retry(decision.wait_ns)
    # The same end under a policy with every attempt left: whether the end
    # retries.
    var more = RetryPolicy(
        max_attempts=UInt32.MAX,
        initial_backoff_ns=policy.initial_backoff_ns,
        max_backoff_ns=policy.max_backoff_ns,
    )
    return Next.end(not decide(more, class_, number, job.id).is_end())


def _retry_memory[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    job: JobRecord,
    end: JobEnd,
    held: Optional[UInt64],
    metrics: PassMetrics,
) raises JobStoreError -> Optional[JobRecord]:
    """Runs `job` again with more memory when the kernel killed its current
    attempt at its own memory limit holding at most `held` bytes and
    `memory_retry` says the booking was at fault and a larger one follows:
    the job is queued again at once, booking at least what the rule says. Nothing
    when the job is not open to another attempt, holds no allocation, or the
    rule ends it: the end is then the policy's, which never retries a kill for
    memory."""
    if not _open(job):
        return Optional[JobRecord]()
    var allocation = jobs.get_allocation(job.id)
    if not allocation:
        return Optional[JobRecord]()
    var rule = memory_retry(job, allocation.value().booked, held)
    if rule.is_end():
        return Optional[JobRecord]()
    var queued = jobs.retry_for_memory(
        job.id,
        AttemptRecord.of_end(end),
        rule.booked,
        rule.at_least,
    )
    metrics.job_retried(RetryOutcome.Memory)
    return Optional[JobRecord](queued^)


def retry[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    job: JobRecord,
    end: JobEnd,
    wait_ns: UInt64,
    metrics: PassMetrics,
) raises JobStoreError -> JobRecord:
    """Queues the next attempt of `job`, whose current attempt ended as `end`,
    placeable `wait_ns` from the store's clock now (`JobStore.retry_txn`),
    tells `metrics` the retry by how the attempt ended and answers the job as
    queued.

    Raises `JobStoreError.illegal_transition` when the job moved on (it ended,
    or a cancel was asked for) since it was read, `JobStoreError.stale` when it
    changed before the commit; nothing is written or counted."""
    var not_before = jobs.now().saturating_add(wait_ns)
    var queued = jobs.retry_txn(job.id, AttemptRecord.of_end(end), not_before)
    var outcome = RetryOutcome.StartFailed
    if end.tag() == JobEnd.LOST or end.tag() == JobEnd.HOST_SILENT:
        outcome = RetryOutcome.HostLost
    elif end.tag() == JobEnd.HOST_MEMORY:
        outcome = RetryOutcome.HostMemory
    metrics.job_retried(outcome)
    return queued^


struct _HostMemory(Copyable, Movable):
    """What `_retry_host_memory` made of an attempt the kernel ended for its
    host's memory: the job's next attempt was queued (`queued`), or the job is
    to end failed for memory because the attempt alone held all it could be
    booked."""

    # The queued record; nothing when the job is to end for memory.
    var queued: Optional[JobRecord]

    def __init__(out self, var queued: Optional[JobRecord]):
        self.queued = queued^


def _retry_host_memory[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    job: JobRecord,
    end: JobEnd,
    held: Optional[UInt64],
    metrics: PassMetrics,
) raises JobStoreError -> Optional[_HostMemory]:
    """Runs `job` again when the kernel ended its current attempt, booked as
    its allocation says, for its host's memory holding at most `held` bytes:
    `host_memory_retry` decides. A retry with more memory is
    `retry_for_host_memory`; one as booked (a job its client sized, or one
    holding no allocation to step up from) is `retry`'s. Nothing when the job
    is not open to another attempt (the end is then `next`'s, as before); a
    `_HostMemory` with no record when the rule ends the job."""
    if not _open(job):
        return Optional[_HostMemory]()
    var allocation = jobs.get_allocation(job.id)
    var booked = Optional[UInt64]()
    var shaped = False
    var rule_retry = True
    var at_least = Optional[UInt64]()
    if allocation:
        var held_booking = allocation.value().booked
        shaped = held_booking.is_shape()
        booked = Optional[UInt64](held_booking.memory_bytes)
        var rule = host_memory_retry(job, held_booking, held)
        rule_retry = rule.is_retry()
        at_least = rule.at_least
    if not rule_retry:
        return Optional[_HostMemory](_HostMemory(Optional[JobRecord]()))
    if shaped and at_least:
        var queued = jobs.retry_for_host_memory(
            job.id,
            AttemptRecord.of_end(end),
            booked.value(),
            at_least.value(),
        )
        metrics.job_retried(RetryOutcome.HostMemory)
        return Optional[_HostMemory](_HostMemory(Optional[JobRecord](queued^)))
    var queued = retry(jobs, job, end, 0, metrics)
    return Optional[_HostMemory](_HostMemory(Optional[JobRecord](queued^)))


def end_or_retry[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], job: JobRecord, end: JobEnd, metrics: PassMetrics
) raises JobStoreError -> Settled:
    """Ends the current attempt of `job` as `end`: for a kill at the job's own
    memory limit, the job run again with more memory when the rule allows it;
    for a kill for its host's memory, the job run again, or ended for memory
    when the attempt alone held all it could be booked; else a retry when
    `next` says one follows, else the job's end (`JobStore.end_job`, in one
    commit with its allocation's move to releasing), an end whose policy's
    attempts ran out told to `metrics` when it is the one the commit made.

    Raises what `retry_for_memory`, `retry_for_host_memory`, `retry` or
    `end_job` raise."""
    var ending = end.copy()
    if end.tag() == JobEnd.MEMORY:
        var held = end.output().value().most_memory_bytes()
        var queued = _retry_memory(jobs, job, end, held, metrics)
        if queued:
            return Settled.retried_as(queued.take())
    if end.tag() == JobEnd.HOST_MEMORY:
        var output = end.output().value().copy()
        var held = output.most_memory_bytes()
        var settled = _retry_host_memory(jobs, job, end, held, metrics)
        if settled:
            var done = settled.take()
            if done.queued:
                return Settled.retried_as(done.queued.take())
            ending = JobEnd.memory(end.exit_code(), output^)
    var following = next(job, ending)
    if following.is_retry:
        return Settled.retried_as(
            retry(jobs, job, ending, following.wait_ns, metrics)
        )
    var state = ending.state()
    var ended = jobs.end_job(job.id, ending^)
    if following.exhausted and ended.state == state:
        metrics.attempts_exhausted()
    return Settled.ended_as(ended^)
