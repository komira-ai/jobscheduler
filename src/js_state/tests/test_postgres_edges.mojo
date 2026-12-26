# =============================================================================
# test_postgres_edges.mojo: the Postgres store on a server, in the places the
# store's other tests do not reach: an empty batch, a stamped transaction that
# builds nothing, the clock of a store, an expiry past the range of the store's
# time, the change feed read under sequence revisions and over rows another
# release wrote (an unknown kind, a put with no value, a cursor past the head,
# a full page), a counter that was set below zero, a transaction that cannot
# begin for want of a connection, a decision whose read fails, calls that fail
# on a store whose tables are gone, and answers the client cannot read because
# the column has another type.
#
# Each test makes a schema of its own (named for the test) in one database and
# puts the rows it needs there with SQL, as a second release or an operator
# would. One `TestServer` serves the whole program. No test measures time.
#
# Differences from the Rust tests: none of these has a Rust counterpart; the
# Rust store reads its cells with `Row::get`, which panics where this port
# reports `StoreError.failed`, and it has no clock of its own to expire a row
# past the range of `StoreTime`.
# =============================================================================

from clock import ManualClock

from js_state import (
    Change,
    Changes,
    ClaimDecider,
    Cond,
    Event,
    Revision,
    StoreError,
    StoreTime,
    Txn,
    TxnBuilder,
    TxnRead,
)
from js_state.postgres import Flaw, PostgresConfig, PostgresStore, Timeouts
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer
from std.testing import assert_equal, assert_false, assert_true

comptime _Pg = PostgresStore[ManualClock]

# The database every schema of this program is made in.
comptime _DB = "edges_test"
comptime _SEC = UInt64(1_000_000_000)
comptime _UNREADABLE = "the server's answer could not be read: "


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _fresh(server: TestServer, schema: String) raises -> PostgresConfig:
    """A configuration of `schema` in the shared database, whose connections
    are named `schema`, with the schema made by the installer's step."""
    var config = (
        PostgresConfig.parse(server.config_url(_DB))
        .with_schema(schema)
        .with_application_name(schema)
    )
    _ = apply(config, embedded(), latest())
    return config^


def _open(config: PostgresConfig) raises -> _Pg:
    """A store on `config`, on the database's clock."""
    return _Pg.open(config.copy())


def _sql(server: TestServer, sql: String) raises:
    """Runs `sql` on the shared database."""
    server.execute(_DB, sql)


def _put(store: _Pg, key: String, value: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + key)


def _change(rev: Int, key: String, event: Event) -> Change:
    """The feed row of `key` at revision `rev`."""
    return Change(Revision(UInt64(rev)), key.copy(), event.copy())


def _error_of_head(store: _Pg) -> Optional[StoreError]:
    """The error of reading the head, or None when the read worked."""
    try:
        _ = store.head()
    except e:
        return Optional[StoreError](e.copy())
    return None


# ---- batches, stamped transactions and the clock ------------------------------------------


def test_an_empty_batch_applies_nothing_and_sends_nothing(
    server: TestServer,
) raises:
    """A batch of no transactions answers no outcomes and sends no statement
    to the server. Catches an empty batch that opens a database transaction
    and commits it (a round trip and a sync for nothing)."""
    var store = _open(_fresh(server, "e_empty_batch"))
    var before = store.statements()
    var done = store.apply_batch(List[Txn]())
    assert_equal(len(done), 0)
    assert_equal(store.statements(), before, "no statement was sent")
    assert_equal(store.commit_stats().txns, UInt64(0))


struct _Nothing(TxnBuilder):
    """Builds no transaction, and counts how often it was asked."""

    var asked: Int
    var saw: StoreTime

    def __init__(out self):
        self.asked = 0
        self.saw = StoreTime.ZERO

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        self.asked += 1
        self.saw = now
        return None


