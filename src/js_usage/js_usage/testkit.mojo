# =============================================================================
# testkit.mojo: what the tests of this package share: builders of the plain
# values the Rust tests build, and the stores they run over.
#
# The port of the helpers of crates/js-usage/tests/common/mod.rs (`host`,
# `lease`, `row`, `put`, `Wrapped`, `fake`, and `on_both` as `fresh_fake` and
# `fresh_sqlite`) and of `ring::tests::series`. It is part of the package, and
# not of its tests, because a test file cannot export what the others import.
#
# Differences from the Rust code:
# - Rust's `on_both(name, test)` runs `test` over each store in turn. Mojo has
#   no closure to pass, so a test is a generic `check[S: Store](store:
#   ArcPointer[S])` and the test calls it with `fresh_fake()` and then with
#   `fresh_sqlite()`.
# - Rust has three wrappers over a store (`Wrapped` of tests/common/mod.rs,
#   `TestStore` of src/testkit.rs and `Hooked` of tests/tail_cases/mod.rs); `Wrapped`
#   here is all three, and each switch fails the call its Rust wrapper failed:
#   `set_fail_scan` fails `scan_range` (Rust `Wrapped.fail_scan`),
#   `set_fail_scan_prefix` fails `scan_prefix` (`TestStore.fail_scan` and
#   `Hooked.fail_scan`), `set_fail_get` fails `get`, `set_fail_batch` fails
#   `apply_batch` and so `txn`. `txn_count` counts the transactions asked of it.
#   `fail_scan_nth` and `fail_batch_nth` fail the n-th `scan_range` or `apply_batch`
#   from now on and no other (the history tests' `Hooked.fail_scan` and
#   `Hooked.fail_batch`).
#   `set_get_hook` is `TestStore.on_get` (writes through the store underneath after
#   every successful `get`, or after the next one), `queue_after_scan_prefix` is
#   `Hooked.after_scan` and `on_next_batch` is `Hooked.on_batch`, which instead of a
#   closure adds a delta to the counts a `StoreTailSink` holds (`TailCell`) and
#   fails the transaction when told to.
# - `Wrapped` holds the store it delegates to behind an `ArcPointer`, and its
#   switches behind another, so a copy of it is another handle on the same
#   wrapper: a test keeps one copy to flip a switch and gives the other to the
#   series. The Rust wrapper's `fail_*` flags are `set_fail_get`,
#   `set_fail_scan` and `set_fail_batch`; `after_get` and `after_scan` are the
#   one-shot writes `write_after_get` and `write_after_scan`.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.tempfile import mkdtemp

from atomic_alias import AtomicI64
from clock import ManualClock
from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    CommitStats,
    Cond,
    Entry,
    Fake,
    Flaw,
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
    Version,
    Versioned,
)
from js_state.sqlite import Options, SqliteStore
from js_state.store import (
    provided_claim_decide,
    provided_get_many,
    provided_txn,
    provided_txn_stamped,
)
from js_types import HostId
from sync import SpinMutex

from .minute import NodeMinute
from .ring import RunMinute, RunSeries
from .tail import TailCell, TailDelta, merge_pending


def host(name: String) -> HostId:
    """The host id `name`; aborts when it is not one."""
    try:
        return HostId.new(name)
    except:
        abort("testkit: a valid host id")  # cov: unreachable every caller passes a valid host id


def row(minute: UInt64) -> NodeMinute:
    """A node minute whose three figures all differ, so a swapped field
    shows."""
    return NodeMinute(
        minute=minute,
        cpu_millis=UInt32(minute % 100_000) + 1,
        ws_max_bytes=minute * 1000 + 7,
        leases=UInt32(minute % 50) + 2,
    )


def series(minutes: List[Tuple[UInt32, UInt64]]) -> RunSeries:
    """A run of cores and working sets per minute, minute 0 first: the pair at
    index `i` is minute `i`."""
    var out = List[RunMinute]()
    for i in range(len(minutes)):
        out.append(
            RunMinute(
                minute=UInt32(i),
                cores_milli=minutes[i][0],
                ws_bytes=minutes[i][1],
            )
        )
    return RunSeries(minutes=out^, flags=0)


def fresh_fake() -> ArcPointer[Fake]:
    """A fresh, empty in-memory store (the correct fake, on a manual clock)."""
    return ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))


