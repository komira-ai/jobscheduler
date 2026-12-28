# =============================================================================
# tail_cases_more.mojo: the last eight tail counter scenarios and the runner of
# all sixteen.
#
# The port of the rest of crates/js-usage/tests/tail_cases/mod.rs (the first
# eight scenarios are in `js_usage.tail_cases`). Test support, part of the package
# for the reason `js_usage.testkit` is.
#
# Differences from the Rust code:
# - `a_flush_waits_for_one_under_way_and_writes_what_it_put_back` runs on three
#   threads (komira's `fork_join`), as the Rust scenario does on channels: the
#   first flush is held inside its transaction (`Wrapped.hold_next_batch`), the
#   second is started once the first is inside, and a third thread releases the
#   first once the cell counts the second among the flushes waiting on the gate
#   (`TailCell.waiting`). The channels are atomic progress events that the
#   threads spin on; the scenario reads no clock.
# - `run_all` runs the sixteen and names the one that failed.
# =============================================================================

from std.memory import ArcPointer, Pointer

from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join
from js_state import Store

from .minute import NodeMinute
from .tail import (
    TAIL_WRITE_TRIES,
    TailCell,
    TailDelta,
    TailFlush,
    TailSinkError,
    TailTotals,
)
from .tail_cases import (
    a_conflicting_write_is_retried_not_lost,
    a_newer_row_version_is_skipped_not_fatal,
    a_write_beaten_on_every_try_waits_for_the_next_flush,
    an_edges_row_that_does_not_read_refuses_the_set,
    counter_rows_with_no_edges_row_are_refused_and_left,
    every_counter_is_stored_in_its_own_row_and_read_back,
    tail_counter_deltas_from_two_writers_both_land,
    tail_counters_with_other_bucket_edges_are_refused_and_not_misread,
)
from .tail_sink import StoreTailSink
from .tail_kit import (
    EDGES_KEY,
    STARTED,
    add_and_flush,
    counter_row,
    edges,
    edges_row,
    every,
    expect,
    flush_err,
    load_err,
    one_backfill,
    other_edges,
    rows,
    same_rows,
    sink,
    totals,
)
from .testkit import StoreFactory, Wrapped, down, host, put
from .curves import ProfileCurves
from .key import ProfileKey
from .profile_store import ProfileStore
from .ring import RunMinute, RunSeries
from .store import NodeSeries


def a_store_that_cannot_be_written_costs_counters_only[F: StoreFactory](f: F) raises:
    """Asserts that a store that cannot be written costs the counters only: the
    failed flush is an error and is counted, the delta waits and lands once at the
    next flush that can write; and that a store that cannot be read fails the load
    with the store's error, and a flush, whose counts then wait. Catches: a failed
    write that loses its delta or applies it twice, a failure no counter shows, and
    a load failure read as zero counters stored."""
    var store = f.open()
    var s = sink(store)
    store[].set_fail_batch(True)
    s.add(every())
    expect(flush_err(s) == TailSinkError.store(down()), "the write fails (1)")
    expect(flush_err(s) == TailSinkError.store(down()), "the write fails (2)")
    expect(s.counters().writes_failed == 2, "two failures are counted")
    expect(s.pending() == every(), "the delta waits")
    store[].set_fail_batch(False)
    expect(s.flush() == TailFlush.Written, "the delta lands")
    expect(s.pending() == TailDelta(), "nothing is left waiting")
    expect(sink(store).load() == totals(every()), "the delta landed once")

    store[].set_fail_scan_prefix(True)
    s.add(every())
    expect(flush_err(s) == TailSinkError.store(down()), "the scan fails")
    expect(s.pending() == every(), "the counts wait")
    expect(s.counters().writes_failed == 3, "the third failure is counted")
    expect(load_err(s) == TailSinkError.store(down()), "the load fails")


