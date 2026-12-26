# =============================================================================
# test_hosts.mojo: the checks of what one host holds and the end and free of a job in one commit,
# on the in-memory fake and on SQLite.
#
# The runner of the checks of crates/js-jobs/src/suite/hosts.rs: crates/js-jobs/tests/fake_jobs.rs
# and tests/sqlite_jobs.rs run them through the macro `job_store_tests!`; here each check is one test on
# each back end, so a failure names its check and its back end.
#
# Differences from the Rust tests: a check that fails raises an Error whose text starts with its name,
# which the test lets out; the SQLite back end gives each store a directory of its own.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.hosts import (
    end_and_free_is_one_commit,
    live_on_lists_the_live_allocations_of_one_host,
    rows_of_jobs_reads_each_job_as_its_gets_do,
)


def test_live_on_lists_the_live_allocations_of_one_host_on_fake() raises:
    """On the in-memory fake: a host's live allocations are its booked and releasing ones, in job
    id order, each with its job; a freed allocation and another host's are left out, a releasing
    allocation whose job row was deleted is listed with no job, a job row of a later build is
    that row's error, and a failed read of the jobs is the call's error. Catches a freed or
    foreign allocation listed, a list out of job id order, a deleted job row taken as an error,
    a later build's row taken as a deleted job, and a failed read of the jobs swallowed.
    """
    live_on_lists_the_live_allocations_of_one_host(FakeBackend(Flaw.NONE))


def test_live_on_lists_the_live_allocations_of_one_host_on_sqlite() raises:
    """On the SQLite store: a host's live allocations are its booked and releasing ones, in job id
    order, each with its job; a freed allocation and another host's are left out, a releasing
    allocation whose job row was deleted is listed with no job, a job row of a later build is
    that row's error, and a failed read of the jobs is the call's error. Catches a freed or
    foreign allocation listed, a list out of job id order, a deleted job row taken as an error,
    a later build's row taken as a deleted job, and a failed read of the jobs swallowed.
    """
    live_on_lists_the_live_allocations_of_one_host(SqliteBackend())


def test_rows_of_jobs_reads_each_job_as_its_gets_do_on_fake() raises:
    """On the in-memory fake: the rows of many jobs read at once are what a get of each job's
    allocation and then its record gives, in the order asked for; a row this build cannot read
    is the error of its job alone, its allocation's before its record's; nothing asked is
    nothing read; a failed read of the allocations or of the jobs is the call's error. Catches a
    batched read that differs from the single gets, an unreadable row that fails the whole call
    or hides the next job's rows, the record's error shown before the allocation's, and a failed
    read answered as rows.
    """
    rows_of_jobs_reads_each_job_as_its_gets_do(FakeBackend(Flaw.NONE))


def test_rows_of_jobs_reads_each_job_as_its_gets_do_on_sqlite() raises:
    """On the SQLite store: the rows of many jobs read at once are what a get of each job's
    allocation and then its record gives, in the order asked for; a row this build cannot read
    is the error of its job alone, its allocation's before its record's; nothing asked is
    nothing read; a failed read of the allocations or of the jobs is the call's error. Catches a
    batched read that differs from the single gets, an unreadable row that fails the whole call
    or hides the next job's rows, the record's error shown before the allocation's, and a failed
    read answered as rows.
    """
    rows_of_jobs_reads_each_job_as_its_gets_do(SqliteBackend())


def test_end_and_free_is_one_commit_on_fake() raises:
    """On the in-memory fake: a job's end and its allocation's free are one commit, and a failed or
    raced commit writes neither; a job already ended keeps its first end and only its allocation
    is freed; a second call writes nothing; an end the job's state cannot take is refused
    unwritten. Catches an end and a free in two commits (a crash between leaves a job ended on a
    booked allocation), a second call that ends again, an ended job's first end replaced, a
    failed or raced commit that wrote one of the two rows, and an end the state cannot take that
    is written anyway.
    """
    end_and_free_is_one_commit(FakeBackend(Flaw.NONE))


def test_end_and_free_is_one_commit_on_sqlite() raises:
    """On the SQLite store: a job's end and its allocation's free are one commit, and a failed or
    raced commit writes neither; a job already ended keeps its first end and only its allocation
    is freed; a second call writes nothing; an end the job's state cannot take is refused
    unwritten. Catches an end and a free in two commits (a crash between leaves a job ended on a
    booked allocation), a second call that ends again, an ended job's first end replaced, a
    failed or raced commit that wrote one of the two rows, and an end the state cannot take that
    is written anyway.
    """
    end_and_free_is_one_commit(SqliteBackend())


def main() raises:
    test_live_on_lists_the_live_allocations_of_one_host_on_fake()
    test_live_on_lists_the_live_allocations_of_one_host_on_sqlite()
    test_rows_of_jobs_reads_each_job_as_its_gets_do_on_fake()
    test_rows_of_jobs_reads_each_job_as_its_gets_do_on_sqlite()
    test_end_and_free_is_one_commit_on_fake()
    test_end_and_free_is_one_commit_on_sqlite()
    print("test_hosts: PASS")
