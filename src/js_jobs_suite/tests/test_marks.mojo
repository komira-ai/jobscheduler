# =============================================================================
# test_marks.mojo: the mark table checks, run on the
# in-memory fake and on the SQLite store.
#
# The port of the checks of crates/js-jobs/src/suite/marks.rs as run by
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
from js_jobs_suite.marks_a import (
    a_mark_keeps_a_later_builds_field_only_on_its_host,
    a_mark_round_trips_with_its_exclusions_and_made,
    a_mark_row_this_build_cannot_read_is_refused_or_left,
    marks_are_additive_to_an_existing_store,
    only_a_queued_whole_host_job_takes_a_mark,
)
from js_jobs_suite.marks_b import (
    a_mark_that_loses_to_an_end_or_another_mark_is_stale,
    a_marks_hello_wait_is_written_once,
    delete_mark_removes_the_mark_it_read,
    end_and_unmark_deletes_both_or_neither,
    marks_are_raised_at_boot,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_marks_are_additive_to_an_existing_store_on_fake() raises:
    """A store written without marks opens with nothing written, holds no mark,
    lists as before, and takes a mark that leaves every job, allocation and
    index row as it was. Catches a mark table that writes to a store written
    without it, or a mark that changes a job, allocation or index row."""
    marks_are_additive_to_an_existing_store(FakeBackend(Flaw.NONE))


def test_marks_are_additive_to_an_existing_store_on_sqlite() raises:
    """A store written without marks opens with nothing written, holds no mark,
    lists as before, and takes a mark that leaves every job, allocation and
    index row as it was. Catches a mark table that writes to a store written
    without it, or a mark that changes a job, allocation or index row."""
    marks_are_additive_to_an_existing_store(SqliteBackend())


def test_a_mark_round_trips_with_its_exclusions_and_made_on_fake() raises:
    """A mark reads back as written with its tail end, exclusions and ends, the
    marks list in job id order, a second mark replaces the first, and every
    mark survives a restart. Catches a mark that loses a field, an exclusion
    or its end, a list out of job id order, a second mark that does not
    replace the first, or a mark lost by a restart."""
    a_mark_round_trips_with_its_exclusions_and_made(FakeBackend(Flaw.NONE))


def test_a_mark_round_trips_with_its_exclusions_and_made_on_sqlite() raises:
    """A mark reads back as written with its tail end, exclusions and ends, the
    marks list in job id order, a second mark replaces the first, and every
    mark survives a restart. Catches a mark that loses a field, an exclusion
    or its end, a list out of job id order, a second mark that does not
    replace the first, or a mark lost by a restart."""
    a_mark_round_trips_with_its_exclusions_and_made(SqliteBackend())


def test_a_mark_keeps_a_later_builds_field_only_on_its_host_on_fake() raises:
    """A field a later build added to a mark row is kept when the mark is written
    again on the same host and dropped when it moves to another host. Catches
    a rewrite that drops a later build's field on the same host, or a move
    that carries it to another host's mark."""
    a_mark_keeps_a_later_builds_field_only_on_its_host(FakeBackend(Flaw.NONE))


def test_a_mark_keeps_a_later_builds_field_only_on_its_host_on_sqlite() raises:
    """A field a later build added to a mark row is kept when the mark is written
    again on the same host and dropped when it moves to another host. Catches
    a rewrite that drops a later build's field on the same host, or a move
    that carries it to another host's mark."""
    a_mark_keeps_a_later_builds_field_only_on_its_host(SqliteBackend())


def test_only_a_queued_whole_host_job_takes_a_mark_on_fake() raises:
    """A mark for a missing, shared-host, placed or ended job is refused with its
    reason and writes nothing. Catches a mark taken for a job that is missing,
    does not need the whole host, is placed or has ended, or a refused mark
    that writes."""
    only_a_queued_whole_host_job_takes_a_mark(FakeBackend(Flaw.NONE))


def test_only_a_queued_whole_host_job_takes_a_mark_on_sqlite() raises:
    """A mark for a missing, shared-host, placed or ended job is refused with its
    reason and writes nothing. Catches a mark taken for a job that is missing,
    does not need the whole host, is placed or has ended, or a refused mark
    that writes."""
    only_a_queued_whole_host_job_takes_a_mark(SqliteBackend())


def test_a_mark_row_this_build_cannot_read_is_refused_or_left_on_fake() raises:
    """A mark row a later build wrote is refused to a read and a put, left by the
    list and the boot, and removed by a delete; a row that does not parse, or
    sits under another job's key, is corrupt. Catches a read that guesses at a
    later build's row, a boot that rewrites it, a corrupt row taken for a
    mark, or a row under another job's key taken for that job's."""
    a_mark_row_this_build_cannot_read_is_refused_or_left(FakeBackend(Flaw.NONE))


def test_a_mark_row_this_build_cannot_read_is_refused_or_left_on_sqlite() raises:
    """A mark row a later build wrote is refused to a read and a put, left by the
    list and the boot, and removed by a delete; a row that does not parse, or
    sits under another job's key, is corrupt. Catches a read that guesses at a
    later build's row, a boot that rewrites it, a corrupt row taken for a
    mark, or a row under another job's key taken for that job's."""
    a_mark_row_this_build_cannot_read_is_refused_or_left(SqliteBackend())


def test_marks_are_raised_at_boot_on_fake() raises:
    """The boot raises an early mark to the boot plus the grace in one store
    batch, leaves a later deadline alone, writes nothing twice, and raises a
    mark another writer rewrote in the same call. Catches a mark raise that
    refuses the boot, or leaves the mark lapsed, when another server rewrote
    the mark."""
    marks_are_raised_at_boot(FakeBackend(Flaw.NONE))


def test_marks_are_raised_at_boot_on_sqlite() raises:
    """The boot raises an early mark to the boot plus the grace in one store
    batch, leaves a later deadline alone, writes nothing twice, and raises a
    mark another writer rewrote in the same call. Catches a mark raise that
    refuses the boot, or leaves the mark lapsed, when another server rewrote
    the mark."""
    marks_are_raised_at_boot(SqliteBackend())


def test_end_and_unmark_deletes_both_or_neither_on_fake() raises:
    """An end with unmark ends the job and deletes its mark in one commit, and a
    failed commit, a changed mark or a mark written first leave both as they
    were. Catches an end and a delete that commit apart, an end over a mark
    that changed or a new mark that raced it, or a refused end that writes."""
    end_and_unmark_deletes_both_or_neither(FakeBackend(Flaw.NONE))


def test_end_and_unmark_deletes_both_or_neither_on_sqlite() raises:
    """An end with unmark ends the job and deletes its mark in one commit, and a
    failed commit, a changed mark or a mark written first leave both as they
    were. Catches an end and a delete that commit apart, an end over a mark
    that changed or a new mark that raced it, or a refused end that writes."""
    end_and_unmark_deletes_both_or_neither(SqliteBackend())


def test_delete_mark_removes_the_mark_it_read_on_fake() raises:
    """A delete removes a mark at the version read and says it did, writes
    nothing when there is none, and is stale over a mark another writer
    changed. Catches a delete that removes a mark another writer changed, or
    one that writes when there is no mark."""
    delete_mark_removes_the_mark_it_read(FakeBackend(Flaw.NONE))


def test_delete_mark_removes_the_mark_it_read_on_sqlite() raises:
    """A delete removes a mark at the version read and says it did, writes
    nothing when there is none, and is stale over a mark another writer
    changed. Catches a delete that removes a mark another writer changed, or
    one that writes when there is no mark."""
    delete_mark_removes_the_mark_it_read(SqliteBackend())


def test_a_marks_hello_wait_is_written_once_on_fake() raises:
    """A mark's hello wait is written once with the mark's other fields kept,
    never moved later by another writer, never written over another host's
    mark, and cleared by a rewrite without it. Catches a wait that a second
    server or a restart moves later, one written over another host's mark, and
    one that outlives its hello."""
    a_marks_hello_wait_is_written_once(FakeBackend(Flaw.NONE))


def test_a_marks_hello_wait_is_written_once_on_sqlite() raises:
    """A mark's hello wait is written once with the mark's other fields kept,
    never moved later by another writer, never written over another host's
    mark, and cleared by a rewrite without it. Catches a wait that a second
    server or a restart moves later, one written over another host's mark, and
    one that outlives its hello."""
    a_marks_hello_wait_is_written_once(SqliteBackend())


def test_a_mark_that_loses_to_an_end_or_another_mark_is_stale_on_fake() raises:
    """A mark whose job ended, or whose row another mark took, between its reads
    and its commit is stale and writes nothing. Catches a mark left on a job
    that has ended, or one written over a mark another writer made."""
    a_mark_that_loses_to_an_end_or_another_mark_is_stale(FakeBackend(Flaw.NONE))


def test_a_mark_that_loses_to_an_end_or_another_mark_is_stale_on_sqlite() raises:
    """A mark whose job ended, or whose row another mark took, between its reads
    and its commit is stale and writes nothing. Catches a mark left on a job
    that has ended, or one written over a mark another writer made."""
    a_mark_that_loses_to_an_end_or_another_mark_is_stale(SqliteBackend())


def main() raises:
    test_marks_are_additive_to_an_existing_store_on_fake()
    test_marks_are_additive_to_an_existing_store_on_sqlite()
    test_a_mark_round_trips_with_its_exclusions_and_made_on_fake()
    test_a_mark_round_trips_with_its_exclusions_and_made_on_sqlite()
    test_a_mark_keeps_a_later_builds_field_only_on_its_host_on_fake()
    test_a_mark_keeps_a_later_builds_field_only_on_its_host_on_sqlite()
    test_only_a_queued_whole_host_job_takes_a_mark_on_fake()
    test_only_a_queued_whole_host_job_takes_a_mark_on_sqlite()
    test_a_mark_row_this_build_cannot_read_is_refused_or_left_on_fake()
    test_a_mark_row_this_build_cannot_read_is_refused_or_left_on_sqlite()
    test_marks_are_raised_at_boot_on_fake()
    test_marks_are_raised_at_boot_on_sqlite()
    test_end_and_unmark_deletes_both_or_neither_on_fake()
    test_end_and_unmark_deletes_both_or_neither_on_sqlite()
    test_delete_mark_removes_the_mark_it_read_on_fake()
    test_delete_mark_removes_the_mark_it_read_on_sqlite()
    test_a_marks_hello_wait_is_written_once_on_fake()
    test_a_marks_hello_wait_is_written_once_on_sqlite()
    test_a_mark_that_loses_to_an_end_or_another_mark_is_stale_on_fake()
    test_a_mark_that_loses_to_an_end_or_another_mark_is_stale_on_sqlite()
    print("test_marks: PASS")
