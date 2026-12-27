# =============================================================================
# test_postgres_concurrency.mojo: the commit head of the Postgres store and the
# queueing of its writers, on a real server (src/js_state_testdb): a writer
# takes the head only at its tail, so writers queue on it, wait their turn and
# commit without a retry; a key with no row is reserved while a writer needs it
# absent, and the reservation goes with the transaction; a placeholder is never
# committed as a row; a writer of the previous release, which takes the head
# first, queues with this one; a decision and a batch that wait on each other
# are told apart by the server and both commit; a stamped insert queues behind
# a holder of the head.
#
# The ported tests of crates/js-state/tests/postgres_head_queue.rs
# (`writers_queued_behind_the_head_commit_without_a_retry`,
# `a_connection_opens_while_a_writer_holds_the_head`), of
# crates/js-state/tests/postgres_late_head.rs
# (`a_batch_commits_while_another_transaction_is_under_way`,
# `two_writers_that_need_a_key_absent_do_not_both_write_it`,
# `a_reservation_goes_with_a_transaction_that_rolls_back`,
# `a_key_left_absent_holds_no_row_after_any_commit`,
# `a_tail_queues_behind_a_writer_that_holds_the_head_from_its_start`,
# `a_decided_claim_and_a_batch_that_wait_on_each_other_both_commit`) and of
# crates/js-state/tests/postgres_stamped.rs
# (`a_stamped_insert_waits_for_a_holder_of_the_commit_head`).
#
# Differences from the Rust tests:
# - One server serves the file; each test makes a database of its own and
#   applies the embedded migrations to it, because `PostgresStore.open` creates
#   nothing. The store's application name is the test's database name, so the
#   count of connections waiting on a lock is the test's own.
# - The threads are `fork_join` bodies. The thread that holds a transaction (a
#   `Pending` of `begin`, or a raw session) is thread 0 and also polls
#   `pg_stat_activity`, so it commits when the others have queued; a flag
#   (an atomic) tells the others when it holds. Every wait is a loop bounded by
#   a count with a short sleep between polls, and no assertion reads a time.
# - `a_connection_opens_while_a_writer_holds_the_head` sets the lock timeout on
#   the database (`ALTER DATABASE ... SET lock_timeout`), as this client takes
#   no `options` parameter in the URL.
# - `a_batch_commits_while_another_transaction_is_under_way` is on
#   `claim_decide` and not on `claim`: a decision holds the commit head while it
#   decides, so the test pins that a batch begun while a decision is under way
#   queues on the head, commits after the decision and leaves no gap in the
#   feed, where the Rust test pins that a claim's body does not hold the head.
# - The holder of the stamped test is a transaction of `begin`, which holds the
#   head from its tail to its commit, not a raw `LOCK TABLE` session.
# - The Rust `the_bodies_of_writers_run_at_once` is not here (it needs `claim`).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from atomic_alias import AtomicI64
from clock import ManualClock
from db_postgres.wire.connection import PgConnection
from fork_join import ForkJoinBody, fork_join
from std.memory import Pointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from js_state import (
    ClaimDecider,
    Cond,
    Conflict,
    Outcome,
    Revision,
    Txn,
    TxnBuilder,
    TxnRead,
    StoreTime,
    Version,
)
from js_state.postgres import PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer

comptime _Db = PostgresStore[ManualClock]

# Writers that queue behind the holder in the queue test.
comptime _WAITERS = 4

# The bounds of the waits: a count of polls and the sleep between two of them
# (a lost wake-up fails the test; no assertion reads a time).
comptime _FLAG_TRIES = 5000
comptime _FLAG_NAP = 0.002
comptime _ACTIVITY_TRIES = 4000
comptime _ACTIVITY_NAP = 0.005

