# =============================================================================
# test_sqlite_conformance.mojo: the SQLite store against the conformance suite,
# one test per clause.
#
# The ported tests of crates/js-state/tests/sqlite_conformance.rs
# (`c1_compare_and_set_is_linearizable`, `c2_transactions_are_atomic`,
# `c3_counters_are_monotonic`, `c4_expiry_follows_the_store_clock`,
# `c5_the_feed_resumes_without_skipping`,
# `c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges`,
# `c5_the_feed_trims_and_refuses_a_stale_cursor`,
# `c6_acknowledged_writes_survive_a_restart`, `c7_a_burst_is_one_group`,
# `c8_a_range_scan_is_bounded_and_resumes`,
# `a_stamped_transaction_is_built_from_the_store_clock`,
# `a_batched_get_reads_each_live_key_once_in_key_order`) and the
# `SqliteBackend` of tests/common/mod.rs.
#
# Differences from the Rust tests: the backend gives every store a directory
# from `mkdtemp` and, as the backend is not mutable, does not keep the list of
# directories to remove them; the files stay in the temporary directory. A
# restart drops the store (its destructor releases the writer lock) and opens
# the same file again, as Rust.
# =============================================================================

from std.tempfile import mkdtemp

from clock import ManualClock
from js_state import Conflict, Outcome, Store, Txn
from js_state.sqlite import Options, SqliteStore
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


def _commit[S: Store](store: S, var txn: Txn) raises -> Outcome:
    """Commits `txn` on `store`; a store error becomes a plain Error."""
    try:
        return store.txn(txn^)
    except e:
        raise Error(String(e))


struct SqliteBackend(Backend):
    """The suite's factory for the SQLite store: every store gets a directory
    of its own, and a restart closes the store (its files are then as a crash
    leaves them, since every acknowledged group was synced) and opens the same
    file again."""

    comptime S = SqliteStore[ManualClock]

    def __init__(out self):
        """A backend that opens each store in a fresh directory."""
        pass

    def open(self, clock: ManualClock) raises -> Self.S:
        """Opens an empty store in a new directory on a copy of `clock`."""
        var dir = mkdtemp()
        try:
            return SqliteStore[ManualClock].open(
                dir + "/state.db", clock.copy(), Options.default()
            )
        except e:
            raise Error(String(e))

    def restart(self, var store: Self.S) raises -> Self.S:
        """Closes `store` and opens the same file again on the same clock."""
        var path = store.path()
        var clock = store.clock()
        _ = store^
        try:
            return SqliteStore[ManualClock].open(
                path, clock^, Options.default()
            )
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
        """Commits `first`, runs `between`, then commits `second`: one writer
        commits in the order it is given, so there is no out-of-order commit to
        arrange here. A conflict of either transaction is returned."""
        var one = _commit(store, first^)
        if one.is_err():
            return Optional[Conflict](one.conflict())
        between.run()
        var two = _commit(store, second^)
        if two.is_err():
            return Optional[Conflict](two.conflict())
        return Optional[Conflict]()


def test_c1_compare_and_set_is_linearizable() raises:
    """Racing compare-and-sets on one key let exactly one writer win. Catches
    a check and a write in separate critical sections."""
    c1_linearizable_cas(SqliteBackend())


def test_c2_transactions_are_atomic() raises:
    """A transaction with a failed precondition changes nothing, counters
    included. Catches a partial apply."""
    c2_atomic_txn(SqliteBackend())


def test_c3_counters_are_monotonic() raises:
    """Counter values never repeat, across threads and a restart. Catches a
    counter that is not durable."""
    c3_monotonic_counter(SqliteBackend())


def test_c4_expiry_follows_the_store_clock() raises:
    """A key expires by the store's clock, at its exact expiry. Catches expiry
    judged by another clock or at the wrong boundary."""
    c4_store_clock_expiry(SqliteBackend())


def test_c5_the_feed_resumes_without_skipping() raises:
    """The change feed resumes after its cursor without skipping a revision.
    Catches a feed that passes an uncommitted revision."""
    c5_ordered_feed(SqliteBackend())


def test_c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges() raises:
    """A prefix scan returns the keys under the prefix at the edges of byte
    order. Catches a prefix without a successor taken as unbounded."""
    c5_prefix_edges(SqliteBackend())


def test_c5_the_feed_trims_and_refuses_a_stale_cursor() raises:
    """A trim deletes through its bound, counts what it deleted, and a read
    below the floor is refused as stale. Catches a feed that forgets its
    floor."""
    c5_feed_trim(SqliteBackend())


def test_c6_acknowledged_writes_survive_a_restart() raises:
    """Every acknowledged write is there after a restart. Catches an
    acknowledgement sent before the data is durable."""
    c6_durable_ack(SqliteBackend())


def test_c7_a_burst_is_one_group() raises:
    """A burst of writes is committed as one group with one sync. Catches
    writes that pay a sync each."""
    c7_group_commit(SqliteBackend())


def test_c8_a_range_scan_is_bounded_and_resumes() raises:
    """A range scan keeps its bounds and limit and resumes after its token on
    one snapshot per page. Catches a scan that ignores a bound or resumes at
    its token."""
    c8_bounded_range_scan(SqliteBackend())


def test_a_stamped_transaction_is_built_from_the_store_clock() raises:
    """A stamped transaction is built from the store clock and applied as
    built. Catches a transaction built from another time."""
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built(
        SqliteBackend()
    )


def test_a_batched_get_reads_each_live_key_once_in_key_order() raises:
    """A batched get returns each live key once, in key order. Catches a
    duplicate, an unordered or an expired entry."""
    get_many_reads_each_live_key_once_in_key_order(SqliteBackend())


def main() raises:
    test_c1_compare_and_set_is_linearizable()
    test_c2_transactions_are_atomic()
    test_c3_counters_are_monotonic()
    test_c4_expiry_follows_the_store_clock()
    test_c5_the_feed_resumes_without_skipping()
    test_c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges()
    test_c5_the_feed_trims_and_refuses_a_stale_cursor()
    test_c6_acknowledged_writes_survive_a_restart()
    test_c7_a_burst_is_one_group()
    test_c8_a_range_scan_is_bounded_and_resumes()
    test_a_stamped_transaction_is_built_from_the_store_clock()
    test_a_batched_get_reads_each_live_key_once_in_key_order()
    print("test_sqlite_conformance: PASS")
