# =============================================================================
# test_compat.mojo: the checks of crates/js-jobs/src/suite/compat.rs on the in-memory fake and on SQLite.
#
# The port of the checks of crates/js-jobs/src/suite/compat.rs, run by the Rust suite runners
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs. One test per check and back end.
#
# Differences from the Rust tests: each check is also a test of its own here, where the Rust runners call
# every check through one macro; a failing check raises an Error that starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.compat import (
    unknown_fields_survive_every_rewrite,
    a_row_this_build_cannot_read_refuses_every_write,
    a_reserved_label_of_a_later_build_is_an_unknown_row,
    a_row_under_another_jobs_key_is_refused,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_unknown_fields_survive_every_rewrite_on_fake() raises:
    """On the in-memory fake, every operation that rewrites a row keeps the field a later build
    added, with a value and with none, and a new placement's allocation does not inherit the
    replaced one's. Catches a rewrite that drops a field a later build added, and a new
    allocation that inherits the one it replaced."""
    unknown_fields_survive_every_rewrite(FakeBackend(Flaw.NONE))


def test_unknown_fields_survive_every_rewrite_on_sqlite() raises:
    """On the SQLite store, every operation that rewrites a row keeps the field a later build
    added, with a value and with none, and a new placement's allocation does not inherit the
    replaced one's. Catches a rewrite that drops a field a later build added, and a new
    allocation that inherits the one it replaced."""
    unknown_fields_survive_every_rewrite(SqliteBackend())


def test_a_row_this_build_cannot_read_refuses_every_write_on_fake() raises:
    """On the in-memory fake, a job or allocation row this build cannot read refuses every write
    that reads it with that row's error and nothing is written. Catches a write that goes
    through a row it cannot read, and one that answers another error."""
    a_row_this_build_cannot_read_refuses_every_write(FakeBackend(Flaw.NONE))


def test_a_row_this_build_cannot_read_refuses_every_write_on_sqlite() raises:
    """On the SQLite store, a job or allocation row this build cannot read refuses every write
    that reads it with that row's error and nothing is written. Catches a write that goes
    through a row it cannot read, and one that answers another error."""
    a_row_this_build_cannot_read_refuses_every_write(SqliteBackend())


def test_a_reserved_label_of_a_later_build_is_an_unknown_row_on_fake() raises:
    """On the in-memory fake, a reserved label a later build sets makes the row an unknown row
    that a list skips and names while it lists the jobs around it. Catches a read that takes
    the row for something else, and a list that stops at the row or leaves it unnamed."""
    a_reserved_label_of_a_later_build_is_an_unknown_row(FakeBackend(Flaw.NONE))


def test_a_reserved_label_of_a_later_build_is_an_unknown_row_on_sqlite() raises:
    """On the SQLite store, a reserved label a later build sets makes the row an unknown row that
    a list skips and names while it lists the jobs around it. Catches a read that takes the
    row for something else, and a list that stops at the row or leaves it unnamed."""
    a_reserved_label_of_a_later_build_is_an_unknown_row(SqliteBackend())


def test_a_row_under_another_jobs_key_is_refused_on_fake() raises:
    """On the in-memory fake, a row stored under another job's key is refused by every read,
    list, sum and write that meets it. Catches a read, list, sum or write that takes a row for
    the job of the key it is under."""
    a_row_under_another_jobs_key_is_refused(FakeBackend(Flaw.NONE))


def test_a_row_under_another_jobs_key_is_refused_on_sqlite() raises:
    """On the SQLite store, a row stored under another job's key is refused by every read, list,
    sum and write that meets it. Catches a read, list, sum or write that takes a row for the
    job of the key it is under."""
    a_row_under_another_jobs_key_is_refused(SqliteBackend())


def main() raises:
    test_unknown_fields_survive_every_rewrite_on_fake()
    test_unknown_fields_survive_every_rewrite_on_sqlite()
    test_a_row_this_build_cannot_read_refuses_every_write_on_fake()
    test_a_row_this_build_cannot_read_refuses_every_write_on_sqlite()
    test_a_reserved_label_of_a_later_build_is_an_unknown_row_on_fake()
    test_a_reserved_label_of_a_later_build_is_an_unknown_row_on_sqlite()
    test_a_row_under_another_jobs_key_is_refused_on_fake()
    test_a_row_under_another_jobs_key_is_refused_on_sqlite()
    print("test_compat: PASS")