def fresh_sqlite() raises -> ArcPointer[SqliteStore[ManualClock]]:
    """A fresh, empty SQLite store: a file in a scratch directory made for it,
    on a manual clock."""
    var dir = mkdtemp()
    try:
        return ArcPointer[SqliteStore[ManualClock]](
            SqliteStore[ManualClock].open(
                dir + "/state.db", ManualClock(), Options.default()
            )
        )
    except e:
        raise Error(String(e))


def put[S: Store](store: ArcPointer[S], key: String, value: List[UInt8]) raises:
    """Puts `value` under `key` unconditionally."""
    var outcome = store[].txn(Txn().put(key.copy(), value.copy(), Cond.any()))
    if outcome.is_err():
        raise Error("an unconditional put did not commit")


def put_text[S: Store](store: ArcPointer[S], key: String, value: String) raises:
    """Puts the bytes of `value` under `key` unconditionally."""
    put(store, key, List[UInt8](value.as_bytes()))


def keys_under[
    S: Store
](store: ArcPointer[S], prefix: String) raises -> List[String]:
    """The keys of the live rows under `prefix`, in key order."""
    var out = List[String]()
    var rows = store[].scan_prefix(prefix)
    for i in range(len(rows)):
        out.append(rows[i].key.copy())
    return out^


@fieldwise_init
struct _GetHook(Copyable, Movable):
    """Writes made through the inner store after a successful `get`."""

    var writes: List[Entry]
    # Whether the hook runs once (after the next `get`) or after every `get`.
    var once: Bool
    # Whether `get` fails from the run of the hook on.
    var then_fail_get: Bool


@fieldwise_init
struct _BatchHook(Copyable, Movable):
    """What the next transaction does before it is applied."""

    # The counts a sink holds, to add `delta` to.
    var cell: Optional[ArcPointer[TailCell]]
    var delta: TailDelta
    # Whether the transaction then fails.
    var fail: Bool
    # When set: the progress event the transaction raises on arriving (added 1
    # to), and the one it spins on until another thread raises it (above 0),
    # before it does anything else.
    var entered: Optional[ArcPointer[AtomicI64]]
    var release: Optional[ArcPointer[AtomicI64]]


struct _Knobs(Movable):
    """What a `Wrapped` store is told to do, and the lock that guards it."""

    var mutex: SpinMutex
    var fail_get: Bool
    var fail_scan: Bool
    var fail_prefix: Bool
    var fail_batch: Bool
    var txns: Int
    var scans: Int
    var fail_scan_at: Int
    var fail_batch_at: Int
    var after_get: Optional[Entry]
    var after_scan: Optional[Entry]
    var get_hook: Optional[_GetHook]
    var prefix_writes: List[Entry]
    var batch_hook: Optional[_BatchHook]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.fail_get = False
        self.fail_scan = False
        self.fail_prefix = False
        self.fail_batch = False
        self.txns = 0
        self.scans = 0
        self.fail_scan_at = 0
        self.fail_batch_at = 0
        self.after_get = Optional[Entry]()
        self.after_scan = Optional[Entry]()
        self.get_hook = Optional[_GetHook]()
        self.prefix_writes = List[Entry]()
        self.batch_hook = Optional[_BatchHook]()


def down() -> StoreError:
    """The failure a switched-off call of a `Wrapped` store raises."""
    return StoreError.failed("boom")


def entry(key: String, value: List[UInt8]) -> Entry:
    """A key and a value to write, as the one-shot writes hold them."""
    return Entry(
        key.copy(), Versioned(value.copy(), Version(0), Optional[StoreTime]())
    )


