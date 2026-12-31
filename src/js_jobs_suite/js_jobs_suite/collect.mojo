# =============================================================================
# collect.mojo: the checks of the tick's collection of freed allocations
# (design section 6.1): a freed allocation's row is deleted once the store's
# allocation retention has passed since its free, at most `SWEEP_PAGES` batches
# of rows a tick and one transaction a batch; a booked or releasing row, a row
# freed inside the window, a row this build cannot read and the usage history
# beside a free are kept.
#
# The port of crates/js-jobs/src/suite/collect.rs: the checks
# `the_tick_deletes_only_freed_allocations_past_their_window`,
# `a_backlog_of_freed_allocations_clears_over_several_ticks` and
# `a_collection_that_loses_to_a_placement_keeps_the_booking`, with the helpers
# `collecting` and `allocations`, and the constant `WINDOW`.
#
# Differences from the Rust code:
# - A check takes its back end by value, as `def <check>[B: Backend](backend:
#   B) raises`; an assertion failure raises an `Error` whose text starts with
#   the check's name (say.mojo).
# - `WINDOW` is `WINDOW_NS` nanoseconds; `Duration::from_nanos(1)` is the
#   number 1 and `rig.clock.advance(d)` is `rig.clock.advance_ns(d)`.
# - The closure that `free_with` takes to write the usage history beside a free
#   is the `Beside` struct `_History`.
# - The racing placement is the hook `Hook.place`;
#   the other writer places the requeued job again when the hook runs.
# - A tick that cleared nothing would repeat for ever in Rust's backlog loop; the
#   loop here stops with a failure after 16 ticks.
# - Assertions that Rust makes without a message get one that starts with the
#   check's name.
# =============================================================================

from std.memory import ArcPointer

from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.ids import RandomIds
from js_jobs.keys import ALLOCATION, allocation as allocation_key
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord
from js_jobs.result import Retention, SWEEP_BATCH
from js_jobs.states import AllocationStep, EndReason
from js_jobs.store.ending import SWEEP_PAGES
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Beside, Row
from js_state import Cond, Entry, Outcome, Store, StoreTime, Txn
from js_state_conformance import Backend

from .common_attempts import allocation_of
from .fixtures import exited, host, job_id, secs, whole_host_spec
from .harness import Rig, rig
from .hooks import Hook
from .say import check

# The allocation retention these checks set: one hour, so the default week is
# not what is read.
comptime WINDOW_NS: UInt64 = 3600 * 1_000_000_000


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _collecting[
    S: Store
](store: ArcPointer[S]) raises -> JobStore[S, RandomIds]:
    """The job store of `store` keeping freed allocations for `WINDOW_NS`."""
    var window: Retention
    try:
        window = Retention.new(WINDOW_NS)
    except e:
        raise Error("a window of an hour: " + String(e))
    try:
        var jobs = JobStore[S, RandomIds].new(store, RandomIds())
        return jobs^.with_allocation_retention(window)
    except e:
        raise Error("the job store opens: " + String(e))


def _allocations[B: Backend](rg: Rig[B]) raises -> List[String]:
    """The ids of the allocation rows there are, in key order."""
    var entries: List[Entry]
    try:
        entries = rg.store[].scan_prefix(String(ALLOCATION))
    except e:
        raise Error("the store is reachable: " + String(e))
    var keys = List[String]()
    for i in range(len(entries)):
        keys.append(entries[i].key.copy())
    return keys^


def _entries_of[B: Backend](rg: Rig[B], prefix: String) raises -> List[Entry]:
    """The rows under `prefix`."""
    try:
        return rg.store[].scan_prefix(prefix)
    except e:
        raise Error("reads: " + String(e))


def _tick[S: Store](jobs: JobStore[S, RandomIds]) raises:
    """One tick of `jobs` (`tick().expect("the tick runs")`)."""
    try:
        _ = jobs.tick()
    except e:
        raise Error("the tick runs: " + String(e))


def _advance_to[B: Backend](rg: Rig[B], at: StoreTime) raises:
    """Moves the clock to `at`."""
    var now: StoreTime
    try:
        now = rg.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))
    rg.clock.advance_ns(at.since(now))


struct _History(Beside, Copyable, Movable):
    """The usage history row written beside a free: `usage/ended/<job>`
    holding the job's id."""

    def __init__(out self):
        """A giver of the history row."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The one row of the history of `allocation`."""
        var rows = List[Row]()
        rows.append(
            Row(
                String("usage/ended/") + allocation.job.as_str(),
                _bytes(allocation.job.as_str()),
            )
        )
        return rows^


