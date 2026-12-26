# =============================================================================
# conn.mojo: one server session, with the runtime komira's client needs.
#
# The port of crates/js-state/src/postgres/conn.rs (`Conn`, `Conn::connect`).
# It is shared by the schema runner (`schema.mojo`) and the store's session
# pool.
#
# `Conn::connect` is the one place a session is made: from a `PostgresConfig`
# (its TLS mode and application name, through `pg_config()`), then the session
# statements it is given.
#
# Differences from the Rust code:
# - komira's `PgConnection` owns no runtime: a `Conn` owns a
#   `BlockingRuntime[NoopSink]` and passes its reactor to every call. The
#   runtime and the session are one value, so a `Conn` is moved whole.
# - Rust's `off_runtime` (a blocking client made safe inside a tokio runtime),
#   its thread counter (`moved`) and the per-thread statement count
#   (`sent_on_this_thread`) do not exist here: there is no tokio runtime and
#   no thread is started for a call. `sent` counts the messages of this
#   session only; the store adds up the sessions it holds.
# - Rust's `Dial` (the client's settings, the TLS settings and the session
#   statements in one value) is the `PostgresConfig` and the `session_sql`
#   given to `Conn.open`.
# - `connection_lost` and the error classes are in `fail.mojo`: a failed call
#   raises a `Fail` made from komira's error text and whether the session is
#   now closed (`PgConnection.closed()`).
# - Rust's `notice` (the next notice of a channel the session listens on) is
#   not here: `Listener` (`listen.mojo`) uses komira's `PgListener`.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_statement import PreparedStatement
from db_postgres.wire.pg_types import PgRows, PgValue

from .config import PostgresConfig
from .fail import Fail

# The runtime a session drives its client with.
comptime _Rt = BlockingRuntime[NoopSink]


struct Conn(Movable):
    """One server session: komira's client, the runtime it runs on, and the
    count of messages that carried statements to the server (each a round
    trip). Every call that fails raises a `Fail`, which says whether the
    session is now closed."""

    var _rt: _Rt
    var _pg: PgConnection
    var _sent: UInt64

    def __init__(
        out self, config: PostgresConfig, session_sql: String
    ) raises Fail:
        try:
            self._rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        except e:
            raise Fail.pg(String(e), False)  # cov: unreachable BlockingRuntime.new with a no-op sink does not fail on this host
        self._sent = 0
        ref reactor = self._rt.reactor()
        try:
            self._pg = PgConnection.connect[_Rt](reactor, config.pg_config())
        except e:
            # No session was made. `closed` is False: a server's refusal (a
            # role's connection limit, a missing database) is told by its
            # SQLSTATE, and only a failure that is not the server's (the
            # network, a closed socket) reads as a lost connection.
            raise Fail.pg(String(e), False)
        if len(session_sql.as_bytes()) > 0:
            _ = self.execute(session_sql)

    @staticmethod
    def open(config: PostgresConfig, session_sql: String) raises Fail -> Conn:
        """Connects as `config` says (its TLS mode and application name) and
        runs `session_sql`, when it is not empty, as the session's first
        statements."""
        return Conn(config, session_sql)

    def execute(mut self, sql: String) raises Fail -> Int:
        """Runs `sql` (simple protocol; several statements are allowed); the
        number of rows the last of them changed."""
        self._sent += 1
        ref reactor = self._rt.reactor()
        try:
            return Int(self._pg.execute[_Rt](reactor, sql))
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def query(mut self, sql: String) raises Fail -> PgRows:
        """Runs `sql` (simple protocol) and returns its rows, in text form."""
        self._sent += 1
        ref reactor = self._rt.reactor()
        try:
            return self._pg.query[_Rt](reactor, sql)
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def prepare(mut self, sql: String) raises Fail -> PreparedStatement:
        """Prepares `sql` on the server. A prepare carries no statement to
        run, so it is not counted."""
        ref reactor = self._rt.reactor()
        try:
            return self._pg.prepare[_Rt](reactor, sql)
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def query_prepared(
        mut self, st: PreparedStatement, params: List[PgValue]
    ) raises Fail -> PgRows:
        """Runs a prepared statement with `params`; its rows, in binary
        form."""
        self._sent += 1
        ref reactor = self._rt.reactor()
        try:
            return self._pg.query_prepared[_Rt](reactor, st, params)
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def execute_prepared(
        mut self, st: PreparedStatement, params: List[PgValue]
    ) raises Fail -> Int:
        """Runs a prepared statement with `params`; the number of rows it
        changed."""
        self._sent += 1
        ref reactor = self._rt.reactor()
        try:
            return Int(self._pg.execute_prepared[_Rt](reactor, st, params))
        except e:
            raise Fail.pg(String(e), self._pg.closed())

    def closed(self) -> Bool:
        """Whether the session is closed (the server ended it, the network
        failed under a call, or `close` was called)."""
        return self._pg.closed()

    def close(mut self):
        """Ends the session."""
        self._pg.close()

    def sent(self) -> UInt64:
        """The messages that carried statements to the server on this
        session: one per call of `execute`, `query`, `query_prepared` and
        `execute_prepared`, however many statements its text holds. A prepare
        is not counted."""
        return self._sent
