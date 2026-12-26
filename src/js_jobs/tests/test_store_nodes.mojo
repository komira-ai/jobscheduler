# =============================================================================
# test_store_nodes.mojo: the presence table of the job store
# (`store/nodes.mojo` and `store/nodes_forget.mojo`), on the in-memory `Fake`
# store.
#
# The Rust code has no unit tests for `store/nodes.rs` of its own: its
# behaviour is pinned by the suite (`js_jobs_suite`), whose cases need the
# suite's rig and are not ported here. These tests state what each function
# reads and writes.
#
# Differences from the Rust code: none (new tests); the store is a `Fake` over
# a `ManualClock` the tests advance, and a beat's update is a struct that
# implements `NodeUpdate`.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, FAKE_SYNC_COST_NS, Fake, Flaw, StoreTime, Txn, Version
from js_types import HostId, JobId, Shape
from js_wire import Phase

from js_jobs._log import LogSink
from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import Carried
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.keys import cordon as cordon_key
from js_jobs.keys import hostbook as hostbook_key
from js_jobs.keys import node as node_key
from js_jobs.keys import pool as pool_key
from js_jobs.keys import taint as taint_key
from js_jobs.node import (
    AppliedBeat,
    Kept,
    NodeHello,
    NodeRecord,
    NodeRow,
    NodeState,
    Orphan,
    Retire,
    SessionDigest,
)
from js_jobs.store._io import get_row
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.nodes import (
    NodeUpdate,
    REFUSE_NONE,
    REFUSE_NO_SESSION,
    REFUSE_STALE_EPOCH,
    REFUSE_SUPERSEDED,
    applied,
    beat_node,
    heard_within,
    hello_node,
    hello_node_in_pool,
    hello_record,
    live_elsewhere,
    live_nodes,
    live_nodes_reusing,
    nodes,
    pool_admits,
    read_node,
    refusal,
    settle_node,
)
from js_jobs.store.nodes_forget import (
    forget_node,
    forget_silent_nodes,
    forget_txn,
    retire_node,
)
from js_jobs.store.unclean import unclean_nodes

comptime Core = _Core[Fake, RandomIds]
comptime _SEC: UInt64 = 1_000_000_000


def _core(clock: ManualClock) -> Core:
    return Core(
        ArcPointer[Fake](Fake.with_flaw(clock.copy(), Flaw.NONE)),
        RandomIds(),
        SCHEMA_VERSION,
    )


def _host(text: String) -> HostId:
    try:
        return HostId.new(text)
    except:
        abort("a host id")


def _hello(pool: String, process: Optional[String]) -> NodeHello:
    return NodeHello(
        session=Optional[SessionDigest](),
        pool=pool,
        claim=Optional[Shape](),
        shape=Optional[Shape](),
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=process.copy(),
        agent_version=Optional[String](),
        swap_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
        silence_limit_ms=Optional[UInt64](),
    )


def _plain() -> NodeHello:
    return _hello("pool", Optional[String]())


def _put_raw(core: Core, key: String, value: List[UInt8]):
    try:
        var outcome = core.store[].txn(Txn().put(key, value.copy(), Cond.any()))
        if not outcome.is_ok():
            abort("a row was refused")
    except:
        abort("a row")


def _row_exists(core: Core, key: String) -> Bool:
    try:
        return Bool(get_row(core, key))
    except:
        abort("a read")


@fieldwise_init
struct _Ready(NodeUpdate, Copyable, Movable):
    """A beat's update that marks the first listing applied, counting its
    calls."""

    var calls: Int

    def update(mut self, record: NodeRecord) -> NodeState:
        self.calls += 1
        var state = record.state.copy()
        state.first_listing_pending = False
        return state^


def _now(clock: ManualClock) -> StoreTime:
    return StoreTime(clock.now_ns())


