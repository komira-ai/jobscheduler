# =============================================================================
# test_postgres_serving.mojo: `js_state.postgres.serving.probe` against a real
# server: who is connected under an application name, read without a lock.
#
# The ported tests of crates/js-state/tests/postgres_serving.rs
# (`a_connected_process_is_found_by_its_application_name`,
# `a_probe_that_fails_says_why_without_the_url`); its third test,
# `the_writer_probe_of_a_postgres_target_reads_the_sessions`, is about
# `WriterLock.probe` and `WriterTarget`, which this port does not have (the
# update hook's own tests hold that half).
#
# Differences from the Rust tests: one `TestServer` serves the whole program,
# and every test names its connections with an application name of its own, so
# the sessions of one test are not the sessions of another; the database the
# sessions are in is the same for all (the probe reads `current_database()`),
# and the test of "its own database only" makes a second database.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import SystemClock
from js_state.postgres import PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest
from js_state.postgres.serving import OLDEST, ProbeFailed, probe
from js_state_testdb import TestServer

comptime _Pg = PostgresStore[SystemClock]
comptime _DB = "serving_test"
comptime _OTHER_DB = "serving_other"


def _named(server: TestServer, database: String, name: String) raises -> PostgresConfig:
    """A configuration for `database` that connects under the application name `name`, with the schema made."""
    var config = PostgresConfig.parse(server.config_url(database)).with_application_name(name)
    _ = apply(config, embedded(), latest())
    return config^


def _all_digits(text: String) -> Bool:
    if text.byte_length() == 0:
        return False
    for b in text.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return False
    return True


def _failure(config: PostgresConfig) -> String:
    """The text a probe that must fail fails with."""
    try:
        _ = probe(config)
    except e:
        return String(e)
    return String("probed")


def test_a_connected_process_is_found_by_its_application_name(server: TestServer) raises:
    """A process connected under an application name is found as `<pid>@<start>` by that name and by no other, in its own database only, and a second process under the name does not hide the first.

    Catches a probe that answers for any session of the database, or one that reads another database's sessions."""
    var config = _named(server, _DB, "js-serving-a")
    assert_false(Bool(probe(config)), "nobody is connected yet")

    var first = _Pg.open(config.copy())
    _ = first.get("k")
    var found = probe(config)
    assert_true(Bool(found), "the connected process is found")
    var text = found.value()
    var at = text.find("@").or_else(-1)
    assert_true(at > 0, text)
    assert_true(_all_digits(String(text[byte=0:at])), text)
    var started = String(text[byte = at + 1 :])
    assert_true(_all_digits(started), text)
    assert_true(started != "0", text)

    var other = _named(server, _DB, "js-serving-b")
    assert_false(Bool(probe(other)), "another name is not found")

    # The same name in another database is not the same process.
    var elsewhere = _named(server, _OTHER_DB, "js-serving-a")
    assert_false(Bool(probe(elsewhere)), "another database's sessions are not read")

    var second = _Pg.open(config.copy())
    _ = second.get("k")
    assert_true(Bool(probe(config)))
    _ = first^
    _ = second^
    assert_false(Bool(probe(config)), "the sessions ended with the stores")


def test_a_probe_that_fails_says_why_without_the_url(server: TestServer) raises:
    """A server's refusal is reported by its SQLSTATE alone, and a server that cannot be reached as the client says it, neither carrying the URL.

    Catches a refusal that quotes the server's text (which can name the role or the database)."""
    var missing = PostgresConfig.parse(server.config_url("no_such_database"))
    assert_equal(_failure(missing), "the server refused (SQLSTATE 3D000)")
    var nowhere = PostgresConfig.parse("postgres://nobody@127.0.0.1:1/none")
    var said = _failure(nowhere)
    assert_true(said != "probed", "nothing listens on port 1")
    assert_false("127.0.0.1:1/none" in said, said)
    assert_false("nobody" in said, said)


def test_the_query_leaves_out_the_probes_own_session_and_takes_the_oldest() raises:
    """The statement asks for the oldest session of the database under the name, other than its own, by backend start and then pid."""
    assert_true("application_name = $1" in String(OLDEST))
    assert_true("pid <> pg_backend_pid()" in String(OLDEST))
    assert_true("ORDER BY backend_start, pid LIMIT 1" in String(OLDEST))
    assert_true("datname = current_database()" in String(OLDEST))
    assert_equal(String(ProbeFailed("x")), "x")
    assert_true(ProbeFailed("x") == ProbeFailed("x"))
    assert_true(ProbeFailed("x") != ProbeFailed("y"))


def main() raises:
    var server = TestServer.start()
    server.create_database(_DB)
    server.create_database(_OTHER_DB)
    test_a_connected_process_is_found_by_its_application_name(server)
    test_a_probe_that_fails_says_why_without_the_url(server)
    test_the_query_leaves_out_the_probes_own_session_and_takes_the_oldest()
    server.stop()
    print("test_postgres_serving: PASS")
