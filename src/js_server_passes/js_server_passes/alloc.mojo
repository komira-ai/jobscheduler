# =============================================================================
# alloc.mojo: the one way the server frees an allocation (design section 6.2),
# as much of it as the passes of this package need.
#
# The port of crates/js-lease-server/src/job_alloc.rs: `Freed`,
# `free_allocation`, `answer_retired`, `cancel_and_free`, `lose_on_absent`, and
# `reason_of` and `retried_reason`, which say why an ended (or retried) job's
# allocation is freed.
#
# An allocation is freed only when the host confirms the job's container is
# gone (`Freed.HostConfirmed`), the provider reads the host absent
# (`Freed.ProviderAbsent`), or the operator retires the host while the stop of
# an ended job is unconfirmed (`Freed.Retired`).
#
# Each free also records the allocation in the usage history: the rows of
# `usage/ended/<ended-at>/<job id>` and its index entry (`alloc_history.history`,
# the port of Rust's `history`) are written in the commit that frees, through
# `JobStore.free_with` and `JobStore.end_and_free_with`.
#
# Differences from the Rust code:
# - Rust passes the history rows to the store as a closure; here the closure
#   is the `Beside` struct `HistoryBeside` (alloc_history.mojo).
# - `attempt_over` (crates/js-lease-server/src/per_job.rs) is defined here,
#   public, for the passes that use it: a job whose attempt is over has ended
#   or is queued again.
# - `reason_of` is public, for the tests that hold it to Rust's table.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    AttemptOutcome,
    AttemptRecord,
    EndReason,
    IdSource,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    ResultReason,
    Output,
    StartFailure,
)
from js_state import Store
from js_types import HostId

from .alloc_history import HistoryBeside


