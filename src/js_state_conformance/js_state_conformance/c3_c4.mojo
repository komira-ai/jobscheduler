# =============================================================================
# c3_c4.mojo: clauses C3 (counters are strictly monotonic) and C4 (expiry is
# judged by the store's clock and observable as a feed event), with C4's
# boundary check.
#
# The port of `c3_monotonic_counter`, `c4_store_clock_expiry`,
# `live_until_the_tick_before_expiry` and `c4_boundary`
# (crates/js-state/src/conformance.rs).
#
# Differences from the Rust code: the C3 workers are `fork_join` threads, each
# writing its values into its own slots of one pre-sized list; durations are
# `UInt64` nanoseconds; the boundary check raises a message of its own where
# Rust's `expires.since(now) - ONE_TICK` would overflow (an expiry that is not
# in the future of the clock).
# =============================================================================

from std.memory import Pointer

from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import Cond, Revision, Store, StoreTime, Txn, Version

from ._support import (
    commit_of,
    conflict_of,
    drain,
    must_value,
    next_value,
    reap,
    scan_entries,
    scan_keys,
    same_strs,
    value,
)
from .backend import Backend

comptime _SECOND_NS: UInt64 = 1_000_000_000
comptime _THREADS = 8
comptime _EACH = 25


struct _Worker[S: Store, so: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """One C3 worker: `_EACH` increments of one shared counter, each value
    written to the worker's own slots."""

    var store: Pointer[Self.S, Self.so]
    var slots: Pointer[List[UInt64], Self.wo]

    def __init__(
        out self,
        store: Pointer[Self.S, Self.so],
        slots: Pointer[List[UInt64], Self.wo],
    ):
        self.store = store
        self.slots = slots

    def run(self, tid: Int) raises:
        ref store = self.store[]
        ref slots = self.slots[]
        for i in range(_EACH):
            slots[tid * _EACH + i] = next_value(store, "c3/shared")


def _shared_values[S: Store](store: S) raises -> List[UInt64]:
    """What `_THREADS` threads got from `_EACH` increments each of one
    counter: the values of thread `t` at `t * _EACH` onwards."""
    var slots = List[UInt64](length=_THREADS * _EACH, fill=UInt64(0))
    var body = _Worker(Pointer(to=store), Pointer(to=slots))
    fork_join(body, _THREADS)
    return slots^


def _distinct(values: List[UInt64]) -> Int:
    """How many different numbers `values` holds."""
    var sorted = values.copy()
    # Insertion sort: the lists are a few hundred long.
    for i in range(1, len(sorted)):
        var x = sorted[i]
        var j = i
        while j > 0 and sorted[j - 1] > x:
            sorted[j] = sorted[j - 1]
            j -= 1
        sorted[j] = x
    var count = 0
    for i in range(len(sorted)):
        if i == 0 or sorted[i - 1] != sorted[i]:
            count += 1
    return count


def c3_monotonic_counter[B: Backend](backend: B) raises:
    """C3: counters are strictly monotonic, across threads, transactions and
    restart."""
    var store = backend.open(ManualClock())

    var last = UInt64(0)
    for _ in range(5):
        var n = next_value(store, "c3/seq")
        if n <= last:
            raise Error(
                "C3 order: " + String(n) + " does not follow " + String(last)
            )
        last = n
    var both = commit_of(
        store, Txn().next("c3/seq").next("c3/seq"), "two increments"
    )
    if len(both.counters) != 2:
        raise Error(
            "C3 order: two increments in one transaction give two values"
        )
    if both.counters[0] <= last:
        raise Error(
            "C3 order: the first increment is above the earlier value"
        )
    if both.counters[1] <= both.counters[0]:
        raise Error(
            "C3 order: two increments in one transaction must be distinct and"
            " ascending"
        )
    var other = next_value(store, "c3/other")
    if next_value(store, "c3/other") <= other:
        raise Error("C3 order: a second counter is monotonic too")

    var seen = _shared_values(store)
    for t in range(_THREADS):
        for i in range(1, _EACH):
            if seen[t * _EACH + i - 1] >= seen[t * _EACH + i]:
                raise Error(
                    "C3 order: one thread must see its own values ascend"
                )
    if _distinct(seen) != _THREADS * _EACH:
        raise Error("C3 unique: no value may be handed out twice")

    var before_restart = next_value(store, "c3/seq")
    store = backend.restart(store^)
    var after = next_value(store, "c3/seq")
    if after <= before_restart:
        raise Error(
            "C3 restart: the counter went from "
            + String(before_restart)
            + " back to "
            + String(after)
            + "; a value was reissued"
        )


def _now(clock: ManualClock) -> StoreTime:
    """The reading of `clock` as a `StoreTime`."""
    return StoreTime(clock.now_ns())


def c4_store_clock_expiry[B: Backend](backend: B) raises:
    """C4: expiry is judged by the store's clock and observable as a feed
    event."""
    var clock = ManualClock()
    var store = backend.open(clock)
    var read = False
    try:
        read = store.now() == _now(clock)
    except:
        read = False
    if not read:
        raise Error("C4 clock: the store must read the injected clock")

    var ttl = 10 * _SECOND_NS
    _ = commit_of(
        store,
        Txn().put_ttl("c4/t", "v", ttl, Cond.any()).put(
            "c4/keep", "k", Cond.any()
        ),
        "create ttl and plain keys",
    )
    _ = commit_of(
        store,
        Txn().put_ttl("c4/renew", "v1", ttl, Cond.any()),
        "create renewable key",
    )
    var old = must_value(store, "c4/t", "c4/t exists")
    if not old.expires_at:
        raise Error("C4 ttl: a key put with a ttl reports when it expires")
    if not (old.expires_at.value() > _now(clock)):
        raise Error(
            "C4 ttl: the expiry lies in the future of the store's clock"
        )
    var cursor = drain(store, Revision.ZERO).cursor

    clock.advance_ns(8 * _SECOND_NS)
    _ = commit_of(
        store,
        Txn().put_ttl("c4/renew", "v2", ttl, Cond.any()),
        "renew before expiry",
    )
    if not value(store, "c4/t"):
        raise Error("C4 expiry: a key must live until its time")

    clock.advance_ns(3 * _SECOND_NS)
    if value(store, "c4/t"):
        raise Error(
            "C4 expiry: the store's clock passed the ttl and the key is still"
            " readable"
        )
    var live = scan_keys(store, "c4/")
    var want_live = List[String]()
    want_live.append("c4/keep")
    want_live.append("c4/renew")
    if not same_strs(live, want_live):
        raise Error(
            "C4 expiry: a scan must hide the expired key and keep the renewed"
            " one"
        )
    if reap(store) != 1:
        raise Error(
            "C4 expiry: the reaper removes exactly the expired key"
        )
    var rows = drain(store, cursor).rows.copy()
    var expired = List[String]()
    for i in range(len(rows)):
        if rows[i].event.is_expire():
            expired.append(rows[i].key)
    var want_expired = List[String]()
    want_expired.append("c4/t")
    if not same_strs(expired, want_expired):
        raise Error(
            "C4 event: expiry must appear in the feed, once, for that key"
        )

    _ = conflict_of(
        store,
        Txn().put("c4/t", "again", Cond.version(old.version)),
        "C4 absent: an expired key must not match its old version",
    )
    _ = commit_of(
        store,
        Txn().put("c4/t", "again", Cond.absent()),
        "C4 absent: an expired key counts as absent",
    )

    clock.advance_ns(8 * _SECOND_NS)
    if reap(store) != 1:
        raise Error(
            "C4 expiry: the renewed key expires from its new time"
        )
    if value(store, "c4/renew"):
        raise Error("C4 expiry: the renewed key is gone")
    if not value(store, "c4/keep"):
        raise Error("C4 expiry: a key without a ttl never expires")
    _c4_boundary(store, clock)


def _live_until_the_tick_before_expiry[
    S: Store
](store: S, clock: ManualClock, key: String) raises -> Version:
    """Puts `key` with a ttl and moves the clock to exactly the reading it
    expires at, having checked the key is still live one tick before. Returns
    the version it was put with."""
    _ = commit_of(
        store,
        Txn().put_ttl(key, "v", 5 * _SECOND_NS, Cond.any()),
        "create the boundary key",
    )
    var put = must_value(store, key, "the boundary key exists")
    if not put.expires_at:
        raise Error(
            "C4 boundary: a key put with a ttl reports when it expires"
        )
    var expires = put.expires_at.value()
    var gap = expires.since(_now(clock))
    if gap == 0:
        raise Error(
            "C4 boundary: a key put with a ttl expires in the future of the"
            " store's clock"
        )
    clock.advance_ns(gap - 1)
    if not value(store, key):
        raise Error(
            "C4 boundary: a key must still be live one tick before its expiry"
        )
    clock.advance_ns(1)
    if _now(clock) != expires:
        raise Error("C4 boundary: the clock stands exactly at the expiry")
    return put.version


def _c4_boundary[S: Store](store: S, clock: ManualClock) raises:
    """C4 at the boundary: a key is live up to the reading before `expires_at`
    and expired at the reading that equals it, for reads, scans, the reaper and
    preconditions alike. Reads and the reaper judge one key and preconditions
    another, since a backend may reap a key the first time a write sees it."""
    _ = _live_until_the_tick_before_expiry(store, clock, "c4/edge/read")
    if value(store, "c4/edge/read"):
        raise Error(
            "C4 boundary: a key whose ttl ends exactly now is expired, and get"
            " still reads it"
        )
    if len(scan_entries(store, "c4/edge/")) != 0:
        raise Error(
            "C4 boundary: a key whose ttl ends exactly now is expired, and a"
            " scan still returns it"
        )
    if reap(store) != 1:
        raise Error(
            "C4 boundary: the reaper removes a key whose ttl ends exactly now"
        )

    var version = _live_until_the_tick_before_expiry(
        store, clock, "c4/edge/cond"
    )
    _ = commit_of(
        store,
        Txn().check("c4/edge/cond", Cond.absent()),
        (
            "C4 boundary: a key whose ttl ends exactly now counts as absent"
        ),
    )
    _ = conflict_of(
        store,
        Txn().check("c4/edge/cond", Cond.version(version)),
        (
            "C4 boundary: a key whose ttl ends exactly now must not match its"
            " version"
        ),
    )