def test_a_refused_beat_is_answered_by_the_epoch_first_then_the_sequence() raises:
    """An older beat epoch is stale, a newer one has no session, and within
    the epoch a sequence no newer than the applied one is superseded; a beat
    with no sequence is applied. Catches the checks made in another order, or
    a sequence of another epoch counted."""
    var clock = ManualClock()
    var record = hello_record(_host("a"), _plain(), Optional[NodeRow](), _now(clock))
    record.epoch = 3
    record.last_beat = Optional[AppliedBeat](AppliedBeat(epoch=3, seq=Optional[UInt64](5)))
    assert_equal(refusal(record, 2, Optional[UInt64](9)), REFUSE_STALE_EPOCH)
    assert_equal(refusal(record, 4, Optional[UInt64](1)), REFUSE_NO_SESSION)
    assert_equal(refusal(record, 3, Optional[UInt64](5)), REFUSE_SUPERSEDED)
    assert_equal(refusal(record, 3, Optional[UInt64](4)), REFUSE_SUPERSEDED)
    assert_equal(refusal(record, 3, Optional[UInt64](6)), REFUSE_NONE)
    assert_equal(refusal(record, 3, Optional[UInt64]()), REFUSE_NONE)
    record.last_beat = Optional[AppliedBeat](AppliedBeat(epoch=2, seq=Optional[UInt64](99)))
    assert_equal(refusal(record, 3, Optional[UInt64](1)), REFUSE_NONE)


def test_the_applied_beat_keeps_the_highest_sequence_of_its_epoch() raises:
    """`applied` keeps the larger of the new and the stored sequence within an
    epoch, keeps the stored one for a beat with none, and forgets another
    epoch's. Catches a beat that moves the applied sequence back."""
    var last = Optional[AppliedBeat](AppliedBeat(epoch=1, seq=Optional[UInt64](7)))
    assert_equal(applied(last, 1, Optional[UInt64](9)).seq.value(), 9)
    assert_equal(applied(last, 1, Optional[UInt64](3)).seq.value(), 7)
    assert_equal(applied(last, 1, Optional[UInt64]()).seq.value(), 7)
    assert_false(Bool(applied(last, 2, Optional[UInt64]()).seq))
    assert_equal(applied(last, 2, Optional[UInt64](1)).seq.value(), 1)
    assert_false(Bool(applied(Optional[AppliedBeat](), 1, Optional[UInt64]()).seq))


def test_a_hello_record_takes_the_next_epoch_and_keeps_what_a_hello_does_not_change() raises:
    """A hello over a row takes the next epoch (saturating), starts with no
    load, no beat and the first listing pending, and keeps the listing-clean
    flag, the orphans and the carried fields. Catches a hello that forgets an
    orphan's age, or a later build's fields."""
    var clock = ManualClock()
    var first = hello_record(_host("a"), _plain(), Optional[NodeRow](), _now(clock))
    assert_equal(first.epoch, 1)
    assert_true(first.state.last_listing_clean)
    assert_true(first.state.first_listing_pending)
    var before = first.copy()
    before.epoch = UInt64.MAX
    before.state.last_listing_clean = False
    before.state.first_listing_pending = False
    _ = before.state.orphans.insert("c1", Orphan(first_seen=StoreTime(5), end_asked=True))
    before.carried.insert(900, [UInt8(4)])
    before.last_beat = Optional[AppliedBeat](AppliedBeat(epoch=1, seq=Optional[UInt64]()))
    var again = hello_record(
        _host("a"), _plain(), Optional[NodeRow](NodeRow(before.copy(), Version(3))), StoreTime(77)
    )
    assert_equal(again.epoch, UInt64.MAX)
    assert_false(again.state.last_listing_clean)
    assert_true(again.state.first_listing_pending)
    assert_false(Bool(again.last_beat))
    assert_equal(again.heard_at.ns, 77)
    assert_equal(len(again.state.orphans), 1)
    assert_true(again.state.orphans.get("c1").value().end_asked)
    assert_equal(again.carried.get(900).value()[0], 4)


def test_a_row_is_heard_within_the_grace_inclusive_and_saturates() raises:
    """A row heard exactly `grace` before now is within it, one nanosecond
    older is not, and the longest grace reaches every row. Catches an
    exclusive comparison or an overflow."""
    assert_true(heard_within(StoreTime(10), 5, StoreTime(15)))
    assert_false(heard_within(StoreTime(10), 5, StoreTime(16)))
    assert_true(heard_within(StoreTime(10), UInt64.MAX, StoreTime(UInt64.MAX)))


