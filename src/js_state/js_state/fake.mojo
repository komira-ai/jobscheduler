# =============================================================================
# fake.mojo: the in-memory back end, the executable spec of the contract.
#
# The port of `js_state::fake` (crates/js-state/src/fake.rs), with the three
# constants of the conformance suite the fake reads: `RACE_KEY`, `C1_RACERS`
# (crates/js-state/src/conformance.rs) and `C8_SNAPSHOT_PREFIX`
# (crates/js-state/src/conformance/c8_snapshot.rs). `FakeBackend`, the suite's
# factory, is not here: it lives in the conformance package.
#
# A `Fake` keeps a live copy of its data and a durable copy. Every sync (it
# costs `FAKE_SYNC_COST_NS` of the injected clock) copies live to durable;
# `Fake.restart` is a crash: it drops the live copy and reopens from the
# durable one. Group commit is visible in the clock: a batch costs one sync
# however many transactions it holds.
#
# `Flaw` names deliberate defects, at least one per clause. A fake built with
# a flaw must fail the clause it breaks, which is what proves the clause can
# fail.
#
# Differences from the Rust code:
# - State lives behind `ArcPointer`s and komira `SpinMutex`es, not
#   `Arc<Mutex<..>>`; every path unlocks. A `SpinMutex` is not poisoned.
# - Rust's `Condvar`s become polls: the C1 gate (the callers of a racing
#   compare-and-set wait until `C1_RACERS` arrived) and the per-row wait of
#   `Flaw.SCAN_READS_PER_ROW` (for a commit since the previous row was read)
#   read a counter under its lock in 1 ms slices of
#   `Condvar.wait_until(MonotonicClock(), ..)`, which nothing signals, so it
#   sleeps one slice. Both waits end after 5000 slices (5 s) at the latest
#   (Rust's gate waits for ever; its per-row wait is the same 5 s), a count of
#   slices that `Fake.wait_for` can lower, and the counters are plain integers
#   under a `SpinMutex`, not atomics.
# - `claim_decide` hands its decision a copy of the live rows (see
#   fake_data.mojo), and a `Deferred` is a plain value that `finish` consumes.
# - Durations are `UInt64` nanoseconds; the store clock is komira's
#   `ManualClock`, which `Fake` copies (the copy shares the caller's time).
# - The scan limit of a range below 1 is read as 1, as the other back ends do.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock, MonotonicClock
from sync import Condvar, SpinMutex