def test_a_stamped_transaction_that_builds_nothing_commits_nothing(
    server: TestServer,
) raises:
    """When the builder of a stamped transaction answers none, the call
    answers none after asking once, writes no row and moves no head. Catches
    a stamped call that commits an empty transaction, moves the head for it,
    or asks the builder again."""
    var store = _open(_fresh(server, "e_stamped_none"))
    _put(store, "seed", "1")
    var builder = _Nothing()
    var result = store.txn_stamped(builder)
    assert_false(Bool(result), "nothing was committed")
    assert_equal(builder.asked, 1)
    assert_true(builder.saw.ns > 0, "the builder was given the store's time")
    assert_equal(store.head().value(), Revision(UInt64(1)), "the head did not move")
    assert_equal(len(store.changes(Revision.ZERO, 10).rows), 1)


def test_the_time_of_a_store_with_a_clock_is_the_clocks_reading(
    server: TestServer,
) raises:
    """A store given a clock answers the clock's reading for `now`, and
    follows the clock as it moves. Catches a store that answers the database's
    time while a test's clock is injected, which would make every expiry test
    wait for real time."""
    var clock = ManualClock()
    var store = _open(_fresh(server, "e_now")).with_clock(clock.copy())
    var first = store.now()
    assert_equal(first, StoreTime.of(clock))
    clock.advance_ns(5 * _SEC)
    var second = store.now()
    assert_equal(second, StoreTime.of(clock))
    assert_equal(second.ns - first.ns, 5 * _SEC)


def test_a_stored_expiry_past_the_range_of_store_time_reads_as_its_last_instant(
    server: TestServer,
) raises:
    """A row whose expiry in microseconds is more than `StoreTime` holds in
    nanoseconds (a row written by SQL, near the top of a bigint) is live and
    reads with the last instant `StoreTime` has, its value and version
    intact. Catches an expiry that wraps to a small time and reads as long
    past (the row would be reaped), or one that fails the read."""
    var config = _fresh(server, "e_far_expiry")
    _sql(
        server,
        "INSERT INTO e_far_expiry.kv (key, value, version, expires_us)"
        " VALUES ('far', decode('6162', 'hex'), 1, 9000000000000000000)",
    )
    var store = _open(config)
    var row = store.get("far")
    assert_true(Bool(row), "the row is live")
    assert_equal(row.value().value, _bytes("ab"))
    assert_true(Bool(row.value().expires_at), "the row expires")
    assert_true(row.value().expires_at.value().ns == UInt64.MAX)
    assert_equal(store.reap_expired(), 0, "nothing is due")


def test_a_counter_that_was_set_below_zero_counts_from_zero(
    server: TestServer,
) raises:
    """A counter whose stored value an operator set to -3 answers 0 for the
    next (which makes it -2), and then counts on from 0 when it is set to 0:
    1, then 2. Catches a negative count reported as a huge unsigned number."""
    var config = _fresh(server, "e_counter")
    _sql(server, "INSERT INTO e_counter.counters (name, value) VALUES ('c', -3)")
    var store = _open(config)
    var first = store.txn(Txn().next("c"))
    assert_true(first.is_ok(), String(first))
    var after_first = first.commit()
    assert_equal(len(after_first.counters), 1)
    assert_equal(after_first.counters[0], UInt64(0), "-2 is reported as 0")
    _sql(server, "UPDATE e_counter.counters SET value = 0 WHERE name = 'c'")
    var second = store.txn(Txn().next("c"))
    assert_equal(second.commit().counters[0], UInt64(1))
    var third = store.txn(Txn().next("c"))
    assert_equal(third.commit().counters[0], UInt64(2))


# ---- the change feed -------------------------------------------------------------------------


