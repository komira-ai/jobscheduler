# =============================================================================
# placement_support.mojo: the calls the placement checks make, each answering
# the value the Rust checks `expect` or the error the call refused with.
#
# Not a port of one Rust item: crates/js-jobs/src/suite/placement.rs calls
# `JobStore` and unwraps the answer in place with `.expect(..)`, and compares
# the whole `Result` with `assert_eq!`. A Mojo typed error cannot be compared
# as a `Result`, so each call has two forms here: one that raises an `Error`
# with the refused error in its text, and one (named `*_error`) that answers
# the error the call raised, or nothing when it succeeded.
#
# Differences from the Rust code: none beyond the above. `error_of` is what
# `assert_eq!(call, Err(error))` compares: `Optional[JobStoreError]` against
# `Optional(error)` with `expect_opt_eq` (say.mojo).
# =============================================================================

from js_state import Store

from js_types import HostId, JobId

from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.record import Booked, HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import EndReason
from js_jobs.store.job_store import JobStore


def place_of[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, at: HostId, booked: Booked
) raises -> Tuple[JobRecord, AllocationRecord]:
    """Places the queued job `id` on `at`, booking `booked`; raises `placed:`
    and the error when it is refused."""
    try:
        return jobs.place(id, at.copy(), booked)
    except e:
        raise Error("placed: " + String(e))


def place_error[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, at: HostId, booked: Booked
) -> Optional[JobStoreError]:
    """The error a placement of `id` on `at` refused with; nothing when it
    placed."""
    try:
        _ = jobs.place(id, at.copy(), booked)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def requeue_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Tuple[JobRecord, AllocationRecord]:
    """Requeues the job `id` after its whole-host prepare failed; raises
    `requeued:` and the error when it is refused."""
    try:
        return jobs.requeue_failed_prepare(id)
    except e:
        raise Error("requeued: " + String(e))


def requeue_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) -> Optional[JobStoreError]:
    """The error a requeue of `id` refused with; nothing when it requeued."""
    try:
        _ = jobs.requeue_failed_prepare(id)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def end_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, end: JobEnd) raises:
    """Ends the job `id` as `end` says; raises `ends:` and the error when it is
    refused."""
    try:
        _ = jobs.end_job(id, end)
    except e:
        raise Error("ends: " + String(e))


def free_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, reason: EndReason) raises -> AllocationRecord:
    """Frees the allocation of the job `id`; raises `frees:` and the error when
    it is refused."""
    try:
        return jobs.free(id, reason)
    except e:
        raise Error("frees: " + String(e))


def job_of_id[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> JobRecord:
    """The stored job `id`, which must be there."""
    var found: Optional[JobRecord]
    try:
        found = jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    if found is None:
        raise Error("present")
    return found.take()


def allocation_of_id[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Optional[AllocationRecord]:
    """The stored allocation of the job `id`, if there is one."""
    try:
        return jobs.get_allocation(id)
    except e:
        raise Error("reads: " + String(e))


def booked_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], at: HostId) raises -> HostBooking:
    """What the live allocations on `at` book; raises `reads:` and the error
    when the sum is refused."""
    try:
        return jobs.booked_on(at)
    except e:
        raise Error("reads: " + String(e))


def booked_error[
    S: Store, I: IdSource
](jobs: JobStore[S, I], at: HostId) -> Optional[JobStoreError]:
    """The error the sum of what `at` books refused with; nothing when it
    answered."""
    try:
        _ = jobs.booked_on(at)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()