# The scenes of `_Scene`.
comptime _QUEUE = 0
comptime _BEHIND_DECISION = 1
comptime _ABSENT = 2
comptime _ROLLBACK = 3
comptime _OLD_WRITER = 4
comptime _DEADLOCK = 5
comptime _STAMPED = 6


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _fresh(server: TestServer, name: String) raises -> PostgresConfig:
    """A database `name` of its own on `server` with the embedded migrations
    applied, as a configuration whose application name is `name`."""
    server.create_database(name)
    var config = PostgresConfig.parse(
        server.config_url(name)
    ).with_application_name(name)
    _ = apply(config.copy(), embedded(), latest())
    return config^


def _open(config: PostgresConfig) raises -> _Db:
    """A store on `config`."""
    return _Db.open(config.copy())


def _put(store: _Db, key: String, value: String) raises -> Revision:
    """An unconditional put that must commit; its revision."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + String(outcome))
    return outcome.commit().revision


def _revisions(store: _Db) raises -> String:
    """The revisions of the whole feed, in order, as text."""
    var rows = store.changes(Revision.ZERO, 50).rows.copy()
    var out = String()
    for i in range(len(rows)):
        if i > 0:
            out += ","
        out += String(Int(rows[i].revision.n))
    return out^


def _raw_rows(server: TestServer, db: String, key: String) raises -> String:
    """How many rows of the store's `kv` table, placeholders included, hold
    `key`, as text."""
    var rows = server.column(
        db,
        "SELECT count(*) FROM kbf_state.kv WHERE key = '" + key + "'",
    )
    return rows[0].copy()


def _waiting(server: TestServer, db: String) raises -> Int:
    """How many connections of the store of `db` wait on a lock."""
    var rows = server.column(
        db,
        "SELECT count(*) FROM pg_stat_activity WHERE application_name = '"
        + db
        + "' AND wait_event_type = 'Lock'",
    )
    return Int(rows[0])


def _until_waiting(
    server: TestServer, db: String, n: Int, what: String
) raises:
    """Polls until `n` connections of the store of `db` wait on a lock; raises
    after a bound of polls."""
    for _ in range(_ACTIVITY_TRIES):
        if _waiting(server, db) == n:
            return
        sleep(_ACTIVITY_NAP)
    raise Error(what + ": never happened")


def _spin[o: Origin[mut=True]](flag: Pointer[AtomicI64, o]) -> Bool:
    """Polls until `flag` is raised; false after a bound of polls. The flag is
    read through a pointer on every poll: a reference argument may be read
    once for the whole loop, and the other thread's store never seen."""
    for _ in range(_FLAG_TRIES):
        if flag[].load() != 0:
            return True
        sleep(_FLAG_NAP)
    return False


def _wait_for[o: Origin[mut=True]](flag: Pointer[AtomicI64, o], what: String) raises:
    """`_spin`, raising when the flag never rose."""
    if not _spin(flag):
        raise Error(what + ": never happened")


def _raise(mut flag: AtomicI64):
    """Raises `flag` (or counts one more on it)."""
    _ = flag.fetch_add(Int64(1))


struct _Cells:
    """What the threads of a scene tell one another."""

    # The holder holds its transaction.
    var held: AtomicI64
    # The poller saw the writer it waits for queued.
    var queued: AtomicI64
    # How many writers finished.
    var done: AtomicI64
    # How many writers saw the outcome the test expects.
    var ok: AtomicI64
    # A revision a writer was given.
    var rev: AtomicI64

    def __init__(out self):
        self.held = AtomicI64(Int64(0))
        self.queued = AtomicI64(Int64(0))
        self.done = AtomicI64(Int64(0))
        self.ok = AtomicI64(Int64(0))
        self.rev = AtomicI64(Int64(0))


