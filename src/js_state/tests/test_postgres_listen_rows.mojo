# =============================================================================
# test_postgres_listen_rows.mojo: the notices of the Postgres store
# (`Store.notify` and `Listener`) against a real server, and the rows the
# Postgres store reads and writes, held byte for byte to the rows the Rust
# store leaves (`golden/postgres_rows.sql`).
#
# The ported tests of crates/js-state/tests/postgres_notify.rs
# (`the_notices_a_store_sends_reach_a_listener_of_the_database`,
# `a_listener_with_nothing_to_hear_is_quiet_and_keeps_its_connection`,
# `a_listener_whose_connection_ends_is_lost_then_listens_again`,
# `a_listener_that_cannot_connect_is_lost_at_each_call`,
# `a_notice_the_server_refuses_is_dropped_and_the_store_goes_on`) and of
# crates/js-state/tests/mojo_postgres_fixture/mod.rs
# (`the_golden_rows_load_and_hold_the_fixture`,
# `the_golden_rows_are_what_the_store_writes`).
#
# Differences from the Rust tests:
# - one test server serves the whole file, and each test makes a database of
#   its own on it (the Rust tests make a database each through
#   `test_database()`); in the rows tests the database's default search path
#   is the store's schema (`ALTER DATABASE ... SET search_path`), so the dump
#   queries run with the very texts of the Rust `DUMP`, one statement each;
# - a listener that cannot connect listens at a port the test bound and
#   released (nothing listens there) where Rust drops the database;
# - the wait for a notice that is due is `_LONG_NS` (60 s) as in Rust, a quiet
#   wait is 1 ms, and no test asserts on time;
# - the store clocks are komira `ManualClock`s, advanced by `advance_ns`;
# - `ExtensionPool` (js-jobs and js-lease-server's) is not ported: the
#   listener's connection is ended through the test server's own session;
# - `the_golden_rows_are_what_the_store_writes` writes the fixture here through
#   the Mojo store: the rows it leaves must dump as the golden, and the message
#   of a mismatch prints both texts.
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.tcp_stream import TcpListener
from clock import ManualClock

from js_state import Change, Cond, Notice, Revision, StoreError, Txn
from js_state.postgres import Heard, Listener, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import PASSWORD, TestServer, USER

comptime _Pg = PostgresStore[ManualClock]

# The wait for a notice that is due: longer than any notice takes to arrive,
# so a notice that is not sent shows as a quiet where it was due.
comptime _LONG_NS = UInt64(60_000_000_000)

# A wait for nothing, in nanoseconds (1 ms).
comptime _QUIET_NS = UInt64(1_000_000)

# The application name the listener connects under, which finds its server
# process.
comptime _LISTENING = "js-notify-listener"

# The schema of the rows tests (the store's default).
comptime _SCHEMA = "kbf_state"

# Where the BUCK file puts the golden, from the test's current directory.
comptime _GOLDEN = "golden/postgres_rows.sql"

# The clock readings of the fixture, in nanoseconds: the first writes at
# 1000 s, the last write (the reap) and every open at 1002 s.
comptime _WRITE_NS = UInt64(1_000_000_000_000)
comptime _LAST_NS = UInt64(1_002_000_000_000)

# The expiry of `t/live` (4600 s), in nanoseconds.
comptime _LIVE_EXPIRES_NS = UInt64(4_600_000_000_000)

comptime _SEC = UInt64(1_000_000_000)

# The dump of the Rust fixture module, one query per table, each row one
# statement: these texts are Rust's `DUMP` (its `\` line ends join the lines
# with nothing but the next line's text, as the pieces here do).
comptime _DUMP_HEAD = "SELECT format('UPDATE head SET rev = %s;', rev) FROM head"
comptime _DUMP_WRITER = (
    "SELECT format('UPDATE writer_generation SET generation = %s;',"
    " generation) FROM writer_generation"
)
comptime _DUMP_COUNTERS = (
    "SELECT format('INSERT INTO counters (name, value) VALUES (%L, %s);',"
    " name, value) FROM counters ORDER BY name"
)
comptime _DUMP_KV = (
    "SELECT format('INSERT INTO kv (key, value, version, expires_us) VALUES"
    " (%L, decode(%L, ''hex''), %s, %s);', "
    "key, encode(value, 'hex'), version, coalesce(expires_us::text, 'NULL'))"
    " FROM kv ORDER BY key"
)
comptime _DUMP_FEED = (
    "SELECT format('INSERT INTO feed (rev, key, kind, value) VALUES (%s, %L,"
    " %s, %s);', rev, key, kind, "
    "CASE WHEN value IS NULL THEN 'NULL' ELSE format('decode(%L, ''hex'')',"
    " encode(value, 'hex')) END) "
    "FROM feed ORDER BY rev"
)


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _sixteen() -> List[UInt8]:
    """The sixteen bytes 0x00 to 0x0f."""
    var out = List[UInt8]()
    for i in range(16):
        out.append(UInt8(i))
    return out^