def test_the_feed_of_a_sequence_store_ends_at_its_last_row_whatever_the_limit(
    server: TestServer,
) raises:
    """With revisions taken from a sequence a store knows no head, so a page of
    fewer rows than the limit still resumes after its last row, and a page of
    no rows resumes where it was asked from. Catches a sequence store that
    resumes at a head it does not have (a poller that skips rows, or re-reads
    for ever)."""
    var store = _open(_fresh(server, "e_seq_feed")).with_flaw(
        Flaw.SEQUENCE_REVISIONS
    )
    _put(store, "a", "1")
    _put(store, "b", "2")
    var page = store.changes(Revision.ZERO, 10)
    assert_equal(len(page.rows), 2)
    assert_equal(page.rows[0].key, "a")
    assert_equal(page.rows[1].key, "b")
    assert_equal(page.cursor, page.rows[1].revision, "the cursor is the last row")
    var empty = store.changes(page.cursor, 10)
    assert_equal(len(empty.rows), 0)
    assert_equal(empty.cursor, page.cursor, "no rows: the cursor stays")
    var none = store.changes(Revision.ZERO, 0)
    assert_equal(len(none.rows), 0, "a limit of none reads no row")
    assert_equal(none.cursor, Revision.ZERO)


def test_the_feed_skips_rows_of_a_kind_it_does_not_know_and_reads_what_another_release_wrote(
    server: TestServer,
) raises:
    """Feed rows written by SQL: a put with no value reads as a put of no
    bytes, a row of an unknown kind (a newer release's) is left out and the
    cursor still passes it, a delete and an expiry read as such. A page that is
    full resumes after its last row read, the skipped one included, and a page
    that is not full resumes at the head; a cursor above the head stays where
    it was given. Catches a newer release's row that fails the read or is
    returned as a put, a NULL value that fails, and a cursor that moves back
    to the head."""
    var config = _fresh(server, "e_feed_rows")
    _sql(
        server,
        "INSERT INTO e_feed_rows.feed (rev, key, kind, value) VALUES"
        " (1, 'null/put', 0, NULL),"
        " (2, 'newer/kind', 7, decode('ff', 'hex')),"
        " (3, 'real/put', 0, decode('7a', 'hex')),"
        " (4, 'gone', 1, NULL),"
        " (5, 'old', 2, NULL)",
    )
    _sql(server, "UPDATE e_feed_rows.head SET rev = 5")
    var store = _open(config)
    var rows = List[Change]()
    rows.append(_change(1, "null/put", Event.put(List[UInt8]())))
    rows.append(_change(3, "real/put", Event.put(_bytes("z"))))
    rows.append(_change(4, "gone", Event.delete()))
    rows.append(_change(5, "old", Event.expire()))
    assert_equal(
        store.changes(Revision.ZERO, 10), Changes(rows^, Revision(UInt64(5)))
    )

    var first = List[Change]()
    first.append(_change(1, "null/put", Event.put(List[UInt8]())))
    assert_equal(
        store.changes(Revision.ZERO, 2),
        Changes(first^, Revision(UInt64(2))),
        "a full page resumes after the row it skipped",
    )
    var second = List[Change]()
    second.append(_change(3, "real/put", Event.put(_bytes("z"))))
    second.append(_change(4, "gone", Event.delete()))
    assert_equal(
        store.changes(Revision(UInt64(2)), 2),
        Changes(second^, Revision(UInt64(4))),
    )
    var last = List[Change]()
    last.append(_change(5, "old", Event.expire()))
    assert_equal(
        store.changes(Revision(UInt64(4)), 2),
        Changes(last^, Revision(UInt64(5))),
        "a page that is not full resumes at the head",
    )
    assert_equal(
        store.changes(Revision(UInt64(100)), 10),
        Changes(List[Change](), Revision(UInt64(100))),
        "a cursor above the head stays",
    )


# ---- connections and decisions ---------------------------------------------------------------


def test_a_transaction_with_no_connection_free_is_unavailable(
    server: TestServer,
) raises:
    """With the store's only connection held by a transaction and no wait
    allowed, a write fails at once as unavailable, with the exact text, before
    anything is sent, and it commits once the connection is back. Catches a
    transaction that waits for ever for a connection, or reports a pool with
    nothing free as a failure of the server."""
    var no_wait = Timeouts.default()
    no_wait.checkout = UInt64(0)
    var config = _fresh(server, "e_busy_begin").with_max_connections(1)
    config = config^.with_timeouts(no_wait)
    var store = _open(config)
    var held = store.begin(Txn().put("held", "1", Cond.any()))
    var refused = Optional[StoreError]()
    try:
        _ = store.txn(Txn().put("other", "1", Cond.any()))
    except e:
        refused = Optional[StoreError](e.copy())
    assert_true(Bool(refused), "the write has no connection")
    assert_equal(
        refused.value(),
        StoreError.unavailable(
            "every one of the store's 1 connections stayed in use for 0ns"
        ),
    )
    _ = held^.commit()
    _put(store, "other", "1")
    assert_true(Bool(store.get("other")), "the connection is back")


