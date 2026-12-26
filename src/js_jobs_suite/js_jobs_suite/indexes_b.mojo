# =============================================================================
# indexes_b.mojo: the index spaces (`idx/`), continued: a read judges the row an
# entry points at and not the entry; an ended row without a retention end is
# due at the origin and kept; an indexed read reads every page of entries; and
# a backfill that loses a row to another writer reads it again. indexes_a.mojo
# has the seeded walk of every write and the backfill's agreement.
#
# The port of crates/js-jobs/src/suite/indexes.rs: `an_indexed_read_judges_the_
# row_not_the_entry`, `an_ended_row_without_a_retention_end_is_due_and_kept`,
# `an_indexed_read_reads_every_page_of_entries`, `a_backfill_that_loses_a_row_
# reads_it_again_and_indexes_it` and `a_backfill_whose_row_is_deleted_before_
# its_commit_deletes_its_entries`.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`.
# - The second writer of the two backfill checks is a `Hook` (`Hook.put` and
#   `Hook.delete`) the interference runs before the backfill's next commit
#   (HOOKS.md, suite/indexes.rs:570 and :631).
# - The job store of `an_indexed_read_judges_the_row_not_the_entry` that keeps
#   allocations for an hour is `rig.minting(RandomIds())` with
#   `with_allocation_retention`.
# - Rust's `std::slice::from_ref(&ended)` and the `[ended, moved]` arrays are
#   lists of ids compared with `_list_eq`.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from js_jobs._eq import _list_eq
from js_jobs._ordered import OrderedSet
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.files import JobFiles
from js_jobs.ids import RandomIds
from js_jobs.keys import active as active_key
from js_jobs.keys import allocation as allocation_key
from js_jobs.keys import job as job_key
from js_jobs.keys import queued as queued_key
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import Retention, SWEEP_BATCH
from js_jobs.states import AllocationStep, EndReason, JobState
from js_jobs.store.index import Backfill
from js_state import Cond, StoreTime, Txn
from js_state_conformance import Backend
from js_types import JobId

from .common_marks import now
from .fixtures import exited, host, job_id, secs
from .harness import Rig, rig as open_rig
from .hooks import Hook
from .jobs_ops import (
    allocation_bytes,
    commit_past,
    end_ok,
    free_ok,
    job_bytes,
    read_allocation,
    read_job,
    tick_ok,
)
from .indexes_a import backfill_ok
from .say import check, expect_eq


def _job[
    B: Backend
](rig: Rig[B], name: String, id: JobId) raises -> JobRecord:
    """The job `id`, which the store keeps."""
    var found = read_job(rig, name, id)
    if found is None:
        raise Error(name + ": kept")
    return found.take()


def _allocation[
    B: Backend
](rig: Rig[B], name: String, id: JobId) raises -> AllocationRecord:
    """The allocation of the job `id`, which the store keeps."""
    var found = read_allocation(rig, name, id)
    if found is None:
        raise Error(name + ": kept")
    return found.take()


def _entries[B: Backend](rig: Rig[B], name: String) raises -> OrderedSet[String]:
    """Every index entry stored."""
    try:
        return rig.jobs.index_entries()
    except e:
        raise Error(name + ": reads: " + String(e))


