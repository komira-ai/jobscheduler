# =============================================================================
# test_placement.mojo: the checks of the job store suite's placement module, each on the
# in-memory store and on the SQLite store.
#
# The ported runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs, which run every check of
# crates/js-jobs/src/suite/placement.rs through `job_store_tests!`, as one test per check and
# back end so that a failure names its check and its store.
#
# Differences from the Rust tests: Rust's macro runs every check of every suite
# file on each store in one test binary; here the checks of this module have a
# file of their own. The SQLite store gets a directory of its own for every check
# (src/js_jobs_suite/js_jobs_suite/sqlite_backend.mojo). A failing check raises
# an `Error` whose text starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.placement_a import (
    placement_and_allocation_commit_together,
    a_failed_commit_changes_nothing,
    place_on_a_job_that_changed_is_stale,
    place_refuses_a_job_that_is_not_queued_or_still_booked,
)
from js_jobs_suite.placement_b import (
    a_requeued_job_gets_a_new_allocation,
    a_repeated_allocation_id_is_drawn_again,
    booked_on_sums_the_live_allocations_of_a_host,
    placement_books_the_jobs_host_ports,
)


def test_placement_and_allocation_commit_together_on_fake() raises:
    """On the in-memory store, the job becomes placed and its allocation is
    written in one commit: when the commit fails, or when the allocation
    row's precondition fails after the job's row in the same transaction,
    neither row is written. Catches a placement that writes the job without
    its allocation, or the allocation without the job, when one of the two
    writes is refused."""
    placement_and_allocation_commit_together(FakeBackend(Flaw.NONE))


def test_placement_and_allocation_commit_together_on_sqlite() raises:
    """On the SQLite store, the job becomes placed and its allocation is
    written in one commit: when the commit fails, or when the allocation
    row's precondition fails after the job's row in the same transaction,
    neither row is written. Catches a placement that writes the job without
    its allocation, or the allocation without the job, when one of the two
    writes is refused."""
    placement_and_allocation_commit_together(SqliteBackend())


def test_a_failed_commit_changes_nothing_on_fake() raises:
    """On the in-memory store, every operation that writes, with its commit
    failing, answers the store's error and leaves every row and the commit
    counters as before, and the first open of an empty store with its commit
    failing leaves no schema row. Catches an operation that writes before
    its commit is accepted, counts a commit that failed, or answers a
    failure as done."""
    a_failed_commit_changes_nothing(FakeBackend(Flaw.NONE))


def test_a_failed_commit_changes_nothing_on_sqlite() raises:
    """On the SQLite store, every operation that writes, with its commit
    failing, answers the store's error and leaves every row and the commit
    counters as before, and the first open of an empty store with its commit
    failing leaves no schema row. Catches an operation that writes before
    its commit is accepted, counts a commit that failed, or answers a
    failure as done."""
    a_failed_commit_changes_nothing(SqliteBackend())


def test_place_on_a_job_that_changed_is_stale_on_fake() raises:
    """On the in-memory store, a second writer that cancels the job between the
    placement's read and its commit makes the placement stale, writes no
    allocation and leaves the cancel standing. Catches a placement that
    overwrites a cancel that landed after it read the job, and one that
    leaves an allocation for a job it did not place."""
    place_on_a_job_that_changed_is_stale(FakeBackend(Flaw.NONE))


def test_place_on_a_job_that_changed_is_stale_on_sqlite() raises:
    """On the SQLite store, a second writer that cancels the job between the
    placement's read and its commit makes the placement stale, writes no
    allocation and leaves the cancel standing. Catches a placement that
    overwrites a cancel that landed after it read the job, and one that
    leaves an allocation for a job it did not place."""
    place_on_a_job_that_changed_is_stale(SqliteBackend())


def test_place_refuses_a_job_that_is_not_queued_or_still_booked_on_fake() raises:
    """On the in-memory store, placement refuses a job that is not queued, one
    whose allocation row still books or releases, and one that does not
    exist, writing nothing. Catches a placed job placed again, a second
    booking over a booked or releasing allocation, and a missing job placed."""
    place_refuses_a_job_that_is_not_queued_or_still_booked(FakeBackend(Flaw.NONE))


def test_place_refuses_a_job_that_is_not_queued_or_still_booked_on_sqlite() raises:
    """On the SQLite store, placement refuses a job that is not queued, one
    whose allocation row still books or releases, and one that does not
    exist, writing nothing. Catches a placed job placed again, a second
    booking over a booked or releasing allocation, and a missing job placed."""
    place_refuses_a_job_that_is_not_queued_or_still_booked(SqliteBackend())


