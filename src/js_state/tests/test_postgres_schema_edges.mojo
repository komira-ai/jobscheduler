# =============================================================================
# test_postgres_schema_edges.mojo: the installer's step of the Postgres back
# end (`js_state.postgres.schema`) against databases that are not what the
# installer makes: a `schema_version` table with a column missing or of the
# wrong type (also as a view that fails when it runs inside the migration's
# transaction), a migration whose own statements fail the commit or collide
# with the runner's row, and a lock wait of less than a millisecond.
#
# Each test makes a schema of its own (named for the test) in one database and
# builds the odd table with SQL before it calls the installer's step. One
# `TestServer` serves the whole program. No test measures time.
#
# Differences from the Rust tests: none of these has a Rust counterpart. The
# Rust installer reads `schema_version` with the `postgres` crate, whose typed
# getters fail in their own words; here the client's words are not pinned, only
# that the failure is the installer's `Database` error.
# =============================================================================

from js_state.postgres import PostgresConfig
from js_state.postgres.schema import (
    Migration,
    apply,
    apply_within,
    current,
    embedded,
    extend,
    latest,
)
from js_state_testdb import TestServer
from std.testing import assert_equal, assert_true

# The database every schema of this program is made in.
comptime _DB = "schema_edges_test"
comptime _PREFIX = "state database: "


def _config(server: TestServer, schema: String) raises -> PostgresConfig:
    """A configuration of `schema` in the shared database; nothing is made."""
    return (
        PostgresConfig.parse(server.config_url(_DB))
        .with_schema(schema)
        .with_application_name(schema)
    )


def _sql(server: TestServer, sql: String) raises:
    """Runs `sql` on the shared database."""
    server.execute(_DB, sql)


def _apply_refusal(
    config: PostgresConfig, set: List[Migration], upto: UInt32
) raises -> String:
    """The text of the error `apply` fails with."""
    var ran = String()
    try:
        ran = String(apply(config, set, upto))
    except e:
        return String(e)
    raise Error("apply was expected to fail and ran: " + ran)


def _current_refusal(config: PostgresConfig) raises -> String:
    """The text of the error `current` fails with."""
    var said = String()
    try:
        said = String(current(config))
    except e:
        return String(e)
    raise Error("current was expected to fail and answered: " + said)


def _tables(server: TestServer, schema: String, table: String) raises -> String:
    """How many tables `table` the schema `schema` holds, as text."""
    var rows = server.column(
        _DB,
        "SELECT count(*) FROM information_schema.tables WHERE table_schema = '"
        + schema
        + "' AND table_name = '"
        + table
        + "'",
    )
    return rows[0]


def _third(name: String, body: String) raises -> List[Migration]:
    """The embedded set and a third, expand migration `name` of `body`."""
    var more = List[Migration]()
    more.append(Migration(3, name, "-- kbf-migration: expand\n" + body))
    return extend(embedded(), more^)


def test_the_schema_of_a_version_table_without_its_kind_column_is_a_database_error(
    server: TestServer,
) raises:
    """With a `schema_version` that has no `kind` column, `current` fails as
    the installer's database error with the server's words, and does not
    answer a version. Catches a table the installer cannot read taken for an
    empty one (a store that then creates the schema over it)."""
    var config = _config(server, "se_no_kind")
    _sql(server, "CREATE SCHEMA se_no_kind")
    _sql(server, "CREATE TABLE se_no_kind.schema_version (version integer)")
    var said = _current_refusal(config)
    assert_true(said.startswith(_PREFIX), said)
    assert_true('column "kind" does not exist' in said, said)


def test_a_version_the_installer_cannot_read_as_a_number_is_a_database_error(
    server: TestServer,
) raises:
    """With a `schema_version` whose version column is text that is no number,
    `current` fails as the installer's database error. Catches a version read
    as 0 or as the last one (a database taken for an older schema than it
    is)."""
    var config = _config(server, "se_text_version")
    _sql(server, "CREATE SCHEMA se_text_version")
    _sql(server, "CREATE TABLE se_text_version.schema_version (version text, kind text)")
    _sql(server, "INSERT INTO se_text_version.schema_version VALUES ('abc', 'expand')")
    var said = _current_refusal(config)
    assert_true(said.startswith(_PREFIX), said)


def test_a_migration_whose_version_row_cannot_be_written_is_rolled_back(
    server: TestServer,
) raises:
    """With a `schema_version` that has no `name` column, `apply` runs the
    first migration, fails when it records it, and leaves none of its tables.
    Catches a migration that stays applied without a record of it (the next
    run would fail on its tables)."""
    var config = _config(server, "se_no_name")
    _sql(server, "CREATE SCHEMA se_no_name")
    _sql(server, "CREATE TABLE se_no_name.schema_version (version integer, kind text)")
    var said = _apply_refusal(config, embedded(), latest())
    assert_true(said.startswith(_PREFIX), said)
    assert_true('column "name" of relation "schema_version" does not exist' in said, said)
    assert_equal(_tables(server, "se_no_name", "kv"), "0", "the migration was rolled back")


