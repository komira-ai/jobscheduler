# =============================================================================
# test_postgres_schema.mojo: the schema the installer owns, against a real
# server: creating it, migrating it under a serving store, and the refusals.
# Each test makes a database of its own on the one test server of this program,
# so the schema in it (the default one, `kbf_state`) and the schema lock, which
# is one per database, are the test's alone.
#
# The ported tests of crates/js-state/tests/postgres_schema.rs
# (`a_fresh_database_gets_the_schema_and_a_store_runs_on_it`,
# `a_store_does_not_create_the_schema_and_says_what_to_run`,
# `migrating_to_n_plus_1_leaves_the_serving_n_child_working`,
# `a_schema_changed_incompatibly_by_a_newer_release_is_refused`,
# `a_schema_older_than_the_binary_needs_is_refused`,
# `an_update_never_runs_a_contract_step_and_runs_nothing_when_one_is_pending`,
# `a_migration_that_fails_is_rolled_back_whole`,
# `an_installer_older_than_the_schema_refuses_and_a_release_it_cannot_serve_is_
# refused`, `numbering_gaps_are_refused_in_the_set_and_in_the_database`,
# `tables_from_before_the_schema_was_versioned_are_refused`,
# `installers_that_race_apply_a_migration_once`,
# `a_migration_waits_for_the_schema_lock_for_as_long_as_it_is_told`,
# `an_installer_that_waited_while_another_applied_runs_nothing`,
# `a_migration_gives_up_when_a_table_it_alters_is_in_use`,
# `a_refused_connection_does_not_name_the_database`,
# `a_refusal_of_the_opening_statements_is_not_busy`) and of
# crates/js-state/tests/postgres_test_database.rs
# (`a_test_database_has_the_state_schema_and_a_store_runs_on_it`,
# `two_test_databases_hold_separate_stores`).
#
# Differences from the Rust tests:
# - One `TestServer` serves the whole program; a test makes its database with
#   `create_database` (named for the test) and a `PostgresConfig` parsed from
#   `config_url`. Nothing drops a database: the server goes with the program.
# - A schema error is compared by its text (`String(error)`), which is the
#   Rust `Display` text byte for byte; a refusal that carries a server's words
#   (a failed migration, a refused connection) is judged by its fixed prefix
#   and the words it must hold.
# - No test measures time. `a_migration_waits_for_the_schema_lock_...` holds
#   the lock on a session and asks for a short wait (Busy, and no schema), then
#   releases it and applies; the long wait is a `fork_join` run in which one
#   thread applies and another waits until `pg_locks` shows the applier queued
#   for the lock, checks that the applier has not answered, and releases the
#   lock. Waits for a condition are loops bounded by a count, with a short
#   sleep between polls.
# - The serving child, the racing installers and the two queued installers are
#   `fork_join` threads, not Rust threads. The writer of the migration test
#   puts once before it looks at whether it must stop, so "the writer ran
#   during the migration" does not depend on thread start order.
# - Rust's `Debug` text of an error is not ported (Mojo errors have one text).
# - The Rust "Catches:" notes become the last sentence of each docstring; they
#   name the defect the test would catch.
# =============================================================================

from std.memory import Pointer
from std.testing import assert_equal, assert_false, assert_true
from std.time import sleep

from atomic_alias import AtomicI64
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_config import PgConfig
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from fork_join import ForkJoinBody, fork_join

from js_state import Cond, SystemClock, Txn
from js_state.postgres import DEFAULT_SCHEMA, PostgresConfig, PostgresStore
from js_state.postgres.schema import (
    Migration,
    Outcome,
    apply,
    apply_within,
    current,
    embedded,
    latest,
)
from js_state_testdb import TestServer

comptime BRT = BlockingRuntime[NoopSink]
comptime _Pg = PostgresStore[SystemClock]

# The words of the schema errors the tests compare whole.
comptime _NOT_INITIALISED = "the state database has no schema: run `kbf-installer setup`"
comptime _BUSY = "the state database is busy: another installer is migrating, or a table is in use, past the wait"
comptime _POLLS = 3000
comptime _SHORT_WAIT_NS = UInt64(300_000_000)
comptime _LONG_WAIT_NS = UInt64(60_000_000_000)


# ---- helpers ----------------------------------------------------------------


def _config(server: TestServer, name: String) raises -> PostgresConfig:
    """A new database `name` on `server`, as a store's configuration."""
    server.create_database(name)
    try:
        return PostgresConfig.parse(server.config_url(name))
    except e:
        raise Error("the test server's URL does not parse: " + String(e))


def _with_supported(config: PostgresConfig, lo: UInt32, hi: UInt32) -> PostgresConfig:
    """`config`, accepting schema versions `lo` to `hi`."""
    return config.copy().with_supported_schema(lo, hi)


