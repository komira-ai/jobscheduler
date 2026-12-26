# =============================================================================
# test_postgres_store.mojo: what the Postgres store promises that is Postgres's
# own, against a real server: the refusal of a server that does not flush
# commits, expiry by the database's clock, a batch as one database transaction,
# reap and no-write transactions, a refused commit, the clock after a killed
# connection, the statement counts and stored rows of a transaction, and decided
# claims and the head.
#
# The ported tests of crates/js-state/tests/postgres_conformance.rs
# (`a_server_that_does_not_flush_commits_is_refused`,
# `the_database_clock_judges_expiry`, `a_batch_is_one_database_transaction`),
# crates/js-state/tests/postgres_faults.rs (`a_reap_answers_what_it_deleted`,
# `a_transaction_that_writes_nothing_commits_at_the_head_and_adds_no_feed_row`,
# `a_commit_the_server_refuses_is_an_error_and_the_session_is_kept`, and the
# clock part of `the_clock_of_a_store_whose_database_is_gone_is_an_error_not_
# the_epoch`), crates/js-state/tests/claim_decide.rs (the Postgres tests:
# `postgres_decides_claims`, `postgres_tells_its_head_across_handles`,
# `a_row_another_transaction_holds_is_held_not_waited_for`,
# `writers_racing_for_one_row_place_it_once`,
# `writers_deciding_on_a_count_never_pass_it`,
# `a_decision_sees_the_rows_its_own_transaction_holds_in_a_scan`,
# `a_decision_whose_read_fails_fails_the_call`,
# `the_head_of_a_sequence_store_is_unknown`) and the first two tests of
# crates/js-state/tests/postgres_stamped.rs (the statement counts and the rows).
#
# Differences from the Rust tests:
# - One test server is started in `main` and one database made on it; every
#   test makes a schema of its own in that database (the installer's step,
#   `apply` of the embedded migrations), and the schemas are not dropped one by
#   one. The synchronous_commit test makes a database per setting, because the
#   Mojo client refuses `options=` in the URL: the setting is made with
#   `ALTER DATABASE ... SET` instead.
# - A decision is a `ClaimDecider` struct; `decide` does not raise, so a failed
#   read inside it is kept in the struct and each test asserts it.
# - The row another session holds is held by a komira `PgConnection` of the
#   test, and let go by `COMMIT`.
# - The racing writers are `fork_join` threads, each opening a store of its own;
#   a failure in a thread is raised after the join.
# - The clock test has no reconnect hook: it ends the store's connections and
#   reads that the clock reads again after one reconnect, not that a second
#   loss is `Disconnected`.
# - Not here: `claim` (not in this step's API), the faults that need a role's
#   connection limit, a reconnect hook or the TLS module (test_postgres_faults),
#   the stamped insert behind the commit head (test_postgres_concurrency), the
#   open refusals of a missing, old or new schema (test_postgres_schema), and
#   the golden file `postgres_rows.sql`.
# =============================================================================

from std.memory import Pointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from atomic_alias import AtomicI64
from clock import ManualClock
from db_postgres.wire.connection import PgConnection
from fork_join import ForkJoinBody, fork_join

from js_state import (
    Claim,
    ClaimDecider,
    Cond,
    Revision,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    TxnRead,
)
from js_state.postgres import Flaw, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer

comptime _Pg = PostgresStore[ManualClock]
comptime BRT = BlockingRuntime[NoopSink]

# The database every schema of this program is made in.
comptime _DB = "state_test"
comptime _SEC = UInt64(1_000_000_000)


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _config(server: TestServer, schema: String) raises -> PostgresConfig:
    """A configuration of `schema` in the shared database, whose connections
    are named `schema`."""
    return (
        PostgresConfig.parse(server.config_url(_DB))
        .with_schema(schema)
        .with_application_name(schema)
    )


def _fresh(server: TestServer, schema: String) raises -> PostgresConfig:
    """`_config`, with the schema made by the installer's step."""
    var config = _config(server, schema)
    _ = apply(config, embedded(), latest())
    return config^


def _open(config: PostgresConfig) raises -> _Pg:
    """A store on `config`, on the database's clock."""
    return _Pg.open(config.copy())


def _refusal(config: PostgresConfig) raises -> StoreError:
    """What the open of `config` is refused with; the test fails when the
    store opens."""
    try:
        var store = _Pg.open(config.copy())
        _ = store^
    except e:
        return e.copy()
    raise Error("the store opened where it should be refused")


