# =============================================================================
# test_postgres_jobs.mojo: the job store suite on the Postgres back end.
#
# The port of crates/js-jobs/tests/postgres_jobs.rs: every check of the suite
# against `PostgresBackend`, each store a schema of its own in one database.
#
# Differences from the Rust tests:
# - Rust's `job_store_tests!(postgres)` makes one `#[test]` per check; here one
#   test runs them all (`run_job_store_suite`), and a failing check raises an
#   `Error` whose text starts with the check's name.
# - Rust reads the database from the test harness's setting
#   (`KBF_TEST_POSTGRES_URL`); here `main` starts a server of the test's own
#   (`js_state_testdb.TestServer`, the PostgreSQL build the test's data stages
#   as `postgres/`) and passes its URL, as the state store's Postgres
#   conformance test does.
# =============================================================================

from js_state.postgres import Flaw
from js_state_testdb import TestServer

from js_jobs_suite import PostgresBackend, run_job_store_suite


def test_the_whole_suite_runs_on_postgres(url: String) raises:
    """Every check of the job store suite passes against the Postgres store,
    each on a schema of its own in the database at `url`. Catches a behaviour
    of `JobStore` that holds on the fake and SQLite but not on Postgres (a
    feed, head or transaction difference the job store leans on), and a check
    that only passes on one back end."""
    run_job_store_suite(PostgresBackend(url, Flaw.NONE))


def main() raises:
    var server = TestServer.start()
    var url = server.config_url("postgres")
    test_the_whole_suite_runs_on_postgres(url)
    # The server lives to here: a value ends after its last use.
    server.stop()
    print("test_postgres_jobs: PASS")
