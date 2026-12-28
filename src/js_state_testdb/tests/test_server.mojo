"""js_state_testdb: the test server starts, takes SCRAM sessions on loopback, keeps `synchronous_commit` on, and stops.

What each test holds:

  1. A started server takes a session as `USER` with `PASSWORD` over 127.0.0.1, in a database it made, and runs
     a statement there; its `synchronous_commit` is `on` (the store refuses a session where it is not) and its
     password method is SCRAM-SHA-256.
  2. A wrong password is refused: the server takes SCRAM only, so a client that does not know the password gets
     nothing (a server left on `trust` would let it in).
  3. A stopped server takes no connection, and a second stop does nothing.
  4. Two servers run side by side, each on a port of its own, each with its own databases.
  5. A directory with no PostgreSQL in it is refused, naming the program it looked for.
  6. A statement that fails raises the server's error, and the server takes the next call.
  7. A server dropped without a stop is stopped by its destruction.
"""

from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_config import PgConfig

from js_state_testdb import PASSWORD, TestServer, USER

comptime BRT = BlockingRuntime[NoopSink]


def _query_one(config: PgConfig, sql: String) raises -> String:
    """The first column of the first row `sql` answers, read as text, on a
    session of its own."""
    var rt = BRT.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var conn = PgConnection.connect[BRT](reactor, config.copy())
    var rows = conn.query[BRT](reactor, sql)
    var answer = rows.row(0).get_text(0)
    conn.close()
    return answer


def _connect_refusal(config: PgConfig) -> String:
    """The text of the error a connection with `config` raises, or empty when
    it connected."""
    try:
        var rt = BRT.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var conn = PgConnection.connect[BRT](reactor, config.copy())
        conn.close()
        return String()
    except e:
        return String(e)


def test_a_started_server_takes_a_scram_session_in_a_database_it_made() raises:
    """Catches a server that does not start, listens elsewhere, makes no
    database, runs with `synchronous_commit` off, or lets a client in without
    SCRAM."""
    var server = TestServer.start()
    assert_true(server.port > 0, "a port was chosen")
    server.create_database("made_here")
    var config = server.config("made_here")
    assert_equal(config.host, "127.0.0.1")
    assert_equal(config.user, USER)
    assert_equal(config.password, PASSWORD)
    assert_equal(_query_one(config, "SELECT current_database()"), "made_here")
    assert_equal(_query_one(config, "SHOW synchronous_commit"), "on")
    assert_equal(_query_one(config, "SHOW password_encryption"), "scram-sha-256")
    assert_equal(
        _query_one(config, "SELECT count(*)::text FROM pg_hba_file_rules WHERE auth_method <> 'scram-sha-256'"),
        "0",
        "every rule of pg_hba.conf asks for SCRAM",
    )
    assert_equal(
        server.config_url("made_here"),
        "postgres://" + USER + ":" + PASSWORD + "@127.0.0.1:" + String(Int(server.port)) + "/made_here?sslmode=disable",
    )
    server.stop()


def test_a_wrong_password_is_refused() raises:
    """Catches a server whose rules let a client in without the password."""
    var server = TestServer.start()
    var config = server.config("postgres")
    config.password = "not-the-password"
    var refused = _connect_refusal(config)
    assert_true(refused.byte_length() > 0, "a wrong password connected")
    assert_true("28P01" in refused, "the server's own refusal (invalid_password): " + refused)
    server.stop()


def test_a_stopped_server_takes_no_connection_and_stops_once() raises:
    """Catches a stop that leaves the server running, or a second stop that
    fails."""
    var server = TestServer.start()
    var config = server.config("postgres")
    assert_equal(_query_one(config, "SELECT 1::text"), "1")
    server.stop()
    assert_true(_connect_refusal(config).byte_length() > 0, "the stopped server took a connection")
    server.stop()


def test_two_servers_run_side_by_side() raises:
    """Catches servers that share a port, a cluster or a database."""
    var first = TestServer.start()
    var second = TestServer.start()
    assert_true(first.port != second.port, "each server has a port of its own")
    assert_true(first.dir != second.dir, "each server has a cluster of its own")
    first.create_database("only_in_first")
    assert_equal(_query_one(first.config("only_in_first"), "SELECT current_database()"), "only_in_first")
    var missing = _connect_refusal(second.config("only_in_first"))
    assert_true("3D000" in missing, "the second server has no such database (invalid_catalog_name): " + missing)
    first.stop()
    second.stop()


def test_a_directory_without_postgresql_is_refused_by_name() raises:
    """Catches a start that runs nothing and waits, or fails without saying
    what it looked for."""
    var refused = String()
    try:
        var server = TestServer.start_in("no-such-postgres")
        server.stop()
    except e:
        refused = String(e)
    assert_true(refused.startswith("the test server needs PostgreSQL at no-such-postgres (test_data stages it); "), refused)
    assert_true(refused.endswith("/no-such-postgres/bin/postgres is not there"), refused)


def test_a_failing_statement_raises_the_servers_error_and_the_server_goes_on() raises:
    """A statement or query the server refuses raises with the server's code,
    and the server answers the next call. Catches an `execute` or `column`
    that swallows the server's error, or leaves the server unable to take the
    next call after one."""
    var server = TestServer.start()
    var failed = String()
    try:
        server.execute("postgres", "SELECT * FROM no_such_table_here")
    except e:
        failed = String(e)
    assert_true("42P01" in failed, "the server's own error (undefined_table): " + failed)
    server.execute("postgres", "SELECT 1")
    var asked = String()
    try:
        _ = server.column("postgres", "SELECT name FROM no_such_table_here")
    except e:
        asked = String(e)
    assert_true("42P01" in asked, "a query's error is the server's too: " + asked)
    assert_equal(server.column("postgres", "SELECT 2::text")[0], "2")
    server.stop()


def _start_and_drop(mut config: PgConfig) raises:
    """Starts a server, records its client configuration in `config`, and
    returns without stopping it."""
    var server = TestServer.start()
    config = server.config("postgres")
    # The server's last use, so it lives until the query has answered.
    assert_equal(server.column("postgres", "SELECT 1::text")[0], "1")


def test_a_server_dropped_without_a_stop_is_stopped() raises:
    """A server that goes out of use without `stop()` is stopped by its
    destruction: its port refuses a connection afterwards. Catches a
    destructor that leaves a server running when the test never stopped it."""
    var config = PgConfig(String("127.0.0.1"), UInt16(0), USER, PASSWORD, String("postgres"))
    _start_and_drop(config)
    assert_true(config.port > 0, "the dropped server's port was recorded")
    assert_true(_connect_refusal(config).byte_length() > 0, "the dropped server took a connection")


def main() raises:
    test_a_started_server_takes_a_scram_session_in_a_database_it_made()
    test_a_wrong_password_is_refused()
    test_a_stopped_server_takes_no_connection_and_stops_once()
    test_two_servers_run_side_by_side()
    test_a_directory_without_postgresql_is_refused_by_name()
    test_a_failing_statement_raises_the_servers_error_and_the_server_goes_on()
    test_a_server_dropped_without_a_stop_is_stopped()
    print("test_server: PASS")
