# =============================================================================
# callback_fields.mojo: the bytes of a job's completion callback.
#
# The port of crates/js-jobs/src/codec/callback_fields.rs
# (docs/design/job-retry-and-completion-callback.md, sections 5.2 and 5.5), with
# the same additive rules (B8) as every other field: the field
# `JOB_CALLBACK_CALLBACK` of a job row, and the row `callback/<job id>`
# (`CallbackRecord`), whose tags are the `CALLBACK_*` constants.
#
# The job row's field is a list of three items: the URL (text), the SHA-256 of
# the signing key (32 bytes) and the deadline in seconds (four bytes, or empty
# when the job names none). It is written only for a job that asks for a
# callback, and it never holds the key: a record whose callback holds its key is
# written with the key's digest in its place. A build from before the field
# carries it into its next write of the row (`Carried`).
#
# The callback row holds the key itself until the delivery ends, and the
# delivery's state as a byte (0 armed, 1 pending, 2 delivered, 3 expired, 4
# abandoned). A state or a failure class this build does not know is `Newer`, as
# an enum value of a job row is.
#
# Differences from the Rust code:
# - Rust's tag modules (`job_callback_tag`, `callback_tag`) are constants named
#   `JOB_CALLBACK_*` and `CALLBACK_*`.
# - Rust's `Fields::opt` and `need` closures are the typed methods of `Fields`
#   or `take_raw` followed by a reader, run in Rust's order.
# - The three copies of `u32_of` of the Rust codec are the one in `core`.
# - A deadline of the job's callback is a `UInt32` of seconds, as in Rust.
# =============================================================================

from js_types import FailureClass, SigningKey

from ..callback import CallbackKey, CallbackState, JobCallback, KeyDigest
from ..callback_record import CallbackRecord
from ..error import JobStoreError
from ..ids import InstanceId
from .core import (
    Carried,
    Fields,
    Writer,
    be_u32,
    byte_of,
    items_of,
    list_value,
    text_bytes,
    text_of,
    u32_of,
)
from .error import DecodeError
from .value_of import job_id_of


# The tag the callback adds to a job row, after the history key's 66 and the 67
# the job's retry policy takes.

# The job's callback (a list: URL, key digest, deadline).
comptime JOB_CALLBACK_CALLBACK: UInt16 = 68

# The tags of a callback row.

# The job (text).
comptime CALLBACK_JOB: UInt16 = 1
# The URL (text).
comptime CALLBACK_URL: UInt16 = 2
# The signing key (32 to 64 bytes); absent once the delivery ended.
comptime CALLBACK_KEY: UInt16 = 3
# The `webhook-id` (text).
comptime CALLBACK_WEBHOOK_ID: UInt16 = 4
# The deadline the job asked for, in seconds (u32).
comptime CALLBACK_DEADLINE_SECONDS: UInt16 = 5
# The state (u8).
comptime CALLBACK_STATE: UInt16 = 6
# How many calls were tried (u32).
comptime CALLBACK_TRIES: UInt16 = 7
# When the next call is due (time).
comptime CALLBACK_NEXT_TRY_AT: UInt16 = 8
# Until when the server keeps trying (time).
comptime CALLBACK_DEADLINE_AT: UInt16 = 9
# When the last call was tried (time).
comptime CALLBACK_LAST_TRY_AT: UInt16 = 10
# The class of the last failed try (u8: 0 refused address, 1 failed).
comptime CALLBACK_LAST_FAILURE: UInt16 = 11
# When the receiver answered 2xx (time).
comptime CALLBACK_DELIVERED_AT: UInt16 = 12
# The instance whose claim holds the row (text).
comptime CALLBACK_CLAIMED_BY: UInt16 = 13
# Until when that claim holds it (time).
comptime CALLBACK_CLAIM_UNTIL: UInt16 = 14


def put_spec(mut row: Writer, callback: Optional[JobCallback]):
    """Puts `callback` in a job row, with its key's digest in place of the key;
    nothing for a job without one."""
    if not callback:
        return
    var spec = callback.value().copy()
    var deadline = List[UInt8]()
    if spec.deadline_seconds:
        deadline = be_u32(spec.deadline_seconds.value())
    var items = List[List[UInt8]]()
    items.append(text_bytes(spec.url))
    items.append(spec.key.digest().bytes())
    items.append(deadline^)
    row.put(JOB_CALLBACK_CALLBACK, list_value(items))


def take_spec(mut fields: Fields) raises DecodeError -> Optional[JobCallback]:
    """The callback of a job row: none when the row lacks the field."""
    var raw = fields.take_raw(JOB_CALLBACK_CALLBACK)
    if not raw:
        return Optional[JobCallback]()
    return Optional[JobCallback](
        _callback_of(JOB_CALLBACK_CALLBACK, raw.value())
    )


def _callback_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> JobCallback:
    """The callback a job row's field holds: the digest's length is checked
    first, then the deadline, then the URL's text."""
    var items = items_of(tag, value)
    if len(items) != 3:
        raise DecodeError.bad_value(tag)
    if len(items[1]) != 32:
        raise DecodeError.bad_length(tag)
    var deadline_seconds = Optional[UInt32]()
    if len(items[2]) > 0:
        deadline_seconds = Optional[UInt32](u32_of(tag, items[2]))
    var url = text_of(tag, items[0])
    return JobCallback(
        url=url^,
        key=CallbackKey.Digest(KeyDigest(_bytes=items[1].copy())),
        deadline_seconds=deadline_seconds,
    )