def _migration(version: UInt32, name: String, sql: String) raises -> Migration:
    """A migration that must pass the lint."""
    try:
        return Migration(version, name, sql)
    except e:
        raise Error("the migration " + name + " does not lint: " + String(e))


def _second() raises -> Migration:
    """Release N+1's migration, N being the newest this build embeds: only
    adds a column and a table."""
    return _migration(
        latest() + 1,
        "note",
        "-- kbf-migration: expand\n"
        "ALTER TABLE kv ADD COLUMN note text;\n"
        "CREATE TABLE audit (id bigint PRIMARY KEY, at timestamptz NOT NULL"
        " DEFAULT now());",
    )


def _two() raises -> List[Migration]:
    """The embedded set and `_second`."""
    var set = embedded()
    set.append(_second())
    return set^


def _applied(config: PostgresConfig, set: List[Migration], upto: UInt32) raises -> Outcome:
    """`apply`, which must succeed."""
    try:
        return apply(config, set, upto)
    except e:
        raise Error("apply to " + String(upto) + " failed: " + String(e))


def _apply_refusal(config: PostgresConfig, set: List[Migration], upto: UInt32) raises -> String:
    """The text of the error `apply` fails with."""
    var ran = String()
    try:
        ran = String(apply(config, set, upto))
    except e:
        return String(e)
    raise Error("apply was expected to fail and ran: " + ran)


def _within_refusal(
    config: PostgresConfig, set: List[Migration], upto: UInt32, wait_ns: UInt64
) raises -> String:
    """The text of the error `apply_within` fails with."""
    var ran = String()
    try:
        ran = String(apply_within(config, set, upto, wait_ns))
    except e:
        return String(e)
    raise Error("apply_within was expected to fail and ran: " + ran)


def _current(config: PostgresConfig) raises -> UInt32:
    """`current`, which must succeed."""
    try:
        return current(config)
    except e:
        raise Error("current failed: " + String(e))


def _current_refusal(config: PostgresConfig) raises -> String:
    """The text of the error `current` fails with."""
    var said = String()
    try:
        said = String(current(config))
    except e:
        return String(e)
    raise Error("current was expected to fail and said " + said)


def _open(config: PostgresConfig) raises -> _Pg:
    """A store that must open on `config`."""
    try:
        return _Pg.open(config.copy())
    except e:
        raise Error("the store did not open: " + String(e))


def _refusal(config: PostgresConfig) raises -> String:
    """The line a store's open fails with (a `Failed` error)."""
    try:
        var store = _Pg.open(config.copy())
        _ = store^
    except e:
        if not e.is_failed():
            raise Error("not a failure: " + String(e))
        return e.message.copy()
    raise Error("the store opened")


def _put(store: _Pg, key: String) raises:
    """An unconditional put that must commit."""
    var committed = False
    var said = String()
    try:
        var outcome = store.txn(Txn().put(key, "v", Cond.any()))
        committed = outcome.is_ok()
        said = String(outcome)
    except e:
        raise Error("put " + key + ": " + String(e))
    if not committed:
        raise Error("put " + key + ": an unconditional put did not commit: " + said)


def _has(store: _Pg, key: String) raises -> Bool:
    """Whether `key` holds a live row."""
    var row = store.get(key)
    return Bool(row)


def _has_schema(server: TestServer, db: String) raises -> Bool:
    """Whether the database has the schema `kbf_state`."""
    var rows = server.column(db, "SELECT count(*) FROM pg_namespace WHERE nspname = '" + DEFAULT_SCHEMA + "'")
    return rows[0] == "1"


def _from_code(from_version: Optional[UInt32]) -> Int:
    """`from_version` as a number: 255 for none."""
    if from_version:
        return Int(from_version.value())
    return 255


def _mask(ran: List[UInt32]) -> Int:
    """A bit per version in `ran`."""
    var m = 0
    for i in range(len(ran)):
        m |= 1 << Int(ran[i])
    return m


def _pack(from_version: Optional[UInt32], to: UInt32, ran: List[UInt32]) -> Int64:
    """An outcome in one number, so a thread can hand it over in an atomic; a
    nonzero value means the thread answered."""
    return Int64((1 << 40) | (_mask(ran) << 16) | (Int(to) << 8) | _from_code(from_version))


def _packed(outcome: Outcome) -> Int64:
    """`outcome` as `_pack` writes it."""
    return _pack(outcome.from_version, outcome.to, outcome.ran)


def _assert_outcome(outcome: Outcome, from_version: Optional[UInt32], to: UInt32, ran: List[UInt32], what: String) raises:
    """`outcome` is the outcome of `from_version`, `to` and `ran`."""
    assert_equal(_packed(outcome), _pack(from_version, to, ran), what + ": " + String(outcome))


def _versions(*vs: UInt32) -> List[UInt32]:
    """The versions given."""
    var out = List[UInt32]()
    for v in vs:
        out.append(v)
    return out^


