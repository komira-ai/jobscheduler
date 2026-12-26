# =============================================================================
# test_taints.mojo: the checks of taints.mojo (the port of
# crates/js-jobs/src/suite/taints.rs) run on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run every check of the suite; here each
# check of this module is one test per back end, so a failure names its check.
#
# Differences from the Rust tests: a check that fails raises an `Error` that the
# test lets out, so the runner shows the check's message.
# =============================================================================

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.taints import (
    a_contained_placement_writes_no_taint,
    a_failed_host_placement_writes_no_taint,
    a_host_isolation_placement_taints_its_host_in_the_same_commit,
    a_second_host_job_on_a_tainted_host_is_stale,
    a_whole_host_job_in_host_isolation_taints_its_host,
    drop_taints_deletes_the_named_rows_in_one_commit,
    host_taints_lists_every_taint_and_refuses_a_bad_row,
    the_retention_tick_keeps_taint_rows,
)
from js_state import Flaw
from js_state_conformance import FakeBackend


def test_a_host_isolation_placement_taints_its_host_in_the_same_commit_on_fake() raises:
    """On the in-memory fake, placing a host-isolation job writes its job row,
    its allocation and the taint of its host in one commit, and the taint
    names the job. Catches a placement that taints the host in a commit of
    its own, or one that writes a taint naming another job."""
    a_host_isolation_placement_taints_its_host_in_the_same_commit(FakeBackend(Flaw.NONE))


def test_a_host_isolation_placement_taints_its_host_in_the_same_commit_on_sqlite() raises:
    """On the SQLite store, placing a host-isolation job writes its job row,
    its allocation and the taint of its host in one commit, and the taint
    names the job. Catches a placement that taints the host in a commit of
    its own, or one that writes a taint naming another job."""
    a_host_isolation_placement_taints_its_host_in_the_same_commit(SqliteBackend())


def test_a_contained_placement_writes_no_taint_on_fake() raises:
    """On the in-memory fake, placing a contained job writes no taint row and
    no isolation field in the job's row. Catches a placement that taints a
    host for a job that shares it, and a row that spends a field on the
    default isolation."""
    a_contained_placement_writes_no_taint(FakeBackend(Flaw.NONE))


def test_a_contained_placement_writes_no_taint_on_sqlite() raises:
    """On the SQLite store, placing a contained job writes no taint row and no
    isolation field in the job's row. Catches a placement that taints a host
    for a job that shares it, and a row that spends a field on the default
    isolation."""
    a_contained_placement_writes_no_taint(SqliteBackend())


def test_a_failed_host_placement_writes_no_taint_on_fake() raises:
    """On the in-memory fake, a host-isolation placement whose commit fails
    leaves the job queued with no allocation and no taint, and the retried
    placement taints the host. Catches a taint written ahead of the
    placement's commit, which a failed commit would leave behind."""
    a_failed_host_placement_writes_no_taint(FakeBackend(Flaw.NONE))


def test_a_failed_host_placement_writes_no_taint_on_sqlite() raises:
    """On the SQLite store, a host-isolation placement whose commit fails
    leaves the job queued with no allocation and no taint, and the retried
    placement taints the host. Catches a taint written ahead of the
    placement's commit, which a failed commit would leave behind."""
    a_failed_host_placement_writes_no_taint(SqliteBackend())


def test_a_second_host_job_on_a_tainted_host_is_stale_on_fake() raises:
    """On the in-memory fake, a second host-isolation job on a tainted host
    fails stale, stays queued with no allocation and leaves the first taint
    as it was, and places on an untainted host. Catches a second host job
    placed beside the first, and a taint rewritten to name the job that was
    refused."""
    a_second_host_job_on_a_tainted_host_is_stale(FakeBackend(Flaw.NONE))


def test_a_second_host_job_on_a_tainted_host_is_stale_on_sqlite() raises:
    """On the SQLite store, a second host-isolation job on a tainted host fails
    stale, stays queued with no allocation and leaves the first taint as it
    was, and places on an untainted host. Catches a second host job placed
    beside the first, and a taint rewritten to name the job that was
    refused."""
    a_second_host_job_on_a_tainted_host_is_stale(SqliteBackend())


def test_a_whole_host_job_in_host_isolation_taints_its_host_on_fake() raises:
    """On the in-memory fake, a whole-host job in host isolation books the
    whole host and taints it in one commit. Catches a whole-host placement
    that books the host and leaves it untainted for the job that runs on the
    host itself."""
    a_whole_host_job_in_host_isolation_taints_its_host(FakeBackend(Flaw.NONE))