def an_indexed_read_judges_the_row_not_the_entry[B: Backend](backend: B) raises:
    """An indexed read judges the row an entry points at, never the entry: with
    every kind of entry left stale by rows rewritten past the job store (an
    active job that ended, a due job whose end moved later, a live allocation
    that moved host or was freed, a freed one booked again (which no on-host
    entry names until a backfill) or turned unreadable, and rows deleted
    outright), the queue, a host's allocations and bookings, the live
    allocations, the tick's sweep and collection and both boot raises answer
    from the rows. Catches a read that trusts an index entry over the row it
    names."""
    var name = String("an_indexed_read_judges_the_row_not_the_entry")
    var rig = open_rig(backend)
    var retention: Retention
    try:
        retention = Retention.new(secs(3600))
    except e:
        raise Error(name + ": a window: " + String(e))
    var jobs = rig.minting(RandomIds()).with_allocation_retention(retention)
    var active = rig.queue("st-active")
    var ended = rig.running("st-ended")
    _ = end_ok(rig, name, "ends", ended, exited(0))
    var moved = rig.placed("st-moved")
    var dropped = rig.placed("st-dropped")
    var rebooked = rig.placed("st-rebooked")
    _ = free_ok(rig, name, "frees", rebooked, EndReason.Exited)
    var unread = rig.placed("st-unread")
    _ = free_ok(rig, name, "frees", unread, EndReason.Exited)
    var gone = rig.placed("st-gone")
    var entries = _entries(rig, name)

    var far = now(rig).saturating_add(secs(10 * 7 * 24 * 3600))
    # Without file contents, so the boot has nothing of this row's to digest
    # either.
    var active_now = _job(rig, name, active)
    active_now.state = JobState.Cancelled
    active_now.retention_ends = Optional[StoreTime](far)
    active_now.spec.files = JobFiles()
    var ended_now = _job(rig, name, ended)
    ended_now.retention_ends = Optional[StoreTime](far)
    var moved_now = _allocation(rig, name, moved)
    moved_now.host = host("host-b")
    var dropped_now = _allocation(rig, name, dropped)
    dropped_now.step = AllocationStep.Freed
    dropped_now.freed_at = Optional[StoreTime](now(rig))
    dropped_now.end_reason = Optional[EndReason](EndReason.Exited)
    var rebooked_now = _allocation(rig, name, rebooked)
    rebooked_now.step = AllocationStep.Booked
    rebooked_now.freed_at = Optional[StoreTime]()
    rebooked_now.end_reason = Optional[EndReason]()
    var unread_now = allocation_bytes(name, _allocation(rig, name, unread))
    unread_now[0] = LATER_FORMAT
    var txn = Txn()
    txn = txn^.put(job_key(active), job_bytes(name, active_now), Cond.any())
    txn = txn^.put(job_key(ended), job_bytes(name, ended_now), Cond.any())
    txn = txn^.put(
        allocation_key(moved), allocation_bytes(name, moved_now), Cond.any()
    )
    txn = txn^.put(
        allocation_key(dropped), allocation_bytes(name, dropped_now), Cond.any()
    )
    txn = txn^.put(
        allocation_key(rebooked),
        allocation_bytes(name, rebooked_now),
        Cond.any(),
    )
    txn = txn^.put(allocation_key(unread), unread_now^, Cond.any())
    txn = txn^.delete(allocation_key(gone), Cond.any())
    txn = txn^.delete(job_key(gone), Cond.any())
    commit_past(rig, name, txn^, "unconditional writes commit")
    check(
        _entries(rig, name) == entries,
        name,
        "the rewrite moved an entry",
    )

    var queue: List[JobRecord]
    try:
        queue = rig.jobs.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        len(queue) == 0,
        name,
        "the queue trusted an active entry over its ended row",
    )
    var on_a = List[JobId]()
    try:
        var found = rig.jobs.live_on(host("host-a"))
        for i in range(len(found)):
            on_a.append(found[i].allocation.job.copy())
    except e:
        raise Error(name + ": reads: " + String(e))
    var just_ended = List[JobId]()
    just_ended.append(ended.copy())
    check(
        _list_eq(on_a, just_ended),
        name,
        "a host's allocations trusted an entry over its row",
    )
    var on_a_booked = UInt64(0)
    try:
        on_a_booked = rig.jobs.booked_on(host("host-a")).allocations
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        on_a_booked == 1,
        name,
        "a host's bookings trusted an entry over its row",
    )
    var live = List[JobId]()
    try:
        var found = rig.jobs.live_allocations()
        for i in range(len(found)):
            live.append(found[i].job.copy())
    except e:
        raise Error(name + ": reads: " + String(e))
    var want_live = List[JobId]()
    want_live.append(ended.copy())
    want_live.append(moved.copy())
    check(
        _list_eq(live, want_live),
        name,
        "the live allocations trusted an entry over its row",
    )

    rig.clock.advance_ns(secs(8 * 24 * 3600))
    var before = rig.snapshot().rows.copy()
    var swept: List[JobId]
    try:
        swept = jobs.tick()
    except e:
        raise Error(name + ": the tick runs: " + String(e))
    check(
        len(swept) == 0,
        name,
        "the tick deleted a job its due entry named but its row keeps",
    )
    check(
        _list_eq(rig.snapshot().rows, before),
        name,
        "the tick's collection deleted a booked or unreadable row",
    )
    var boot = now(rig)
    var moved_ends = -1
    try:
        moved_ends = len(rig.jobs.raise_deadlines_at_boot(Txn(), boot).ops)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        moved_ends == 0,
        name,
        "the raise moved an end its row already has later",
    )
    var floored = -1
    try:
        floored = rig.jobs.raise_at_boot(boot)
    except e:
        raise Error(name + ": the raise runs: " + String(e))
    check(
        floored == 4,
        name,
        "the boot raise did not floor exactly the waiting jobs whose rows wait",
    )
    check(
        _job(rig, name, active) == active_now
        and _job(rig, name, ended) == ended_now,
        name,
        "the boot raise wrote a job whose row neither waits nor ends early",
    )


