# =============================================================================
# test_held.mojo: every check of held_a.mojo and held_b.mojo, the port of the suite
# module crates/js-jobs/src/suite/held.rs, on the correct in-memory fake and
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
from js_jobs_suite.held_a import (
    a_held_refusal_refuses_what_it_cannot_requeue,
    a_held_refusal_requeues_the_job_without_counting_a_failure,
)
from js_jobs_suite.held_b import (
    a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list,
    a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list,
    a_held_refusal_loses_to_a_change_of_either_row,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_held_refusal_requeues_the_job_without_counting_a_failure_on_fake() raises:
    """a_held_refusal_requeues_the_job_without_counting_a_failure passes
    on the correct in-memory fake: a refused start of a placed, starting
    or whole-host job goes back to queued in one commit with its
    allocation freed, its start gone and no failed prepare counted.
    Catches a refusal counted as a failed prepare, one that loses the
    job's place in the queue, and one that leaves the start or the
    booking behind."""
    a_held_refusal_requeues_the_job_without_counting_a_failure(FakeBackend(Flaw.NONE))


def test_a_held_refusal_requeues_the_job_without_counting_a_failure_on_sqlite() raises:
    """a_held_refusal_requeues_the_job_without_counting_a_failure passes
    on the SQLite store: a refused start of a placed, starting or whole-
    host job goes back to queued in one commit with its allocation
    freed, its start gone and no failed prepare counted. Catches a
    refusal counted as a failed prepare, one that loses the job's place
    in the queue, and one that leaves the start or the booking behind."""
    a_held_refusal_requeues_the_job_without_counting_a_failure(SqliteBackend())


def test_a_held_refusal_refuses_what_it_cannot_requeue_on_fake() raises:
    """a_held_refusal_refuses_what_it_cannot_requeue passes on the
    correct in-memory fake: a requeue is refused, writing nothing and
    asking for no rows, for every job or allocation that cannot be
    requeued. Catches a requeue of a job or allocation that is not there
    to requeue, and one that writes or asks for rows before it refuses."""
    a_held_refusal_refuses_what_it_cannot_requeue(FakeBackend(Flaw.NONE))


def test_a_held_refusal_refuses_what_it_cannot_requeue_on_sqlite() raises:
    """a_held_refusal_refuses_what_it_cannot_requeue passes on the
    SQLite store: a requeue is refused, writing nothing and asking for
    no rows, for every job or allocation that cannot be requeued.
    Catches a requeue of a job or allocation that is not there to
    requeue, and one that writes or asks for rows before it refuses."""
    a_held_refusal_refuses_what_it_cannot_requeue(SqliteBackend())


def test_a_held_refusal_loses_to_a_change_of_either_row_on_fake() raises:
    """a_held_refusal_loses_to_a_change_of_either_row passes on the
    correct in-memory fake: a requeue whose commit fails writes nothing
    and one whose job or allocation another writer changed is stale.
    Catches a requeue that writes after its commit failed, and one that
    writes over a row another writer changed."""
    a_held_refusal_loses_to_a_change_of_either_row(FakeBackend(Flaw.NONE))


def test_a_held_refusal_loses_to_a_change_of_either_row_on_sqlite() raises:
    """a_held_refusal_loses_to_a_change_of_either_row passes on the
    SQLite store: a requeue whose commit fails writes nothing and one
    whose job or allocation another writer changed is stale. Catches a
    requeue that writes after its commit failed, and one that writes
    over a row another writer changed."""
    a_held_refusal_loses_to_a_change_of_either_row(SqliteBackend())


def test_a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list_on_fake() raises:
    """a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own
    _list passes on the correct in-memory fake: a capacity, held and
    input refusal each append the host to the job's list of its own and
    leave the others as they were. Catches the host written to the wrong
    list, and one list overwriting another."""
    a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list(FakeBackend(Flaw.NONE))


def test_a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list_on_sqlite() raises:
    """a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own
    _list passes on the SQLite store: a capacity, held and input refusal
    each append the host to the job's list of its own and leave the
    others as they were. Catches the host written to the wrong list, and
    one list overwriting another."""
    a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list(SqliteBackend())


def test_a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list_on_fake() raises:
    """a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_n
    o_list passes on the correct in-memory fake: a bundle-pending
    refusal requeues the job and appends the host to no list. Catches a
    bundle-pending refusal counted as a held or a capacity one, and one
    that clears the lists."""
    a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list(FakeBackend(Flaw.NONE))


def test_a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list_on_sqlite() raises:
    """a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_n
    o_list passes on the SQLite store: a bundle-pending refusal requeues
    the job and appends the host to no list. Catches a bundle-pending
    refusal counted as a held or a capacity one, and one that clears the
    lists."""
    a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list(SqliteBackend())


def main() raises:
    test_a_held_refusal_requeues_the_job_without_counting_a_failure_on_fake()
    test_a_held_refusal_requeues_the_job_without_counting_a_failure_on_sqlite()
    test_a_held_refusal_refuses_what_it_cannot_requeue_on_fake()
    test_a_held_refusal_refuses_what_it_cannot_requeue_on_sqlite()
    test_a_held_refusal_loses_to_a_change_of_either_row_on_fake()
    test_a_held_refusal_loses_to_a_change_of_either_row_on_sqlite()
    test_a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list_on_fake()
    test_a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list_on_sqlite()
    test_a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list_on_fake()
    test_a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list_on_sqlite()
    print("test_held: PASS")
