# =============================================================================
# test_postgres_conformance.mojo: the Postgres store against the conformance
# suite, one test per clause, and the flawed store the suite must reject.
#
# The ported tests of crates/js-state/tests/postgres_conformance.rs
# (`c1_cas_is_linearizable`, `c2_transactions_are_atomic`,
# `c3_counters_are_monotonic`, `c4_expiry_follows_the_store_clock`,
# `c5_the_feed_skips_no_row`,
# `c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges`,
# `c5_the_feed_trims_and_refuses_a_stale_cursor`,
# `c6_acknowledged_writes_survive_a_restart`, `c7_a_burst_is_one_group`,
# `c8_a_range_scan_is_bounded_and_resumes`,
# `a_stamped_transaction_is_built_from_the_store_clock`,
# `a_batched_get_reads_each_live_key_once_in_key_order`,
# `sequence_revisions_fail_c5`) and the `PostgresBackend` of
# crates/js-state/src/postgres/backend.rs.
#
# Differences from the Rust tests: one test server is started in `main` and
# its URL is passed to every test, each store getting a schema of its own in
# the server's `postgres` database; the schema name comes from a `mkdtemp`
# name, as the backend is not mutable and keeps no counter, and the schemas
# are not dropped one by one (the server and its data go when the program
# ends). The lock waiter of `commit_out_of_order` is found by a bounded poll
# of `pg_stat_activity` on a session of the poller's own, in `fork_join`
# threads, where Rust spawns a scoped thread; a failure in a thread is kept
# and raised after the join. `should_panic` of the C5 defect test is a caught
# `Error` whose text holds "C5 interleaved". The Rust
# `a_claim_that_waits_stalls_behind_a_held_row` is not ported here: it needs
# `claim`, which is not in the contract of this step's API.
# =============================================================================

from std.memory import Pointer
from std.tempfile import mkdtemp
from std.testing import assert_true
from std.time import sleep

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import ManualClock
from db_postgres.wire.connection import PgConnection
from fork_join import ForkJoinBody, fork_join

from js_state import Conflict, Outcome, Txn
from js_state.postgres import Flaw, Pending, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest_of
from js_state_conformance import (
    Backend,
    Between,
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built,
    c1_linearizable_cas,
    c2_atomic_txn,
    c3_monotonic_counter,
    c4_store_clock_expiry,
    c5_feed_trim,
    c5_ordered_feed,
    c5_prefix_edges,
    c6_durable_ack,
    c7_group_commit,
    c8_bounded_range_scan,
    get_many_reads_each_live_key_once_in_key_order,
)
from js_state_testdb import TestServer

# Polls of 5 ms that `commit_out_of_order` waits for the second transaction to
# queue behind the first before it gives up.
comptime WAIT_POLLS = 6000
comptime POLL_S = 0.005


def _fresh_name() raises -> String:
    """A schema name no other store of this machine has: the last part of a new
    temporary directory's name, in lower case with every other character
    turned to `_`."""
    var dir = mkdtemp()
    var bytes = dir.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            start = i + 1
    var name = String("kbf_t")
    for i in range(start, len(bytes)):
        var b = Int(bytes[i])
        if b >= ord("A") and b <= ord("Z"):
            b += 32
        if (b >= ord("a") and b <= ord("z")) or (b >= ord("0") and b <= ord("9")):
            name += chr(b)
        else:
            name += "_"
    return name^


def _waiters(
    mut conn: PgConnection, mut rt: BlockingRuntime[NoopSink], app: String
) raises -> Int:
    """How many sessions named `app` wait on a lock, read on `conn`, which
    `rt` drives."""
    ref reactor = rt.reactor()
    var rows = conn.query[BlockingRuntime[NoopSink]](
        reactor,
        String(
            "SELECT count(*) FROM pg_stat_activity WHERE application_name ="
            " '"
        )
        + app
        + "' AND wait_event_type = 'Lock'",
    )
    return Int(rows.row(0).get_text(0))


struct _Cells(Movable):
    """What the two threads of `commit_out_of_order` leave for the caller."""

    # The first transaction, begun and held at the point of commit.
    var pending: Optional[Pending]
    # The first conflict of the first transaction, if any.
    var first: Optional[Conflict]
    # The conflict of the second transaction, if any.
    var second: Optional[Conflict]
    # What a thread failed with; empty when none did.
    var failure: String

    def __init__(out self, var pending: Pending):
        self.pending = Optional[Pending](pending^)
        self.first = Optional[Conflict]()
        self.second = Optional[Conflict]()
        self.failure = String()


