# =============================================================================
# test_sqlite_writer.mojo: the group commit of the SQLite back end, seen from
# its own API (`js_state.sqlite.writer`): requests queued by other callers
# commit as one group with the call that becomes the writer, the rule of which
# requests a group takes, the writer that finds its caller's request gone, and
# the requests the applier handles beyond a plain put (a reap of several keys, a
# trim, a key written with a ttl of zero, an empty value).
#
# Not ported from Rust: these tests drive `writer.mojo` directly, because the
# Rust writer thread cannot be driven one request at a time, and Mojo has no
# writer thread: the caller that holds the writer lock commits the group.
#
# Differences from the Rust behaviour a test relies on:
# - Requests of other callers are put in the queue by hand, under the queue
#   lock, as callers that queued while another group committed would have.
# - A commit that outlasts a latency limit of 0 is counted in `over_limit`; the
#   test asserts that count, never a duration.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from clock import Clock, ManualClock, now_ns

from js_state import Conflict, Cond, Revision, StoreError, Txn, Version
from js_state.sqlite import Options, SqliteStore
from js_state.sqlite._sql import Connection
from js_state.sqlite.schema import configure, head as schema_head, init
from js_state.sqlite.writer import (
    Request,
    Shared,
    Writer as StateWriter,
    _take_group,
    snapshot,
    submit,
)

comptime _Db = SqliteStore[ManualClock]
comptime _FAR = UInt64(1_000_000_000_000)


def _writer(dir: String) raises -> ArcPointer[StateWriter]:
    """A writer over a fresh state file in `dir`, at the file's head."""
    var conn = Connection(dir + "/state.db")
    init(conn)
    configure(conn)
    var head = schema_head(conn)
    return ArcPointer[StateWriter](StateWriter(conn^, head))


def _put(key: String) -> List[Txn]:
    """One transaction: an unconditional put of `key`."""
    var txns = List[Txn]()
    txns.append(Txn().put(key, "v", Cond.any()))
    return txns^


def _queue_put(shared: ArcPointer[Shared], key: String):
    """Queues a put of `key` as another caller would have: under the queue
    lock, with the next ticket."""
    shared[].lock.lock()
    var ticket = shared[].next_ticket
    shared[].next_ticket += 1
    shared[].queue.append(
        Request(ticket, _put(key), False, Optional[UInt64](), now_ns())
    )
    shared[].lock.unlock()


def _request(ticket: UInt64, txns: Int) -> Request:
    """A request of `txns` transactions (none is a reap's)."""
    var list = List[Txn]()
    for _ in range(txns):
        list.append(Txn().put("k", "v", Cond.any()))
    return Request(ticket, list^, False, Optional[UInt64](), UInt64(0))


def _queue_of(sizes: List[Int]) -> List[Request]:
    """A queue whose request `i` holds `sizes[i]` transactions and has ticket
    `i`."""
    var queue = List[Request]()
    for i in range(len(sizes)):
        queue.append(_request(UInt64(i), sizes[i]))
    return queue^


def _tickets(requests: List[Request]) -> List[UInt64]:
    """The tickets of `requests`, in order."""
    var out = List[UInt64]()
    for i in range(len(requests)):
        out.append(requests[i].ticket)
    return out^


def _filed_revision(shared: ArcPointer[Shared], ticket: UInt64) raises -> UInt64:
    """The revision of the one transaction of the reply filed under `ticket`."""
    for i in range(len(shared[].filed)):
        if shared[].filed[i].ticket == ticket:
            assert_true(
                not shared[].filed[i].error, "the reply of a commit has no error"
            )
            assert_equal(
                len(shared[].filed[i].reply.commits),
                1,
                "one outcome for a request of one transaction",
            )
            assert_true(
                shared[].filed[i].reply.commits[0].is_ok(),
                "an unconditional put commits",
            )
            return shared[].filed[i].reply.commits[0].commit().revision.n
    raise Error("no reply filed under ticket " + String(ticket))


