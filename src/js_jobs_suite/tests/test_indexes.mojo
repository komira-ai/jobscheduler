# =============================================================================
# test_indexes.mojo: the checks of the indexes module of the job store suite, run on the
# in-memory fake and on the SQLite back end.
#
# The port of crates/js-jobs/src/suite/indexes.rs as crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run it (one test of each per check).
#
# Differences from the Rust tests: a check that fails raises an Error whose text
# starts with the check's name, which the runner shows; the Rust runners call every
# check from one test per back end, these have one test per check and back end.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.indexes_a import (
    every_write_keeps_the_indexes_equal_to_a_scan,
    the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing,
)
from js_jobs_suite.indexes_b import (
    a_backfill_that_loses_a_row_reads_it_again_and_indexes_it,
    a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries,
    an_ended_row_without_a_retention_end_is_due_and_kept,
    an_indexed_read_judges_the_row_not_the_entry,
    an_indexed_read_reads_every_page_of_entries,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_every_write_keeps_the_indexes_equal_to_a_scan_on_fake() raises:
    """On the in-memory fake: a seeded walk of 400 writes of every kind over a
    few jobs and hosts leaves the index spaces equal to what a full scan
    calls for after each step, and the indexed reads answer as the scans do.
    Catches a write path that forgets an index entry or leaves a stale one
    behind.
    """
    every_write_keeps_the_indexes_equal_to_a_scan(FakeBackend(Flaw.NONE))


def test_every_write_keeps_the_indexes_equal_to_a_scan_on_sqlite() raises:
    """On the SQLite back end: a seeded walk of 400 writes of every kind over a
    few jobs and hosts leaves the index spaces equal to what a full scan
    calls for after each step, and the indexed reads answer as the scans do.
    Catches a write path that forgets an index entry or leaves a stale one
    behind.
    """
    every_write_keeps_the_indexes_equal_to_a_scan(SqliteBackend())


def test_the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing_on_fake() raises:
    """On the in-memory fake: the backfill puts the entries rows call for,
    deletes those no row calls for, gives a row this build cannot read its
    unread entry, leaves an entry of a space it does not name, and a second
    backfill changes and commits nothing. Catches a backfill that misses a
    row, keeps an entry no row calls for, deletes a later build's space, or
    writes again when nothing is left to do.
    """
    the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing(FakeBackend(Flaw.NONE))


def test_the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing_on_sqlite() raises:
    """On the SQLite back end: the backfill puts the entries rows call for,
    deletes those no row calls for, gives a row this build cannot read its
    unread entry, leaves an entry of a space it does not name, and a second
    backfill changes and commits nothing. Catches a backfill that misses a
    row, keeps an entry no row calls for, deletes a later build's space, or
    writes again when nothing is left to do.
    """
    the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing(SqliteBackend())


def test_an_indexed_read_judges_the_row_not_the_entry_on_fake() raises:
    """On the in-memory fake: with every kind of entry left stale by rows
    rewritten past the job store, the queue, a host's allocations and
    bookings, the live allocations, the tick and both boot raises answer
    from the rows. Catches a read that trusts an index entry over the row it
    names.
    """
    an_indexed_read_judges_the_row_not_the_entry(FakeBackend(Flaw.NONE))


def test_an_indexed_read_judges_the_row_not_the_entry_on_sqlite() raises:
    """On the SQLite back end: with every kind of entry left stale by rows
    rewritten past the job store, the queue, a host's allocations and
    bookings, the live allocations, the tick and both boot raises answer
    from the rows. Catches a read that trusts an index entry over the row it
    names.
    """
    an_indexed_read_judges_the_row_not_the_entry(SqliteBackend())


def test_an_ended_row_without_a_retention_end_is_due_and_kept_on_fake() raises:
    """On the in-memory fake: an ended row without a retention end is indexed
    as due at the origin, and the tick reads it and keeps it. Catches a tick
    that deletes a row for lack of a retention end.
    """
    an_ended_row_without_a_retention_end_is_due_and_kept(FakeBackend(Flaw.NONE))


def test_an_ended_row_without_a_retention_end_is_due_and_kept_on_sqlite() raises:
    """On the SQLite back end: an ended row without a retention end is indexed
    as due at the origin, and the tick reads it and keeps it. Catches a tick
    that deletes a row for lack of a retention end.
    """
    an_ended_row_without_a_retention_end_is_due_and_kept(SqliteBackend())


def test_an_indexed_read_reads_every_page_of_entries_on_fake() raises:
    """On the in-memory fake: an indexed read whose space holds more entries
    than one page of a scan reads every page. Catches an indexed read that
    stops at the first page of entries.
    """
    an_indexed_read_reads_every_page_of_entries(FakeBackend(Flaw.NONE))


def test_an_indexed_read_reads_every_page_of_entries_on_sqlite() raises:
    """On the SQLite back end: an indexed read whose space holds more entries
    than one page of a scan reads every page. Catches an indexed read that
    stops at the first page of entries.
    """
    an_indexed_read_reads_every_page_of_entries(SqliteBackend())


def test_a_backfill_that_loses_a_row_reads_it_again_and_indexes_it_on_fake() raises:
    """On the in-memory fake: a backfill whose commit of a row's entries
    another writer beats reads the row again and indexes it in the same
    backfill, for a job row, an allocation row and a row whose key names no
    valid job id, and the next backfill finds nothing to do. Catches a
    backfill that gives up, refuses, or starts over when one row changes
    under it.
    """
    a_backfill_that_loses_a_row_reads_it_again_and_indexes_it(FakeBackend(Flaw.NONE))


def test_a_backfill_that_loses_a_row_reads_it_again_and_indexes_it_on_sqlite() raises:
    """On the SQLite back end: a backfill whose commit of a row's entries
    another writer beats reads the row again and indexes it in the same
    backfill, for a job row, an allocation row and a row whose key names no
    valid job id, and the next backfill finds nothing to do. Catches a
    backfill that gives up, refuses, or starts over when one row changes
    under it.
    """
    a_backfill_that_loses_a_row_reads_it_again_and_indexes_it(SqliteBackend())


def test_a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries_on_fake() raises:
    """On the in-memory fake: a backfill whose commit another writer beats by
    deleting the row reads the row again, finds it gone and deletes every
    entry of it the backfill knew of, and the next backfill finds nothing to
    do. Catches a backfill that puts the entries of a row deleted since it
    read it, or leaves that row's entries pointing at nothing.
    """
    a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries(FakeBackend(Flaw.NONE))


def test_a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries_on_sqlite() raises:
    """On the SQLite back end: a backfill whose commit another writer beats by
    deleting the row reads the row again, finds it gone and deletes every
    entry of it the backfill knew of, and the next backfill finds nothing to
    do. Catches a backfill that puts the entries of a row deleted since it
    read it, or leaves that row's entries pointing at nothing.
    """
    a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries(SqliteBackend())


def main() raises:
    test_every_write_keeps_the_indexes_equal_to_a_scan_on_fake()
    test_every_write_keeps_the_indexes_equal_to_a_scan_on_sqlite()
    test_the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing_on_fake()
    test_the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing_on_sqlite()
    test_an_indexed_read_judges_the_row_not_the_entry_on_fake()
    test_an_indexed_read_judges_the_row_not_the_entry_on_sqlite()
    test_an_ended_row_without_a_retention_end_is_due_and_kept_on_fake()
    test_an_ended_row_without_a_retention_end_is_due_and_kept_on_sqlite()
    test_an_indexed_read_reads_every_page_of_entries_on_fake()
    test_an_indexed_read_reads_every_page_of_entries_on_sqlite()
    test_a_backfill_that_loses_a_row_reads_it_again_and_indexes_it_on_fake()
    test_a_backfill_that_loses_a_row_reads_it_again_and_indexes_it_on_sqlite()
    test_a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries_on_fake()
    test_a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries_on_sqlite()
    print("test_indexes: PASS")
