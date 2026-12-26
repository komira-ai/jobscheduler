# =============================================================================
# session.mojo: one connection of the store's pool with its statements
# prepared.
#
# The port of `Session`, `connect` and `Session::note_failure` of
# crates/js-state/src/postgres/session.rs (the pool is `pool.mojo`, the
# statements `statements.mojo`).
#
# Every session is checked when it connects: the server must make a commit
# durable before it acknowledges it (`synchronous_commit` on), or the store
# refuses to run. The first connection of a store also refuses a schema outside
# what this build supports; later ones do not, so a serving child keeps working
# when the installer migrates under it.
#
# Differences from the Rust code: the session's connection is a `Conn`
# (`conn.mojo`), which raises a `Fail` made from komira's error text, and
# `note_failure` reads the severity out of that text (`PgError[<SEVERITY>
# <SQLSTATE>]: ...`) where Rust asks the typed error. `reported` is new: it is
# how many of the connection's statement messages the pool has already added
# to the store's count.
# =============================================================================

from .config import PostgresConfig
from .conn import Conn
from .fail import Fail, server_error
from .schema import check_conn, require_durable
from .statements import Statements


struct Session(Movable):
    """One connection and its prepared statements."""

    var conn: Conn
    var st: Statements
    # Set when the connection is in an unknown state; the pool drops it.
    var broken: Bool
    # The messages of `conn` the pool has counted.
    var reported: UInt64

    def __init__(out self, var conn: Conn, var st: Statements):
        self.conn = conn^
        self.st = st^
        self.broken = False
        self.reported = 0

    def note_failure(mut self, fail: Fail):
        """Records a failed call on this session. Only an error the server
        answered with, and that leaves the connection open (a statement
        refused, severity `ERROR`), keeps the session fit for reuse. Any other
        error (a lost connection, a `FATAL` the server sent as it closed the
        connection) marks it broken, without asking whether the connection
        reads closed: the client can report the error to the caller before it
        notices the end, and the pool would hand the dead session out again."""
        var parsed = server_error(fail.text)
        if parsed and parsed.value().severity == "ERROR":
            return
        self.broken = True


def connect(
    config: PostgresConfig, judge: Bool
) raises Fail -> Session:
    """Opens a connection with the configuration's TLS mode and session
    limits. `judge` (the first connection of a store) also refuses a schema
    outside what `config` supports."""
    var conn = Conn.open(config, config.timeouts().session_sql())
    try:
        require_durable(conn)
    except e:
        raise Fail.refused(String(e))
    if judge:
        try:
            _ = check_conn(conn, config.schema(), config.supported())
        except e:
            raise Fail.refused(String(e))
    _ = conn.execute(
        "SET search_path TO "
        + config.schema()
        + "; SET default_transaction_isolation = 'read committed'"
    )
    var st = Statements.prepare(conn)
    return Session(conn^, st^)