def _free_with_history[
    B: Backend, S: Store
](rg: Rig[B], jobs: JobStore[S, RandomIds], text: String) raises -> StoreTime:
    """Records the running job `text`, ends it, frees its allocation through
    `jobs` with the history row beside, and answers when it was freed."""
    var id = rg.running(text)
    try:
        _ = rg.jobs.end_job(id, exited(0))
    except e:
        raise Error("ends: " + String(e))
    var history = _History()
    var freed: AllocationRecord
    try:
        freed = jobs.free_with(id, EndReason.Exited, history)
    except e:
        raise Error("frees: " + String(e))
    if freed.freed_at is None:
        raise Error("a freed allocation has a time")
    return freed.freed_at.value()


def the_tick_deletes_only_freed_allocations_past_their_window[
    B: Backend
](backend: B) raises:
    """Freed allocations past the window go at the next tick and nothing else
    does: a row whose free is exactly the window ago goes, and one a nanosecond
    short of it stays until that nanosecond has passed; booked and releasing
    rows stay however old; a freed row this build cannot read stays; the usage
    history row written beside a free stays as it was. The window is the
    store's setting, not the default. Catches a collection that deletes a row
    inside the window, one that keeps a row past it, one that deletes a row
    that is not freed or cannot be read, and one that touches the history."""
    var name = String(
        "the_tick_deletes_only_freed_allocations_past_their_window"
    )
    var rg = rig(backend)
    var jobs = _collecting(rg.store)
    var booked = rg.running("gc-booked")
    var releasing = rg.running("gc-releasing")
    try:
        _ = rg.jobs.end_job(releasing, exited(0))
    except e:
        raise Error("ends: " + String(e))
    _ = _free_with_history(rg, jobs, "gc-old")
    var edge = _free_with_history(rg, jobs, "gc-edge")
    rg.clock.advance_ns(secs(1))
    var young = _free_with_history(rg, jobs, "gc-young")
    # A freed row long past the window, but with a format byte above this
    # build's: the tick cannot know it is freed, so it is kept.
    _ = rg.placed("gc-later")
    var young_row = rg.raw("alloc/gc-young")
    if young_row is None:
        raise Error("written")
    var freed: AllocationRecord
    try:
        freed = decode_allocation(young_row.value().value)
    except e:
        raise Error("decodes: " + String(e))
    freed.job = job_id("gc-later")
    var newer: List[UInt8]
    try:
        newer = encode_allocation(freed)
    except e:
        raise Error("encodes: " + String(e))
    newer[0] = LATER_FORMAT
    rg.put_raw("alloc/gc-later", newer)
    var usage_before = _entries_of(rg, "usage/")
    check(len(usage_before) == 3, name, "the usage rows were not written")

    _advance_to(rg, edge.saturating_add(WINDOW_NS))
    _tick(jobs)
    var live = List[String]()
    live.append("alloc/gc-booked")
    live.append("alloc/gc-later")
    live.append("alloc/gc-releasing")
    var with_young = live.copy()
    with_young.append("alloc/gc-young")
    check(
        _allocations(rg) == with_young,
        name,
        (
            "the tick did not delete exactly the freed rows the window ago or"
            " earlier"
        ),
    )
    _advance_to(rg, young.saturating_add(WINDOW_NS - 1))
    _tick(jobs)
    check(
        _allocations(rg) == with_young,
        name,
        "a row a nanosecond inside the window was deleted",
    )
    rg.clock.advance_ns(1)
    _tick(jobs)
    check(
        _allocations(rg) == live,
        name,
        "a row the window ago stayed",
    )
    var kept = rg.raw("alloc/gc-later")
    check(
        kept is not None and kept.value().value == newer,
        name,
        "a row this build cannot read was written over",
    )
    check(
        _entries_of(rg, "usage/") == usage_before,
        name,
        "the usage history changed",
    )

    rg.clock.advance_ns(secs(365 * 24 * 3600))
    _tick(jobs)
    check(
        _allocations(rg) == live,
        name,
        "a live row or an unreadable one went",
    )
    var booked_step = allocation_of(rg, booked).step
    var releasing_step = allocation_of(rg, releasing).step
    check(
        booked_step == AllocationStep.Booked
        and releasing_step == AllocationStep.Releasing,
        name,
        "a live allocation changed",
    )


