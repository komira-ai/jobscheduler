# =============================================================================
# common_marks.mojo: the helpers of the mark checks that other check files use.
#
# The port of the `pub(super)` items of crates/js-jobs/src/suite/marks.rs:
# `now`, `after`, `full_mark`, `marked`, `rewrite` and `state_of`; `now` and
# `after` are also the ones callbacks.rs defines for itself (the two are the
# same function), so the checks of callbacks import them from here too.
#
# Differences from the Rust code:
# - `rewrite` builds a `Hook` (hooks.mojo): the row's bytes are read when it is
#   built, as Rust's does, and the hook puts them back, `Cond::Any`, when it
#   runs.
# - `now` and `after` take a `UInt64` of seconds and answer a `StoreTime`;
#   `after`'s first parameter is `start` (`from` is a Mojo keyword).
# - `marked` answers a `Tuple[JobId, MarkRecord]`.
# =============================================================================

from js_jobs.ids import IdSource
from js_jobs.record_rows import JobRecord, MarkRecord
from js_jobs.states import Exclusion, JobState
from js_jobs.store.job_store import JobStore
from js_jobs._ordered import OrderedMap
from js_state import Store, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId

from .fixtures import host, secs, whole_host_spec
from .harness import Rig
from .hooks import Hook


def now[B: Backend](rig: Rig[B]) raises -> StoreTime:
    """The store's clock now, read through the interference
    (`rig.store.now()`)."""
    try:
        return rig.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))


def after(start: StoreTime, seconds: UInt64) -> StoreTime:
    """`seconds` seconds after `start`."""
    return start.saturating_add(secs(seconds))


def full_mark[
    B: Backend
](rig: Rig[B], id: JobId, on: String) raises -> MarkRecord:
    """A mark of `id` on `on` made now, with every field set: a tail end, and
    an exclusion of each kind, two with ends."""
    var made = now(rig)
    var mark = MarkRecord.new(id.copy(), host(on), made, after(made, 600))
    mark.tail_end = Optional[StoreTime](after(made, 300))
    var exclusions = OrderedMap[HostId, Exclusion]()
    _ = exclusions.insert(host("host-x"), Exclusion.backoff(after(made, 700)))
    _ = exclusions.insert(host("host-y"), Exclusion.until(after(made, 800)))
    _ = exclusions.insert(host("host-z"), Exclusion.for_life())
    mark.exclusions = exclusions^
    return mark^


def marked[
    B: Backend
](rig: Rig[B], text: String) raises -> Tuple[JobId, MarkRecord]:
    """Records the queued whole-host job `text` and puts `full_mark` for it on
    `host-a`."""
    var id = rig.queue_spec(text, whole_host_spec())
    var mark = full_mark(rig, id, "host-a")
    try:
        mark = rig.jobs.put_mark(mark^)
    except e:
        raise Error("a queued whole-host job takes a mark: " + String(e))
    return Tuple[JobId, MarkRecord](id^, mark^)


def rewrite[B: Backend](rig: Rig[B], key: String) raises -> Hook:
    """A hook that rewrites the row `key` with the bytes it holds now: the
    same value at a new version, as any other writer's commit leaves it. The
    row must be there."""
    var row = rig.raw(key)
    if row is None:
        raise Error("written: the row " + key + " is absent")
    return Hook.put(key, row.value().value.copy())


def state_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> Optional[JobState]:
    """The state of the job `id` as stored; none when there is no such job."""
    var job: Optional[JobRecord]
    try:
        job = jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    if job is None:
        return Optional[JobState]()
    return Optional[JobState](job.value().state)
