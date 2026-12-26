# =============================================================================
# test_races.mojo: the checks of a second writer between an operation's read and its commit, on the fake and on SQLite.
#
# Runs every check of crates/js-jobs/src/suite/races.rs (ported in
# js_jobs_suite) once on the in-memory fake without a flaw and once on the SQLite
# back end, one test per check and back end, as crates/js-jobs/tests/fake_jobs.rs
# and sqlite_jobs.rs run them.
#
# Differences from the Rust tests: the fake runs without a flaw only; the checks
# that Rust runs against a fake with a deliberate defect are in the package's
# flawed-fake tests. A failed assertion of a check is an Error whose text starts
# with the check's name, which the runner shows.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.races import (
    a_cancel_that_loses_to_a_placement_is_stale,
    a_move_that_loses_its_job_version_is_stale,
    a_placement_over_a_changed_freed_allocation_is_stale,
    a_release_that_loses_to_a_free_is_stale,
    concurrent_frees_keep_the_first_committed_reason,
    requeue_loses_to_a_change_of_either_row,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_requeue_loses_to_a_change_of_either_row_on_fake() raises:
    """A requeue whose job, or whose allocation, another writer changed is stale:
    neither row is written. On the in-memory fake without a flaw. Catches a
    store that applies the job's put and then fails the allocation's
    precondition, leaving the job requeued with its allocation still booked."""
    requeue_loses_to_a_change_of_either_row(FakeBackend(Flaw.NONE))


def test_requeue_loses_to_a_change_of_either_row_on_sqlite() raises:
    """A requeue whose job, or whose allocation, another writer changed is stale:
    neither row is written. On the SQLite back end. Catches a store that
    applies the job's put and then fails the allocation's precondition,
    leaving the job requeued with its allocation still booked."""
    requeue_loses_to_a_change_of_either_row(SqliteBackend())


def test_a_move_that_loses_its_job_version_is_stale_on_fake() raises:
    """A move whose job another writer changed (a cancel intent) is stale, and
    the intent stands. On the in-memory fake without a flaw. Catches a move
    that writes over the other writer's cancel intent."""
    a_move_that_loses_its_job_version_is_stale(FakeBackend(Flaw.NONE))


def test_a_move_that_loses_its_job_version_is_stale_on_sqlite() raises:
    """A move whose job another writer changed (a cancel intent) is stale, and
    the intent stands. On the SQLite back end. Catches a move that writes over
    the other writer's cancel intent."""
    a_move_that_loses_its_job_version_is_stale(SqliteBackend())


def test_a_cancel_that_loses_to_a_placement_is_stale_on_fake() raises:
    """A cancel of a queued job that another writer placed meanwhile is stale:
    the placement and its allocation stand, and the cancel tried again is an
    intent on the placed job. On the in-memory fake without a flaw. Catches a
    cancel that overwrites the placement or loses the allocation."""
    a_cancel_that_loses_to_a_placement_is_stale(FakeBackend(Flaw.NONE))


def test_a_cancel_that_loses_to_a_placement_is_stale_on_sqlite() raises:
    """A cancel of a queued job that another writer placed meanwhile is stale:
    the placement and its allocation stand, and the cancel tried again is an
    intent on the placed job. On the SQLite back end. Catches a cancel that
    overwrites the placement or loses the allocation."""
    a_cancel_that_loses_to_a_placement_is_stale(SqliteBackend())


def test_a_release_that_loses_to_a_free_is_stale_on_fake() raises:
    """A release that another writer's free beats is stale, and the allocation
    stays freed with the free's reason; tried again it answers the freed
    allocation. On the in-memory fake without a flaw. Catches a release that
    overwrites the free's reason or the freed step."""
    a_release_that_loses_to_a_free_is_stale(FakeBackend(Flaw.NONE))


def test_a_release_that_loses_to_a_free_is_stale_on_sqlite() raises:
    """A release that another writer's free beats is stale, and the allocation
    stays freed with the free's reason; tried again it answers the freed
    allocation. On the SQLite back end. Catches a release that overwrites the
    free's reason or the freed step."""
    a_release_that_loses_to_a_free_is_stale(SqliteBackend())


def test_concurrent_frees_keep_the_first_committed_reason_on_fake() raises:
    """Two frees with different reasons: the one that commits first stands, the
    other is stale, and tried again it answers the first one's reason. On the
    in-memory fake without a flaw. Catches a second free that replaces the
    first committed reason."""
    concurrent_frees_keep_the_first_committed_reason(FakeBackend(Flaw.NONE))


def test_concurrent_frees_keep_the_first_committed_reason_on_sqlite() raises:
    """Two frees with different reasons: the one that commits first stands, the
    other is stale, and tried again it answers the first one's reason. On the
    SQLite back end. Catches a second free that replaces the first committed
    reason."""
    concurrent_frees_keep_the_first_committed_reason(SqliteBackend())


def test_a_placement_over_a_changed_freed_allocation_is_stale_on_fake() raises:
    """A placement whose freed allocation another writer changed after the
    placement read it is stale: the job stays queued and the other row stands.
    On the in-memory fake without a flaw. Catches a placement that overwrites
    the other writer's allocation row or changes the job."""
    a_placement_over_a_changed_freed_allocation_is_stale(FakeBackend(Flaw.NONE))


def test_a_placement_over_a_changed_freed_allocation_is_stale_on_sqlite() raises:
    """A placement whose freed allocation another writer changed after the
    placement read it is stale: the job stays queued and the other row stands.
    On the SQLite back end. Catches a placement that overwrites the other
    writer's allocation row or changes the job."""
    a_placement_over_a_changed_freed_allocation_is_stale(SqliteBackend())


def main() raises:
    """Runs every test of the file."""
    test_requeue_loses_to_a_change_of_either_row_on_fake()
    test_requeue_loses_to_a_change_of_either_row_on_sqlite()
    test_a_move_that_loses_its_job_version_is_stale_on_fake()
    test_a_move_that_loses_its_job_version_is_stale_on_sqlite()
    test_a_cancel_that_loses_to_a_placement_is_stale_on_fake()
    test_a_cancel_that_loses_to_a_placement_is_stale_on_sqlite()
    test_a_release_that_loses_to_a_free_is_stale_on_fake()
    test_a_release_that_loses_to_a_free_is_stale_on_sqlite()
    test_concurrent_frees_keep_the_first_committed_reason_on_fake()
    test_concurrent_frees_keep_the_first_committed_reason_on_sqlite()
    test_a_placement_over_a_changed_freed_allocation_is_stale_on_fake()
    test_a_placement_over_a_changed_freed_allocation_is_stale_on_sqlite()
    print("test_races: PASS")
