# =============================================================================
# queue_fields.mojo: the fields a job's queue status adds to its row
# (`docs/design/queue-status.md`, section 5), with the same additive rules (B8)
# as every other field: a row that lacks one reads as its default, and one at
# its default is not written, so the row of a job nothing was recorded of has
# the bytes it had before.
#
# Port of crates/js-jobs/src/codec/queue_fields.rs.
#
# The code (`JOB_QUEUE_CODE`) is one byte, the detail text, the time the code
# last changed a time, the attempts and the dropped events each a `u32`. The
# events (`JOB_QUEUE_EVENTS`) are a list, each item itself a list of its time,
# its kind byte, its detail and, when it names one, its host. A code or kind
# byte this build does not know reads as unspecified rather than refusing the
# row: the status is derived again on the next pass, and a row refused would
# hide the job from this build.
#
# Differences from the Rust code:
# - The tags of Rust's `job_queue_tag` module are module-level `comptime`s
#   named `JOB_QUEUE_*`.
# - The code and kind bytes are the numbers of `QueueCode` and `JobEventKind`
#   in js_types (`_v`), which are the numbers Rust writes.
# - `Fields.opt` with a closure is `take_raw` followed by the reader.
# =============================================================================

from js_types import HostId, JobEventKind, QueueCode

from ..queue import JobEvent, QueueTrail
from .core import (
    Fields,
    Writer,
    byte_of,
    items_of,
    list_value,
    text_bytes,
    text_of,
    time_bytes,
    time_of,
)
from .error import DecodeError
from .value_of import host_of

# The queue code (u8).
comptime JOB_QUEUE_CODE: UInt16 = 48
# The code's detail (text).
comptime JOB_QUEUE_DETAIL: UInt16 = 49
# When the code last changed (time).
comptime JOB_QUEUE_SINCE: UInt16 = 50
# The placement attempts (u32).
comptime JOB_QUEUE_ATTEMPTS: UInt16 = 51
# The newest events (list of lists: time, kind byte, detail, and the host when
# named).
comptime JOB_QUEUE_EVENTS: UInt16 = 52
# The events dropped to keep the bound (u32).
comptime JOB_QUEUE_DROPPED_EVENTS: UInt16 = 53


def _code_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> QueueCode:
    """The code of a byte; one this build does not know is unspecified."""
    var byte = byte_of(tag, value)
    if byte >= 1 and byte <= 7:
        return QueueCode(_v=byte)
    return QueueCode.Unspecified


def _kind_of(byte: UInt8) -> JobEventKind:
    """The kind of a byte; one this build does not know is unspecified."""
    if byte >= 1 and byte <= 8:
        return JobEventKind(_v=byte)
    return JobEventKind.Unspecified


def _event_value(event: JobEvent) -> List[UInt8]:
    """The value of one event."""
    var parts = List[List[UInt8]]()
    parts.append(time_bytes(event.at))
    var kind = List[UInt8]()
    kind.append(event.kind._v)
    parts.append(kind^)
    parts.append(text_bytes(event.detail))
    if event.host:
        parts.append(text_bytes(event.host.value().as_str()))
    return list_value(parts)


def _event_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> JobEvent:
    """The event an item holds: its time, kind and detail, and its host when
    it has four parts."""
    var parts = items_of(tag, item)
    if len(parts) != 3 and len(parts) != 4:
        raise DecodeError.bad_value(tag)
    var at = time_of(tag, parts[0])
    var kind = _kind_of(byte_of(tag, parts[1]))
    var detail = text_of(tag, parts[2])
    var host = Optional[HostId]()
    if len(parts) == 4:
        host = Optional[HostId](host_of(tag, parts[3]))
    return JobEvent(at=at, kind=kind, detail=detail^, host=host^)


def _events_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> List[JobEvent]:
    """The events of a list value."""
    var items = items_of(tag, value)
    var events = List[JobEvent]()
    for i in range(len(items)):
        events.append(_event_of(tag, items[i]))
    return events^


def put_job(mut row: Writer, trail: QueueTrail):
    """Writes the queue fields of `trail` that are not at their default."""
    if not (trail.code() == QueueCode.Unspecified):
        var byte = List[UInt8]()
        byte.append(trail.code()._v)
        row.put(JOB_QUEUE_CODE, byte^)
    if trail.detail().byte_length() > 0:
        row.put_text(JOB_QUEUE_DETAIL, trail.detail())
    row.put_opt_time(JOB_QUEUE_SINCE, trail.since())
    if UInt32(trail.attempts()) > 0:
        row.put_u32(JOB_QUEUE_ATTEMPTS, UInt32(trail.attempts()))
    var events = trail.events()
    if len(events) > 0:
        var values = List[List[UInt8]]()
        for i in range(len(events)):
            values.append(_event_value(events[i]))
        row.put_list(JOB_QUEUE_EVENTS, values)
    if UInt32(trail.dropped_events()) > 0:
        row.put_u32(JOB_QUEUE_DROPPED_EVENTS, UInt32(trail.dropped_events()))


def take_job(mut fields: Fields) raises DecodeError -> QueueTrail:
    """The queue trail of a job row: the default when it has none of the
    fields."""
    var code = QueueCode.Unspecified
    var raw_code = fields.take_raw(JOB_QUEUE_CODE)
    if raw_code:
        code = _code_of(JOB_QUEUE_CODE, raw_code.value())
    var detail = String()
    var found_detail = fields.opt_text(JOB_QUEUE_DETAIL)
    if found_detail:
        detail = found_detail.value()
    var since = fields.opt_time(JOB_QUEUE_SINCE)
    var attempts = UInt32(0)
    var found_attempts = fields.opt_u32(JOB_QUEUE_ATTEMPTS)
    if found_attempts:
        attempts = found_attempts.value()
    var events = List[JobEvent]()
    var raw_events = fields.take_raw(JOB_QUEUE_EVENTS)
    if raw_events:
        events = _events_of(JOB_QUEUE_EVENTS, raw_events.value())
    var dropped = UInt32(0)
    var found_dropped = fields.opt_u32(JOB_QUEUE_DROPPED_EVENTS)
    if found_dropped:
        dropped = found_dropped.value()
    return QueueTrail.of_row(code, detail^, since, attempts, events^, dropped)