def test_a_whole_host_job_in_host_isolation_taints_its_host_on_sqlite() raises:
    """On the SQLite store, a whole-host job in host isolation books the whole
    host and taints it in one commit. Catches a whole-host placement that
    books the host and leaves it untainted for the job that runs on the host
    itself."""
    a_whole_host_job_in_host_isolation_taints_its_host(SqliteBackend())


def test_host_taints_lists_every_taint_and_refuses_a_bad_row_on_fake() raises:
    """On the in-memory fake, host_taints lists every taint by host, skips a
    tag it does not know, and refuses by name a row that does not parse, one
    under a key that names no host and one a later build wrote. Catches a
    listing that misses a row, one that fails on a field a later build
    added, and one that skips a row it cannot read instead of refusing it."""
    host_taints_lists_every_taint_and_refuses_a_bad_row(FakeBackend(Flaw.NONE))


def test_host_taints_lists_every_taint_and_refuses_a_bad_row_on_sqlite() raises:
    """On the SQLite store, host_taints lists every taint by host, skips a tag
    it does not know, and refuses by name a row that does not parse, one
    under a key that names no host and one a later build wrote. Catches a
    listing that misses a row, one that fails on a field a later build
    added, and one that skips a row it cannot read instead of refusing it."""
    host_taints_lists_every_taint_and_refuses_a_bad_row(SqliteBackend())


def test_the_retention_tick_keeps_taint_rows_on_fake() raises:
    """On the in-memory fake, the retention tick deletes an ended host job and
    its freed allocation past their windows and keeps the taint of the host.
    Catches a tick that deletes a taint with the job that left it, which
    would let a tainted host take a job again before its residue was
    cleaned."""
    the_retention_tick_keeps_taint_rows(FakeBackend(Flaw.NONE))


def test_the_retention_tick_keeps_taint_rows_on_sqlite() raises:
    """On the SQLite store, the retention tick deletes an ended host job and
    its freed allocation past their windows and keeps the taint of the host.
    Catches a tick that deletes a taint with the job that left it, which
    would let a tainted host take a job again before its residue was
    cleaned."""
    the_retention_tick_keeps_taint_rows(SqliteBackend())


def test_drop_taints_deletes_the_named_rows_in_one_commit_on_fake() raises:
    """On the in-memory fake, drop_taints deletes the named rows in one commit,
    passes over a host with no row, commits nothing for no hosts and deletes
    nothing when its commit fails. Catches a drop that deletes a row it was
    not given, one that commits once per host, one that commits when it has
    nothing to delete, and one that deletes some rows when its commit fails."""
    drop_taints_deletes_the_named_rows_in_one_commit(FakeBackend(Flaw.NONE))


def test_drop_taints_deletes_the_named_rows_in_one_commit_on_sqlite() raises:
    """On the SQLite store, drop_taints deletes the named rows in one commit,
    passes over a host with no row, commits nothing for no hosts and deletes
    nothing when its commit fails. Catches a drop that deletes a row it was
    not given, one that commits once per host, one that commits when it has
    nothing to delete, and one that deletes some rows when its commit fails."""
    drop_taints_deletes_the_named_rows_in_one_commit(SqliteBackend())


def main() raises:
    test_a_host_isolation_placement_taints_its_host_in_the_same_commit_on_fake()
    test_a_host_isolation_placement_taints_its_host_in_the_same_commit_on_sqlite()
    test_a_contained_placement_writes_no_taint_on_fake()
    test_a_contained_placement_writes_no_taint_on_sqlite()
    test_a_failed_host_placement_writes_no_taint_on_fake()
    test_a_failed_host_placement_writes_no_taint_on_sqlite()
    test_a_second_host_job_on_a_tainted_host_is_stale_on_fake()
    test_a_second_host_job_on_a_tainted_host_is_stale_on_sqlite()
    test_a_whole_host_job_in_host_isolation_taints_its_host_on_fake()
    test_a_whole_host_job_in_host_isolation_taints_its_host_on_sqlite()
    test_host_taints_lists_every_taint_and_refuses_a_bad_row_on_fake()
    test_host_taints_lists_every_taint_and_refuses_a_bad_row_on_sqlite()
    test_the_retention_tick_keeps_taint_rows_on_fake()
    test_the_retention_tick_keeps_taint_rows_on_sqlite()
    test_drop_taints_deletes_the_named_rows_in_one_commit_on_fake()
    test_drop_taints_deletes_the_named_rows_in_one_commit_on_sqlite()
    print("test_taints: PASS")