struct _Interleave[
    F: Between,
    so: Origin[mut=False],
    co: Origin[mut=False],
    wo: Origin[mut=True],
    bo: Origin[mut=True],
](ForkJoinBody):
    """Thread 0 runs the second transaction, which queues behind the first on
    the head lock. Thread 1 waits until it has queued, runs `between`, then
    commits the first."""

    var store: Pointer[PostgresStore[ManualClock], Self.so]
    var config: Pointer[PostgresConfig, Self.co]
    var cells: Pointer[_Cells, Self.wo]
    var between: Pointer[Self.F, Self.bo]
    var second: Txn

    def __init__(
        out self,
        store: Pointer[PostgresStore[ManualClock], Self.so],
        config: Pointer[PostgresConfig, Self.co],
        cells: Pointer[_Cells, Self.wo],
        between: Pointer[Self.F, Self.bo],
        var second: Txn,
    ):
        self.store = store
        self.config = config
        self.cells = cells
        self.between = between
        self.second = second^

    def run(self, tid: Int) raises:
        ref cells = self.cells[]
        if tid == 0:
            try:
                var done = self.store[].txn(self.second.copy())
                if done.is_err():
                    cells.second = Optional[Conflict](done.conflict())
            except e:
                cells.failure = String("the second transaction: ") + String(e)
            return
        try:
            var app = self.config[].application_name()
            var rt = BlockingRuntime[NoopSink].new(
                NoopSink(_placeholder=UInt8(0))
            )
            ref reactor = rt.reactor()
            var conn = PgConnection.connect[BlockingRuntime[NoopSink]](
                reactor, self.config[].pg_config()
            )
            var queued = False
            for _ in range(WAIT_POLLS):
                sleep(POLL_S)
                if _waiters(conn, rt, app) > 0:
                    queued = True
                    break
            conn.close()
            if not queued:
                raise Error(
                    "the second transaction never queued behind the first"
                )
            ref b = self.between[]
            b.run()
            var results = cells.pending.take().commit()
            for r in results:
                if r.is_err():
                    cells.first = Optional[Conflict](r.conflict())
                    break
        except e:
            # Let go of the head lock, so the second transaction can end.
            if cells.pending:
                _ = cells.pending.take()
            cells.failure = String("the poller: ") + String(e)


struct PostgresBackend(Backend):
    """The suite's factory for the Postgres store: every store gets a schema of
    its own in the one database, made by the installer's step (`apply` of the
    embedded migrations), and a restart opens the store again."""

    comptime S = PostgresStore[ManualClock]

    # The URL of the database the schemas are made in.
    var url: String
    # The defect the stores this backend opens carry.
    var flaw: Flaw

    def __init__(out self, url: String, flaw: Flaw):
        """A backend on the database at `url` whose stores carry `flaw`."""
        self.url = url
        self.flaw = flaw

    def open(self, clock: ManualClock) raises -> Self.S:
        """Opens an empty store in a new schema on a copy of `clock`."""
        var name = _fresh_name()
        var config: PostgresConfig
        try:
            config = (
                PostgresConfig.parse(self.url)
                .with_schema(name)
                .with_application_name(name)
            )
        except e:
            raise Error(String(e))
        var set = embedded()
        try:
            _ = apply(config, set, latest_of(set))
        except e:
            raise Error(String(e))
        try:
            return (
                PostgresStore[ManualClock]
                .open(config^)
                .with_clock(clock.copy())
                .with_flaw(self.flaw)
            )
        except e:
            raise Error(String(e))

    def restart(self, var store: Self.S) raises -> Self.S:
        """Opens the same schema again on the same clock and flaw."""
        try:
            return store^.reopen()
        except e:
            raise Error(String(e))

    def commit_out_of_order[
        F: Between
    ](
        self,
        store: Self.S,
        var first: Txn,
        var second: Txn,
        mut between: F,
    ) raises -> Optional[Conflict]:
        """With the commit head, the second transaction queues behind the
        first on the head lock: the poller is let look while it waits, then the
        first commits and the second follows. With `Flaw.SEQUENCE_REVISIONS`
        nothing queues, and the second really does commit first."""
        var pending: Pending
        try:
            pending = store.begin(first^)
        except e:
            raise Error(String("the first transaction runs: ") + String(e))
        if self.flaw == Flaw.SEQUENCE_REVISIONS:
            var late: Outcome
            try:
                late = store.txn(second^)
            except e:
                raise Error(
                    String("the second transaction commits: ") + String(e)
                )
            between.run()
            var early: List[Outcome]
            try:
                early = pending^.commit()
            except e:
                raise Error(
                    String("the first transaction commits: ") + String(e)
                )
            for r in early:
                if r.is_err():
                    return Optional[Conflict](r.conflict())
            if late.is_err():
                return Optional[Conflict](late.conflict())
            return Optional[Conflict]()

        var config = store.config()
        var cells = _Cells(pending^)
        var body = _Interleave(
            Pointer(to=store),
            Pointer(to=config),
            Pointer(to=cells),
            Pointer(to=between),
            second^,
        )
        fork_join(body, 2)
        if cells.failure.byte_length() > 0:
            raise Error(cells.failure)
        if cells.first:
            return cells.first.copy()
        return cells.second.copy()