def test_a_version_table_that_fails_inside_the_migrations_transaction_is_a_database_error(
    server: TestServer,
) raises:
    """With a `schema_version` that is a view which answers a version while
    no lock wait is set and divides by zero once the migration's transaction
    has set one, `apply_within` reads the version, begins the next migration,
    and fails when it asks whether the migration is taken, as the installer's
    database error with the server's words, leaving nothing of the migration.
    Catches a failed question taken for the answer no (the migration would run
    twice)."""
    var config = _config(server, "se_view")
    _sql(server, "CREATE SCHEMA se_view")
    _sql(
        server,
        "CREATE VIEW se_view.schema_version AS SELECT"
        " (CASE WHEN current_setting('lock_timeout') = '0' THEN 1"
        " ELSE 1 / (random() * 0)::int END) AS version,"
        " 'one'::text AS name, 'expand'::text AS kind",
    )
    var said = String()
    try:
        said = String(apply_within(config, embedded(), latest(), 1_000_000_000))
    except e:
        said = String(e)
    assert_true(said.startswith(_PREFIX), said)
    assert_true("division by zero" in said, said)
    assert_equal(_tables(server, "se_view", "writer_generation"), "0")


def test_a_migration_whose_commit_the_server_refuses_leaves_the_earlier_ones_applied(
    server: TestServer,
) raises:
    """A third migration that breaks a deferred constraint is refused by the
    server at its commit: `apply` fails as the installer's database error with
    the server's words, the first two migrations stay applied, and the third
    leaves no table. Catches a commit that fails and is taken for a success
    (a version recorded for a migration that did not happen)."""
    var config = _config(server, "se_deferred")
    var set = _third(
        "deferred",
        "CREATE TABLE dup (a integer UNIQUE DEFERRABLE INITIALLY DEFERRED);\n"
        "INSERT INTO dup VALUES (1), (1);\n",
    )
    var said = _apply_refusal(config, set, 3)
    assert_true(said.startswith(_PREFIX), said)
    assert_true("duplicate key value" in said, said)
    assert_equal(current(config), latest(), "the first two stay applied")
    assert_equal(_tables(server, "se_deferred", "dup"), "0")


def test_a_migration_that_writes_its_own_version_row_collides_with_the_runners(
    server: TestServer,
) raises:
    """A third migration that inserts its own `schema_version` row makes the
    runner's insert of the same version fail: `apply` fails as the
    installer's database error with the server's words, and the migration is
    rolled back with its table. Catches a runner that records a version
    twice, or one that lets a migration stay applied after its record
    failed."""
    var config = _config(server, "se_own_row")
    var set = _third(
        "own_row",
        "CREATE TABLE own (a integer);\n"
        "INSERT INTO schema_version (version, name, kind) VALUES (3, 'own_row', 'expand');\n",
    )
    var said = _apply_refusal(config, set, 3)
    assert_true(said.startswith(_PREFIX), said)
    assert_true("duplicate key value" in said, said)
    assert_equal(current(config), latest(), "the first two stay applied")
    assert_equal(_tables(server, "se_own_row", "own"), "0")


def test_a_lock_wait_of_less_than_a_millisecond_still_applies(
    server: TestServer,
) raises:
    """`apply_within` with a wait of 500 microseconds against a lock nobody
    holds applies every migration: the wait is rounded up to a millisecond
    where it is given to the server. Catches a wait under a millisecond sent
    as 0, which the server takes as no limit, or refused."""
    var config = _config(server, "se_short_wait")
    var outcome = apply_within(config, embedded(), latest(), 500_000)
    assert_equal(String(outcome), "created the schema at version 2")
    assert_equal(current(config), latest())


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    test_the_schema_of_a_version_table_without_its_kind_column_is_a_database_error(server)
    test_a_version_the_installer_cannot_read_as_a_number_is_a_database_error(server)
    test_a_migration_whose_version_row_cannot_be_written_is_rolled_back(server)
    test_a_version_table_that_fails_inside_the_migrations_transaction_is_a_database_error(server)
    test_a_migration_whose_commit_the_server_refuses_leaves_the_earlier_ones_applied(server)
    test_a_migration_that_writes_its_own_version_row_collides_with_the_runners(server)
    test_a_lock_wait_of_less_than_a_millisecond_still_applies(server)
    server.stop()
    print("test_postgres_schema_edges: PASS")
