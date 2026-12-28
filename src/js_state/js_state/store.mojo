# =============================================================================
# store.mojo: the state store trait.
#
# The port of `js_state::store` (crates/js-state/src/store.rs): `Store`,
# `TxnRead`, `Claim`, the provided methods of `Store`, and `Plain`. The scan
# helpers of that file (`KeySpan`, `successor`, `page_of`) are in `scan.mojo`.
#
# A store is a durable, ordered key-value store with transactions, counters,
# time-to-live keys and a change feed. The contract is clauses C1 to C8 of the
# architecture design; the package `js_state_conformance` is the executable
# form every back end must pass.
#
# Expiry: a key put with a time to live is live while the store's clock reads
# strictly before its `expires_at`, and expired from the reading that equals
# it: at exactly `expires_at` a read does not see the key, a scan does not
# return it, `Cond.absent()` holds and a `Cond.version` on it does not, and
# `Store.reap_expired` removes it. So a key put with a ttl of `d` at reading
# `t` is live for `t..t + d` and gone at `t + d`. Every back end judges this
# the same way (C4 checks the boundary).
#
# Differences from the Rust code: Mojo has no trait objects and no default
# methods, so every back end implements every method of `Store`, and the
# methods Rust provides are the free functions `provided_txn`,
# `provided_get_many`, `provided_txn_stamped` and `provided_claim_decide`,
# which a back end calls (`head` answers `None` and `notify` does nothing in a
# back end that has no better answer). Every method takes `self` immutably: a
# store is shared by threads, and its state lives behind a pointer and a lock.
# The closures of Rust are one-method traits: `TxnBuilder.build` is
# `FnMut(StoreTime) -> Option<Txn>` and `ClaimDecider.decide` is
# `FnMut(&mut dyn TxnRead) -> Option<Txn>`. `StoreError` is the typed error of
# every call that can fail; `Result<Commit, Conflict>` is `Outcome`. A scan's
# limit is an `Int`, read as 1 when below 1. `Plain` is `_PlainRead`, which
# holds a pointer to the store, and the `Store` impl of `Arc<dyn Store>` has no
# counterpart (a store is passed as its own type, or by `Pointer`).
# =============================================================================

from std.os import abort

from .clock import StoreTime
from .scan import ScanPage, ScanRange, compare_keys
from .types import (
    Changes,
    Commit,
    CommitStats,
    Cond,
    Conflict,
    Entry,
    Notice,
    Outcome,
    Revision,
    StoreError,
    Txn,
    Versioned,
)


trait TxnBuilder:
    """Builds the transaction of `Store.txn_stamped` from the store's reading
    of its clock (Rust's `FnMut(StoreTime) -> Option<Txn>`)."""

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        """The transaction to commit at `now`, or absent to commit nothing."""
        ...


trait TxnRead:
    """Reads of the store a `ClaimDecider` decides from: the store's own, or a
    view of one transaction."""

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        """The row under `key`, or absent when there is none (or it has
        expired)."""
        ...

    def scan_prefix(
        mut self, prefix: String
    ) raises StoreError -> List[Entry]:
        """The live rows whose key starts with `prefix`, in key order."""
        ...


trait ClaimDecider:
    """Decides the transaction of `Store.claim_decide` from reads of the store
    (Rust's `FnMut(&mut dyn TxnRead) -> Option<Txn>`)."""

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        """The transaction to commit, or absent to decline."""
        ...


# The tags of `Claim`.
comptime _HELD: UInt8 = 0
comptime _DECLINED: UInt8 = 1
comptime _CONFLICT: UInt8 = 2
comptime _COMMITTED: UInt8 = 3


