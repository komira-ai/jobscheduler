# =============================================================================
# test_shared.mojo: the shared-writers marker `share` leaves in the generation
# row, on the in-memory store, including a store that changes the row between
# the read and the write and one that fails.
#
# The ported tests of crates/js-state/tests/shared.rs
# (`the_shared_marker_is_not_eight_bytes`,
# `sharing_an_empty_store_writes_the_marker_and_sharing_it_again_writes_nothing`,
# `sharing_a_store_with_a_junk_generation_row_is_refused_and_leaves_the_row`,
# `sharing_a_store_that_holds_a_generation_replaces_it_with_the_marker`,
# `a_row_written_between_the_read_and_the_write_is_read_again`,
# `a_row_that_changes_under_every_try_is_given_up_on`,
# `a_store_that_fails_is_reported_and_left_unmarked`). Differences from the Rust
# code: the SQLite test of the same file (`a_second_open_of_a_held_state_file_
# is_locked_until_the_first_store_is_dropped`) is in the SQLite package's tests;
# the `Meddled` wrapper is a struct that holds a `Fake` and does the meddling in
# `get` itself, so the "rival" is the wrapped store: one meddle writes the
# generation when the row is absent (once, since the row is there at the next
# read), the other writes a new value at every read (the row's version plus
# one); `shared_writers()` is the marker's bytes; the refusals compare the full
# message by equality.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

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
    Versioned,
)
from js_state.shared import GENERATION, SHARED_WRITERS_TEXT, share, shared_writers
from js_state.store import (
    provided_claim_decide,
    provided_get_many,
    provided_txn,
    provided_txn_stamped,
)

# What a `_Meddled` store fails.
comptime _FAIL_NOTHING = 0
comptime _FAIL_READS = 1
comptime _FAIL_WRITES = 2

# What a `_Meddled` store does after it reads the generation row.
comptime _MEDDLE_NEVER = 0
comptime _MEDDLE_ONCE = 1
comptime _MEDDLE_EVERY_TIME = 2


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _be8(n: UInt64) -> List[UInt8]:
    """The eight bytes, big-endian, an older build wrote a generation as."""
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((n >> UInt64(8 * (7 - i))) & UInt64(0xFF)))
    return out^