def _state_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> CallbackState:
    """The state a byte holds; one this build does not know is a later
    build's."""
    var state = CallbackState.from_code(byte_of(tag, value))
    if not state:
        raise DecodeError.newer()
    return state.value()


def _class_code(class_: FailureClass) -> UInt8:
    """The byte of `class_`."""
    if class_ == FailureClass.RefusedAddress:
        return 0
    return 1


def _class_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> FailureClass:
    """The failure class a byte holds; one this build does not know is a later
    build's."""
    var code = byte_of(tag, value)
    if code == 0:
        return FailureClass.RefusedAddress
    if code == 1:
        return FailureClass.Failed
    raise DecodeError.newer()


def _key_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> SigningKey:
    """The signing key a value holds."""
    try:
        return SigningKey.new(value.copy())
    except:
        raise DecodeError.bad_value(tag)


def encode_callback(callback: CallbackRecord) raises JobStoreError -> List[UInt8]:
    """The row of `callback`. Raises `JobStoreError.too_large` when a field is
    over 4 GiB."""
    var row = Writer()
    row.put_text(CALLBACK_JOB, callback.job.as_str())
    row.put_text(CALLBACK_URL, callback.url)
    if callback.key:
        row.put(CALLBACK_KEY, callback.key.value().as_bytes())
    row.put_text(CALLBACK_WEBHOOK_ID, callback.webhook_id)
    if callback.deadline_seconds:
        row.put_u32(CALLBACK_DEADLINE_SECONDS, callback.deadline_seconds.value())
    row.put_u8(CALLBACK_STATE, callback.state.code())
    row.put_u32(CALLBACK_TRIES, callback.tries)
    row.put_opt_time(CALLBACK_NEXT_TRY_AT, callback.next_try_at)
    row.put_opt_time(CALLBACK_DEADLINE_AT, callback.deadline_at)
    row.put_opt_time(CALLBACK_LAST_TRY_AT, callback.last_try_at)
    if callback.last_failure:
        row.put_u8(CALLBACK_LAST_FAILURE, _class_code(callback.last_failure.value()))
    row.put_opt_time(CALLBACK_DELIVERED_AT, callback.delivered_at)
    if callback.claimed_by:
        row.put_text(CALLBACK_CLAIMED_BY, callback.claimed_by.value().as_str())
    row.put_opt_time(CALLBACK_CLAIM_UNTIL, callback.claim_until)
    return row.finish(callback.carried)


def decode_callback(row: List[UInt8]) raises DecodeError -> CallbackRecord:
    """The callback a row holds. `Newer` for a row a later build wrote; another
    `DecodeError` for a bad one."""
    var fields = Fields.of(row)
    var job = job_id_of(CALLBACK_JOB, fields.need_raw(CALLBACK_JOB))
    var url = fields.need_text(CALLBACK_URL)
    var key = Optional[SigningKey]()
    var raw_key = fields.take_raw(CALLBACK_KEY)
    if raw_key:
        key = Optional[SigningKey](_key_of(CALLBACK_KEY, raw_key.value()))
    var webhook_id = fields.need_text(CALLBACK_WEBHOOK_ID)
    var deadline_seconds = fields.opt_u32(CALLBACK_DEADLINE_SECONDS)
    var state = _state_of(CALLBACK_STATE, fields.need_raw(CALLBACK_STATE))
    var tries = UInt32(0)
    var raw_tries = fields.opt_u32(CALLBACK_TRIES)
    if raw_tries:
        tries = raw_tries.value()
    var next_try_at = fields.opt_time(CALLBACK_NEXT_TRY_AT)
    var deadline_at = fields.opt_time(CALLBACK_DEADLINE_AT)
    var last_try_at = fields.opt_time(CALLBACK_LAST_TRY_AT)
    var last_failure = Optional[FailureClass]()
    var raw_failure = fields.take_raw(CALLBACK_LAST_FAILURE)
    if raw_failure:
        last_failure = Optional[FailureClass](
            _class_of(CALLBACK_LAST_FAILURE, raw_failure.value())
        )
    var delivered_at = fields.opt_time(CALLBACK_DELIVERED_AT)
    var claimed_by = Optional[InstanceId]()
    var raw_by = fields.opt_text(CALLBACK_CLAIMED_BY)
    if raw_by:
        claimed_by = Optional[InstanceId](InstanceId(raw_by.value()))
    var claim_until = fields.opt_time(CALLBACK_CLAIM_UNTIL)
    return CallbackRecord(
        job=job^,
        url=url^,
        key=key^,
        webhook_id=webhook_id^,
        deadline_seconds=deadline_seconds,
        state=state,
        tries=tries,
        next_try_at=next_try_at,
        deadline_at=deadline_at,
        last_try_at=last_try_at,
        last_failure=last_failure,
        delivered_at=delivered_at,
        claimed_by=claimed_by^,
        claim_until=claim_until,
        carried=fields.carried(),
    )