def test_c1_cas_is_linearizable(url: String) raises:
    """Racing compare-and-sets on one key let exactly one writer win. Catches
    a check and a write in separate transactions."""
    c1_linearizable_cas(PostgresBackend(url, Flaw.NONE))


def test_c2_transactions_are_atomic(url: String) raises:
    """A transaction with a failed precondition changes nothing, counters
    included. Catches a partial apply."""
    c2_atomic_txn(PostgresBackend(url, Flaw.NONE))


def test_c3_counters_are_monotonic(url: String) raises:
    """Counter values never repeat, across threads and a restart. Catches a
    counter that is not durable."""
    c3_monotonic_counter(PostgresBackend(url, Flaw.NONE))


def test_c4_expiry_follows_the_store_clock(url: String) raises:
    """A key expires by the store's clock, at its exact expiry. Catches expiry
    judged by another clock or at the wrong boundary."""
    c4_store_clock_expiry(PostgresBackend(url, Flaw.NONE))


def test_c5_the_feed_skips_no_row(url: String) raises:
    """The change feed resumes after its cursor without skipping a revision,
    though the later revision commits first. Catches a feed that passes an
    uncommitted revision."""
    c5_ordered_feed(PostgresBackend(url, Flaw.NONE))


def test_c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges(
    url: String,
) raises:
    """A prefix scan returns the keys under the prefix at the edges of byte
    order. Catches a prefix without a successor taken as unbounded."""
    c5_prefix_edges(PostgresBackend(url, Flaw.NONE))


def test_c5_the_feed_trims_and_refuses_a_stale_cursor(url: String) raises:
    """A trim deletes through its bound, counts what it deleted, and a read
    below the floor is refused as stale. Catches a feed that forgets its
    floor."""
    c5_feed_trim(PostgresBackend(url, Flaw.NONE))


def test_c6_acknowledged_writes_survive_a_restart(url: String) raises:
    """Every acknowledged write is there after the store is opened again.
    Catches an acknowledgement sent before the data is durable."""
    c6_durable_ack(PostgresBackend(url, Flaw.NONE))


def test_c7_a_burst_is_one_group(url: String) raises:
    """A burst of writes is committed as one group. Catches writes that pay a
    commit each."""
    c7_group_commit(PostgresBackend(url, Flaw.NONE))


def test_c8_a_range_scan_is_bounded_and_resumes(url: String) raises:
    """A range scan keeps its bounds and limit and resumes after its token on
    one snapshot per page. Catches a scan that ignores a bound or resumes at
    its token."""
    c8_bounded_range_scan(PostgresBackend(url, Flaw.NONE))


def test_a_stamped_transaction_is_built_from_the_store_clock(
    url: String,
) raises:
    """A stamped transaction is built from the store clock and applied as
    built. Catches a transaction built from another time."""
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built(
        PostgresBackend(url, Flaw.NONE)
    )


def test_a_batched_get_reads_each_live_key_once_in_key_order(
    url: String,
) raises:
    """A batched get returns each live key once, in key order. Catches a
    duplicate, an unordered or an expired entry."""
    get_many_reads_each_live_key_once_in_key_order(
        PostgresBackend(url, Flaw.NONE)
    )


def test_sequence_revisions_fail_c5(url: String) raises:
    """Revisions taken from a sequence let the later one commit first, and C5
    fails with "C5 interleaved". Catches a suite that passes a store whose
    poller moves past a revision that has not committed, which would make the
    clean C5 run above a pass by construction."""
    var said = String()
    var failed = False
    try:
        c5_ordered_feed(PostgresBackend(url, Flaw.SEQUENCE_REVISIONS))
    except e:
        failed = True
        said = String(e)
    assert_true(failed, "C5 must fail on a store with sequence revisions")
    assert_true(
        "C5 interleaved" in said,
        "the failure names C5's interleaving, said: " + said,
    )


def main() raises:
    var server = TestServer.start()
    var url = server.config_url("postgres")
    test_c1_cas_is_linearizable(url)
    test_c2_transactions_are_atomic(url)
    test_c3_counters_are_monotonic(url)
    test_c4_expiry_follows_the_store_clock(url)
    test_c5_the_feed_skips_no_row(url)
    test_c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges(url)
    test_c5_the_feed_trims_and_refuses_a_stale_cursor(url)
    test_c6_acknowledged_writes_survive_a_restart(url)
    test_c7_a_burst_is_one_group(url)
    test_c8_a_range_scan_is_bounded_and_resumes(url)
    test_a_stamped_transaction_is_built_from_the_store_clock(url)
    test_a_batched_get_reads_each_live_key_once_in_key_order(url)
    test_sequence_revisions_fail_c5(url)
    # The server lives to here: a value ends after its last use.
    server.stop()
    print("test_postgres_conformance: PASS")
