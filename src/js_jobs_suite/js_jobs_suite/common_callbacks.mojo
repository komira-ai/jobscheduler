# =============================================================================
# common_callbacks.mojo: the helpers of the callback checks that other check
# files use.
#
# The port of the `pub(super)` items of crates/js-jobs/src/suite/callbacks.rs
# that callback_claims.rs and callback_rows.rs import: `ended_at`,
# `queue_callback`, `due_callback`, `callback_row`, `put_callback_row` and
# `due_entries`. Its `now` and `after` are the ones of common_marks.mojo
# (the same functions); import them from there.
# =============================================================================

from js_jobs.callback_record import CallbackRecord
from js_jobs.codec.callback_fields import decode_callback, encode_callback
from js_jobs.keys import CALLBACK_DUE, callback as callback_key
from js_jobs.record_rows import JobRecord
from js_state import Entry, StoreTime
from js_state_conformance import Backend
from js_types import JobId

from .fixtures import callback_spec
from .harness import Rig


def ended_at[B: Backend](rig: Rig[B], id: JobId) raises -> StoreTime:
    """When the job `id` ended."""
    var job: Optional[JobRecord]
    try:
        job = rig.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))
    if job is None:
        raise Error("recorded")
    if job.value().ended_at is None:
        raise Error("ended")
    return job.value().ended_at.value()


def queue_callback[B: Backend](rig: Rig[B], text: String) raises -> JobId:
    """Records the queued job `text` with `callback_spec`."""
    return rig.queue_spec(text, callback_spec())


def due_callback[B: Backend](rig: Rig[B], text: String) raises -> JobId:
    """Records the job `text` with `callback_spec` and ends it by a cancel
    while it is queued, so its callback is due now."""
    var id = queue_callback(rig, text)
    try:
        _ = rig.jobs.request_cancel(id)
    except e:
        raise Error("a queued job's cancel: " + String(e))
    return id^


def callback_row[B: Backend](rig: Rig[B], id: JobId) raises -> CallbackRecord:
    """The callback row of the job `id`."""
    var row = rig.raw(callback_key(id))
    if row is None:
        raise Error("a callback row")
    try:
        return decode_callback(row.value().value)
    except e:
        raise Error("a callback row this build reads: " + String(e))


def put_callback_row[
    B: Backend
](rig: Rig[B], callback: CallbackRecord) raises:
    """Writes `callback` as its job's callback row, past the job store."""
    var bytes: List[UInt8]
    try:
        bytes = encode_callback(callback)
    except e:
        raise Error("encodes: " + String(e))
    rig.put_raw(callback_key(callback.job), bytes)


def due_entries[B: Backend](rig: Rig[B]) raises -> List[String]:
    """The keys of every due entry of a callback, in order."""
    var rows: List[Entry]
    try:
        rows = rig.store[].scan_prefix(String(CALLBACK_DUE))
    except e:
        raise Error("reachable: " + String(e))
    var keys = List[String]()
    for i in range(len(rows)):
        keys.append(rows[i].key.copy())
    return keys^
