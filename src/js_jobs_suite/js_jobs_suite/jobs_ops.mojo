# =============================================================================
# jobs_ops.mojo: the calls of the job store that the checks of indexes,
# lifecycle, live_list and logs make, wrapped so that a refusal reads as the
# check's own failure, and the comparisons they share.
#
# Not a port of one Rust file: Rust's `.expect("..")` and `assert_eq!` on a
# `Result` are inline in crates/js-jobs/src/suite/{indexes,lifecycle,
# live_list,logs}.rs.
#
# Differences from the Rust code:
# - A call that Rust unwraps with `.expect(what)` is `<call>_ok(rig, name, what,
#   ..)`, which raises `"<name>: <what>: <error>"` when the store refuses it
#   (Rust panics with `<what>: <error>`, without the check's name).
# - A call whose refusal a check asserts is `<call>_err(rig, ..)`, which
#   answers the error the call raised, or nothing when it succeeded;
#   `expect_error` compares it with the error wanted.
# - `commit_past` is `rig.store.inner().txn(txn).expect("reachable")
#   .expect("..commits")`: a commit past the interference.
# =============================================================================

from js_jobs.codec.alloc_row import encode_allocation
from js_jobs.codec.job_row import encode_job
from js_jobs.error import JobStoreError
from js_jobs.record import HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import EndReason, JobState
from js_state import Outcome, Txn
from js_state_conformance import Backend
from js_types import HostId, JobId

from .harness import Rig
from .say import debug_list


def read_job[
    B: Backend
](rig: Rig[B], name: String, id: JobId) raises -> Optional[JobRecord]:
    """The job `id` as the store holds it (`rig.jobs.get_job(id)`)."""
    try:
        return rig.jobs.get_job(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def read_allocation[
    B: Backend
](rig: Rig[B], name: String, id: JobId) raises -> Optional[AllocationRecord]:
    """The allocation of the job `id` as the store holds it."""
    try:
        return rig.jobs.get_allocation(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def booked[
    B: Backend
](rig: Rig[B], name: String, what: String, on: HostId) raises -> HostBooking:
    """What the live allocations on `on` book; a refusal raises `what`."""
    try:
        return rig.jobs.booked_on(on)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def end_ok[
    B: Backend
](
    rig: Rig[B], name: String, what: String, id: JobId, end: JobEnd
) raises -> JobRecord:
    """Ends the job `id` with `end`; a refusal raises `what`."""
    try:
        return rig.jobs.end_job(id, end)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def end_err[
    B: Backend
](rig: Rig[B], id: JobId, end: JobEnd) -> Optional[JobStoreError]:
    """The error of ending the job `id` with `end`, or nothing when it
    ended."""
    try:
        _ = rig.jobs.end_job(id, end)
        return None
    except e:
        return Optional[JobStoreError](e^)


def free_ok[
    B: Backend
](
    rig: Rig[B], name: String, what: String, id: JobId, reason: EndReason
) raises -> AllocationRecord:
    """Frees the allocation of the job `id`; a refusal raises `what`."""
    try:
        return rig.jobs.free(id, reason)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def free_err[
    B: Backend
](rig: Rig[B], id: JobId, reason: EndReason) -> Optional[JobStoreError]:
    """The error of freeing the allocation of the job `id`, or nothing."""
    try:
        _ = rig.jobs.free(id, reason)
        return None
    except e:
        return Optional[JobStoreError](e^)


def release_ok[
    B: Backend
](rig: Rig[B], name: String, what: String, id: JobId) raises -> AllocationRecord:
    """Moves the allocation of the job `id` to releasing; a refusal raises
    `what`."""
    try:
        return rig.jobs.mark_releasing(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def release_err[
    B: Backend
](rig: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error of releasing the allocation of the job `id`, or nothing."""
    try:
        _ = rig.jobs.mark_releasing(id)
        return None
    except e:
        return Optional[JobStoreError](e^)


def cancel_ok[
    B: Backend
](rig: Rig[B], name: String, what: String, id: JobId) raises -> JobRecord:
    """Asks to cancel the job `id`; a refusal raises `what`."""
    try:
        return rig.jobs.request_cancel(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def cancel_err[
    B: Backend
](rig: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error of asking to cancel the job `id`, or nothing."""
    try:
        _ = rig.jobs.request_cancel(id)
        return None
    except e:
        return Optional[JobStoreError](e^)


def move_ok[
    B: Backend
](
    rig: Rig[B],
    name: String,
    what: String,
    id: JobId,
    expected: JobState,
    next: JobState,
) raises -> JobRecord:
    """Moves the job `id` from `expected` to `next`; a refusal raises
    `what`."""
    try:
        return rig.jobs.transition(id, expected, next)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def move_err[
    B: Backend
](
    rig: Rig[B], id: JobId, expected: JobState, next: JobState
) -> Optional[JobStoreError]:
    """The error of moving the job `id` from `expected` to `next`, or
    nothing."""
    try:
        _ = rig.jobs.transition(id, expected, next)
        return None
    except e:
        return Optional[JobStoreError](e^)


def requeue_err[
    B: Backend
](rig: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error of requeueing the job `id` after a failed prepare, or
    nothing."""
    try:
        _ = rig.jobs.requeue_failed_prepare(id)
        return None
    except e:
        return Optional[JobStoreError](e^)


def tick_ok[
    B: Backend
](rig: Rig[B], name: String, what: String) raises -> List[JobId]:
    """Runs the job store's tick; a refusal raises `what`. The ids it
    deleted."""
    try:
        return rig.jobs.tick()
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def expect_error(
    got: Optional[JobStoreError],
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(result, Err(want), "{name}: {what}")` of a call
    whose error `got` is (nothing when the call succeeded)."""
    if got is None:
        raise Error(
            name
            + ": "
            + what
            + " (left: Ok, right: Err("
            + String(want)
            + "))"
        )
    if not (got.value() == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: Err("
            + String(got.value())
            + "), right: Err("
            + String(want)
            + "))"
        )


def expect_strings(
    got: List[String], want: List[String], name: String, what: String
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two lists of
    strings."""
    var same = len(got) == len(want)
    if same:
        for i in range(len(got)):
            if got[i] != want[i]:
                same = False
                break
    if not same:
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(got)
            + ", right: "
            + debug_list(want)
            + ")"
        )


def sorted_ids(var ids: List[JobId]) -> List[JobId]:
    """`ids` in ascending order (`Vec::sort`)."""
    for i in range(1, len(ids)):
        var j = i
        while j > 0 and ids[j] < ids[j - 1]:
            var held = ids[j].copy()
            ids[j] = ids[j - 1].copy()
            ids[j - 1] = held^
            j -= 1
    return ids^


def commit_past[
    B: Backend
](rig: Rig[B], name: String, var txn: Txn, what: String) raises:
    """Commits `txn` on the wrapped store, past the interference, and raises
    `what` unless it commits."""
    var inner = rig.store[].inner()
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](inner[].txn(txn^))
    except e:
        raise Error(name + ": the store is reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error(name + ": " + what)


def job_bytes(name: String, record: JobRecord) raises -> List[UInt8]:
    """The row of `record` (`encode_job(..).expect("encodes")`)."""
    try:
        return encode_job(record)
    except e:
        raise Error(name + ": encodes: " + String(e))


def allocation_bytes(
    name: String, record: AllocationRecord
) raises -> List[UInt8]:
    """The row of `record` (`encode_allocation(..).expect("encodes")`)."""
    try:
        return encode_allocation(record)
    except e:
        raise Error(name + ": encodes: " + String(e))