def a_backlog_of_freed_allocations_clears_over_several_ticks[
    B: Backend
](backend: B) raises:
    """A backlog of more freed rows than a tick's `SWEEP_PAGES` batches is
    cleared over several ticks, each tick deleting at most that many batches of
    `SWEEP_BATCH` rows, one commit a batch, and the next tick going on with the
    rest; and a tick with nothing to collect commits nothing. Catches a tick
    that deletes more than its batches, one that commits a batch in several
    transactions, one that stops short of the backlog, and a tick that commits
    with nothing to do."""
    var name = String("a_backlog_of_freed_allocations_clears_over_several_ticks")
    var rg = rig(backend)
    var jobs = _collecting(rg.store)
    var id = rg.running("bl-template")
    try:
        _ = rg.jobs.end_job(id, exited(0))
    except e:
        raise Error("ends: " + String(e))
    var template: AllocationRecord
    try:
        template = jobs.free(id, EndReason.Exited)
    except e:
        raise Error("frees: " + String(e))
    var batch = SWEEP_BATCH
    var backlog = batch * SWEEP_PAGES + 1
    var bulk = Txn()
    for n in range(backlog):
        var digits = String(n)
        while digits.byte_length() < 4:
            var joined = "0" + digits
            digits = joined^
        var job = job_id("bl-" + digits)
        var record = template.copy()
        record.job = job.copy()
        var row: List[UInt8]
        try:
            row = encode_allocation(record)
        except e:
            raise Error("encodes: " + String(e))
        bulk = bulk^.put(allocation_key(job), row^, Cond.any())
    var inner = rg.store[].inner()
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](inner[].txn(bulk^))
    except e:
        raise Error("reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error("unconditional puts commit")
    rg.reindex()
    rg.clock.advance_ns(WINDOW_NS)

    var left = len(_allocations(rg))
    check(left == backlog + 1, name, "the backlog was not written")
    var cleared = List[Int]()
    while left > 0:
        if len(cleared) >= 16:
            raise Error(name + ": the backlog did not clear")
        var commits = rg.store[].commit_stats().txns
        _tick(jobs)
        var now_left = len(_allocations(rg))
        var deleted = left - now_left
        var wanted = UInt64((deleted + batch - 1) // batch)
        check(
            rg.store[].commit_stats().txns - commits == wanted,
            name,
            "a tick's collection was not one commit a batch",
        )
        cleared.append(deleted)
        left = now_left
    check(
        len(cleared) == 2 and cleared[0] == batch * SWEEP_PAGES and cleared[1] == 2,
        name,
        (
            "the backlog did not clear the tick's full batches, then the rest"
            " (ticks deleted "
            + String(len(cleared))
            + " times)"
        ),
    )
    var idle_before = rg.store[].commit_stats().txns
    _tick(jobs)
    check(
        rg.store[].commit_stats().txns == idle_before,
        name,
        "a tick with nothing to collect committed",
    )


def a_collection_that_loses_to_a_placement_keeps_the_booking[
    B: Backend
](backend: B) raises:
    """A collection that loses to a placement of the same job between its read
    and its commit deletes nothing: the new booking stays, and so does every
    other row of the batch until the next tick, which deletes the freed ones
    and not the booking. Catches a collection that deletes a row a placement
    took back, and one that deletes the rest of the batch it lost."""
    var name = String("a_collection_that_loses_to_a_placement_keeps_the_booking")
    var rg = rig(backend)
    var jobs = _collecting(rg.store)
    var texts = List[String]()
    texts.append("race-a")
    texts.append("race-b")
    for i in range(len(texts)):
        var id = rg.queue_spec(texts[i], whole_host_spec())
        try:
            _ = rg.jobs.place(id, host("host-a"), Booked.whole_host())
        except e:
            raise Error("placed: " + String(e))
        try:
            _ = rg.jobs.requeue_failed_prepare(id)
        except e:
            raise Error(
                "a failed prepare requeues the job and frees its allocation: "
                + String(e)
            )
    rg.clock.advance_ns(WINDOW_NS)
    rg.store[].before_next(
        Hook.place(job_id("race-a"), host("host-b"), Booked.whole_host())
    )
    try:
        _ = jobs.tick()
    except e:
        raise Error("a lost collection is not an error: " + String(e))
    var both = List[String]()
    both.append("alloc/race-a")
    both.append("alloc/race-b")
    check(
        _allocations(rg) == both,
        name,
        "a collection that lost its race deleted rows",
    )
    _tick(jobs)
    var rows = _entries_of(rg, String(ALLOCATION))
    var one_row = len(rows) == 1
    var booked = False
    if one_row:
        var record: AllocationRecord
        try:
            record = decode_allocation(rows[0].row.value)
        except e:
            raise Error("decodes: " + String(e))
        booked = (
            rows[0].key == "alloc/race-a"
            and record.step == AllocationStep.Booked
        )
    check(
        booked,
        name,
        "the next tick kept a freed row or deleted the booking",
    )