# ---- a session that holds something ----------------------------------------


struct _Session(Movable):
    """A session of its own on a database, held open by a test: the holder of
    the schema lock, or a reader in the middle of a read."""

    var rt: BRT
    var conn: PgConnection

    def __init__(out self, config: PgConfig) raises:
        self.rt = BRT.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = self.rt.reactor()
        self.conn = PgConnection.connect[BRT](reactor, config.copy())

    def run(mut self, sql: String) raises:
        """Runs `sql` (simple protocol, several statements)."""
        ref reactor = self.rt.reactor()
        _ = self.conn.execute[BRT](reactor, sql)

    def first(mut self, sql: String) raises -> String:
        """The first column of the first row `sql` answers, as text."""
        ref reactor = self.rt.reactor()
        var rows = self.conn.query[BRT](reactor, sql)
        return rows.row(0).get_text(0)

    def close(mut self):
        """Ends the session."""
        self.conn.close()


def _hold_schema_lock(server: TestServer, db: String) raises -> _Session:
    """A session that holds the schema lock of the database, as an installer in
    the middle of a migration does. The lock is one per database, whatever the
    schema."""
    var session = _Session(server.config(db))
    session.run("BEGIN; SELECT pg_advisory_xact_lock(hashtext('kbf-state-schema'))")
    return session^


def _release(mut session: _Session) raises:
    """Lets the lock go: the session's transaction ends and the session
    closes."""
    session.run("ROLLBACK")
    session.close()


comptime _WAITING = (
    "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted"
    " AND database = (SELECT oid FROM pg_database WHERE datname ="
    " current_database())"
)


# ---- fresh create -----------------------------------------------------------


def test_a_fresh_database_gets_the_schema_and_a_store_runs_on_it(server: TestServer) raises:
    """After `apply` on an empty database the version row is there, every
    table the store needs exists, a store opens on it and writes, and a second
    `apply` runs nothing. Catches a setup that leaves a database kbf cannot
    use: the schema_version insert left out (`current` says not initialised)
    or a table of migration 1 misnamed (the store's first statement fails)."""
    var config = _config(server, "schema_fresh")
    var n = latest()
    var versions = List[UInt32]()
    for v in range(1, Int(n) + 1):
        versions.append(UInt32(v))
    var out = _applied(config, embedded(), n)
    _assert_outcome(out, None, n, versions, "a fresh database is created at the newest version")
    assert_equal(String(out), "created the schema at version " + String(n))
    assert_equal(_current(config), n)
    var kinds = server.column("schema_fresh", "SELECT kind FROM kbf_state.schema_version ORDER BY version")
    assert_equal(len(kinds), len(versions))
    for i in range(len(kinds)):
        assert_equal(kinds[i], "expand")
    for table in ["kv", "feed", "counters", "head"]:
        var count = server.column("schema_fresh", "SELECT count(*) FROM kbf_state." + table)
        assert_equal(len(count), 1, "the table " + table + " exists")
    var store = _open(config)
    _put(store, "k")
    assert_true(_has(store, "k"), "the store reads what it wrote")
    var again = _applied(config, embedded(), n)
    _assert_outcome(again, Optional[UInt32](n), n, List[UInt32](), "a second apply runs nothing")


def test_a_store_does_not_create_the_schema_and_says_what_to_run(server: TestServer) raises:
    """A store opened on a database with no schema refuses with the one line
    that says what to run, and leaves the database as it found it. Catches an
    open that creates the schema itself (the open succeeded and the schema
    existed afterwards) or a refusal that does not say what to run."""
    var config = _config(server, "schema_not_created")
    var why = _refusal(config)
    assert_true("no schema" in why and "kbf-installer setup" in why, why)
    assert_false("\n" in why, "one line: " + why)
    assert_false(_has_schema(server, "schema_not_created"), "the refused open created a schema")


# ---- N to N+1 ---------------------------------------------------------------


struct _Fixed(Movable):
    """What the threads of the migration test share and never change: the
    installer's configuration, the set, the versions, and the serving child."""

    var installer: PostgresConfig
    var set: List[Migration]
    var n: UInt32
    var child: _Pg

    def __init__(out self, var installer: PostgresConfig, var set: List[Migration], n: UInt32, var child: _Pg):
        self.installer = installer^
        self.set = set^
        self.n = n
        self.child = child^

    def into_child(deinit self) -> _Pg:
        """The serving child, the rest dropped."""
        return self.child^


struct _Cells(Movable):
    """What the threads of the migration test change."""

    var written: AtomicI64
    var failed: AtomicI64
    var finished: AtomicI64
    var migrated: AtomicI64
    var abort: AtomicI64

    def __init__(out self):
        self.written = AtomicI64(Int64(0))
        self.failed = AtomicI64(Int64(0))
        self.finished = AtomicI64(Int64(0))
        self.migrated = AtomicI64(Int64(0))
        self.abort = AtomicI64(Int64(0))



