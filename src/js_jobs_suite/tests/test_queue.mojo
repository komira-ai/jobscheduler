# =============================================================================
# test_queue.mojo: the checks of what the placement engine reads each pass and the free that writes its history row, on the fake and on SQLite.
#
# Runs every check of crates/js-jobs/src/suite/queue.rs (ported in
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
from js_jobs_suite.queue import (
    a_free_with_rows_beside_it_is_one_commit,
    live_allocations_lists_every_booked_or_releasing_allocation,
    queued_lists_the_queue_in_order,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_queued_lists_the_queue_in_order_on_fake() raises:
    """The queue is every queued job, the higher priority first, then the earlier
    submit, then the lower id; a placed job is not in it; a row a later build
    wrote is left out, a row that does not parse is an error, and so is a
    failed read. On the in-memory fake without a flaw. Catches a queue in the
    wrong order, one that lists a placed job or a later build's row, and one
    that takes a corrupt row or a failed read as an empty queue."""
    queued_lists_the_queue_in_order(FakeBackend(Flaw.NONE))


def test_queued_lists_the_queue_in_order_on_sqlite() raises:
    """The queue is every queued job, the higher priority first, then the earlier
    submit, then the lower id; a placed job is not in it; a row a later build
    wrote is left out, a row that does not parse is an error, and so is a
    failed read. On the SQLite back end. Catches a queue in the wrong order,
    one that lists a placed job or a later build's row, and one that takes a
    corrupt row or a failed read as an empty queue."""
    queued_lists_the_queue_in_order(SqliteBackend())


def test_live_allocations_lists_every_booked_or_releasing_allocation_on_fake() raises:
    """The live allocations are every booked and releasing allocation of every
    host, in job id order; a freed one is left out; a row that does not parse
    is an error, and so is a failed read. On the in-memory fake without a
    flaw. Catches a listing that drops a host or a step, includes a freed
    allocation, or takes a corrupt row or a failed read as no allocation."""
    live_allocations_lists_every_booked_or_releasing_allocation(FakeBackend(Flaw.NONE))


def test_live_allocations_lists_every_booked_or_releasing_allocation_on_sqlite() raises:
    """The live allocations are every booked and releasing allocation of every
    host, in job id order; a freed one is left out; a row that does not parse
    is an error, and so is a failed read. On the SQLite back end. Catches a
    listing that drops a host or a step, includes a freed allocation, or takes
    a corrupt row or a failed read as no allocation."""
    live_allocations_lists_every_booked_or_releasing_allocation(SqliteBackend())


def test_a_free_with_rows_beside_it_is_one_commit_on_fake() raises:
    """The rows given beside a free are written in the commit that frees, for
    free_with and end_and_free_with alike: a failed commit writes neither the
    free nor the rows, an allocation already freed writes nothing and is not
    asked for rows again. On the in-memory fake without a flaw. Catches a free
    whose rows land in another commit, a failed commit that writes the free or
    its rows, and a second free that writes or asks for rows again."""
    a_free_with_rows_beside_it_is_one_commit(FakeBackend(Flaw.NONE))


def test_a_free_with_rows_beside_it_is_one_commit_on_sqlite() raises:
    """The rows given beside a free are written in the commit that frees, for
    free_with and end_and_free_with alike: a failed commit writes neither the
    free nor the rows, an allocation already freed writes nothing and is not
    asked for rows again. On the SQLite back end. Catches a free whose rows
    land in another commit, a failed commit that writes the free or its rows,
    and a second free that writes or asks for rows again."""
    a_free_with_rows_beside_it_is_one_commit(SqliteBackend())


def main() raises:
    """Runs every test of the file."""
    test_queued_lists_the_queue_in_order_on_fake()
    test_queued_lists_the_queue_in_order_on_sqlite()
    test_live_allocations_lists_every_booked_or_releasing_allocation_on_fake()
    test_live_allocations_lists_every_booked_or_releasing_allocation_on_sqlite()
    test_a_free_with_rows_beside_it_is_one_commit_on_fake()
    test_a_free_with_rows_beside_it_is_one_commit_on_sqlite()
    print("test_queue: PASS")
