# =============================================================================
# common_attempts.mojo: the helpers of the attempt checks that attempts.rs
# keeps for itself and attempts_run.rs (its `mod run`) uses.
#
# The port of the private functions of crates/js-jobs/src/suite/attempts.rs
# that attempts_run.rs imports with `use super::{..}`: `timed_out`,
# `retrying`, `place_and_run`, `running_spec`, `job_of`, `allocation_of`,
# `now_of`, `messages_of`, `submit` and `refused_as`; its `injected` is
# `common_whole.injected` (the same error). Both files of the port import them
# from here.
#
# Differences from the Rust code: `submit` answers whether the call recorded the
# job and raises the `JobStoreError` the call raised; `messages_of` answers a
# list of `MessageOf` (a message's kind and whether it was handed out), where
# Rust answers a vector of pairs; `refused_as` takes the refusal as a
# `RequeuedFor`.
# =============================================================================

from js_jobs.attempt import AttemptRecord
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.record import JobSpec
from js_jobs.record_rows import AllocationRecord, DispatchMessage, JobRecord
from js_jobs.states import (
    AttemptOutcome,
    DispatchKind,
    Exclusion,
    JobState,
    StartFailure,
)
from js_jobs.store.held import HeldRequeue, RequeuedFor
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs._ordered import OrderedMap
from js_state import Store, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId, RetryPolicy

from .common_whole import later
from .fixtures import full_spec, host, job_id, policy, share
from .harness import Rig


def timed_out() -> AttemptRecord:
    """The end of an attempt that failed to start for a cause of its host."""
    return AttemptRecord(
        outcome=AttemptOutcome.StartFailed,
        exit_code=Optional[Int32](),
        reason=None,
        start_failure=Optional[StartFailure](StartFailure.StartTimeout),
        start_failure_detail=Optional[String]("start-timeout"),
        usage=None,
    )


def retrying(max_attempts: UInt32) -> JobSpec:
    """The full spec with a retry policy of `max_attempts` attempts."""
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy](policy(max_attempts))
    return spec^


def place_and_run[B: Backend](rig: Rig[B], id: JobId) raises:
    """Places the queued job `id` on `host-a` and moves it to running, a second
    apart each."""
    try:
        _ = rig.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("a queued job is placed: " + String(e))
    rig.tick()
    try:
        _ = rig.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error("placed to starting: " + String(e))
    rig.tick()
    try:
        _ = rig.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error("starting to running: " + String(e))
    rig.tick()


def running_spec[
    B: Backend
](rig: Rig[B], text: String, spec: JobSpec) raises -> JobId:
    """Records the job `text` with `spec`, places it and moves it to
    running."""
    var id = rig.queue_spec(text, spec)
    place_and_run(rig, id)
    return id^


def job_of[B: Backend](rig: Rig[B], id: JobId) raises -> JobRecord:
    """The job `id` as stored."""
    var job: Optional[JobRecord]
    try:
        job = rig.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    if job is None:
        raise Error("the job is recorded")
    return job.take()


def allocation_of[B: Backend](rig: Rig[B], id: JobId) raises -> AllocationRecord:
    """The allocation of the job `id` as stored."""
    var allocation: Optional[AllocationRecord]
    try:
        allocation = rig.jobs.get_allocation(id)
    except e:
        raise Error("reads: " + String(e))
    if allocation is None:
        raise Error("the job has an allocation")
    return allocation.take()


def now_of[B: Backend](rig: Rig[B]) raises -> StoreTime:
    """The store's clock now."""
    try:
        return rig.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))


@fieldwise_init
struct MessageOf(Copyable, Movable, Equatable, Writable):
    """One message queued on `host-a` for a job: its kind and whether it was
    handed out (Rust's `(DispatchKind, bool)`)."""

    # The message's kind.
    var kind: DispatchKind
    # Whether a server handed it out.
    var handed_out: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.handed_out == other.handed_out

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(<kind>, <handed out>)`."""
        writer.write("(", self.kind, ", ", self.handed_out, ")")


def messages_of[B: Backend](rig: Rig[B], id: JobId) raises -> List[MessageOf]:
    """The messages queued on `host-a` for the job `id`: each one's kind and
    whether it was handed out."""
    var queue: List[DispatchMessage]
    try:
        queue = rig.jobs.dispatch_queue(host("host-a"))
    except e:
        raise Error("reads the queue: " + String(e))
    var out = List[MessageOf]()
    for i in range(len(queue)):
        if queue[i].job == id:
            out.append(MessageOf(queue[i].kind, queue[i].claimed_by is not None))
    return out^


def submit[
    B: Backend
](rig: Rig[B], id: JobId, spec: JobSpec) raises JobStoreError -> Bool:
    """A submit of the job `id` with `spec`: whether this call recorded it."""
    var inserted = rig.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=spec.copy(),
            priority=0,
            client=None,
        )
    )
    return inserted.created


def refused_as[
    B: Backend
](rig: Rig[B], refused: RequeuedFor) raises -> HeldRequeue:
    """The requeue of a refused start the checks below make: `host-a` barred
    for an hour beside a bar for life on `host-x`."""
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(host("host-a"), Exclusion.until(later(rig, 3600)))
    _ = bars.insert(host("host-x"), Exclusion.for_life())
    return HeldRequeue(refused, bars^, None)
