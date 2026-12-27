# =============================================================================
# shared.mojo: one store that several holders use and that a restart can take
# out and put back.
#
# Not a port of a Rust file. It stands for what Rust's suite does with
# `Arc<S>`: the rig, a second writer and a hook all hold the one store, and a
# restart check, once nothing else holds it (`Arc::into_inner`), hands the raw
# store to `Backend::restart`. A Mojo `ArcPointer` cannot be moved out of, so
# the store lives in a slot behind the handle and `take` and `put` move it out
# and back.
#
# Differences from the Rust code:
# - `Shared[S]` is a `Copyable` handle: every copy sees the same slot, so a
#   store put back after a restart is the store every holder uses.
# - A call on the store reads the slot without a lock: a restart is made while
#   no call runs (the checks restart between calls), and calls run side by side
#   from several threads, as on the store they wrap. `take` and `put` are not
#   safe against a running call.
# - A call made while the store is out (between `take` and `put`) aborts.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    CommitStats,
    Entry,
    Notice,
    Outcome,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    Versioned,
)


struct _Slot[S: Store](Movable):
    """What a `Shared` holds: the store, or nothing while it is out."""

    var store: Optional[Self.S]

    def __init__(out self, var store: Self.S):
        self.store = Optional[Self.S](store^)


struct Shared[S: Store](Store, Copyable):
    """A handle on one store of type `S` that every copy shares and that a
    restart can take out of and put back (see the banner). It is a `Store`
    that forwards every call to the store in its slot."""

    var _slot: ArcPointer[_Slot[Self.S]]

    def __init__(out self, var store: Self.S):
        """A handle on `store`."""
        self._slot = ArcPointer[_Slot[Self.S]](_Slot[Self.S](store^))

    def take(self) -> Self.S:
        """The store, out of the slot, for `Backend.restart`; every holder's
        next call aborts until `put` gives it back. Aborts when it is already
        out."""
        ref slot = self._slot[]
        if slot.store is None:
            abort("Shared.take: the store is already out")
        var store = slot.store.take()
        return store^

    def put(self, var store: Self.S):
        """Puts `store` (the restarted one) back in the slot, for every holder.
        Aborts when the store is not out."""
        ref slot = self._slot[]
        if slot.store is not None:
            abort("Shared.put: the store is not out")
        slot.store = Optional[Self.S](store^)

    def _check(self):
        """Aborts when the store is out."""
        if self._slot[].store is None:
            abort("Shared: a call was made while the store is out for a restart")

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """The store's `apply_batch`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """The store's `get`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The store's `get_many`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().get_many(keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """The store's `scan_prefix`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """The store's `scan_range`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The store's `changes`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """The store's `trim_feed`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        """The store's `reap_expired`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().reap_expired()

    def commit_stats(self) -> CommitStats:
        """The store's `commit_stats`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().commit_stats()

    def now(self) raises StoreError -> StoreTime:
        """The store's `now`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """The store's `txn`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().txn(txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """The store's `txn_stamped`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().txn_stamped(build)

    def head(self) raises StoreError -> Optional[Revision]:
        """The store's `head`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().head()

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """The store's `claim_decide`."""
        self._check()
        ref slot = self._slot[]
        return slot.store.value().claim_decide(claim, decide)

    def notify(self, notices: List[Notice]):
        """The store's `notify`."""
        self._check()
        ref slot = self._slot[]
        slot.store.value().notify(notices)