def an_ended_row_without_a_retention_end_is_due_and_kept[
    B: Backend
](backend: B) raises:
    """An ended row without a retention end (an earlier build's) is indexed as
    due at the origin: the tick reads it and keeps it, since it has no end to be
    past, and the boot raise reads it. Catches a tick that deletes a row for
    lack of a retention end."""
    var name = String("an_ended_row_without_a_retention_end_is_due_and_kept")
    var rig = open_rig(backend)
    var id = rig.running("nr-ended")
    var ended = end_ok(rig, name, "ends", id, exited(0))
    var legacy = ended.copy()
    legacy.retention_ends = Optional[StoreTime]()
    rig.put_raw(job_key(id), job_bytes(name, legacy))
    check(
        rig.raw("idx/job/due/00000000000000000000/nr-ended") is not None,
        name,
        "the row is not due at the origin",
    )
    rig.clock.advance_ns(secs(365 * 24 * 3600))
    check(
        len(tick_ok(rig, name, "the tick runs")) == 0,
        name,
        "the tick deleted it",
    )
    var kept = read_job(rig, name, id)
    check(
        kept is not None and kept.value() == legacy,
        name,
        "the tick changed it",
    )
    var by_scan: OrderedSet[String]
    try:
        by_scan = rig.jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        _entries(rig, name) == by_scan,
        name,
        "the indexes differ from the scan",
    )


def an_indexed_read_reads_every_page_of_entries[B: Backend](backend: B) raises:
    """An indexed read whose space holds more entries than one page of a scan
    reads every page. Catches an indexed read that stops at the first page of
    entries."""
    var name = String("an_indexed_read_reads_every_page_of_entries")
    var rig = open_rig(backend)
    var template = _job(rig, name, rig.queue("pg-template"))
    var count = SWEEP_BATCH + 1
    var bulk = Txn()
    for n in range(count):
        var digits = String(n)
        while digits.byte_length() < 4:
            digits = String("0") + digits
        var record = template.copy()
        record.id = job_id("pg-" + digits)
        bulk = bulk^.put(job_key(record.id), job_bytes(name, record), Cond.any())
    commit_past(rig, name, bulk^, "unconditional puts commit")
    rig.reindex()
    var queue: List[JobRecord]
    try:
        queue = rig.jobs.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        len(queue) == count + 1,
        name,
        "the queue stopped at a page of entries",
    )