def _channels() -> List[String]:
    """The two channels the notify tests listen on."""
    var out = List[String]()
    out.append("js_test_queue")
    out.append('js test "host"')
    return out^


def _notice(channel: String, payload: String) -> List[Notice]:
    """One notice, as the list `Store.notify` takes."""
    var out = List[Notice]()
    out.append(Notice(channel, payload))
    return out^


def _made(server: TestServer, db: String) raises -> PostgresConfig:
    """A new database `db` with the store's tables made as the installer
    would make them, and its configuration."""
    server.create_database(db)
    var config = PostgresConfig.parse(server.config_url(db))
    apply(config.copy(), embedded(), latest())
    return config^


def _listening(config: PostgresConfig) raises -> Listener:
    """A listener of `config`'s database on the two channels, connected and
    listening."""
    var listener = Listener(
        config.copy().with_application_name(_LISTENING), _channels()
    )
    var heard = listener.next(_LONG_NS)
    assert_true(heard.is_listening(), "the first thing a listener says")
    return listener^


def _commit_put(store: _Pg, key: String, value: String) raises:
    """A put of `key` that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.absent()))
    assert_true(outcome.is_ok(), "the put of " + key + " commits")


def _expect_notice(
    mut listener: Listener, channel: String, payload: String, what: String
) raises:
    """The listener's next call hears the notice `payload` on `channel`."""
    var heard = listener.next(_LONG_NS)
    assert_true(heard.is_notice(), what + ": a notice was heard")
    assert_true(heard.notice() == Notice(channel, payload), what)


def _end_listener(server: TestServer, db: String) raises -> String:
    """Ends the listener's connection from the server's side, as a restart or
    an administrator would, and says how many connections it ended."""
    var rows = server.column(
        db,
        "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE"
        " datname = current_database() AND application_name = '"
        + _LISTENING
        + "'",
    )
    return rows[0]


def _dead_port() raises -> UInt16:
    """A port of 127.0.0.1 bound at port 0 and released, so that nothing
    listens there."""
    var listener = TcpListener.bind_loopback(port=UInt16(0), backlog=Int32(1))
    var port = listener.local_port()
    _ = listener^
    return port


def test_the_notices_a_store_sends_reach_a_listener_of_the_database(
    server: TestServer,
) raises:
    """The notices one store sends after its commit reach a listener on a
    connection of its own, each with its channel and payload, in the order
    sent, and a notice of a channel it does not listen on is not heard: the next
    thing heard after it is the listened one. Catches a store that sends
    nothing, a payload or channel lost or swapped, and a listener that hears
    every channel."""
    var config = _made(server, "notify_reach")
    var store = _Pg.open(config.copy())
    var listener = _listening(config)
    _commit_put(store, "job/a", "1")
    var notices = _notice("js_test_elsewhere", "not listened")
    notices.append(Notice(_channels()[0], ""))
    notices.append(Notice(_channels()[1], "host-a"))
    store.notify(notices)
    _expect_notice(listener, _channels()[0], "", "the first notice, empty")
    _expect_notice(listener, _channels()[1], "host-a", "the second notice")


def test_a_listener_with_nothing_to_hear_is_quiet_and_keeps_its_connection(
    server: TestServer,
) raises:
    """A listener with nothing to hear answers quiet at the end of its wait,
    and still hears the next notice. Catches a quiet wait taken for a lost
    connection (the listener would connect again, and say every waiter is to
    look again, at every quiet wait)."""
    var config = _made(server, "notify_quiet")
    var store = _Pg.open(config.copy())
    var listener = _listening(config)
    var quiet = listener.next(_QUIET_NS)
    assert_true(quiet.is_quiet(), "nothing was sent: quiet")
    store.notify(_notice(_channels()[0], "after the quiet"))
    _expect_notice(
        listener, _channels()[0], "after the quiet", "the notice after a quiet"
    )


