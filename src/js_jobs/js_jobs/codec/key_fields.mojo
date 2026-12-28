# =============================================================================
# key_fields.mojo: the fields that name a job's work.
#
# The port of crates/js-jobs/src/codec/key_fields.rs: a job's labels (tag 20,
# `JOB_LABELS`, a map) and its history key (`HISTORY_KEY`, text), with the same
# additive rules (B8) as every other field.
#
# The history key is written only for a job that sends one, so the row of a job
# that sends none has the bytes a build before the field wrote, and a row
# without the tag reads as none. A build from before the tag skips it as it
# skips any tag it does not know and carries it into its next write of the row
# (`Carried`); it sizes the job by its labels alone. A value that is not a
# `HistoryKey` (empty, over 512 bytes, or a byte outside printable ASCII) is
# `DecodeError.bad_value`, as a refused label is.
#
# Differences from the Rust code:
# - The history key's tag is `HISTORY_KEY` (Rust's `job_key_tag::HISTORY_KEY`).
# - `Labels` has no iterator: its keys are read with `keys()` and `get`.
# =============================================================================

from js_types import HistoryKey, Labels, RESERVED_PREFIX, ReservedKey, TextMap

from .._ordered import OrderedMap
from .core import Fields, Writer, text_map_of, text_of
from .error import DecodeError
from .tags import JOB_LABELS

# The job's history key (text, 1 to 512 bytes of printable ASCII).
comptime HISTORY_KEY: UInt16 = 66


def put(
    mut row: Writer, labels: Labels, history_key: Optional[HistoryKey]
):
    """Puts `labels` and `history_key` in `row`: the labels always (an empty
    map when there are none), the history key only when the job names one."""
    var pairs = OrderedMap[String, String]()
    var keys = labels.keys()
    for i in range(len(keys)):
        var value = labels.get(keys[i])
        _ = pairs.insert(keys[i].copy(), value.take())
    row.put_map(JOB_LABELS, pairs)
    if history_key:
        row.put_text(HISTORY_KEY, history_key.value().as_str())


def _reserved_keys() -> List[ReservedKey]:
    """The reserved label keys a row may hold."""
    return [
        ReservedKey.Tenant,
        ReservedKey.Run,
        ReservedKey.ValidationRun,
        ReservedKey.Definition,
        ReservedKey.Instance,
    ]


def labels_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> Labels:
    """A label set as a row holds it: the caller's labels, and the reserved
    ones the scheduler set, each checked as when it was first made. A reserved
    key this build does not know is one a later build sets: the row is
    `Newer`, as for an enum value."""
    var all_pairs = text_map_of(tag, value)
    var caller = TextMap()
    var reserved = OrderedMap[String, String]()
    for i in range(len(all_pairs)):
        var key = all_pairs.key_at(i)
        var val = all_pairs.value_at(i)
        if key.startswith(RESERVED_PREFIX):
            _ = reserved.insert(key^, val^)
        else:
            _ = caller.insert(key^, val^)
    var labels = Labels()
    try:
        labels = Labels.from_caller(caller)
    except:
        raise DecodeError.bad_value(tag)
    var known_keys = _reserved_keys()
    for i in range(len(reserved)):
        var key = reserved.key_at(i)
        var known = Optional[ReservedKey]()
        for j in range(len(known_keys)):
            if known_keys[j].key() == key:
                known = known_keys[j]
                break
        if not known:
            raise DecodeError.newer()
        try:
            labels = labels.copy().with_reserved(
                known.value(), reserved.value_at(i)
            )
        except:
            raise DecodeError.bad_value(tag)
    return labels^


def take_labels(mut fields: Fields) raises DecodeError -> Labels:
    """The labels of a row: none when the row lacks the tag."""
    var raw = fields.take_raw(JOB_LABELS)
    if not raw:
        return Labels()
    return labels_of(JOB_LABELS, raw.value())


def _history_key_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> HistoryKey:
    """The history key a value holds. `NotUtf8`, then `BadValue`."""
    var text = text_of(tag, value)
    try:
        return HistoryKey.parse(text)
    except:
        raise DecodeError.bad_value(tag)


def take_history_key(
    mut fields: Fields,
) raises DecodeError -> Optional[HistoryKey]:
    """The history key of a row: none when the row lacks the tag."""
    var raw = fields.take_raw(HISTORY_KEY)
    if not raw:
        return None
    return _history_key_of(HISTORY_KEY, raw.value())
