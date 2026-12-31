# =============================================================================
# test_tail_postgres.mojo: the tail counter scenarios on Postgres.
#
# The port of crates/js-usage/tests/postgres_tail.rs: every scenario of the
# package's tail cases, each over a schema of its own in one database.
#
# Differences from the Rust test:
# - Rust's `tail_store_tests!(postgres)` makes one `#[test]` per scenario; here one
#   test runs them all (`run_all`), and a failing scenario raises an `Error` whose
#   text starts with its name.
# - Rust reads the database from the test harness's setting; here `main` starts a
#   server of the test's own (`js_state_testdb.TestServer`, the PostgreSQL build
#   the test's data stages as `postgres/`) and passes its URL, as the job store
#   suite's Postgres test does.
# - The factory is a copy of the suite's `PostgresBackend` store opening (a schema
#   of its own, made by the installer's step), as a test file cannot export what
#   another imports.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp

from clock import ManualClock
from js_state.postgres import Flaw, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest_of
from js_state_testdb import TestServer

from js_usage.tail_cases_more import run_all
from js_usage.testkit import StoreFactory, Wrapped


def _fresh_name() raises -> String:
    """A schema name no other store of this machine has: `kbf_t` and the last
    part of a new temporary directory's name, in lower case with every other
    character turned to `_`."""
    var dir = mkdtemp()
    var bytes = dir.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            start = i + 1
    var name = String("kbf_t")
    for i in range(start, len(bytes)):
        var b = Int(bytes[i])
        if b >= ord("A") and b <= ord("Z"):
            b += 32
        if (b >= ord("a") and b <= ord("z")) or (b >= ord("0") and b <= ord("9")):
            name += chr(b)
        else:
            name += "_"
    return name^


struct _PostgresFactory(StoreFactory):
    """Fresh Postgres stores, each a schema of its own in the database at `url`."""

    comptime S = PostgresStore[ManualClock]

    var url: String

    def __init__(out self, url: String):
        self.url = url

    def open(self) raises -> ArcPointer[Wrapped[PostgresStore[ManualClock]]]:
        """A fresh, empty store in a new schema."""
        var name = _fresh_name()
        var config: PostgresConfig
        try:
            config = (
                PostgresConfig.parse(self.url)
                .with_schema(name)
                .with_application_name(name)
            )
        except e:
            raise Error(String(e))
        var set = embedded()
        try:
            _ = apply(config, set, latest_of(set))
        except e:
            raise Error(String(e))
        try:
            var store = (
                PostgresStore[ManualClock]
                .open(config^)
                .with_clock(ManualClock())
                .with_flaw(Flaw.NONE)
            )
            return ArcPointer[Wrapped[PostgresStore[ManualClock]]](
                Wrapped[PostgresStore[ManualClock]](
                    ArcPointer[PostgresStore[ManualClock]](store^)
                )
            )
        except e:
            raise Error(String(e))


def test_every_tail_scenario_runs_on_postgres(url: String) raises:  # (ported)
    """Every tail counter scenario passes against the Postgres store, each store a
    schema of its own in the database at `url`. Catches a behaviour of the tail
    counters that holds on the fake and SQLite but not on Postgres (a conditional
    write or a scan order the counters lean on)."""
    run_all(_PostgresFactory(url))


def main() raises:
    var server = TestServer.start()
    var url = server.config_url("postgres")
    test_every_tail_scenario_runs_on_postgres(url)
    # The server lives to here: a value ends after its last use.
    server.stop()
    print("test_tail_postgres: PASS")
