# =============================================================================
# test_fake_races.mojo: the flaws of the in-memory store that need a second
# thread to show, and the per-row wait of `Flaw.SCAN_READS_PER_ROW` with no
# second thread to end it.
#
# The conformance suite runs the same races with eight racers (clause C1) and
# a racer that rewrites rows while a reader pages (clause C8); these tests use
# two threads, which `Fake.wait_for` tells the C1 gate to wait for, and end
# every wait by an event of the other thread (an arrival, a commit), never by
# a clock. The one wait nobody ends is given two 1 ms slices.
#
# Differences from the Rust code: Rust has no such tests (its flaws are run
# only through the conformance suite); the threads are `fork_join` threads.
# =============================================================================

from std.memory import Pointer
from std.testing import assert_equal, assert_true

from atomic_alias import AtomicI32, AtomicI64
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import (
    C8_SNAPSHOT_PREFIX,
    Cond,
    Fake,
    Flaw,
    RACE_KEY,
    ScanRange,
    StoreError,
    Txn,
    Version,
)

# The seconds-long bound of a wait, in slices of 1 ms, for a test whose wait is
# ended by the other thread: reaching it fails the test, it is not a timing.
comptime _BOUND = 10000


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


struct _Wins(Movable):
    """The count of racers whose compare-and-set committed."""

    var wins: AtomicI64

    def __init__(out self):
        self.wins = AtomicI64(Int64(0))


