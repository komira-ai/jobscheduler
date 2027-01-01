# =============================================================================
# test_machine_postgres.mojo: the hook's store probe over a real Postgres
# server (js_state_testdb): the schema it reads, and the serving process it
# finds by the application name.
#
# The ported tests of crates/js-lease-server/tests/update_hook/machine.rs
# (`a_postgres_probe_reads_the_schema_and_the_serving_process`,
# `a_postgres_database_without_a_schema_is_missing`).
#
# Differences from the Rust tests: one `TestServer` serves the program, and a
# database of its own is made for each test.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import SystemClock
from js_state.postgres import PostgresConfig, PostgresStore
from js_state.postgres.config import Supported
from js_state.postgres.schema import apply, embedded, latest
from js_state_testdb import TestServer

from js_server_update_hook.machine import APPLICATION_NAME, StoreProbe
from js_server_update_hook.ports import Schema

comptime _Pg = PostgresStore[SystemClock]


def _probe(server: TestServer, database: String) raises -> StoreProbe:
    var config = PostgresConfig.parse(server.config_url(database)).with_application_name(
        String(APPLICATION_NAME)
    )
    return StoreProbe(None, Optional[PostgresConfig](config^))


def test_a_postgres_probe_reads_the_schema_and_the_serving_process(server: TestServer) raises:
    """A database with the schema made has a version this release runs on; its writer is free while no server is connected, and held, with a holder that stays the same while the server stays connected, once one is (the probe reads the sessions under the server's application name)."""
    server.create_database("hook_serving")
    var probe = _probe(server, "hook_serving")
    var config = probe.postgres.value().copy()
    _ = apply(config, embedded(), latest())
    var schema = probe.schema()
    assert_true(schema.kind == Schema.RUNS)
    assert_equal(schema.found, Supported.this_build().max)
    assert_false(probe.writer().is_held)
    var store = _Pg.open(config.copy())
    _ = store.get("k")
    var state = probe.writer()
    assert_true(state.is_held)
    assert_equal(probe.writer().holder, state.holder)
    _ = store^
    assert_false(probe.writer().is_held)


def test_a_postgres_database_without_a_schema_is_missing(server: TestServer) raises:
    """A database with no schema reads as `Missing`."""
    server.create_database("hook_empty")
    var probe = _probe(server, "hook_empty")
    assert_true(probe.schema().kind == Schema.MISSING)


def main() raises:
    var server = TestServer.start()
    test_a_postgres_probe_reads_the_schema_and_the_serving_process(server)
    test_a_postgres_database_without_a_schema_is_missing(server)
    print("test_machine_postgres: PASS")
