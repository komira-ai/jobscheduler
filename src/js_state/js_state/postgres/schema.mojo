# =============================================================================
# schema.mojo: the state database's schema: versioned migrations, the
# `schema_version` table, and the check a process makes before it serves.
#
# The port of crates/js-state/src/postgres/schema.rs, without the lint
# (`lint.mojo`).
#
# `kbf-installer` owns the schema. Its `setup` creates it and every update
# applies the new release's migrations before the new child starts (`apply`).
# The store that serves never creates or changes a table: `PostgresStore.open`
# judges the version once, on its first connection (`check_conn`), and refuses
# with one line when it is outside what the binary supports. The check runs at
# start only: a child that is serving keeps its pooled and new connections when
# the installer migrates under it.
#
# Migrations. Each is a SQL file embedded in the binary (`migrations.mojo`),
# numbered from 1 with no gap, applied in order, each in its own transaction
# that also records the row in `schema_version`, under an advisory lock so two
# installers do not race. The first line of a file says
# `-- kbf-migration: expand` or `contract`; the lint (`lint.mojo`) holds an
# expand file to adding only, and every file to no transaction control and no
# dynamic SQL. `apply` never runs a contract step.
#
# Supported range. A binary supports versions `min..=max` (`Supported`, from
# `config.mojo`, re-exported here). A schema above `max` is still served when
# every row above it is `expand`; a `contract` row above `max`, a version below
# `min`, or no schema at all is refused.
#
# Differences from the Rust code:
# - `apply_within` does not bound the connect to `CONNECT_LIMIT_NS`: komira's
#   client has no connect timeout, so a server that accepts a connection and
#   never answers holds the call. `CONNECT_LIMIT_NS` is kept (10 s) for the
#   caller that wants to bound the call from outside.
# - The error of a failed call is a `Fail` (`fail.mojo`) made from komira's
#   text. `describe_refusal` reads the severity and SQLSTATE from that text
#   (`server_error`), so the reduction of a FATAL, the lock timeout (55P03,
#   Busy) and the duplicate table (42P07, the hint) are tests of it.
# - `SchemaError` is one struct with a kind, as `ConfigError` is; its variants
#   are built by functions named after them. The Rust `From` conversions are
#   `_database` and `_lock_or`.
# - A duration is nanoseconds (`apply_within`'s `lock_wait_ns`).
# - The rows of `schema_version` are read with the simple protocol (text), and
#   the statements with a parameter are prepared and run with binary
#   parameters; the statement texts are Rust's.
# - The first non-empty line of a migration is trimmed of ASCII white space
#   (Rust's `trim` trims Unicode white space too).
# - `embedded()` aborts when an embedded file fails its lint, where Rust
#   panics; a test refuses that, so a release never ships one.
# =============================================================================

from db_postgres.wire.pg_statement import PreparedStatement
from db_postgres.wire.pg_types import PgRows, PgValue
from std.os import abort

from .._debug import debug_quoted
from .config import PostgresConfig, Supported
from .conn import Conn
from .fail import Fail, server_error
from .lint import lint
from .migrations import MIGRATION_0001, MIGRATION_0002

# The oldest schema version this build runs against. Raise it in the release
# that follows a `contract` migration, in the same commit. The start check
# accepts every version from here up to the newest this build embeds: a schema
# that is behind is served as it is, because each migration since is an expand
# step and the installer brings the schema forward first.
comptime MIN_SUPPORTED: UInt32 = 1

# The longest a schema call may be asked to wait to reach the server, in
# nanoseconds (not applied by `apply_within`: see the banner).
comptime CONNECT_LIMIT_NS: UInt64 = 10_000_000_000

# How many migrations this crate embeds (`embedded`): the newest is this
# number. Version 2, the writer generation table, is no longer read or written
# by any release; its migration stays (a database records it by number and
# name).
comptime _EMBEDDED_COUNT = 2

# Taken (transaction-scoped) by every schema change: the installer's `apply`
# and `setup` serialise on it, so two installers racing apply a migration
# once. The key is `hashtext('kbf-state-schema')`; it is a fixed string, so
# every installer and every release computes the same key, and nothing else
# in the database may take an advisory lock on that value. It never changes.
comptime _LOCK = "SELECT pg_advisory_xact_lock(hashtext('kbf-state-schema'))"