struct _Racer[so: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """One racer: a put on the seed version of the race key."""

    var store: Pointer[Fake, Self.so]
    var cells: Pointer[_Wins, Self.wo]
    var seed: Version

    def __init__(
        out self,
        store: Pointer[Fake, Self.so],
        cells: Pointer[_Wins, Self.wo],
        seed: Version,
    ):
        self.store = store
        self.cells = cells
        self.seed = seed

    def run(self, tid: Int) raises:
        ref store = self.store[]
        var outcome = store.txn(
            Txn().put(
                String(RACE_KEY),
                String("racer-") + String(tid),
                Cond.version(self.seed),
            )
        )
        if outcome.is_ok():
            ref cells = self.cells[]
            _ = cells.wins.fetch_add(Int64(1))


def _race(store: Fake, seed: Version) raises -> Int:
    """How many of two threads won a put on `seed` of the race key."""
    var cells = _Wins()
    var body = _Racer(Pointer(to=store), Pointer(to=cells), seed)
    fork_join(body, 2)
    return Int(cells.wins.load())


def _wins(flaw: Flaw) raises -> Int:
    """The wins of two racers on one version of the race key, on a store with
    `flaw` whose gate waits for two callers."""
    var store = Fake.with_flaw(ManualClock(), flaw)
    store.wait_for(2, _BOUND)
    var seeded = store.txn(Txn().put(String(RACE_KEY), "seed", Cond.any()))
    assert_true(seeded.is_ok(), "the seed commits")
    var seed = store.get(String(RACE_KEY)).value().version
    return _race(store, seed)


def test_a_non_linearizable_flaw_lets_two_racers_win_on_one_version() raises:
    """With `NON_LINEARIZABLE_CAS` two threads that put on one version of the
    race key both commit, each held at the gate until the other has checked;
    on a correct store exactly one commits. Catches a gate that does not hold
    the checks apart from the writes, and a correct store that lets both
    win."""
    assert_equal(_wins(Flaw.NON_LINEARIZABLE_CAS), 2, "both racers won")
    assert_equal(_wins(Flaw.NONE), 1, "one racer wins on a correct store")


struct _Flags(Movable):
    """Set by the reader when it is done or has failed, which ends the
    writer."""

    var stop: AtomicI32

    def __init__(out self):
        self.stop = AtomicI32(Int32(0))


struct _Rewrite[so: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """Thread 0 rewrites `c8snap/b` until thread 1 has scanned the prefix once;
    that scan must show a version of `c8snap/b` newer than the seed's."""

    var store: Pointer[Fake, Self.so]
    var flags: Pointer[_Flags, Self.wo]
    var seed: Version

    def __init__(
        out self,
        store: Pointer[Fake, Self.so],
        flags: Pointer[_Flags, Self.wo],
        seed: Version,
    ):
        self.store = store
        self.flags = flags
        self.seed = seed

    def run(self, tid: Int) raises:
        ref store = self.store[]
        ref flags = self.flags[]
        if tid == 0:
            while flags.stop.load() == Int32(0):
                var outcome = store.txn(
                    Txn().put(C8_SNAPSHOT_PREFIX + "b", "w", Cond.any())
                )
                if not outcome.is_ok():
                    raise Error("an unconditional put must commit")
            return
        try:
            var page = store.scan_range(ScanRange.new(C8_SNAPSHOT_PREFIX, 10))
            if len(page.rows) != 2 or page.rows[1].key != String(
                C8_SNAPSHOT_PREFIX + "b"
            ):
                raise StoreError.failed("the page must hold the two keys of the prefix")
            if not (page.rows[1].row.version > self.seed):
                raise StoreError.failed(
                    "the second row was read before the commit it waited for"
                )
        except e:
            flags.stop.store(Int32(1))
            raise Error(String(e))
        flags.stop.store(Int32(1))


def _rewrite_while_scanning(store: Fake, seed: Version) raises -> Int32:
    """Runs the writer and the scanning reader to the end; the reader's flag."""
    var flags = _Flags()
    var body = _Rewrite(Pointer(to=store), Pointer(to=flags), seed)
    fork_join(body, 2)
    return flags.stop.load()


def _seeded_snapshot_store(wait_slices: Int) raises -> Fake:
    """A store with `Flaw.SCAN_READS_PER_ROW` that holds `c8snap/a` and
    `c8snap/b`, valued `1`, and whose waits last `wait_slices` slices."""
    var store = Fake.with_flaw(ManualClock(), Flaw.SCAN_READS_PER_ROW)
    store.wait_for(1, wait_slices)
    var seeded = store.txn(
        Txn()
        .put(C8_SNAPSHOT_PREFIX + "a", "1", Cond.any())
        .put(C8_SNAPSHOT_PREFIX + "b", "1", Cond.any())
    )
    assert_true(seeded.is_ok(), "the seed commits")
    return store^


def test_a_per_row_flaw_scan_waits_for_a_commit_between_two_rows() raises:
    """With `SCAN_READS_PER_ROW` a page of two rows waits, after the first row
    is read, for a commit by another thread, and then shows the second row as
    that thread rewrote it. Catches a flaw that reads the rows under one lock,
    and a wait that does not end on a commit."""
    var store = _seeded_snapshot_store(_BOUND)
    var seed = store.get(C8_SNAPSHOT_PREFIX + "b").value().version
    assert_equal(_rewrite_while_scanning(store, seed), Int32(1), "the scan finished")


def test_a_per_row_flaw_scan_with_no_commit_ends_its_wait_and_returns_the_rows() raises:
    """With `SCAN_READS_PER_ROW` and no other writer the wait for a commit
    between rows ends when its two slices run out, and the page holds both
    rows as they were; a scan of another prefix does not wait. Catches a wait
    that never ends and a page that loses a row when the wait runs out."""
    var store = _seeded_snapshot_store(2)
    var seed = store.get(C8_SNAPSHOT_PREFIX + "b").value().version
    var page = store.scan_range(ScanRange.new(C8_SNAPSHOT_PREFIX, 10))
    assert_equal(len(page.rows), 2, "both rows")
    assert_equal(page.rows[0].key, String(C8_SNAPSHOT_PREFIX + "a"), "first")
    assert_equal(page.rows[1].key, String(C8_SNAPSHOT_PREFIX + "b"), "second")
    assert_true(page.rows[0].row.value == _bytes("1"), "the first value")
    assert_true(page.rows[1].row.value == _bytes("1"), "the second value")
    assert_true(page.rows[1].row.version == seed, "unchanged")
    assert_true(not Bool(page.resume), "the page reached the end")
    var other = store.scan_range(ScanRange.new("other/", 10))
    assert_equal(len(other.rows), 0, "another prefix holds nothing")


def main() raises:
    test_a_non_linearizable_flaw_lets_two_racers_win_on_one_version()
    test_a_per_row_flaw_scan_waits_for_a_commit_between_two_rows()
    test_a_per_row_flaw_scan_with_no_commit_ends_its_wait_and_returns_the_rows()
    print("test_fake_races: PASS")