def test_requests_queued_by_other_callers_commit_in_the_group_of_the_writer() raises:
    """Three requests another caller queued before the writer took the lock are
    committed by the one group the writer opens for its own request: one
    group of four transactions, one sync, every reply filed under its ticket
    with a revision of its own, in queue order and consecutive. Catches a
    writer that commits only its own request and leaves the others to wait for
    a group each."""
    var shared = ArcPointer[Shared](Shared())
    var writer = _writer(mkdtemp())
    _queue_put(shared, "g/0")
    _queue_put(shared, "g/1")
    _queue_put(shared, "g/2")
    var reply = submit(
        shared,
        writer,
        ManualClock(),
        100,
        _FAR,
        _put("g/3"),
        False,
        Optional[UInt64](),
    )
    assert_equal(len(reply.commits), 1, "one outcome for the caller")
    assert_equal(
        reply.commits[0].commit().revision.n,
        UInt64(4),
        "the caller's own request is the last of the group",
    )
    var seen = snapshot(shared)
    assert_equal(seen.figures.groups, UInt64(1), "one group")
    assert_equal(seen.figures.largest_group, UInt64(4), "of four transactions")
    assert_equal(seen.txns, UInt64(4), "four transactions committed")
    assert_equal(seen.syncs, UInt64(1), "on one sync")
    assert_equal(seen.figures.over_limit, UInt64(0), "inside the limit")
    assert_equal(len(shared[].queue), 0, "the queue is empty")
    assert_equal(
        len(shared[].filed),
        3,
        "the replies of the other callers wait under their tickets",
    )
    for ticket in range(3):
        assert_equal(
            _filed_revision(shared, UInt64(ticket)),
            UInt64(ticket + 1),
            "the revisions follow the queue order",
        )
    assert_equal(writer[].head, UInt64(4), "the writer's head moved to the last")


def test_a_group_stops_at_max_group_and_the_rest_commit_in_the_next() raises:
    """With max_group 2, three queued requests and the caller's own make two
    groups of two: the first two requests, then the third and the caller's.
    Catches a group that ignores the bound, and a caller that returns before
    the group holding its request has committed."""
    var shared = ArcPointer[Shared](Shared())
    var writer = _writer(mkdtemp())
    _queue_put(shared, "m/0")
    _queue_put(shared, "m/1")
    _queue_put(shared, "m/2")
    var reply = submit(
        shared,
        writer,
        ManualClock(),
        2,
        _FAR,
        _put("m/3"),
        False,
        Optional[UInt64](),
    )
    assert_equal(reply.commits[0].commit().revision.n, UInt64(4), "last revision")
    var seen = snapshot(shared)
    assert_equal(seen.figures.groups, UInt64(2), "two groups")
    assert_equal(seen.figures.largest_group, UInt64(2), "of two transactions")
    assert_equal(seen.syncs, UInt64(2), "on two syncs")
    assert_equal(seen.txns, UInt64(4), "four transactions")
    for ticket in range(3):
        assert_equal(
            _filed_revision(shared, UInt64(ticket)),
            UInt64(ticket + 1),
            "every queued request has its revision",
        )


def test_a_group_slower_than_the_limit_is_counted() raises:
    """A latency limit of 0 puts the one group a call commits over the limit:
    `over_limit` is 1 and the group is still committed and replied. Catches a
    group over the limit that is not counted."""
    var shared = ArcPointer[Shared](Shared())
    var writer = _writer(mkdtemp())
    var reply = submit(
        shared,
        writer,
        ManualClock(),
        100,
        UInt64(0),
        _put("slow/0"),
        False,
        Optional[UInt64](),
    )
    assert_true(reply.commits[0].is_ok(), "the group commits")
    var seen = snapshot(shared)
    assert_equal(seen.figures.groups, UInt64(1), "one group")
    assert_equal(seen.figures.over_limit, UInt64(1), "counted over the limit")


def test_a_group_takes_whole_requests_until_it_holds_max_group_transactions() raises:
    """With max_group 3 and requests of 2, 2 and 2 transactions the group takes
    the first two (the second carries it to 4, past the cap, as Rust's writer
    does) and leaves the third queued. Catches a group that stops short of the
    cap rule or splits a request."""
    var queue = _queue_of([2, 2, 2])
    var group = _take_group(queue, 3)
    assert_equal(_tickets(group), [UInt64(0), UInt64(1)], "the first two requests")
    assert_equal(_tickets(queue), [UInt64(2)], "the third stays queued")


def test_a_first_request_larger_than_max_group_is_a_group_alone() raises:
    """A request of 5 transactions with max_group 3 is the whole group, and
    the request behind it stays queued. Catches a group that refuses a request
    larger than the bound, which could never be committed."""
    var queue = _queue_of([5, 1])
    var group = _take_group(queue, 3)
    assert_equal(_tickets(group), [UInt64(0)], "the large request alone")
    assert_equal(_tickets(queue), [UInt64(1)], "the next stays queued")


def test_a_max_group_of_zero_reads_as_one() raises:
    """With max_group 0 each group is one request, even when more are queued.
    Catches a zero bound that takes no request, so no write ever commits."""
    var queue = _queue_of([1, 1, 1])
    var group = _take_group(queue, 0)
    assert_equal(_tickets(group), [UInt64(0)], "the first request alone")
    assert_equal(_tickets(queue), [UInt64(1), UInt64(2)], "the others stay queued")


