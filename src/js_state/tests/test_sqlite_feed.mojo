# =============================================================================
# test_sqlite_feed.mojo: the change feed read while writers commit: a poller
# paging the feed sees every group whole, in order, once, and a cursor that
# never runs past a row it has not returned.
#
# The ported test of crates/js-state/tests/sqlite_feed.rs (`pollers_see_every_
# group_whole_and_in_order_while_writers_commit`): three writer threads commit
# batches of five puts each (one `apply_batch` is one group's worth) while two
# pollers page the feed, one with a page as large as the feed (so each page ends
# at a commit and whole batches are checked) and one with a limit of 7.
#
# Differences from the Rust test:
# - The five threads are komira's `fork_join` bodies: tids 0..2 write, tids 3 and
#   4 poll.
# - A poller stops when it has seen the last revision of the feed (the 900 rows
#   of the three writers), not when the writers' done flag is set and a page is
#   empty. Its loop is bounded by a count of pages, never by time. A writer that
#   fails raises a stop flag, which ends the pollers, so a failed writer fails
#   the test at once.
# - What each poller saw (its last revision and the rows seen of each batch) is
#   kept in lists with a slot per poller, each written by its own thread.
# =============================================================================

from std.memory import Pointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from atomic_alias import AtomicI64
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import Changes, Cond, Revision, Txn
from js_state.sqlite import Options, SqliteStore

comptime _Db = SqliteStore[ManualClock]

comptime _WRITERS = 3
comptime _BATCHES = 60
comptime _PER_BATCH = 5
comptime _ROWS = _WRITERS * _BATCHES * _PER_BATCH
comptime _TOTAL_BATCHES = _WRITERS * _BATCHES
comptime _POLLERS = 2
# The most pages a poller reads before it gives up.
comptime _MAX_PAGES = 5_000_000


def _digits3(n: Int) -> String:
    """`n` (0..999) as three digits."""
    if n < 10:
        return "00" + String(n)
    if n < 100:
        return "0" + String(n)
    return String(n)


def _batch_of(key: String) raises -> Int:
    """The batch number of a key `w<writer>b<batch>/<n>`: the writer times the
    batches per writer, plus the batch."""
    var bytes = key.as_bytes()
    var slash = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            slash = i
            break
    if slash < 4 or bytes[0] != UInt8(ord("w")):
        raise Error("an unexpected key in the feed: " + key)
    var writer = Int(bytes[1]) - ord("0")
    var batch = 0
    for i in range(3, slash):
        batch = batch * 10 + (Int(bytes[i]) - ord("0"))
    return writer * _BATCHES + batch


def _take(
    mut counts: List[Int],
    base: Int,
    after: UInt64,
    page: Changes,
    whole_batches: Bool,
) raises -> UInt64:
    """Takes one page from a poller that asked after `after`, checking it
    against all that came before it; the poller's new last revision."""
    var previous = after
    for row in page.rows:
        if row.revision.n != previous + 1:
            raise Error(
                "the feed has a hole or a repeat after revision "
                + String(previous)
            )
        previous = row.revision.n
        counts[base + _batch_of(row.key)] += 1
    var expected = after
    if len(page.rows) > 0:
        expected = page.rows[len(page.rows) - 1].revision.n
    if page.cursor.n != expected:
        raise Error(
            "the cursor must be the last row returned: past it, a row is"
            " skipped; behind it, repeated"
        )
    if whole_batches:
        # A page that is not cut by its limit ends at a commit, so a batch is
        # in it whole or not at all.
        for i in range(_TOTAL_BATCHES):
            var count = counts[base + i]
            if count != 0 and count != _PER_BATCH:
                raise Error(
                    "batch "
                    + String(i)
                    + " was seen in part ("
                    + String(count)
                    + " of "
                    + String(_PER_BATCH)
                    + " rows)"
                )
    return page.cursor.n


struct _Shared(Movable):
    """The store, the writers' failure flag and what each poller saw."""

    var store: _Db
    var stop: AtomicI64
    var last: List[UInt64]
    var counts: List[Int]

    def __init__(out self, var store: _Db):
        self.store = store^
        self.stop = AtomicI64(Int64(0))
        self.last = List[UInt64](length=_POLLERS, fill=UInt64(0))
        self.counts = List[Int](length=_POLLERS * _TOTAL_BATCHES, fill=0)


struct _Body[o: Origin[mut=True]](ForkJoinBody):
    """Writers (tids below 3) and pollers (the others) of the feed."""

    var shared: Pointer[_Shared, Self.o]

    def __init__(out self, shared: Pointer[_Shared, Self.o]):
        self.shared = shared

    def run(self, tid: Int) raises:
        ref c = self.shared[]
        if tid < _WRITERS:
            try:
                self._write(tid)
            except e:
                _ = c.stop.fetch_add(Int64(1))
                raise e^
        else:
            self._poll(tid - _WRITERS)

    def _write(self, writer: Int) raises:
        """Commits this writer's batches, each one `apply_batch`."""
        ref c = self.shared[]
        for batch in range(_BATCHES):
            var txns = List[Txn]()
            for n in range(_PER_BATCH):
                var key = (
                    "w" + String(writer) + "b" + _digits3(batch) + "/" + String(n)
                )
                txns.append(Txn().put(key, "v", Cond.any()))
            var results = c.store.apply_batch(txns^)
            if len(results) != _PER_BATCH:
                raise Error("one outcome per transaction")
            for result in results:
                if not result.is_ok():
                    raise Error("every put commits: " + String(result))

    def _poll(self, poller: Int) raises:
        """Pages the feed until it has seen the last row; the first poller
        reads pages as large as the feed, the second pages by 7."""
        ref c = self.shared[]
        var limit = 10_000
        var whole = True
        if poller == 1:
            limit = 7
            whole = False
        var last = UInt64(0)
        for _ in range(_MAX_PAGES):
            if c.stop.load() != Int64(0):
                raise Error("a writer failed")
            var page = c.store.changes(Revision(last), limit)
            last = _take(
                c.counts, poller * _TOTAL_BATCHES, last, page, whole
            )
            c.last[poller] = last
            if last == UInt64(_ROWS):
                return
        raise Error(
            "a poller gave up at revision "
            + String(last)
            + " of "
            + String(_ROWS)
        )


def test_pollers_see_every_group_whole_and_in_order_while_writers_commit() raises:
    """Three writers commit 60 batches of five puts while two pollers page the
    feed: each poller saw the whole feed, every batch, with five rows each, in
    order, with no hole or repeat and a cursor on the last row returned."""
    var store = _Db.open(
        mkdtemp() + "/state.db", ManualClock(), Options.default()
    )
    var shared = _Shared(store^)
    var body = _Body(Pointer(to=shared))
    fork_join(body, _WRITERS + _POLLERS)

    for poller in range(_POLLERS):
        assert_equal(
            shared.last[poller], UInt64(_ROWS), "a poller saw the whole feed"
        )
        var batches = 0
        for i in range(_TOTAL_BATCHES):
            var count = shared.counts[poller * _TOTAL_BATCHES + i]
            if count > 0:
                batches += 1
            assert_equal(count, _PER_BATCH, "batch " + String(i) + " is whole")
        assert_equal(batches, _TOTAL_BATCHES, "every batch was seen")


def main() raises:
    test_pollers_see_every_group_whole_and_in_order_while_writers_commit()
    print("test_sqlite_feed: PASS")
