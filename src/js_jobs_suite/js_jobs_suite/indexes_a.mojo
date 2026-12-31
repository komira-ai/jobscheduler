# =============================================================================
# indexes_a.mojo: the index spaces (`idx/`): every write keeps them equal to
# what a full scan of the tables calls for, so the indexed reads answer what the
# scans answered; the backfill a job store's open runs makes them so for rows
# written past the job store, and changes nothing the second time. This file
# has the seeded walk of every write and the backfill's agreement; indexes_b.mojo
# has the other five checks.
#
# The port of crates/js-jobs/src/suite/indexes.rs: `Seeded`, `scanned_jobs`,
# `scanned_allocations`, `assert_index_is_scan`, `every_write_keeps_the_indexes_
# equal_to_a_scan` and `the_backfill_makes_the_indexes_agree_and_a_second_
# changes_nothing`.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`.
# - `Seeded` is the same splitmix64 on a `UInt64`, whose arithmetic wraps; the
#   draws of a step come in Rust's order (job, host, operation, then those of
#   the operation).
# - `queue_order` answers -1, 0 or 1 where Rust's answers an `Ordering`; the
#   scan's queue is sorted with a stable insertion sort, as `Vec::sort_by` is.
# - Rust's `try_fold` of `HostBooking.plus` is a loop over an `Optional`.
# - An operation of the walk that the store refuses answers its error to
#   nobody (`_ = ..._err(..)`), as Rust's `let _ =`.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from js_jobs._eq import _list_eq, _opt_eq
from js_jobs._ordered import OrderedSet
from js_jobs.codec.alloc_row import decode_allocation
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.job_row import decode_job
from js_jobs.error import JobStoreError
from js_jobs.keys import ALLOCATION, JOB
from js_jobs.record import Booked, HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import AllocationStep, EndReason, JobState
from js_jobs.store.index import Backfill
from js_jobs.store.jobs import NewJob
from js_jobs.store.queue import queue_order
from js_state import Cond, Entry, Txn
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_marks import now
from .fixtures import (
    cancelled,
    exited,
    full_spec,
    host,
    job_id,
    secs,
    share,
    whole_host_spec,
)
from .harness import Rig, rig as open_rig
from .jobs_ops import (
    cancel_err,
    commit_past,
    end_err,
    end_ok,
    free_err,
    free_ok,
    move_err,
    release_err,
    requeue_err,
    tick_ok,
)
from .say import check, debug_list, expect_eq


def _hosts() -> List[String]:
    """The hosts the random walk places on."""
    var out = List[String]()
    out.append("host-a")
    out.append("host-b")
    out.append("host-c")
    return out^


struct Seeded(Copyable, Movable):
    """A small seeded generator (splitmix64), so a walk is the same on every
    run and backend."""

    # The generator's state.
    var state: UInt64

    def __init__(out self, seed: UInt64):
        """A generator that starts from `seed`."""
        self.state = seed

    def next(mut self) -> UInt64:
        """The next number."""
        self.state = self.state + UInt64(0x9E3779B97F4A7C15)
        var z = self.state
        z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
        z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
        return z ^ (z >> 31)

    def below(mut self, n: Int) -> Int:
        """A number below `n`."""
        return Int(self.next() % UInt64(n))


def scanned_jobs[
    B: Backend
](rig: Rig[B], name: String) raises -> List[JobRecord]:
    """Every job of the table, decoded, by a full scan (a row that does not
    decode is left out)."""
    var rows: List[Entry]
    try:
        rows = rig.store[].scan_prefix(String(JOB))
    except e:
        raise Error(name + ": reads: " + String(e))
    var out = List[JobRecord]()
    for i in range(len(rows)):
        try:
            out.append(decode_job(rows[i].row.value))
        except e:
            _ = e^
    return out^


