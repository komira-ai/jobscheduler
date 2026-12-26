# =============================================================================
# test_postgres_faults.mojo: the Postgres store when the server or the
# connection fails under it, and when the session limits of `Timeouts` end a
# call: a backend the server killed, a connection the server refuses for a
# role's limit, a pool all in use, a statement the server ends at its limit,
# tables dropped under the store. Each fault is made on a real server (the
# test server of js_state_testdb), by terminating a backend, by a role's
# settings, or by a second transaction held at its commit.
#
# The ported tests of crates/js-state/tests/postgres_faults.rs
# (`a_session_the_server_killed_is_replaced_once_and_the_call_succeeds`,
# `a_transaction_whose_connection_dies_rolls_back_and_is_not_run_again`,
# `a_held_transaction_dropped_after_its_connection_died_does_not_poison_the_
# store`, `a_pool_of_two_opens_a_second_connection_and_makes_a_third_call_
# wait`, `a_connection_the_server_refuses_does_not_take_a_pool_slot`,
# `a_store_whose_tables_were_dropped_fails_its_calls_and_recovers_when_they_
# return`) and of crates/js-state/tests/postgres_late_head.rs
# (`a_call_with_no_connection_free_is_unavailable`,
# `a_statement_ended_at_its_limit_is_unavailable`).
#
# Differences from the Rust tests:
# - One test server serves the whole file; each test makes a database and a
#   schema of its own, and names the store's sessions with the schema's name
#   (the application name) so the server's view of them can be counted.
# - Rust counts reconnects with a hook that runs as the new connection is
#   made; this store has `reconnects()`. With no hook, the kill that the Rust
#   `a_second_loss_on_the_new_connection_is_disconnected` makes on the new
#   connection cannot be placed between the loss and the retry, so that test
#   and the clock test that uses the same hook are not ported; the single
#   loss is covered by the first test, a whole batch run again by the second.
# - The Rust held row (`SELECT ... FOR UPDATE` on a client of its own) is a
#   `Pending` of the store: a transaction held at its commit blocks every
#   other writer at the commit head, and that is the lock the limits end.
# - The lock_timeout of the Rust URL (`options=-c lock_timeout=...`) is set
#   with `ALTER ROLE ... IN DATABASE ... SET lock_timeout` on the test's own
#   database, since the URL here takes no `options`.
# - The waits are loops bounded by a count of polls, never by a time that a
#   test asserts on. A call that must wait on the pool has the pool's
#   checkout limit as its bound.
# - Not ported: the clock and the second-loss tests (above), the TLS faults
#   (postgres_faults/tls.rs, a TLS-capable server is out of the test
#   server), the reap, commit-refused, write-nothing and slot-wait tests (not
#   faults of the connection, covered with the statement tests of the store),
#   and the open-retry tests, whose helper is a Rust test helper.
# =============================================================================

from std.memory import Pointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from atomic_alias import AtomicI32
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import Cond, StoreError, Txn
from js_state.postgres import (
    PostgresConfig,
    PostgresStore,
    Pending,
    Timeouts,
)
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer

comptime _Pg = PostgresStore[ManualClock]

# A wait on a condition of the server ends after this many polls (a lost
# wake-up fails the test; no test asserts on how long a wait took).
comptime _POLLS = 12_000
comptime _POLL_S = 0.005

comptime _ROLE_PASSWORD = "role-throwaway"


def _config(server: TestServer, db: String, schema: String) raises -> PostgresConfig:
    """The configuration of the schema `schema` of database `db`, its
    sessions named `schema` on the server, with the tables made as the
    installer would make them."""
    var config = PostgresConfig.parse(server.config_url(db))
    config = config^.with_schema(schema)
    config = config^.with_application_name(schema)
    _ = apply(config.copy(), embedded(), latest())
    return config^


def _fresh(server: TestServer, db: String) raises:
    """A new, empty database `db`."""
    server.create_database(db)


def _kill(server: TestServer, db: String, app: String) raises:
    """Terminates every connection named `app`, each waited for until its
    backend has exited (the timeout argument of `pg_terminate_backend`)."""
    server.execute(
        db,
        "SELECT pg_terminate_backend(pid, 60000) FROM pg_stat_activity"
        " WHERE application_name = '" + app + "' AND pid <> pg_backend_pid()",
    )


