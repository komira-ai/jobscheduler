# =============================================================================
# test_live_list.mojo: the checks of the live_list module of the job store suite, run on the
# in-memory fake and on the SQLite back end.
#
# The port of crates/js-jobs/src/suite/live_list.rs as crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run it (one test of each per check).
#
# Differences from the Rust tests: a check that fails raises an Error whose text
# starts with the check's name, which the runner shows; the Rust runners call every
# check from one test per back end, these have one test per check and back end.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.live_list import (
    list_live_jobs_judges_the_row_not_the_entry,
    list_live_jobs_pages_as_the_table_filtered_to_live_jobs,
    list_live_jobs_reads_no_ended_row,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_list_live_jobs_pages_as_the_table_filtered_to_live_jobs_on_fake() raises:
    """On the in-memory fake: the live list pages as a walk of the whole table
    filtered to the jobs that have not ended does, at every page size, from
    every kind of token, and under a filter that rules out every job.
    Catches a job lost or listed twice where the two index spaces meet, an
    ended job listed, a token that skips or repeats an entry, a next page
    after the last entry, a token read in the wrong space, and a filter that
    drops a row it cannot read without a word.
    """
    list_live_jobs_pages_as_the_table_filtered_to_live_jobs(FakeBackend(Flaw.NONE))


def test_list_live_jobs_pages_as_the_table_filtered_to_live_jobs_on_sqlite() raises:
    """On the SQLite back end: the live list pages as a walk of the whole table
    filtered to the jobs that have not ended does, at every page size, from
    every kind of token, and under a filter that rules out every job.
    Catches a job lost or listed twice where the two index spaces meet, an
    ended job listed, a token that skips or repeats an entry, a next page
    after the last entry, a token read in the wrong space, and a filter that
    drops a row it cannot read without a word.
    """
    list_live_jobs_pages_as_the_table_filtered_to_live_jobs(SqliteBackend())


def test_list_live_jobs_reads_no_ended_row_on_fake() raises:
    """On the in-memory fake: a page of the live list reads the active space,
    the space of rows this build cannot read, and the live rows by key, and
    nothing of the 120 ended jobs. Catches a live list that scans the table,
    whose cost would grow with the ended jobs kept.
    """
    list_live_jobs_reads_no_ended_row(FakeBackend(Flaw.NONE))


def test_list_live_jobs_reads_no_ended_row_on_sqlite() raises:
    """On the SQLite back end: a page of the live list reads the active space,
    the space of rows this build cannot read, and the live rows by key, and
    nothing of the 120 ended jobs. Catches a live list that scans the table,
    whose cost would grow with the ended jobs kept.
    """
    list_live_jobs_reads_no_ended_row(SqliteBackend())


def test_list_live_jobs_judges_the_row_not_the_entry_on_fake() raises:
    """On the in-memory fake: the live list follows an entry to its row and
    judges the row: a deleted row is passed over, an ended one is left out,
    and a row that does not parse fails the read as corrupt, naming its key.
    Catches a list that trusts the entry, listing a job gone or ended, or
    that reads a broken row as no job.
    """
    list_live_jobs_judges_the_row_not_the_entry(FakeBackend(Flaw.NONE))


def test_list_live_jobs_judges_the_row_not_the_entry_on_sqlite() raises:
    """On the SQLite back end: the live list follows an entry to its row and
    judges the row: a deleted row is passed over, an ended one is left out,
    and a row that does not parse fails the read as corrupt, naming its key.
    Catches a list that trusts the entry, listing a job gone or ended, or
    that reads a broken row as no job.
    """
    list_live_jobs_judges_the_row_not_the_entry(SqliteBackend())


def main() raises:
    test_list_live_jobs_pages_as_the_table_filtered_to_live_jobs_on_fake()
    test_list_live_jobs_pages_as_the_table_filtered_to_live_jobs_on_sqlite()
    test_list_live_jobs_reads_no_ended_row_on_fake()
    test_list_live_jobs_reads_no_ended_row_on_sqlite()
    test_list_live_jobs_judges_the_row_not_the_entry_on_fake()
    test_list_live_jobs_judges_the_row_not_the_entry_on_sqlite()
    print("test_live_list: PASS")