def scanned_allocations[
    B: Backend
](rig: Rig[B], name: String) raises -> List[AllocationRecord]:
    """Every allocation of the table, decoded, by a full scan (a row that does
    not decode is left out)."""
    var rows: List[Entry]
    try:
        rows = rig.store[].scan_prefix(String(ALLOCATION))
    except e:
        raise Error(name + ": reads: " + String(e))
    var out = List[AllocationRecord]()
    for i in range(len(rows)):
        try:
            out.append(decode_allocation(rows[i].row.value))
        except e:
            _ = e^
    return out^


def _sorted_by_queue_order(var jobs: List[JobRecord]) -> List[JobRecord]:
    """`jobs` in `queue_order`, equal jobs in their given order."""
    for i in range(1, len(jobs)):
        var j = i
        while j > 0 and queue_order(jobs[j - 1], jobs[j]) > 0:
            var held = jobs[j].copy()
            jobs[j] = jobs[j - 1].copy()
            jobs[j - 1] = held^
            j -= 1
    return jobs^


def _summed(on: List[AllocationRecord]) -> Optional[HostBooking]:
    """What `on` book together, or nothing when the sum overflows (Rust's
    `try_fold` of `HostBooking::plus`)."""
    var total = Optional[HostBooking](HostBooking.default())
    for i in range(len(on)):
        if total is None:
            break
        var summed = total.value().plus(on[i].booked)
        total = summed^
    return total^


def assert_index_is_scan[
    B: Backend
](rig: Rig[B], name: String, step: String) raises:
    """That the index spaces hold exactly the entries a scan of the tables
    calls for, and that every indexed read answers what the same read over a
    full scan answers: the queue, the live allocations, and each host's live
    allocations and bookings."""
    var entries: OrderedSet[String]
    var scan: OrderedSet[String]
    try:
        entries = rig.jobs.index_entries()
        scan = rig.jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        entries == scan,
        name,
        "after " + step + " the index spaces differ from the scan",
    )
    var queued = List[JobRecord]()
    var jobs = scanned_jobs(rig, name)
    for i in range(len(jobs)):
        if jobs[i].state == JobState.Queued:
            queued.append(jobs[i].copy())
    queued = _sorted_by_queue_order(queued^)
    var listed_queue: List[JobRecord]
    try:
        listed_queue = rig.jobs.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        _list_eq(listed_queue, queued),
        name,
        "after " + step + " the queue differs from the scan's",
    )
    var live = List[AllocationRecord]()
    var allocations = scanned_allocations(rig, name)
    for i in range(len(allocations)):
        if allocations[i].step != AllocationStep.Freed:
            live.append(allocations[i].copy())
    var listed_live: List[AllocationRecord]
    try:
        listed_live = rig.jobs.live_allocations()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        _list_eq(listed_live, live),
        name,
        "after " + step + " the live allocations differ from the scan's",
    )
    var hosts = _hosts()
    for h in range(len(hosts)):
        var text = hosts[h]
        var on = List[AllocationRecord]()
        for i in range(len(live)):
            if live[i].host == host(text):
                on.append(live[i].copy())
        var listed_on = List[AllocationRecord]()
        try:
            var found = rig.jobs.live_on(host(text))
            for i in range(len(found)):
                listed_on.append(found[i].allocation.copy())
        except e:
            raise Error(name + ": reads: " + String(e))
        check(
            _list_eq(listed_on, on),
            name,
            "after "
            + step
            + " the allocations on "
            + text
            + " differ from the scan's",
        )
        var booked = Optional[HostBooking]()
        try:
            booked = Optional[HostBooking](rig.jobs.booked_on(host(text)))
        except e:
            _ = e^
        check(
            _opt_eq(booked, _summed(on)),
            name,
            "after "
            + step
            + " the bookings on "
            + text
            + " differ from the scan's",
        )


def _insert_err[
    B: Backend
](rig: Rig[B], var job: NewJob) -> Optional[JobStoreError]:
    """The error of inserting `job`, or nothing."""
    try:
        _ = rig.jobs.insert_queued(job)
        return None
    except e:
        return Optional[JobStoreError](e^)