def test_a_listener_whose_connection_ends_is_lost_then_listens_again(
    server: TestServer,
) raises:
    """A listener whose connection the server ends says it is lost (a
    disconnected store error), its next call makes the connection again and says
    so (listening), a notice sent while it had no connection is not heard after
    it (which is why listening means look again), and it hears the notices sent
    after. Catches a listener that never connects again, one that connects again
    without saying so (its caller's waiters would miss what was sent
    meanwhile), and one that listens on the new connection on nothing."""
    var config = _made(server, "notify_lost")
    var store = _Pg.open(config.copy())
    var listener = _listening(config)
    assert_equal(
        _end_listener(server, "notify_lost"), "1", "one listening connection"
    )
    var lost = listener.next(_LONG_NS)
    assert_true(lost.is_lost(), "an ended connection is lost")
    assert_true(
        lost.lost().is_disconnected(), "it is lost as a disconnection"
    )
    store.notify(_notice(_channels()[0], "while lost"))
    var again = listener.next(_LONG_NS)
    assert_true(again.is_listening(), "the next call listens again")
    var quiet = listener.next(_QUIET_NS)
    assert_true(quiet.is_quiet(), "the notice sent while lost is not heard")
    store.notify(_notice(_channels()[1], "after"))
    _expect_notice(listener, _channels()[1], "after", "the notice after")


def test_a_listener_that_cannot_connect_is_lost_at_each_call() raises:
    """A listener of a server it cannot reach (a port nothing listens on) says
    it is lost at each call, and does not raise or block. Catches a connect
    failure that is raised, or taken for a connection."""
    var url = (
        String("postgres://")
        + USER
        + ":"
        + PASSWORD
        + "@127.0.0.1:"
        + String(Int(_dead_port()))
        + "/nowhere?sslmode=disable"
    )
    var config = PostgresConfig.parse(url)
    var listener = Listener(config^, _channels())
    var first = listener.next(_LONG_NS)
    assert_true(first.is_lost(), "the first call is lost")
    var second = listener.next(_LONG_NS)
    assert_true(second.is_lost(), "the second call is lost")


def test_a_notice_the_server_refuses_is_dropped_and_the_store_goes_on(
    server: TestServer,
) raises:
    """A notice the server refuses (a payload over its 8000 bytes) fails
    nothing: the call returns, the store reads and writes on, and the notices
    sent after it are heard. Catches a refused notice that is raised (a write
    already committed would be reported failed) or that leaves the session
    broken."""
    var config = _made(server, "notify_refused")
    var store = _Pg.open(config.copy())
    var listener = _listening(config)
    store.notify(_notice(_channels()[0], "x" * 8001))
    _commit_put(store, "job/b", "2")
    assert_true(Bool(store.get("job/b")), "the store reads on")
    store.notify(_notice(_channels()[0], "next"))
    _expect_notice(listener, _channels()[0], "next", "the notice after")


def _fresh_rows(server: TestServer, db: String) raises -> PostgresConfig:
    """A new database `db` whose default search path is the store's schema,
    with the tables made."""
    var config = _made(server, db)
    server.execute(
        "postgres",
        'ALTER DATABASE "' + db + '" SET search_path TO ' + _SCHEMA,
    )
    return config^


def _dump(server: TestServer, db: String) raises -> String:
    """What the tables of `db`'s schema hold, as the SQL that puts it back: the
    five dump queries, one line per row."""
    var queries = List[String]()
    queries.append(String(_DUMP_HEAD))
    queries.append(String(_DUMP_WRITER))
    queries.append(String(_DUMP_COUNTERS))
    queries.append(String(_DUMP_KV))
    queries.append(String(_DUMP_FEED))
    var text = String()
    for q in queries:
        var rows = server.column(db, q)
        for i in range(len(rows)):
            text += rows[i]
            text += "\n"
    return text^


def _open_at(config: PostgresConfig, clock: ManualClock) raises -> _Pg:
    """A store on `config` on `clock`."""
    return _Pg.open(config.copy()).with_clock(clock.copy())


def _commit(store: _Pg, var txn: Txn) raises:
    """A transaction that must commit."""
    var outcome = store.txn(txn^)
    assert_true(outcome.is_ok(), "the transaction commits")


