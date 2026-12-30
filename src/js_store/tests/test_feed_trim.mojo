# =============================================================================
# test_feed_trim.mojo: the trim of the job store's change feed
# (js_store.feed_trim).
#
# The port of the tests of crates/js-lease-server/src/job_store/feed_trim.rs:
#   * the newest N changes are kept: of ten changes keeping four leaves exactly
#     revisions 7 to 10 and deletes six, a reader behind the cutoff is told the
#     feed was trimmed through revision 6, and a second pass finds nothing more;
#   * a feed with no more than N changes is not touched, whatever N is, and an
#     empty store is not touched;
#   * the window follows the head: after more changes the next pass trims the
#     rows that fell out of the window and no others, through the handle the
#     tick holds;
#   * a failing store's error is returned as the store said it, nothing is
#     trimmed, and the next call trims.
#
# Differences from the Rust tests: the failing store is `_Failing`, a store of
# this file that forwards to a `Fake` and fails the commits while it is told to
# (Rust's `Interfere`, which src/js_jobs_suite holds).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from atomic_alias import AtomicI32
from clock import ManualClock
from js_state import (
    Changes,
    Claim,
    ClaimDecider,
    Cond,
    CommitStats,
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
from js_state.store import provided_txn

from js_store.feed_trim import FeedTrim, trim

comptime _INJECTED = "injected failure"


struct _Failing(Store):
    """A store that forwards every call to a `Fake`, except that its commits
    fail with `_INJECTED` while `failing` is set."""

    var inner: ArcPointer[Fake]
    var failing: ArcPointer[AtomicI32]

    def __init__(out self, var inner: Fake):
        self.inner = ArcPointer[Fake](inner^)
        self.failing = ArcPointer[AtomicI32](AtomicI32(Int32(0)))

    def apply_batch(self, var batch: List[Txn]) raises StoreError -> List[Outcome]:
        if self.failing[].load() != 0:
            raise StoreError.failed(String(_INJECTED))
        return self.inner[].apply_batch(batch^)

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        return self.inner[].get(key)

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        return self.inner[].get_many(keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        return self.inner[].scan_prefix(prefix)

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        return self.inner[].scan_range(scan)

    def changes(self, after: Revision, limit: Int) raises StoreError -> Changes:
        return self.inner[].changes(after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        return self.inner[].trim_feed(before)

    def reap_expired(self) raises StoreError -> Int:
        return self.inner[].reap_expired()

    def commit_stats(self) -> CommitStats:
        return self.inner[].commit_stats()

    def now(self) raises StoreError -> StoreTime:
        return self.inner[].now()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        return provided_txn(self, txn^)

    def txn_stamped[B: TxnBuilder](self, mut build: B) raises StoreError -> Optional[Outcome]:
        return self.inner[].txn_stamped(build)

    def head(self) raises StoreError -> Optional[Revision]:
        return self.inner[].head()

    def claim_decide[D: ClaimDecider](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        return self.inner[].claim_decide(claim, decide)

    def notify(self, notices: List[Notice]):
        self.inner[].notify(notices)


def _fake() -> Fake:
    return Fake.with_flaw(ManualClock(), Flaw.NONE)


def _put_all[S: Store](store: S, count: Int) raises:
    """Puts `count` keys, one change each."""
    for n in range(1, count + 1):
        var outcome = store.txn(Txn().put("k/" + String(n), "v", Cond.any()))
        assert_true(outcome.is_ok(), "a put commits")


def _revisions[S: Store](store: S, after: UInt64) raises -> List[UInt64]:
    """The revisions of the feed rows after `after`."""
    var page = store.changes(Revision(after), 1000)
    var out = List[UInt64]()
    for i in range(len(page.rows)):
        out.append(page.rows[i].revision.n)
    return out^


def _list(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def test_the_newest_n_changes_are_kept() raises:
    """Of ten changes, keeping four leaves exactly revisions 7 to 10 and
    deletes six; a reader behind the cutoff is told so; a second pass finds
    nothing more."""
    var store = _fake()
    _put_all(store, 10)
    assert_equal(trim(store, UInt64(4)), UInt64(6))
    assert_equal(_revisions(store, 6), _list(7, 8, 9, 10))
    var stale = False
    try:
        _ = store.changes(Revision(5), 10)
    except e:
        stale = True
        assert_equal(e, StoreError.stale_cursor(Revision(5), Revision(6)))
    assert_true(stale, "a cursor below the cutoff is stale")
    assert_equal(trim(store, UInt64(4)), UInt64(0))


def test_a_feed_with_no_more_than_n_changes_is_not_touched() raises:
    """A feed of three changes keeping three, or a hundred thousand, loses
    nothing; an empty store is not touched."""
    var store = _fake()
    _put_all(store, 3)
    assert_equal(trim(store, UInt64(3)), UInt64(0))
    assert_equal(trim(store, UInt64(100_000)), UInt64(0))
    assert_equal(_revisions(store, 0), _list(1, 2, 3))
    var empty = _fake()
    assert_equal(trim(empty, UInt64(1)), UInt64(0))


def test_the_window_follows_the_head() raises:
    """After more changes the next pass trims the rows that fell out of the
    window and no others, through the handle the tick holds."""
    var store = ArcPointer[Fake](_fake())
    var feed = FeedTrim[Fake](store, UInt64(2))
    _put_all(store[], 5)
    assert_equal(feed.pass_once(), UInt64(3))
    _put_all(store[], 2)
    assert_equal(feed.pass_once(), UInt64(2))
    assert_equal(_revisions(store[], 5), _list(6, 7))


def test_a_failing_stores_error_is_returned() raises:
    """A store that fails the transaction that reads its head is returned as
    the store said it, and nothing is trimmed; the next call trims."""
    var store = _Failing(_fake())
    _put_all(store, 5)
    store.failing[].store(Int32(1))
    var failed = False
    try:
        _ = trim(store, UInt64(1))
    except e:
        failed = True
        assert_equal(e, StoreError.failed(String(_INJECTED)))
    assert_true(failed, "the store's error is returned")
    store.failing[].store(Int32(0))
    assert_equal(_revisions(store, 0), _list(1, 2, 3, 4, 5))
    assert_equal(trim(store, UInt64(1)), UInt64(4))


def main() raises:
    test_the_newest_n_changes_are_kept()
    test_a_feed_with_no_more_than_n_changes_is_not_touched()
    test_the_window_follows_the_head()
    test_a_failing_stores_error_is_returned()
    print("test_feed_trim: PASS")