# The SQLSTATE of a lock wait that ran out (`lock_not_available`) and of a
# table that exists (`duplicate_table`).
comptime _LOCK_NOT_AVAILABLE = "55P03"
comptime _DUPLICATE_TABLE = "42P07"


# ---- Kind ---------------------------------------------------------------------


struct Kind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a migration leaves the previous release working: `Kind.EXPAND`
    (only adds) or `Kind.CONTRACT` (removes what an earlier release stopped
    using). It writes the text the database records."""

    # Which kind, one of the members below.
    var value: UInt8

    def __init__(out self, value: UInt8):
        """The kind numbered `value` (use the members, not numbers)."""
        self.value = value

    # Only adds; the previous release keeps working.
    comptime EXPAND = Kind(0)
    # Removes what an earlier release stopped using.
    comptime CONTRACT = Kind(1)

    def as_str(self) -> String:
        """`expand` or `contract`, as `schema_version.kind` records it."""
        if self.value == 0:
            return String("expand")
        return String("contract")

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `expand` or `contract`."""
        writer.write(self.as_str())


# ---- SchemaError ----------------------------------------------------------------


struct SchemaError(Copyable, Movable, Equatable, Writable):
    """Why the schema was refused, or could not be read or changed. Each
    message is one line and never carries the connection URL, and a server's
    refusal of the connection is reduced to its SQLSTATE (`describe_refusal`),
    so it names no role, database or host. `kind` is one of the constants of
    this struct; its text form is the Rust error's `Display`."""

    # No `schema_version` rows.
    comptime NOT_INITIALISED: UInt8 = 0
    # Below the oldest version this binary runs against.
    comptime TOO_OLD: UInt8 = 1
    # Above the newest, and changed in a way the previous release cannot run on.
    comptime TOO_NEW: UInt8 = 2
    # The installer embeds older migrations than the database has.
    comptime DATABASE_AHEAD: UInt8 = 3
    # The release needs a schema this installer does not embed.
    comptime NOT_SHIPPED: UInt8 = 4
    # A pending migration is a contract step.
    comptime CONTRACT_PENDING: UInt8 = 5
    # An expand migration that is not.
    comptime DESTRUCTIVE: UInt8 = 6
    # Refused in any migration.
    comptime FORBIDDEN: UInt8 = 7
    # No `-- kbf-migration: expand|contract` first line.
    comptime NO_KIND: UInt8 = 8
    # The set is not numbered 1, 2, 3 ... in order.
    comptime NUMBERING: UInt8 = 9
    # The database's rows skip a version.
    comptime GAP: UInt8 = 10
    # A migration's own statements failed; its transaction was rolled back.
    comptime FAILED: UInt8 = 11
    # Another installer holds the schema lock, or a table is in use, for
    # longer than the caller waits.
    comptime BUSY: UInt8 = 12
    # The server cannot be reached, or refused something outside a migration.
    comptime DATABASE: UInt8 = 13

    # Which error this is.
    var kind: UInt8
    # The numbers the kind carries, in the order of its constructor.
    var a: UInt32
    var b: UInt32
    var c: UInt32
    var d: UInt32
    # A migration's name (`FAILED`), and what the lint or the server said.
    var name: String
    var text: String

    def __init__(
        out self,
        kind: UInt8,
        a: UInt32,
        b: UInt32,
        c: UInt32,
        d: UInt32,
        var name: String,
        var text: String,
    ):
        self.kind = kind
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.name = name^
        self.text = text^

    @staticmethod
    def not_initialised() -> Self:
        """The database has no schema."""
        return Self(Self.NOT_INITIALISED, 0, 0, 0, 0, String(), String())

    @staticmethod
    def too_old(found: UInt32, min: UInt32, max: UInt32) -> Self:
        """The database is at `found`, below the `min` to `max` supported."""
        return Self(Self.TOO_OLD, found, min, max, 0, String(), String())

    @staticmethod
    def too_new(
        found: UInt32, min: UInt32, max: UInt32, contract: UInt32
    ) -> Self:
        """The database is at `found`, past the `min` to `max` supported, and
        `contract` is the first contract migration above `max`."""
        return Self(Self.TOO_NEW, found, min, max, contract, String(), String())

    @staticmethod
    def database_ahead(found: UInt32, newest: UInt32) -> Self:
        """The database is at `found`; this installer embeds up to `newest`."""
        return Self(Self.DATABASE_AHEAD, found, newest, 0, 0, String(), String())

    @staticmethod
    def not_shipped(wanted: UInt32, newest: UInt32) -> Self:
        """The release wants `wanted`; this installer embeds up to `newest`."""
        return Self(Self.NOT_SHIPPED, wanted, newest, 0, 0, String(), String())

    @staticmethod
    def contract_pending(version: UInt32) -> Self:
        """Migration `version` is a contract step and is pending."""
        return Self(Self.CONTRACT_PENDING, version, 0, 0, 0, String(), String())

    @staticmethod
    def destructive(version: UInt32, what: String) -> Self:
        """Migration `version` is marked expand but has `what`."""
        return Self(
            Self.DESTRUCTIVE, version, 0, 0, 0, String(), what.copy()
        )

    @staticmethod
    def forbidden(version: UInt32, what: String) -> Self:
        """Migration `version` has `what`, which a migration may not."""
        return Self(Self.FORBIDDEN, version, 0, 0, 0, String(), what.copy())

    @staticmethod
    def no_kind(version: UInt32) -> Self:
        """Migration `version` has no kind on its first line."""
        return Self(Self.NO_KIND, version, 0, 0, 0, String(), String())

    @staticmethod
    def numbering(expected: UInt32, found: UInt32) -> Self:
        """The set has `found` where `expected` belongs."""
        return Self(Self.NUMBERING, expected, found, 0, 0, String(), String())

    @staticmethod
    def gap(before: UInt32, after: UInt32) -> Self:
        """The database's rows skip from `before` to `after`."""
        return Self(Self.GAP, before, after, 0, 0, String(), String())

    @staticmethod
    def failed(version: UInt32, name: String, why: String) -> Self:
        """Migration `version` (`name`) failed; `why` is what the server said,
        never the connection URL."""
        return Self(Self.FAILED, version, 0, 0, 0, name.copy(), why.copy())

    @staticmethod
    def busy() -> Self:
        """Another installer holds the schema lock, or a table is in use,
        past the wait."""
        return Self(Self.BUSY, 0, 0, 0, 0, String(), String())

    @staticmethod
    def database(why: String) -> Self:
        """The server cannot be reached, or refused something outside a
        migration."""
        return Self(Self.DATABASE, 0, 0, 0, 0, String(), why.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.a == other.a
            and self.b == other.b
            and self.c == other.c
            and self.d == other.d
            and self.name == other.name
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message, as the Rust error's `Display`."""
        if self.kind == Self.NOT_INITIALISED:
            writer.write(
                "the state database has no schema: run `kbf-installer setup`"
            )
        elif self.kind == Self.TOO_OLD:
            writer.write(
                "the state schema is version ",
                self.a,
                " and this kbf supports ",
                self.b,
                " to ",
                self.c,
                ": run `kbf-installer setup`, or update this host's"
                " kbf-installer first",
            )
        elif self.kind == Self.TOO_NEW:
            writer.write(
                "the state schema is version ",
                self.a,
                ", past the ",
                self.b,
                " to ",
                self.c,
                " this kbf supports, and version ",
                self.d,
                " removed something this kbf uses: run the kbf release that"
                " matches the database",
            )
        elif self.kind == Self.DATABASE_AHEAD:
            writer.write(
                "the state schema is version ",
                self.a,
                " and this kbf-installer only knows up to ",
                self.b,
                ": update the kbf-installer package",
            )
        elif self.kind == Self.NOT_SHIPPED:
            writer.write(
                "the release needs state schema ",
                self.a,
                " and this kbf-installer only embeds up to ",
                self.b,
                ": update the kbf-installer package",
            )
        elif self.kind == Self.CONTRACT_PENDING:
            writer.write(
                "migration ",
                self.a,
                " is a contract step (it removes something) and an update"
                " never runs one: ship it in a later release",
            )
        elif self.kind == Self.DESTRUCTIVE:
            writer.write(
                "migration ",
                self.a,
                " is marked expand but has ",
                self.text,
                ": expand-only, contract comes in a later release",
            )
        elif self.kind == Self.FORBIDDEN:
            writer.write(
                "migration ",
                self.a,
                " has ",
                self.text,
                ", which a migration may not",
            )
        elif self.kind == Self.NO_KIND:
            writer.write(
                "migration ",
                self.a,
                " must start with `-- kbf-migration: expand` or `contract`",
            )
        elif self.kind == Self.NUMBERING:
            writer.write(
                "the migrations are not numbered 1, 2, 3 in order (found ",
                self.b,
                " where ",
                self.a,
                " belongs)",
            )
        elif self.kind == Self.GAP:
            writer.write(
                "the schema_version table skips from ",
                self.a,
                " to ",
                self.b,
            )
        elif self.kind == Self.FAILED:
            writer.write(
                "state database: migration ",
                self.a,
                " (",
                self.name,
                ") failed: ",
                self.text,
            )
        elif self.kind == Self.BUSY:
            writer.write(
                "the state database is busy: another installer is migrating,"
                " or a table is in use, past the wait"
            )
        else:
            writer.write("state database: ", self.text)


# ---- what the server said -------------------------------------------------------


def _code(failure: Fail) -> String:
    """The SQLSTATE of a server's error; empty for any other failure."""
    var parsed = server_error(failure.text)
    if parsed:
        return parsed.value().code.copy()
    return String()


def describe_refusal(failure: Fail) -> String:
    """What the server said, for a schema error. Unlike `describe`, which the
    store keeps for its own paths, a server's FATAL (a connection refused:
    `role "x" does not exist`, `database "y" does not exist`, a `pg_hba`
    rejection that quotes host, user and database) is reduced to a fixed
    phrase and its SQLSTATE, because these errors end up in `failure.reason`,
    which is shown to operators and written to `update.json`. Other server
    errors keep their text: they name tables and statements of the migration,
    not the connection."""
    var parsed = server_error(failure.text)
    if parsed and parsed.value().severity == "FATAL":
        return (
            "the server refused the connection or ended the session (SQLSTATE "
            + parsed.value().code
            + ")"
        )
    return String(failure)


def _database(failure: Fail) -> SchemaError:
    """A failed call outside a migration's statements, as the caller sees it
    (`From<postgres::Error>`)."""
    return SchemaError.database(describe_refusal(failure))


def _lock_or(failure: Fail) -> SchemaError:
    """A server refusal as the caller sees it: a lock wait that ran out is
    `Busy`."""
    if _code(failure) == _LOCK_NOT_AVAILABLE:
        return SchemaError.busy()
    return _database(failure)


# ---- Migration ------------------------------------------------------------------


struct Migration(Copyable, Movable, Equatable):
    """One numbered, linted schema change."""

    var _version: UInt32
    var _name: String
    var _kind: Kind
    var _sql: String

    def __init__(
        out self, version: UInt32, name: String, sql: String
    ) raises SchemaError:
        """Reads a migration file. Raises `SchemaError` when the first line
        does not give the kind, when the file controls transactions or runs
        dynamic SQL, or when an `expand` file drops, renames or otherwise
        breaks the release that is still serving."""
        var kind = _kind_of(version, sql)
        var found = lint(sql)
        if found.always:
            raise SchemaError.forbidden(version, found.always.value())
        if kind == Kind.EXPAND and found.breaking:
            raise SchemaError.destructive(version, found.breaking.value())
        self._version = version
        self._name = name.copy()
        self._kind = kind
        self._sql = sql.copy()

    def version(self) -> UInt32:
        """The number, from 1."""
        return self._version

    def name(self) -> String:
        """The name recorded in `schema_version`."""
        return self._name.copy()

    def kind(self) -> Kind:
        """Expand or contract."""
        return self._kind

    def __eq__(self, other: Self) -> Bool:
        return (
            self._version == other._version
            and self._name == other._name
            and self._kind == other._kind
            and self._sql == other._sql
        )


def _is_blank(c: UInt8) -> Bool:
    """Whether `c` is ASCII white space."""
    return c == 32 or (c >= 9 and c <= 13)


def _trimmed(b: Span[UInt8, _], start: Int, end: Int) -> String:
    """The bytes `start` to `end` of `b` without the ASCII white space at
    either end."""
    var lo = start
    var hi = end
    while lo < hi and _is_blank(b[lo]):
        lo += 1
    while hi > lo and _is_blank(b[hi - 1]):
        hi -= 1
    var out = List[UInt8]()
    for i in range(lo, hi):
        out.append(b[i])
    return String(unsafe_from_utf8=Span(out))


def _kind_of(version: UInt32, sql: String) raises SchemaError -> Kind:
    """The kind the first non-empty line of `sql` gives
    (`-- kbf-migration: expand` or `contract`)."""
    var prefix = String("-- kbf-migration:")
    var b = sql.as_bytes()
    var n = len(b)
    var start = 0
    while start <= n:
        var end = start
        while end < n and b[end] != UInt8(ord("\n")):
            end += 1
        var line = _trimmed(b, start, end)
        if len(line.as_bytes()) > 0:
            if line.startswith(prefix):
                var lb = line.as_bytes()
                var kind = _trimmed(lb, len(prefix.as_bytes()), len(lb))
                if kind == "expand":
                    return Kind.EXPAND
                if kind == "contract":
                    return Kind.CONTRACT
            break
        start = end + 1
    raise SchemaError.no_kind(version)


# ---- the set --------------------------------------------------------------------


def embedded() -> List[Migration]:
    """The migrations of this crate alone, in order. A release's set is these
    plus the migrations of the crates that extend the schema (`extend`)."""
    var out = List[Migration]()
    try:
        out.append(Migration(1, "state", MIGRATION_0001))
        out.append(Migration(2, "writer_generation", MIGRATION_0002))
    except e:
        abort(String("an embedded migration lints: ") + String(e))  # cov: unreachable the two embedded migrations lint, which test_postgres_lint holds
    return out^


def latest() -> UInt32:
    """The newest schema version of this crate's own migrations;
    `latest_of` a set that is extended."""
    return UInt32(_EMBEDDED_COUNT)


def latest_of(set: List[Migration]) -> UInt32:
    """The newest version of `set`, 0 when it is empty."""
    if len(set) == 0:
        return 0
    return set[len(set) - 1]._version


def numbered(set: List[Migration]) raises SchemaError:
    """Refuses a set that is not numbered 1, 2, 3 ... in order, naming the
    first migration out of place."""
    for i in range(len(set)):
        var expected = UInt32(i + 1)
        if set[i]._version != expected:
            raise SchemaError.numbering(expected, set[i]._version)


def extend(
    var base: List[Migration], var more: List[Migration]
) raises SchemaError -> List[Migration]:
    """The migrations of `base` followed by those of `more`. The numbers are
    the extending crate's to fix and never change once a release has shipped
    them: the database records a migration by its number and name, so an
    applied one is recognised by both. Raises `SchemaError.numbering` when the
    result is not numbered 1, 2, 3 in order."""
    base.extend(more^)
    numbered(base)
    return base^


# ---- what the database holds ------------------------------------------------------


struct SchemaRow(Copyable, Movable):
    """A row of `schema_version`: the version and its kind (`expand` or
    `contract`)."""

    var version: UInt32
    var kind: String

    def __init__(out self, version: UInt32, var kind: String):
        self.version = version
        self.kind = kind^


def _run(mut conn: Conn, sql: String) raises SchemaError:
    """Runs statements that return no rows; a failure is a `Database`
    error."""
    try:
        _ = conn.execute(sql)
    except failure:
        raise _database(failure)


def _open(config: PostgresConfig, session_sql: String) raises SchemaError -> Conn:
    """A session as the configuration says, with `session_sql` run first."""
    try:
        return Conn.open(config, session_sql)
    except failure:
        raise _database(failure)


def _prepared(mut conn: Conn, sql: String) raises SchemaError -> PreparedStatement:
    """Prepares `sql`; a failure is a `Database` error."""
    try:
        return conn.prepare(sql)
    except failure:
        raise _database(failure)


def _asked(
    mut conn: Conn, sql: String, var params: List[PgValue]
) raises SchemaError -> PgRows:
    """The rows `sql` answers to `params`; a failure is a `Database` error."""
    var st = _prepared(conn, sql)
    try:
        return conn.query_prepared(st, params)
    except failure:
        raise _database(failure)


def _simple(mut conn: Conn, sql: String) raises SchemaError -> PgRows:
    """The rows `sql` answers (simple protocol); a failure is a `Database`
    error."""
    try:
        return conn.query(sql)
    except failure:
        raise _database(failure)


def _one_row(rows: PgRows) raises SchemaError:
    """Refuses an answer that is not exactly one row (what the client's
    `query_one` refuses)."""
    if rows.__len__() != 1:
        raise SchemaError.database("query returned an unexpected number of rows")  # cov: unreachable the statements asked here (SHOW, to_regclass) always answer exactly one row


def require_durable(mut conn: Conn) raises SchemaError:
    """Refuses a server that would acknowledge a commit it has not flushed."""
    var rows = _simple(conn, "SHOW synchronous_commit")
    _one_row(rows)
    var setting = String()
    try:
        setting = rows.row(0).get_text(0)
    except e:
        raise SchemaError.database(String(e))  # cov: unreachable reading the text of the one cell of SHOW synchronous_commit cannot fail
    if setting == "on" or setting == "remote_apply":
        return
    raise SchemaError.database(
        "synchronous_commit is "
        + debug_quoted(setting)
        + ' on this connection; the state store needs "on" (or'
        ' "remote_apply"), or an acknowledged write can be lost'
    )


def _rows(mut conn: Conn, schema: String) raises SchemaError -> List[SchemaRow]:
    """Every `schema_version` row, in order: version and kind. Empty when
    there is no table."""
    var params = List[PgValue]()
    params.append(PgValue.text(schema + ".schema_version"))
    var asked = _asked(conn, "SELECT to_regclass($1::text)::text", params^)
    _one_row(asked)
    var exists = Optional[String]()
    try:
        exists = asked.row(0).get_opt_text(0)
    except e:
        raise SchemaError.database(String(e))  # cov: unreachable reading the text of a to_regclass(...)::text cell, one fixed statement, cannot fail
    var out = List[SchemaRow]()
    if not exists:
        return out^
    var found = _simple(
        conn,
        "SELECT version, kind FROM " + schema + ".schema_version ORDER BY version",
    )
    try:
        for i in range(found.__len__()):
            ref row = found.row(i)
            var v = Int(row.get_int4(0))
            var version = UInt32(v) if v >= 0 else UInt32(0)
            out.append(SchemaRow(version, row.get_text(1)))
    except e:
        raise SchemaError.database(String(e))
    return out^


def contiguous(rows: List[SchemaRow]) raises SchemaError:
    """Refuses rows that skip a version (or do not start at 1), naming the
    version before the skip and the one after it."""
    var before = UInt32(0)
    for i in range(len(rows)):
        var v = rows[i].version
        if v != before + 1:
            raise SchemaError.gap(before, v)
        before = v


def judge(rows: List[SchemaRow], supported: Supported) raises SchemaError -> UInt32:
    """Judges the rows of `schema_version`, oldest first, against `supported`;
    returns the newest version.

    Behind is accepted. A version in `min..max` (older than the newest this
    build embeds but not older than `MIN_SUPPORTED`) passes: every migration
    since `min` is an expand step, so this build still runs on it, and the
    installer brings the schema forward when it activates a release that needs
    more. Only below `min`, nothing at all, or a `contract` row above `max` is
    refused."""
    if len(rows) == 0:
        raise SchemaError.not_initialised()
    var found = rows[len(rows) - 1].version
    if found < supported.min:
        raise SchemaError.too_old(found, supported.min, supported.max)
    for i in range(len(rows)):
        if rows[i].version > supported.max and rows[i].kind != "expand":
            raise SchemaError.too_new(
                found, supported.min, supported.max, rows[i].version
            )
    return found


def check_conn(
    mut conn: Conn, schema: String, supported: Supported
) raises SchemaError -> UInt32:
    """Judges the database's schema on `conn` against `supported`; returns the
    newest version."""
    return judge(_rows(conn, schema), supported)


def current(config: PostgresConfig) raises SchemaError -> UInt32:
    """The schema version of the database `config` names. Raises
    `SchemaError.not_initialised` when there is none, the server's refusal
    otherwise."""
    var conn = _open(config, config.timeouts().session_sql())
    var found = List[SchemaRow]()
    try:
        found = _rows(conn, config.schema())
    except e:
        conn.close()
        raise e.copy()
    conn.close()
    if len(found) == 0:
        raise SchemaError.not_initialised()
    return found[len(found) - 1].version


# ---- changing it ------------------------------------------------------------------


struct Outcome(Copyable, Movable, Equatable, Writable):
    """What `apply` did. Its text is Rust's `Display`."""

    # The version before: `None` on a database with no schema.
    var from_version: Optional[UInt32]
    # The version after.
    var to: UInt32
    # The migrations this call ran.
    var ran: List[UInt32]

    def __init__(
        out self,
        from_version: Optional[UInt32],
        to: UInt32,
        var ran: List[UInt32],
    ):
        self.from_version = from_version
        self.to = to
        self.ran = ran^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.from_version == other.from_version
            and self.to == other.to
            and self.ran == other.ran
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `created the schema at version N`, `the schema is at version
        N, nothing to apply` or `migrated the schema from M to N`."""
        if not self.from_version:
            writer.write("created the schema at version ", self.to)
        elif len(self.ran) == 0:
            writer.write(
                "the schema is at version ",
                self.from_version.value(),
                ", nothing to apply",
            )
        else:
            writer.write(
                "migrated the schema from ",
                self.from_version.value(),
                " to ",
                self.to,
            )


def apply(
    config: PostgresConfig, set: List[Migration], upto: UInt32
) raises SchemaError -> Outcome:
    """Brings the database up to `upto` with the migrations of `set`, creating
    the schema and the `schema_version` table on a database that has none.
    Idempotent: what is applied is skipped.

    Nothing is run unless every pending migration up to `upto` is an
    `expand`. A database already past `upto` is left alone. Raises
    `SchemaError`: the set is not numbered from 1, `upto` is not in the set,
    the database is ahead of the set, a pending migration is a contract step,
    or the server refused one (that migration's transaction is rolled back;
    earlier ones stay applied)."""
    return _apply_with(config, set, upto, Optional[UInt64]())


def apply_within(
    config: PostgresConfig,
    set: List[Migration],
    upto: UInt32,
    lock_wait_ns: UInt64,
) raises SchemaError -> Outcome:
    """`apply` that does not wait for ever on a lock: every lock a migration's
    transaction waits for (the schema lock, and the table locks of its DDL) is
    waited for at most `lock_wait_ns` (at least 1 ms). A longer wait is
    `SchemaError.busy` with that migration rolled back, so a caller that holds
    something (a swap) is not stuck behind another installer or a long read on
    the old child. The connect is not bounded (see the banner)."""
    return _apply_with(config, set, upto, Optional[UInt64](lock_wait_ns))


def _apply_with(
    config: PostgresConfig,
    set: List[Migration],
    upto: UInt32,
    lock_wait_ns: Optional[UInt64],
) raises SchemaError -> Outcome:
    """`apply` and `apply_within`: the checks of the set, then the session the
    migration runner uses (no server limits on its DDL), closed on every
    path."""
    numbered(set)
    var newest = latest_of(set)
    if upto > newest:
        raise SchemaError.not_shipped(upto, newest)
    var conn = _open(config, String())
    var out = Outcome(Optional[UInt32](), 0, List[UInt32]())
    try:
        out = _apply_on(conn, config.schema(), set, upto, newest, lock_wait_ns)
    except e:
        conn.close()
        raise e.copy()
    conn.close()
    return out^


def _apply_on(
    mut conn: Conn,
    schema: String,
    set: List[Migration],
    upto: UInt32,
    newest: UInt32,
    lock_wait_ns: Optional[UInt64],
) raises SchemaError -> Outcome:
    """Applies the pending migrations of `set` up to `upto` on `conn`."""
    require_durable(conn)
    var have = _rows(conn, schema)
    contiguous(have)
    var from_version = Optional[UInt32]()
    var at = UInt32(0)
    if len(have) > 0:
        at = have[len(have) - 1].version
        from_version = Optional[UInt32](at)
    if at > newest:
        raise SchemaError.database_ahead(at, newest)
    var pending = List[Migration]()
    for i in range(len(set)):
        if set[i]._version > at and set[i]._version <= upto:
            pending.append(set[i].copy())
    for i in range(len(pending)):
        if pending[i]._kind == Kind.CONTRACT:
            raise SchemaError.contract_pending(pending[i]._version)
    var ran = List[UInt32]()
    for i in range(len(pending)):
        if _run_one(conn, schema, pending[i], lock_wait_ns):
            ran.append(pending[i]._version)
    var to = at
    if len(ran) > 0 and ran[len(ran) - 1] > at:
        to = ran[len(ran) - 1]
    return Outcome(from_version, to, ran^)


def _run_one(
    mut conn: Conn,
    schema: String,
    m: Migration,
    lock_wait_ns: Optional[UInt64],
) raises SchemaError -> Bool:
    """One migration in one transaction with its `schema_version` row.
    `False` when another installer applied it while this one waited for the
    lock."""
    var ran = False
    try:
        ran = _run_in_transaction(conn, schema, m, lock_wait_ns)
    except e:
        # The caller closes the session; this leaves it clean if it does not.
        try:
            _ = conn.execute("ROLLBACK")
        except:
            pass
        raise e.copy()
    return ran


def _run_in_transaction(
    mut conn: Conn,
    schema: String,
    m: Migration,
    lock_wait_ns: Optional[UInt64],
) raises SchemaError -> Bool:
    # `SET LOCAL` lasts for this transaction: the wait applies to the schema
    # lock and to the locks the migration's own DDL takes.
    var wait = String()
    if lock_wait_ns:
        var ms = lock_wait_ns.value() // 1_000_000
        if ms < 1:
            ms = 1
        wait = "SET LOCAL lock_timeout = '" + String(ms) + "ms'; "
    try:
        _ = conn.execute(
            "BEGIN; "
            + wait
            + _LOCK
            + "; CREATE SCHEMA IF NOT EXISTS "
            + schema
            + "; SET LOCAL search_path TO "
            + schema
            + "; CREATE TABLE IF NOT EXISTS schema_version ("
            "version integer PRIMARY KEY, "
            "name text NOT NULL, "
            "kind text NOT NULL CHECK (kind IN ('expand', 'contract')), "
            "applied_at timestamptz NOT NULL DEFAULT now())"
        )
    except failure:
        raise _lock_or(failure)
    var version = Int32(m._version) if m._version <= 2147483647 else Int32(2147483647)
    var taken_params = List[PgValue]()
    taken_params.append(PgValue.int4(version))
    var taken = _asked(
        conn, "SELECT 1 FROM schema_version WHERE version = $1", taken_params^
    )
    if taken.__len__() > 0:
        _run(conn, "ROLLBACK")
        return False
    try:
        _ = conn.execute(m._sql)
    except failure:
        var code = _code(failure)
        if code == _LOCK_NOT_AVAILABLE:
            raise SchemaError.busy()
        var hint = String()
        if code == _DUPLICATE_TABLE:
            hint = (
                " (tables from before the schema was versioned? the farm"
                " starts fresh: use a new database or schema)"
            )
        raise SchemaError.failed(
            m._version, m._name, describe_refusal(failure) + hint
        )
    var insert = _prepared(
        conn, "INSERT INTO schema_version (version, name, kind) VALUES ($1, $2, $3)"
    )
    var params = List[PgValue]()
    params.append(PgValue.int4(version))
    params.append(PgValue.text(m._name.copy()))
    params.append(PgValue.text(m._kind.as_str()))
    try:
        _ = conn.execute_prepared(insert, params)
    except failure:
        raise _database(failure)
    _run(conn, "COMMIT")
    return True
