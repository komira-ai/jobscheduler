# =============================================================================
# test_logs.mojo: the checks of the logs module of the job store suite, run on the
# in-memory fake and on the SQLite back end.
#
# The port of crates/js-jobs/src/suite/logs.rs as crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run it (one test of each per check).
#
# Differences from the Rust tests: a check that fails raises an Error whose text
# starts with the check's name, which the runner shows; the Rust runners call every
# check from one test per back end, these have one test per check and back end.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.logs import (
    the_log_lengths_are_kept_with_the_result_and_swept_with_it,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_the_log_lengths_are_kept_with_the_result_and_swept_with_it_on_fake() raises:
    """On the in-memory fake: the lengths of the log streams that a result
    reports are written with it, read back unchanged after the end, a read
    and a restart, are absent from a result that reported none, sit in the
    one row field, and are deleted with the job by the retention sweep.
    Catches a result that loses its log lengths on the way to the row, a row
    that holds them outside their field, lengths that change over a restart,
    or a sweep that leaves them behind.
    """
    the_log_lengths_are_kept_with_the_result_and_swept_with_it(FakeBackend(Flaw.NONE))


def test_the_log_lengths_are_kept_with_the_result_and_swept_with_it_on_sqlite() raises:
    """On the SQLite back end: the lengths of the log streams that a result
    reports are written with it, read back unchanged after the end, a read
    and a restart, are absent from a result that reported none, sit in the
    one row field, and are deleted with the job by the retention sweep.
    Catches a result that loses its log lengths on the way to the row, a row
    that holds them outside their field, lengths that change over a restart,
    or a sweep that leaves them behind.
    """
    the_log_lengths_are_kept_with_the_result_and_swept_with_it(SqliteBackend())


def main() raises:
    test_the_log_lengths_are_kept_with_the_result_and_swept_with_it_on_fake()
    test_the_log_lengths_are_kept_with_the_result_and_swept_with_it_on_sqlite()
    print("test_logs: PASS")
