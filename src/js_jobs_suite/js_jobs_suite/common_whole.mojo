# =============================================================================
# common_whole.mojo: the helpers of the whole-host checks that other check
# files use.
#
# The port of the `pub(super)` items of crates/js-jobs/src/suite/whole.rs:
# `injected`, `later`, `engine_placement`, `placed_whole`, `requeue_with`,
# `history` and `queue_of` (attempt_rows, attempts, attempts_run, callbacks,
# dispatch, held and prepare use them).
#
# Differences from the Rust code:
# - `injected` is the error of a failed commit as `JobStoreError.store(
#   StoreError.failed(INJECTED))`; compare it with the error a call raised by
#   catching that call's `JobStoreError`.
# - `placed_whole` answers a `Tuple[JobId, JobRecord, AllocationRecord]`;
#   `history` answers the `List[Row]` of `js_jobs.Row`.
# - A `Duration` is a `UInt64` of nanoseconds: the prepare time of
#   `engine_placement` is `PREPARE_NS`.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import Exclusion
from js_jobs.store.jobs import Row
from js_jobs.store.whole import Placement
from js_jobs.store.whole_prepare import FailedPrepare
from js_jobs._ordered import OrderedMap
from js_state import StoreError, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId

from .fixtures import host, secs, whole_host_spec
from .harness import Rig
from .interfere import INJECTED

# How long the placements of these checks give the agent to report the host
# ready, in nanoseconds.
comptime PREPARE_NS: UInt64 = 600 * 1_000_000_000


def injected() -> JobStoreError:
    """The error an operation answers when its commit fails."""
    return JobStoreError.store(StoreError.failed(String(INJECTED)))


def later[B: Backend](rig: Rig[B], seconds: UInt64) raises -> StoreTime:
    """The store's clock `seconds` seconds on."""
    try:
        return rig.store[].now().saturating_add(secs(seconds))
    except e:
        raise Error("the store's clock: " + String(e))


def engine_placement() -> Placement:
    """The placement the engine makes of a whole-host job: `PREPARE_NS` to be
    ready, no wall limit of its own."""
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](PREPARE_NS)
    return placement^


def placed_whole[
    B: Backend
](rig: Rig[B], text: String) raises -> Tuple[JobId, JobRecord, AllocationRecord]:
    """Records the whole-host job `text` and places it on `host-a` with
    `engine_placement`."""
    var id = rig.queue_spec(text, whole_host_spec())
    try:
        var placed = rig.jobs.place_with(
            id, host("host-a"), Booked.whole_host(), engine_placement()
        )
        return Tuple[JobId, JobRecord, AllocationRecord](
            id^, placed[0].copy(), placed[1].copy()
        )
    except e:
        raise Error("a queued whole-host job is placed: " + String(e))


def requeue_with[
    B: Backend
](rig: Rig[B], count: UInt32) raises -> FailedPrepare:
    """A failed prepare that sends the job back to queued: `count` failures so
    far, the host barred with a back-off and another for life."""
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(host("host-a"), Exclusion.backoff(later(rig, 300)))
    _ = bars.insert(host("host-x"), Exclusion.for_life())
    return FailedPrepare(count, bars^, False, None)


def history(allocation: AllocationRecord) -> List[Row]:
    """The rows given beside a free: one per allocation, under
    `usage/ended-id/<job>`."""
    var value = List[UInt8]()
    value.extend(Span(String("ended").as_bytes()))
    var rows = List[Row]()
    rows.append(
        Row(String("usage/ended-id/") + allocation.job.as_str(), value^)
    )
    return rows^


def queue_of[B: Backend](rig: Rig[B]) raises -> List[JobId]:
    """The job ids of the queue, in order."""
    var queued: List[JobRecord]
    try:
        queued = rig.jobs.queued()
    except e:
        raise Error("reads the queue: " + String(e))
    var ids = List[JobId]()
    for i in range(len(queued)):
        ids.append(queued[i].id.copy())
    return ids^