def a_flush_with_nothing_waiting_writes_nothing[F: StoreFactory](f: F) raises:
    """Asserts that a flush with nothing waiting asks nothing of the store.
    Catches: a write on every flush, which would grow the change feed with no
    count changed."""
    var store = f.open()
    var s = sink(store)
    expect(s.flush() == TailFlush.Idle, "an empty flush is idle")
    s.add(TailDelta())
    expect(s.flush() == TailFlush.Idle, "an empty delta is idle")
    expect(store[].txn_count() == 0, "the store was not asked")
    expect(len(rows(store)) == 0, "nothing is stored")


def stored_counters_saturate[F: StoreFactory](f: F) raises:
    """Asserts that every stored counter saturates at the end of its range: a
    count at its largest value stays there, and the sum stops at either end.
    Catches: a count or a sum that wraps, which would turn a long-running total
    into a small or negative number."""
    var store = f.open()
    var s = sink(store)
    var high = TailDelta()
    high.started_on_marked = UInt64.MAX
    high.error_sum_ms = Int64.MAX
    add_and_flush(s, high)
    add_and_flush(s, high)
    var loaded = sink(store).load()
    expect(loaded.started_on_marked == UInt64.MAX, "the count saturates")
    expect(loaded.error_sum_ms == Int64.MAX, "the sum saturates high")
    var low = TailDelta()
    low.error_sum_ms = Int64.MIN
    for _ in range(3):
        add_and_flush(s, low)
    expect(sink(store).load().error_sum_ms == Int64.MIN, "the sum saturates low")


struct _Events(Movable):
    """The progress events of the three threads of the scenario, and what each
    flush returned."""

    var entered: ArcPointer[AtomicI64]
    var release: ArcPointer[AtomicI64]
    var last_returned: AtomicI64
    var last_returned_at_release: AtomicI64
    var waiting_at_release: AtomicI64
    # 0 not yet; first flush: 1 the store failure, 2 another outcome;
    # final flush: 1 written, 2 idle, 3 failed.
    var first_result: AtomicI64
    var last_result: AtomicI64

    def __init__(out self):
        self.entered = ArcPointer[AtomicI64](AtomicI64(Int64(0)))
        self.release = ArcPointer[AtomicI64](AtomicI64(Int64(0)))
        self.last_returned = AtomicI64(Int64(0))
        self.last_returned_at_release = AtomicI64(Int64(-1))
        self.waiting_at_release = AtomicI64(Int64(-1))
        self.first_result = AtomicI64(Int64(0))
        self.last_result = AtomicI64(Int64(0))


struct _Flushes[
    S: Store, so: Origin[mut=False], eo: Origin[mut=True]
](ForkJoinBody):
    """Thread 0 is the first flush, thread 1 the final one, thread 2 the test."""

    var sink: Pointer[StoreTailSink[Wrapped[Self.S]], Self.so]
    var events: Pointer[_Events, Self.eo]

    def __init__(
        out self,
        sink: Pointer[StoreTailSink[Wrapped[Self.S]], Self.so],
        events: Pointer[_Events, Self.eo],
    ):
        self.sink = sink
        self.events = events

    def run(self, tid: Int) raises:
        ref s = self.sink[]
        ref events = self.events[]
        if tid == 0:
            try:
                _ = s.flush()
                events.first_result.store(Int64(2))
            except e:
                if e == TailSinkError.store(down()):
                    events.first_result.store(Int64(1))
                else:
                    events.first_result.store(Int64(2))
        elif tid == 1:
            # The final flush starts once the first is inside its write.
            while events.entered[].load() == Int64(0):
                pass
            try:
                if s.flush() == TailFlush.Written:
                    events.last_result.store(Int64(1))
                else:
                    events.last_result.store(Int64(2))
            except e:
                events.last_result.store(Int64(3))
            _ = events.last_returned.fetch_add(Int64(1))
        else:
            # The test: it lets the first flush go once the final one is
            # counted among the waiters on the gate (or has returned, which the
            # gate forbids).
            while (
                s.cell()[].waiting.load() != Int64(1)
                and events.last_returned.load() == Int64(0)
            ):
                pass
            events.waiting_at_release.store(s.cell()[].waiting.load())
            events.last_returned_at_release.store(events.last_returned.load())
            events.release[].store(Int64(1))