struct Wrapped[S: Store](Store, Copyable):
    """A store that delegates to another and can be told to fail a call, or to
    let a second writer in right after a read. A copy is another handle on the
    same wrapper, with the same switches."""

    var _inner: ArcPointer[Self.S]
    var _knobs: ArcPointer[_Knobs]

    def __init__(out self, var inner: ArcPointer[Self.S]):
        """A wrapper of `inner` that fails nothing until told to."""
        self._inner = inner^
        self._knobs = ArcPointer[_Knobs](_Knobs())

    def set_fail_get(self, fail: Bool):
        """Makes `get` fail (`True`) or work (`False`)."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_get = fail
        knobs.mutex.unlock()

    def set_fail_scan(self, fail: Bool):
        """Makes `scan_range` fail (`True`) or work (`False`)."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_scan = fail
        knobs.mutex.unlock()

    def set_fail_batch(self, fail: Bool):
        """Makes `apply_batch` (and so `txn`) fail (`True`) or work
        (`False`)."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_batch = fail
        knobs.mutex.unlock()

    def fail_scan_nth(self, n: Int):
        """Fails the `n`th `scan_range` from now on (counting from 1), and no
        other."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_scan_at = knobs.scans + n
        knobs.mutex.unlock()

    def fail_batch_nth(self, n: Int):
        """Fails the `n`th `apply_batch` from now on (counting from 1), and no
        other."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_batch_at = knobs.txns + n
        knobs.mutex.unlock()

    def set_fail_scan_prefix(self, fail: Bool):
        """Makes `scan_prefix` fail (`True`) or work (`False`)."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.fail_prefix = fail
        knobs.mutex.unlock()

    def txn_count(self) -> Int:
        """How many transactions (`apply_batch` calls, failed ones too) were
        asked of this wrapper."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        var out = knobs.txns
        knobs.mutex.unlock()
        return out

    def set_get_hook(
        self, writes: List[Entry], once: Bool, then_fail_get: Bool
    ):
        """After successful `get`s, writes `writes` (a key and its value each)
        through the inner store: after the next one only when `once`, after every
        one otherwise. With `then_fail_get`, `get` fails from the first run of the
        hook on."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.get_hook = Optional[_GetHook](
            _GetHook(
                writes=writes.copy(), once=once, then_fail_get=then_fail_get
            )
        )
        knobs.mutex.unlock()

    def clear_get_hook(self):
        """Removes the hook of `set_get_hook`."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.get_hook = Optional[_GetHook]()
        knobs.mutex.unlock()

    def queue_after_scan_prefix(self, key: String, value: List[UInt8]):
        """After a later successful `scan_prefix`, writes `value` under `key`
        through the inner store: one queued write for each scan, in the order
        queued, while any are left."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.prefix_writes.append(entry(key, value))
        knobs.mutex.unlock()

    def on_next_batch(
        self,
        cell: Optional[ArcPointer[TailCell]],
        delta: TailDelta,
        fail: Bool,
    ):
        """At the next transaction, once and before it is applied: adds `delta`
        to the counts waiting in `cell` (when there is a cell), and fails the
        transaction when `fail`."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.batch_hook = Optional[_BatchHook](
            _BatchHook(
                cell=cell.copy(),
                delta=delta.copy(),
                fail=fail,
                entered=Optional[ArcPointer[AtomicI64]](),
                release=Optional[ArcPointer[AtomicI64]](),
            )
        )
        knobs.mutex.unlock()

    def hold_next_batch(
        self,
        entered: ArcPointer[AtomicI64],
        release: ArcPointer[AtomicI64],
        fail: Bool,
    ):
        """At the next transaction, once: adds 1 to `entered` on arriving,
        spins until `release` is above 0, and only then fails the transaction
        when `fail` (else applies it). The flush that asked for it is held inside
        its write meanwhile."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.batch_hook = Optional[_BatchHook](
            _BatchHook(
                cell=Optional[ArcPointer[TailCell]](),
                delta=TailDelta(),
                fail=fail,
                entered=Optional[ArcPointer[AtomicI64]](entered),
                release=Optional[ArcPointer[AtomicI64]](release),
            )
        )
        knobs.mutex.unlock()

    def write_after_get(self, key: String, value: List[UInt8]):
        """After the next successful `get`, writes `value` under `key` through
        the inner store, once: the second writer got in."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.after_get = Optional[Entry](entry(key, value))
        knobs.mutex.unlock()

    def write_after_scan(self, key: String, value: List[UInt8]):
        """After the next successful `scan_range`, writes `value` under `key`
        through the inner store, once."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.after_scan = Optional[Entry](entry(key, value))
        knobs.mutex.unlock()

    def _interfere(self, after_scan: Bool) raises StoreError:
        """Runs the armed one-shot write of a read, if there is one, and (after a
        `get`) the hook of `set_get_hook`."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        var armed = Optional[Entry]()
        var hook = Optional[_GetHook]()
        if after_scan:
            armed = knobs.after_scan.copy()
            knobs.after_scan = Optional[Entry]()
        else:
            armed = knobs.after_get.copy()
            knobs.after_get = Optional[Entry]()
            hook = knobs.get_hook.copy()
            if hook:
                if hook.value().once:
                    knobs.get_hook = Optional[_GetHook]()
                if hook.value().then_fail_get:
                    knobs.fail_get = True
        knobs.mutex.unlock()
        if armed:
            _ = self._inner[].txn(
                Txn().put(
                    armed.value().key.copy(),
                    armed.value().row.value.copy(),
                    Cond.any(),
                )
            )
        if hook:
            for i in range(len(hook.value().writes)):
                _ = self._inner[].txn(
                    Txn().put(
                        hook.value().writes[i].key.copy(),
                        hook.value().writes[i].row.value.copy(),
                        Cond.any(),
                    )
                )

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Fails when told to, else forwards the batch."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.txns += 1
        var fail = knobs.fail_batch or knobs.txns == knobs.fail_batch_at
        var hook = knobs.batch_hook.copy()
        knobs.batch_hook = Optional[_BatchHook]()
        knobs.mutex.unlock()
        if hook:
            if hook.value().entered:
                _ = hook.value().entered.value()[].fetch_add(Int64(1))
                ref release = hook.value().release.value()[]
                while release.load() == Int64(0):
                    pass
            if hook.value().cell:
                merge_pending(hook.value().cell.value(), hook.value().delta)
            if hook.value().fail:
                raise down()
        if fail:
            raise down()
        return self._inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """Fails when told to, else reads, then lets the second writer in."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        var fail = knobs.fail_get
        knobs.mutex.unlock()
        if fail:
            raise down()
        var found = self._inner[].get(key)
        self._interfere(False)
        return found^

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The rows under `keys`, read one by one through `get`."""
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Fails when told to, else scans, then writes the next queued write
        (`queue_after_scan_prefix`) through the inner store."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        var fail = knobs.fail_prefix
        knobs.mutex.unlock()
        if fail:
            raise down()
        var rows = self._inner[].scan_prefix(prefix)
        knobs.mutex.lock()
        var next = Optional[Entry]()
        if len(knobs.prefix_writes) > 0:
            next = Optional[Entry](knobs.prefix_writes.pop(0))
        knobs.mutex.unlock()
        if next:
            _ = self._inner[].txn(
                Txn().put(
                    next.value().key.copy(),
                    next.value().row.value.copy(),
                    Cond.any(),
                )
            )
        return rows^

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """Fails when told to, else scans, then lets the second writer in."""
        ref knobs = self._knobs[]
        knobs.mutex.lock()
        knobs.scans += 1
        var fail = knobs.fail_scan or knobs.scans == knobs.fail_scan_at
        knobs.mutex.unlock()
        if fail:
            raise down()
        var page = self._inner[].scan_range(scan)
        self._interfere(True)
        return page^

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """Forwards the call."""
        return self._inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Forwards the call."""
        return self._inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        """Forwards the call."""
        return self._inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        """The inner store's counts."""
        return self._inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        """The inner store's clock."""
        return self._inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction: a batch of one."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """Builds a transaction from the clock's reading and applies it."""
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        """The inner store's head."""
        return self._inner[].head()

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """Decides and commits as the provided form does, through this
        wrapper."""
        return provided_claim_decide(self, claim, decide)

    def notify(self, notices: List[Notice]):
        """Forwards the notices."""
        self._inner[].notify(notices)


