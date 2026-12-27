# =============================================================================
# dispatch_fields.mojo: the bytes of a dispatch message row.
#
# The port of crates/js-jobs/src/codec/dispatch_fields.rs: the row
# `dispatch/<host>/<seq>` (`DispatchMessage`) has the same format byte and
# tag-length-value fields as a job or allocation row, with the `DISPATCH_*`
# tags, and the same additive rules (B8): a tag this build does not know is
# carried, an optional tag the row lacks (the start body, the claim) reads as
# none, and a format byte or a kind this build does not know is `Newer`.
#
# The start body is the agent's own `JobStartSpec` as the agent protocol writes
# it (JSON), whose fields change only additively too: a field a later build adds
# is ignored here, as an agent ignores it.
#
# Differences from the Rust code:
# - Rust's tag module `dispatch_tag` is the constants `DISPATCH_*`.
# - The start body is `JobStartSpec.encode()` of js_wire (compact JSON, the
#   members in the type's order, defaults left out), the bytes serde_json writes
#   for the Rust type; it is read with js_wire's `parse_document_bytes`
#   (text that is not UTF-8 is refused, as `serde_json::from_slice` does) and
#   `JobStartSpec.from_json`. Any failure is `BadValue` of the start's tag.
# - `DispatchKind` is the js-jobs type of states.mojo, not the wire's.
# =============================================================================

from js_wire import JobStartSpec
from js_wire.codec import parse_document_bytes

from ..error import JobStoreError
from ..record_rows import DispatchMessage
from ..states import DispatchKind
from .core import Carried, Fields, Writer, byte_of, text_bytes
from .error import DecodeError
from .value_of import allocation_id_of, host_of, job_id_of


# The tags of a dispatch message row.

# Start or stop (u8: 1 a start, 2 a stop).
comptime DISPATCH_KIND: UInt16 = 1
# The job (text).
comptime DISPATCH_JOB: UInt16 = 2
# The allocation id (16 bytes).
comptime DISPATCH_ALLOCATION_ID: UInt16 = 3
# The host (text).
comptime DISPATCH_HOST: UInt16 = 4
# When it was queued (time).
comptime DISPATCH_QUEUED_AT: UInt16 = 5
# The start body (JSON of the agent protocol's job start).
comptime DISPATCH_START: UInt16 = 6
# The server that last handed it out (text).
comptime DISPATCH_CLAIMED_BY: UInt16 = 7
# Until when the last hand-out holds it (time).
comptime DISPATCH_CLAIM_UNTIL: UInt16 = 8

# The kind byte of a start.
comptime _START: UInt8 = 1
# The kind byte of a stop.
comptime _STOP: UInt8 = 2


def _kind_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> DispatchKind:
    """The kind a byte holds: a byte this build does not know is a later
    build's."""
    var byte = byte_of(tag, value)
    if byte == _START:
        return DispatchKind.Start
    if byte == _STOP:
        return DispatchKind.Stop
    raise DecodeError.newer()


def _start_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> JobStartSpec:
    """The start body a value holds."""
    try:
        return JobStartSpec.from_json(parse_document_bytes(value))
    except:
        raise DecodeError.bad_value(tag)


def encode_dispatch(message: DispatchMessage) raises JobStoreError -> List[UInt8]:
    """The row of `message`. Raises `JobStoreError.too_large` when a field is
    over 4 GiB."""
    var row = Writer()
    var kind = _STOP
    if message.kind == DispatchKind.Start:
        kind = _START
    row.put_u8(DISPATCH_KIND, kind)
    row.put_text(DISPATCH_JOB, message.job.as_str())
    row.put(DISPATCH_ALLOCATION_ID, message.allocation_id.bits())
    row.put_text(DISPATCH_HOST, message.host.as_str())
    row.put_time(DISPATCH_QUEUED_AT, message.queued_at)
    if message.start:
        row.put(DISPATCH_START, text_bytes(message.start.value().encode()))
    row.put_opt_text(DISPATCH_CLAIMED_BY, message.claimed_by)
    row.put_opt_time(DISPATCH_CLAIM_UNTIL, message.claim_until)
    return row.finish(message.carried)


def decode_dispatch(row: List[UInt8]) raises DecodeError -> DispatchMessage:
    """The dispatch message a row holds. `Newer` for a row a later build wrote;
    another `DecodeError` for one that does not parse."""
    var fields = Fields.of(row)
    var kind = _kind_of(DISPATCH_KIND, fields.need_raw(DISPATCH_KIND))
    var job = job_id_of(DISPATCH_JOB, fields.need_raw(DISPATCH_JOB))
    var allocation_id = allocation_id_of(
        DISPATCH_ALLOCATION_ID, fields.need_raw(DISPATCH_ALLOCATION_ID)
    )
    var host = host_of(DISPATCH_HOST, fields.need_raw(DISPATCH_HOST))
    var queued_at = fields.need_time(DISPATCH_QUEUED_AT)
    var start = Optional[JobStartSpec]()
    var raw_start = fields.take_raw(DISPATCH_START)
    if raw_start:
        start = Optional[JobStartSpec](_start_of(DISPATCH_START, raw_start.value()))
    var claimed_by = fields.opt_text(DISPATCH_CLAIMED_BY)
    var claim_until = fields.opt_time(DISPATCH_CLAIM_UNTIL)
    return DispatchMessage(
        kind=kind,
        job=job^,
        allocation_id=allocation_id,
        host=host^,
        queued_at=queued_at,
        start=start^,
        claimed_by=claimed_by^,
        claim_until=claim_until,
        carried=fields.carried(),
    )
