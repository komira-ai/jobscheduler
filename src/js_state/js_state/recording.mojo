# =============================================================================
# recording.mojo: a store that forwards to another and remembers what it was
# asked for.
#
# The port of `js_state::recording` (crates/js-state/src/recording.rs):
# `RecordingStore`, `Write`, `WriteKind` and `Read`. A `RecordingStore` forwards
# every call to the store underneath and remembers every write it was asked for
# (the operations of each transaction, with the kind of operation and whether the
# transaction committed), every read that names keys or the clock, every reap and
# every notice, so a test can assert which keys a component touched, what it
# read and what it told, after the fact. The feed, the head, the counters and
# what a decision of `claim_decide` reads inside its transaction are not
# recorded; a precondition-only operation (a check) is not a write.
#
# Differences from the Rust code: Mojo has no trait objects, so
# `RecordingStore[S: Store]` holds an `ArcPointer[S]` (Rust's `Arc<dyn Store>`)
# and the store it wraps keeps its type. Rust shares a recording store as an
# `Arc<RecordingStore>`; here `RecordingStore.copy()` is a second handle on the
# same log and the same inner store, and every method takes `self` immutably.
# What was recorded lives behind an `ArcPointer` and a komira `SpinMutex`; every
# path unlocks, no lock is held while the store underneath runs, and a
# `SpinMutex` is not poisoned. `Write` and `Read` are tagged structs (a
# `UInt8` kind and the payload fields; build a `Read` with the static method of
# its name, ask with `is_<name>`). The closures of `claim_decide` and
# `txn_stamped` are the traits `ClaimDecider` and `TxnBuilder`, and the
# recording store hands the store underneath a decider (or builder) that calls
# the caller's and keeps the transaction it returned. `Read.key` is the key,
# or the prefix of a scan; `Read.keys` is the keys of a `get_many`.
# `Writable` writes the Rust `Debug` form (`Write { key: "a", kind: Put,
# committed: true }`, `GetMany(["a", "b"])`, `Now`).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from ._debug import debug_quoted
from .clock import StoreTime
from .scan import ScanPage, ScanRange, compare_keys
from .store import (
    Claim,
    ClaimDecider,
    Store,
    TxnBuilder,
    TxnRead,
    provided_txn,
)
from .types import (
    Changes,
    CommitStats,
    Entry,
    Notice,
    Outcome,
    Revision,
    StoreError,
    Txn,
    Versioned,
)


