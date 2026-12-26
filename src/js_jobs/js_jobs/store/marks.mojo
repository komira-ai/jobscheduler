# =============================================================================
# marks.mojo: the mark table (`mark/<id>`, `MarkRecord`): the host a queued
# whole-host job holds while that host drains, and the hosts it is kept off
# (design section 5.4).
#
# The port of crates/js-jobs/src/store/marks.rs. A mark row is written only for
# a job that is queued and needs the whole host, with the job's version as a
# precondition, and `end_and_unmark` ends a job and deletes its mark in one
# transaction, so a mark is never left behind by an end made that way, nor
# written after it. Three writes of other topics drop a job's mark in the
# transaction that writes the job (`place_with`, `request_cancel` of a queued
# job and `fail_prepare_with`) through `without_mark`: each deletes
# `mark/<id>` at the version it read, or makes the row's absence a
# precondition when there is none.
#
# Differences from the Rust code:
#   - Every public method of `JobStore` is a free function over the store's
#     `_Core` (`core`), as the store's other topic modules are; `JobStore`
#     forwards to them.
#   - `job_row` is the one of `store/jobs.mojo` (a tuple of the job and the
#     version of its row); `end_txn` of `store/ending.mojo` returns an `EndTxn`
#     (Rust's `(Txn, JobRecord)`), whose `txn` and `ended` are read here.
#   - `without_mark`, `mark_at` and `marked_at_boot` are public "for the
#     store": other topic modules call them.
#   - A mark's carried fields (Rust's `carried.0`, a map) are
#     `carried.fields`; the merge is a `Carried.insert` of each of the new
#     mark's fields, which replaces a field already there.
#   - `tracing::warn!(%key, ..)` is the core's `say_fields` with a `key`
#     field.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Version
from js_types import HostId, JobId

from .._log import LogField, LogLevel
from ..codec.core import Carried
from ..codec.error import DecodeError
from ..codec.mark_fields import decode_mark, encode_mark
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import MARK
from ..keys import job as job_key
from ..keys import mark as mark_key
from ..record_rows import JobRecord, MarkRecord
from ..result import BOOT_GRACE_NS, JobEnd
from ..states import JobState
from ._io import commit, get_row, now, scan_prefix
from .core import _Core
from .ending import end_txn
from .jobs import job_row


# -- reading ----------------------------------------------------------------------


def _decoded_mark(key: String, value: List[UInt8]) raises DecodeError -> MarkRecord:
    var mark = decode_mark(value)
    if key != mark_key(mark.job):
        raise DecodeError.wrong_key()
    return mark^


def mark_at(key: String, value: List[UInt8]) raises JobStoreError -> MarkRecord:
    """The mark the row `key` holds (for the store): a row of a later build is
    `UnknownRow`, one that does not parse, or that names another job's key,
    is `Corrupt`."""
    try:
        return _decoded_mark(key, value)
    except why:
        raise JobStoreError.row(key, why)


def marked_at_boot(mark: MarkRecord, boot: StoreTime) -> Optional[MarkRecord]:
    """`mark` with its deadline raised to `boot` plus the boot grace when it
    is earlier; nothing when it is at least that late (for the store). The
    raise is a maximum, never the stored deadline plus the grace, so boots in
    a loop do not stretch a hold. Nothing else changes: the exclusions keep
    their ends."""
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    if mark.deadline < floor:
        var raised = mark.copy()
        raised.deadline = floor
        return Optional[MarkRecord](raised^)
    return Optional[MarkRecord]()


@fieldwise_init
struct _MarkRow(Copyable, Movable):
    var mark: MarkRecord
    var version: Version