def _put(store: _Pg, key: String, value: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + key)


def _holds(store: _Pg, key: String, text: String) raises -> Bool:
    """Whether `key` holds a live row whose value is `text`."""
    var row = store.get(key)
    if not row:
        return False
    return row.value().value == _bytes(text)


def _absent(store: _Pg, key: String) raises -> Bool:
    """Whether `key` holds no live row."""
    return not store.get(key)


def _join(lines: List[String]) -> String:
    """`lines` one to a line, so a mismatch prints whole."""
    var out = String()
    for i in range(len(lines)):
        out += lines[i] + "\n"
    return out^


def _kv_rows(server: TestServer, schema: String) raises -> String:
    """Every `kv` row of `schema` in key order as `key|value hex|version|
    expiry or -`."""
    return _join(
        server.column(
            _DB,
            "SELECT key || '|' || encode(value, 'hex') || '|' || version::text"
            " || '|' || coalesce(expires_us::text, '-') FROM "
            + schema
            + ".kv ORDER BY key",
        )
    )


def _feed_rows(server: TestServer, schema: String) raises -> String:
    """Every `feed` row of `schema` in revision order as `rev|key|kind|value
    hex or -`."""
    return _join(
        server.column(
            _DB,
            "SELECT rev::text || '|' || key || '|' || kind::text || '|' ||"
            " coalesce(encode(value, 'hex'), '-') FROM "
            + schema
            + ".feed ORDER BY rev",
        )
    )


def _terminate(server: TestServer, app: String) raises -> Int:
    """Ends every backend named `app` and waits until each has exited; how
    many it ended."""
    var ended = server.column(
        _DB,
        "SELECT pg_terminate_backend(pid, 60000)::text FROM pg_stat_activity"
        " WHERE application_name = '"
        + app
        + "' AND pid <> pg_backend_pid()",
    )
    return len(ended)


# ---- deciders ---------------------------------------------------------------


struct _Place(ClaimDecider):
    """Moves the claimed `<key>` row to `placed` when it still reads `queued`,
    and books it under `<prefix><key>`, as a placement does; it reads the rows
    of the prefix beside it."""

    var key: String
    var prefix: String
    var seen: Int
    var failure: String

    def __init__(out self, key: String, prefix: String):
        self.key = key
        self.prefix = prefix
        self.seen = 0
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            var row = view.get(self.key)
            if not row:
                return None
            var current = row.value().copy()
            if current.value != _bytes("queued"):
                return None
            self.seen = len(view.scan_prefix(self.prefix))
            return Optional[Txn](
                Txn()
                .put(self.key, String("placed"), Cond.version(current.version))
                .put(self.prefix + self.key, String("1"), Cond.absent())
            )
        except e:
            self.failure = String(e)
            return None


struct _Fixed(ClaimDecider):
    """Decides on a fixed transaction without reading, or on nothing, and says
    whether it was asked."""

    var txn: Optional[Txn]
    var asked: Bool

    def __init__(out self, var txn: Optional[Txn]):
        self.txn = txn^
        self.asked = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        self.asked = True
        return self.txn.copy()


struct _Count(ClaimDecider):
    """Books `on/<n>` only while fewer than three rows are booked under
    `on/`, counting them in its own transaction."""

    var n: Int
    var failure: String

    def __init__(out self, n: Int):
        self.n = n
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            if len(view.scan_prefix("on/")) >= 3:
                return None
            return Optional[Txn](
                Txn().put(String("on/") + String(self.n), String("1"), Cond.any())
            )
        except e:
            self.failure = String(e)
            return None


struct _Sees(ClaimDecider):
    """Reads an absent key, a present one and the rows under `q/`, and
    declines."""

    var absent_is_none: Bool
    var other_is_some: Bool
    var scanned: List[String]
    var failure: String

    def __init__(out self):
        self.absent_is_none = False
        self.other_is_some = False
        self.scanned = List[String]()
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            self.absent_is_none = not view.get("q/none")
            self.other_is_some = Bool(view.get("q/b"))
            for entry in view.scan_prefix("q/"):
                self.scanned.append(entry.key.copy())
        except e:
            self.failure = String(e)
        return None


struct _BadScan(ClaimDecider):
    """Scans a prefix the server cannot be asked for (a NUL byte is not text),
    then decides to write anyway."""

    var scan_failed: Bool

    def __init__(out self):
        self.scan_failed = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            _ = view.scan_prefix(String("bad") + chr(0) + "prefix")
        except:
            self.scan_failed = True
        return Optional[Txn](Txn().put("never", "1", Cond.any()))