def _await_migrated[o: Origin[mut=True]](cells: Pointer[_Cells, o]) raises:
    """Returns once the migration is done; fails if it never is. Read through
    the pointer each poll: a reference argument can be read once per loop."""
    for _ in range(_POLLS):
        if cells[].migrated.load() != Int64(0):
            return
        if cells[].abort.load() != Int64(0):
            raise Error("the migration thread failed")
        sleep(0.01)
    raise Error("the migration never finished")


comptime _WORKERS = 4
comptime _WRITES_EACH = 20


struct _Under[fo: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """Thread 0 writes through the serving child without a pause, thread 1
    migrates, threads 2 to 5 write after the migration so the pool opens
    connections on the migrated schema."""

    var fixed: Pointer[_Fixed, Self.fo]
    var cells: Pointer[_Cells, Self.wo]

    def __init__(out self, fixed: Pointer[_Fixed, Self.fo], cells: Pointer[_Cells, Self.wo]):
        self.fixed = fixed
        self.cells = cells

    def run(self, tid: Int) raises:
        ref cells = self.cells[]
        try:
            if tid == 0:
                self._writer()
            elif tid == 1:
                self._migrator()
            else:
                self._worker(tid)
        except e:
            cells.abort.store(Int64(1))
            raise Error(String(e))

    def _writer(self) raises:
        """Puts one key after another through the child until the workers are
        done. Each put is counted as written or failed; the first put comes
        before the first look at whether to stop."""
        ref fixed = self.fixed[]
        ref cells = self.cells[]
        var ok = 0
        while True:
            try:
                _put(fixed.child, "w" + String(ok))
                ok += 1
                _ = cells.written.fetch_add(Int64(1))
            except:
                _ = cells.failed.fetch_add(Int64(1))
            if cells.finished.load() >= Int64(_WORKERS) or cells.abort.load() != Int64(0):
                break

    def _migrator(self) raises:
        """Applies migration N+1 under the serving child."""
        ref fixed = self.fixed[]
        ref cells = self.cells[]
        var out = _applied(fixed.installer, fixed.set, fixed.n + 1)
        _assert_outcome(out, Optional[UInt32](fixed.n), fixed.n + 1, _versions(fixed.n + 1), "N+1 migrates")
        cells.migrated.store(Int64(1))

    def _worker(self, tid: Int) raises:
        """Writes after the migration."""
        ref fixed = self.fixed[]
        ref cells = self.cells[]
        _await_migrated(self.cells)
        for i in range(_WRITES_EACH):
            _put(fixed.child, "after" + String(tid) + "_" + String(i))
        _ = cells.finished.fetch_add(Int64(1))


def _migrate_under_load(fixed: _Fixed) raises -> Tuple[Int, Int]:
    """Runs the threads of `_Under`: the writes that committed and the writes
    that failed while the schema was migrated."""
    var cells = _Cells()
    var body = _Under(Pointer(to=fixed), Pointer(to=cells))
    fork_join(body, 2 + _WORKERS)
    return (Int(cells.written.load()), Int(cells.failed.load()))


def test_migrating_to_n_plus_1_leaves_the_serving_n_child_working(server: TestServer) raises:
    """Child N (supported 1 to N, N the newest this build embeds) has open
    connections and a writer running while the installer applies migration N+1
    (an `ALTER TABLE ... ADD COLUMN` and a new table): no write fails, the
    connections the pool opens afterwards work, a restart of child N on the
    migrated schema starts (the revert case), and child N+1 starts too.
    Catches an update whose migration breaks the child still serving, and the
    expand rule removed from the schema check (the restart refuses)."""
    var installer = _config(server, "schema_n_plus_1")
    var n = latest()
    _ = _applied(installer, embedded(), n)
    var child = _open(_with_supported(installer, 1, n))
    _put(child, "before")
    var fixed = _Fixed(installer.copy(), _two(), n, child^)
    var counts = _migrate_under_load(fixed)
    assert_true(counts[0] > 0, "the writer never ran during the migration")
    assert_equal(counts[1], 0, String(counts[1]) + " writes failed while the schema was migrated")
    assert_equal(_current(installer), n + 1)
    assert_true(_has(fixed.child, "before"), "the child still reads its rows")
    var restarted = fixed^.into_child().reopen()
    _put(restarted, "restarted")
    var next = _open(_with_supported(installer, 1, n + 1))
    _put(next, "child_n_plus_1")


# ---- refusals ---------------------------------------------------------------


def test_a_schema_changed_incompatibly_by_a_newer_release_is_refused(server: TestServer) raises:
    """Version N+1 (N the newest this build embeds) is recorded as a contract
    step (what a later release would write); child N (1 to N) refuses with one
    line naming both versions, and child N+1 (1 to N+1) starts. Catches the
    too-new check removed (the store opened on a schema it cannot run)."""
    var config = _config(server, "schema_too_new")
    var n = latest()
    var n1 = n + 1
    _ = _applied(config, embedded(), n)
    server.execute(
        "schema_too_new",
        "INSERT INTO kbf_state.schema_version (version, name, kind) VALUES ("
        + String(n1)
        + ", 'later', 'contract')",
    )
    var why = _refusal(_with_supported(config, 1, n))
    assert_true(("version " + String(n1)) in why, why)
    assert_true(("1 to " + String(n)) in why, why)
    assert_true("matches the database" in why, why)
    assert_false("\n" in why, "one line: " + why)
    _ = _open(_with_supported(config, 1, n1))


def test_a_schema_older_than_the_binary_needs_is_refused(server: TestServer) raises:
    """Version 1 on a build that supports 2 to 2 is refused with one line
    that names both and says what to run; after the update migrates, the store
    starts. Catches a child starting on a schema older than it needs (an
    update whose migration did not run): the minimum compared the wrong way
    round."""
    var config = _config(server, "schema_too_old")
    _ = _applied(config, _two(), 1)
    var why = _refusal(_with_supported(config, 2, 2))
    assert_true(
        "version 1" in why and "2 to 2" in why and "kbf-installer setup" in why,
        why,
    )
    assert_false("\n" in why, "one line: " + why)
    _ = _applied(config, _two(), 2)
    _ = _open(_with_supported(config, 2, 2))


def test_an_update_never_runs_a_contract_step_and_runs_nothing_when_one_is_pending(
    server: TestServer,
) raises:
    """A set whose last version is a contract step is refused whole (nothing,
    not even an earlier pending expand step, is run), while the expand prefix
    of the same set applies when `upto` stops before it. Catches the
    pending-contract check removed (the DROP ran and the column was gone)."""
    var config = _config(server, "schema_contract")
    var n1 = latest() + 1
    var n2 = latest() + 2
    var set = _two()
    set.append(
        _migration(
            n2,
            "drop_expiry",
            "-- kbf-migration: contract\nALTER TABLE kv DROP COLUMN expires_us;",
        )
    )
    var refused = (
        "migration "
        + String(n2)
        + " is a contract step (it removes something) and an update never runs"
        " one: ship it in a later release"
    )
    assert_equal(_apply_refusal(config, set, n2), refused)
    assert_equal(_current_refusal(config), _NOT_INITIALISED)
    assert_false(_has_schema(server, "schema_contract"), "a refused update created the schema")
    _ = _applied(config, set, n1)
    assert_equal(_apply_refusal(config, set, n2), refused)
    var column = server.column("schema_contract", "SELECT count(*) FROM (SELECT expires_us FROM kbf_state.kv) t")
    assert_equal(column[0], "0", "the column the contract step drops is still there")
    assert_equal(_current(config), n1)


def test_a_migration_that_fails_is_rolled_back_whole(server: TestServer) raises:
    """The second statement of the migration after the newest embedded one
    fails; the error names the migration and the server's words, and neither
    its first statement nor a version row remains. Catches a migration run
    without a transaction (the half-made table stayed)."""
    var config = _config(server, "schema_rolled_back")
    var n = latest()
    var n1 = n + 1
    var set = embedded()
    set.append(
        _migration(
            n1,
            "broken",
            "-- kbf-migration: expand\nCREATE TABLE half (a int);\nALTER TABLE nosuch"
            " ADD COLUMN b int;",
        )
    )
    var why = _apply_refusal(config, set, n1)
    var prefix = "state database: migration " + String(n1) + " (broken) failed: "
    assert_true(why.startswith(prefix), why)
    assert_true("nosuch" in why, why)
    assert_equal(_current(config), n)
    var half = server.column("schema_rolled_back", "SELECT coalesce(to_regclass('kbf_state.half')::text, '')")
    assert_equal(half[0], "", "the first statement of the failed migration remained")


def test_an_installer_older_than_the_schema_refuses_and_a_release_it_cannot_serve_is_refused(
    server: TestServer,
) raises:
    """With the database at N+1, an installer that embeds only N refuses to
    run backwards, and a release that wants N+2 of an installer that embeds up
    to N+1 is refused; both texts exactly. Catches a database ahead of the
    installer being "migrated" backwards or ignored."""
    var config = _config(server, "schema_ahead")
    var n = latest()
    var n1 = n + 1
    _ = _applied(config, _two(), n1)
    assert_equal(
        _apply_refusal(config, embedded(), n),
        "the state schema is version "
        + String(n1)
        + " and this kbf-installer only knows up to "
        + String(n)
        + ": update the kbf-installer package",
    )
    assert_equal(
        _apply_refusal(config, _two(), n1 + 1),
        "the release needs state schema "
        + String(n1 + 1)
        + " and this kbf-installer only embeds up to "
        + String(n1)
        + ": update the kbf-installer package",
    )


def test_numbering_gaps_are_refused_in_the_set_and_in_the_database(server: TestServer) raises:
    """A set that starts at N+1 instead of 1 is refused by its numbering, and a
    database whose rows skip a version is refused by its gap; both texts
    exactly. Catches a set that skips or reorders versions, and a database
    whose rows skip one."""
    var config = _config(server, "schema_numbering")
    var n1 = latest() + 1
    var lone = List[Migration]()
    lone.append(_second())
    assert_equal(
        _apply_refusal(config, lone, n1),
        "the migrations are not numbered 1, 2, 3 in order (found "
        + String(n1)
        + " where 1 belongs)",
    )
    _ = _applied(config, embedded(), 1)
    server.execute(
        "schema_numbering",
        "INSERT INTO kbf_state.schema_version (version, name, kind) VALUES (3,"
        " 'x', 'expand')",
    )
    assert_equal(
        _apply_refusal(config, _two(), 2),
        "the schema_version table skips from 1 to 3",
    )


def test_tables_from_before_the_schema_was_versioned_are_refused(server: TestServer) raises:
    """Tables from before schemas were versioned (a dev database) are not
    adopted: migration 1 fails, loudly, and records nothing. Catches migration
    1 written with `CREATE TABLE IF NOT EXISTS` (it "succeeded" over the old
    tables)."""
    var config = _config(server, "schema_unversioned")
    server.execute(
        "schema_unversioned",
        "CREATE SCHEMA kbf_state; CREATE TABLE kbf_state.kv (key text PRIMARY KEY)",
    )
    var why = _apply_refusal(config, embedded(), 1)
    assert_true(why.startswith("state database: migration 1 (state) failed: "), why)
    assert_true("already exists" in why and "before the schema was versioned" in why, why)
    assert_equal(_current_refusal(config), _NOT_INITIALISED)


# ---- installers that race ----------------------------------------------------


struct _RaceCells(Movable):
    """What the racing installers change: how many migrations they ran in
    all."""

    var ran: AtomicI64

    def __init__(out self):
        self.ran = AtomicI64(Int64(0))


struct _Racer[fo: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """One installer: applies version 1 of the embedded set."""

    var config: Pointer[PostgresConfig, Self.fo]
    var cells: Pointer[_RaceCells, Self.wo]

    def __init__(out self, config: Pointer[PostgresConfig, Self.fo], cells: Pointer[_RaceCells, Self.wo]):
        self.config = config
        self.cells = cells

    def run(self, tid: Int) raises:
        ref config = self.config[]
        ref cells = self.cells[]
        var out = _applied(config, embedded(), 1)
        _ = cells.ran.fetch_add(Int64(len(out.ran)))


def test_installers_that_race_apply_a_migration_once(server: TestServer) raises:
    """Four installers apply to one empty schema; all succeed, version 1 is
    recorded once, and exactly one of them ran it. Catches the advisory lock
    removed (an installer failed on a duplicate key or on a table that
    already exists)."""
    var config = _config(server, "schema_race")
    var cells = _RaceCells()
    var body = _Racer(Pointer(to=config), Pointer(to=cells))
    fork_join(body, 4)
    assert_equal(Int(cells.ran.load()), 1, "one installer ran version 1")
    var rows = server.column("schema_race", "SELECT version FROM kbf_state.schema_version")
    assert_equal(len(rows), 1)


# ---- bounded waits ------------------------------------------------------------


struct _Held(Movable):
    """The lock holder of a test, and what the applier threads answered
    (`_pack`, 0 while a thread has not answered)."""

    var holder: _Session
    var first: AtomicI64
    var second: AtomicI64

    def __init__(out self, var holder: _Session):
        self.holder = holder^
        self.first = AtomicI64(Int64(0))
        self.second = AtomicI64(Int64(0))

    def answer(mut self, tid: Int, value: Int64):
        """Records the answer of applier `tid`."""
        if tid == 0:
            self.first.store(value)
        else:
            self.second.store(value)

    def answered(self, tid: Int) -> Int64:
        """The answer of applier `tid`, 0 while it has none."""
        if tid == 0:
            return self.first.load()
        return self.second.load()


struct _Queued[
    fo: Origin[mut=False], so: Origin[mut=False], wo: Origin[mut=True]
](ForkJoinBody):
    """Threads 0 to `appliers - 1` apply the embedded set up to `upto` with a
    long wait; the last thread polls the server until `waiters` sessions queue
    for the schema lock (the applier threads must not have answered by then),
    and releases the lock."""

    var config: Pointer[PostgresConfig, Self.fo]
    var held: Pointer[_Held, Self.wo]
    var set: Pointer[List[Migration], Self.so]
    var appliers: Int
    var waiters: Int64
    var upto: UInt32

    def __init__(
        out self,
        config: Pointer[PostgresConfig, Self.fo],
        set: Pointer[List[Migration], Self.so],
        held: Pointer[_Held, Self.wo],
        appliers: Int,
        upto: UInt32,
    ):
        self.config = config
        self.set = set
        self.held = held
        self.appliers = appliers
        self.waiters = Int64(appliers)
        self.upto = upto

    def run(self, tid: Int) raises:
        ref held = self.held[]
        if tid < self.appliers:
            ref config = self.config[]
            ref set = self.set[]
            var out = apply_within(config, set, self.upto, _LONG_WAIT_NS)
            held.answer(tid, _packed(out))
            return
        try:
            self._release_when_queued()
        except e:
            # Never leave the appliers on a lock nobody lets go of.
            _release(held.holder)
            raise Error(String(e))

    def _release_when_queued(self) raises:
        ref held = self.held[]
        var seen = False
        for _ in range(_POLLS):
            if Int64(Int(held.holder.first(_WAITING))) >= self.waiters:
                seen = True
                break
            sleep(0.01)
        if not seen:
            raise Error("the installers never all waited for the schema lock")
        for i in range(self.appliers):
            if held.answered(i) != Int64(0):
                raise Error("the migration ran under a held lock")
        _release(held.holder)


def test_a_migration_waits_for_the_schema_lock_for_as_long_as_it_is_told(server: TestServer) raises:
    """With the schema lock held, a short wait ends in Busy (the exact text)
    and creates nothing; a long wait stays queued, with no answer, until the
    server shows it waiting and the holder lets go, and then runs; a third
    call is a no-op. Catches the lock timeout left out (the short wait never
    ends), Busy mapped to a plain database error, and a migration that gives
    up and leaves a trace."""
    var config = _config(server, "schema_waits")
    var holder = _hold_schema_lock(server, "schema_waits")
    var why = _within_refusal(config, _two(), 2, _SHORT_WAIT_NS)
    _release(holder)
    assert_equal(why, _BUSY)
    assert_false(_has_schema(server, "schema_waits"), "a migration that waited left a schema")

    var held = _Held(_hold_schema_lock(server, "schema_waits"))
    var set = _two()
    var body = _Queued(Pointer(to=config), Pointer(to=set), Pointer(to=held), 1, 2)
    fork_join(body, 2)
    assert_equal(
        held.answered(0),
        _pack(None, 2, _versions(1, 2)),
        "the long wait ran once the lock was free",
    )
    var again = apply_within(config, set, 2, _LONG_WAIT_NS)
    assert_true(len(again.ran) == 0, String(again))


def test_an_installer_that_waited_while_another_applied_runs_nothing(server: TestServer) raises:
    """Two installers both found version 1 pending and both queue for the
    schema lock (the test holds it until the server shows both waiting): the
    one that gets it second finds the version recorded, rolls back, and says
    it ran nothing, at the version it read. Catches the second installer
    running the migration again (a duplicate key, or a table that already
    exists) and one that reports a version it did not run."""
    var config = _config(server, "schema_queued")
    var held = _Held(_hold_schema_lock(server, "schema_queued"))
    var set = embedded()
    var body = _Queued(Pointer(to=config), Pointer(to=set), Pointer(to=held), 2, 1)
    fork_join(body, 3)
    var ran_nothing = _pack(None, 0, List[UInt32]())
    var ran_one = _pack(None, 1, _versions(1))
    var a = held.answered(0)
    var b = held.answered(1)
    assert_true(
        (a == ran_nothing and b == ran_one) or (a == ran_one and b == ran_nothing),
        "one installer ran version 1 and the other ran nothing",
    )
    var rows = server.column("schema_queued", "SELECT version FROM kbf_state.schema_version")
    assert_equal(len(rows), 1)


def test_a_migration_gives_up_when_a_table_it_alters_is_in_use(server: TestServer) raises:
    """A reader holds a long read on `kv` (the table migration N+1 alters,
    N the newest this build embeds); the `ALTER` would queue for an exclusive
    lock and stall every query behind it, so the migration gives up as Busy,
    rolls back, and leaves the schema at N with the reader's read undisturbed.
    Catches the lock timeout reset right after the schema lock, so only the
    advisory wait was bounded (the `ALTER` waited without limit)."""
    var config = _config(server, "schema_in_use")
    var n = latest()
    var n1 = n + 1
    _ = _applied(config, embedded(), n)
    var reader = _Session(server.config("schema_in_use"))
    reader.run("BEGIN; SELECT count(*) FROM kbf_state.kv")
    var set = embedded()
    set.append(
        _migration(
            n1,
            "half",
            "-- kbf-migration: expand\nCREATE TABLE half (a int);\nALTER TABLE kv ADD COLUMN note text;",
        )
    )
    var why = _within_refusal(config, set, n1, _SHORT_WAIT_NS)
    var still_reading = reader.first("SELECT count(*) FROM kbf_state.kv")
    reader.run("ROLLBACK")
    reader.close()
    assert_equal(why, _BUSY)
    assert_equal(still_reading, "0", "the reader's read went on")
    assert_equal(_current(config), n)
    var half = server.column(
        "schema_in_use",
        "SELECT count(*) FROM information_schema.tables WHERE table_name = 'half'",
    )
    assert_equal(half[0], "0", "the first statement of the rolled back migration remained")


def test_a_refused_connection_does_not_name_the_database(server: TestServer) raises:
    """A database that does not exist is refused with the fixed phrase and its
    SQLSTATE, not the server's FATAL text that quotes the database: in `apply`
    and in `current`, by exact text. Catches the server's text reaching a
    schema error."""
    var url = server.config_url("kbf_nodb_marker")
    var config: PostgresConfig
    try:
        config = PostgresConfig.parse(url)
    except e:
        raise Error("the URL does not parse: " + String(e))
    var said = (
        "state database: the server refused the connection or ended the"
        " session (SQLSTATE 3D000)"
    )
    var from_apply = _apply_refusal(config, embedded(), 1)
    assert_equal(from_apply, said)
    assert_equal(_current_refusal(config), said)
    assert_false("kbf_nodb_marker" in from_apply, from_apply)


def test_a_refusal_of_the_opening_statements_is_not_busy(server: TestServer) raises:
    """A server refusal in the migration's opening statements (here: the
    schema table cannot be made in the system catalog) is a plain database
    error, not Busy, which would tell the swap to retry something that never
    will work. Catches Busy returned for every error of the opening
    statements."""
    var base = _config(server, "schema_opening")
    var config: PostgresConfig
    try:
        config = base^.with_schema("pg_catalog")
    except e:
        raise Error("pg_catalog is a valid schema name: " + String(e))
    var why = _within_refusal(config, embedded(), 1, 5_000_000_000)
    assert_true(why.startswith("state database: "), why)
    assert_true(why != _BUSY, why)


def test_a_test_database_has_the_state_schema_and_a_store_runs_on_it(server: TestServer) raises:
    """A database made on the test server and given the schema reads at the
    newest version, with the default schema name, and a store opens on it,
    writes and reads back. Catches a database whose schema is not the state
    schema, or a store that cannot run on it."""
    var config = _config(server, "schema_test_database")
    _ = _applied(config, embedded(), latest())
    assert_equal(_current(config), latest())
    assert_equal(config.schema(), DEFAULT_SCHEMA)
    var store = _open(config)
    _put(store, "k")
    assert_true(_has(store, "k"), "the store reads what it wrote")


def test_two_test_databases_hold_separate_stores(server: TestServer) raises:
    """A key written through the store of one database is read back there and
    is absent from the other's. Catches two databases sharing rows."""
    var first = _config(server, "schema_separate_a")
    var second = _config(server, "schema_separate_b")
    _ = _applied(first, embedded(), latest())
    _ = _applied(second, embedded(), latest())
    var in_first = _open(first)
    var in_second = _open(second)
    _put(in_first, "only-in-the-first")
    assert_true(_has(in_first, "only-in-the-first"), "the first store holds its key")
    assert_false(_has(in_second, "only-in-the-first"), "the second store does not")


def main() raises:
    var server = TestServer.start()
    test_a_fresh_database_gets_the_schema_and_a_store_runs_on_it(server)
    test_a_store_does_not_create_the_schema_and_says_what_to_run(server)
    test_migrating_to_n_plus_1_leaves_the_serving_n_child_working(server)
    test_a_schema_changed_incompatibly_by_a_newer_release_is_refused(server)
    test_a_schema_older_than_the_binary_needs_is_refused(server)
    test_an_update_never_runs_a_contract_step_and_runs_nothing_when_one_is_pending(server)
    test_a_migration_that_fails_is_rolled_back_whole(server)
    test_an_installer_older_than_the_schema_refuses_and_a_release_it_cannot_serve_is_refused(server)
    test_numbering_gaps_are_refused_in_the_set_and_in_the_database(server)
    test_tables_from_before_the_schema_was_versioned_are_refused(server)
    test_installers_that_race_apply_a_migration_once(server)
    test_a_migration_waits_for_the_schema_lock_for_as_long_as_it_is_told(server)
    test_an_installer_that_waited_while_another_applied_runs_nothing(server)
    test_a_migration_gives_up_when_a_table_it_alters_is_in_use(server)
    test_a_refused_connection_does_not_name_the_database(server)
    test_a_refusal_of_the_opening_statements_is_not_busy(server)
    test_a_test_database_has_the_state_schema_and_a_store_runs_on_it(server)
    test_two_test_databases_hold_separate_stores(server)
    server.stop()
    print("test_postgres_schema: PASS")