def _place_err[
    B: Backend
](rig: Rig[B], id: JobId, on: HostId, booked: Booked) -> Optional[JobStoreError]:
    """The error of placing the job `id` on `on`, or nothing."""
    try:
        _ = rig.jobs.place(id, on.copy(), booked)
        return None
    except e:
        return Optional[JobStoreError](e^)


def _end_and_free_err[
    B: Backend
](rig: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error of ending the job `id` as cancelled and freeing its
    allocation as cancelled, or nothing."""
    try:
        _ = rig.jobs.end_and_free(id, cancelled(), EndReason.Cancelled)
        return None
    except e:
        return Optional[JobStoreError](e^)


def every_write_keeps_the_indexes_equal_to_a_scan[B: Backend](backend: B) raises:
    """A seeded walk of every write the job store makes (insert, place, start,
    run, end, cancel, release, free, requeue, end-and-free, the tick's sweep and
    collection, the boot raise) over a few jobs and hosts. After each step the
    index spaces equal what a full scan calls for, and the indexed reads answer
    as the scans did: a write path that forgets an entry, or leaves one behind,
    fails here. Catches a write path that forgets an index entry or leaves a
    stale one behind."""
    var name = String("every_write_keeps_the_indexes_equal_to_a_scan")
    var rig = open_rig(backend)
    var seeded = Seeded(0x6A6F6273)
    var ids = List[JobId]()
    for n in range(8):
        ids.append(job_id("walk-" + String(n)))
    var hosts = _hosts()
    assert_index_is_scan(rig, name, "the open")
    for step in range(400):
        var id = ids[seeded.below(len(ids))].copy()
        var at = host(hosts[seeded.below(len(hosts))])
        var what = seeded.below(13)
        # Each operation may be refused in the job's present state; a refusal
        # writes nothing, which the check after it holds it to as well.
        var label = String("")
        if what == 0 or what == 1:
            var spec = full_spec()
            if seeded.below(3) == 0:
                spec = whole_host_spec()
            var priority = Int32(seeded.below(3))
            _ = _insert_err(
                rig,
                NewJob(
                    id=Optional[JobId](id.copy()),
                    spec=spec^,
                    priority=priority,
                    client=None,
                ),
            )
            label = "an insert"
        elif what == 2 or what == 3:
            var whole = False
            try:
                var job = rig.jobs.get_job(id)
                if job is not None:
                    whole = job.value().spec.needs.is_whole_host()
            except e:
                _ = e^
            var booking = share()
            if whole:
                booking = Booked.whole_host()
            _ = _place_err(rig, id, at, booking)
            label = "a placement"
        elif what == 4:
            _ = move_err(rig, id, JobState.Placed, JobState.Starting)
            _ = move_err(rig, id, JobState.Starting, JobState.Running)
            label = "a start"
        elif what == 5:
            _ = end_err(rig, id, exited(Int32(seeded.below(2))))
            label = "an end"
        elif what == 6:
            _ = cancel_err(rig, id)
            label = "a cancel"
        elif what == 7:
            _ = release_err(rig, id)
            label = "a release"
        elif what == 8:
            _ = free_err(rig, id, EndReason.Exited)
            label = "a free"
        elif what == 9:
            _ = requeue_err(rig, id)
            label = "a requeue"
        elif what == 10:
            _ = _end_and_free_err(rig, id)
            label = "an end and free"
        elif what == 11:
            rig.clock.advance_ns(secs(UInt64(seeded.below(4)) * 3 * 24 * 3600))
            _ = tick_ok(rig, name, "the tick runs")
            label = "a tick"
        else:
            try:
                _ = rig.jobs.raise_at_boot(now(rig))
            except e:
                raise Error(name + ": the raise runs: " + String(e))
            label = "a boot raise"
        assert_index_is_scan(
            rig,
            name,
            "step " + String(step) + ", " + label + " of " + String(id),
        )
    var states = List[String]()
    var jobs = scanned_jobs(rig, name)
    for i in range(len(jobs)):
        var text = String(jobs[i].state)
        var seen = False
        for j in range(len(states)):
            if states[j] == text:
                seen = True
        if not seen:
            states.append(text)
    check(
        len(states) >= 3,
        name,
        "the walk reached too few states to mean anything: "
        + debug_list(states),
    )


def backfill_ok[
    B: Backend
](rig: Rig[B], name: String, what: String) raises -> Backfill:
    """Runs the backfill; a refusal raises `what`."""
    try:
        return rig.jobs.backfill_indexes()
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing[
    B: Backend
](backend: B) raises:
    """The backfill indexes rows written past the job store, whatever entries
    were there: a missing entry is put, an entry no row calls for (its row gone,
    or moved on) is deleted, a row this build cannot read gets its `unread`
    entry, and an entry of a space this build does not name is left. A second
    backfill changes nothing and commits nothing. Catches a backfill that
    misses a row, keeps an entry no row calls for, deletes a later build's
    space, or writes again when nothing is left to do."""
    var name = String(
        "the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing"
    )
    var rig = open_rig(backend)
    var queued = rig.queue("bf-queued")
    _ = rig.placed("bf-placed")
    var ended = rig.running("bf-ended")
    _ = end_ok(rig, name, "ends", ended, exited(0))
    _ = free_ok(rig, name, "frees", ended, EndReason.Exited)
    # The queued job is active and queued, the placed one active with its
    # allocation on its host, the ended one due with its allocation freed.
    var entries: OrderedSet[String]
    try:
        entries = rig.jobs.index_entries()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        len(entries) == 6,
        name,
        "the writes did not index: " + debug_list(entries.keys()),
    )

    var wipe = Txn()
    var wiped = entries.keys()
    for i in range(len(wiped)):
        wipe = wipe^.delete(wiped[i].copy(), Cond.any())
    var row = rig.raw("job/bf-queued")
    if row is None:
        raise Error(name + ": written")
    var newer = row.value().value.copy()
    newer[0] = LATER_FORMAT
    wipe = wipe^.put(String("job/bf-later"), newer^, Cond.any())
    wipe = wipe^.put(String("idx/job/active/bf-gone"), List[UInt8](), Cond.any())
    wipe = wipe^.put(
        String("idx/job/due/00000000000000000001/bf-queued"),
        List[UInt8](),
        Cond.any(),
    )
    wipe = wipe^.put(String("idx/later/space/x"), List[UInt8](), Cond.any())
    commit_past(rig, name, wipe^, "unconditional writes commit")
    var blind: List[JobRecord]
    try:
        blind = rig.jobs.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(len(blind) == 0, name, "a read found a row with no entry")

    var done = backfill_ok(rig, name, "the backfill runs")
    expect_eq(
        done,
        Backfill(added=7, removed=2),
        name,
        "the backfill did not count what it put and deleted",
    )
    var stored: OrderedSet[String]
    var called_for: OrderedSet[String]
    try:
        stored = rig.jobs.index_entries()
        called_for = rig.jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        stored == called_for,
        name,
        "the backfill left the indexes unlike the scan",
    )
    check(
        rig.raw("idx/job/unread/bf-later") is not None,
        name,
        "a row this build cannot read has no unread entry",
    )
    check(
        rig.raw("idx/later/space/x") is not None,
        name,
        "an entry of a later build's space was deleted",
    )
    var after: List[JobRecord]
    try:
        after = rig.jobs.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    var queue_ids = List[JobId]()
    for i in range(len(after)):
        queue_ids.append(after[i].id.copy())
    var want = List[JobId]()
    want.append(queued^)
    check(
        _list_eq(queue_ids, want),
        name,
        "the queue is not the scan's after the backfill",
    )

    var before = rig.snapshot()
    expect_eq(
        backfill_ok(rig, name, "the second backfill runs"),
        Backfill(added=0, removed=0),
        name,
        "a second backfill changed something",
    )
    check(
        rig.snapshot() == before,
        name,
        "a second backfill wrote or committed",
    )
