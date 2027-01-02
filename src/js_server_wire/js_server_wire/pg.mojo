# =============================================================================
# pg.mojo: the database side of a test: a lock the test holds on the store's
# table, and what `pg_stat_activity` says of the program's sessions.
#
# `HeldLock` opens a session of its own, begins a transaction and takes the
# store's key-value table (`kv`, js_state's Postgres back end) in ACCESS
# EXCLUSIVE mode: every store call of the program then waits on it, holding
# the session it took, until `release` commits. A test can so hold requests
# of the program running for as long as it needs, with no timing.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire.connection import PgConnection

from js_state.postgres.config import DEFAULT_SCHEMA, PostgresConfig
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer

comptime _Rt = BlockingRuntime[NoopSink]

comptime APPLICATION = "js-lease-server"
"""The application name the program's sessions carry."""


struct HeldLock(Movable):
    """The store's `kv` table, locked by a transaction of the test's."""

    var rt: _Rt
    var conn: PgConnection
    var held: Bool

    def __init__(out self, server: TestServer, database: String) raises:
        """Locks `kv` of `database` on `server` until `release`."""
        self.rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = self.rt.reactor()
        self.conn = PgConnection.connect[_Rt](reactor, server.config(database))
        _ = self.conn.execute[_Rt](reactor, "BEGIN; LOCK TABLE " + String(DEFAULT_SCHEMA) + ".kv IN ACCESS EXCLUSIVE MODE")
        self.held = True

    def release(mut self) raises:
        """Commits: every call waiting on the lock goes on."""
        if not self.held:
            return
        self.held = False
        ref reactor = self.rt.reactor()
        _ = self.conn.execute[_Rt](reactor, "COMMIT")

    def __deinit__(deinit self):
        self.conn.close()
        _ = self.rt^


def state_database(server: TestServer, database: String) raises -> String:
    """Creates `database` with the state schema at its latest version (the
    schema an installer applies before the program starts, as J10's tests
    apply it) and answers its connection URL."""
    server.create_database(database)
    var url = server.config_url(database)
    _ = apply(PostgresConfig.parse(url), embedded(), latest())
    return url^


def sessions(server: TestServer, database: String) raises -> Int:
    """How many sessions of the program are open on `database`."""
    var rows = server.column(
        database,
        "SELECT count(*) FROM pg_stat_activity WHERE application_name = '"
        + String(APPLICATION)
        + "' AND datname = '"
        + database
        + "'",
    )
    return atol(rows[0])


def waiting(server: TestServer, database: String) raises -> Int:
    """How many sessions of the program on `database` wait on a lock."""
    var rows = server.column(
        database,
        "SELECT count(*) FROM pg_stat_activity WHERE application_name = '"
        + String(APPLICATION)
        + "' AND datname = '"
        + database
        + "' AND wait_event_type = 'Lock'",
    )
    return atol(rows[0])