struct _BadGet(ClaimDecider):
    """Reads a key the server cannot be asked for (a NUL byte is not text),
    then decides to write anyway."""

    var get_failed: Bool

    def __init__(out self):
        self.get_failed = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            _ = view.get(String("bad") + chr(0) + "key")
        except:
            self.get_failed = True
        return Optional[Txn](Txn().put("never", "1", Cond.any()))


def test_a_decision_whose_get_fails_fails_the_call(server: TestServer) raises:
    """A decision that reads one key of its transaction and meets a failure
    sees the failure, and the call fails with it after the decision, whatever
    the decision then asked for, and commits nothing. Catches a call that
    commits what a decision decided after a read of its own failed."""
    var store = _open(_fresh(server, "e_get_fails"))
    _put(store, "q/a", "queued")
    var bad = _BadGet()
    var claim = List[String]()
    claim.append("q/a")
    var failed = Optional[StoreError]()
    try:
        _ = store.claim_decide(claim, bad)
    except e:
        failed = Optional[StoreError](e.copy())
    assert_true(bad.get_failed, "a get of a key with a NUL byte fails")
    assert_true(Bool(failed), "the call fails")
    assert_true(failed.value().is_failed(), String(failed.value()))
    assert_false(Bool(store.get("never")), "nothing was committed")


struct _Put(TxnBuilder):
    """Builds one fixed put."""

    def __init__(out self):
        pass

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        return Optional[Txn](Txn().put("k", "v", Cond.any()))


def test_calls_on_a_store_whose_tables_are_gone_fail_each_with_the_servers_words(
    server: TestServer,
) raises:
    """With the key and feed tables dropped under an open store, holding a
    transaction, a stamped transaction, a feed trim and a reap each fail as a
    failure that says why, are not run again (no retry is counted), and leave
    the store usable. Catches a call that loops on a failure that running
    again cannot cure, or that reports success for a write that did not
    happen."""
    var store = _open(_fresh(server, "e_tables_gone"))
    _put(store, "k", "v")
    _sql(server, "DROP TABLE e_tables_gone.kv, e_tables_gone.feed CASCADE")
    var held = Optional[StoreError]()
    try:
        _ = store.begin(Txn().put("k", "w", Cond.any()))
    except e:
        held = Optional[StoreError](e.copy())
    var stamped = Optional[StoreError]()
    var builder = _Put()
    try:
        _ = store.txn_stamped(builder)
    except e:
        stamped = Optional[StoreError](e.copy())
    var trimmed = Optional[StoreError]()
    try:
        _ = store.trim_feed(Revision(UInt64(1)))
    except e:
        trimmed = Optional[StoreError](e.copy())
    var reaped = Optional[StoreError]()
    try:
        _ = store.reap_expired()
    except e:
        reaped = Optional[StoreError](e.copy())
    var named = List[String]()
    named.append("begin")
    named.append("stamped")
    named.append("trim")
    named.append("reap")
    var errors = List[Optional[StoreError]]()
    errors.append(held^)
    errors.append(stamped^)
    errors.append(trimmed^)
    errors.append(reaped^)
    for i in range(len(errors)):
        assert_true(Bool(errors[i]), named[i] + " fails")
        assert_true(errors[i].value().is_failed(), named[i] + ": " + String(errors[i].value()))
        assert_true(errors[i].value().message.byte_length() > 0, named[i] + " says why")
    assert_equal(store.retries(), UInt64(0), "nothing was run again")


