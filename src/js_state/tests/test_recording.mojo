# =============================================================================
# test_recording.mojo: `RecordingStore` forwards everything and remembers each
# write, read, reap and notice it was asked for.
#
# The ported tests of crates/js-state/tests/recording.rs, under their Rust
# names, and one test of the Mojo-only `copy`. Differences from the
# Rust code: the store underneath is an `ArcPointer[S]` of its own type (`Fake`,
# or `_Refusing` below), a recording store wrapped in another is
# `RecordingStore[RecordingStore[Fake]]`, a decision and a stamped build are
# structs that implement `ClaimDecider` and `TxnBuilder` (a Mojo closure cannot
# be passed as a trait), and the keys written are a sorted `List[String]`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true, assert_false

from clock import ManualClock

from js_state import (
    Claim,
    ClaimDecider,
    CommitStats,
    Cond,
    Entry,
    Fake,
    Flaw,
    Notice,
    Outcome,
    Read,
    RecordingStore,
    Revision,
    ScanPage,
    ScanRange,
    Store,
    StoreError,
    StoreTime,
    Changes,
    Txn,
    TxnBuilder,
    TxnRead,
    Versioned,
    Write,
    WriteKind,
)
from js_state.store import provided_claim_decide, provided_get_many
from js_state.store import provided_txn, provided_txn_stamped


def _fake() -> ArcPointer[Fake]:
    return ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))


def _refused() -> StoreError:
    return StoreError.failed("refused")


struct _Refusing(Store, Movable):
    """A store that fails every call with `_refused()`."""

    def __init__(out self):
        pass

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        raise _refused()

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        raise _refused()

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        raise _refused()

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        raise _refused()

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        raise _refused()

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        raise _refused()

    def reap_expired(self) raises StoreError -> Int:
        raise _refused()

    def commit_stats(self) -> CommitStats:
        return CommitStats(0, 0)

    def now(self) raises StoreError -> StoreTime:
        return StoreTime.ZERO

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        return None

    def claim_decide[
        D: ClaimDecider
    ](
        self, claim: List[String], mut decide: D
    ) raises StoreError -> Claim:
        return provided_claim_decide(self, claim, decide)

    def notify(self, notices: List[Notice]):
        pass


# A decision that always answers one fixed transaction, or none.
struct _Fixed(ClaimDecider, Movable):
    var txn: Optional[Txn]

    def __init__(out self, var txn: Optional[Txn]):
        self.txn = txn^

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        return self.txn.copy()


# A stamped build of one put of "t" that only lands while "t" is absent (or
# none, when `declines`); it keeps the readings it was given.
struct _StampedPut(TxnBuilder, Movable):
    var value: String
    var declines: Bool
    var stamps: List[StoreTime]

    def __init__(out self, value: String, declines: Bool):
        self.value = value
        self.declines = declines
        self.stamps = List[StoreTime]()

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        self.stamps.append(now)
        if self.declines:
            return None
        return Optional[Txn](Txn().put("t", self.value, Cond.absent()))


def _w(key: String, kind: WriteKind, committed: Bool) -> Write:
    return Write(key.copy(), kind, committed)


def _put(store: RecordingStore[Fake], key: String, value: String) raises:
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put of " + key + " commits")


def test_every_kind_of_write_is_recorded_in_order_and_a_check_is_not() raises:
    """Puts (with and without a time to live), deletes and counters are
    recorded in order with their kind; a check is a precondition, not a write,
    and is not. Catches a recorder that misses a kind of write or misreports
    it."""
    var recording = RecordingStore(_fake())
    var outcome = recording.txn(
        Txn()
        .put("a", "1", Cond.any())
        .put_ttl("b", "2", 5_000_000_000, Cond.any())
        .check("watched", Cond.any())
        .delete("a", Cond.any())
        .next("n")
    )
    assert_true(outcome.is_ok(), "the transaction commits")
    var want = List[Write]()
    want.append(_w("a", WriteKind.PUT, True))
    want.append(_w("b", WriteKind.PUT, True))
    want.append(_w("a", WriteKind.DELETE, True))
    want.append(_w("n", WriteKind.NEXT, True))
    assert_true(recording.writes() == want, "the writes, in order")
    var keys = recording.keys()
    assert_equal(len(keys), 3, "a key written twice is listed once")
    assert_equal(keys[0], "a")
    assert_equal(keys[1], "b")
    assert_equal(keys[2], "n")