struct _Build(TxnBuilder):
    """Builds one fixed transaction whatever the clock reads."""

    var txn: Txn

    def __init__(out self, var txn: Txn):
        self.txn = txn^

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        return Optional[Txn](self.txn.copy())


def _place(
    store: _Pg, key: String, prefix: String, mut seen: Int
) raises -> Claim:
    """Claims `key` and places it by `_Place`; `seen` is the rows the decision
    read under `prefix`."""
    var decider = _Place(key, prefix)
    var claim = List[String]()
    claim.append(key.copy())
    var outcome = store.claim_decide(claim, decider)
    assert_equal(decider.failure, "", "the decision's reads succeeded")
    seen = decider.seen
    return outcome^


# ---- threads ----------------------------------------------------------------


struct _Tally(Movable):
    """What the threads of a race count."""

    var committed: AtomicI64

    def __init__(out self):
        self.committed = AtomicI64(Int64(0))


struct _PlaceRace[wo: Origin[mut=True]](ForkJoinBody):
    """Each thread opens a store of its own and places `q/a`."""

    var config: PostgresConfig
    var tally: Pointer[_Tally, Self.wo]

    def __init__(out self, var config: PostgresConfig, tally: Pointer[_Tally, Self.wo]):
        self.config = config^
        self.tally = tally

    def run(self, tid: Int) raises:
        var store = _open(self.config)
        var seen = 0
        var outcome = _place(store, "q/a", "on/", seen)
        if outcome.is_committed():
            _ = self.tally[].committed.fetch_add(Int64(1))


struct _CountRace[wo: Origin[mut=True]](ForkJoinBody):
    """Each thread opens a store of its own and decides on `q/<tid>` by the
    count of booked rows."""

    var config: PostgresConfig
    var tally: Pointer[_Tally, Self.wo]

    def __init__(out self, var config: PostgresConfig, tally: Pointer[_Tally, Self.wo]):
        self.config = config^
        self.tally = tally

    def run(self, tid: Int) raises:
        var store = _open(self.config)
        var decider = _Count(tid)
        var claim = List[String]()
        claim.append(String("q/") + String(tid))
        var outcome = store.claim_decide(claim, decider)
        if decider.failure != "":
            raise Error("the count's read failed: " + decider.failure)
        if outcome.is_committed():
            _ = self.tally[].committed.fetch_add(Int64(1))


def _race_place(config: PostgresConfig) raises -> Int:
    """How many of eight threads placed `q/a`."""
    var tally = _Tally()
    var body = _PlaceRace(config.copy(), Pointer(to=tally))
    fork_join(body, 8)
    return Int(tally.committed.load())


def _race_count(config: PostgresConfig) raises -> Int:
    """How many of eight threads booked a row."""
    var tally = _Tally()
    var body = _CountRace(config.copy(), Pointer(to=tally))
    fork_join(body, 8)
    return Int(tally.committed.load())


# ---- the open ---------------------------------------------------------------


def test_a_server_that_does_not_flush_commits_is_refused(server: TestServer) raises:
    """A database whose sessions run with `synchronous_commit` off, local or
    remote_write is refused at open with a failure that names the setting and
    its value; one on `remote_apply`, which flushes, opens. Catches a
    connection that is allowed to acknowledge a commit before it is flushed,
    and one that refuses a setting that does flush."""
    var refused = List[String]()
    refused.append("off")
    refused.append("local")
    refused.append("remote_write")
    for i in range(len(refused)):
        var setting = refused[i].copy()
        var db = String("sync_") + setting
        server.create_database(db)
        var config = PostgresConfig.parse(server.config_url(db)).with_schema(
            "t_sync"
        )
        _ = apply(config, embedded(), latest())
        server.execute(
            db,
            'ALTER DATABASE "' + db + '" SET synchronous_commit = ' + setting,
        )
        var why = _refusal(config)
        assert_true(why.is_failed(), String(why))
        assert_true(
            "synchronous_commit" in why.message and setting in why.message,
            "the refusal names the setting and its value, said: " + why.message,
        )
    server.create_database("sync_remote_apply")
    var flushing = PostgresConfig.parse(
        server.config_url("sync_remote_apply")
    ).with_schema("t_sync")
    _ = apply(flushing, embedded(), latest())
    server.execute(
        "sync_remote_apply",
        'ALTER DATABASE "sync_remote_apply" SET synchronous_commit = remote_apply',
    )
    var store = _open(flushing)
    _put(store, "k", "v")


