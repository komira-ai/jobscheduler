# =============================================================================
# test_attempt_sweep.mojo: the checks of attempt_sweep.mojo (the port of crates/js-jobs/src/suite/attempt_sweep.rs),
# each on the in-memory store without a deliberate defect and on SQLite.
#
# Differences from the Rust tests: the Rust runners (tests/fake_jobs.rs and
# tests/sqlite_jobs.rs, `job_store_tests!`) run every check on a back end as
# one test each; here a check is one test per back end, `test_<check>_on_fake`
# and `test_<check>_on_sqlite`, and a failing check raises the `Error` with the
# check's own message. Time is the `ManualClock` the back end is opened with.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.attempt_sweep import (
    the_sweep_deletes_a_jobs_attempt_rows_first,
    the_sweep_deletes_orphan_attempt_rows,
    a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing,
    a_sweep_transaction_holds_at_most_a_page_of_attempt_rows,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_the_sweep_deletes_a_jobs_attempt_rows_first_on_fake() raises:
    """On the in-memory store: A job's attempt rows survive a tick before its retention end and go with the job after
    it, and nothing of a job that is not due; `delete_swept` deletes the rows too, in
    pages when there are many, and a failed second commit leaves the job for the next tick.
    Catches a sweep that deletes the job and leaves its attempt rows, deletes the rows of a job not yet due, or a `delete_swept` that forgets the rows."""
    the_sweep_deletes_a_jobs_attempt_rows_first(FakeBackend(Flaw.NONE))


def test_the_sweep_deletes_a_jobs_attempt_rows_first_on_sqlite() raises:
    """On the SQLite store: A job's attempt rows survive a tick before its retention end and go with the job after
    it, and nothing of a job that is not due; `delete_swept` deletes the rows too, in
    pages when there are many, and a failed second commit leaves the job for the next tick.
    Catches a sweep that deletes the job and leaves its attempt rows, deletes the rows of a job not yet due, or a `delete_swept` that forgets the rows."""
    the_sweep_deletes_a_jobs_attempt_rows_first(SqliteBackend())


def test_the_sweep_deletes_orphan_attempt_rows_on_fake() raises:
    """On the in-memory store: Attempt rows whose job is absent are deleted by a tick over successive pages, the rows
    of a live job and malformed keys stay, the search wraps, a job recorded meanwhile
    keeps its rows, and a tick with nothing to delete commits nothing.
    Catches a search that deletes a live job's rows or a malformed key, never reaches rows past the first page, does not wrap, ignores a job recorded meanwhile, or commits when it finds nothing."""
    the_sweep_deletes_orphan_attempt_rows(FakeBackend(Flaw.NONE))


def test_the_sweep_deletes_orphan_attempt_rows_on_sqlite() raises:
    """On the SQLite store: Attempt rows whose job is absent are deleted by a tick over successive pages, the rows
    of a live job and malformed keys stay, the search wraps, a job recorded meanwhile
    keeps its rows, and a tick with nothing to delete commits nothing.
    Catches a search that deletes a live job's rows or a malformed key, never reaches rows past the first page, does not wrap, ignores a job recorded meanwhile, or commits when it finds nothing."""
    the_sweep_deletes_orphan_attempt_rows(SqliteBackend())


def test_a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing_on_fake() raises:
    """On the in-memory store: A page of the sweep whose job's row is rewritten before its commit answers `Stale` and
    deletes nothing; the next tick deletes everything.
    Catches a page commit that does not check the job's row, so that rows go while the job's row moved, and a job left half deleted."""
    a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing(FakeBackend(Flaw.NONE))


def test_a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing_on_sqlite() raises:
    """On the SQLite store: A page of the sweep whose job's row is rewritten before its commit answers `Stale` and
    deletes nothing; the next tick deletes everything.
    Catches a page commit that does not check the job's row, so that rows go while the job's row moved, and a job left half deleted."""
    a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing(SqliteBackend())


def test_a_sweep_transaction_holds_at_most_a_page_of_attempt_rows_on_fake() raises:
    """On the in-memory store: Two due jobs whose rows each fit a page but together do not are swept in two commits,
    the second job's rows first in a commit of their own.
    Catches a batch transaction that gathers every due job's rows whatever their number, and a split that commits the job before its rows."""
    a_sweep_transaction_holds_at_most_a_page_of_attempt_rows(FakeBackend(Flaw.NONE))


def test_a_sweep_transaction_holds_at_most_a_page_of_attempt_rows_on_sqlite() raises:
    """On the SQLite store: Two due jobs whose rows each fit a page but together do not are swept in two commits,
    the second job's rows first in a commit of their own.
    Catches a batch transaction that gathers every due job's rows whatever their number, and a split that commits the job before its rows."""
    a_sweep_transaction_holds_at_most_a_page_of_attempt_rows(SqliteBackend())


def main() raises:
    test_the_sweep_deletes_a_jobs_attempt_rows_first_on_fake()
    test_the_sweep_deletes_a_jobs_attempt_rows_first_on_sqlite()
    test_the_sweep_deletes_orphan_attempt_rows_on_fake()
    test_the_sweep_deletes_orphan_attempt_rows_on_sqlite()
    test_a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing_on_fake()
    test_a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing_on_sqlite()
    test_a_sweep_transaction_holds_at_most_a_page_of_attempt_rows_on_fake()
    test_a_sweep_transaction_holds_at_most_a_page_of_attempt_rows_on_sqlite()
    print("test_attempt_sweep: PASS")