struct Claim(Copyable, Movable, Equatable, Writable):
    """What `Store.claim_decide` came to: `Claim.held()` (a key of the claim
    is gone), `Claim.declined()` (the decider wrote nothing),
    `Claim.conflict(c)` (a precondition failed) or `Claim.committed(c)`."""

    var _tag: UInt8
    # The conflict of `conflict`; empty otherwise.
    var _conflict: Conflict
    # The commit of `committed`; empty otherwise.
    var _commit: Commit

    def __init__(
        out self, tag: UInt8, var conflict: Conflict, var commit: Commit
    ):
        self._tag = tag
        self._conflict = conflict^
        self._commit = commit^

    @staticmethod
    def held() -> Claim:
        """A key of the claim is absent: the claim is not held."""
        return Claim(
            _HELD, Conflict(0, String()), Commit(Revision.ZERO, List[UInt64]())
        )

    @staticmethod
    def declined() -> Claim:
        """The decider returned no transaction."""
        return Claim(
            _DECLINED,
            Conflict(0, String()),
            Commit(Revision.ZERO, List[UInt64]()),
        )

    @staticmethod
    def conflict(var c: Conflict) -> Claim:
        """The transaction did not apply: a precondition failed."""
        return Claim(_CONFLICT, c^, Commit(Revision.ZERO, List[UInt64]()))

    @staticmethod
    def committed(var c: Commit) -> Claim:
        """The transaction committed."""
        return Claim(_COMMITTED, Conflict(0, String()), c^)

    def is_held(self) -> Bool:
        """Whether a key of the claim was gone."""
        return self._tag == _HELD

    def is_declined(self) -> Bool:
        """Whether the decider declined."""
        return self._tag == _DECLINED

    def is_conflict(self) -> Bool:
        """Whether a precondition failed."""
        return self._tag == _CONFLICT

    def is_committed(self) -> Bool:
        """Whether the transaction committed."""
        return self._tag == _COMMITTED

    def conflict_value(self) -> Conflict:
        """A copy of the conflict; aborts unless `is_conflict`."""
        if self._tag != _CONFLICT:
            abort("Claim.conflict_value called on another kind of claim")
        return self._conflict.copy()

    def commit_value(self) -> Commit:
        """A copy of the commit; aborts unless `is_committed`."""
        if self._tag != _COMMITTED:
            abort("Claim.commit_value called on another kind of claim")
        return self._commit.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _CONFLICT:
            return self._conflict == other._conflict
        if self._tag == _COMMITTED:
            return self._commit == other._commit
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Held`, `Declined`, `Conflict(<conflict text>)` or
        `Committed(<commit>)`."""
        if self._tag == _HELD:
            writer.write("Held")
        elif self._tag == _DECLINED:
            writer.write("Declined")
        elif self._tag == _CONFLICT:
            writer.write("Conflict(", self._conflict, ")")
        else:
            writer.write("Committed(", self._commit, ")")


trait Store(Movable, Deinitable):
    """A durable, ordered key-value store with transactions, counters,
    time-to-live keys and a change feed (see the banner for the contract).
    Calls block until done. Every method takes `self` immutably."""

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """The group-commit entry point. Applies each transaction in order,
        each atomically and on its own precondition, and returns one outcome
        per transaction in the same order. The batch is made durable with one
        sync, and every outcome is returned only after that sync (C6, C7).
        Raises when the back end fails; no outcome in the batch is then
        durable."""
        ...

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """The row under `key`, or absent when there is none (or it has
        expired)."""
        ...

    def get_many(
        self, keys: List[String]
    ) raises StoreError -> List[Entry]:
        """The rows under `keys` that exist, in key order, each key once. A
        back end may read them in one call; the provided form reads them one
        by one (`provided_get_many`)."""
        ...

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """The live rows whose key starts with `prefix`, in key order."""
        ...

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """One page of a bounded range scan (C8): the live keys under the
        request's prefix and within its bounds, in its direction, at most its
        limit, and a token to resume past the page when more keys follow."""
        ...

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The feed rows after `after`, in revision order, at most `limit`.
        Raises `StoreError.stale_cursor` when `after` is below the revision
        the feed has been trimmed through."""
        ...

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Removes the feed rows at or below `before` and returns how many
        went; the lowest cursor the feed serves moves to `before`."""
        ...

    def reap_expired(self) raises StoreError -> Int:
        """Removes the keys the store's clock has expired, writing an
        `Event.expire` row for each, and returns how many went."""
        ...

    def commit_stats(self) -> CommitStats:
        """Counts of transactions committed and syncs performed."""
        ...

    def now(self) raises StoreError -> StoreTime:
        """The store's clock now."""
        ...

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction: a batch of one (`provided_txn`)."""
        ...

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """Reads the store's clock, hands the reading to `build`, and commits
        the transaction it returns (`provided_txn_stamped`); absent when
        `build` returns none."""
        ...

    def head(self) raises StoreError -> Optional[Revision]:
        """The revision of the newest feed row, when the back end can say;
        absent otherwise."""
        ...

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """Commits what `decide` returns only while every key of `claim` still
        holds the version read first (`provided_claim_decide`)."""
        ...

    def notify(self, notices: List[Notice]):
        """Sends notices of a write to the processes that listen to the
        store; a back end with no listeners does nothing."""
        ...


def provided_txn[
    S: Store
](store: S, var txn: Txn) raises StoreError -> Outcome:
    """The provided `Store.txn`: a batch of one. A back end returns one outcome
    per transaction; an empty answer is its bug and aborts."""
    var batch = List[Txn]()
    batch.append(txn^)
    var results = store.apply_batch(batch^)
    if len(results) == 0:
        abort("apply_batch returned no outcome for a batch of one")
    return results[0].copy()


def provided_get_many[
    S: Store
](store: S, keys: List[String]) raises StoreError -> List[Entry]:
    """The provided `Store.get_many`: the rows under `keys` that exist, in key
    order, each key once, read one by one."""
    var wanted = List[String]()
    for i in range(len(keys)):
        # Insertion into the sorted, duplicate-free list: the first place
        # whose key is not below `keys[i]`.
        var at = 0
        while at < len(wanted) and compare_keys(wanted[at], keys[i]) < 0:
            at += 1
        if at < len(wanted) and wanted[at] == keys[i]:
            continue
        wanted.insert(at, keys[i].copy())
    var rows = List[Entry]()
    for i in range(len(wanted)):
        var row = store.get(wanted[i])
        if row:
            rows.append(Entry(wanted[i].copy(), row.value().copy()))
    return rows^


def provided_txn_stamped[
    S: Store, B: TxnBuilder
](store: S, mut build: B) raises StoreError -> Optional[Outcome]:
    """The provided `Store.txn_stamped`: reads the store's clock, builds the
    transaction from the reading, and commits it; absent when `build` returns
    none."""
    var now = store.now()
    var built = build.build(now)
    if not built:
        return None
    var outcome = store.txn(built.value().copy())
    return Optional[Outcome](outcome^)


struct _PlainRead[S: Store, o: Origin[mut=False]](TxnRead):
    """The `TxnRead` of a store itself: each read is the store's own (Rust's
    `Plain`). Holds a pointer to the store, which outlives it."""

    var _store: Pointer[Self.S, Self.o]

    def __init__(out self, store: Pointer[Self.S, Self.o]):
        self._store = store

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        """The store's `get`."""
        return self._store[].get(key)

    def scan_prefix(
        mut self, prefix: String
    ) raises StoreError -> List[Entry]:
        """The store's `scan_prefix`."""
        return self._store[].scan_prefix(prefix)


def provided_claim_decide[
    S: Store, D: ClaimDecider
](
    store: S, claim: List[String], mut decide: D
) raises StoreError -> Claim:
    """The provided `Store.claim_decide`: reads each key of `claim` (any gone
    is `Claim.held()`), asks `decide` for a transaction from reads of the
    store (none is `Claim.declined()`), adds a check of each claimed key at the
    version read, and commits it."""
    var versions = List[Cond]()
    for i in range(len(claim)):
        var row = store.get(claim[i])
        if not row:
            return Claim.held()
        versions.append(Cond.version(row.value().version))
    var view = _PlainRead(Pointer(to=store))
    var decided = decide.decide(view)
    if not decided:
        return Claim.declined()
    var txn = decided.value().copy()
    for i in range(len(claim)):
        txn = txn^.check(claim[i].copy(), versions[i])
    var outcome = store.txn(txn^)
    if outcome.is_ok():
        return Claim.committed(outcome.commit())
    return Claim.conflict(outcome.conflict())
