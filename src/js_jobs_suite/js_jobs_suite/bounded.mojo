# =============================================================================
# bounded.mojo: what keeps the job store's rows, and what a start reads,
# bounded by the live work and not by the jobs that ran: the tick drains a
# backlog of finished rows at a fixed rate in commits a page bounds, a start
# reads the live rows and no finished one whatever store it opens, the ticks
# pass over a store an older build kept a few pages at a time, and a forgotten
# host takes its reservation row with it.
#
# The port of crates/js-jobs/src/suite/bounded.rs.
#
# Differences from the Rust code:
# - A check is generic over the back end (`B: Backend`) and raises an `Error`
#   that starts with the check's name.
# - A `Duration` is a `UInt64` of nanoseconds (`secs` of fixtures.mojo);
#   `SWEEP_BATCH`, `SWEEP_PAGES` and `PASS_PAGES` are `Int`s, so Rust's
#   `.get()` of the first is the constant itself.
# - Rust's `{n:05}` is `_five`; Rust's `{reads:?}` is the reads written in
#   their `Debug` form by `_debug_reads`, and `{layout:?}` is `_debug_layout`.
# - The closures `finished`, `rows_under`, `start` and `boot` of the checks are
#   functions taking the rig; `start` opens the job store over the rig's
#   interfering store (`Rig.minting`'s type).
# =============================================================================

from js_jobs import keys
from js_jobs._eq import _opt_eq
from js_jobs._ordered import OrderedSet
from js_jobs.codec.alloc_row import encode_allocation
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.job_row import encode_job
from js_jobs.ids import IdSource, RandomIds
from js_jobs.node import NodeRow, Retire
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import SWEEP_BATCH
from js_jobs.states import EndReason
from js_jobs.store.ending import SWEEP_PAGES
from js_jobs.store.indexing import PASS_PAGES
from js_jobs.store.job_store import JobStore
from js_state import Cond, Outcome, Store, StoreTime, Txn
from js_state_conformance import Backend
from js_types import HostId, JobId

from .attempts_run_a import ended_ok, freed_ok, keys_under
from .common_attempts import allocation_of, job_of
from .common_pools import hello_in
from .fixtures import exited, host, job_id, secs
from .harness import Rig, rig
from .interfere import Interfere, Read
from .say import check, expect_eq
from .shared import Shared

# Past both default windows (a week for an ended job, two weeks for a freed
# allocation), in nanoseconds.
comptime PAST_EVERY_WINDOW_NS: UInt64 = 15 * 24 * 3600 * 1_000_000_000


def _finished[B: Backend](rg: Rig[B], text: String) raises -> JobId:
    """The job `text` run to its end on `rg`, its allocation freed: the rows
    the tick deletes once their windows pass."""
    var id = rg.running(text)
    _ = ended_ok(rg, id, exited(0), "ends")
    freed_ok(rg, id, EndReason.Exited, "frees")
    return id^


def _rows_under[B: Backend](rg: Rig[B], prefix: String) raises -> Int:
    """How many rows of the table under `prefix` there are."""
    return len(keys_under(rg, prefix))


def _five(n: Int) -> String:
    """`n` in decimal, padded with zeros to five digits (Rust's `{n:05}`)."""
    var text = String(n)
    while text.byte_length() < 5:
        var joined = String("0") + text
        text = joined^
    return text^


def _tick[S: Store, I: IdSource](jobs: JobStore[S, I]) raises -> List[JobId]:
    """One tick of `jobs`, which must run (Rust's `.expect("the tick runs")`)."""
    try:
        return jobs.tick()
    except e:
        raise Error("the tick runs: " + String(e))


def _commit_past[
    B: Backend
](rg: Rig[B], var txn: Txn, what: String) raises:
    """Commits `txn` on the wrapped store, past the interference; raises
    `what` when it does not commit."""
    var inner = rg.store[].inner()
    var outcome: Outcome
    try:
        outcome = inner[].txn(txn^)
    except e:
        raise Error("reachable: " + String(e))
    if not outcome.is_ok():
        raise Error(what)


