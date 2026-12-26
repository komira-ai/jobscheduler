# =============================================================================
# test_failures.mojo: every check of failures.mojo, the port of the suite
# module crates/js-jobs/src/suite/failures.rs, on the correct in-memory fake and
# on the SQLite store, one test per check and back end.
#
# The Rust runners are crates/js-jobs/tests/fake_jobs.rs and
# tests/sqlite_jobs.rs, which call every check of every module on each back
# end in one test.
#
# Differences from the Rust tests: each check is a test of its own on each
# back end, so a failure names its check; an assertion failure of a check is
# an Error that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.failures import (
    a_failed_read_changes_nothing,
    opening_after_another_store_wrote_the_schema_reads_its_row,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_failed_read_changes_nothing_on_fake() raises:
    """a_failed_read_changes_nothing passes on the correct in-memory
    fake: every operation, with each of its reads failing in turn,
    answers the store's error and leaves every row and the commit
    counters as they were. Catches an operation that writes on after a
    read of its own failed."""
    a_failed_read_changes_nothing(FakeBackend(Flaw.NONE))


def test_a_failed_read_changes_nothing_on_sqlite() raises:
    """a_failed_read_changes_nothing passes on the SQLite store: every
    operation, with each of its reads failing in turn, answers the
    store's error and leaves every row and the commit counters as they
    were. Catches an operation that writes on after a read of its own
    failed."""
    a_failed_read_changes_nothing(SqliteBackend())


def test_opening_after_another_store_wrote_the_schema_reads_its_row_on_fake() raises:
    """opening_after_another_store_wrote_the_schema_reads_its_row passes
    on the correct in-memory fake: an open that lost the race to another
    store's schema write reads that store's version, answers the store's
    error when the read after the lost commit fails, and never writes
    over the other row. Catches an open that keeps its own schema
    version after losing the race, and one that writes over the other
    store's row."""
    opening_after_another_store_wrote_the_schema_reads_its_row(FakeBackend(Flaw.NONE))


def test_opening_after_another_store_wrote_the_schema_reads_its_row_on_sqlite() raises:
    """opening_after_another_store_wrote_the_schema_reads_its_row passes
    on the SQLite store: an open that lost the race to another store's
    schema write reads that store's version, answers the store's error
    when the read after the lost commit fails, and never writes over the
    other row. Catches an open that keeps its own schema version after
    losing the race, and one that writes over the other store's row."""
    opening_after_another_store_wrote_the_schema_reads_its_row(SqliteBackend())


def main() raises:
    test_a_failed_read_changes_nothing_on_fake()
    test_a_failed_read_changes_nothing_on_sqlite()
    test_opening_after_another_store_wrote_the_schema_reads_its_row_on_fake()
    test_opening_after_another_store_wrote_the_schema_reads_its_row_on_sqlite()
    print("test_failures: PASS")