def test_a_hello_of_the_agent_process_the_row_names_takes_the_host_over_at_once() raises:
    """`live_elsewhere` is true for a lately heard row unless the hello names
    the same agent process; a hello that names none never matches. Catches a
    takeover refused for the process that lost its session."""
    var record = hello_record(
        _host("a"), _hello("pool", Optional[String]("p1")), Optional[NodeRow](), StoreTime(10)
    )
    var same = _hello("pool", Optional[String]("p1"))
    var other = _hello("pool", Optional[String]("p2"))
    assert_false(live_elsewhere(record, same, 5, StoreTime(12)))
    assert_true(live_elsewhere(record, other, 5, StoreTime(12)))
    assert_true(live_elsewhere(record, _plain(), 5, StoreTime(12)))
    assert_false(live_elsewhere(record, other, 5, StoreTime(16)))


def test_a_hello_writes_the_next_epoch_at_the_stores_time() raises:
    """`hello_node` writes epoch 1 for a host with no row, then the next epoch
    over it at the store's new time, and `read_node` returns what was written
    with its version. Catches two hellos that take one epoch."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = _host("a")
    assert_false(Bool(read_node(core, host)))
    clock.advance_ns(3 * _SEC)
    var first = hello_node(core, host, _plain())
    assert_equal(first.record.epoch, 1)
    assert_equal(first.record.heard_at.ns, 3 * _SEC)
    assert_true(read_node(core, host).value() == first)
    clock.advance_ns(2 * _SEC)
    var second = hello_node(core, host, _plain())
    assert_equal(second.record.epoch, 2)
    assert_equal(second.record.heard_at.ns, 5 * _SEC + FAKE_SYNC_COST_NS)
    assert_true(second.version > first.version)


def test_a_beat_is_applied_once_per_sequence_and_refused_by_epoch() raises:
    """A beat of the row's epoch is applied and records its sequence; the same
    sequence is superseded, a newer one applied, an older epoch stale, a newer
    epoch or no row no session; a refused beat does not call the update or
    write. Catches a beat applied twice, or an update called for a refusal."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = _host("a")
    var update = _Ready(0)
    assert_true(beat_node(core, host, 1, Optional[UInt64](1), update).is_no_session())
    var hello = hello_node(core, host, _plain())
    clock.advance_ns(_SEC)
    var beat = beat_node(core, host, 1, Optional[UInt64](1), update)
    assert_true(beat.is_applied())
    var row = beat.row().value().copy()
    assert_false(row.record.state.first_listing_pending)
    assert_equal(row.record.heard_at.ns, _SEC + FAKE_SYNC_COST_NS)
    assert_equal(row.record.last_beat.value().seq.value(), 1)
    assert_equal(update.calls, 1)
    assert_true(beat_node(core, host, 1, Optional[UInt64](1), update).is_superseded())
    assert_true(beat_node(core, host, 0, Optional[UInt64](9), update).is_stale_epoch())
    var future = beat_node(core, host, 2, Optional[UInt64](1), update)
    assert_true(future.is_no_session())
    assert_true(future.row().value() == row)
    assert_equal(update.calls, 1)
    assert_true(beat_node(core, host, 1, Optional[UInt64](2), update).is_applied())
    assert_true(beat_node(core, host, 1, Optional[UInt64](), update).is_applied())
    assert_equal(read_node(core, host).value().record.last_beat.value().seq.value(), 2)
    assert_equal(hello.record.epoch, 1)