def a_flush_waits_for_one_under_way_and_writes_what_it_put_back[
    F: StoreFactory
](f: F) raises:
    """Asserts that a flush that starts while another is writing waits for it:
    the first write fails and puts its counts back, and the second (the final
    flush at shutdown) writes them, so a sink opened afterwards reads them. The
    first flush is held inside its transaction until the cell counts the second
    among the flushes waiting on the gate; the second had not returned by then.
    Catches: a final flush that returns with nothing written while an earlier
    flush still holds counts it then puts back, which loses them from the store
    although the shutdown flushed."""
    var store = f.open()
    var s = sink(store)
    var events = _Events()
    store[].hold_next_batch(events.entered, events.release, True)
    s.add(one_backfill())
    var flushes = _Flushes(Pointer(to=s), Pointer(to=events))
    fork_join(flushes, 3)
    expect(events.waiting_at_release.load() == 1, "the final flush was counted waiting")
    expect(
        events.last_returned_at_release.load() == 0,
        "the final flush returned before the first let go",
    )
    expect(events.first_result.load() == 1, "the first write fails")
    expect(events.last_result.load() == 1, "the final flush writes them")
    var cell = s.cell()
    ref state = cell[]
    expect(state.waiting.load() == 0, "no flush is left waiting")
    expect(state.flushing.try_lock(), "the flushes kept the gate")
    state.flushing.unlock()
    expect(s.pending() == TailDelta(), "nothing is left waiting")
    expect(sink(store).load() == totals(one_backfill()), "the store holds them")


def counts_added_during_a_write_wait_for_the_next_flush[F: StoreFactory](f: F) raises:
    """Asserts that counts added while a write is under way wait for the next
    flush, whether the write lands or fails, and that a failed write puts its own
    counts back beside them once: after a landed write the store holds only what it
    carried; after a failed one both wait, and the next flush writes each once.
    Catches: counts added during a write dropped by it, or written by it although
    it read the rows before they came; and a failed write that puts its counts back
    over (or twice beside) the ones added meanwhile."""
    var store = f.open()
    var s = sink(store)
    var one = one_backfill()
    var two = TailDelta()
    two.ended_unestimated = 2
    store[].on_next_batch(Optional[ArcPointer[TailCell]](s.cell()), two, False)
    s.add(one)
    expect(s.flush() == TailFlush.Written, "the write lands")
    expect(s.pending() == two, "what was added during the write waits")
    expect(sink(store).load() == totals(one), "the store holds only what it carried")

    store[].on_next_batch(Optional[ArcPointer[TailCell]](s.cell()), one, True)
    expect(flush_err(s) == TailSinkError.store(down()), "the write fails")
    var both = two.copy()
    both.merge(one)
    expect(s.pending() == both, "both wait, once each")
    expect(s.flush() == TailFlush.Written, "the next flush writes both")
    var all = totals(one)
    all.add(both)
    expect(sink(store).load() == all, "each landed once")


def a_conflict_on_one_row_leaves_no_part_of_a_delta_written[F: StoreFactory](f: F) raises:
    """Asserts that a delta of many counters is one transaction: while another
    writer changes one of its rows under every try, no other row is written, and
    once a try gets through, every counter lands, the other writer's change
    included. Catches: a write that commits row by row, leaving part of a delta in
    the store when one row conflicts."""
    var store = f.open()
    put(store, EDGES_KEY, edges_row(edges()))
    var s = sink(store)
    for n in range(TAIL_WRITE_TRIES):
        store[].queue_after_scan_prefix(STARTED, counter_row(1, UInt64(n) + 1))
    s.add(every())
    expect(
        flush_err(s) == TailSinkError.conflict(TAIL_WRITE_TRIES),
        "the write gave up with a conflict",
    )
    var held = rows(store)
    expect(len(held) == 2, "only the edges and the other writer's row are stored")
    expect(held[0].key == EDGES_KEY and held[0].row.value == edges_row(edges()), "edges")
    expect(
        held[1].key == STARTED
        and held[1].row.value == counter_row(1, UInt64(TAIL_WRITE_TRIES)),
        "the other writer's row",
    )

    store[].queue_after_scan_prefix(STARTED, counter_row(1, 100))
    expect(s.flush() == TailFlush.Written, "a try gets through")
    var expected = totals(every())
    expected.started_on_marked += 100
    expect(sink(store).load() == expected, "every counter landed")