def _count(server: TestServer, db: String, where_: String) raises -> Int:
    """How many connections the server has that match `where_`."""
    var rows = server.column(
        db, "SELECT count(*) FROM pg_stat_activity WHERE " + where_
    )
    return Int(rows[0])


def _named(app: String) -> String:
    """The condition of the connections named `app`."""
    return "application_name = '" + app + "'"


def _until(server: TestServer, db: String, what: String, where_: String, want: Int) raises:
    """Polls until the server has `want` connections matching `where_`; fails
    after a bound of polls."""
    for _ in range(_POLLS):
        if _count(server, db, where_) == want:
            return
        sleep(_POLL_S)
    raise Error(what + ": never happened")


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _put(key: String) -> Txn:
    """An unconditional put of `key`."""
    return Txn().put(key, "v", Cond.any())


def _commit_put(store: _Pg, key: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(_put(key))
    assert_true(outcome.is_ok(), "a put of " + key + " commits: " + String(outcome))


def _has(store: _Pg, key: String) raises -> Bool:
    """Whether `key` holds a live row."""
    var row = store.get(key)
    if row:
        return True
    return False


def _get_error(store: _Pg, key: String) -> Optional[StoreError]:
    """The error of reading `key`, or None when the read worked."""
    try:
        _ = store.get(key)
    except e:
        return Optional[StoreError](e.copy())
    return None


def _commit_error(var pending: Pending) -> Optional[StoreError]:
    """The error of committing `pending`, or None when it committed."""
    try:
        _ = pending^.commit()
    except e:
        return Optional[StoreError](e.copy())
    return None


def test_a_session_the_server_killed_is_replaced_once_and_the_call_succeeds(
    server: TestServer,
) raises:
    """After the server kills the store's connections, a read and a write each
    succeed, and only the first reconnects: the new connection serves the
    next call; a second kill is one more reconnect. Catches a pool that keeps
    a session the server killed (every call after fails), a call that meets
    the dead session and fails instead of running once more on a new
    connection, and a reconnect that runs more than once."""
    var db = String("faults_killed")
    _fresh(server, db)
    var config = _config(server, db, "s_killed").with_max_connections(2)
    var store = _Pg.open(config.copy())
    _commit_put(store, "k")
    _kill(server, db, "s_killed")
    assert_true(_has(store, "k"), "the read runs again on a new connection")
    assert_equal(store.reconnects(), UInt64(1))
    _commit_put(store, "k2")
    assert_equal(
        store.reconnects(), UInt64(1), "the new connection serves the next call"
    )

    _kill(server, db, "s_killed")
    _commit_put(store, "after")
    assert_equal(store.reconnects(), UInt64(2))
    assert_true(_has(store, "after"), "the write that reconnected is there")


def test_a_batch_after_the_kill_runs_again_whole_on_the_new_connection(
    server: TestServer,
) raises:
    """A batch of two writes met by a dead session runs again on one new
    connection and commits both writes, with one reconnect. Catches a retry
    that applies only part of the batch or reports the lost connection to a
    caller who could have been served."""
    var db = String("faults_batch")
    _fresh(server, db)
    var store = _Pg.open(_config(server, db, "s_batch"))
    _commit_put(store, "k")
    _kill(server, db, "s_batch")
    var batch = List[Txn]()
    batch.append(_put("one"))
    batch.append(_put("two"))
    var outcomes = store.apply_batch(batch^)
    assert_equal(len(outcomes), 2)
    assert_true(outcomes[0].is_ok() and outcomes[1].is_ok(), "both commit")
    assert_equal(store.reconnects(), UInt64(1))
    assert_true(_has(store, "one") and _has(store, "two"), "both are written")


def test_a_transaction_whose_connection_dies_rolls_back_and_is_not_run_again(
    server: TestServer,
) raises:
    """A transaction held at its commit whose connection the server killed
    fails its commit as disconnected, is not run again (no reconnect), leaves
    no row of its two writes, and the store takes the next write. Catches a
    commit whose connection died taken for a success, reported as anything but
    a lost connection, or run again on a new connection (it may have
    happened, and a second run could apply it twice)."""
    var db = String("faults_commit")
    _fresh(server, db)
    var store = _Pg.open(_config(server, db, "s_commit"))
    var both = Txn().put("a", "v", Cond.any()).put("b", "v", Cond.absent())
    var pending = store.begin(both^)
    _kill(server, db, "s_commit")
    var lost = _commit_error(pending^)
    assert_true(Bool(lost), "the lost commit is an error")
    assert_true(
        lost.value().is_disconnected(),
        "the lost commit is Disconnected: " + String(lost.value()),
    )
    assert_equal(store.reconnects(), UInt64(0), "the transaction was not run again")
    assert_false(_has(store, "a"), "no partial write")
    assert_false(_has(store, "b"), "no partial write")
    _commit_put(store, "after")


def test_a_held_transaction_dropped_after_its_connection_died_does_not_poison_the_store(
    server: TestServer,
) raises:
    """A transaction held at its commit is dropped after the server killed its
    connection: the drop neither crashes nor hangs, the store takes a write
    afterwards, and the dropped write is not there. Catches a transaction left
    open on a dead session that breaks the pool."""
    var db = String("faults_drop")
    _fresh(server, db)
    var store = _Pg.open(_config(server, db, "s_drop"))
    var pending = store.begin(_put("k"))
    _kill(server, db, "s_drop")
    _ = pending^
    _commit_put(store, "after")
    assert_false(_has(store, "k"), "the dropped transaction wrote nothing")


struct _Cells(Movable):
    """What the threads tell each other: the held transaction is begun, the
    third call is about to start."""

    var held: AtomicI32
    var third: AtomicI32

    def __init__(out self):
        self.held = AtomicI32(Int32(0))
        self.third = AtomicI32(Int32(0))


def _spin[o: Origin[mut=True]](flag: Pointer[AtomicI32, o], what: String) raises:
    """Polls until `flag` is set; fails after a bound of polls. The flag is
    read through a pointer on every poll: a reference argument may be read
    once for the whole loop, and the other thread's store never seen."""
    for _ in range(_POLLS):
        if flag[].load() != Int32(0):
            return
        sleep(_POLL_S)
    raise Error(what + ": never happened")


struct _PoolRun[so: Origin[mut=False], to: Origin[mut=False], wo: Origin[mut=True]](
    ForkJoinBody
):
    """Three calls on a store of two connections. Thread 1 holds a
    transaction at its commit, waits until thread 0's write queues behind it
    on the commit head and the server shows two connections, lets thread 2's
    read start, then commits. Thread 2 reads once thread 0 is queued, with no
    session free for it."""

    var store: Pointer[_Pg, Self.so]
    var server: Pointer[TestServer, Self.to]
    var cells: Pointer[_Cells, Self.wo]
    var db: String
    var app: String

    def __init__(
        out self,
        store: Pointer[_Pg, Self.so],
        server: Pointer[TestServer, Self.to],
        cells: Pointer[_Cells, Self.wo],
        db: String,
        app: String,
    ):
        self.store = store
        self.server = server
        self.cells = cells
        self.db = db
        self.app = app

    def run(self, tid: Int) raises:
        ref store = self.store[]
        ref server = self.server[]
        ref cells = self.cells[]
        var queued = _named(self.app) + " AND wait_event_type = 'Lock'"
        if tid == 0:
            _spin(Pointer(to=cells.held), "the held transaction")
            _commit_put(store, "second")
        elif tid == 1:
            var pending = store.begin(_put("held"))
            cells.held.store(Int32(1))
            _until(server, self.db, "the second call queued on the commit head", queued, 1)
            assert_equal(
                _count(server, self.db, _named(self.app)),
                2,
                "the pool grew to two",
            )
            _spin(Pointer(to=cells.third), "the third call")
            _ = pending^.commit()
        else:
            _spin(Pointer(to=cells.held), "the held transaction")
            _until(server, self.db, "the second call queued on the commit head", queued, 1)
            cells.third.store(Int32(1))
            _ = store.get("held")


def test_a_pool_of_two_opens_a_second_connection_and_makes_a_third_call_wait(
    server: TestServer,
) raises:
    """With the one session held by a commit in progress, a second call opens
    the second connection and queues on the commit head, and a third call has
    no session to take and gets one when the commit returns it; the server
    never shows more than two connections. Catches a pool that grows past its
    size or does not wake a waiter."""
    var db = String("faults_pool")
    _fresh(server, db)
    var config = _config(server, db, "s_pool").with_max_connections(2)
    var store = _Pg.open(config^)
    var cells = _Cells()
    var body = _PoolRun(Pointer(to=store), Pointer(to=server), Pointer(to=cells), db, String("s_pool"))
    fork_join(body, 3)
    assert_equal(
        _count(server, db, _named("s_pool")), 2, "never more than two"
    )
    assert_true(_has(store, "held") and _has(store, "second"), "both commit")


struct _RefusedRun[so: Origin[mut=False], to: Origin[mut=False], wo: Origin[mut=True]](
    ForkJoinBody
):
    """On a role with two connections and a pool of three: thread 1 holds a
    transaction at its commit and, once thread 0's write queues behind it,
    makes two reads that each need a third connection and must be refused by
    the server; then it commits."""

    var store: Pointer[_Pg, Self.so]
    var server: Pointer[TestServer, Self.to]
    var cells: Pointer[_Cells, Self.wo]
    var db: String

    def __init__(
        out self,
        store: Pointer[_Pg, Self.so],
        server: Pointer[TestServer, Self.to],
        cells: Pointer[_Cells, Self.wo],
        db: String,
    ):
        self.store = store
        self.server = server
        self.cells = cells
        self.db = db

    def run(self, tid: Int) raises:
        ref store = self.store[]
        ref cells = self.cells[]
        if tid == 0:
            _spin(Pointer(to=cells.held), "the held transaction")
            _commit_put(store, "second")
            return
        var pending = store.begin(_put("held"))
        cells.held.store(Int32(1))
        _until(
            self.server[],
            self.db,
            "the second call queued on the commit head",
            _named("s_refused") + " AND wait_event_type = 'Lock'",
            1,
        )
        for _ in range(2):
            var refused = _get_error(store, "held")
            assert_true(Bool(refused), "a third connection is over the role's limit")
            var error = refused.value().copy()
            assert_true(error.is_failed(), "refused as a failure: " + String(error))
            assert_true(
                "too many connections" in error.message,
                "the server's words: " + error.message,
            )
        _ = pending^.commit()


def _open_when_the_slot_is_free(config: PostgresConfig) raises -> _Pg:
    """Opens the store again while the server refuses it for the role's limit
    (SQLSTATE 53300): a client that dropped its connection has only said
    goodbye, and the server frees the role's slot a moment later. Any other
    error is raised at once; the bound is a count of polls."""
    for _ in range(_POLLS):
        try:
            return _Pg.open(config.copy())
        except e:
            if "SQLSTATE 53300" not in e.message:
                raise Error("opens: " + String(e))
        sleep(_POLL_S)
    raise Error("still refused after the bound of polls")


def test_a_connection_the_server_refuses_does_not_take_a_pool_slot(
    server: TestServer,
) raises:
    """With a role limited to two connections and a pool of three, the third
    connection is refused twice running, both times as a failure in the
    server's words, and the writer queued behind the held transaction still
    commits and the store reads afterwards. Catches a failed attempt to open a
    pooled connection that leaves the pool counting it."""
    var db = String("faults_refused")
    _fresh(server, db)
    server.execute(
        db,
        "CREATE ROLE kbf_fault_pool LOGIN CONNECTION LIMIT 2 PASSWORD '"
        + _ROLE_PASSWORD
        + "'; GRANT CREATE ON DATABASE " + db + " TO kbf_fault_pool",
    )
    var url = (
        String("postgres://kbf_fault_pool:")
        + _ROLE_PASSWORD
        + "@127.0.0.1:"
        + String(Int(server.port))
        + "/"
        + db
        + "?sslmode=disable"
    )
    var config = PostgresConfig.parse(url)
    config = config^.with_schema("s_refused")
    config = config^.with_application_name("s_refused")
    _ = apply(config.copy(), embedded(), latest())
    _until(server, db, "the installer's backends to exit", "usename = 'kbf_fault_pool'", 0)
    config = config^.with_max_connections(3)
    var store = _open_when_the_slot_is_free(config)
    var cells = _Cells()
    var body = _RefusedRun(Pointer(to=store), Pointer(to=server), Pointer(to=cells), db)
    fork_join(body, 2)
    assert_true(_has(store, "held"), "the held transaction committed")
    assert_true(_has(store, "second"), "the queued writer committed")


def test_a_store_whose_tables_were_dropped_fails_its_calls_and_recovers_when_they_return(
    server: TestServer,
) raises:
    """With the schema dropped under a store of two connections, three calls
    each fail as a failure with the server's words, not a hang; once the
    installer's step has made the tables again the store writes and reads.
    Catches a store that hangs or hands out a half-prepared session on
    dropped tables, and failed connection attempts that leave a slot taken (a
    pool of two would block for good on a leaked slot)."""
    var db = String("faults_dropped")
    _fresh(server, db)
    var config = _config(server, db, "s_dropped").with_max_connections(2)
    var store = _Pg.open(config.copy())
    assert_equal(store.config().schema(), "s_dropped")
    _kill(server, db, "s_dropped")
    server.execute(db, "DROP SCHEMA s_dropped CASCADE")
    for _ in range(3):
        var said = _get_error(store, "k")
        assert_true(Bool(said), "a call on dropped tables fails")
        var error = said.value().copy()
        assert_true(error.is_failed(), "a failure: " + String(error))
        assert_true(error.message.byte_length() > 0, "the failure says why")
    _ = apply(config.copy(), embedded(), latest())
    _commit_put(store, "k")
    assert_true(_has(store, "k"), "the store recovered")


def test_a_call_with_no_connection_free_is_unavailable(server: TestServer) raises:
    """With the store's only connection held by a transaction and no wait
    allowed, a read fails at once as unavailable, with the exact text, and the
    read works when the connection is back. Catches a checkout that waits for
    ever when the pool has nothing free."""
    var db = String("faults_busy")
    _fresh(server, db)
    var no_wait = Timeouts.default()
    no_wait.checkout = UInt64(0)
    var config = _config(server, db, "s_busy").with_max_connections(1)
    config = config^.with_timeouts(no_wait)
    var store = _Pg.open(config^)
    var held = store.begin(Txn().put("held", "1", Cond.any()))
    var busy = _get_error(store, "held")
    assert_true(Bool(busy), "the read has no connection")
    assert_equal(
        busy.value(),
        StoreError.unavailable(
            "every one of the store's 1 connections stayed in use for 0ns"
        ),
    )
    assert_equal(
        String(busy.value()),
        "state store busy: every one of the store's 1 connections stayed in use for 0ns",
    )
    _ = held^.commit()
    assert_true(_has(store, "held"), "the connection is back")


def _ended_at_its_limit(
    server: TestServer, db: String, schema: String, timeouts: Timeouts, code: String
) raises:
    """A write on a commit head another transaction holds waits past the
    limit and is unavailable, its text ending in `(SQLSTATE <code>)`; it wrote
    nothing; the same write commits once the head is free; it was not run
    again."""
    var config = _config(server, db, schema).with_timeouts(timeouts.copy())
    var store = _Pg.open(config^)
    _commit_put(store, "k")
    var holder = store.begin(Txn().put("k", "held", Cond.any()))
    var refused = _txn_error(store, "k")
    assert_true(Bool(refused), "the write waits past the limit")
    var error = refused.value().copy()
    assert_true(error.is_unavailable(), "not unavailable (" + code + "): " + String(error))
    assert_true(
        error.message.endswith("(SQLSTATE " + code + ")"),
        "the text names the state: " + error.message,
    )
    var row = store.get("k")
    assert_true(Bool(row), "the row is there")
    assert_equal(row.value().value, _bytes("v"), "the refused write wrote nothing")
    _ = holder^.commit()
    _commit_put(store, "k")
    assert_equal(store.retries(), UInt64(0), "a statement past its limit is not run again")


def _txn_error(store: _Pg, key: String) -> Optional[StoreError]:
    """The error of an unconditional put of `key`, or None when it worked."""
    try:
        _ = store.txn(Txn().put(key, "after", Cond.any()))
    except e:
        return Optional[StoreError](e.copy())
    return None


def test_a_statement_ended_at_the_statement_timeout_is_unavailable(
    server: TestServer,
) raises:
    """A write that waits past the store's statement timeout (200 ms) is
    ended by the server with SQLSTATE 57014 and is unavailable, not a
    failure of the store. Catches a statement the server ends at its limit
    reported as a failure, written anyway, or run again."""
    var db = String("faults_stmt")
    _fresh(server, db)
    var short = Timeouts.default()
    short.statement = Optional[UInt64](UInt64(200_000_000))
    _ended_at_its_limit(server, db, "s_stmt", short, "57014")


def test_a_statement_ended_at_the_lock_timeout_is_unavailable(
    server: TestServer,
) raises:
    """A write that waits past the lock timeout the role has in this database
    is ended by the server with SQLSTATE 55P03 and is unavailable. Catches a
    lock timeout reported as a failure of the store."""
    var db = String("faults_lock")
    _fresh(server, db)
    server.execute(
        db,
        "ALTER ROLE postgres IN DATABASE " + db + " SET lock_timeout = '300ms'",
    )
    _ended_at_its_limit(server, db, "s_lock", Timeouts.default(), "55P03")


def test_the_session_limits_of_timeouts_reach_the_server(server: TestServer) raises:
    """The statement timeout reaches the server (a write that waits is ended
    at it, above; one that does not wait commits under it), and the
    idle-in-transaction timeout (200 ms) does too: a transaction held at its
    commit is idle in transaction, the server ends its connection (the test
    waits until the server shows no such session, a condition), and the
    commit is a lost connection with nothing written. Catches session limits
    that are built and never sent."""
    var db = String("faults_limits")
    _fresh(server, db)
    var limits = Timeouts.default()
    limits.statement = Optional[UInt64](UInt64(200_000_000))
    limits.idle_in_transaction = Optional[UInt64](UInt64(200_000_000))
    var config = _config(server, db, "s_limits").with_timeouts(limits^)
    var store = _Pg.open(config^)
    _commit_put(store, "under")
    var idle = _named("s_limits") + " AND state = 'idle in transaction'"
    var pending = store.begin(_put("never"))
    _until(server, db, "the held transaction to be idle", idle, 1)
    _until(server, db, "the server to end the idle transaction", idle, 0)
    var lost = _commit_error(pending^)
    assert_true(Bool(lost), "the commit of an ended transaction fails")
    assert_true(
        lost.value().is_disconnected(),
        "a lost connection: " + String(lost.value()),
    )
    assert_false(_has(store, "never"), "nothing was written")
    _commit_put(store, "again")


def test_the_session_sql_of_timeouts_is_in_milliseconds_and_zero_for_none() raises:
    """The statement and idle-in-transaction limits are written as the SET
    statements in whole milliseconds, a limit under a millisecond as 1, and no
    limit as 0. Catches a unit mistaken or a none that sets a limit of 1."""
    var t = Timeouts.default()
    t.statement = Optional[UInt64](UInt64(200_000_000))
    t.idle_in_transaction = Optional[UInt64](UInt64(1_500_000_000))
    assert_equal(
        t.session_sql(),
        "SET statement_timeout = 200; SET idle_in_transaction_session_timeout = 1500",
    )
    t.statement = Optional[UInt64](UInt64(10))
    t.idle_in_transaction = None
    assert_equal(
        t.session_sql(),
        "SET statement_timeout = 1; SET idle_in_transaction_session_timeout = 0",
    )
    assert_equal(
        Timeouts.default().session_sql(),
        "SET statement_timeout = 30000; SET idle_in_transaction_session_timeout = 60000",
    )


def main() raises:
    var server = TestServer.start()
    test_a_session_the_server_killed_is_replaced_once_and_the_call_succeeds(server)
    test_a_batch_after_the_kill_runs_again_whole_on_the_new_connection(server)
    test_a_transaction_whose_connection_dies_rolls_back_and_is_not_run_again(server)
    test_a_held_transaction_dropped_after_its_connection_died_does_not_poison_the_store(server)
    test_a_pool_of_two_opens_a_second_connection_and_makes_a_third_call_wait(server)
    test_a_connection_the_server_refuses_does_not_take_a_pool_slot(server)
    test_a_store_whose_tables_were_dropped_fails_its_calls_and_recovers_when_they_return(server)
    test_a_call_with_no_connection_free_is_unavailable(server)
    test_a_statement_ended_at_the_statement_timeout_is_unavailable(server)
    test_a_statement_ended_at_the_lock_timeout_is_unavailable(server)
    test_the_session_limits_of_timeouts_reach_the_server(server)
    test_the_session_sql_of_timeouts_is_in_milliseconds_and_zero_for_none()
    print("test_postgres_faults: PASS")