def _job_bytes(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`, which must encode."""
    try:
        return encode_job(job)
    except e:
        raise Error("encodes: " + String(e))


def _allocation_bytes(allocation: AllocationRecord) raises -> List[UInt8]:
    """The row of `allocation`, which must encode."""
    try:
        return encode_allocation(allocation)
    except e:
        raise Error("encodes: " + String(e))


def _opened[
    B: Backend
](rg: Rig[B]) raises -> JobStore[Interfere[Shared[B.S]], RandomIds]:
    """A job store opened again over the rig's interfering store."""
    try:
        return JobStore[Interfere[Shared[B.S]], RandomIds].new(
            rg.store.copy(), RandomIds()
        )
    except e:
        raise Error("reopens: " + String(e))


def _raw_value[
    B: Backend
](rg: Rig[B], key: String) raises -> Optional[List[UInt8]]:
    """The bytes of the row `key`, None when there is none."""
    var row = rg.raw(key)
    if row is None:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](row.value().value.copy())


def _scanned(reads: List[Read], prefix: String) -> Bool:
    """Whether `reads` scanned the whole of `prefix`."""
    for i in range(len(reads)):
        if reads[i] == Read.scan(prefix):
            return True
    return False


def _pages_of(reads: List[Read], prefix: String) -> Int:
    """How many pages of `prefix` `reads` scanned."""
    var page = Read.scan(prefix)
    var count = 0
    for i in range(len(reads)):
        if reads[i] == page:
            count += 1
    return count


def _got(reads: List[Read], key: String) -> Bool:
    """Whether `reads` read the row `key`."""
    for i in range(len(reads)):
        if reads[i] == Read.get(key):
            return True
    return False


def _debug_reads(reads: List[Read]) -> String:
    """`reads` as Rust's `{:?}` writes a `Vec<Read>`."""
    var out = String("[")
    for i in range(len(reads)):
        if i > 0:
            out += ", "
        out += String(reads[i])
    out += "]"
    return out^


def _debug_layout(layout: Optional[List[UInt8]]) -> String:
    """A layout row as Rust's `{:?}` writes an `Option<Vec<u8>>`."""
    if layout is None:
        return String("None")
    var out = String("Some([")
    ref bytes = layout.value()
    for i in range(len(bytes)):
        if i > 0:
            out += ", "
        out += String(Int(bytes[i]))
    out += "])"
    return out^


def _pass_pages(reads: List[Read]) -> Int:
    """How many pages of the tables the pass over an old store `reads`
    scanned."""
    return (
        _pages_of(reads, String(keys.JOB))
        + _pages_of(reads, String(keys.ALLOCATION))
        + _pages_of(reads, String(keys.INDEX))
    )


def _indexes_agree[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String, what: String) raises:
    """Raises `"<name>: <what>"` unless the index entries stored are the ones a
    scan of the rows gives."""
    var entries: OrderedSet[String]
    try:
        entries = jobs.index_entries()
    except e:
        raise Error(name + ": reads: " + String(e))
    var scanned: OrderedSet[String]
    try:
        scanned = jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))
    check(entries == scanned, name, what)


def _start[
    B: Backend
](rg: Rig[B], name: String) raises -> JobStore[Interfere[Shared[B.S]], RandomIds]:
    """A start of the job store: the clock a second on, the reads cleared, the
    store opened again and its boot raise made, which must raise the one queued
    job's floor."""
    rg.tick()
    _ = rg.store[].take_reads()
    var jobs = _opened(rg)
    var boot: StoreTime
    try:
        boot = rg.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))
    var raised: Int
    try:
        raised = jobs.raise_at_boot(boot)
    except e:
        raise Error(name + ": the queued job's floor: " + String(e))
    expect_eq(raised, 1, name, "the queued job's floor")
    return jobs^


def _read_only_live(
    name: String, reads: List[Read], done: JobId, live: List[String]
) raises:
    """Raises unless `reads` (an open and a boot raise) scanned none of the
    tables and index spaces whole, read neither row of the finished job `done`,
    and read every row of `live`."""
    var history = List[String]()
    history.append(String(keys.ALLOCATION))
    history.append(String(keys.CALLBACK))
    history.append(String(keys.INDEX))
    history.append(String(keys.FREED))
    history.append(String(keys.JOB))
    for i in range(len(history)):
        check(
            not _scanned(reads, history[i]),
            name,
            "the start scanned all of "
            + history[i]
            + ": "
            + _debug_reads(reads),
        )
    var rows = List[String]()
    rows.append(keys.job(done))
    rows.append(keys.allocation(done))
    for i in range(len(rows)):
        check(
            not _got(reads, rows[i]),
            name,
            "the start read " + rows[i] + ", a row of a finished job",
        )
    for i in range(len(live)):
        check(
            _got(reads, live[i]),
            name,
            "the start did not read " + live[i],
        )


def a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds[
    B: Backend
](backend: B) raises:
    """A backlog of ended jobs and freed allocations past their windows, more
    than two ticks delete, drains at `SWEEP_PAGES` pages of `SWEEP_BATCH` rows
    of each a tick, every tick but the last a full one, in as many ticks as that
    rate takes and no more; and no commit of any tick carries more changes than
    a page of the rows does, so no transaction of the drain grows with the
    backlog (what holds each one inside the store's statement timeout, however
    many rows wait). Catches a sweep that takes one page a tick from the start
    (a backlog that drains over weeks), one that takes every due row in one tick
    (a transaction as long as the backlog), and one that commits a whole tick's
    pages at once."""
    var name = String(
        "a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds"
    )
    var rg = rig(backend)
    # One finished job alone: the changes the tick's commit of one row of each
    # kind makes.
    var one = _finished(rg, "fx-one")
    var job = job_of(rg, one)
    var allocation = allocation_of(rg, one)
    rg.clock.advance_ns(PAST_EVERY_WINDOW_NS)
    _ = rg.store[].take_widest_batch()
    var swept = _tick(rg.jobs)
    check(
        len(swept) == 1 and swept[0] == one,
        name,
        "the tick did not delete the one finished job",
    )
    var per_row = rg.store[].take_widest_batch()
    check(per_row > 0, name, "the tick deleted nothing")
    var page = UInt64(SWEEP_BATCH) * per_row

    var rate = SWEEP_PAGES * SWEEP_BATCH
    var backlog = 2 * rate + 3
    var ids = List[JobId]()
    for n in range(backlog):
        ids.append(job_id(String("fx-") + _five(n)))
    var start = 0
    while start < backlog:
        var stop = min(start + SWEEP_BATCH, backlog)
        var bulk = Txn()
        for i in range(start, stop):
            var copy = job.copy()
            copy.id = ids[i].copy()
            var freed = allocation.copy()
            freed.job = ids[i].copy()
            bulk = bulk^.put(
                keys.job(ids[i]), _job_bytes(copy), Cond.any()
            ).put(
                keys.allocation(ids[i]), _allocation_bytes(freed), Cond.any()
            )
        _commit_past(rg, bulk^, "unconditional puts commit")
        start = stop
    rg.reindex()

    var left_jobs = _rows_under(rg, String(keys.JOB))
    var left_allocations = _rows_under(rg, String(keys.ALLOCATION))
    check(
        left_jobs == backlog and left_allocations == backlog,
        name,
        "the backlog was not written",
    )
    var ticks = 0
    var most_ticks = (backlog + rate - 1) // rate
    while left_jobs != 0 or left_allocations != 0:
        ticks += 1
        check(
            ticks <= most_ticks,
            name,
            "the backlog took more ticks than its rate",
        )
        _ = _tick(rg.jobs)
        var now_jobs = _rows_under(rg, String(keys.JOB))
        var now_allocations = _rows_under(rg, String(keys.ALLOCATION))
        check(
            left_jobs - now_jobs == min(rate, left_jobs)
            and left_allocations - now_allocations
            == min(rate, left_allocations),
            name,
            "tick "
            + String(ticks)
            + " did not delete a full tick's rows of each kind",
        )
        var widest = rg.store[].take_widest_batch()
        check(
            widest <= page,
            name,
            "tick "
            + String(ticks)
            + " sent a commit of "
            + String(widest)
            + " changes, more than a page's "
            + String(page),
        )
        left_jobs = now_jobs
        left_allocations = now_allocations
    expect_eq(
        ticks,
        most_ticks,
        name,
        "the backlog did not drain in the ticks its rate takes",
    )
    var commits = rg.store[].commit_stats()
    _ = _tick(rg.jobs)
    check(
        rg.store[].commit_stats() == commits,
        name,
        "a tick with nothing left to delete committed",
    )


def a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store[
    B: Backend
](backend: B) raises:
    """A start (an open of the job store and its boot raise) reads the rows of
    the live jobs and allocations and of no finished job: no scan of the job,
    allocation, callback or freed spaces or of the index spaces whole, and no
    read of the row of a job that ended inside its window or of its freed
    allocation, while the rows of a queued job and of a running one and its
    booking are read. That holds over a store this build's layout passed over
    (whose ticks then pass over nothing), and over one whose layout row names
    another layout or none (a store an older build kept): there the first tick
    passes over the tables instead, puts the entry a row lacks and deletes the
    one no row calls for, and writes this build's layout, and the next tick
    passes over nothing. Catches a start that reads the history the windows
    keep (a start that grows with every job that ran), and a store an old build
    kept that is never passed over or passed over at every tick."""
    var name = String(
        "a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store"
    )
    var rg = rig(backend)
    var done = _finished(rg, "bt-done")
    var queued = rg.queue("bt-queued")
    var running = rg.running("bt-running")
    var live = List[String]()
    live.append(keys.job(queued))
    live.append(keys.job(running))
    live.append(keys.allocation(running))

    var jobs = _start(rg, name)
    _read_only_live(name, rg.store[].take_reads(), done, live)
    _ = _tick(jobs)
    check(
        not _scanned(rg.store[].take_reads(), String(keys.JOB)),
        name,
        "a tick over a store this layout passed over passed over it again",
    )

    var ended = job_of(rg, done)
    check(ended.retention_ends is not None, name, "an end")
    var due = keys.due(ended.retention_ends.value(), done)
    var stale = keys.due(StoreTime.ZERO, job_id("bt-gone"))
    var layouts = List[Optional[List[UInt8]]]()
    var old_layout = String("0\nidx/job/active/")
    layouts.append(
        Optional[List[UInt8]](List[UInt8](old_layout.as_bytes()))
    )
    layouts.append(Optional[List[UInt8]]())
    var built = keys.index_layout()
    for each in range(len(layouts)):
        var layout = layouts[each].copy()
        # What an older build can leave: an ended job without its entry, an
        # entry no row is behind, and the layout row of another layout or none.
        var txn = Txn().delete(due.copy(), Cond.any()).put(
            stale.copy(), List[UInt8](), Cond.any()
        )
        if layout is not None:
            txn = txn^.put(
                String(keys.INDEXED), layout.value().copy(), Cond.any()
            )
        else:
            txn = txn^.delete(String(keys.INDEXED), Cond.any())
        _commit_past(rg, txn^, "unconditional writes commit")
        var reopened = _start(rg, name)
        _read_only_live(name, rg.store[].take_reads(), done, live)
        check(
            _opt_eq(_raw_value(rg, String(keys.INDEXED)), layout),
            name,
            "the start wrote the layout row",
        )

        _ = _tick(reopened)
        var reads = rg.store[].take_reads()
        check(
            _scanned(reads, String(keys.JOB))
            and _scanned(reads, String(keys.ALLOCATION))
            and _scanned(reads, String(keys.INDEX)),
            name,
            "the first tick over the layout row "
            + _debug_layout(layout)
            + " did not pass over the tables",
        )
        check(
            rg.raw(due) is not None and rg.raw(stale) is None,
            name,
            "the pass did not put the missing entry and delete the stale one",
        )
        _indexes_agree(
            reopened, name, "the pass left the entries unlike the rows"
        )
        check(
            _opt_eq(
                _raw_value(rg, String(keys.INDEXED)),
                Optional[List[UInt8]](
                    List[UInt8](built.as_bytes())
                ),
            ),
            name,
            "the pass did not write this build's layout",
        )
        _ = rg.store[].take_reads()
        _ = _tick(reopened)
        check(
            not _scanned(rg.store[].take_reads(), String(keys.JOB)),
            name,
            "the tick after the pass ended passed over the tables again",
        )


def the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end[
    B: Backend
](backend: B) raises:
    """Over a store whose tables span more pages than a tick passes over, the
    pass goes a page at a time and at most `PASS_PAGES` pages a tick, every tick
    before the last a full one, from where the last tick stopped; it gives
    every row the entries it calls for (a row this build cannot read its unread
    entry), leaves an entry of a space it does not name, and writes the layout
    row only once its last page is done. Catches a pass that reads the tables
    in one tick (a tick as long as the history), one that starts over at each
    tick, and one that marks the store before it has passed over all of it."""
    var name = String(
        "the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end"
    )
    var rg = rig(backend)
    var template = _finished(rg, "ps-template")
    var job = job_of(rg, template)
    var rows = 2 * PASS_PAGES * SWEEP_BATCH + 1
    # Rows as an older build left them, without entries, past the job store.
    var start = 0
    while start < rows:
        var stop = min(start + SWEEP_BATCH, rows)
        var bulk = Txn()
        for n in range(start, stop):
            var copy = job.copy()
            copy.id = job_id(String("ps-") + _five(n))
            bulk = bulk^.put(keys.job(copy.id), _job_bytes(copy), Cond.any())
        _commit_past(rg, bulk^, "unconditional puts commit")
        start = stop
    var later = String("job/ps-later")
    # An entry of a space a later build names, which this one leaves as it is.
    var foreign = String("idx/later/space/ps-later")
    var later_row = List[UInt8]()
    later_row.append(LATER_FORMAT)
    var old = (
        Txn()
        .put(later.copy(), later_row^, Cond.any())
        .put(foreign.copy(), List[UInt8](), Cond.any())
        .delete(String(keys.INDEXED), Cond.any())
    )
    _commit_past(rg, old^, "unconditional writes commit")
    var jobs = _opened(rg)

    var ticks = 0
    while rg.raw(String(keys.INDEXED)) is None:
        ticks += 1
        check(ticks <= 40, name, "the pass did not end")
        _ = rg.store[].take_reads()
        _ = _tick(jobs)
        var read_ = _pass_pages(rg.store[].take_reads())
        var ended = rg.raw(String(keys.INDEXED)) is not None
        check(
            read_ == PASS_PAGES or (ended and read_ <= PASS_PAGES),
            name,
            "tick "
            + String(ticks)
            + " read "
            + String(read_)
            + " pages of the pass, not "
            + String(PASS_PAGES),
        )
    check(
        ticks > 2, name, "the pass ended in " + String(ticks) + " ticks"
    )
    _indexes_agree(jobs, name, "the pass left the entries unlike the rows")
    var unread = keys.unread(later)
    check(unread is not None, name, "an unread entry")
    check(
        rg.raw(unread.value()) is not None,
        name,
        "the row this build cannot read has no unread entry",
    )
    check(
        rg.raw(foreign) is not None,
        name,
        "the pass deleted an entry of a space this build does not name",
    )
    _ = rg.store[].take_reads()
    _ = _tick(jobs)
    expect_eq(
        _pass_pages(rg.store[].take_reads()),
        0,
        name,
        "a tick after the pass ended read a page of it",
    )


def a_forgotten_host_takes_its_reservation_row_with_it[
    B: Backend
](backend: B) raises:
    """A host forgotten by any of the three ways a host's row is deleted
    (silent and holding nothing, by its version, retired by the operator) has
    its reservation row (`hostbook/<host>`) deleted in the same commit, and a
    host that is kept keeps its own. Catches a reservation row that outlives its
    host, one row for every host that ever came and went."""
    var name = String("a_forgotten_host_takes_its_reservation_row_with_it")
    var rg = rig(backend)
    var hosts = List[String]()
    hosts.append("hb-silent")
    hosts.append("hb-version")
    hosts.append("hb-retired")
    hosts.append("hb-kept")
    for i in range(len(hosts)):
        try:
            _ = rg.jobs.hello_node(host(hosts[i]), hello_in("pool-a"))
        except e:
            raise Error("a hello: " + String(e))
        # As a placement on the host leaves it: the allocation id of the last
        # placement.
        var last = List[UInt8]()
        last.append(UInt8(ord("a")))
        _commit_past(
            rg,
            Txn().put(keys.hostbook(host(hosts[i])), last^, Cond.any()),
            "an unconditional put commits",
        )
    var grace = secs(30)
    rg.clock.advance_ns(grace + secs(1))
    try:
        _ = rg.jobs.hello_node(host("hb-kept"), hello_in("pool-a"))
    except e:
        raise Error("a hello: " + String(e))

    var row: Optional[NodeRow]
    try:
        row = rg.jobs.read_node(host("hb-version"))
    except e:
        raise Error("reads: " + String(e))
    check(row is not None, name, "a row")
    var at = row.value().version
    var forgot: Bool
    try:
        forgot = rg.jobs.forget_node(host("hb-version"), at)
    except e:
        raise Error(name + ": the row at its version: " + String(e))
    check(forgot, name, "the row at its version")
    check(
        rg.raw(keys.hostbook(host("hb-version"))) is None,
        name,
        "forgotten by its version",
    )
    var retired: Retire
    try:
        retired = rg.jobs.retire_node(host("hb-retired"), grace)
    except e:
        raise Error(name + ": the lost row: " + String(e))
    check(retired == Retire.retired(), name, "the lost row")
    check(
        rg.raw(keys.hostbook(host("hb-retired"))) is None, name, "retired"
    )
    var silent: List[HostId]
    try:
        silent = rg.jobs.forget_silent_nodes(grace)
    except e:
        raise Error(name + ": the silent row alone: " + String(e))
    var only = List[HostId]()
    only.append(host("hb-silent"))
    check(silent == only, name, "the silent row alone")
    check(
        rg.raw(keys.hostbook(host("hb-silent"))) is None,
        name,
        "forgotten as silent",
    )
    check(
        rg.raw(keys.hostbook(host("hb-kept"))) is not None,
        name,
        "the reservation row of a host heard within the grace was deleted",
    )