from .clock import StoreTime
from .fake_data import (
    FakeData,
    FakeSeen,
    ends_with_char_max,
    entry_lower_bound,
    included,
    reversed_entries,
    span_positions,
    walk,
)
from .scan import Bound, ResumeToken, ScanPage, ScanRange, page_of, span_of
from .store import (
    Claim,
    ClaimDecider,
    Store,
    TxnBuilder,
    provided_get_many,
    provided_txn,
    provided_txn_stamped,
)
from .types import (
    Change,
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

# How much store time one durable sync takes on the fake, in nanoseconds (2 ms).
comptime FAKE_SYNC_COST_NS: UInt64 = 2_000_000

# The key the C1 race of the conformance suite writes: `Flaw.NON_LINEARIZABLE_CAS`
# misbehaves only on a transaction with a version precondition on it.
comptime RACE_KEY = "c1/race"

# How many callers race on `RACE_KEY` in clause C1.
comptime C1_RACERS = 8

# The prefix of the keys of the C8 page-snapshot check, where
# `Flaw.SCAN_READS_PER_ROW` shows its defect.
comptime C8_SNAPSHOT_PREFIX = "c8snap/"

# How many slices the waits of the fake last at most (5 s of 1 ms slices): the
# check they serve keeps a writer committing, so they end long before.
# `Fake.wait_for` changes it for one fake.
comptime _WAIT_SLICES: Int = 5000

# One slice of a wait, in nanoseconds (1 ms).
comptime _SLICE_NS: UInt64 = 1_000_000

# A take count no scan reaches.
comptime _NO_LIMIT: Int = 1 << 60


struct Flaw(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A deliberate defect: at least one per clause the suite checks."""

    # Which defect, one of the members below.
    var kind: UInt8

    def __init__(out self, kind: UInt8):
        """The flaw numbered `kind` (use the members, not numbers)."""
        self.kind = kind

    # A correct store.
    comptime NONE = Flaw(0)
    # C1: compare-and-set checks its version, lets go of the lock, and writes
    # later, so concurrent callers on one version all win. Only on `RACE_KEY`.
    comptime NON_LINEARIZABLE_CAS = Flaw(1)
    # C2: preconditions are checked one operation at a time, as each applies,
    # so a failure leaves the earlier operations written.
    comptime PARTIAL_TXN = Flaw(2)
    # C2: a counter is bumped outside the transaction, as a database sequence
    # is, so an increment in a transaction that aborts is kept.
    comptime COUNTER_SURVIVES_ABORT = Flaw(3)
    # C3: counters are not part of what a sync makes durable, so a restart
    # reissues values.
    comptime COUNTER_NOT_DURABLE = Flaw(4)
    # C4: expiry is judged by the clock reading taken when the store opened,
    # standing in for a caller's clock, not the store's current one.
    comptime CALLER_CLOCK_EXPIRY = Flaw(5)
    # C4: a key is still live at the reading that equals its expiry (the check
    # is `now <= expires_at`, not `now < expires_at`).
    comptime INCLUSIVE_EXPIRY = Flaw(6)
    # C5: the feed returns rows past a revision that has not committed yet.
    comptime FEED_PAST_PENDING = Flaw(7)
    # C5 prefix edges: a prefix scan of a prefix that ends in U+10FFFF reads
    # every key at or past the prefix, as a scan that takes a last character
    # with no successor for a prefix with no upper bound would.
    comptime PREFIX_SCAN_OPEN_PAST_MAX = Flaw(8)
    # C6: a write is acknowledged without the sync, so a crash loses it.
    comptime ACK_BEFORE_SYNC = Flaw(9)
    # C7: every transaction pays its own sync, even inside a batch.
    comptime UNGROUPED = Flaw(10)
    # C7: every batch pays two syncs, which costs too little store time to
    # miss the commit window, so only the sync count shows it.
    comptime DOUBLE_SYNC = Flaw(11)
    # C8: a range scan returns every key of its range, however small the
    # limit.
    comptime SCAN_IGNORES_LIMIT = Flaw(12)
    # C8: a range scan begins at the prefix whatever lower bound it is given.
    comptime SCAN_IGNORES_LOWER = Flaw(13)
    # C8: an excluded lower bound is treated as included, so resuming a
    # forward scan from a token returns the last key of the previous page
    # again.
    comptime SCAN_RESUMES_AT_TOKEN = Flaw(14)
    # C8: a range scan is not clipped to its prefix, only to its bounds.
    comptime SCAN_PAST_PREFIX = Flaw(15)
    # C8: a forward scan runs on past its upper bound to the end of the
    # prefix.
    comptime SCAN_IGNORES_UPPER = Flaw(16)
    # C8: a forward scan treats an excluded upper bound as included.
    comptime SCAN_INCLUDES_EXCLUDED_UPPER = Flaw(17)
    # C8: a reverse scan reads the forward page from the lower bound and
    # reverses it, so it returns the first keys of the range, not the last.
    comptime SCAN_REVERSES_FORWARD_PAGE = Flaw(18)
    # C8: a reverse scan treats an excluded upper bound as included, so
    # resuming it from a token returns the last key of the previous page
    # again.
    comptime SCAN_REVERSE_RESUMES_AT_TOKEN = Flaw(19)
    # C8: the limit is applied before the expiry filter (`LIMIT` in SQL,
    # expiry checked on the rows it returns), so an expired key in the window
    # takes a row's place and the page comes back short with no token.
    comptime SCAN_COUNTS_EXPIRED = Flaw(20)
    # C8: every non-empty page carries a token, the last one too.
    comptime SCAN_TOKEN_ON_LAST_PAGE = Flaw(21)
    # C8: a resumed page holds only keys that were live when the scan's first
    # page was read, as a cursor over the first page's snapshot would, so a
    # key committed ahead of the token since is skipped.
    comptime SCAN_SKIPS_AHEAD = Flaw(22)
    # C8: a resumed page shows each key's value as of the scan's first page.
    comptime SCAN_STALE_VALUES = Flaw(23)
    # C8: a page's keys are found under one lock, then each row's value is
    # read again by key under a lock of its own, so a commit between two rows
    # lands inside the page. Only under `C8_SNAPSHOT_PREFIX`, where it also
    # waits for a commit between rows so the defect shows on every page of
    # more than one row.
    comptime SCAN_READS_PER_ROW = Flaw(24)
    # C5 trim: `changes` never reports a stale cursor, so a read below the
    # floor returns the rows that remain as if they were the whole feed.
    comptime TRIM_KEEPS_NO_FLOOR = Flaw(25)
    # C5 trim: a trim deletes the row one revision past its bound.
    comptime TRIM_PAST_CURSOR = Flaw(26)
    # C5 trim: a trim returns one more than the rows it deleted.
    comptime TRIM_MISCOUNTS = Flaw(27)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def name(self) -> String:
        """The flaw's name, as the Rust variant is spelled."""
        if self == Flaw.NONE:
            return "None"
        if self == Flaw.NON_LINEARIZABLE_CAS:
            return "NonLinearizableCas"
        if self == Flaw.PARTIAL_TXN:
            return "PartialTxn"
        if self == Flaw.COUNTER_SURVIVES_ABORT:
            return "CounterSurvivesAbort"
        if self == Flaw.COUNTER_NOT_DURABLE:
            return "CounterNotDurable"
        if self == Flaw.CALLER_CLOCK_EXPIRY:
            return "CallerClockExpiry"
        if self == Flaw.INCLUSIVE_EXPIRY:
            return "InclusiveExpiry"
        if self == Flaw.FEED_PAST_PENDING:
            return "FeedPastPending"
        if self == Flaw.PREFIX_SCAN_OPEN_PAST_MAX:
            return "PrefixScanOpenPastMax"
        if self == Flaw.ACK_BEFORE_SYNC:
            return "AckBeforeSync"
        if self == Flaw.UNGROUPED:
            return "Ungrouped"
        if self == Flaw.DOUBLE_SYNC:
            return "DoubleSync"
        if self == Flaw.SCAN_IGNORES_LIMIT:
            return "ScanIgnoresLimit"
        if self == Flaw.SCAN_IGNORES_LOWER:
            return "ScanIgnoresLower"
        if self == Flaw.SCAN_RESUMES_AT_TOKEN:
            return "ScanResumesAtToken"
        if self == Flaw.SCAN_PAST_PREFIX:
            return "ScanPastPrefix"
        if self == Flaw.SCAN_IGNORES_UPPER:
            return "ScanIgnoresUpper"
        if self == Flaw.SCAN_INCLUDES_EXCLUDED_UPPER:
            return "ScanIncludesExcludedUpper"
        if self == Flaw.SCAN_REVERSES_FORWARD_PAGE:
            return "ScanReversesForwardPage"
        if self == Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN:
            return "ScanReverseResumesAtToken"
        if self == Flaw.SCAN_COUNTS_EXPIRED:
            return "ScanCountsExpired"
        if self == Flaw.SCAN_TOKEN_ON_LAST_PAGE:
            return "ScanTokenOnLastPage"
        if self == Flaw.SCAN_SKIPS_AHEAD:
            return "ScanSkipsAhead"
        if self == Flaw.SCAN_STALE_VALUES:
            return "ScanStaleValues"
        if self == Flaw.SCAN_READS_PER_ROW:
            return "ScanReadsPerRow"
        if self == Flaw.TRIM_KEEPS_NO_FLOOR:
            return "TrimKeepsNoFloor"
        if self == Flaw.TRIM_PAST_CURSOR:
            return "TrimPastCursor"
        return "TrimMiscounts"

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust variant name."""
        writer.write(self.name())


struct _Inner(Movable):
    """What the fake's lock guards."""

    var live: FakeData
    var durable: FakeData
    # The first revision of each transaction that has taken revisions and not
    # yet committed (see `Fake.prepare`), ascending.
    var pending: List[UInt64]
    var txns: UInt64
    var syncs: UInt64

    def __init__(out self, var durable: FakeData):
        """The state of a store reopened from `durable`: live is a copy of it,
        nothing is pending and the counts start again."""
        self.live = durable.copy()
        self.durable = durable^
        self.pending = List[UInt64]()
        self.txns = 0
        self.syncs = 0

    def horizon(self) -> UInt64:
        """The highest revision the feed may serve: below every revision that
        can still commit."""
        if len(self.pending) > 0:
            return self.pending[0] - 1
        return self.live.head


struct _InnerCell(Movable):
    """The lock and what it guards, shared by the handles of one fake."""

    var mutex: SpinMutex
    var inner: _Inner

    def __init__(out self, var durable: FakeData):
        self.mutex = SpinMutex()
        self.inner = _Inner(durable^)


struct _GateCell(Movable):
    """Counts the callers of a racing compare-and-set that have checked (the
    C1 flaw), and holds how long the fake's waits last."""

    var mutex: SpinMutex
    var arrived: Int
    # How many callers the gate waits for.
    var racers: Int
    # The most slices any wait of the fake lasts.
    var slices: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.arrived = 0
        self.racers = C1_RACERS
        self.slices = _WAIT_SLICES


struct _FirstPageCell(Movable):
    """The live range at the last forward scan of a whole prefix, for
    `Flaw.SCAN_SKIPS_AHEAD` and `Flaw.SCAN_STALE_VALUES`."""

    var mutex: SpinMutex
    var rows: List[Entry]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.rows = List[Entry]()


def _pause(mut napper: Condvar):
    """Sleeps one slice. Nothing signals `napper`, so the wait runs to its
    deadline."""
    _ = napper.wait_until(MonotonicClock(), MonotonicClock().now_ns() + _SLICE_NS)


def _races_on(txn: Txn) -> Bool:
    """Whether `txn` has a version precondition on `RACE_KEY`."""
    for i in range(len(txn.ops)):
        ref op = txn.ops[i]
        if op.has_cond() and op.cond.is_version() and op.key == String(RACE_KEY):
            return True
    return False


struct Deferred(Movable):
    """A transaction that has taken its revisions but not committed (see
    `Fake.prepare`)."""

    var txn: Txn
    var base: UInt64

    def __init__(out self, var txn: Txn, base: UInt64):
        """The transaction and the first revision it took."""
        self.txn = txn^
        self.base = base


struct Fake(Store, Movable):
    """The in-memory state store."""

    var _cell: ArcPointer[_InnerCell]
    var _clock: ManualClock
    var _flaw: Flaw
    # The clock reading at open, for `Flaw.CALLER_CLOCK_EXPIRY`.
    var _frozen: StoreTime
    var _gate: ArcPointer[_GateCell]
    var _first: ArcPointer[_FirstPageCell]

    def __init__(
        out self,
        var cell: ArcPointer[_InnerCell],
        var clock: ManualClock,
        flaw: Flaw,
        frozen: StoreTime,
        var gate: ArcPointer[_GateCell],
        var first: ArcPointer[_FirstPageCell],
    ):
        self._cell = cell^
        self._clock = clock^
        self._flaw = flaw
        self._frozen = frozen
        self._gate = gate^
        self._first = first^

    @staticmethod
    def with_flaw(clock: ManualClock, flaw: Flaw) -> Fake:
        """An empty store on a copy of `clock` (which shares its time) with
        `flaw`."""
        return Fake(
            ArcPointer[_InnerCell](_InnerCell(FakeData())),
            clock.copy(),
            flaw,
            StoreTime(clock.now_ns()),
            ArcPointer[_GateCell](_GateCell()),
            ArcPointer[_FirstPageCell](_FirstPageCell()),
        )

    def restart(var self) -> Fake:
        """A crash and reopen: what was synced survives, the rest is gone."""
        self._lock()
        var durable = self._cell[].inner.durable.copy()
        self._unlock()
        return Fake(
            ArcPointer[_InnerCell](_InnerCell(durable^)),
            self._clock.copy(),
            self._flaw,
            self._frozen,
            self._gate.copy(),
            self._first.copy(),
        )

    def wait_for(self, racers: Int, slices: Int):
        """Changes what the fake's waits last: the C1 gate waits for `racers`
        callers and every wait ends after `slices` slices of 1 ms, whichever
        comes first. The defaults are `C1_RACERS` and 5000. For a test that
        has fewer callers than the suite, or that must not wait for the bound
        of a wait nobody ends."""
        ref gate = self._gate[]
        gate.mutex.lock()
        gate.racers = racers
        gate.slices = slices
        gate.mutex.unlock()

    def prepare(self, var txn: Txn) -> Deferred:
        """Takes the revisions `txn` will write without committing it, as a
        second writer does in a store with concurrent transactions. The feed
        holds back every row from these revisions on until `finish` commits
        it."""
        self._lock()
        ref inner = self._cell[].inner
        var base = inner.live.alloc(txn.change_count())
        # Revisions are handed out in rising order, so `base` is the largest.
        inner.pending.append(base)
        self._unlock()
        return Deferred(txn^, base)

    def finish(self, var deferred: Deferred) -> Outcome:
        """Commits a prepared transaction: the commit, or the conflict of a
        precondition that no longer holds."""
        var now = self._clock_now()
        self._lock()
        ref inner = self._cell[].inner
        _ = inner.live.reap(now)
        for i in range(len(inner.pending)):
            if inner.pending[i] == deferred.base:
                _ = inner.pending.pop(i)
                break
        var outcome: Outcome
        var verdict = inner.live.check_all(deferred.txn, now)
        if verdict:
            outcome = Outcome.err(verdict.value().copy())
        else:
            outcome = inner.live.write(deferred.txn, now, deferred.base, False)
        if outcome.is_ok():
            inner.txns += 1
        self._unlock()
        if outcome.is_ok():
            self._sync()
        return outcome^

    def _lock(self):
        """Takes the fake's lock."""
        ref cell = self._cell[]
        cell.mutex.lock()

    def _unlock(self):
        """Lets the fake's lock go."""
        ref cell = self._cell[]
        cell.mutex.unlock()

    def _clock_now(self) -> StoreTime:
        """The reading expiry is judged by."""
        if self._flaw == Flaw.CALLER_CLOCK_EXPIRY:
            return self._frozen
        var ns = self._clock.now_ns()
        # One tick behind: a key is judged live at the reading that equals its
        # expiry.
        if self._flaw == Flaw.INCLUSIVE_EXPIRY and ns > 0:
            return StoreTime(ns - 1)
        return StoreTime(ns)

    def _sync(self):
        """Makes everything applied so far durable, for one sync's time."""
        if self._flaw == Flaw.ACK_BEFORE_SYNC:
            return
        self._lock()
        ref inner = self._cell[].inner
        var syncs = 2 if self._flaw == Flaw.DOUBLE_SYNC else 1
        for _ in range(syncs):
            self._clock.advance_ns(FAKE_SYNC_COST_NS)
            inner.syncs += 1
        var snapshot = inner.live.copy()
        if self._flaw == Flaw.COUNTER_NOT_DURABLE:
            snapshot.counter_names.clear()
            snapshot.counter_values.clear()
        inner.durable = snapshot^
        self._unlock()

    def _arrive(self):
        """The C1 gate: counts this caller in, then waits until the racers
        (`C1_RACERS` unless `wait_for` changed it) have, or the slices run
        out."""
        ref gate = self._gate[]
        gate.mutex.lock()
        gate.arrived += 1
        var racers = gate.racers
        var slices = gate.slices
        gate.mutex.unlock()
        var napper = Condvar()
        for _ in range(slices):
            gate.mutex.lock()
            var here = gate.arrived
            gate.mutex.unlock()
            if here >= racers:
                return
            _pause(napper)

    def _apply_one(self, txn: Txn) -> Outcome:
        """Applies one transaction under the flaw; no sync."""
        var now = self._clock_now()
        var racing = self._flaw == Flaw.NON_LINEARIZABLE_CAS and _races_on(txn)
        self._lock()
        ref inner = self._cell[].inner
        _ = inner.live.reap(now)
        if racing:
            # Check, let go, wait for the other racers, write without
            # checking again.
            var verdict = inner.live.check_all(txn, now)
            self._unlock()
            self._arrive()
            self._lock()
            if verdict:
                self._unlock()
                return Outcome.err(verdict.value().copy())
        elif self._flaw != Flaw.PARTIAL_TXN:
            var verdict = inner.live.check_all(txn, now)
            if verdict:
                if self._flaw == Flaw.COUNTER_SURVIVES_ABORT:
                    inner.live.bump_counters(txn)
                self._unlock()
                return Outcome.err(verdict.value().copy())
        var base = inner.live.alloc(txn.change_count())
        var outcome = inner.live.write(
            txn, now, base, self._flaw == Flaw.PARTIAL_TXN
        )
        if outcome.is_ok():
            inner.txns += 1
        self._unlock()
        return outcome^

    def _flawed(self, scan: ScanRange, forward: Bool) -> ScanRange:
        """`scan` with the bound defects of the scan flaws applied."""
        var out = scan.copy()
        if self._flaw == Flaw.SCAN_IGNORES_LOWER:
            out.lower = Bound.unbounded()
        elif self._flaw == Flaw.SCAN_RESUMES_AT_TOKEN:
            out.lower = included(scan.lower)
        elif self._flaw == Flaw.SCAN_IGNORES_UPPER and forward:
            out.upper = Bound.unbounded()
        elif self._flaw == Flaw.SCAN_INCLUDES_EXCLUDED_UPPER and forward:
            out.upper = included(scan.upper)
        elif self._flaw == Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN and not forward:
            out.upper = included(scan.upper)
        return out^

    def _wait_commit(self, seen: UInt64):
        """Waits until the commit count is no longer `seen`, or the slices run
        out."""
        ref gate = self._gate[]
        gate.mutex.lock()
        var slices = gate.slices
        gate.mutex.unlock()
        var napper = Condvar()
        for _ in range(slices):
            self._lock()
            var now_count = self._cell[].inner.txns
            self._unlock()
            if now_count != seen:
                return
            _pause(napper)

    def _reread_each(self, rows: List[Entry], now: StoreTime) -> List[Entry]:
        """`Flaw.SCAN_READS_PER_ROW`: each of `rows` read again by key under
        its own lock acquisition, after waiting for a commit since the
        previous row was read."""
        var out = List[Entry]()
        var seen = Optional[UInt64]()
        for i in range(len(rows)):
            if seen:
                self._wait_commit(seen.value())
            self._lock()
            ref inner = self._cell[].inner
            var found = rows[i].row.copy()
            var at = inner.live.live_index(rows[i].key, now)
            if at >= 0:
                found = inner.live.rows[at].versioned()
            seen = Optional[UInt64](inner.txns)
            self._unlock()
            out.append(Entry(rows[i].key.copy(), found^))
        return out^

    # ------------------------------------------------------------------ Store

    def apply_batch(self, var batch: List[Txn]) raises StoreError -> List[Outcome]:
        """Applies each transaction in order; one sync for the batch when any
        committed (one per commit with `Flaw.UNGROUPED`)."""
        var results = List[Outcome]()
        var any_ok = False
        for i in range(len(batch)):
            var result = self._apply_one(batch[i])
            if result.is_ok():
                any_ok = True
                if self._flaw == Flaw.UNGROUPED:
                    self._sync()
            results.append(result^)
        if self._flaw != Flaw.UNGROUPED and any_ok:
            self._sync()
        return results^

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """The live row of `key`."""
        var now = self._clock_now()
        self._lock()
        var found = self._cell[].inner.live.live_row(key, now)
        self._unlock()
        return found^

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The live rows of `keys`, each once, in key order."""
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """The live rows whose key starts with `prefix`, in key order."""
        var now = self._clock_now()
        self._lock()
        var open_ended = (
            self._flaw == Flaw.PREFIX_SCAN_OPEN_PAST_MAX
            and ends_with_char_max(prefix)
        )
        var rows = self._cell[].inner.live.prefix_rows(prefix, open_ended, now)
        self._unlock()
        return rows^

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """One page of the live rows of `scan`'s range, with the bound,
        limit, expiry and cursor defects of the scan flaws applied."""
        var now = self._clock_now()
        var reverse = scan.direction.is_reverse()
        var forward = not reverse
        # The forward page of the reverse flaw is the reverse request run
        # forward.
        var walk_reverse = reverse and self._flaw != Flaw.SCAN_REVERSES_FORWARD_PAGE
        var flawed = self._flawed(scan, forward)
        if self._flaw == Flaw.SCAN_PAST_PREFIX:
            # Clipped below by the prefix, never above.
            if flawed.lower.is_unbounded():
                flawed.lower = Bound.included(flawed.prefix)
            flawed.prefix = String("")
        var maybe_span = span_of(flawed)
        if not maybe_span:
            return ScanPage(List[Entry](), Optional[ResumeToken]())
        var span = maybe_span.value().copy()
        var limit = flawed.limit if flawed.limit > 0 else 1
        var take = _NO_LIMIT if self._flaw == Flaw.SCAN_IGNORES_LIMIT else limit + 1
        self._lock()
        ref data = self._cell[].inner.live
        var bounds = span_positions(data, span)
        var rows = walk(
            data,
            bounds[0],
            bounds[1],
            walk_reverse,
            take,
            self._flaw == Flaw.SCAN_COUNTS_EXPIRED,
            now,
        )
        if reverse and not walk_reverse:
            rows = reversed_entries(rows)
        if self._flaw == Flaw.SCAN_READS_PER_ROW and flawed.prefix == String(
            C8_SNAPSHOT_PREFIX
        ):
            self._unlock()
            return page_of(self._reread_each(rows, now), flawed.limit)
        # The cursor flaws hold a snapshot per forward scan of a whole prefix
        # and serve its resumed pages (an excluded lower bound) from it.
        var whole = forward and flawed.upper.is_unbounded()
        if whole and (
            self._flaw == Flaw.SCAN_SKIPS_AHEAD
            or self._flaw == Flaw.SCAN_STALE_VALUES
        ):
            ref first = self._first[]
            first.mutex.lock()
            if flawed.lower.is_unbounded():
                first.rows = walk(
                    data, bounds[0], bounds[1], False, _NO_LIMIT, False, now
                )
            elif flawed.lower.is_excluded():
                if self._flaw == Flaw.SCAN_SKIPS_AHEAD:
                    var kept = List[Entry]()
                    for i in range(len(rows)):
                        var at = entry_lower_bound(first.rows, rows[i].key)
                        if at < len(first.rows) and first.rows[at].key == rows[i].key:
                            kept.append(rows[i].copy())
                    rows = kept^
                else:
                    for i in range(len(rows)):
                        var at = entry_lower_bound(first.rows, rows[i].key)
                        if at < len(first.rows) and first.rows[at].key == rows[i].key:
                            rows[i].row = first.rows[at].row.copy()
            first.mutex.unlock()
        self._unlock()
        if self._flaw == Flaw.SCAN_IGNORES_LIMIT:
            return ScanPage(rows^, Optional[ResumeToken]())
        var page = page_of(rows^, flawed.limit)
        if self._flaw == Flaw.SCAN_TOKEN_ON_LAST_PAGE:
            if not page.resume and len(page.rows) > 0:
                var last = page.rows[len(page.rows) - 1].key.copy()
                page.resume = Optional[ResumeToken](ResumeToken.after(last))
        return page^

    def changes(self, after: Revision, limit: Int) raises StoreError -> Changes:
        """The feed rows after `after`, at most `limit`, up to the first
        revision that can still commit; a read below the trim floor is the
        stale-cursor error."""
        self._lock()
        ref inner = self._cell[].inner
        # Rows from the first revision that can still commit on are not yet
        # the poller's.
        var horizon = inner.live.head
        if self._flaw != Flaw.FEED_PAST_PENDING:
            horizon = inner.horizon()
        if inner.live.trimmed > after.n and self._flaw != Flaw.TRIM_KEEPS_NO_FLOOR:
            var floor = inner.live.trimmed
            self._unlock()
            raise StoreError.stale_cursor(after, Revision(floor))
        var rows = List[Change]()
        for i in range(len(inner.live.feed)):
            if len(rows) >= limit:
                break
            ref change = inner.live.feed[i]
            if change.revision.n > after.n and change.revision.n <= horizon:
                rows.append(change.copy())
        var cursor: Revision
        if len(rows) >= limit:
            cursor = after
            if len(rows) > 0:
                cursor = rows[len(rows) - 1].revision
        else:
            cursor = Revision(max(horizon, after.n))
        self._unlock()
        return Changes(rows^, cursor)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Deletes the feed rows through `before`, never past a revision that
        can still commit; how many rows went."""
        self._lock()
        ref inner = self._cell[].inner
        var bound = min(before.n, inner.horizon())
        var floor = inner.live.trimmed
        var removed = inner.live.trim(bound)
        if self._flaw == Flaw.TRIM_PAST_CURSOR and bound < UInt64.MAX:
            # The row past the bound goes too, uncounted and with the floor
            # left behind.
            inner.live.feed_remove(bound + 1)
        var changed = removed > 0 or inner.live.trimmed != floor
        self._unlock()
        if changed:
            self._sync()
        if self._flaw == Flaw.TRIM_MISCOUNTS:
            return removed + 1
        return removed

    def reap_expired(self) raises StoreError -> Int:
        """Removes the expired keys, one feed row each; how many."""
        var now = self._clock_now()
        self._lock()
        var reaped = self._cell[].inner.live.reap(now)
        self._unlock()
        if reaped > 0:
            self._sync()
        return reaped

    def commit_stats(self) -> CommitStats:
        """The transactions committed and the syncs paid since open or
        restart."""
        self._lock()
        var stats = CommitStats(self._cell[].inner.txns, self._cell[].inner.syncs)
        self._unlock()
        return stats

    def now(self) raises StoreError -> StoreTime:
        """The store clock's reading (no flaw changes it)."""
        return StoreTime(self._clock.now_ns())

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction."""
        return provided_txn(self, txn^)

    def txn_stamped[B: TxnBuilder](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """Builds a transaction from the store clock's reading and applies
        it."""
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        """The highest revision handed out."""
        self._lock()
        var head = self._cell[].inner.live.head
        self._unlock()
        return Optional[Revision](Revision(head))

    def claim_decide[D: ClaimDecider](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        """Decided and written under the one lock, so no other writer runs
        between: held when a key of `claim` has no live row, declined when the
        decision is None, else the decided transaction's commit or
        conflict."""
        var now = self._clock_now()
        self._lock()
        ref inner = self._cell[].inner
        _ = inner.live.reap(now)
        for i in range(len(claim)):
            if inner.live.live_index(claim[i], now) < 0:
                self._unlock()
                return Claim.held()
        var seen = FakeSeen(inner.live.rows_only(), now)
        var decided = decide.decide(seen)
        if not decided:
            self._unlock()
            return Claim.declined()
        var outcome = inner.live.commit_checked(decided.value(), now)
        if outcome.is_err():
            self._unlock()
            return Claim.conflict(outcome.conflict())
        inner.txns += 1
        self._unlock()
        self._sync()
        return Claim.committed(outcome.commit())

    def notify(self, notices: List[Notice]):
        """Does nothing: the fake has no listeners."""
        pass
