# =============================================================================
# test_callback_rows.mojo: the checks of callback_rows on the in-memory fake and on SQLite.
#
# The runners of the checks ported from crates/js-jobs/src/suite/callback_rows.rs:
# crates/js-jobs/tests/fake_jobs.rs and tests/sqlite_jobs.rs run every check of the
# suite on the correct fake and on SQLite; here each check of this module is one
# test per back end.
#
# Differences from the Rust tests: one test per check and back end (Rust runs the
# whole suite in one test per back end); the SQLite back end is
# js_jobs_suite.sqlite_backend.SqliteBackend.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.callback_rows import (
    the_sweep_deletes_a_callback_with_its_job,
    boot_raises_due_callback_deadlines,
    the_boot_deletes_an_orphan_callback,
    the_pending_callbacks_are_counted,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_the_sweep_deletes_a_callback_with_its_job_on_fake() raises:
    """On the in-memory fake: the retention sweep deletes the callback row of
    each job it deletes in one commit, with the due entry of a pending row,
    and keeps the rows of live jobs. Catches a callback row left behind by
    the sweep, or one deleted with a live job."""
    the_sweep_deletes_a_callback_with_its_job(FakeBackend(Flaw.NONE))


def test_the_sweep_deletes_a_callback_with_its_job_on_sqlite() raises:
    """On the SQLite store: the retention sweep deletes the callback row of
    each job it deletes in one commit, with the due entry of a pending row,
    and keeps the rows of live jobs. Catches a callback row left behind by
    the sweep, or one deleted with a live job."""
    the_sweep_deletes_a_callback_with_its_job(SqliteBackend())


def test_boot_raises_due_callback_deadlines_on_fake() raises:
    """On the in-memory fake: a boot raises the deadline of each pending
    callback to the boot plus two minutes and changes nothing else, re-
    reading a row another writer changed, and a pending row that does not
    parse fails the boot. Catches a callback that expires during an outage,
    or a boot that rewrites rows it need not."""
    boot_raises_due_callback_deadlines(FakeBackend(Flaw.NONE))


def test_boot_raises_due_callback_deadlines_on_sqlite() raises:
    """On the SQLite store: a boot raises the deadline of each pending callback
    to the boot plus two minutes and changes nothing else, re-reading a row
    another writer changed, and a pending row that does not parse fails the
    boot. Catches a callback that expires during an outage, or a boot that
    rewrites rows it need not."""
    boot_raises_due_callback_deadlines(SqliteBackend())


def test_the_boot_deletes_an_orphan_callback_on_fake() raises:
    """On the in-memory fake: a boot deletes a callback row whose job row is
    gone, unless a job was recorded under the id or the row was deleted in
    between. Catches an orphan callback row that stays, or a row a new job
    wrote that the boot deletes."""
    the_boot_deletes_an_orphan_callback(FakeBackend(Flaw.NONE))


def test_the_boot_deletes_an_orphan_callback_on_sqlite() raises:
    """On the SQLite store: a boot deletes a callback row whose job row is
    gone, unless a job was recorded under the id or the row was deleted in
    between. Catches an orphan callback row that stays, or a row a new job
    wrote that the boot deletes."""
    the_boot_deletes_an_orphan_callback(SqliteBackend())


def test_the_pending_callbacks_are_counted_on_fake() raises:
    """On the in-memory fake: the pending callbacks are counted from their due
    entries, a claimed one counted until answered, and a failed read is the
    store's error. Catches a count that takes in armed rows, or that drops a
    pending row while a claim holds it."""
    the_pending_callbacks_are_counted(FakeBackend(Flaw.NONE))


def test_the_pending_callbacks_are_counted_on_sqlite() raises:
    """On the SQLite store: the pending callbacks are counted from their due
    entries, a claimed one counted until answered, and a failed read is the
    store's error. Catches a count that takes in armed rows, or that drops a
    pending row while a claim holds it."""
    the_pending_callbacks_are_counted(SqliteBackend())


def main() raises:
    test_the_sweep_deletes_a_callback_with_its_job_on_fake()
    test_the_sweep_deletes_a_callback_with_its_job_on_sqlite()
    test_boot_raises_due_callback_deadlines_on_fake()
    test_boot_raises_due_callback_deadlines_on_sqlite()
    test_the_boot_deletes_an_orphan_callback_on_fake()
    test_the_boot_deletes_an_orphan_callback_on_sqlite()
    test_the_pending_callbacks_are_counted_on_fake()
    test_the_pending_callbacks_are_counted_on_sqlite()
    print("test_callback_rows: PASS")