def test_a_request_with_no_transactions_counts_as_one() raises:
    """Requests of no transactions (a reap or a trim) count one each: with
    max_group 2 the group takes two of three. Catches a size that counts them as
    zero and so takes all."""
    var queue = _queue_of([0, 0, 0])
    var group = _take_group(queue, 2)
    assert_equal(_tickets(group), [UInt64(0), UInt64(1)], "two requests")
    assert_equal(_tickets(queue), [UInt64(2)], "one stays queued")


def test_a_group_takes_the_whole_queue_when_it_fits() raises:
    """Two requests of one transaction with max_group 10 are taken together and
    the queue is left empty. Catches a group that leaves requests behind that
    fit."""
    var queue = _queue_of([1, 1])
    var group = _take_group(queue, 10)
    assert_equal(_tickets(group), [UInt64(0), UInt64(1)], "both requests")
    assert_equal(len(queue), 0, "nothing stays queued")


struct _DropsQueue(Clock, Copyable, Movable):
    """A clock that empties the queue each time it is read: the writer reads it
    once per group, so the requests queued behind the group vanish, as when the
    writer they were queued for has stopped."""

    var shared: ArcPointer[Shared]
    var time: ManualClock

    def __init__(out self, shared: ArcPointer[Shared]):
        self.shared = shared.copy()
        self.time = ManualClock()

    def now_ns(self) -> UInt64:
        self.shared[].lock.lock()
        self.shared[].queue = List[Request]()
        self.shared[].lock.unlock()
        return self.time.now_ns()


def test_a_caller_whose_request_left_the_queue_is_told_the_writer_stopped() raises:
    """Another caller's request is committed as a group of its own (max_group
    1), the caller's own request is then gone from the queue without a reply:
    the call raises the stopped failure with its exact text, the other caller's
    reply stays filed, and the writer lock is free for the next call. Catches a
    caller that waits forever for a reply that cannot come, and a stopped
    caller that keeps the writer lock."""
    var shared = ArcPointer[Shared](Shared())
    var writer = _writer(mkdtemp())
    _queue_put(shared, "s/other")
    var clock = _DropsQueue(shared)
    var raised = False
    try:
        _ = submit(
            shared,
            writer,
            clock,
            1,
            _FAR,
            _put("s/mine"),
            False,
            Optional[UInt64](),
        )
    except e:
        raised = True
        assert_equal(
            e,
            StoreError.failed("the state store's writer has stopped"),
            "the stopped failure",
        )
    assert_true(raised, "the call must raise")
    assert_equal(len(shared[].filed), 1, "the other caller's reply stays filed")
    assert_equal(
        _filed_revision(shared, UInt64(0)), UInt64(1), "and holds its revision"
    )
    var reply = submit(
        shared,
        writer,
        clock,
        1,
        _FAR,
        _put("s/next"),
        False,
        Optional[UInt64](),
    )
    assert_equal(
        reply.commits[0].commit().revision.n,
        UInt64(2),
        "the writer lock was released, so the next call commits",
    )


def _open(clock: ManualClock) raises -> _Db:
    """A store on a fresh file, on a copy of `clock`."""
    return _Db.open(mkdtemp() + "/state.db", clock.copy(), Options.default())


def test_a_reap_of_several_keys_records_their_expiry_in_key_order() raises:
    """Six keys with expiry times in an order unlike their key order, all due
    at once, are reaped in one call: the count is six, and the feed gets one
    expire row each, consecutive, in bytewise key order (an uppercase key
    before a lowercase one, a key before the longer key it prefixes). Catches an
    expiry order that follows the index and not the keys, and an order by
    length or case."""
    var clock = ManualClock()
    var store = _open(clock)
    var keys: List[String] = ["r/ab", "r/a", "r/c", "r/b", "r/aa", "r/B"]
    for i in range(len(keys)):
        var outcome = store.txn(
            Txn().put_ttl(keys[i].copy(), "x", UInt64(10 + i * 10), Cond.any())
        )
        assert_true(outcome.is_ok(), "a ttl put commits")
    clock.advance_ns(1000)
    assert_equal(store.reap_expired(), 6, "all six keys are reaped")
    var rows = store.changes(Revision(6), 20).rows.copy()
    var expected: List[String] = ["r/B", "r/a", "r/aa", "r/ab", "r/b", "r/c"]
    assert_equal(len(rows), 6, "one row per key")
    for i in range(6):
        assert_true(rows[i].event.is_expire(), "an expire row")
        assert_equal(rows[i].key, expected[i], "the keys are in bytewise order")
        assert_equal(
            rows[i].revision, Revision(UInt64(7 + i)), "consecutive revisions"
        )
    assert_equal(len(store.scan_prefix("r/")), 0, "no key is left")


