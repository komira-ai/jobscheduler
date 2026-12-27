# =============================================================================
# test_retire.mojo: the retirement of a host's row (retire.mojo) on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/src/suite/retire.rs: every check of the module runs on
# `FakeBackend(Flaw.NONE)` and on `SqliteBackend()`, one test per check and back end,
# so a failure names the check and the store.
#
# Differences from the Rust tests: Rust runs the whole suite in one test per back
# end (`run_job_store_suite`); here each check of the module is a test of its own.
# A check that fails raises an Error whose text starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.retire import (
    retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id,
    retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work,
    retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs,
    retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id_on_fake() raises:
    """On the in-memory fake: A live row, heard exactly the grace ago, is kept; a lost row is retired so a full pool admits a new id; a repeat finds no row and writes nothing.
    Catches a retirement of a live host, a full pool that still counts a retired row, and a repeat that fails or writes."""
    retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id(FakeBackend(Flaw.NONE))


def test_retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id_on_sqlite() raises:
    """On the SQLite store: A live row, heard exactly the grace ago, is kept; a lost row is retired so a full pool admits a new id; a repeat finds no row and writes nothing.
    Catches a retirement of a live host, a full pool that still counts a retired row, and a repeat that fails or writes."""
    retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id(SqliteBackend())


def test_retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work_on_fake() raises:
    """On the in-memory fake: A lost host's row is kept, with the right reason, while it holds a job, a taint, a binding with a taint, a cordon or a scale-down mark; a host whose allocation was freed is retired.
    Catches a retirement under a job or taint the host still holds, one that counts a freed allocation as held, and a refusal that names the wrong reason."""
    retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work(FakeBackend(Flaw.NONE))


def test_retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work_on_sqlite() raises:
    """On the SQLite store: A lost host's row is kept, with the right reason, while it holds a job, a taint, a binding with a taint, a cordon or a scale-down mark; a host whose allocation was freed is retired.
    Catches a retirement under a job or taint the host still holds, one that counts a freed allocation as held, and a refusal that names the wrong reason."""
    retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work(SqliteBackend())


def test_retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs_on_fake() raises:
    """On the in-memory fake: A lost host owed only the stops of ended jobs is retired and leaves its allocations releasing; a stop owed for a job that has not ended, or a booked job, keeps the row.
    Catches a retirement refused for a stop the host will never confirm, and one that drops a host still owed a cancel's stop or holding a booked job."""
    retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs(FakeBackend(Flaw.NONE))


def test_retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs_on_sqlite() raises:
    """On the SQLite store: A lost host owed only the stops of ended jobs is retired and leaves its allocations releasing; a stop owed for a job that has not ended, or a booked job, keeps the row.
    Catches a retirement refused for a stop the host will never confirm, and one that drops a host still owed a cancel's stop or holding a booked job."""
    retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs(SqliteBackend())


def test_retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure_on_fake() raises:
    """On the in-memory fake: A beat between the read and the delete keeps the row, a row deleted by another server is absent, and a failed commit, an unreadable binding or a failed clock deletes nothing.
    Catches a retirement that deletes a row a beat has just refreshed, reports a row it did not delete, or judges on a binding it could not read."""
    retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure(FakeBackend(Flaw.NONE))


def test_retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure_on_sqlite() raises:
    """On the SQLite store: A beat between the read and the delete keeps the row, a row deleted by another server is absent, and a failed commit, an unreadable binding or a failed clock deletes nothing.
    Catches a retirement that deletes a row a beat has just refreshed, reports a row it did not delete, or judges on a binding it could not read."""
    retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure(SqliteBackend())


def main() raises:
    test_retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id_on_fake()
    test_retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id_on_sqlite()
    test_retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work_on_fake()
    test_retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work_on_sqlite()
    test_retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs_on_fake()
    test_retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs_on_sqlite()
    test_retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure_on_fake()
    test_retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure_on_sqlite()
    print("test_retire: PASS")