struct WriteKind(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """What a recorded write did to its key: `WriteKind.PUT` (a put, with or
    without a time to live), `WriteKind.DELETE` or `WriteKind.NEXT` (a counter
    increment; the recorded key is the counter's name)."""

    # Which kind, one of the members below.
    var kind: UInt8

    def __init__(out self, kind: UInt8):
        """The kind numbered `kind` (use the members, not numbers)."""
        self.kind = kind

    # A put, with or without a time to live.
    comptime PUT = WriteKind(0)
    # A delete.
    comptime DELETE = WriteKind(1)
    # A counter increment; the recorded key is the counter's name.
    comptime NEXT = WriteKind(2)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust variant name: `Put`, `Delete` or `Next`."""
        if self.kind == 0:
            writer.write("Put")
        elif self.kind == 1:
            writer.write("Delete")
        else:
            writer.write("Next")


@fieldwise_init
struct Write(Copyable, Movable, Equatable, Writable):
    """One write a `RecordingStore` was asked for."""

    # The key (or the counter's name for `WriteKind.NEXT`).
    var key: String
    # The kind of operation.
    var kind: WriteKind
    # Whether its transaction committed. A write refused (a failed
    # precondition, a store failure) is recorded too, with `False`: the
    # question a test asks is usually which keys a component tried to write.
    var committed: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.kind == other.kind
            and self.committed == other.committed
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Write { key: "a", kind: Put, committed: true }`."""
        writer.write(
            "Write { key: ",
            debug_quoted(self.key),
            ", kind: ",
            self.kind,
            ", committed: ",
            self.committed,
            " }",
        )


# The tags of `Read`.
comptime _GET: UInt8 = 0
comptime _GET_MANY: UInt8 = 1
comptime _SCAN_PREFIX: UInt8 = 2
comptime _SCAN_RANGE: UInt8 = 3
comptime _NOW: UInt8 = 4


struct Read(Copyable, Movable, Equatable, Writable):
    """One read a `RecordingStore` was asked for: `Read.get(key)`,
    `Read.get_many(keys)` (the keys as they were asked for),
    `Read.scan_prefix(prefix)`, `Read.scan_range(prefix)` (a C8 scan) or
    `Read.now()` (a read of the store's clock). The feed, the head and the
    counters are not recorded, nor what a decision of `Store.claim_decide`
    reads inside its transaction."""

    var _tag: UInt8
    # The key of a get, or the prefix of a scan; empty otherwise.
    var key: String
    # The keys of a `get_many`, as asked; empty otherwise.
    var keys: List[String]

    def __init__(out self, tag: UInt8, var key: String, var keys: List[String]):
        self._tag = tag
        self.key = key^
        self.keys = keys^

    @staticmethod
    def get(key: String) -> Read:
        """A get of `key`."""
        return Read(_GET, key.copy(), List[String]())

    @staticmethod
    def get_many(keys: List[String]) -> Read:
        """A get of `keys` at once (`Store.get_many`), as they were asked
        for."""
        return Read(_GET_MANY, String(), keys.copy())

    @staticmethod
    def scan_prefix(prefix: String) -> Read:
        """A prefix scan under `prefix`."""
        return Read(_SCAN_PREFIX, prefix.copy(), List[String]())

    @staticmethod
    def scan_range(prefix: String) -> Read:
        """A range scan (C8) under `prefix`."""
        return Read(_SCAN_RANGE, prefix.copy(), List[String]())

    @staticmethod
    def now() -> Read:
        """A read of the store's clock (`Store.now`)."""
        return Read(_NOW, String(), List[String]())

    def is_get(self) -> Bool:
        """Whether this is a get of one key."""
        return self._tag == _GET

    def is_get_many(self) -> Bool:
        """Whether this is a get of several keys at once."""
        return self._tag == _GET_MANY

    def is_scan_prefix(self) -> Bool:
        """Whether this is a prefix scan."""
        return self._tag == _SCAN_PREFIX

    def is_scan_range(self) -> Bool:
        """Whether this is a range scan."""
        return self._tag == _SCAN_RANGE

    def is_now(self) -> Bool:
        """Whether this is a read of the clock."""
        return self._tag == _NOW

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.key == other.key
            and self.keys == other.keys
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Get("k")`, `GetMany(["a", "b"])`, `ScanPrefix("p/")`,
        `ScanRange("p/")` or `Now`."""
        if self._tag == _GET:
            writer.write("Get(", debug_quoted(self.key), ")")
        elif self._tag == _GET_MANY:
            writer.write("GetMany([")
            for i in range(len(self.keys)):
                if i > 0:
                    writer.write(", ")
                writer.write(debug_quoted(self.keys[i]))
            writer.write("])")
        elif self._tag == _SCAN_PREFIX:
            writer.write("ScanPrefix(", debug_quoted(self.key), ")")
        elif self._tag == _SCAN_RANGE:
            writer.write("ScanRange(", debug_quoted(self.key), ")")
        else:
            writer.write("Now")


struct _LogCell(Movable):
    """What a recording store remembers, and the lock that guards it."""

    var mutex: SpinMutex
    var writes: List[Write]
    var reads: List[Read]
    var reaps: Int
    var notices: List[Notice]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.writes = List[Write]()
        self.reads = List[Read]()
        self.reaps = 0
        self.notices = List[Notice]()


struct _CaptureDecider[D: ClaimDecider, o: Origin[mut=True]](ClaimDecider):
    """A decider that asks the caller's and keeps the transaction it
    answered, so the recording store can record it. Holds a pointer to the
    caller's decider, which outlives it."""

    var _inner: Pointer[Self.D, Self.o]
    var decided: Optional[Txn]

    def __init__(out self, inner: Pointer[Self.D, Self.o]):
        self._inner = inner
        self.decided = None

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        self.decided = self._inner[].decide(view)
        return self.decided.copy()


struct _CaptureBuilder[B: TxnBuilder, o: Origin[mut=True]](TxnBuilder):
    """A builder that asks the caller's and keeps the transaction it
    answered, so the recording store can record it. Holds a pointer to the
    caller's builder, which outlives it."""

    var _inner: Pointer[Self.B, Self.o]
    var built: Optional[Txn]

    def __init__(out self, inner: Pointer[Self.B, Self.o]):
        self._inner = inner
        self.built = None

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        self.built = self._inner[].build(now)
        return self.built.copy()


struct RecordingStore[S: Store](Store, Copyable):
    """Forwards every call to the store underneath and records the writes and
    the reads (`Write`, `Read`), the reaps and the notices. A precondition-only
    operation (a check) is not a write and is not recorded. A copy is another
    handle on the same store and the same log."""

    var _inner: ArcPointer[Self.S]
    var _log: ArcPointer[_LogCell]

    def __init__(out self, var inner: ArcPointer[Self.S]):
        """Records the writes made through the returned store to `inner`."""
        self._inner = inner^
        self._log = ArcPointer[_LogCell](_LogCell())

    def writes(self) -> List[Write]:
        """Every recorded write, in the order it was asked for (the
        operations of one transaction in order, a batch's transactions in
        order)."""
        ref log = self._log[]
        log.mutex.lock()
        var out = log.writes.copy()
        log.mutex.unlock()
        return out^

    def reads(self) -> List[Read]:
        """Every recorded read, in the order it was asked for."""
        ref log = self._log[]
        log.mutex.lock()
        var out = log.reads.copy()
        log.mutex.unlock()
        return out^

    def keys(self) -> List[String]:
        """The distinct keys written, sorted."""
        ref log = self._log[]
        var out = List[String]()
        log.mutex.lock()
        for i in range(len(log.writes)):
            ref key = log.writes[i].key
            var at = 0
            while at < len(out) and compare_keys(out[at], key) < 0:
                at += 1
            if at < len(out) and out[at] == key:
                continue
            out.insert(at, key.copy())
        log.mutex.unlock()
        return out^

    def reaps(self) -> Int:
        """How many reaps were asked for (a reap writes `Expire` rows for keys
        the caller does not name, so it is counted, not listed)."""
        ref log = self._log[]
        log.mutex.lock()
        var out = log.reaps
        log.mutex.unlock()
        return out

    def notices(self) -> List[Notice]:
        """Every notice sent through this store (`Store.notify`), in the order
        sent."""
        ref log = self._log[]
        log.mutex.lock()
        var out = log.notices.copy()
        log.mutex.unlock()
        return out^

    def clear(self):
        """Forgets what was recorded so far: the writes, the reads, the reaps
        and the notices."""
        ref log = self._log[]
        log.mutex.lock()
        log.writes = List[Write]()
        log.reads = List[Read]()
        log.reaps = 0
        log.notices = List[Notice]()
        log.mutex.unlock()

    def _read(self, var read: Read):
        """Records a read."""
        ref log = self._log[]
        log.mutex.lock()
        log.reads.append(read^)
        log.mutex.unlock()

    def _record(self, txn: Txn, committed: Bool):
        """Records the writes of `txn`, in order; a check is not one."""
        ref log = self._log[]
        log.mutex.lock()
        for i in range(len(txn.ops)):
            ref op = txn.ops[i]
            if op.is_check():
                continue
            var kind = WriteKind.PUT
            if op.is_delete():
                kind = WriteKind.DELETE
            elif op.is_next():
                kind = WriteKind.NEXT
            log.writes.append(Write(op.key.copy(), kind, committed))
        log.mutex.unlock()

    # ------------------------------------------------------------------ Store

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Forwards the batch and records each transaction's writes, committed
        when its outcome is `ok`; a failed call records them as not committed
        and the error passes through."""
        var results = List[Outcome]()
        var failure = Optional[StoreError]()
        try:
            results = self._inner[].apply_batch(batch.copy())
        except e:
            failure = Optional[StoreError](e^)
        for i in range(len(batch)):
            var committed = (not failure) and i < len(results) and results[
                i
            ].is_ok()
            self._record(batch[i], committed)
        if failure:
            raise failure.value().copy()
        return results^

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """Records the read and forwards it."""
        self._read(Read.get(key))
        return self._inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """Records one read of all `keys` and forwards the call (the store
        underneath may read them in one call)."""
        self._read(Read.get_many(keys))
        return self._inner[].get_many(keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Records the read and forwards it."""
        self._read(Read.scan_prefix(prefix))
        return self._inner[].scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """Records the read, under the scan's prefix, and forwards it."""
        self._read(Read.scan_range(scan.prefix))
        return self._inner[].scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """Forwards the call; the feed is not recorded."""
        return self._inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Forwards the call; a trim is not a write."""
        return self._inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        """Counts the reap and forwards it."""
        ref log = self._log[]
        log.mutex.lock()
        log.reaps += 1
        log.mutex.unlock()
        return self._inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        """The store underneath's counts."""
        return self._inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        """Records the read of the clock and forwards it."""
        self._read(Read.now())
        return self._inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction: a batch of one, so it is recorded as the
        batch is."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """Forwards the call and records the transaction `build` returned
        (none when it declined), committed when the outcome is `ok`. The
        clock reading is the store's own, read inside the call, and is not
        recorded as a read."""
        var capture = _CaptureBuilder(Pointer(to=build))
        var outcome = Optional[Outcome]()
        var failure = Optional[StoreError]()
        try:
            outcome = self._inner[].txn_stamped(capture)
        except e:
            failure = Optional[StoreError](e^)
        if capture.built:
            var committed = (
                (not failure) and Bool(outcome) and outcome.value().is_ok()
            )
            self._record(capture.built.value(), committed)
        if failure:
            raise failure.value().copy()
        return outcome^

    def head(self) raises StoreError -> Optional[Revision]:
        """The store underneath's head."""
        return self._inner[].head()

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """Forwards the call and records the transaction `decide` returned
        (none when it declined or the claim was not held), committed when the
        claim committed. What the decision reads is not recorded."""
        var capture = _CaptureDecider(Pointer(to=decide))
        var result = Optional[Claim]()
        var failure = Optional[StoreError]()
        try:
            result = Optional[Claim](
                self._inner[].claim_decide(claim, capture)
            )
        except e:
            failure = Optional[StoreError](e^)
        if capture.decided:
            var committed = (
                (not failure) and Bool(result) and result.value().is_committed()
            )
            self._record(capture.decided.value(), committed)
        if failure:
            raise failure.value().copy()
        return result.value().copy()

    def notify(self, notices: List[Notice]):
        """Records the notices, in the order sent, and passes them on to the
        store underneath."""
        ref log = self._log[]
        log.mutex.lock()
        for i in range(len(notices)):
            log.notices.append(notices[i].copy())
        log.mutex.unlock()
        self._inner[].notify(notices)
