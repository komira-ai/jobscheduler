# =============================================================================
# test_prepare.mojo: the checks of the failed and restarted prepare of a placed whole-host job, on the fake and on SQLite.
#
# Runs every check of crates/js-jobs/src/suite/prepare.rs (ported in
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
from js_jobs_suite.prepare_a import (
    a_failed_prepare_refuses_what_the_requeue_refuses,
    a_failed_prepare_requeues_the_job_with_its_count_and_bars,
    the_last_failed_prepare_ends_the_job_failed_to_start,
)
from js_jobs_suite.prepare_b import (
    a_failed_prepare_drops_its_mark_or_writes_nothing,
    a_failed_prepare_loses_to_a_change_of_either_row,
    a_restarted_prepare_loses_to_a_change_of_either_row,
    a_restarted_prepare_moves_only_the_deadline,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_failed_prepare_requeues_the_job_with_its_count_and_bars_on_fake() raises:
    """A failed prepare that is not terminal puts the job back to queued with the
    given count and bars, no host and no placement time, keeping its place in
    the queue; frees the allocation with FailedPrepare and writes the rows
    given beside it; and drops a mark the job still had; all in one commit. On
    the in-memory fake without a flaw. Catches a requeue that loses the count
    or the bars, keeps the host or the placement time, loses the job's place
    in the queue, writes the free and the rows in separate commits, or leaves
    the mark behind."""
    a_failed_prepare_requeues_the_job_with_its_count_and_bars(FakeBackend(Flaw.NONE))


def test_a_failed_prepare_requeues_the_job_with_its_count_and_bars_on_sqlite() raises:
    """A failed prepare that is not terminal puts the job back to queued with the
    given count and bars, no host and no placement time, keeping its place in
    the queue; frees the allocation with FailedPrepare and writes the rows
    given beside it; and drops a mark the job still had; all in one commit. On
    the SQLite back end. Catches a requeue that loses the count or the bars,
    keeps the host or the placement time, loses the job's place in the queue,
    writes the free and the rows in separate commits, or leaves the mark
    behind."""
    a_failed_prepare_requeues_the_job_with_its_count_and_bars(SqliteBackend())


def test_the_last_failed_prepare_ends_the_job_failed_to_start_on_fake() raises:
    """A terminal failed prepare ends the job failed to start with
    ExclusiveNotReady as an end writes it, with the count and bars given, and
    frees the allocation with FailedPrepare in one commit; the job leaves the
    queue and the indexes agree with a scan. On the in-memory fake without a
    flaw. Catches a terminal prepare that requeues the job, ends it without
    its attempt, retention end or digest, or leaves the queued entry in the
    indexes."""
    the_last_failed_prepare_ends_the_job_failed_to_start(FakeBackend(Flaw.NONE))


def test_the_last_failed_prepare_ends_the_job_failed_to_start_on_sqlite() raises:
    """A terminal failed prepare ends the job failed to start with
    ExclusiveNotReady as an end writes it, with the count and bars given, and
    frees the allocation with FailedPrepare in one commit; the job leaves the
    queue and the indexes agree with a scan. On the SQLite back end. Catches a
    terminal prepare that requeues the job, ends it without its attempt,
    retention end or digest, or leaves the queued entry in the indexes."""
    the_last_failed_prepare_ends_the_job_failed_to_start(SqliteBackend())


def test_a_failed_prepare_refuses_what_the_requeue_refuses_on_fake() raises:
    """A failed prepare is refused, writing nothing and asking for no rows, for a
    job that is not placed, that does not need the whole host, whose cancel
    was asked for, whose allocation is releasing, freed or missing, and that
    does not exist; a job that fails its prepare asks for its rows once. On
    the in-memory fake without a flaw. Catches a failed prepare that accepts a
    job the requeue refuses, writes before it refuses, or asks for rows more
    or less than once."""
    a_failed_prepare_refuses_what_the_requeue_refuses(FakeBackend(Flaw.NONE))


def test_a_failed_prepare_refuses_what_the_requeue_refuses_on_sqlite() raises:
    """A failed prepare is refused, writing nothing and asking for no rows, for a
    job that is not placed, that does not need the whole host, whose cancel
    was asked for, whose allocation is releasing, freed or missing, and that
    does not exist; a job that fails its prepare asks for its rows once. On
    the SQLite back end. Catches a failed prepare that accepts a job the
    requeue refuses, writes before it refuses, or asks for rows more or less
    than once."""
    a_failed_prepare_refuses_what_the_requeue_refuses(SqliteBackend())


def test_a_failed_prepare_loses_to_a_change_of_either_row_on_fake() raises:
    """A failed prepare whose commit fails writes nothing; one whose job or
    allocation another writer changed is stale and writes neither row. On the
    in-memory fake without a flaw. Catches a store that applies the job's put
    and then fails the allocation's precondition, leaving the job queued with
    its allocation still booked."""
    a_failed_prepare_loses_to_a_change_of_either_row(FakeBackend(Flaw.NONE))


def test_a_failed_prepare_loses_to_a_change_of_either_row_on_sqlite() raises:
    """A failed prepare whose commit fails writes nothing; one whose job or
    allocation another writer changed is stale and writes neither row. On the
    SQLite back end. Catches a store that applies the job's put and then fails
    the allocation's precondition, leaving the job queued with its allocation
    still booked."""
    a_failed_prepare_loses_to_a_change_of_either_row(SqliteBackend())


def test_a_failed_prepare_drops_its_mark_or_writes_nothing_on_fake() raises:
    """A failed prepare drops a mark the job still had, and is stale, writing
    nothing, when that mark changed or a mark was written for a job that had
    none. On the in-memory fake without a flaw. Catches a store that applies
    the job's and allocation's puts and then fails the mark's precondition,
    leaving the job queued with its mark."""
    a_failed_prepare_drops_its_mark_or_writes_nothing(FakeBackend(Flaw.NONE))


def test_a_failed_prepare_drops_its_mark_or_writes_nothing_on_sqlite() raises:
    """A failed prepare drops a mark the job still had, and is stale, writing
    nothing, when that mark changed or a mark was written for a job that had
    none. On the SQLite back end. Catches a store that applies the job's and
    allocation's puts and then fails the mark's precondition, leaving the job
    queued with its mark."""
    a_failed_prepare_drops_its_mark_or_writes_nothing(SqliteBackend())


def test_a_restarted_prepare_moves_only_the_deadline_on_fake() raises:
    """A restarted prepare of a placed whole-host job moves only the allocation's
    deadline, in one commit, and again on a second restart; it is refused for
    a job that is not placed, that does not need the whole host, whose
    allocation is releasing, freed or missing, and for a job that does not
    exist; a failed commit writes nothing. On the in-memory fake without a
    flaw. Catches a restart that rewrites the job row, changes more than the
    deadline, takes more than one commit, or accepts a job or allocation it
    should refuse."""
    a_restarted_prepare_moves_only_the_deadline(FakeBackend(Flaw.NONE))


def test_a_restarted_prepare_moves_only_the_deadline_on_sqlite() raises:
    """A restarted prepare of a placed whole-host job moves only the allocation's
    deadline, in one commit, and again on a second restart; it is refused for
    a job that is not placed, that does not need the whole host, whose
    allocation is releasing, freed or missing, and for a job that does not
    exist; a failed commit writes nothing. On the SQLite back end. Catches a
    restart that rewrites the job row, changes more than the deadline, takes
    more than one commit, or accepts a job or allocation it should refuse."""
    a_restarted_prepare_moves_only_the_deadline(SqliteBackend())


def test_a_restarted_prepare_loses_to_a_change_of_either_row_on_fake() raises:
    """A restart whose job or allocation another writer changed is stale, and the
    deadline stays what it was. On the in-memory fake without a flaw. Catches
    a store that applies the allocation's put and then fails the job's
    precondition, moving the deadline of a job that changed."""
    a_restarted_prepare_loses_to_a_change_of_either_row(FakeBackend(Flaw.NONE))


def test_a_restarted_prepare_loses_to_a_change_of_either_row_on_sqlite() raises:
    """A restart whose job or allocation another writer changed is stale, and the
    deadline stays what it was. On the SQLite back end. Catches a store that
    applies the allocation's put and then fails the job's precondition, moving
    the deadline of a job that changed."""
    a_restarted_prepare_loses_to_a_change_of_either_row(SqliteBackend())


def main() raises:
    """Runs every test of the file."""
    test_a_failed_prepare_requeues_the_job_with_its_count_and_bars_on_fake()
    test_a_failed_prepare_requeues_the_job_with_its_count_and_bars_on_sqlite()
    test_the_last_failed_prepare_ends_the_job_failed_to_start_on_fake()
    test_the_last_failed_prepare_ends_the_job_failed_to_start_on_sqlite()
    test_a_failed_prepare_refuses_what_the_requeue_refuses_on_fake()
    test_a_failed_prepare_refuses_what_the_requeue_refuses_on_sqlite()
    test_a_failed_prepare_loses_to_a_change_of_either_row_on_fake()
    test_a_failed_prepare_loses_to_a_change_of_either_row_on_sqlite()
    test_a_failed_prepare_drops_its_mark_or_writes_nothing_on_fake()
    test_a_failed_prepare_drops_its_mark_or_writes_nothing_on_sqlite()
    test_a_restarted_prepare_moves_only_the_deadline_on_fake()
    test_a_restarted_prepare_moves_only_the_deadline_on_sqlite()
    test_a_restarted_prepare_loses_to_a_change_of_either_row_on_fake()
    test_a_restarted_prepare_loses_to_a_change_of_either_row_on_sqlite()
    print("test_prepare: PASS")