def test_settle_node_writes_only_at_the_version_it_was_read() raises:
    """`settle_node` replaces a row's state at the version given and returns
    the new row; at an older version it writes nothing and answers nothing.
    Catches a settle that overwrites a beat that landed in between."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = _host("a")
    var row = hello_node(core, host, _plain())
    var state = row.record.state.copy()
    state.first_listing_pending = False
    var settled = settle_node(core, row, state.copy())
    assert_true(Bool(settled))
    assert_false(settled.value().record.state.first_listing_pending)
    assert_true(settled.value().version > row.version)
    assert_false(Bool(settle_node(core, row, state^)))


def test_nodes_lists_the_readable_rows_in_host_order_and_logs_the_others() raises:
    """`nodes` returns the store's time and the rows in host order, leaving out
    and logging a row that cannot be read; `live_nodes` keeps those heard
    within the grace and `live_nodes_reusing` takes a known row at its version
    as it is. Catches an unreadable row that fails the list."""
    var clock = ManualClock()
    var sink = LogSink.capturing()
    var core = _core(clock).with_log(sink.copy())
    _ = hello_node(core, _host("b"), _plain())
    clock.advance_ns(10 * _SEC)
    var late = hello_node(core, _host("a"), _plain())
    _put_raw(core, String("node/zzz"), [UInt8(0)])
    clock.advance_ns(_SEC)
    var read = nodes(core)
    assert_equal(read.now.ns, 11 * _SEC + 3 * FAKE_SYNC_COST_NS)
    assert_equal(len(read.rows), 2)
    assert_equal(read.rows[0].record.host.as_str(), "a")
    assert_equal(read.rows[1].record.host.as_str(), "b")
    var lines = sink.lines()
    assert_equal(len(lines), 1)
    assert_true(lines[0].startswith("WARN a node row this build cannot read is skipped key=node/zzz error="))
    var live = live_nodes(core, 5 * _SEC)
    assert_equal(len(live), 1)
    assert_equal(live[0].record.host.as_str(), "a")
    var known = OrderedMap[HostId, NodeRow]()
    var stale = late.copy()
    stale.record.epoch = 99
    _ = known.insert(_host("a"), stale^)
    var reused = live_nodes_reusing(core, 5 * _SEC, known)
    assert_equal(reused[0].record.epoch, 99)
    var other = OrderedMap[HostId, NodeRow]()
    var wrong = late.copy()
    wrong.version = Version(1)
    wrong.record.epoch = 99
    _ = other.insert(_host("a"), wrong^)
    assert_equal(live_nodes_reusing(core, 5 * _SEC, other)[0].record.epoch, 1)


def test_a_pool_admits_its_cap_of_hosts_and_a_host_with_a_row_is_not_new() raises:
    """`hello_node_in_pool` writes the host's row and the pool's admission row
    together, refuses a new host when the pool holds `cap` rows, and takes a
    host that has a row whatever the cap; `pool_admits` judges the same
    without writing. Catches a pool that admits past its cap."""
    var clock = ManualClock()
    var core = _core(clock)
    var grace = 30 * _SEC
    var first = hello_node_in_pool(core, _host("a"), _plain(), 1, grace)
    assert_equal(first.record.epoch, 1)
    assert_true(_row_exists(core, pool_key("pool")))
    assert_true(pool_admits(core, _host("a"), "pool", 1))
    assert_false(pool_admits(core, _host("b"), "pool", 1))
    assert_true(pool_admits(core, _host("b"), "pool", 2))
    var full = False
    try:
        _ = hello_node_in_pool(core, _host("b"), _plain(), 1, grace)
    except e:
        full = e == JobStoreError.pool_full(_host("b"), "pool")
    assert_true(full)
    assert_false(_row_exists(core, node_key(_host("b"))))
    clock.advance_ns(60 * _SEC)
    var again = hello_node_in_pool(core, _host("a"), _plain(), 1, grace)
    assert_equal(again.record.epoch, 2)


def test_a_host_heard_lately_is_live_to_another_agent_process_but_not_to_its_own() raises:
    """A hello into a pool for a host heard within the grace is `HostLive`
    unless it names the agent process the row names; after the grace any
    process takes the host. Catches a live session taken over by another
    process."""
    var clock = ManualClock()
    var core = _core(clock)
    var grace = 30 * _SEC
    var host = _host("a")
    _ = hello_node_in_pool(core, host, _hello("pool", Optional[String]("p1")), 4, grace)
    clock.advance_ns(5 * _SEC)
    var live = False
    try:
        _ = hello_node_in_pool(core, host, _hello("pool", Optional[String]("p2")), 4, grace)
    except e:
        live = e == JobStoreError.host_live(host)
    assert_true(live)
    var same = hello_node_in_pool(core, host, _hello("pool", Optional[String]("p1")), 4, grace)
    assert_equal(same.record.epoch, 2)
    clock.advance_ns(40 * _SEC)
    var taken = hello_node_in_pool(core, host, _hello("pool", Optional[String]("p2")), 4, grace)
    assert_equal(taken.record.epoch, 3)


def test_forget_node_deletes_the_row_and_its_reservation_only_at_the_version_read() raises:
    """`forget_node` deletes the node row and `hostbook/<host>` at the version
    given; at another version it deletes neither. `forget_txn` deletes the
    node row first. Catches a delete of a row a hello rewrote."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = _host("a")
    var row = hello_node(core, host, _plain())
    _put_raw(core, hostbook_key(host), [UInt8(1)])
    var txn = forget_txn(host, row.version)
    assert_equal(len(txn.ops), 2)
    assert_equal(txn.ops[0].key, node_key(host))
    assert_equal(txn.ops[1].key, hostbook_key(host))
    assert_false(forget_node(core, host, Version(row.version.n + 100)))
    assert_true(_row_exists(core, node_key(host)))
    assert_true(_row_exists(core, hostbook_key(host)))
    assert_true(forget_node(core, host, row.version))
    assert_false(_row_exists(core, node_key(host)))
    assert_false(_row_exists(core, hostbook_key(host)))


