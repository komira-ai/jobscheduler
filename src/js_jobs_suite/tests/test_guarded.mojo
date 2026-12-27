# =============================================================================
# test_guarded.mojo: every check of guarded.mojo, the port of the suite
# module crates/js-jobs/src/suite/guarded.rs, on the correct in-memory fake and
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
from js_jobs_suite.guarded import (
    a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving,
    a_conflict_on_another_row_is_not_the_node_moving,
    a_guarded_claimed_placement_honours_the_node_guard,
    a_guarded_view_shares_the_write_count_of_its_store,
    a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved,
    a_view_guarded_on_absence_writes_only_while_the_host_has_no_row,
    settle_node_writes_at_the_version_and_keeps_the_other_fields,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved_on_fake() raises:
    """a_guarded_write_commits_at_the_node_version_and_fails_after_it_mo
    ved passes on the correct in-memory fake: a guarded view writes
    while the node row is at its version, is refused with the node moved
    after it moved and writes nothing, while the store it was made from
    stays unguarded. Catches a guard that is not checked, a guard that
    refuses at the right version, and a guard that leaks into the store
    the view was made from."""
    a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved(FakeBackend(Flaw.NONE))


def test_a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved_on_sqlite() raises:
    """a_guarded_write_commits_at_the_node_version_and_fails_after_it_mo
    ved passes on the SQLite store: a guarded view writes while the node
    row is at its version, is refused with the node moved after it moved
    and writes nothing, while the store it was made from stays
    unguarded. Catches a guard that is not checked, a guard that refuses
    at the right version, and a guard that leaks into the store the view
    was made from."""
    a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved(SqliteBackend())


def test_a_view_guarded_on_absence_writes_only_while_the_host_has_no_row_on_fake() raises:
    """a_view_guarded_on_absence_writes_only_while_the_host_has_no_row
    passes on the correct in-memory fake: a view guarded on a host's
    absence writes only while the host has no node row. Catches an
    absence guard that is not checked, and one that refuses with no row
    there."""
    a_view_guarded_on_absence_writes_only_while_the_host_has_no_row(FakeBackend(Flaw.NONE))


def test_a_view_guarded_on_absence_writes_only_while_the_host_has_no_row_on_sqlite() raises:
    """a_view_guarded_on_absence_writes_only_while_the_host_has_no_row
    passes on the SQLite store: a view guarded on a host's absence
    writes only while the host has no node row. Catches an absence guard
    that is not checked, and one that refuses with no row there."""
    a_view_guarded_on_absence_writes_only_while_the_host_has_no_row(SqliteBackend())


def test_a_conflict_on_another_row_is_not_the_node_moving_on_fake() raises:
    """a_conflict_on_another_row_is_not_the_node_moving passes on the
    correct in-memory fake: a guarded write that conflicts on another
    row answers as the job store does, from that row. Catches a guarded
    store that answers every conflict as the node row moving."""
    a_conflict_on_another_row_is_not_the_node_moving(FakeBackend(Flaw.NONE))


def test_a_conflict_on_another_row_is_not_the_node_moving_on_sqlite() raises:
    """a_conflict_on_another_row_is_not_the_node_moving passes on the
    SQLite store: a guarded write that conflicts on another row answers
    as the job store does, from that row. Catches a guarded store that
    answers every conflict as the node row moving."""
    a_conflict_on_another_row_is_not_the_node_moving(SqliteBackend())


def test_a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving_on_fake() raises:
    """a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_movin
    g passes on the correct in-memory fake: a guarded write that
    conflicts on a job row while a newer beat moved the node row is the
    node moving. Catches a beat overtaken by a newer one of the same
    listing answered as a failed write instead of from the rows."""
    a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving(FakeBackend(Flaw.NONE))


def test_a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving_on_sqlite() raises:
    """a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_movin
    g passes on the SQLite store: a guarded write that conflicts on a
    job row while a newer beat moved the node row is the node moving.
    Catches a beat overtaken by a newer one of the same listing answered
    as a failed write instead of from the rows."""
    a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving(SqliteBackend())


def test_a_guarded_view_shares_the_write_count_of_its_store_on_fake() raises:
    """a_guarded_view_shares_the_write_count_of_its_store passes on the
    correct in-memory fake: a guarded view and its store share one write
    count, a refused guarded write counts too. Catches a view that
    counts its writes apart."""
    a_guarded_view_shares_the_write_count_of_its_store(FakeBackend(Flaw.NONE))


def test_a_guarded_view_shares_the_write_count_of_its_store_on_sqlite() raises:
    """a_guarded_view_shares_the_write_count_of_its_store passes on the
    SQLite store: a guarded view and its store share one write count, a
    refused guarded write counts too. Catches a view that counts its
    writes apart."""
    a_guarded_view_shares_the_write_count_of_its_store(SqliteBackend())


def test_a_guarded_claimed_placement_honours_the_node_guard_on_fake() raises:
    """a_guarded_claimed_placement_honours_the_node_guard passes on the
    correct in-memory fake: a guarded claimed placement carries the node
    guard in its own commit and keeps the placement's own errors.
    Catches a claimed placement that bypasses the guard, a conflict on
    the job's row answered as the row moving, and a refused placement
    that wrote."""
    a_guarded_claimed_placement_honours_the_node_guard(FakeBackend(Flaw.NONE))


def test_a_guarded_claimed_placement_honours_the_node_guard_on_sqlite() raises:
    """a_guarded_claimed_placement_honours_the_node_guard passes on the
    SQLite store: a guarded claimed placement carries the node guard in
    its own commit and keeps the placement's own errors. Catches a
    claimed placement that bypasses the guard, a conflict on the job's
    row answered as the row moving, and a refused placement that wrote."""
    a_guarded_claimed_placement_honours_the_node_guard(SqliteBackend())


def test_settle_node_writes_at_the_version_and_keeps_the_other_fields_on_fake() raises:
    """settle_node_writes_at_the_version_and_keeps_the_other_fields
    passes on the correct in-memory fake: settling a node row writes the
    given state at the row's version, keeps every other field, moves the
    version and refuses a settle at an old version. Catches a settle
    that drops a field of the row, writes over a row that moved, or
    leaves the version where it was."""
    settle_node_writes_at_the_version_and_keeps_the_other_fields(FakeBackend(Flaw.NONE))


def test_settle_node_writes_at_the_version_and_keeps_the_other_fields_on_sqlite() raises:
    """settle_node_writes_at_the_version_and_keeps_the_other_fields
    passes on the SQLite store: settling a node row writes the given
    state at the row's version, keeps every other field, moves the
    version and refuses a settle at an old version. Catches a settle
    that drops a field of the row, writes over a row that moved, or
    leaves the version where it was."""
    settle_node_writes_at_the_version_and_keeps_the_other_fields(SqliteBackend())


def main() raises:
    test_a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved_on_fake()
    test_a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved_on_sqlite()
    test_a_view_guarded_on_absence_writes_only_while_the_host_has_no_row_on_fake()
    test_a_view_guarded_on_absence_writes_only_while_the_host_has_no_row_on_sqlite()
    test_a_conflict_on_another_row_is_not_the_node_moving_on_fake()
    test_a_conflict_on_another_row_is_not_the_node_moving_on_sqlite()
    test_a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving_on_fake()
    test_a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving_on_sqlite()
    test_a_guarded_view_shares_the_write_count_of_its_store_on_fake()
    test_a_guarded_view_shares_the_write_count_of_its_store_on_sqlite()
    test_a_guarded_claimed_placement_honours_the_node_guard_on_fake()
    test_a_guarded_claimed_placement_honours_the_node_guard_on_sqlite()
    test_settle_node_writes_at_the_version_and_keeps_the_other_fields_on_fake()
    test_settle_node_writes_at_the_version_and_keeps_the_other_fields_on_sqlite()
    print("test_guarded: PASS")
