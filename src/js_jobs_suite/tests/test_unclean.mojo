# =============================================================================
# test_unclean.mojo: the checks of unclean.mojo (the port of
# crates/js-jobs/src/suite/unclean.rs) run on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run every check of the suite; here each
# check of this module is one test per back end, so a failure names its check.
#
# Differences from the Rust tests: a check that fails raises an `Error` that the
# test lets out, so the runner shows the check's message.
# =============================================================================

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.unclean import (
    the_unclean_hosts_follow_the_rows_between_calls,
)
from js_state import Flaw
from js_state_conformance import FakeBackend


def test_the_unclean_hosts_follow_the_rows_between_calls_on_fake() raises:
    """On the in-memory fake, unclean_nodes answers what the rows say at each
    call: a first read of rows written before it, a new unclean host, a host
    clean again and a forgotten host. Catches a set that is read once and
    kept, and one that misses a write made before it was first read."""
    the_unclean_hosts_follow_the_rows_between_calls(FakeBackend(Flaw.NONE))


def test_the_unclean_hosts_follow_the_rows_between_calls_on_sqlite() raises:
    """On the SQLite store, unclean_nodes answers what the rows say at each
    call: a first read of rows written before it, a new unclean host, a host
    clean again and a forgotten host. Catches a set that is read once and
    kept, and one that misses a write made before it was first read."""
    the_unclean_hosts_follow_the_rows_between_calls(SqliteBackend())


def main() raises:
    test_the_unclean_hosts_follow_the_rows_between_calls_on_fake()
    test_the_unclean_hosts_follow_the_rows_between_calls_on_sqlite()
    print("test_unclean: PASS")