@fieldwise_init
struct Freed(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What says an allocation's container is gone."""

    var _v: UInt8

    # The host listed the job's container gone: its result was acknowledged
    # and its cleanup checks ran clean, so the agent dropped it from its
    # listing.
    comptime HostConfirmed = Freed(_v=0)
    # The provider read the host absent.
    comptime ProviderAbsent = Freed(_v=1)
    # The operator retired the host while the job's stop was unconfirmed:
    # recorded as the provider's absence is.
    comptime Retired = Freed(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the cause."""
        if self._v == 0:
            writer.write("HostConfirmed")
        elif self._v == 1:
            writer.write("ProviderAbsent")
        else:
            writer.write("Retired")


def attempt_over(job: JobRecord) -> Bool:
    """Whether the current attempt of `job` is over: it has ended, or it is
    queued again, which a job with a live allocation is only when that
    allocation is its previous attempt's, which a retry ended."""
    return job.state.is_ended() or job.state == JobState.Queued


def _retried_reason(end: AttemptRecord) -> EndReason:
    """Why the allocation of an attempt that `end` says ended, and that a retry
    followed, is freed: a kill at the job's own memory limit or for its host's
    memory, each for memory, its host lost, its start timed out, or its start
    refused (a retry follows nothing else)."""
    if end.reason:
        var reason = end.reason.value()
        if reason == ResultReason.Memory or reason == ResultReason.HostMemory:
            return EndReason.Memory
    if end.outcome == AttemptOutcome.HostLost:
        return EndReason.HostAbsent
    if end.start_failure:
        if end.start_failure.value() == StartFailure.StartTimeout:
            return EndReason.StartTimeout
    return EndReason.Refused


def _queued_reason(job: JobRecord) -> EndReason:
    """Why the allocation of a job queued again is freed: a retry ended the
    attempt the allocation held, as its history's last entry, marked retried,
    says; otherwise a cancel was asked for."""
    var history = job.attempt.history()
    if len(history) > 0 and history[len(history) - 1].retried:
        return _retried_reason(history[len(history) - 1].end)
    return EndReason.Cancelled


def reason_of(job: JobRecord) -> EndReason:
    """Why the allocation of `job`, ended or asked to cancel, is freed once its
    host confirms the container gone."""
    var state = job.state
    if state == JobState.Cancelled:
        return EndReason.Cancelled
    if state == JobState.Lost:
        return EndReason.HostAbsent
    if state.is_failed_to_start():
        var failure = state.failure().value()
        if failure == StartFailure.StartTimeout:
            return EndReason.StartTimeout
        if failure == StartFailure.ExclusiveNotReady:
            return EndReason.FailedPrepare
        return EndReason.Refused
    if state == JobState.Succeeded or state == JobState.Failed:
        if job.result:
            var reason = job.result.value().reason
            if reason == ResultReason.WallLimit:
                return EndReason.WallLimit
            if reason == ResultReason.Memory or reason == ResultReason.HostMemory:
                return EndReason.Memory
            if reason == ResultReason.Cancelled:
                return EndReason.Cancelled
        return EndReason.Exited
    if state == JobState.Queued:
        return _queued_reason(job)
    # Placed, starting or running with a cancel asked for: the stop is what
    # ends it.
    return EndReason.Cancelled


def free_allocation[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, freed: Freed
) raises JobStoreError -> AllocationRecord:
    """Frees the allocation of the job `id` because `freed` (design section
    6.2): booked or releasing becomes freed in one commit, with the reason the
    job's end gives it. An allocation already freed is returned as it is,
    unwritten: the first reason stands.

    A host's confirmation frees only an allocation whose job has ended, was
    asked to cancel, or is queued again because a retry ended the attempt the
    allocation held, since a job still meant to run is not gone because its
    host stopped listing it; a provider's absence frees whatever the job's
    state (the job is then lost or retried, which its own path commits).

    Raises `JobStoreError.not_releasable` for a confirmation of a job that has
    neither ended nor been asked to cancel (nothing written); otherwise what
    `JobStore.free` raises."""
    var job = jobs.get_job(id)
    var reason = EndReason.HostAbsent
    if freed == Freed.HostConfirmed:
        if job:
            ref record = job.value()
            if not attempt_over(record) and not record.cancel_requested:
                raise JobStoreError.not_releasable(id.copy())
            reason = reason_of(record)
        else:
            # A job's row is deleted at its retention end while its allocation
            # stays as history; such a job ended long ago, and how is in no
            # row any longer.
            reason = EndReason.Exited
    var beside = HistoryBeside(job^)
    return jobs.free_with(id, reason, beside)


def answer_retired[
    S: Store, I: IdSource
](jobs: JobStore[S, I], host: HostId, id: JobId) raises JobStoreError:
    """Answers the host `host` retiring the job `id`.

    The host was told to stop a job it does not hold, and that answer counts as stopped and gone (design
    section 5.3, the cancel bullets, and section 8, row 38). When the job's
    live allocation is on `host`:

    - a job with a cancel intent that has not ended becomes cancelled and its
      allocation freed in one commit, so the host is not left booked and the
      job is never started after;
    - a job that has ended (a start timeout, say), or whose attempt there a
      retry ended, has its allocation freed, as on any confirmation.

    Anything else (an id the store does not know, an allocation freed or on
    another host, a job neither ended nor asked to cancel) is left as it is:
    nothing is revived or made.

    Raises what `cancel_and_free` and `free_allocation` raise."""
    var job = jobs.get_job(id)
    var allocation = jobs.get_allocation(id)
    if not job or not allocation:
        return
    ref held = allocation.value()
    if held.host != host or held.step == AllocationStep.Freed:
        return
    ref record = job.value()
    if attempt_over(record):
        _ = free_allocation(jobs, id, Freed.HostConfirmed)
    elif record.cancel_requested:
        cancel_and_free(jobs, record)


def cancel_and_free[
    S: Store, I: IdSource
](jobs: JobStore[S, I], job: JobRecord) raises JobStoreError:
    """Ends `job`, which has a cancel intent, as cancelled and frees its
    allocation in one commit, with the allocation's usage history row: the end
    of a job whose host holds no container for it (a start never delivered, a
    whole-host prepare that has ended).

    Raises what `JobStore.end_and_free_with` raises."""
    var beside = HistoryBeside(Optional[JobRecord](job.copy()))
    _ = jobs.end_and_free_with(
        job.id,
        JobEnd.cancelled(Optional[Int32](), Output()),
        EndReason.Cancelled,
        beside,
    )


def lose_on_absent[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises JobStoreError -> Optional[JobRecord]:
    """Answers the provider reading the host of the job `id`'s live allocation
    absent (design section 6.3): a job that has not ended becomes lost and its
    allocation is freed for `Freed.ProviderAbsent` in one commit, with the
    allocation's usage history row, whatever the job's cancel intent (lost
    wins: no host report exists, and the record keeps the intent). A job that
    has ended, one queued again whose previous attempt the allocation held, and
    one whose row was deleted at its retention end, keep what they have and
    only the allocation is freed. Returns the job this call made lost, if it
    made one.

    Raises what `JobStore.end_and_free_with` and `free_allocation` raise."""
    var job = jobs.get_job(id)
    if not job or attempt_over(job.value()):
        _ = free_allocation(jobs, id, Freed.ProviderAbsent)
        return Optional[JobRecord]()
    var beside = HistoryBeside(job.copy())
    var done = jobs.end_and_free_with(
        id, JobEnd.lost(), EndReason.HostAbsent, beside
    )
    # A job another writer ended between the read and the commit keeps that
    # end.
    var lost = Optional[JobRecord]()
    if done[0].state == JobState.Lost:
        lost = Optional[JobRecord](done[0].copy())
    return lost^