def _write_fixture(config: PostgresConfig) raises:
    """Writes the fixture through the store: put `a/1`, `a/2` (empty), `a/3`
    (sixteen bytes), `t/live` (ttl 3600 s) and `t/gone` (ttl 1 s) at 1000 s;
    the counter `jobs` three times; a delete of `a/1`; then at 1002 s a reap
    and a trim before revision 1."""
    var clock = ManualClock(_WRITE_NS)
    var store = _open_at(config, clock)
    _commit(store, Txn().put("a/1", "one", Cond.absent()))
    _commit(store, Txn().put("a/2", List[UInt8](), Cond.absent()))
    _commit(store, Txn().put("a/3", _sixteen(), Cond.absent()))
    _commit(store, Txn().put_ttl("t/live", "stays", 3600 * _SEC, Cond.absent()))
    _commit(store, Txn().put_ttl("t/gone", "goes", _SEC, Cond.absent()))
    for _ in range(3):
        _commit(store, Txn().next("jobs"))
    _commit(store, Txn().delete("a/1", Cond.any()))
    clock.advance_ns(_LAST_NS - _WRITE_NS)
    assert_equal(store.reap_expired(), 1, "the reap takes the one expired key")
    _ = store.trim_feed(Revision(1))


def _expect_row(
    store: _Pg,
    key: String,
    value: List[UInt8],
    version: UInt64,
    expires_ns: Optional[UInt64],
) raises:
    """`key` is live with `value`, `version` and the expiry `expires_ns`."""
    var row = store.get(key)
    assert_true(Bool(row), key + " is live")
    var got = row.value().copy()
    assert_true(got.value == value, key + ": the value")
    assert_equal(got.version.n, version, key + ": the version")
    if expires_ns:
        assert_true(Bool(got.expires_at), key + ": has an expiry")
        assert_equal(
            got.expires_at.value().ns, expires_ns.value(), key + ": the expiry"
        )
    else:
        assert_false(Bool(got.expires_at), key + ": has no expiry")


def _expect_keys(store: _Pg, prefix: String, want: List[String]) raises:
    """The live keys under `prefix`, in order, are `want`."""
    var rows = store.scan_prefix(prefix)
    var what = "the keys under '" + prefix + "' are " + String(len(want))
    assert_equal(len(rows), len(want), what)
    for i in range(len(want)):
        assert_equal(rows[i].key, want[i], what)


def _expect_change(
    row: Change,
    revision: UInt64,
    key: String,
    kind: String,
    value: List[UInt8],
) raises:
    """A feed row at `revision` for `key`, of kind "put" (with `value`),
    "delete" or "expire"."""
    var what = "feed row " + String(revision)
    assert_equal(row.revision.n, revision, what + ": the revision")
    assert_equal(row.key, key, what + ": the key")
    if kind == "put":
        assert_true(row.event.is_put(), what + ": a put")
        assert_true(row.event.value() == value, what + ": the value")
    elif kind == "delete":
        assert_true(row.event.is_delete(), what + ": a delete")
    else:
        assert_true(row.event.is_expire(), what + ": an expiry")


def _keys(*names: String) -> List[String]:
    """The names as a list."""
    var out = List[String]()
    for n in names:
        out.append(n)
    return out^


