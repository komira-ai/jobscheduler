# =============================================================================
# test_callbacks.mojo: the checks of callbacks on the in-memory fake and on SQLite.
#
# The runners of the checks ported from crates/js-jobs/src/suite/callbacks.rs:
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
from js_jobs_suite.callbacks import (
    the_signing_key_is_held_in_the_callback_row_only,
    a_resubmit_with_another_policy_or_callback_conflicts,
    an_end_makes_its_callback_due_in_the_same_commit,
    an_older_store_reader_leaves_callback_rows_intact,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_the_signing_key_is_held_in_the_callback_row_only_on_fake() raises:
    """On the in-memory fake: a new job's callback goes into its armed row with
    a minted webhook-id, every other row holds only the key's digest, and a
    job that names its key by its digest is refused. Catches a key that is
    written into the job row or any row but the callback's, or a digest
    accepted as a key."""
    the_signing_key_is_held_in_the_callback_row_only(FakeBackend(Flaw.NONE))


def test_the_signing_key_is_held_in_the_callback_row_only_on_sqlite() raises:
    """On the SQLite store: a new job's callback goes into its armed row with a
    minted webhook-id, every other row holds only the key's digest, and a
    job that names its key by its digest is refused. Catches a key that is
    written into the job row or any row but the callback's, or a digest
    accepted as a key."""
    the_signing_key_is_held_in_the_callback_row_only(SqliteBackend())


def test_a_resubmit_with_another_policy_or_callback_conflicts_on_fake() raises:
    """On the in-memory fake: a resubmit asking for the same callback is the
    same job and writes nothing, and any other callback is a conflict.
    Catches a resubmit with another callback that is taken for the same job,
    or one that writes."""
    a_resubmit_with_another_policy_or_callback_conflicts(FakeBackend(Flaw.NONE))


def test_a_resubmit_with_another_policy_or_callback_conflicts_on_sqlite() raises:
    """On the SQLite store: a resubmit asking for the same callback is the same
    job and writes nothing, and any other callback is a conflict. Catches a
    resubmit with another callback that is taken for the same job, or one
    that writes."""
    a_resubmit_with_another_policy_or_callback_conflicts(SqliteBackend())


def test_an_end_makes_its_callback_due_in_the_same_commit_on_fake() raises:
    """On the in-memory fake: each operation that ends a job makes its callback
    due in the same single commit, and a failed end, a second end, or a job
    without an armed callback leaves the rows as they are. Catches a
    callback that is made due in another commit than the end, or for a job
    that did not end."""
    an_end_makes_its_callback_due_in_the_same_commit(FakeBackend(Flaw.NONE))


def test_an_end_makes_its_callback_due_in_the_same_commit_on_sqlite() raises:
    """On the SQLite store: each operation that ends a job makes its callback
    due in the same single commit, and a failed end, a second end, or a job
    without an armed callback leaves the rows as they are. Catches a
    callback that is made due in another commit than the end, or for a job
    that did not end."""
    an_end_makes_its_callback_due_in_the_same_commit(SqliteBackend())


def test_an_older_store_reader_leaves_callback_rows_intact_on_fake() raises:
    """On the in-memory fake: an older build carries the callback field of a
    job row as an unknown field and leaves the callback row and its due
    entry alone. Catches an older build's rewrite that loses the callback
    field or touches the callback row."""
    an_older_store_reader_leaves_callback_rows_intact(FakeBackend(Flaw.NONE))


def test_an_older_store_reader_leaves_callback_rows_intact_on_sqlite() raises:
    """On the SQLite store: an older build carries the callback field of a job
    row as an unknown field and leaves the callback row and its due entry
    alone. Catches an older build's rewrite that loses the callback field or
    touches the callback row."""
    an_older_store_reader_leaves_callback_rows_intact(SqliteBackend())


def main() raises:
    test_the_signing_key_is_held_in_the_callback_row_only_on_fake()
    test_the_signing_key_is_held_in_the_callback_row_only_on_sqlite()
    test_a_resubmit_with_another_policy_or_callback_conflicts_on_fake()
    test_a_resubmit_with_another_policy_or_callback_conflicts_on_sqlite()
    test_an_end_makes_its_callback_due_in_the_same_commit_on_fake()
    test_an_end_makes_its_callback_due_in_the_same_commit_on_sqlite()
    test_an_older_store_reader_leaves_callback_rows_intact_on_fake()
    test_an_older_store_reader_leaves_callback_rows_intact_on_sqlite()
    print("test_callbacks: PASS")