struct _Hold[wo: Origin[mut=True]](ClaimDecider):
    """A decision that says it is inside and waits until the poller saw the
    batch queue, then writes `txn`."""

    var cells: Pointer[_Cells, Self.wo]
    var txn: Txn
    var failure: String

    def __init__(out self, cells: Pointer[_Cells, Self.wo], var txn: Txn):
        self.cells = cells
        self.txn = txn^
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        ref cells = self.cells[]
        _raise(cells.held)
        if not _spin(Pointer(to=cells.queued)):
            self.failure = "the batch never queued"
        return Optional[Txn](self.txn.copy())


struct _Declines(ClaimDecider):
    """A decision that reads a key with no row and declines."""

    var key: String
    var saw_no_row: Bool
    var failure: String

    def __init__(out self, var key: String):
        self.key = key^
        self.saw_no_row = False
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            self.saw_no_row = not view.get(self.key)
        except e:
            self.failure = String(e)
        return None


struct _Stamp(TxnBuilder):
    """A stamped transaction that creates `w/a`."""

    def __init__(out self):
        pass

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        return Optional[Txn](Txn().put("w/a", "1", Cond.absent()))


struct _Scene[
    so: Origin[mut=False], vo: Origin[mut=False], wo: Origin[mut=True]
](ForkJoinBody):
    """One scene of threads on one store: thread 0 holds and polls, the others
    write."""

    var store: Pointer[_Db, Self.so]
    var server: Pointer[TestServer, Self.vo]
    var cells: Pointer[_Cells, Self.wo]
    var scene: Int
    var db: String

    def __init__(
        out self,
        store: Pointer[_Db, Self.so],
        server: Pointer[TestServer, Self.vo],
        cells: Pointer[_Cells, Self.wo],
        scene: Int,
        var db: String,
    ):
        self.store = store
        self.server = server
        self.cells = cells
        self.scene = scene
        self.db = db^

    def run(self, tid: Int) raises:
        if self.scene == _QUEUE:
            self._queue(tid)
        elif self.scene == _BEHIND_DECISION:
            self._behind_decision(tid)
        elif self.scene == _ABSENT or self.scene == _ROLLBACK:
            self._reservation(tid)
        elif self.scene == _OLD_WRITER:
            self._old_writer(tid)
        elif self.scene == _DEADLOCK:
            self._deadlock(tid)
        else:
            self._stamped(tid)

    def _queue(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var held = store.begin(Txn().put("held", "1", Cond.any()))
            _raise(cells.held)
            _until_waiting(
                self.server[], self.db, _WAITERS, "the writers queue behind A"
            )
            assert_equal(
                store.retries(),
                UInt64(0),
                "nothing has been rolled back while queued",
            )
            var out = held^.commit()
            assert_true(len(out) == 1 and out[0].is_ok(), "A commits")
            return
        _wait_for(Pointer(to=cells.held), "A holds the head")
        var outcome = store.txn(
            Txn().put(String("w/") + String(tid - 1), "v", Cond.any())
        )
        assert_true(outcome.is_ok(), "a queued writer commits: " + String(outcome))
        _raise(cells.done)

    def _behind_decision(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var hold = _Hold[Self.wo](
                self.cells, Txn().put("q/row", "taken", Cond.any())
            )
            var claim = List[String]()
            claim.append("q/row")
            var result = store.claim_decide(claim, hold)
            assert_equal(hold.failure, "", "the decision waited for the batch")
            assert_true(result.is_committed(), String(result))
            _ = cells.rev.fetch_add(Int64(result.commit_value().revision.n))
        elif tid == 1:
            _wait_for(Pointer(to=cells.held), "the decision is under way")
            var outcome = store.txn(Txn().put("other", "v", Cond.absent()))
            assert_true(
                outcome.is_ok(),
                "the batch commits after the decision: " + String(outcome),
            )
            _ = cells.ok.fetch_add(Int64(outcome.commit().revision.n))
            _raise(cells.done)
        else:
            _wait_for(Pointer(to=cells.held), "the decision is under way")
            _until_waiting(
                self.server[], self.db, 1, "the batch queues behind the decision"
            )
            _raise(cells.queued)

    def _reservation(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var a = store.begin(Txn().put("k", "a", Cond.absent()))
            _raise(cells.held)
            _until_waiting(
                self.server[], self.db, 1, "B waits on A's reservation"
            )
            if self.scene == _ABSENT:
                var out = a^.commit()
                assert_true(len(out) == 1 and out[0].is_ok(), "A commits")
            else:
                _ = a^
            return
        _wait_for(Pointer(to=cells.held), "A holds its reservation")
        var b = store.txn(Txn().put("k", "b", Cond.absent()))
        if self.scene == _ABSENT:
            if b == Outcome.err(Conflict(0, String("k"))):
                _raise(cells.ok)
        elif b.is_ok():
            _raise(cells.ok)
        _raise(cells.done)

    def _old_writer(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            var conn = PgConnection.connect[BlockingRuntime[NoopSink]](
                reactor, self.server[].config(self.db)
            )
            try:
                _ = conn.execute[BlockingRuntime[NoopSink]](
                    reactor,
                    "BEGIN ISOLATION LEVEL SERIALIZABLE; "
                    "SET LOCAL search_path TO kbf_state; "
                    "LOCK TABLE head IN SHARE UPDATE EXCLUSIVE MODE; "
                    "SELECT rev FROM head FOR UPDATE; "
                    "INSERT INTO kv (key, value, version) VALUES ('old', 'o', 2); "
                    "INSERT INTO feed (rev, key, kind, value) VALUES (2, 'old', 0, 'o'); "
                    "UPDATE head SET rev = 2",
                )
                _raise(cells.held)
                _until_waiting(
                    self.server[], self.db, 1, "the new batch waits at its tail"
                )
                assert_equal(
                    Int(cells.done.load()), 0, "the batch committed past the head"
                )
                _ = conn.execute[BlockingRuntime[NoopSink]](reactor, "COMMIT")
            except e:
                conn.close()
                raise e^
            conn.close()
            return
        _wait_for(Pointer(to=cells.held), "the old writer holds the head")
        var outcome = store.txn(Txn().put("new", "n", Cond.any()))
        assert_true(outcome.is_ok(), "the batch commits: " + String(outcome))
        _ = cells.rev.fetch_add(Int64(outcome.commit().revision.n))
        _raise(cells.done)

    def _deadlock(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var hold = _Hold[Self.wo](
                self.cells,
                Txn()
                .put("q/row", "placed", Cond.any())
                .put("shared", "decided", Cond.any()),
            )
            var claim = List[String]()
            claim.append("q/row")
            var result = store.claim_decide(claim, hold)
            assert_equal(hold.failure, "", "the decision waited for the batch")
            assert_true(result.is_committed(), String(result))
        elif tid == 1:
            _wait_for(Pointer(to=cells.held), "the decision is under way")
            var outcome = store.txn(Txn().put("shared", "batch", Cond.any()))
            assert_true(outcome.is_ok(), "the batch commits: " + String(outcome))
            _raise(cells.done)
        else:
            _wait_for(Pointer(to=cells.held), "the decision is under way")
            _until_waiting(
                self.server[], self.db, 1, "the batch waits for the head at its tail"
            )
            _raise(cells.queued)

    def _stamped(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            var held = store.begin(Txn().put("held", "1", Cond.any()))
            _raise(cells.held)
            _until_waiting(
                self.server[], self.db, 1, "the stamped insert queues on the head"
            )
            assert_false(
                Bool(store.get("w/a")), "it committed past the head"
            )
            var out = held^.commit()
            assert_true(len(out) == 1 and out[0].is_ok(), "the holder commits")
            return
        _wait_for(Pointer(to=cells.held), "the holder holds the head")
        var stamp = _Stamp()
        var result = store.txn_stamped(stamp)
        assert_true(Bool(result), "the stamped transaction built a write")
        assert_true(
            result.value().is_ok(),
            "the stamped insert commits: " + String(result.value()),
        )
        _raise(cells.done)


def _fork(
    scene: Int,
    store: _Db,
    server: TestServer,
    db: String,
    threads: Int,
    mut cells: _Cells,
) raises:
    """Runs `scene` on `threads` threads against `store`."""
    var body = _Scene(
        Pointer(to=store), Pointer(to=server), Pointer(to=cells), scene, db.copy()
    )
    fork_join(body, threads)


def test_writers_queued_behind_the_head_commit_without_a_retry(
    server: TestServer,
) raises:
    """A holds the head with a write in flight (its tail run, its commit held),
    four writers run their bodies and queue behind it, A commits: every writer
    then commits on its first attempt, at a revision of its own, and the store's
    retry counter never moved. Catches a batch that waits for the commit head
    inside a snapshot that predates the wait, so that it is told it could not
    serialize and is run again."""
    var name = String("hq_writers")
    var store = _open(_fresh(server, name))
    var cells = _Cells()
    _fork(_QUEUE, store, server, name, 1 + _WAITERS, cells)
    assert_equal(
        store.retries(),
        UInt64(0),
        "a writer that waited its turn was rolled back and run again",
    )
    assert_equal(len(store.scan_prefix("w/")), _WAITERS)
    assert_equal(
        _revisions(store),
        "1,2,3,4,5",
        "each writer has a revision of its own and the feed has no gap",
    )
    assert_equal(Int(cells.done.load()), _WAITERS)


def test_a_connection_opens_while_a_writer_holds_the_head(
    server: TestServer,
) raises:
    """A holds the head with a write in flight; a read needs a second
    connection, which the pool opens past the holder (the database's lock
    timeout of 3 s is the bound of a failure, which a passing test never
    reaches). Catches a head lock strong enough to stop a pool from growing:
    preparing the statements on the head table needs ROW EXCLUSIVE on it."""
    var name = String("hq_connection")
    var config = _fresh(server, name)
    server.execute(
        name, 'ALTER DATABASE "' + name + '" SET lock_timeout = 3000'
    )
    var store = _open(config)
    var held = store.begin(Txn().put("held", "1", Cond.any()))
    var row = store.get("held")
    assert_false(
        Bool(row), "a new connection opens and reads past the holder"
    )
    var out = held^.commit()
    assert_true(len(out) == 1 and out[0].is_ok(), "A commits")
    assert_true(Bool(store.get("held")), "the row is there once A committed")


def test_a_batch_commits_while_another_transaction_is_under_way(
    server: TestServer,
) raises:
    """While a decision is inside its transaction (it holds the commit head), a
    batch begun on another thread queues on the head, commits after the
    decision at the next revision, and the feed has no gap. Catches a decision
    that does not hold the head while it decides (the batch would take a
    revision under it) and a batch that never commits past a decision."""
    var name = String("lh_batch")
    var store = _open(_fresh(server, name))
    _ = _put(store, "q/row", "queued")
    var cells = _Cells()
    _fork(_BEHIND_DECISION, store, server, name, 3, cells)
    assert_equal(Int(cells.rev.load()), 2, "the decision's tail came first")
    assert_equal(Int(cells.ok.load()), 3, "the batch is at the later revision")
    assert_equal(_revisions(store), "1,2,3", "the feed has no gap")
    var row = store.get("q/row")
    assert_true(Bool(row) and row.value().value == _bytes("taken"))


def test_two_writers_that_need_a_key_absent_do_not_both_write_it(
    server: TestServer,
) raises:
    """A writes `k` on condition it is absent and holds its commit; B, which
    needs `k` absent too, waits on A's reservation rather than judging it
    absent; when A commits, B finds A's row and conflicts at operation 0 on
    `k`, and the value is A's. Catches a reservation that does not block: B
    would overwrite A."""
    var name = String("lh_absent")
    var store = _open(_fresh(server, name))
    var cells = _Cells()
    _fork(_ABSENT, store, server, name, 2, cells)
    assert_equal(Int(cells.ok.load()), 1, "B wrote a key A had written")
    var row = store.get("k")
    assert_true(Bool(row) and row.value().value == _bytes("a"), "A's row")


def test_a_reservation_goes_with_a_transaction_that_rolls_back(
    server: TestServer,
) raises:
    """A reserves `k` and is dropped before it commits; B, waiting on the
    reservation, then finds `k` absent and writes it. Catches a reservation
    that outlives a transaction that rolled back."""
    var name = String("lh_rollback")
    var store = _open(_fresh(server, name))
    var cells = _Cells()
    _fork(_ROLLBACK, store, server, name, 2, cells)
    assert_equal(Int(cells.ok.load()), 1, "B finds the key absent")
    var row = store.get("k")
    assert_true(Bool(row) and row.value().value == _bytes("b"), "B's row")


def test_a_key_left_absent_holds_no_row_after_any_commit(
    server: TestServer,
) raises:
    """Every way a transaction can reserve a key and leave it absent (a failed
    version check, a check of absence with only a counter moved, a put then a
    delete in one batch, a decision that declines after reading the key, a
    delete of a key with no row) leaves no row for it: reads and scans see
    none, and a later write that needs it absent succeeds; the feed holds
    exactly the writes made at consecutive revisions and the head moved by
    their number. Catches a placeholder row that a transaction commits."""
    var name = String("lh_ghost")
    var store = _open(_fresh(server, name))

    var failed = store.txn(Txn().put("ghost/version", "v", Cond.version(Version(5))))
    assert_true(failed.is_err(), "a version check on no row conflicts")

    var first = List[Txn]()
    first.append(Txn().next("ids"))
    first.append(Txn().check("ghost/checked", Cond.absent()))
    var counted = store.apply_batch(first^)
    assert_true(counted[0].is_ok(), "the counter applies")
    assert_equal(len(counted[0].commit().counters), 1)
    assert_equal(Int(counted[0].commit().counters[0]), 1)
    assert_true(counted[1].is_ok(), "the key is absent")

    var second = List[Txn]()
    second.append(Txn().put("ghost/churn", "v", Cond.absent()))
    second.append(Txn().delete("ghost/churn", Cond.any()))
    second.append(Txn().delete("ghost/never", Cond.any()))
    var churn = store.apply_batch(second^)
    var churned = String()
    for i in range(len(churn)):
        assert_true(churn[i].is_ok(), "the churn applies")
        churned += String(Int(churn[i].commit().revision.n)) + ";"
    assert_equal(churned, "1;2;2;", "a put and a delete take two revisions")

    _ = _put(store, "q/row", "queued")
    var decider = _Declines("ghost/decided")
    var claim = List[String]()
    claim.append("q/row")
    var declined = store.claim_decide(claim, decider)
    assert_equal(decider.failure, "")
    assert_true(decider.saw_no_row, "the decision read the key as absent")
    assert_true(declined.is_declined(), String(declined))

    var keys = List[String]()
    keys.append("ghost/version")
    keys.append("ghost/checked")
    keys.append("ghost/churn")
    keys.append("ghost/never")
    keys.append("ghost/decided")
    for i in range(len(keys)):
        assert_equal(
            _raw_rows(server, name, keys[i]), "0", keys[i] + " holds a row"
        )
        assert_false(Bool(store.get(keys[i])), keys[i] + " reads as a row")
        var later = store.txn(Txn().put(keys[i].copy(), "now", Cond.absent()))
        assert_true(
            later.is_ok(),
            "the key is absent for a later writer: " + String(later),
        )
    assert_equal(
        len(store.scan_prefix("ghost/")), 5, "only the later writes are rows"
    )

    var rows = store.changes(Revision.ZERO, 20).rows.copy()
    var events = String()
    for i in range(len(rows)):
        events += (
            String(Int(rows[i].revision.n))
            + " "
            + rows[i].key
            + (" put\n" if rows[i].event.is_put() else " other\n")
        )
    assert_equal(
        events,
        "1 ghost/churn put\n"
        "2 ghost/churn other\n"
        "3 q/row put\n"
        "4 ghost/version put\n"
        "5 ghost/checked put\n"
        "6 ghost/churn put\n"
        "7 ghost/never put\n"
        "8 ghost/decided put\n",
    )
    var head = store.head()
    assert_true(Bool(head) and head.value() == Revision(UInt64(8)))


def test_a_tail_queues_behind_a_writer_that_holds_the_head_from_its_start(
    server: TestServer,
) raises:
    """A writer of the previous release holds the head from its start and has
    moved it, uncommitted; this release's batch runs its body and waits at its
    tail, does not commit past the head, and when the old writer commits takes
    the next revision, so the two never take the same one and the feed has no
    gap. Catches a tail that does not queue with a writer of the previous
    release."""
    var name = String("lh_old")
    var store = _open(_fresh(server, name))
    _ = _put(store, "first", "1")
    var cells = _Cells()
    _fork(_OLD_WRITER, store, server, name, 2, cells)
    assert_equal(Int(cells.rev.load()), 3, "the batch took the next revision")
    assert_equal(_revisions(store), "1,2,3")


def test_a_decided_claim_and_a_batch_that_wait_on_each_other_both_commit(
    server: TestServer,
) raises:
    """The decision holds the head while it decides, a batch whose body locked
    `shared` waits for the head at its tail, and the decision's transaction then
    writes `shared`: the server finds the deadlock and rolls one of the two
    back, the store runs that one again (once: the retry count is 1), and both
    commit. Catches a decision and a batch that wait on each other for good, or
    a deadlock victim that is not run again."""
    var name = String("lh_deadlock")
    var store = _open(_fresh(server, name))
    _ = _put(store, "q/row", "queued")
    _ = _put(store, "shared", "0")
    var cells = _Cells()
    _fork(_DEADLOCK, store, server, name, 3, cells)
    assert_equal(store.retries(), UInt64(1), "one of the two was run again, once")
    var row = store.get("q/row")
    assert_true(Bool(row) and row.value().value == _bytes("placed"))
    assert_equal(Int(cells.done.load()), 1, "the batch finished")


def test_a_stamped_insert_waits_for_a_holder_of_the_commit_head(
    server: TestServer,
) raises:
    """With another transaction holding the commit head, a stamped insert
    waits, is not visible, and commits once the holder commits. Catches a
    stamped insert that does not take the commit head the way every writer
    does."""
    var name = String("st_stamped")
    var store = _open(_fresh(server, name))
    var cells = _Cells()
    _fork(_STAMPED, store, server, name, 2, cells)
    assert_true(Bool(store.get("w/a")), "the stamped insert committed")
    assert_equal(Int(cells.done.load()), 1)


def main() raises:
    var server = TestServer.start()
    test_writers_queued_behind_the_head_commit_without_a_retry(server)
    test_a_connection_opens_while_a_writer_holds_the_head(server)
    test_a_batch_commits_while_another_transaction_is_under_way(server)
    test_two_writers_that_need_a_key_absent_do_not_both_write_it(server)
    test_a_reservation_goes_with_a_transaction_that_rolls_back(server)
    test_a_key_left_absent_holds_no_row_after_any_commit(server)
    test_a_tail_queues_behind_a_writer_that_holds_the_head_from_its_start(server)
    test_a_decided_claim_and_a_batch_that_wait_on_each_other_both_commit(server)
    test_a_stamped_insert_waits_for_a_holder_of_the_commit_head(server)
    print("test_postgres_concurrency: PASS")
