# =============================================================================
# serving.mojo: whether a server process is connected to the database, for the
# update hook: there is no lock to ask about, so the answer is read from the
# sessions themselves.
#
# The port of crates/js-state/src/postgres/serving.rs. A server process keeps
# at least one session open to the database under the application name its
# configuration gives it (`PostgresConfig.with_application_name`) for as long
# as it runs, and none once it has exited, so the oldest such session says who
# is serving and since when. The probe reads `pg_stat_activity` on a connection
# of its own, takes no lock and writes nothing. It is for an install that runs
# one instance, which is how a unit is stopped and started by the hook; with
# several instances on the database the oldest of them is the one reported, and
# nothing is decided from it.
#
# Differences from the Rust code:
# - The failure is a `ProbeFailed` (the text of Rust's `Err(String)`): the
#   server's answer by its SQLSTATE alone, anything else as the client says it
#   (komira's text of a failed connect).
# - The connection is opened as the schema check opens it (`Conn.open` with the
#   configuration's session statements).
# =============================================================================

from db_postgres.wire.pg_types import PgValue

from .config import PostgresConfig
from .conn import Conn
from .fail import Fail, describe, server_error
from .rows import unreadable

# The oldest session of the connection's database under the application name
# `$1`, other than the probe's own, and when its backend started, in
# microseconds since the Unix epoch. `backend_start` is NULL when the probing
# role may not see the session's details (another role, without
# `pg_read_all_stats`); such a session does not show its application name
# either, so it is not found.
comptime OLDEST = (
    "SELECT pid, (extract(epoch FROM backend_start) * 1000000)::bigint "
    "FROM pg_stat_activity "
    "WHERE datname = current_database() AND application_name = $1 "
    "AND pid <> pg_backend_pid() "
    "ORDER BY backend_start, pid LIMIT 1"
)


struct ProbeFailed(Copyable, Movable, Equatable, Writable):
    """Why the probe could not say who is connected. Its text carries neither
    the URL nor the password."""

    var message: String
    """The words of the failure."""

    def __init__(out self, var message: String):
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _refusal(failure: Fail) -> ProbeFailed:
    """A failed call: the server's answer by its SQLSTATE alone (the server's
    text can quote the role or the database), anything else as the client says
    it."""
    var parsed = server_error(failure.text)
    if parsed:
        return ProbeFailed(
            "the server refused (SQLSTATE " + parsed.value().code + ")"
        )
    return ProbeFailed(describe(failure.text))


def _oldest(mut conn: Conn, var application: String) raises Fail -> Optional[String]:
    """The holder text of the oldest session under `application`, if any."""
    var statement = conn.prepare(OLDEST)
    var params = List[PgValue]()
    params.append(PgValue.text(application^))
    var rows = conn.query_prepared(statement, params)
    if rows.__len__() == 0:
        return None
    try:
        var pid = rows.row(0).get_int4(0)
        var started = rows.row(0).get_opt_int8(1)
        return Optional[String](
            String(Int(pid)) + "@" + String(Int(started.or_else(0)))
        )
    except e:
        raise unreadable(e)  # cov: unreachable the statement fixes the two columns (int4 and bigint) the client reads


def probe(config: PostgresConfig) raises ProbeFailed -> Optional[String]:
    """The oldest session of the database `config` names that is under
    `config`'s application name, read without taking a lock: none when no
    process is connected under that name, else `<pid>@<backend start>` (the
    start in microseconds since the Unix epoch, 0 when the role may not see
    it).

    Raises `ProbeFailed` when the server cannot be reached or refuses the login
    or the query; its text carries neither the URL nor the password."""
    var conn: Conn
    try:
        conn = Conn.open(config, config.timeouts().session_sql())
    except failure:
        raise _refusal(failure)
    var found = Optional[String]()
    try:
        found = _oldest(conn, config.application_name())
    except failure:
        conn.close()
        raise _refusal(failure)
    conn.close()
    return found^