def test_forget_silent_nodes_forgets_a_silent_host_that_holds_nothing() raises:
    """A host silent for longer than the limit with no taint row loses its row
    and its reservation, and is returned; a host heard lately, and one with a
    taint row, keep theirs. Catches a forget of a host that holds something,
    or one heard lately."""
    var clock = ManualClock()
    var core = _core(clock)
    _ = hello_node(core, _host("gone"), _plain())
    _ = hello_node(core, _host("tainted"), _plain())
    _put_raw(core, taint_key(_host("tainted")), [UInt8(1)])
    _put_raw(core, hostbook_key(_host("gone")), [UInt8(1)])
    clock.advance_ns(100 * _SEC)
    _ = hello_node(core, _host("fresh"), _plain())
    var forgotten = forget_silent_nodes(core, 50 * _SEC)
    assert_equal(len(forgotten), 1)
    assert_equal(forgotten[0].as_str(), "gone")
    assert_false(_row_exists(core, node_key(_host("gone"))))
    assert_false(_row_exists(core, hostbook_key(_host("gone"))))
    assert_true(_row_exists(core, node_key(_host("tainted"))))
    assert_true(_row_exists(core, node_key(_host("fresh"))))


def test_retire_node_answers_absent_live_kept_or_retired() raises:
    """`retire_node` answers `Absent` for no row, `Refused(Live)` for a host
    heard within the grace, `Refused` of what holds a silent host (here a
    cordon), and `Retired` once nothing holds it, deleting the row. Catches a
    retirement of a live or cordoned host."""
    var clock = ManualClock()
    var core = _core(clock)
    var host = _host("a")
    var grace = 30 * _SEC
    assert_true(retire_node(core, host, grace).is_absent())
    _ = hello_node(core, host, _plain())
    var live = retire_node(core, host, grace)
    assert_true(live.is_refused())
    assert_true(live.kept().value() == Kept.Live)
    clock.advance_ns(60 * _SEC)
    _put_raw(core, cordon_key(host), [UInt8(1)])
    var cordoned = retire_node(core, host, grace)
    assert_true(cordoned.is_refused())
    assert_true(cordoned.kept().value() == Kept.Cordoned)
    assert_true(_row_exists(core, node_key(host)))
    try:
        _ = core.store[].txn(Txn().delete(cordon_key(host), Cond.any()))
    except:
        abort("a delete")
    assert_true(retire_node(core, host, grace).is_retired())
    assert_false(_row_exists(core, node_key(host)))