def edges_written_between_a_read_and_a_write_refuse_it[F: StoreFactory](f: F) raises:
    """Asserts that edges another writer stores between this write's read and its
    commit refuse the write: edges first written meanwhile, and edges replaced
    meanwhile. The write is tried again, finds the other edges, and writes nothing;
    the rows are the other writer's. Catches: counts of one set of ranges added to
    buckets of another, through a write that does not hold the edges it read."""
    var refused = TailSinkError.other_edges(other_edges(), edges())
    var created = f.open()
    var s = sink(created)
    created[].queue_after_scan_prefix(EDGES_KEY, edges_row(other_edges()))
    s.add(every())
    expect(flush_err(s) == refused, "edges written meanwhile refuse the write")
    var only = rows(created)
    expect(len(only) == 1, "only the other writer's edges are stored")
    expect(
        only[0].key == EDGES_KEY and only[0].row.value == edges_row(other_edges()),
        "the other writer's edges",
    )

    var replaced = f.open()
    put(replaced, EDGES_KEY, edges_row(edges()))
    put(replaced, "usage/tail/backfilled", counter_row(1, 5))
    var t = sink(replaced)
    replaced[].queue_after_scan_prefix(EDGES_KEY, edges_row(other_edges()))
    t.add(every())
    expect(flush_err(t) == refused, "edges replaced meanwhile refuse the write")
    var held = rows(replaced)
    expect(len(held) == 2, "two rows are stored")
    expect(
        held[0].key == "usage/tail/backfilled"
        and held[0].row.value == counter_row(1, 5),
        "the counter row is as it was",
    )
    expect(
        held[1].key == EDGES_KEY and held[1].row.value == edges_row(other_edges()),
        "the edges are the other writer's",
    )


def tail_rows_leave_the_node_and_profile_rows_as_they_read[
    F: StoreFactory
](f: F) raises:
    """Asserts the compatibility of the new key space with the store as an earlier
    release left it: a store holding only node and profile rows (what a release
    before the tail counters wrote) loads as zero counters and takes them; and the
    tail rows written beside those rows leave the node series and the profile store
    reading exactly what they read before (an earlier release reads only those two
    prefixes). Catches: tail rows under a prefix an older reader scans, or a sink
    that takes another key space's rows for its own."""
    var store = f.open()
    var h = host("h")
    var minute = NodeMinute(
        minute=120, cpu_millis=5, ws_max_bytes=6, leases=1
    )
    var series = NodeSeries[Wrapped[F.S]](store.copy())
    var written = List[NodeMinute]()
    written.append(minute)
    series.append(h, written)
    var profiles = ProfileStore[Wrapped[F.S]].open(
        store.copy(), ProfileCurves(), 1 << 20, 0
    )
    var key = ProfileKey.parse("k")
    var run = List[RunMinute]()
    for m in range(3):
        run.append(RunMinute(minute=UInt32(m), cores_milli=1000, ws_bytes=1 << 20))
    _ = profiles.run_ended(key, RunSeries(minutes=run^, flags=0), 0)
    var before = profiles.profile(key)

    var s = sink(store)
    expect(s.load() == TailTotals(), "the earlier release's store loads as zero")
    add_and_flush(s, every())

    var read = series.read_range(h, 0, 1000, 10)
    expect(len(read) == 1 and read[0] == minute, "the node series reads as before")
    var reopened = ProfileStore[Wrapped[F.S]].open(
        store.copy(), ProfileCurves(), 1 << 20, 0
    )
    expect(reopened.corrupt_rows() == 0, "no profile row is corrupt")
    expect(len(reopened) == len(profiles), "the profile store holds the same keys")
    var after = reopened.profile(key)
    expect(
        Bool(before) and Bool(after) and before.value() == after.value(),
        "the profile reads as before",
    )


