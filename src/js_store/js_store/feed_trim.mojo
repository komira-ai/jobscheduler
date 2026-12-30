# =============================================================================
# js_store/feed_trim.mojo -- trimming the job store's change feed
# =============================================================================
#
# The port of crates/js-lease-server/src/job_store/feed_trim.rs: the feed grows
# by a row for every change of the job tables, and the tick keeps only the
# newest `--job-feed-retention` of them. The cutoff comes from the feed's own
# sequence, never from a clock: the store's head is read with a transaction
# that writes nothing (its commit names the head), and everything at or below
# the head less the count to keep is trimmed (`Store.trim_feed`). A reader that
# was behind the cutoff is answered `StoreError.stale_cursor` and starts again
# from the tables.
#
# Differences from the Rust code: `FeedTrim` is generic over the store it
# trims (`ArcPointer[S]` where Rust holds an `Arc<dyn Store>`), and the count
# to keep is a `UInt64` (js_config checks it is at least 1, as Rust's
# `FeedRetention::new` does).
# =============================================================================

from std.memory import ArcPointer

from js_state import Revision, Store, StoreError, Txn


struct FeedTrim[S: Store](Copyable, Movable):
    """The job store as the tick trims it, and how much of its feed to
    keep."""

    var _store: ArcPointer[Self.S]
    var _keep: UInt64

    def __init__(out self, store: ArcPointer[Self.S], keep: UInt64):
        """The feed of `store`, kept to its newest `keep` changes."""
        self._store = store.copy()
        self._keep = keep

    def pass_once(self) raises StoreError -> UInt64:
        """Trims the feed once (`trim`); how many rows it deleted. Raises
        what the store raises."""
        return trim(self._store[], self._keep)


def trim[S: Store](store: S, keep: UInt64) raises StoreError -> UInt64:
    """Deletes every feed row of `store` but the newest `keep`; how many it
    deleted. A store whose head is not past `keep` is not touched. (A
    transaction that writes nothing cannot fail its preconditions; were a
    store to say it had, the head is read as 0 and nothing is trimmed.)
    Raises what the store raises."""
    var outcome = store.txn(Txn())
    var head = UInt64(0)
    if outcome.is_ok():
        head = outcome.commit().revision.n
    var cutoff = UInt64(0)
    if head > keep:
        cutoff = head - keep
    if cutoff == 0:
        return 0
    return store.trim_feed(Revision(cutoff))