def _read_mark[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[_MarkRow]:
    var key = mark_key(id)
    var row = get_row(core, key)
    if not row:
        return Optional[_MarkRow]()
    return Optional[_MarkRow](
        _MarkRow(mark_at(key, row.value().value), row.value().version)
    )


# -- the operations -----------------------------------------------------------------


def put_mark[
    S: Store, I: IdSource
](core: _Core[S, I], var mark: MarkRecord) raises JobStoreError -> MarkRecord:
    """Writes `mark` as the mark of its job: in one transaction, with the
    version of the job's row as a precondition, the row `mark/<id>` is put (if
    absent, or at the version of the mark it replaces). The job must exist, be
    queued and need the whole host. A mark that replaces one on the same host
    keeps the fields a later build wrote to that row (the fields `mark`
    carries win); a mark on another host is a new mark and keeps none.
    Returns what it wrote. Errors: `NotFound`; `UnexpectedState` when the job
    is not queued; `NotWholeHost`; `UnknownRow` or `Corrupt` when the job's
    row or the mark row it replaces cannot be read; `Stale` when either row
    changed before the commit; `TooLarge`; `Store`."""
    var id = mark.job.copy()
    var found = job_row(core, id)
    var found_job = found[0].copy()
    var found_version = found[1]
    if found_job.state != JobState.Queued:
        raise JobStoreError.unexpected_state(id, JobState.Queued, found_job.state)
    if not found_job.spec.needs.is_whole_host():
        raise JobStoreError.not_whole_host(id)
    var cond = Cond.absent()
    var stored = _read_mark(core, id)
    var carried = Carried()
    if stored:
        if stored.value().mark.host == mark.host:
            carried = stored.value().mark.carried.copy()
        cond = Cond.version(stored.value().version)
    # With no stored row the fields of `mark` are laid over nothing: unchanged.
    for i in range(len(mark.carried.fields)):
        carried.insert(mark.carried.fields.key_at(i), mark.carried.fields.value_at(i))
    var out = MarkRecord(
        job=mark.job.copy(),
        host=mark.host.copy(),
        made=mark.made,
        deadline=mark.deadline,
        tail_end=mark.tail_end.copy(),
        exclusions=mark.exclusions.copy(),
        hello_by=mark.hello_by.copy(),
        carried=carried^,
    )
    var txn = (
        Txn()
        .check(job_key(id), Cond.version(found_version))
        .put(mark_key(id), encode_mark(out), cond)
    )
    _ = commit(core, id, txn^)
    return out^


def get_mark[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[MarkRecord]:
    """The mark of the job `id`, if it has one. Errors: `UnknownRow` when a
    later build wrote the row, `Corrupt` when it does not parse, `Store`."""
    var row = _read_mark(core, id)
    if not row:
        return Optional[MarkRecord]()
    return Optional[MarkRecord](row.value().mark.copy())


def marks[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> List[MarkRecord]:
    """Every mark, in job id order. A row a later build wrote is left out and
    logged. Errors: `Corrupt` when a row does not parse; `Store`."""
    var out = List[MarkRecord]()
    var rows = scan_prefix(core, String(MARK))
    for i in range(len(rows)):
        try:
            out.append(mark_at(rows[i].key, rows[i].row.value))
        except e:
            if not e.is_unknown_row():
                raise e^
            var fields = List[LogField]()
            fields.append(LogField("key", rows[i].key))
            core.say_fields(
                LogLevel.Warn,
                "a mark row a later build wrote is left out of the list",
                fields,
            )
    return out^


def wait_for_hello[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, host: HostId, by: StoreTime
) raises JobStoreError -> Bool:
    """Writes `by` as the time until which the mark of the job `id` on `host`
    waits for its host's hello (`MarkRecord.hello_by`) when the row carries
    none: the row is put at the version read with that field alone changed. A
    mark that already waits keeps its time; a job with no mark, or marked on
    another host, is left as it is. Returns whether it wrote. The job's row is
    not read. Errors: `UnknownRow`, `Corrupt`, `Stale`, `TooLarge`, `Store`."""
    var found = _read_mark(core, id)
    if not found:
        return False
    var row = found.value().copy()
    if row.mark.host != host or Bool(row.mark.hello_by):
        return False
    var waiting = row.mark.copy()
    waiting.hello_by = Optional[StoreTime](by)
    var bytes = encode_mark(waiting)
    _ = commit(core, id, Txn().put(mark_key(id), bytes^, Cond.version(row.version)))
    return True


def delete_mark[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Bool:
    """Deletes the mark of the job `id`, at the version read, whatever the row
    holds (a later build's row included). Returns whether there was one; with
    none, nothing is written. Errors: `Stale` when the row changed before the
    commit; `Store`."""
    var key = mark_key(id)
    var row = get_row(core, key)
    if not row:
        return False
    _ = commit(core, id, Txn().delete(key^, Cond.version(row.value().version)))
    return True


def end_and_unmark[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId, end: JobEnd) raises JobStoreError -> JobRecord:
    """Ends the job `id` as `end_job` ends it and deletes its mark, in one
    transaction: the job's end (and the release of a booked allocation) as
    `end_job` writes it, and a delete of `mark/<id>` at the version read,
    whatever the row holds; with no mark, the row's absence is a precondition,
    so a mark written in between makes the end stale. A job that has already
    ended keeps its first end, and only its mark, if it has one, is deleted;
    with no mark either, nothing is written. Returns the job as it is after
    the call. Errors: as `end_job`; `Stale` also when the mark row changed (or
    was written) before the commit."""
    var found = job_row(core, id)
    var key = mark_key(id)
    var mark = get_row(core, key)
    var fresh = not found[0].state.is_ended()
    var txn = Txn()
    var job = found[0].copy()
    if fresh:
        var made = end_txn(core, found[0].copy(), found[1], end, now(core))
        txn = made.txn.copy()
        job = made.ended.copy()
    if mark:
        txn = txn^.delete(key^, Cond.version(mark.value().version))
    elif len(txn.ops) == 0:
        return job^
    else:
        txn = txn^.check(key^, Cond.absent())
    _ = commit(core, id, txn^)
    core.told_end(fresh, job)
    return job^


def without_mark[
    S: Store, I: IdSource
](core: _Core[S, I], var txn: Txn, id: JobId) raises JobStoreError -> Txn:
    """`txn` with the mark of the job `id` deleted, at the version read,
    whatever the row holds (for the store); when there is none, with the row's
    absence a precondition of `txn`, so a mark written between this read and
    the commit makes the commit fail."""
    var key = mark_key(id)
    var row = get_row(core, key)
    if row:
        return txn^.delete(key^, Cond.version(row.value().version))
    return txn^.check(key^, Cond.absent())