comptime SCENARIOS: Int = 16


def scenario_name(i: Int) -> String:
    """The name of scenario `i`, in the order `run_all` runs them."""
    if i == 0:
        return "every_counter_is_stored_in_its_own_row_and_read_back"
    if i == 1:
        return "tail_counter_deltas_from_two_writers_both_land"
    if i == 2:
        return "a_conflicting_write_is_retried_not_lost"
    if i == 3:
        return "a_write_beaten_on_every_try_waits_for_the_next_flush"
    if i == 4:
        return "tail_counters_with_other_bucket_edges_are_refused_and_not_misread"
    if i == 5:
        return "an_edges_row_that_does_not_read_refuses_the_set"
    if i == 6:
        return "counter_rows_with_no_edges_row_are_refused_and_left"
    if i == 7:
        return "a_newer_row_version_is_skipped_not_fatal"
    if i == 8:
        return "a_store_that_cannot_be_written_costs_counters_only"
    if i == 9:
        return "a_flush_with_nothing_waiting_writes_nothing"
    if i == 10:
        return "stored_counters_saturate"
    if i == 11:
        return "a_flush_waits_for_one_under_way_and_writes_what_it_put_back"
    if i == 12:
        return "counts_added_during_a_write_wait_for_the_next_flush"
    if i == 13:
        return "a_conflict_on_one_row_leaves_no_part_of_a_delta_written"
    if i == 14:
        return "edges_written_between_a_read_and_a_write_refuse_it"
    return "tail_rows_leave_the_node_and_profile_rows_as_they_read"


def run_scenario[F: StoreFactory](f: F, i: Int) raises:
    """Runs scenario `i` over `f`."""
    if i == 0:
        every_counter_is_stored_in_its_own_row_and_read_back(f)
    elif i == 1:
        tail_counter_deltas_from_two_writers_both_land(f)
    elif i == 2:
        a_conflicting_write_is_retried_not_lost(f)
    elif i == 3:
        a_write_beaten_on_every_try_waits_for_the_next_flush(f)
    elif i == 4:
        tail_counters_with_other_bucket_edges_are_refused_and_not_misread(f)
    elif i == 5:
        an_edges_row_that_does_not_read_refuses_the_set(f)
    elif i == 6:
        counter_rows_with_no_edges_row_are_refused_and_left(f)
    elif i == 7:
        a_newer_row_version_is_skipped_not_fatal(f)
    elif i == 8:
        a_store_that_cannot_be_written_costs_counters_only(f)
    elif i == 9:
        a_flush_with_nothing_waiting_writes_nothing(f)
    elif i == 10:
        stored_counters_saturate(f)
    elif i == 11:
        a_flush_waits_for_one_under_way_and_writes_what_it_put_back(f)
    elif i == 12:
        counts_added_during_a_write_wait_for_the_next_flush(f)
    elif i == 13:
        a_conflict_on_one_row_leaves_no_part_of_a_delta_written(f)
    elif i == 14:
        edges_written_between_a_read_and_a_write_refuse_it(f)
    else:
        tail_rows_leave_the_node_and_profile_rows_as_they_read(f)


def run_all[F: StoreFactory](f: F) raises:
    """Runs every scenario over `f`; a scenario that fails raises an `Error`
    whose text starts with its name."""
    for i in range(SCENARIOS):
        try:
            run_scenario(f, i)
        except e:
            raise Error(scenario_name(i) + ": " + String(e))