def _assert_fixture_content(store: _Pg) raises:
    """Everything the fixture holds, read through `store` (opened at 1002 s):
    the rows, the key lists, the head, the feed, the refused stale cursor, and
    the counter and the revisions going on."""
    assert_false(Bool(store.get("a/1")), "a/1 was deleted")
    _expect_row(store, "a/2", List[UInt8](), 2, Optional[UInt64]())
    _expect_row(store, "a/3", _sixteen(), 3, Optional[UInt64]())
    _expect_row(
        store, "t/live", _bytes("stays"), 4, Optional[UInt64](_LIVE_EXPIRES_NS)
    )
    assert_false(Bool(store.get("t/gone")), "t/gone expired and was reaped")
    _expect_keys(store, "a/", _keys("a/2", "a/3"))
    _expect_keys(store, "", _keys("a/2", "a/3", "t/live"))
    var head = store.head()
    assert_true(Bool(head), "the store has a head")
    assert_equal(head.value().n, UInt64(7), "the head")

    var page = store.changes(Revision(1), 100)
    assert_equal(len(page.rows), 6, "the feed rows 2 to 7")
    assert_equal(page.cursor.n, UInt64(7), "the cursor is the head")
    _expect_change(page.rows[0], 2, "a/2", "put", List[UInt8]())
    _expect_change(page.rows[1], 3, "a/3", "put", _sixteen())
    _expect_change(page.rows[2], 4, "t/live", "put", _bytes("stays"))
    _expect_change(page.rows[3], 5, "t/gone", "put", _bytes("goes"))
    _expect_change(page.rows[4], 6, "a/1", "delete", List[UInt8]())
    _expect_change(page.rows[5], 7, "t/gone", "expire", List[UInt8]())

    var stale = Optional[StoreError]()
    try:
        _ = store.changes(Revision(0), 100)
    except e:
        stale = Optional[StoreError](e.copy())
    assert_true(Bool(stale), "a read after revision 0 is refused")
    assert_true(stale.value() == StoreError.stale_cursor(Revision(0), Revision(1)), "the refusal: the feed is trimmed through 1")

    var counted = store.txn(Txn().next("jobs"))
    assert_true(counted.is_ok(), "the counter commits")
    assert_equal(len(counted.commit().counters), 1, "one counter value")
    assert_equal(counted.commit().counters[0], UInt64(4), "the counter continues after 3")
    assert_equal(counted.commit().revision.n, UInt64(7), "a counter takes no revision")
    var written = store.txn(Txn().put("a/4", "four", Cond.absent()))
    assert_true(written.is_ok(), "the put commits")
    assert_equal(written.commit().revision.n, UInt64(8), "the next revision after 7")
    _expect_row(store, "a/4", _bytes("four"), 8, Optional[UInt64]())


def test_the_golden_rows_load_and_hold_the_fixture(server: TestServer) raises:
    """The golden rows (the SQL the Rust store's rows dump as) load into a
    fresh schema, dump back as the golden byte for byte, and a store opened on
    them at 1002 s holds the fixture: `a/1` deleted, `a/2` empty at version 2,
    `a/3` of sixteen bytes at version 3, `t/live` at version 4 expiring at
    4600 s, `t/gone` reaped, the keys in order, the head 7, the feed rows 2 to 7
    with the stale cursor refused, the counter going on at 4 and the next
    revision 8. Catches a store that reads the Rust rows wrongly: a value
    decoded as text, an empty value as a missing one, an expiry in other units,
    a floor not derived from the feed, or a counter or revision that restarts."""
    var golden = Path(_GOLDEN).read_text()
    var config = _fresh_rows(server, "rows_load")
    server.execute("rows_load", "DELETE FROM kv; " + golden)
    var got = _dump(server, "rows_load")
    assert_true(
        got == golden,
        "the loaded rows dump as the golden.\ngolden:\n"
        + golden
        + "\ndumped:\n"
        + got,
    )
    var store = _open_at(config, ManualClock(_LAST_NS))
    _assert_fixture_content(store)


def test_the_golden_rows_are_what_the_store_writes(server: TestServer) raises:
    """The fixture written through the store (puts at 1000 s, the counter, a
    delete, then at 1002 s a reap and a trim) leaves rows that dump as the
    golden byte for byte; a mismatch prints both texts. Catches a change of the
    rows the store writes (their encoding, or the rules of revisions, expiry,
    reaping and trimming) that leaves the Rust store's rows behind."""
    var config = _fresh_rows(server, "rows_write")
    _write_fixture(config)
    var got = _dump(server, "rows_write")
    var golden = Path(_GOLDEN).read_text()
    assert_true(
        got == golden,
        "the rows the store writes are not the golden.\ngolden:\n"
        + golden
        + "\nwritten:\n"
        + got,
    )


def main() raises:
    var server = TestServer.start()
    test_the_notices_a_store_sends_reach_a_listener_of_the_database(server)
    test_a_listener_with_nothing_to_hear_is_quiet_and_keeps_its_connection(server)
    test_a_listener_whose_connection_ends_is_lost_then_listens_again(server)
    test_a_listener_that_cannot_connect_is_lost_at_each_call()
    test_a_notice_the_server_refuses_is_dropped_and_the_store_goes_on(server)
    test_the_golden_rows_load_and_hold_the_fixture(server)
    test_the_golden_rows_are_what_the_store_writes(server)
    print("test_postgres_listen_rows: PASS")