def test_a_refused_write_is_recorded_as_not_committed() raises:
    """A write whose precondition fails is recorded as not committed (the keys
    a component tried to write are what a test needs), and in a batch each
    transaction has its own outcome. Catches a recorder that forgets what was
    refused."""
    var recording = RecordingStore(_fake())
    var batch = List[Txn]()
    batch.append(Txn().put("k", "v", Cond.absent()))
    batch.append(Txn().put("k", "w", Cond.absent()))
    batch.append(Txn().put("z", "x", Cond.any()))
    var results = recording.apply_batch(batch^)
    assert_true(
        results[0].is_ok() and results[1].is_err() and results[2].is_ok(),
        "the second put is the one refused",
    )
    var want = List[Write]()
    want.append(_w("k", WriteKind.PUT, True))
    want.append(_w("k", WriteKind.PUT, False))
    want.append(_w("z", WriteKind.PUT, True))
    assert_true(recording.writes() == want, "each write with its own outcome")


def test_a_write_the_store_fails_is_recorded_and_the_error_passes_through() raises:
    """A store that fails the whole call still has the write recorded, as not
    committed, and the error reaches the caller unchanged. Catches a recorder
    that drops the write of a failed call, or one that replaces the error."""
    var recording = RecordingStore(ArcPointer[_Refusing](_Refusing()))
    var raised = Optional[StoreError]()
    try:
        _ = recording.txn(Txn().put("mine", "v", Cond.any()))
    except e:
        raised = Optional[StoreError](e^)
    assert_true(Bool(raised), "the call fails")
    assert_true(raised.value() == _refused(), "the store's own error")
    var want = List[Write]()
    want.append(_w("mine", WriteKind.PUT, False))
    assert_true(recording.writes() == want, "the write is recorded")


def test_reaps_are_counted_and_clear_forgets_everything() raises:
    """A reap is counted, and `clear` resets the writes and the reaps to none.
    Catches a reap that is not counted, and a clear that keeps either."""
    var recording = RecordingStore(_fake())
    _put(recording, "k", "v")
    assert_equal(recording.reap_expired(), 0)
    assert_equal(recording.reaps(), 1)
    recording.clear()
    assert_equal(recording.reaps(), 0)
    assert_equal(len(recording.writes()), 0)


def test_everything_else_is_forwarded_and_not_recorded() raises:
    """Reads, the feed, the clock and the counters answer as the store
    underneath does; the feed, the stats and a trim are not recorded as
    anything, and a trim is not a write. Catches a forward that answers
    differently from the store underneath, and a trim or feed read that is
    recorded."""
    var inner = _fake()
    var recording = RecordingStore(inner.copy())
    var two = Txn().put("p/a", "1", Cond.any()).put("p/b", "2", Cond.any())
    assert_true(recording.txn(two^).is_ok(), "the puts commit")
    recording.clear()
    var seen = recording.get("p/a")
    var direct = inner[].get("p/a")
    assert_true(Bool(seen) and Bool(direct), "the row is there")
    assert_true(seen.value() == direct.value(), "the same row")
    assert_equal(len(recording.scan_prefix("p/")), 2)
    assert_equal(len(recording.scan_range(ScanRange.new("p/", 1)).rows), 1)
    assert_equal(len(recording.changes(Revision.ZERO, 10).rows), 2)
    assert_true(
        recording.commit_stats() == inner[].commit_stats(), "the same stats"
    )
    assert_true(recording.now() == inner[].now(), "the same clock")
    # A trim is forwarded, deletes through the store underneath, and is not a
    # write.
    assert_equal(recording.trim_feed(Revision(1)), UInt64(1))
    var stale = Optional[StoreError]()
    try:
        _ = inner[].changes(Revision.ZERO, 10)
    except e:
        stale = Optional[StoreError](e^)
    assert_true(Bool(stale), "the feed is trimmed through the inner store")
    assert_true(
        stale.value() == StoreError.stale_cursor(Revision.ZERO, Revision(1)),
        "a read below the floor",
    )
    assert_equal(len(recording.writes()), 0)
    assert_equal(len(recording.reads()), 4, "get, scan, range scan and now")


