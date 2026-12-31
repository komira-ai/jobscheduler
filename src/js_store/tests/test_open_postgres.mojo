# =============================================================================
# test_open_postgres.mojo: the open of a Postgres store (js_store.server_store),
# against a server of its own (src/js_state_testdb).
#
# The Postgres arm of `ServerStore::open` (crates/js-lease-server/src/store.rs).
# The cases:
#   * a database with the state schema is opened: the store holds no file lock,
#     serves a transaction, says `the store is open`, keeps the database for the
#     server's listener only when it listens, and judges expiry by the clock it is
#     given, when it is given one;
#   * a database with no schema is refused naming the store's flag, with
#     `the store could not be opened: ` and the installer's words, and the
#     refusal never holds the password of the connection URL;
#   * a server that is not there (stopped: its port is closed) is refused the
#     same way.
#
# Differences from the Rust code: there is no login check before the open
# (`reach`): a refused login is told by the open's own error.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs._log import LogSink
from js_state import Cond, Txn
from js_state.postgres import PostgresConfig
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import PASSWORD, TestServer

from js_store.names import StoreNames
from js_store.server_store import open_postgres

comptime _DB = "open_test"


def _config(server: TestServer, schema: String) raises -> PostgresConfig:
    """A configuration of `schema` in the test database."""
    return PostgresConfig.parse(server.config_url(_DB)).with_schema(schema)


def test_a_database_with_the_schema_is_opened(server: TestServer) raises:
    """The store holds no lock, serves a put, and keeps the database to
    listen to only when asked to."""
    var config = _config(server, "s_open")
    _ = apply(config, embedded(), latest())
    var sink = LogSink.capturing()
    var listening = open_postgres[ManualClock](
        config, StoreNames.flags(), Optional[ManualClock](), True, sink
    )
    assert_false(listening.is_locked())
    assert_true(Bool(listening.shared))
    assert_true(listening.store()[].txn(Txn().put("k", "v", Cond.any())).is_ok())
    assert_equal(sink.text(), String("INFO the store is open") + "\n")
    var quiet = open_postgres[ManualClock](
        config, StoreNames.file(), Optional[ManualClock](), False, LogSink()
    )
    assert_false(Bool(quiet.shared))
    assert_true(Bool(quiet.store()[].get("k")))
    var timed = open_postgres[ManualClock](
        config, StoreNames.flags(), Optional[ManualClock](ManualClock()), False, LogSink()
    )
    assert_true(Bool(timed.store()[].get("k")))


def test_a_database_without_the_schema_is_refused(server: TestServer) raises:
    """The refusal names the flag, says the store could not be opened, and
    does not hold the password."""
    var refused = String()
    try:
        var store = open_postgres[ManualClock](
            _config(server, "s_none"), StoreNames.flags(), Optional[ManualClock](), True, LogSink()
        )
        _ = store^
    except e:
        refused = String(e)
    assert_true(refused.startswith("--store: the store could not be opened: "), refused)
    assert_false(String(PASSWORD) in refused, refused)


def test_a_server_that_is_not_there_is_refused(var server: TestServer) raises:
    """A stopped server's port is closed: the refusal is the same kind."""
    var config = _config(server, "s_gone")
    server.stop()
    var refused = String()
    try:
        var store = open_postgres[ManualClock](
            config, StoreNames.file(), Optional[ManualClock](), False, LogSink()
        )
        _ = store^
    except e:
        refused = String(e)
    assert_true(refused.startswith("server.store: the store could not be opened: "), refused)
    assert_false(String(PASSWORD) in refused, refused)


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    test_a_database_with_the_schema_is_opened(server)
    test_a_database_without_the_schema_is_refused(server)
    test_a_server_that_is_not_there_is_refused(server^)
    print("test_open_postgres: PASS")