# ---- Postgres's own parts ---------------------------------------------------


def test_the_database_clock_judges_expiry(server: TestServer) raises:
    """With no injected clock a key with a zero time to live is expired at its
    first read and one with an hour is not; its expiry lies ahead of the
    database's now, which is the wall clock; a reap removes only the due key
    and writes its expire row. Catches expiry judged by anything but the
    database."""
    var store = _open(_fresh(server, "t_db_clock"))
    var outcome = store.txn(
        Txn()
        .put_ttl("d/zero", "z", UInt64(0), Cond.any())
        .put_ttl("d/hour", "h", UInt64(3600) * _SEC, Cond.any())
    )
    assert_true(outcome.is_ok(), String(outcome))
    assert_true(
        _absent(store, "d/zero"),
        "a key with no time to live is expired at its first read",
    )
    var hour = store.get("d/hour")
    assert_true(Bool(hour), "an hour has not passed")
    var expires = hour.value().expires_at
    assert_true(Bool(expires), "a ttl key reports its expiry")
    assert_true(
        expires.value() > store.now(), "the expiry lies ahead of the database's now"
    )
    assert_true(
        store.now().since(StoreTime.ZERO) > UInt64(1_700_000_000) * _SEC,
        "the database's now is the wall clock, not the origin",
    )
    assert_equal(store.reap_expired(), 1, "only d/zero is due")
    var rows = store.changes(Revision.ZERO, 100).rows.copy()
    var expired = List[String]()
    for row in rows:
        if row.event.is_expire():
            expired.append(row.key.copy())
    assert_equal(len(expired), 1)
    assert_equal(expired[0], "d/zero")