def test_a_decided_transaction_is_recorded_as_it_committed_or_conflicted() raises:
    """A decision committed through the recording store is recorded as a
    committed write of each key it writes, one that conflicts as a write that
    did not commit, and one that declines is not recorded; the head is the
    inner store's. Catches a claim that bypasses the record."""
    var recording = RecordingStore(_fake())
    _put(recording, "q", "queued")
    var claim = List[String]()
    claim.append("q")
    var place_one = _Fixed(Optional[Txn](Txn().put("p", "1", Cond.absent())))
    var placed = recording.claim_decide(claim, place_one)
    assert_true(placed.is_committed(), String(placed))
    var place_two = _Fixed(Optional[Txn](Txn().put("p", "2", Cond.absent())))
    var conflicted = recording.claim_decide(claim, place_two)
    assert_true(conflicted.is_conflict(), String(conflicted))
    var decline = _Fixed(None)
    var declined = recording.claim_decide(claim, decline)
    assert_true(declined == Claim.declined(), String(declined))
    var want = List[Write]()
    want.append(_w("q", WriteKind.PUT, True))
    want.append(_w("p", WriteKind.PUT, True))
    want.append(_w("p", WriteKind.PUT, False))
    assert_true(recording.writes() == want, "committed, conflicted, declined")
    assert_true(Bool(recording.head()), "the head is the inner store's")


def test_every_read_is_recorded_in_order_with_its_key_or_prefix() raises:
    """Every get, batched get, prefix scan, range scan and clock read is
    recorded in the order it was asked for, with its key or prefix; the feed,
    the head, the counters and a write are not reads; and `clear` forgets the
    reads too. Catches a recorder that misses a kind of read (a test that
    counts a component's round trips would then count too few) and one that
    records a read as another kind."""
    var recording = RecordingStore(_fake())
    _put(recording, "r/a", "1")
    assert_equal(len(recording.reads()), 0, "a write is not a read")
    _ = recording.get("r/a")
    _ = recording.get("r/none")
    var asked = List[String]()
    asked.append("r/a")
    asked.append("r/none")
    var many = recording.get_many(asked)
    assert_equal(len(many), 1, "only r/a exists")
    _ = recording.scan_prefix("r/")
    _ = recording.scan_range(ScanRange.new("s/", 1))
    _ = recording.now()
    _ = recording.changes(Revision.ZERO, 10)
    _ = recording.head()
    _ = recording.commit_stats()
    var want = List[Read]()
    want.append(Read.get("r/a"))
    want.append(Read.get("r/none"))
    want.append(Read.get_many(asked))
    want.append(Read.scan_prefix("r/"))
    want.append(Read.scan_range("s/"))
    want.append(Read.now())
    assert_true(recording.reads() == want, "the reads, in order")
    recording.clear()
    assert_equal(len(recording.reads()), 0)


