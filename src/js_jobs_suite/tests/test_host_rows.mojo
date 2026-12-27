# =============================================================================
# test_host_rows.mojo: the checks of the rows of a host that a placement re-checks,
# on the in-memory fake and on SQLite.
#
# The runner of the checks of crates/js-jobs/src/suite/host_rows.rs: crates/js-jobs/tests/fake_jobs.rs
# and tests/sqlite_jobs.rs run them through the macro `job_store_tests!`; here each check is one test on
# each back end, so a failure names its check and its back end.
#
# Differences from the Rust tests: a check that fails raises an Error whose text starts with its name,
# which the test lets out; the SQLite back end gives each store a directory of its own.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.host_rows import (
    a_claimed_placement_refuses_a_tainted_host,
    a_hostmark_refuses_every_placement,
    a_live_allocations_host_port_refuses_a_claimed_placement,
    a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale,
    drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version,
    host_marks_are_written_and_deleted_at_the_version_read,
    stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses,
)


def test_a_claimed_placement_refuses_a_tainted_host_on_fake() raises:
    """On the in-memory fake: a claimed placement on a host with a taint row, or whose binding
    holds a taint, is refused as tainted and writes nothing; a binding with no reason or a null
    one does not refuse; a binding that cannot be read is corrupt and nothing is written.
    Catches a claimed placement that ignores either kind of taint, one that takes a binding
    without a reason for a taint, and one that places on a host whose binding it cannot read.
    """
    a_claimed_placement_refuses_a_tainted_host(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_refuses_a_tainted_host_on_sqlite() raises:
    """On the SQLite store: a claimed placement on a host with a taint row, or whose binding holds
    a taint, is refused as tainted and writes nothing; a binding with no reason or a null one
    does not refuse; a binding that cannot be read is corrupt and nothing is written. Catches a
    claimed placement that ignores either kind of taint, one that takes a binding without a
    reason for a taint, and one that places on a host whose binding it cannot read.
    """
    a_claimed_placement_refuses_a_tainted_host(SqliteBackend())


def test_a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale_on_fake() raises:
    """On the in-memory fake: a contained job placed with place or place_with on a host with a
    taint row is stale and writes nothing; once the row is dropped it is placed. Catches a plain
    placement that puts a contained job on a tainted host.
    """
    a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale(FakeBackend(Flaw.NONE))


def test_a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale_on_sqlite() raises:
    """On the SQLite store: a contained job placed with place or place_with on a host with a taint
    row is stale and writes nothing; once the row is dropped it is placed. Catches a plain
    placement that puts a contained job on a tainted host.
    """
    a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale(SqliteBackend())


def test_a_hostmark_refuses_every_placement_on_fake() raises:
    """On the in-memory fake: a host with a scale-down mark row is placed on by no one: a claimed
    placement is refused as marked, place and place_with are stale, nothing is written, a mark
    this build cannot read refuses the same way, and after the mark is deleted the host takes
    the job. Catches a placement that ignores a scale-down mark (the claimed path's read or the
    commit's check) and one that treats a mark it cannot read as no mark.
    """
    a_hostmark_refuses_every_placement(FakeBackend(Flaw.NONE))


def test_a_hostmark_refuses_every_placement_on_sqlite() raises:
    """On the SQLite store: a host with a scale-down mark row is placed on by no one: a claimed
    placement is refused as marked, place and place_with are stale, nothing is written, a mark
    this build cannot read refuses the same way, and after the mark is deleted the host takes
    the job. Catches a placement that ignores a scale-down mark (the claimed path's read or the
    commit's check) and one that treats a mark it cannot read as no mark.
    """
    a_hostmark_refuses_every_placement(SqliteBackend())


def test_a_live_allocations_host_port_refuses_a_claimed_placement_on_fake() raises:
    """On the in-memory fake: a claimed placement is refused when a live allocation on the host
    holds a host port the job declares, naming the first such port, and writes nothing; another
    port, no port, or another host is placed; once the allocation is freed its ports are free.
    Catches a placement that lets two jobs hold one host port, and one that goes on counting the
    ports of a freed allocation.
    """
    a_live_allocations_host_port_refuses_a_claimed_placement(FakeBackend(Flaw.NONE))


def test_a_live_allocations_host_port_refuses_a_claimed_placement_on_sqlite() raises:
    """On the SQLite store: a claimed placement is refused when a live allocation on the host holds
    a host port the job declares, naming the first such port, and writes nothing; another port,
    no port, or another host is placed; once the allocation is freed its ports are free. Catches
    a placement that lets two jobs hold one host port, and one that goes on counting the ports
    of a freed allocation.
    """
    a_live_allocations_host_port_refuses_a_claimed_placement(SqliteBackend())


def test_stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses_on_fake() raises:
    """On the in-memory fake: the ports a host's allocations hold are counted from the rows its on-
    host entries point at, and only from a live allocation of that host: stray entries hold
    nothing, and an entry that points at a row this build cannot read refuses the placement as
    corrupt, writing nothing. Catches a port count that fails or invents a hold on a stray index
    entry, and one that places on a host it cannot count.
    """
    stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses(FakeBackend(Flaw.NONE))


def test_stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses_on_sqlite() raises:
    """On the SQLite store: the ports a host's allocations hold are counted from the rows its on-
    host entries point at, and only from a live allocation of that host: stray entries hold
    nothing, and an entry that points at a row this build cannot read refuses the placement as
    corrupt, writing nothing. Catches a port count that fails or invents a hold on a stray index
    entry, and one that places on a host it cannot count.
    """
    stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses(SqliteBackend())


def test_host_marks_are_written_and_deleted_at_the_version_read_on_fake() raises:
    """On the in-memory fake: a host mark is written at its absence or at the version read and
    deleted at the version read, a write or delete at another version changes nothing and
    answers false, a failed commit is the store's error, the list holds every readable mark with
    its version, and a row this build cannot read is left out of the list but is an error from
    the read of its host. Catches a mark written over another's, a delete of a mark rewritten
    since, and a list that fails or lies for one bad row.
    """
    host_marks_are_written_and_deleted_at_the_version_read(FakeBackend(Flaw.NONE))


def test_host_marks_are_written_and_deleted_at_the_version_read_on_sqlite() raises:
    """On the SQLite store: a host mark is written at its absence or at the version read and
    deleted at the version read, a write or delete at another version changes nothing and
    answers false, a failed commit is the store's error, the list holds every readable mark with
    its version, and a row this build cannot read is left out of the list but is an error from
    the read of its host. Catches a mark written over another's, a delete of a mark rewritten
    since, and a list that fails or lies for one bad row.
    """
    host_marks_are_written_and_deleted_at_the_version_read(SqliteBackend())


def test_drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version_on_fake() raises:
    """On the in-memory fake: drop_taints keeps a row that names another job than the one given
    (and makes no commit for it), refuses a row it cannot read, and, when a write moves a row
    between its read and its delete, reads again: a row rewritten for the same job is deleted on
    the second round, one rewritten for another job is left. Catches a drop that deletes another
    job's taint, one that gives up on a lost version, and one that deletes at a version it did
    not read.
    """
    drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version(FakeBackend(Flaw.NONE))


def test_drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version_on_sqlite() raises:
    """On the SQLite store: drop_taints keeps a row that names another job than the one given (and
    makes no commit for it), refuses a row it cannot read, and, when a write moves a row between
    its read and its delete, reads again: a row rewritten for the same job is deleted on the
    second round, one rewritten for another job is left. Catches a drop that deletes another
    job's taint, one that gives up on a lost version, and one that deletes at a version it did
    not read.
    """
    drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version(SqliteBackend())


def main() raises:
    test_a_claimed_placement_refuses_a_tainted_host_on_fake()
    test_a_claimed_placement_refuses_a_tainted_host_on_sqlite()
    test_a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale_on_fake()
    test_a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale_on_sqlite()
    test_a_hostmark_refuses_every_placement_on_fake()
    test_a_hostmark_refuses_every_placement_on_sqlite()
    test_a_live_allocations_host_port_refuses_a_claimed_placement_on_fake()
    test_a_live_allocations_host_port_refuses_a_claimed_placement_on_sqlite()
    test_stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses_on_fake()
    test_stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses_on_sqlite()
    test_host_marks_are_written_and_deleted_at_the_version_read_on_fake()
    test_host_marks_are_written_and_deleted_at_the_version_read_on_sqlite()
    test_drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version_on_fake()
    test_drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version_on_sqlite()
    print("test_host_rows: PASS")
