# =============================================================================
# c6_c7.mojo: clauses C6 (an acknowledged write survives a crash and restart)
# and C7 (writes are grouped: a burst at the target rate costs one durable
# sync and stays inside the commit window).
#
# The port of `c6_durable_ack` and `c7_group_commit`
# (crates/js-state/src/conformance.rs).
#
# Differences from the Rust code: durations are `UInt64` nanoseconds, written
# in the C7 latency message as Rust's `{:?}` writes a `Duration`; the burst's
# keys are `c7/` and the index padded to five digits.
# =============================================================================

from clock import ManualClock

from js_state import (
    GROUP_COMMIT_WINDOW_NS,
    TARGET_WRITES_PER_SECOND,
    Change,
    Cond,
    Outcome,
    Revision,
    Store,
    Txn,
    Versioned,
)

from ._say import debug_duration_ns
from ._support import (
    commit_of,
    drain,
    must_value,
    next_value,
    padded,
    same_changes,
    same_row,
    scan_entries,
    value,
)
from .backend import Backend

comptime _SECOND_NS: UInt64 = 1_000_000_000


def _batch[S: Store](store: S, var txns: List[Txn]) raises -> List[Outcome]:
    """The answers of `apply_batch` for `txns`."""
    try:
        return store.apply_batch(txns^)
    except e:
        raise Error("the store is reachable: " + String(e))


def c6_durable_ack[B: Backend](backend: B) raises:
    """C6: an acknowledged write is still there after a crash and restart."""
    var clock = ManualClock()
    var store = backend.open(clock)

    _ = commit_of(
        store, Txn().put("c6/k", "v", Cond.any()), "single write"
    )
    _ = commit_of(
        store,
        Txn().put_ttl("c6/ttl", "t", 100 * _SECOND_NS, Cond.any()),
        "ttl write",
    )
    var txns = List[Txn]()
    txns.append(Txn().put("c6/b1", "1", Cond.any()))
    txns.append(Txn().put("c6/b2", "2", Cond.any()))
    var batch = _batch(store, txns^)
    for i in range(len(batch)):
        if not batch[i].is_ok():
            raise Error("the batch commits")
    var counter = next_value(store, "c6/n")
    var k = must_value(store, "c6/k", "c6/k exists")
    var ttl = must_value(store, "c6/ttl", "c6/ttl exists")
    var feed = drain(store, Revision.ZERO).rows.copy()

    store = backend.restart(store^)
    if not same_row(value(store, "c6/k"), Optional[Versioned](k^)):
        raise Error(
            "C6 durable: an acknowledged write (same value, same version) was"
            " lost across restart"
        )
    if not same_row(value(store, "c6/ttl"), Optional[Versioned](ttl^)):
        raise Error("C6 durable: an acknowledged ttl write was lost")
    if not value(store, "c6/b1"):
        raise Error(
            "C6 durable: the first write of an acknowledged batch was lost"
        )
    if not value(store, "c6/b2"):
        raise Error(
            "C6 durable: the second write of an acknowledged batch was lost"
        )
    if next_value(store, "c6/n") <= counter:
        raise Error("C6 durable: an acknowledged counter value was lost")
    var replayed = drain(store, Revision.ZERO).rows.copy()
    var kept = len(replayed) >= len(feed)
    if kept:
        var head = List[Change]()
        for i in range(len(feed)):
            head.append(replayed[i].copy())
        kept = same_changes(head, feed)
    if not kept:
        raise Error(
            "C6 durable: the change feed lost an acknowledged row across"
            " restart"
        )

    clock.advance_ns(200 * _SECOND_NS)
    if value(store, "c6/ttl"):
        raise Error(
            "C6 durable: a ttl key must still expire on schedule after restart"
        )


def c7_group_commit[B: Backend](backend: B) raises:
    """C7: writes are grouped, so a burst at the target rate costs one durable
    sync and stays inside the commit window."""
    var clock = ManualClock()
    var store = backend.open(clock)
    var burst = Int(TARGET_WRITES_PER_SECOND)
    var txns = List[Txn]()
    for i in range(burst):
        txns.append(Txn().put("c7/" + padded(UInt64(i), 5), "x", Cond.any()))

    var stats_before = store.commit_stats()
    var started = clock.now_ns()
    var results = _batch(store, txns^)
    var elapsed = clock.now_ns() - started
    var stats = store.commit_stats()

    if elapsed > GROUP_COMMIT_WINDOW_NS:
        raise Error(
            "C7 latency: a burst of "
            + String(burst)
            + " writes took "
            + debug_duration_ns(elapsed)
            + " of store time; the bound is "
            + debug_duration_ns(GROUP_COMMIT_WINDOW_NS)
        )
    if len(results) != burst:
        raise Error("C7 grouped: one result per write")
    for i in range(len(results)):
        if not results[i].is_ok():
            raise Error("C7 grouped: every write in the burst commits")
    # Exactly one: none would be an acknowledgement before any sync, and more
    # than one is a group that is not one (a second sync costs too little
    # store time to show in the latency bound above, which the SQLite store's
    # manual clock never advances anyway).
    if stats.syncs - stats_before.syncs != 1:
        raise Error(
            "C7 syncs: a burst of "
            + String(burst)
            + " writes is one group and needs exactly one durable sync"
        )
    if stats.txns - stats_before.txns != UInt64(burst):
        raise Error("C7 grouped: the stats count every write")

    store = backend.restart(store^)
    if len(scan_entries(store, "c7/")) != burst:
        raise Error(
            "C7 durable: a write acknowledged in a group was lost across"
            " restart"
        )