def test_a_stamped_transaction_is_recorded_as_it_committed_and_its_clock_is_not_a_read() raises:
    """A stamped transaction is recorded as a write of each key it puts,
    committed or not as it was, one whose build declines is not recorded, and
    its clock reading is the store's own, read inside the call and not
    recorded as a read. Catches a stamped commit that bypasses the record, and
    a recorder that counts its clock as a read of the caller's."""
    var recording = RecordingStore(_fake())
    var first = _StampedPut("1", False)
    var landed = recording.txn_stamped(first)
    assert_true(Bool(landed) and landed.value().is_ok(), "the first lands")
    var second = _StampedPut("2", False)
    var refused = recording.txn_stamped(second)
    assert_true(Bool(refused) and refused.value().is_err(), "t exists now")
    var declining = _StampedPut("3", True)
    var declined = recording.txn_stamped(declining)
    assert_false(Bool(declined), "a declined build commits nothing")
    # The fake's clock starts at zero; its commit moves it on.
    assert_equal(len(first.stamps), 1)
    assert_true(first.stamps[0] == StoreTime.ZERO, "the store's own reading")
    assert_equal(len(second.stamps), 1)
    assert_equal(len(declining.stamps), 1)
    var want = List[Write]()
    want.append(_w("t", WriteKind.PUT, True))
    want.append(_w("t", WriteKind.PUT, False))
    assert_true(recording.writes() == want, "committed, then conflicted")
    assert_equal(len(recording.reads()), 0, "the clock reading is not a read")


def test_notices_are_recorded_in_order_and_passed_on() raises:
    """Notices are recorded in the order sent and passed on to the store
    underneath, and a clear forgets them with the rest. Catches a recorder
    that keeps the notices from the store it wraps (they would never reach a
    listener), and a clear that keeps them."""
    var inner = ArcPointer[RecordingStore[Fake]](RecordingStore(_fake()))
    var recording = RecordingStore(inner.copy())
    var first = List[Notice]()
    first.append(Notice("queue", ""))
    var second = List[Notice]()
    second.append(Notice("host", "a"))
    second.append(Notice("host", "b"))
    recording.notify(first)
    recording.notify(second)
    var all = List[Notice]()
    all.append(Notice("queue", ""))
    all.append(Notice("host", "a"))
    all.append(Notice("host", "b"))
    assert_true(recording.notices() == all, "the outer log, in order")
    assert_true(inner[].notices() == all, "the inner store heard them")
    recording.clear()
    assert_equal(len(recording.notices()), 0)
    assert_equal(len(recording.writes()), 0)
    assert_equal(len(inner[].notices()), 3, "clear forgets only its own log")


def test_a_copy_records_into_the_same_log() raises:
    """A copy of a recording store is another handle on the same log and the
    same store underneath, as a shared `Arc<RecordingStore>` is in Rust, and a
    clear through either empties both. Catches a copy that starts a log of its
    own, so a component handed the copy would be invisible to the test."""
    var recording = RecordingStore(_fake())
    var other = recording.copy()
    _put(other, "k", "v")
    _ = other.get("k")
    var told = List[Notice]()
    told.append(Notice("c", "p"))
    other.notify(told)
    assert_equal(len(recording.writes()), 1, "the write is in the shared log")
    assert_equal(len(recording.reads()), 1, "the read is in the shared log")
    assert_equal(len(recording.notices()), 1, "the notice is in the shared log")
    assert_true(
        Bool(recording.get("k")), "the copy wrote to the same inner store"
    )
    recording.clear()
    assert_equal(len(other.writes()), 0, "a clear through one empties both")
    assert_equal(len(other.reads()), 0)


def main() raises:
    test_every_kind_of_write_is_recorded_in_order_and_a_check_is_not()
    test_a_refused_write_is_recorded_as_not_committed()
    test_a_write_the_store_fails_is_recorded_and_the_error_passes_through()
    test_reaps_are_counted_and_clear_forgets_everything()
    test_everything_else_is_forwarded_and_not_recorded()
    test_a_decided_transaction_is_recorded_as_it_committed_or_conflicted()
    test_every_read_is_recorded_in_order_with_its_key_or_prefix()
    test_a_stamped_transaction_is_recorded_as_it_committed_and_its_clock_is_not_a_read()
    test_notices_are_recorded_in_order_and_passed_on()
    test_a_copy_records_into_the_same_log()
    print("test_recording: PASS")