def test_a_requeued_job_gets_a_new_allocation_on_fake() raises:
    """On the in-memory store, a failed whole-host prepare frees the allocation
    with FailedPrepare and requeues the job, its next placement writes a new
    booked allocation with a new id, and a job that is not whole-host, is
    cancelling, is not placed, or whose allocation ended or began to release
    is not requeued. Catches a requeue that leaves the first allocation
    booking its host, a second placement that reuses the first allocation's
    id, and a requeue that overwrites how an allocation ended."""
    a_requeued_job_gets_a_new_allocation(FakeBackend(Flaw.NONE))


def test_a_requeued_job_gets_a_new_allocation_on_sqlite() raises:
    """On the SQLite store, a failed whole-host prepare frees the allocation
    with FailedPrepare and requeues the job, its next placement writes a new
    booked allocation with a new id, and a job that is not whole-host, is
    cancelling, is not placed, or whose allocation ended or began to release
    is not requeued. Catches a requeue that leaves the first allocation
    booking its host, a second placement that reuses the first allocation's
    id, and a requeue that overwrites how an allocation ended."""
    a_requeued_job_gets_a_new_allocation(SqliteBackend())


def test_a_repeated_allocation_id_is_drawn_again_on_fake() raises:
    """On the in-memory store, a source that repeats the freed allocation's id
    is drawn again so a placement after a requeue never reuses it, and a
    source that only repeats it is given up on writing nothing. Catches a
    placement that takes the earlier allocation id again, and a source that
    is drawn without end or whose give-up writes."""
    a_repeated_allocation_id_is_drawn_again(FakeBackend(Flaw.NONE))


def test_a_repeated_allocation_id_is_drawn_again_on_sqlite() raises:
    """On the SQLite store, a source that repeats the freed allocation's id is
    drawn again so a placement after a requeue never reuses it, and a source
    that only repeats it is given up on writing nothing. Catches a placement
    that takes the earlier allocation id again, and a source that is drawn
    without end or whose give-up writes."""
    a_repeated_allocation_id_is_drawn_again(SqliteBackend())


def test_booked_on_sums_the_live_allocations_of_a_host_on_fake() raises:
    """On the in-memory store, a host's live allocations are summed with shares
    and the whole host, releasing ones counted, freed ones and other hosts'
    left out, and a sum that overflows or a row this build cannot read is an
    error. Catches a sum that leaves out a releasing allocation, counts a
    freed one or another host's, wraps on overflow, or skips a row it cannot
    read."""
    booked_on_sums_the_live_allocations_of_a_host(FakeBackend(Flaw.NONE))


def test_booked_on_sums_the_live_allocations_of_a_host_on_sqlite() raises:
    """On the SQLite store, a host's live allocations are summed with shares
    and the whole host, releasing ones counted, freed ones and other hosts'
    left out, and a sum that overflows or a row this build cannot read is an
    error. Catches a sum that leaves out a releasing allocation, counts a
    freed one or another host's, wraps on overflow, or skips a row it cannot
    read."""
    booked_on_sums_the_live_allocations_of_a_host(SqliteBackend())


def test_placement_books_the_jobs_host_ports_on_fake() raises:
    """On the in-memory store, placement books the host ports the job declares,
    sorted and each once, on the allocation it returns and the one the store
    reads back, a job that declares none books none, and a freed allocation
    is no longer live. Catches ports left off the allocation, kept in
    declaration order or with a repeat, or still live after the free."""
    placement_books_the_jobs_host_ports(FakeBackend(Flaw.NONE))


def test_placement_books_the_jobs_host_ports_on_sqlite() raises:
    """On the SQLite store, placement books the host ports the job declares,
    sorted and each once, on the allocation it returns and the one the store
    reads back, a job that declares none books none, and a freed allocation
    is no longer live. Catches ports left off the allocation, kept in
    declaration order or with a repeat, or still live after the free."""
    placement_books_the_jobs_host_ports(SqliteBackend())


def main() raises:
    test_placement_and_allocation_commit_together_on_fake()
    test_placement_and_allocation_commit_together_on_sqlite()
    test_a_failed_commit_changes_nothing_on_fake()
    test_a_failed_commit_changes_nothing_on_sqlite()
    test_place_on_a_job_that_changed_is_stale_on_fake()
    test_place_on_a_job_that_changed_is_stale_on_sqlite()
    test_place_refuses_a_job_that_is_not_queued_or_still_booked_on_fake()
    test_place_refuses_a_job_that_is_not_queued_or_still_booked_on_sqlite()
    test_a_requeued_job_gets_a_new_allocation_on_fake()
    test_a_requeued_job_gets_a_new_allocation_on_sqlite()
    test_a_repeated_allocation_id_is_drawn_again_on_fake()
    test_a_repeated_allocation_id_is_drawn_again_on_sqlite()
    test_booked_on_sums_the_live_allocations_of_a_host_on_fake()
    test_booked_on_sums_the_live_allocations_of_a_host_on_sqlite()
    test_placement_books_the_jobs_host_ports_on_fake()
    test_placement_books_the_jobs_host_ports_on_sqlite()
    print("test_placement: PASS")