def test_forgetting_and_retiring_nodes_count_no_write_of_the_job_tables() raises:
    """A forget of a silent host and the retirement of an idle one each commit
    a claim transaction, and neither counts as a write of the job tables (the
    count `written()` reports), as in Rust, where only the dispatch, callback
    and whole claim paths count one. Catches a node claim counted as a job-table
    write, which moves `written()` and makes a caller's earlier `Written` read
    as stale."""
    var clock = ManualClock()
    var core = _core(clock)
    _ = hello_node(core, _host("gone"), _plain())
    _ = hello_node(core, _host("idle"), _plain())
    clock.advance_ns(100 * _SEC)
    var before = core.writes_load()
    var forgotten = forget_silent_nodes(core, 50 * _SEC)
    assert_equal(len(forgotten), 2)
    assert_equal(core.writes_load(), before)
    _ = hello_node(core, _host("idle"), _plain())
    clock.advance_ns(100 * _SEC)
    var after_hello = core.writes_load()
    assert_true(retire_node(core, _host("idle"), 30 * _SEC).is_retired())
    assert_equal(core.writes_load(), after_hello)


def test_a_host_settled_clean_again_leaves_the_unclean_set() raises:
    """A host whose row is settled unclean, then clean again, reads clean
    from its row and leaves the set `unclean_nodes` answers, both through the
    set kept by the job store's own write and through the store's feed.
    Catches a clean listing that is not written to the row, or one the kept
    set never drops (a host that would take no job again)."""
    var clock = ManualClock()
    var core = _core(clock)
    var early = _host("early")
    var late = _host("late")
    var row = hello_node(core, early, _plain())
    var unclean = row.record.state.copy()
    unclean.last_listing_clean = False
    var settled = settle_node(core, row, unclean^)
    assert_true(Bool(settled), "settled unclean")
    assert_false(
        read_node(core, early).value().record.state.last_listing_clean,
        "the row reads unclean",
    )
    var first = unclean_nodes(core)
    assert_equal(len(first), 1, "the first call")
    var late_row = hello_node(core, late, _plain())
    var late_state = late_row.record.state.copy()
    late_state.last_listing_clean = False
    _ = settle_node(core, late_row, late_state^)
    assert_equal(len(unclean_nodes(core)), 2, "a new unclean")
    var now_row = read_node(core, early).value().copy()
    var clean = now_row.record.state.copy()
    clean.last_listing_clean = True
    var cleaned = settle_node(core, now_row, clean^)
    assert_true(Bool(cleaned), "settled clean")
    assert_true(
        cleaned.value().record.state.last_listing_clean,
        "the written row says clean",
    )
    assert_true(
        read_node(core, early).value().record.state.last_listing_clean,
        "the row reads clean",
    )
    var after = unclean_nodes(core)
    assert_false(after.contains(early), "clean again")
    assert_true(after.contains(late), "the other host stays")


def main() raises:
    test_a_refused_beat_is_answered_by_the_epoch_first_then_the_sequence()
    test_the_applied_beat_keeps_the_highest_sequence_of_its_epoch()
    test_a_hello_record_takes_the_next_epoch_and_keeps_what_a_hello_does_not_change()
    test_a_row_is_heard_within_the_grace_inclusive_and_saturates()
    test_a_hello_of_the_agent_process_the_row_names_takes_the_host_over_at_once()
    test_a_hello_writes_the_next_epoch_at_the_stores_time()
    test_a_beat_is_applied_once_per_sequence_and_refused_by_epoch()
    test_settle_node_writes_only_at_the_version_it_was_read()
    test_nodes_lists_the_readable_rows_in_host_order_and_logs_the_others()
    test_a_pool_admits_its_cap_of_hosts_and_a_host_with_a_row_is_not_new()
    test_a_host_heard_lately_is_live_to_another_agent_process_but_not_to_its_own()
    test_forget_node_deletes_the_row_and_its_reservation_only_at_the_version_read()
    test_forget_silent_nodes_forgets_a_silent_host_that_holds_nothing()
    test_retire_node_answers_absent_live_kept_or_retired()
    test_forgetting_and_retiring_nodes_count_no_write_of_the_job_tables()
    test_a_host_settled_clean_again_leaves_the_unclean_set()
    print("test_store_nodes: PASS")