# A store that does something after every read of the generation row, where
# another process can write between the read and the write that follows it, and
# that fails the reads or the writes it is told to. Every other call is the
# wrapped fake's.
struct _Meddled(Store, Movable):
    var inner: Fake
    var fail: Int
    var meddle: Int

    def __init__(out self, var inner: Fake, fail: Int, meddle: Int):
        self.inner = inner^
        self.fail = fail
        self.meddle = meddle

    def _meddle_after(self, row: Optional[Versioned]) raises StoreError:
        """What another process writes after a read that found `row`."""
        if self.meddle == _MEDDLE_NEVER:
            return
        var n = UInt64(1)
        if row:
            if self.meddle == _MEDDLE_ONCE:
                return
            n = row.value().version.n + UInt64(1)
        _ = self.inner.txn(Txn().put(GENERATION, _be8(n), Cond.any()))

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        if self.fail == _FAIL_WRITES:
            raise StoreError.failed("writes fail")
        return self.inner.apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        if self.fail == _FAIL_READS:
            raise StoreError.failed("reads fail")
        var row = self.inner.get(key)
        if key == GENERATION:
            self._meddle_after(row)
        return row^

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        return self.inner.scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        return self.inner.scan_range(scan)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        return self.inner.changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        return self.inner.trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        return self.inner.reap_expired()

    def commit_stats(self) -> CommitStats:
        return self.inner.commit_stats()

    def now(self) raises StoreError -> StoreTime:
        return self.inner.now()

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
    ](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        return provided_claim_decide(self, claim, decide)

    def notify(self, notices: List[Notice]):
        pass


def _fake() -> Fake:
    return Fake.with_flaw(ManualClock(), Flaw.NONE)


def _meddled(fail: Int, meddle: Int) -> _Meddled:
    return _Meddled(_fake(), fail, meddle)


def _refusal[S: Store](store: S) -> Optional[StoreError]:
    """The error `share` raises on `store`, or none when it succeeds."""
    try:
        share(store)
    except e:
        return Optional[StoreError](e.copy())
    return None


def _put_generation(store: Fake, value: List[UInt8]) raises:
    var outcome = store.txn(Txn().put(GENERATION, value.copy(), Cond.any()))
    assert_true(outcome.is_ok(), "the generation row is written")


def test_the_shared_marker_is_not_eight_bytes() raises:
    """The marker is the bytes `shared-writers`, which are not the eight bytes
    of a generation. Catches a marker an older build reads as a generation and
    so is not refused by."""
    assert_equal(String(SHARED_WRITERS_TEXT), String("shared-writers"), "text")
    assert_true(
        shared_writers() == _bytes("shared-writers"), "the marker's bytes"
    )
    assert_true(len(shared_writers()) != 8, "not the length of a generation")


def test_sharing_an_empty_store_writes_the_marker_and_sharing_it_again_writes_nothing() raises:
    """Sharing a store with no generation row writes the marker, and sharing a
    store that holds the marker writes nothing (the row keeps its version).
    Catches a second share that rewrites the row."""
    var store = _fake()
    share(store)
    var row = store.get(GENERATION)
    assert_true(Bool(row), "a row")
    assert_true(row.value().value == shared_writers(), "the marker")
    share(store)
    var again = store.get(GENERATION)
    assert_true(Bool(again), "still a row")
    assert_true(again.value() == row.value(), "it wrote")


def test_sharing_a_store_with_a_junk_generation_row_is_refused_and_leaves_the_row() raises:
    """A generation row that holds neither the marker nor eight bytes is
    refused with an error that says so, and the row is left as it was. Catches
    a share that overwrites a row it does not understand."""
    var store = _fake()
    _put_generation(store, _bytes("junk"))
    var before = store.get(GENERATION)
    var refused = _refusal(store)
    assert_true(Bool(refused), "refused")
    assert_equal(
        String(refused.value()),
        String(
            "state store failure: the generation row is neither a generation"
            " nor the shared marker"
        ),
        "the refusal",
    )
    var after = store.get(GENERATION)
    assert_true(after.value() == before.value(), "it wrote")


def test_sharing_a_store_that_holds_a_generation_replaces_it_with_the_marker() raises:
    """A generation row of eight bytes is replaced by the marker in a write
    that moves the row's version. Catches a share that leaves a generation in
    place, where a build that takes generations would still start."""
    var store = _fake()
    _put_generation(store, _be8(7))
    var before = store.get(GENERATION).value().copy()
    share(store)
    var row = store.get(GENERATION).value().copy()
    assert_true(row.value == shared_writers(), "the marker")
    assert_true(
        row.version != before.version, "the generation was not replaced"
    )


def test_a_row_written_between_the_read_and_the_write_is_read_again() raises:
    """A generation written between the read and the write makes the first try
    fail; the second reads it and replaces it with the marker, and the call
    succeeds. Catches a share that gives up on the first lost race."""
    var racing = _meddled(_FAIL_NOTHING, _MEDDLE_ONCE)
    share(racing)
    var row = racing.inner.get(GENERATION)
    assert_true(Bool(row), "a row")
    assert_true(row.value().value == shared_writers(), "the marker")


def test_a_row_that_changes_under_every_try_is_given_up_on() raises:
    """A row that changes after every read is given up on after the tries with
    an error that says so, and the marker is not left over a row never read.
    Catches a share that loops for ever or writes blind."""
    var racing = _meddled(_FAIL_NOTHING, _MEDDLE_EVERY_TIME)
    var refused = _refusal(racing)
    assert_true(Bool(refused), "given up")
    assert_equal(
        String(refused.value()),
        String(
            "state store failure: the generation row kept changing while it"
            " was set to the shared marker"
        ),
        "the refusal",
    )
    var row = racing.inner.get(GENERATION)
    assert_true(Bool(row), "a row")
    assert_true(row.value().value != shared_writers(), "no marker")
    assert_equal(len(row.value().value), 8, "still a generation")


def test_a_store_that_fails_reads_is_reported_and_left_unmarked() raises:
    """A store whose reads fail makes `share` raise that failure, and nothing
    is marked. Catches a share that swallows a failed read."""
    var broken = _meddled(_FAIL_READS, _MEDDLE_NEVER)
    var refused = _refusal(broken)
    assert_true(Bool(refused), "reported")
    assert_equal(
        String(refused.value()), String("state store failure: reads fail"), "text"
    )
    assert_false(Bool(broken.inner.get(GENERATION)), "nothing is marked")


def test_a_store_that_fails_writes_is_reported_and_left_unmarked() raises:
    """A store whose writes fail makes `share` raise that failure, and nothing
    is marked. Catches a share that swallows a failed write."""
    var broken = _meddled(_FAIL_WRITES, _MEDDLE_NEVER)
    var refused = _refusal(broken)
    assert_true(Bool(refused), "reported")
    assert_equal(
        String(refused.value()),
        String("state store failure: writes fail"),
        "text",
    )
    assert_false(Bool(broken.inner.get(GENERATION)), "nothing is marked")


def main() raises:
    test_the_shared_marker_is_not_eight_bytes()
    test_sharing_an_empty_store_writes_the_marker_and_sharing_it_again_writes_nothing()
    test_sharing_a_store_with_a_junk_generation_row_is_refused_and_leaves_the_row()
    test_sharing_a_store_that_holds_a_generation_replaces_it_with_the_marker()
    test_a_row_written_between_the_read_and_the_write_is_read_again()
    test_a_row_that_changes_under_every_try_is_given_up_on()
    test_a_store_that_fails_reads_is_reported_and_left_unmarked()
    test_a_store_that_fails_writes_is_reported_and_left_unmarked()
    print("test_shared: PASS")
