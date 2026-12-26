# =============================================================================
# test_sqlite_groups.mojo: how the SQLite store groups writes, seen from its
# callers: concurrent writers commit every write once, in groups no larger than
# `max_group`, and a batch that fills its group commits at once.
#
# The ported tests of crates/js-state/tests/store_commits.rs (`concurrent_
# writers_commit_every_write_once_in_groups_no_larger_than_the_bound`, `a_write_
# that_fills_its_group_commits_at_once`).
#
# Differences from the Rust tests:
# - The eight writers are komira's `fork_join` threads; there is no start
#   barrier (a thread that fails to start would leave the others spinning), so
#   the writers may overlap less than in Rust. Every assertion holds for every
#   interleaving.
# - The revisions each writer was acknowledged are kept in one list with a slot
#   per write (thread `tid`, write `n` at `tid * 100 + n`), each slot written by
#   its own thread.
# - The test asserts no latency: speed depends on the hardware.
# =============================================================================

from std.memory import Pointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import Cond, Txn
from js_state.sqlite import Options, SqliteStore

comptime _Db = SqliteStore[ManualClock]

comptime _WRITERS = 8
comptime _WRITES = 100
comptime _MAX_GROUP = 4


def _digits3(n: Int) -> String:
    """`n` (0..999) as three digits."""
    if n < 10:
        return "00" + String(n)
    if n < 100:
        return "0" + String(n)
    return String(n)


struct _Shared(Movable):
    """The store the writers share and the revision of each write."""

    var store: _Db
    var revisions: List[UInt64]

    def __init__(out self, var store: _Db):
        self.store = store^
        self.revisions = List[UInt64](
            length=_WRITERS * _WRITES, fill=UInt64(0)
        )


struct _Writers[o: Origin[mut=True]](ForkJoinBody):
    """Thread `tid` puts `c/<tid>/<n>` for each n and keeps the revisions."""

    var shared: Pointer[_Shared, Self.o]

    def __init__(out self, shared: Pointer[_Shared, Self.o]):
        self.shared = shared

    def run(self, tid: Int) raises:
        ref c = self.shared[]
        for n in range(_WRITES):
            var key = "c/" + String(tid) + "/" + _digits3(n)
            var outcome = c.store.txn(Txn().put(key, "x", Cond.any()))
            if not outcome.is_ok():
                raise Error("an unconditional put must commit: " + String(outcome))
            c.revisions[tid * _WRITES + n] = outcome.commit().revision.n


def test_concurrent_writers_commit_every_write_once_in_groups_no_larger_than_the_bound() raises:
    """Eight threads of a hundred puts each, with max_group 4: every write was
    acknowledged under a revision of its own and committed once, no group holds
    more than the bound, each group is one sync, and every write is readable."""
    var options = Options.default()
    options.max_group = _MAX_GROUP
    var store = _Db.open(mkdtemp() + "/state.db", ManualClock(), options)
    var before = store.commit_stats()
    var shared = _Shared(store^)
    var body = _Writers(Pointer(to=shared))
    fork_join(body, _WRITERS)

    var writes = UInt64(_WRITERS * _WRITES)
    var biggest = UInt64(0)
    for revision in shared.revisions:
        if revision > biggest:
            biggest = revision
    var seen = List[Bool](length=Int(biggest) + 1, fill=False)
    for revision in shared.revisions:
        assert_true(revision > 0, "a revision is never zero")
        assert_true(
            not seen[Int(revision)],
            "revision " + String(revision) + " acknowledged twice",
        )
        seen[Int(revision)] = True

    var stats = shared.store.commit_stats()
    assert_equal(stats.txns - before.txns, writes, "every write committed")
    var syncs = stats.syncs - before.syncs
    var metrics = shared.store.commit_metrics()
    assert_equal(metrics.groups, syncs, "every group wrote, so each is one sync")
    assert_true(
        syncs * UInt64(_MAX_GROUP) >= writes,
        String(writes)
        + " writes in "
        + String(syncs)
        + " groups: some group took more than "
        + String(_MAX_GROUP),
    )
    assert_true(
        metrics.largest_group <= UInt64(_MAX_GROUP),
        "the largest group took " + String(metrics.largest_group),
    )
    assert_equal(
        UInt64(len(shared.store.scan_prefix("c/"))),
        writes,
        "every acknowledged write is readable",
    )


def test_a_write_that_fills_its_group_commits_at_once() raises:
    """A batch as large as max_group is a group of its own, and so is a lone
    write after it: one sync each."""
    var options = Options.default()
    options.max_group = 2
    var store = _Db.open(mkdtemp() + "/state.db", ManualClock(), options)
    var before = store.commit_stats()
    var batch = List[Txn]()
    batch.append(Txn().put("full/a", "x", Cond.any()))
    batch.append(Txn().put("full/b", "x", Cond.any()))
    var results = store.apply_batch(batch^)
    assert_equal(len(results), 2, "one outcome per transaction")
    for result in results:
        assert_true(result.is_ok(), "every put of the batch commits")
    var lone = store.txn(Txn().put("full/c", "x", Cond.any()))
    assert_true(lone.is_ok(), "an unconditional put commits")
    var stats = store.commit_stats()
    assert_equal(stats.txns - before.txns, UInt64(3), "three transactions")
    assert_equal(
        stats.syncs - before.syncs,
        UInt64(2),
        "the batch and the write, one sync each",
    )


def main() raises:
    test_concurrent_writers_commit_every_write_once_in_groups_no_larger_than_the_bound()
    test_a_write_that_fills_its_group_commits_at_once()
    print("test_sqlite_groups: PASS")