def test_a_trim_deletes_the_rows_through_its_bound_and_is_held_to_the_head() raises:
    """A trim through revision 2 of a feed of three rows deletes two and syncs
    once; the same trim again deletes none and syncs nothing; a trim through
    the largest revision deletes the last row, held to the head, and syncs once;
    a write after it gets revision 4. Catches a trim that does not make its
    deletes durable, a trim that syncs for nothing, and one that takes a
    revision so the next write skips."""
    var store = _open(ManualClock())
    for key in ["t/a", "t/b", "t/c"]:
        assert_true(
            store.txn(Txn().put(key.copy(), "x", Cond.any())).is_ok(),
            "a put commits"
        )
    var before = store.commit_stats()
    assert_equal(store.trim_feed(Revision(2)), UInt64(2), "two rows deleted")
    var mid = store.commit_stats()
    assert_equal(mid.syncs - before.syncs, UInt64(1), "the deletes are synced")
    assert_equal(store.trim_feed(Revision(2)), UInt64(0), "nothing left to delete")
    assert_equal(
        store.commit_stats().syncs, mid.syncs, "a trim that deletes nothing syncs nothing"
    )
    assert_equal(
        store.trim_feed(Revision(UInt64.MAX)),
        UInt64(1),
        "held to the head: the one row left",
    )
    var done = store.txn(Txn().put("t/d", "x", Cond.any()))
    assert_equal(
        done.commit().revision, Revision(4), "a trim took no revision"
    )
    var rows = store.changes(Revision(3), 10).rows.copy()
    assert_equal(len(rows), 1, "the feed holds the write after the trim")
    assert_equal(rows[0].key, String("t/d"), "its key")


def test_a_key_written_with_a_ttl_of_zero_is_not_live_in_its_own_group() raises:
    """In one batch a key put with a ttl of 0 is dead to the transactions after
    it: a check that it is absent holds, a put that needs it absent commits, and
    a check on its version conflicts at operation 0. Catches an expiry judged
    by the clock only at the start of a group, so a key already due is live."""
    var store = _open(ManualClock())
    var batch = List[Txn]()
    batch.append(Txn().put_ttl("z", "x", UInt64(0), Cond.any()))
    batch.append(Txn().check("z", Cond.absent()))
    batch.append(Txn().check("z", Cond.version(Version(1))))
    batch.append(Txn().put("z", "w", Cond.absent()))
    var results = store.apply_batch(batch^)
    assert_equal(len(results), 4, "one outcome each")
    assert_true(results[0].is_ok(), "the ttl put commits")
    assert_true(results[1].is_ok(), "the key is absent")
    assert_true(results[2].is_err(), "its version is no longer live")
    assert_equal(
        results[2].conflict(), Conflict(0, "z"), "the conflict names the key"
    )
    assert_true(results[3].is_ok(), "a put that needs it absent commits")


def test_a_put_of_an_empty_value_is_stored_and_fed_as_empty() raises:
    """A put of the empty value is stored as an empty value (not NULL) and its
    feed row is a put with an empty value. Catches an empty value stored as
    NULL, which the feed reads as no value."""
    var store = _open(ManualClock())
    var outcome = store.txn(Txn().put("e/empty", "", Cond.any()))
    assert_true(outcome.is_ok(), "the put commits")
    var found = store.get("e/empty")
    assert_true(Bool(found), "the key is stored")
    assert_equal(len(found.value().value), 0, "with an empty value")
    var rows = store.changes(Revision.ZERO, 10).rows.copy()
    assert_equal(len(rows), 1, "one feed row")
    assert_true(rows[0].event.is_put(), "a put row")
    assert_equal(len(rows[0].event.value()), 0, "with an empty value")


def main() raises:
    test_requests_queued_by_other_callers_commit_in_the_group_of_the_writer()
    test_a_group_stops_at_max_group_and_the_rest_commit_in_the_next()
    test_a_group_slower_than_the_limit_is_counted()
    test_a_group_takes_whole_requests_until_it_holds_max_group_transactions()
    test_a_first_request_larger_than_max_group_is_a_group_alone()
    test_a_max_group_of_zero_reads_as_one()
    test_a_request_with_no_transactions_counts_as_one()
    test_a_group_takes_the_whole_queue_when_it_fits()
    test_a_caller_whose_request_left_the_queue_is_told_the_writer_stopped()
    test_a_reap_of_several_keys_records_their_expiry_in_key_order()
    test_a_trim_deletes_the_rows_through_its_bound_and_is_held_to_the_head()
    test_a_key_written_with_a_ttl_of_zero_is_not_live_in_its_own_group()
    test_a_put_of_an_empty_value_is_stored_and_fed_as_empty()
    print("test_sqlite_writer: PASS")