def a_backfill_that_loses_a_row_reads_it_again_and_indexes_it[
    B: Backend
](backend: B) raises:
    """A backfill whose commit of a row's entries another writer beats (the row
    rewritten between the backfill's read and its commit) reads that row again
    and indexes it in the same backfill, for a job row, an allocation row and a
    row whose key names no valid job id alike: the backfill answers the entry it
    put, the row's other writer is not undone, and the next backfill finds
    nothing to do. Catches a backfill that gives up, refuses, or starts over
    when one row changes under it (on a busy store that never ends)."""
    var name = String(
        "a_backfill_that_loses_a_row_reads_it_again_and_indexes_it"
    )
    var rig = open_rig(backend)
    var keys = List[String]()
    keys.append("job/bs-raced")
    keys.append("alloc/bs-raced")
    keys.append("job/bs*bad")
    for i in range(len(keys)):
        var key = keys[i].copy()
        var value = List[UInt8]()
        value.append(LATER_FORMAT)
        commit_past(
            rig,
            name,
            Txn().put(key.copy(), value.copy(), Cond.any()),
            "the row commits",
        )
        rig.store[].before_next(Hook.put(key, value.copy()))
        var version = rig.raw(key).value().version
        expect_eq(
            backfill_ok(rig, name, "the backfill runs"),
            Backfill(added=1, removed=0),
            name,
            "a backfill over a changed " + key + " did not index it",
        )
        var landed = rig.raw(key)
        check(
            landed is not None and not (landed.value().version == version),
            name,
            "the other writer's rewrite of " + key + " did not land",
        )
        expect_eq(
            backfill_ok(rig, name, "the next backfill runs"),
            Backfill(added=0, removed=0),
            name,
            "the backfill left work on " + key + " for the next one",
        )


def _entries_of[
    B: Backend
](rig: Rig[B], name: String, suffix: String) raises -> OrderedSet[String]:
    """The index entries whose key ends with `suffix`."""
    var found = OrderedSet[String]()
    var all = _entries(rig, name).keys()
    for i in range(len(all)):
        if all[i].endswith(suffix):
            _ = found.insert(all[i].copy())
    return found^


def a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries[
    B: Backend
](backend: B) raises:
    """A backfill whose commit of a row's entries another writer beats by
    deleting the row (as an earlier build or a hand would, leaving its entries
    behind) reads the row again, finds it gone and deletes every entry of it the
    backfill knew of, at the row's absence: no entry of the row is left, and the
    next backfill finds nothing to do. Catches a backfill that puts the entries
    of a row deleted since it read it, or leaves that row's entries pointing at
    nothing."""
    var name = String(
        "a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries"
    )
    var rig = open_rig(backend)
    var id = rig.queue("bd-deleted")
    var queued_entry = queued_key(id)
    var both = OrderedSet[String]()
    _ = both.insert(active_key(id))
    _ = both.insert(queued_entry.copy())
    check(
        _entries_of(rig, name, "bd-deleted") == both,
        name,
        "a queued job is not under its two entries",
    )
    commit_past(
        rig,
        name,
        Txn().delete(queued_entry.copy(), Cond.any()),
        "the queued entry is lost, as a hand would lose it",
    )
    rig.store[].before_next(Hook.delete(job_key(id)))
    expect_eq(
        backfill_ok(rig, name, "the backfill runs"),
        Backfill(added=0, removed=2),
        name,
        "the backfill did not delete both entries it knew of the deleted row",
    )
    check(
        len(_entries_of(rig, name, "bd-deleted")) == 0,
        name,
        "an entry of the deleted row is left",
    )
    expect_eq(
        backfill_ok(rig, name, "the next backfill runs"),
        Backfill(added=0, removed=0),
        name,
        "the backfill left work for the next one",
    )
