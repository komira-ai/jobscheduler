# =============================================================================
# mark_fields.mojo: the bytes of a mark row (`mark/<id>`, `MarkRecord`).
#
# The port of crates/js-jobs/src/codec/mark_fields.rs: the same format byte and
# tag-length-value fields as a job or allocation row, with the tags below, and
# the same additive rules (B8): a tag this build does not know is carried, a
# known tag the row lacks reads as its default, and a format byte or an
# exclusion kind this build does not know is `DecodeError.newer()`.
#
# The exclusions are a map of host to a value of one kind byte (0 a back-off, 1
# a hard exclusion until an instant, 2 one for life) followed, for the first
# two, by the time it ends. The same encoding of a map of exclusions is the
# value of a job row's prepare bars (`whole_fields`).
#
# Differences from the Rust code:
# - The tags of the mark row are `MARK_JOB` and so on (Rust's `mark_tag::JOB`).
# - `exclusions_value` and `exclusions_of` are public (`whole_fields` uses them).
# - A time is a `StoreTime` of nanoseconds (see `core.mojo`).
# - `Exclusion` is the one of `js_jobs.states`; its kind byte is its `code()`.
# =============================================================================

from js_types import HostId

from .._ordered import OrderedMap
from ..error import JobStoreError
from ..record_rows import MarkRecord
from ..states import Exclusion
from .core import (
    Fields,
    Writer,
    list_value,
    pairs_of,
    text_bytes,
    text_of,
    time_bytes,
    time_of,
)
from .error import DecodeError
from .value_of import host_of, job_id_of

# The job (text).
comptime MARK_JOB: UInt16 = 1

# The held host (text).
comptime MARK_HOST: UInt16 = 2

# When the mark was made (time).
comptime MARK_MADE: UInt16 = 3

# When the host is expected to be drained at the latest (time).
comptime MARK_DEADLINE: UInt16 = 4

# The end of the host's tail when the mark was made (time).
comptime MARK_TAIL_END: UInt16 = 5

# The hosts the job may not mark (map of text to a kind byte and, but for a kind of 2, a time).
comptime MARK_EXCLUSIONS: UInt16 = 6

# Until when the mark waits for its host's hello (time).
comptime MARK_HELLO_BY: UInt16 = 7

# The kind byte of a back-off.
comptime _BACKOFF: UInt8 = 0

# The kind byte of a hard exclusion until an instant.
comptime _UNTIL: UInt8 = 1

# The kind byte of a hard exclusion for life.
comptime _FOR_LIFE: UInt8 = 2


def _exclusion(excluded: Exclusion) -> List[UInt8]:
    """The value of one exclusion: its kind byte, and the time it ends for a
    kind that ends."""
    var out = List[UInt8]()
    out.append(excluded.code())
    var ends = excluded.ends()
    if ends:
        out.extend(time_bytes(ends.value()))
    return out^


def _exclusion_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> Exclusion:
    """The exclusion a value holds: a kind this build does not know is a later
    build's."""
    if len(value) == 0:
        raise DecodeError.bad_length(tag)
    var kind = value[0]
    var rest = List[UInt8](value[1:])
    if kind == _BACKOFF:
        return Exclusion.backoff(time_of(tag, rest))
    if kind == _UNTIL:
        return Exclusion.until(time_of(tag, rest))
    if kind == _FOR_LIFE:
        if len(rest) == 0:
            return Exclusion.for_life()
        raise DecodeError.bad_length(tag)
    raise DecodeError.newer()


def exclusions_value(exclusions: OrderedMap[HostId, Exclusion]) -> List[UInt8]:
    """The value of a map of exclusions: the host and the exclusion's value in
    turn, in key order."""
    var items = List[List[UInt8]]()
    for i in range(len(exclusions)):
        items.append(text_bytes(exclusions.key_at(i).as_str()))
        items.append(_exclusion(exclusions.value_at(i)))
    return list_value(items)


def exclusions_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedMap[HostId, Exclusion]:
    """The exclusions of a row. `BadValue` for a host twice or a malformed map,
    `NotUtf8` for a host that is not UTF-8, `BadLength` or `BadValue` for an
    exclusion that is not one, `Newer` for a kind this build does not know."""
    var pairs = pairs_of(tag, value)
    var by_name = OrderedMap[String, Exclusion]()
    for i in range(len(pairs)):
        var host = text_of(tag, pairs[i].key)
        var excluded = _exclusion_of(tag, pairs[i].value)
        _ = by_name.insert(host^, excluded^)
    if len(by_name) != len(pairs):
        raise DecodeError.bad_value(tag)
    var out = OrderedMap[HostId, Exclusion]()
    for i in range(len(by_name)):
        var host = host_of(tag, text_bytes(by_name.key_at(i)))
        _ = out.insert(host^, by_name.value_at(i))
    return out^


def encode_mark(mark: MarkRecord) raises JobStoreError -> List[UInt8]:
    """The row of `mark`. Raises `JobStoreError.too_large` when a field is over
    4 GiB."""
    var row = Writer()
    row.put_text(MARK_JOB, mark.job.as_str())
    row.put_text(MARK_HOST, mark.host.as_str())
    row.put_time(MARK_MADE, mark.made)
    row.put_time(MARK_DEADLINE, mark.deadline)
    row.put_opt_time(MARK_TAIL_END, mark.tail_end)
    row.put(MARK_EXCLUSIONS, exclusions_value(mark.exclusions))
    row.put_opt_time(MARK_HELLO_BY, mark.hello_by)
    return row.finish(mark.carried)


def decode_mark(row: List[UInt8]) raises DecodeError -> MarkRecord:
    """The mark a row holds. `Newer` for a row a later build wrote; another
    `DecodeError` for one that does not parse."""
    var fields = Fields.of(row)
    var job = job_id_of(MARK_JOB, fields.need_raw(MARK_JOB))
    var host = host_of(MARK_HOST, fields.need_raw(MARK_HOST))
    var made = fields.need_time(MARK_MADE)
    var deadline = fields.need_time(MARK_DEADLINE)
    var tail_end = fields.opt_time(MARK_TAIL_END)
    var exclusions = OrderedMap[HostId, Exclusion]()
    var raw = fields.take_raw(MARK_EXCLUSIONS)
    if raw:
        exclusions = exclusions_of(MARK_EXCLUSIONS, raw.value())
    var hello_by = fields.opt_time(MARK_HELLO_BY)
    return MarkRecord(
        job=job^,
        host=host^,
        made=made,
        deadline=deadline,
        tail_end=tail_end,
        exclusions=exclusions^,
        hello_by=hello_by,
        carried=fields.carried(),
    )