trait StoreFactory:
    """Opens fresh, empty stores wrapped in a `Wrapped`, for the scenarios that
    need several stores of one kind (the Rust scenarios take a closure that makes
    one; Mojo passes a value that does)."""

    # The store the wrapper delegates to.
    comptime S: Store

    def open(self) raises -> ArcPointer[Wrapped[Self.S]]:
        """A fresh, empty store."""
        ...


struct FakeFactory(StoreFactory, ImplicitlyCopyable):
    """Fresh in-memory stores."""

    comptime S = Fake

    def __init__(out self):
        """A factory of in-memory stores."""
        pass

    def open(self) raises -> ArcPointer[Wrapped[Fake]]:
        """A fresh, empty in-memory store."""
        return ArcPointer[Wrapped[Fake]](Wrapped[Fake](fresh_fake()))


struct SqliteFactory(StoreFactory, ImplicitlyCopyable):
    """Fresh SQLite stores, each a file in a scratch directory of its own."""

    comptime S = SqliteStore[ManualClock]

    def __init__(out self):
        """A factory of SQLite stores."""
        pass

    def open(self) raises -> ArcPointer[Wrapped[SqliteStore[ManualClock]]]:
        """A fresh, empty SQLite store."""
        return ArcPointer[Wrapped[SqliteStore[ManualClock]]](
            Wrapped[SqliteStore[ManualClock]](fresh_sqlite())
        )