# ---- answers the client cannot read ------------------------------------------------------------


def test_an_answer_of_another_column_type_fails_the_call_and_says_so(
    server: TestServer,
) raises:
    """With a column of another type than the tables of the installer (a head
    of 4 bytes, a feed kind of 8 bytes, an expiry of 2 bytes, each made by SQL
    before the store opened), the call that reads it fails as a failure that
    starts `the server's answer could not be read`, and the rows that are
    right still read. Catches a cell of the wrong width read as another
    number (a head or an expiry that is wrong, with no error), and a failure
    that does not say it is the answer that is wrong."""
    var head_config = _fresh(server, "e_wide_head")
    _sql(server, "ALTER TABLE e_wide_head.head ALTER COLUMN rev TYPE integer")
    var head_store = _open(head_config)
    var head = _error_of_head(head_store)
    assert_true(Bool(head), "the head cannot be read")
    assert_true(head.value().is_failed(), String(head.value()))
    assert_true(head.value().message.startswith(_UNREADABLE), head.value().message)

    var kind_config = _fresh(server, "e_wide_kind")
    _sql(server, "ALTER TABLE e_wide_kind.feed ALTER COLUMN kind TYPE bigint")
    _sql(
        server,
        "INSERT INTO e_wide_kind.feed (rev, key, kind, value) VALUES"
        " (1, 'k', 0, decode('61', 'hex'))",
    )
    _sql(server, "UPDATE e_wide_kind.head SET rev = 1")
    var kind_store = _open(kind_config)
    var kind = Optional[StoreError]()
    try:
        _ = kind_store.changes(Revision.ZERO, 10)
    except e:
        kind = Optional[StoreError](e.copy())
    assert_true(Bool(kind), "the feed cannot be read")
    assert_true(kind.value().is_failed(), String(kind.value()))
    assert_true(kind.value().message.startswith(_UNREADABLE), kind.value().message)
    assert_equal(kind_store.head().value(), Revision(UInt64(1)), "the head reads")

    var clock = ManualClock()
    var expiry_config = _fresh(server, "e_wide_expiry")
    _sql(server, "ALTER TABLE e_wide_expiry.kv ALTER COLUMN expires_us TYPE smallint")
    _sql(
        server,
        "INSERT INTO e_wide_expiry.kv (key, value, version, expires_us) VALUES"
        " ('soon', decode('61', 'hex'), 1, 32000),"
        " ('never', decode('62', 'hex'), 2, NULL)",
    )
    var expiry_store = _open(expiry_config).with_clock(clock.copy())
    var expiry = Optional[StoreError]()
    try:
        _ = expiry_store.get("soon")
    except e:
        expiry = Optional[StoreError](e.copy())
    assert_true(Bool(expiry), "the expiry cannot be read")
    assert_true(expiry.value().is_failed(), String(expiry.value()))
    assert_true(expiry.value().message.startswith(_UNREADABLE), expiry.value().message)
    assert_true(Bool(expiry_store.get("never")), "a row with no expiry reads")


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    test_an_empty_batch_applies_nothing_and_sends_nothing(server)
    test_a_stamped_transaction_that_builds_nothing_commits_nothing(server)
    test_the_time_of_a_store_with_a_clock_is_the_clocks_reading(server)
    test_a_stored_expiry_past_the_range_of_store_time_reads_as_its_last_instant(server)
    test_a_counter_that_was_set_below_zero_counts_from_zero(server)
    test_the_feed_of_a_sequence_store_ends_at_its_last_row_whatever_the_limit(server)
    test_the_feed_skips_rows_of_a_kind_it_does_not_know_and_reads_what_another_release_wrote(server)
    test_a_transaction_with_no_connection_free_is_unavailable(server)
    test_a_decision_whose_get_fails_fails_the_call(server)
    test_calls_on_a_store_whose_tables_are_gone_fail_each_with_the_servers_words(server)
    test_an_answer_of_another_column_type_fails_the_call_and_says_so(server)
    server.stop()
    print("test_postgres_edges: PASS")