def test_a_batch_is_one_database_transaction(server: TestServer) raises:
    """Three hundred transactions in one batch are written by one database
    transaction: every `kv` row and every `feed` row carries the one `xmin`.
    Catches a batch that commits its transactions one by one."""
    var config = _fresh(server, "t_batch")
    var store = _open(config)
    var batch = List[Txn]()
    for i in range(300):
        var key = String("g/") + String(i // 100) + String((i // 10) % 10) + String(i % 10)
        batch.append(Txn().put(key, "x", Cond.any()))
    var results = store.apply_batch(batch^)
    assert_equal(len(results), 300)
    for r in results:
        assert_true(r.is_ok(), String(r))
    var kv = server.column(
        _DB, "SELECT count(DISTINCT xmin::text)::text FROM t_batch.kv"
    )
    var feed = server.column(
        _DB, "SELECT count(DISTINCT xmin::text)::text FROM t_batch.feed"
    )
    assert_equal(kv[0], "1", "the kv rows of one batch share a database transaction")
    assert_equal(feed[0], "1", "the feed rows of one batch share a database transaction")


def test_a_reap_answers_what_it_deleted(server: TestServer) raises:
    """A reap with nothing due answers 0; with a row due, 1 and then 0; and it
    leaves a row that is not due. Catches a reap that answers a count other
    than the rows it deleted."""
    var store = _open(_fresh(server, "t_reap"))
    assert_equal(store.reap_expired(), 0, "nothing is due")
    var outcome = store.txn(
        Txn().put_ttl("due1", "d", UInt64(0), Cond.any()).put("keep", "k", Cond.any())
    )
    assert_true(outcome.is_ok(), String(outcome))
    assert_equal(store.reap_expired(), 1, "due1 goes")
    assert_equal(store.reap_expired(), 0, "it went once")
    assert_true(_holds(store, "keep", "k"), "the row that is not due stays")


def test_a_transaction_that_writes_nothing_commits_at_the_head_and_adds_no_feed_row(
    server: TestServer,
) raises:
    """A transaction that only checks, or deletes a key that is not there,
    commits at the revision of the last write and adds no feed row; a store
    with sequence revisions has no head and says revision 0. Catches a
    transaction that writes a revision or a feed row for nothing, and a
    commit that reports a revision other than the head."""
    var store = _open(_fresh(server, "t_nothing"))
    var written = store.txn(Txn().put("k", "v", Cond.any()))
    assert_true(written.is_ok(), String(written))
    var check = store.txn(Txn().check("k", Cond.any()))
    assert_true(check.is_ok(), String(check))
    assert_equal(
        check.commit().revision,
        written.commit().revision,
        "a check commits at the head, not a new revision",
    )
    var delete = store.txn(Txn().delete("absent", Cond.any()))
    assert_true(delete.is_ok(), String(delete))
    assert_equal(
        delete.commit().revision,
        written.commit().revision,
        "a delete of an absent key commits at the head",
    )
    assert_equal(len(store.changes(Revision.ZERO, 10).rows), 1)

    var flawed = _open(_fresh(server, "t_nothing_seq")).with_flaw(
        Flaw.SEQUENCE_REVISIONS
    )
    var put = flawed.txn(Txn().put("k", "v", Cond.any()))
    assert_true(put.is_ok(), String(put))
    var nothing = flawed.txn(Txn().check("k", Cond.any()))
    assert_true(nothing.is_ok(), String(nothing))
    assert_equal(nothing.commit().revision, Revision.ZERO)


def test_a_commit_the_server_refuses_is_an_error_and_the_session_is_kept(
    server: TestServer,
) raises:
    """A commit the server refuses (a deferred constraint trigger fails at
    COMMIT) is a failure carrying the server's words, leaves the same
    connection in use with no reconnect and no row behind, and the store
    writes again once the trigger is gone. Catches a refused commit reported as
    success, a session thrown away after a refusal, and a refusal that leaves
    the row."""
    var config = _fresh(server, "t_refused")
    var store = _open(config)
    server.execute(
        _DB,
        "CREATE FUNCTION t_refused.refuse() RETURNS trigger LANGUAGE plpgsql AS"
        " $$ BEGIN RAISE EXCEPTION 'commit refused by the test'; END $$;"
        " CREATE CONSTRAINT TRIGGER refuse AFTER INSERT ON t_refused.kv"
        " DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION"
        " t_refused.refuse()",
    )
    _ = store.get("warm")
    var pids = (
        "SELECT pid::text FROM pg_stat_activity WHERE application_name ="
        " 't_refused' ORDER BY pid"
    )
    var before = server.column(_DB, pids)
    assert_equal(len(before), 1)
    var failed = Optional[StoreError]()
    try:
        _ = store.txn(Txn().put("k", "v", Cond.any()))
    except e:
        failed = Optional[StoreError](e.copy())
    assert_true(Bool(failed), "the refused commit is an error")
    assert_true(failed.value().is_failed(), String(failed.value()))
    assert_true(
        "commit refused by the test" in failed.value().message,
        failed.value().message,
    )
    assert_equal(
        _join(server.column(_DB, pids)),
        _join(before),
        "a refusal from the server leaves the same connection in use",
    )
    assert_equal(Int(store.reconnects()), 0)
    server.execute(_DB, "DROP TRIGGER refuse ON t_refused.kv")
    assert_true(_absent(store, "k"), "the refused row is not there")
    _put(store, "k", "v")


def test_the_clock_of_a_store_reads_the_database_and_again_after_its_connections_were_killed(
    server: TestServer,
) raises:
    """The clock reads the wall clock; with every connection of the store
    ended by the server, the next reading succeeds after one reconnect and is
    not before the earlier one. Catches a clock that answers the origin, one
    that keeps a session the server killed, and one that reads backwards."""
    var config = _fresh(server, "t_clock")
    var store = _open(config)
    var before = store.now()
    assert_true(
        before.since(StoreTime.ZERO) > UInt64(1_700_000_000) * _SEC,
        "the database's clock is the wall clock",
    )
    assert_true(_terminate(server, "t_clock") >= 1, "the store held a session")
    var after = store.now()
    assert_true(after >= before, "the clock never reads before an earlier reading")
    assert_equal(Int(store.reconnects()), 1)


# ---- the statements and rows of a transaction -------------------------------


def _submit_shaped(value: String) -> Txn:
    """The transaction a submit commits, in shape: the job's row on `absent`
    and its two index entries on `any`."""
    return (
        Txn()
        .put("job/a", value, Cond.absent())
        .put("idx/job/active/a", String(), Cond.any())
        .put("idx/job/queued/a", String(), Cond.any())
    )


def test_a_transaction_that_creates_keys_is_seven_round_trips_and_writes_the_rows_it_wrote_in_eight(
    server: TestServer,
) raises:
    """A transaction that only creates keys, through `txn` and stamped, sends
    seven statements (BEGIN, the clock, the reservation, LOCK TABLE head, the
    move, the writes, COMMIT), commits at revision 4, and writes the rows and
    feed rows of the golden. Catches a load of keys the reservation already
    found absent, a version that is not its put's revision, a feed row out of
    order or of another kind, a left-over placeholder, and an expiry where
    there is none."""
    var clock = ManualClock()
    var today_config = _fresh(server, "t_seven_txn")
    var stamped_config = _fresh(server, "t_seven_stamped")
    var today = _open(today_config).with_clock(clock.copy())
    var stamped = _open(stamped_config).with_clock(clock.copy())
    _put(today, "seed", "s")
    _put(stamped, "seed", "s")

    var before = today.statements()
    var made = today.txn(_submit_shaped("record"))
    assert_equal(Int(today.statements() - before), 7, "txn: seven statements")
    var builder = _Build(_submit_shaped("record"))
    before = stamped.statements()
    var fast = stamped.txn_stamped(builder)
    assert_equal(Int(stamped.statements() - before), 7, "stamped: seven statements")
    assert_true(Bool(fast), "the stamped transaction committed something")
    assert_true(made.is_ok() and fast.value().is_ok(), String(made))
    assert_equal(fast.value().commit(), made.commit(), "the commit's revision")
    assert_equal(made.commit().revision, Revision(UInt64(4)))

    var kv = String(
        "idx/job/active/a||3|-\n"
        "idx/job/queued/a||4|-\n"
        "job/a|7265636f7264|2|-\n"
        "seed|73|1|-\n"
    )
    var feed = String(
        "1|seed|0|73\n"
        "2|job/a|0|7265636f7264\n"
        "3|idx/job/active/a|0|\n"
        "4|idx/job/queued/a|0|\n"
    )
    assert_equal(_kv_rows(server, "t_seven_txn"), kv, "kv through txn")
    assert_equal(_feed_rows(server, "t_seven_txn"), feed, "feed through txn")
    assert_equal(_kv_rows(server, "t_seven_stamped"), kv, "kv stamped")
    assert_equal(_feed_rows(server, "t_seven_stamped"), feed, "feed stamped")


def _seed_held(store: _Pg) raises:
    """A live row `job/live` and a row `job/a` that expires after a second."""
    var seed = store.txn(
        Txn()
        .put("job/live", "kept", Cond.any())
        .put_ttl("job/a", "old", _SEC, Cond.any())
    )
    assert_true(seed.is_ok(), String(seed))


def _live() -> Txn:
    """Creates `job/new` and `job/live`, the second of which holds a row."""
    return (
        Txn()
        .put("job/new", "n", Cond.absent())
        .put("job/live", "x", Cond.absent())
    )


def test_a_transaction_over_a_key_that_holds_a_row_writes_what_it_wrote_in_eight(
    server: TestServer,
) raises:
    """Over a key that holds a row, a live row is the conflict of its
    operation with nothing written, and a row the clock expired is expired (its
    own feed row) and then put, at the golden's revisions, through `txn` and
    stamped. Catches a row judged otherwise than the eight round trips judged
    it."""
    var clock = ManualClock()
    var today_config = _fresh(server, "t_held_txn")
    var stamped_config = _fresh(server, "t_held_stamped")
    var today = _open(today_config).with_clock(clock.copy())
    var stamped = _open(stamped_config).with_clock(clock.copy())
    _seed_held(today)
    _seed_held(stamped)
    var refused = today.txn(_live())
    assert_true(refused.is_err(), String(refused))
    assert_equal(refused.conflict().key, "job/live")
    assert_true(refused.conflict().index == 1, "the second operation failed")
    var builder = _Build(_live())
    var stamped_live = stamped.txn_stamped(builder)
    assert_true(Bool(stamped_live), "the stamped transaction committed something")
    assert_true(stamped_live.value().is_err(), String(stamped_live.value()))
    assert_equal(stamped_live.value().conflict(), refused.conflict())

    clock.advance_ns(_SEC)
    var made = today.txn(_submit_shaped("record"))
    var again = _Build(_submit_shaped("record"))
    var fast = stamped.txn_stamped(again)
    assert_true(Bool(fast) and made.is_ok(), String(made))
    assert_equal(fast.value().commit(), made.commit())
    var kv = String(
        "idx/job/active/a||5|-\n"
        "idx/job/queued/a||6|-\n"
        "job/a|7265636f7264|4|-\n"
        "job/live|6b657074|1|-\n"
    )
    var feed = String(
        "1|job/live|0|6b657074\n"
        "2|job/a|0|6f6c64\n"
        "3|job/a|2|-\n"
        "4|job/a|0|7265636f7264\n"
        "5|idx/job/active/a|0|\n"
        "6|idx/job/queued/a|0|\n"
    )
    assert_equal(_kv_rows(server, "t_held_txn"), kv, "kv through txn")
    assert_equal(_feed_rows(server, "t_held_txn"), feed, "feed through txn")
    assert_equal(_kv_rows(server, "t_held_stamped"), kv, "kv stamped")
    assert_equal(_feed_rows(server, "t_held_stamped"), feed, "feed stamped")


# ---- decided claims and the head --------------------------------------------


def test_postgres_decides_claims(server: TestServer) raises:
    """A decision commits what it decided on the rows it read, declines when
    it returns nothing, is a conflict when a precondition of what it decided
    fails (and writes nothing), and is held, with nothing decided, when a
    claimed key holds no row. Catches a claim that commits a declined decision,
    one that reports a failed precondition as a commit, and one that decides on
    a key that is not there."""
    var store = _open(_fresh(server, "t_decides"))
    _put(store, "q/a", "queued")
    _put(store, "on/x", "1")
    var seen = 0
    var committed = _place(store, "q/a", "on/", seen)
    assert_true(committed.is_committed(), String(committed))
    assert_equal(seen, 1, "the decision read the rows under the prefix")
    assert_true(_holds(store, "q/a", "placed"), "the claimed row was placed")
    assert_true(_holds(store, "on/q/a", "1"), "the booking row was written")

    var declined = _place(store, "q/a", "on/", seen)
    assert_true(declined.is_declined(), "a row that no longer reads queued: " + String(declined))

    _put(store, "q/b", "queued")
    var two = Txn().put("z", "1", Cond.absent()).put("on/x", "2", Cond.absent())
    var fixed = _Fixed(Optional[Txn](two^))
    var claim_b = List[String]()
    claim_b.append("q/b")
    var conflict = store.claim_decide(claim_b, fixed)
    assert_true(conflict.is_conflict(), String(conflict))
    assert_equal(conflict.conflict_value().key, "on/x", "the failed operation's key")
    assert_true(_absent(store, "z"), "a conflict wrote nothing")

    var nothing = _Fixed(Optional[Txn]())
    var missing = List[String]()
    missing.append("q/none")
    var held = store.claim_decide(missing, nothing)
    assert_true(held.is_held(), String(held))
    assert_false(nothing.asked, "a key with no row is not decided on")


def test_postgres_tells_its_head_across_handles(server: TestServer) raises:
    """The head moves with every commit and with nothing else, whoever
    commits: a second handle's commit is seen by the first. Catches a head
    that a read moves, one that misses another handle's commit, and one that
    does not move on a commit."""
    var config = _fresh(server, "t_head")
    var first = _open(config)
    var second = _open(config)
    var before = first.head()
    assert_true(Bool(before), "this store tells its head")
    assert_true(first.head().value() == before.value(), "a read moves nothing")
    _put(second, "k", "v")
    var after = first.head()
    assert_true(Bool(after), "a head")
    assert_true(after.value() > before.value(), String(after.value()) + " is not past " + String(before.value()))
    _put(first, "k", "w")
    assert_true(first.head().value() > after.value(), "a commit of its own moves the head")


def test_a_row_another_transaction_holds_is_held_not_waited_for(
    server: TestServer,
) raises:
    """A row another transaction holds is skipped, not waited for: the claim
    answers held at once and writes nothing, and once the holder lets go the
    same claim commits. Catches a claim that waits on a held row, and one that
    decides on it anyway."""
    var store = _open(_fresh(server, "t_row_held"))
    _put(store, "q/a", "queued")
    var rt = BRT.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var conn = PgConnection.connect[BRT](reactor, server.config(_DB))
    _ = conn.execute[BRT](reactor, "BEGIN")
    _ = conn.query[BRT](
        reactor, "SELECT 1 FROM t_row_held.kv WHERE key = 'q/a' FOR UPDATE"
    )
    var seen = 0
    var held = _place(store, "q/a", "on/", seen)
    assert_true(held.is_held(), String(held))
    assert_true(_holds(store, "q/a", "queued"), "the held row is unchanged")
    _ = conn.execute[BRT](reactor, "COMMIT")
    conn.close()
    var committed = _place(store, "q/a", "on/", seen)
    assert_true(committed.is_committed(), String(committed))


def test_writers_racing_for_one_row_place_it_once(server: TestServer) raises:
    """Eight writers on stores of their own claim one queued row and each
    places it by the same decision: exactly one commits, and the rows booked
    beside it number one. Catches two writers that both place a job, which an
    optimistic read before the commit cannot rule out."""
    var config = _fresh(server, "t_race_one")
    var setup = _open(config)
    _put(setup, "q/a", "queued")
    assert_equal(_race_place(config), 1, "one writer placed the job")
    assert_true(_holds(setup, "q/a", "placed"), "the row is placed")
    assert_equal(len(setup.scan_prefix("on/")), 1)


def test_writers_deciding_on_a_count_never_pass_it(server: TestServer) raises:
    """Eight writers on different rows each count what the others have booked
    when they decide: with room for three, three commit and three rows are
    booked, whatever the interleaving. Catches a count read before the
    transaction, which lets more than the room commit."""
    var config = _fresh(server, "t_race_count")
    var setup = _open(config)
    for n in range(8):
        _put(setup, String("q/") + String(n), "queued")
    assert_equal(_race_count(config), 3)
    assert_equal(len(setup.scan_prefix("on/")), 3)


def test_a_decision_sees_the_rows_its_own_transaction_holds_in_a_scan(
    server: TestServer,
) raises:
    """A decision that reads under a prefix sees the claimed row, a key it read
    as absent stays absent in the scan, and one it holds present stays
    present. Catches a scan that answers from the table alone, which would show
    a row the transaction saw deleted or miss one it loaded."""
    var store = _open(_fresh(server, "t_sees"))
    _put(store, "q/a", "queued")
    _put(store, "q/b", "queued")
    var sees = _Sees()
    var claim = List[String]()
    claim.append("q/a")
    var outcome = store.claim_decide(claim, sees)
    assert_equal(sees.failure, "", "the decision's reads succeeded")
    assert_true(outcome.is_declined(), String(outcome))
    assert_true(sees.absent_is_none, "an absent key reads as absent")
    assert_true(sees.other_is_some, "a present key reads as present")
    assert_equal(len(sees.scanned), 2)
    assert_equal(sees.scanned[0], "q/a")
    assert_equal(sees.scanned[1], "q/b")


def test_a_decision_whose_read_fails_fails_the_call(server: TestServer) raises:
    """A failed read inside the decision fails the call with the store's
    failure and commits nothing, though the decision went on to write. Catches
    a call that commits what a decision decided after a read of its own
    failed."""
    var store = _open(_fresh(server, "t_read_fails"))
    _put(store, "q/a", "queued")
    var bad = _BadScan()
    var claim = List[String]()
    claim.append("q/a")
    var failed = Optional[StoreError]()
    try:
        _ = store.claim_decide(claim, bad)
    except e:
        failed = Optional[StoreError](e.copy())
    assert_true(bad.scan_failed, "a scan of a prefix with a NUL byte fails")
    assert_true(Bool(failed), "the call fails")
    assert_true(failed.value().is_failed(), String(failed.value()))
    assert_true(_absent(store, "never"), "nothing was committed")


def test_the_head_of_a_sequence_store_is_unknown(server: TestServer) raises:
    """A store with sequence revisions has no commit head to tell. Catches a
    flawed store that answers a head it does not keep."""
    var store = _open(_fresh(server, "t_seq_head")).with_flaw(
        Flaw.SEQUENCE_REVISIONS
    )
    assert_false(Bool(store.head()), "a sequence store tells no head")


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    test_a_server_that_does_not_flush_commits_is_refused(server)
    test_the_database_clock_judges_expiry(server)
    test_a_batch_is_one_database_transaction(server)
    test_a_reap_answers_what_it_deleted(server)
    test_a_transaction_that_writes_nothing_commits_at_the_head_and_adds_no_feed_row(server)
    test_a_commit_the_server_refuses_is_an_error_and_the_session_is_kept(server)
    test_the_clock_of_a_store_reads_the_database_and_again_after_its_connections_were_killed(server)
    test_a_transaction_that_creates_keys_is_seven_round_trips_and_writes_the_rows_it_wrote_in_eight(server)
    test_a_transaction_over_a_key_that_holds_a_row_writes_what_it_wrote_in_eight(server)
    test_postgres_decides_claims(server)
    test_postgres_tells_its_head_across_handles(server)
    test_a_row_another_transaction_holds_is_held_not_waited_for(server)
    test_writers_racing_for_one_row_place_it_once(server)
    test_writers_deciding_on_a_count_never_pass_it(server)
    test_a_decision_sees_the_rows_its_own_transaction_holds_in_a_scan(server)
    test_a_decision_whose_read_fails_fails_the_call(server)
    test_the_head_of_a_sequence_store_is_unknown(server)
    server.stop()
    print("test_postgres_store: PASS")
