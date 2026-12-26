# =============================================================================
# test_whole.mojo: the checks of the placement that writes its prepare
# deadline, the cancel of a marked job and the start on an untainted host, run
# on the in-memory fake and on the SQLite store.
#
# The port of the checks of crates/js-jobs/src/suite/whole.rs as run by
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs
# (`job_store_tests!`).
#
# Differences from the Rust tests: Rust runs every check through one macro per
# back end; each check is its own test here on each back end
# (`test_<check>_on_fake`, `test_<check>_on_sqlite`), so a failure names its
# check. A check that fails raises an `Error` that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.whole import (
    place_with_writes_the_prepare_deadline_and_drops_the_mark,
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark,
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit,
    a_whole_host_start_refuses_a_host_a_row_holds_tainted,
)


def test_place_with_writes_the_prepare_deadline_and_drops_the_mark_on_fake() raises:
    """A placement with a prepare timeout, a wall limit and a prediction writes them with the mark's delete in one commit, and a failed or refused one writes nothing. Catches a placement that splits the deadline from the mark's delete or loses the limit or the prediction."""
    place_with_writes_the_prepare_deadline_and_drops_the_mark(FakeBackend(Flaw.NONE))


def test_place_with_writes_the_prepare_deadline_and_drops_the_mark_on_sqlite() raises:
    """A placement with a prepare timeout, a wall limit and a prediction writes them with the mark's delete in one commit, and a failed or refused one writes nothing. Catches a placement that splits the deadline from the mark's delete or loses the limit or the prediction."""
    place_with_writes_the_prepare_deadline_and_drops_the_mark(SqliteBackend())


def test_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark_on_fake() raises:
    """A placement over a changed mark, a new mark or a changed job is stale and writes neither row. Catches a store that applies the job's put and then fails the mark's precondition."""
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(FakeBackend(Flaw.NONE))


def test_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark_on_sqlite() raises:
    """A placement over a changed mark, a new mark or a changed job is stale and writes neither row. Catches a store that applies the job's put and then fails the mark's precondition."""
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(SqliteBackend())


def test_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit_on_fake() raises:
    """The cancel of a queued job ends it and deletes its mark in one commit, and loses to a changed or new mark. Catches a store that ends the job and then fails the mark's precondition."""
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(FakeBackend(Flaw.NONE))


def test_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit_on_sqlite() raises:
    """The cancel of a queued job ends it and deletes its mark in one commit, and loses to a changed or new mark. Catches a store that ends the job and then fails the mark's precondition."""
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(SqliteBackend())


def test_a_whole_host_start_refuses_a_host_a_row_holds_tainted_on_fake() raises:
    """A whole-host start is refused on a host a row holds tainted and is stale when a taint lands before its commit. Catches a start that judges the host by its reads and not its commit."""
    a_whole_host_start_refuses_a_host_a_row_holds_tainted(FakeBackend(Flaw.NONE))


def test_a_whole_host_start_refuses_a_host_a_row_holds_tainted_on_sqlite() raises:
    """A whole-host start is refused on a host a row holds tainted and is stale when a taint lands before its commit. Catches a start that judges the host by its reads and not its commit."""
    a_whole_host_start_refuses_a_host_a_row_holds_tainted(SqliteBackend())


def main() raises:
    test_place_with_writes_the_prepare_deadline_and_drops_the_mark_on_fake()
    test_place_with_writes_the_prepare_deadline_and_drops_the_mark_on_sqlite()
    test_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark_on_fake()
    test_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark_on_sqlite()
    test_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit_on_fake()
    test_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit_on_sqlite()
    test_a_whole_host_start_refuses_a_host_a_row_holds_tainted_on_fake()
    test_a_whole_host_start_refuses_a_host_a_row_holds_tainted_on_sqlite()
    print("test_whole: PASS")
