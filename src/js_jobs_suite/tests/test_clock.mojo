# =============================================================================
# test_clock.mojo: the checks of crates/js-jobs/src/suite/clock.rs on the in-memory fake and on SQLite.
#
# The port of the checks of crates/js-jobs/src/suite/clock.rs, run by the Rust suite runners
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs. One test per check and back end.
#
# Differences from the Rust tests: each check is also a test of its own here, where the Rust runners call
# every check through one macro; a failing check raises an Error that starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.clock import (
    every_time_is_the_store_clock_at_its_step,
    every_supported_end_is_stored_with_its_time_and_release,
    nothing_is_written_when_the_store_clock_cannot_be_read,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_every_time_is_the_store_clock_at_its_step_on_fake() raises:
    """On the in-memory fake, through a job's whole life each time a step sets is the store's
    clock at that step and nothing else in the record moves. Catches a time taken from
    anywhere but the store's clock at its step, and a step that moves a field it does not set."""
    every_time_is_the_store_clock_at_its_step(FakeBackend(Flaw.NONE))


def test_every_time_is_the_store_clock_at_its_step_on_sqlite() raises:
    """On the SQLite store, through a job's whole life each time a step sets is the store's clock
    at that step and nothing else in the record moves. Catches a time taken from anywhere but
    the store's clock at its step, and a step that moves a field it does not set."""
    every_time_is_the_store_clock_at_its_step(SqliteBackend())


def test_every_supported_end_is_stored_with_its_time_and_release_on_fake() raises:
    """On the in-memory fake, every end the design names, from every state it may follow, is
    stored with its time, result, retention end and allocation release, and the ended job
    refuses every further move. Catches an end that stores a wrong time, result, retention or
    release, and an ended job that moves again."""
    every_supported_end_is_stored_with_its_time_and_release(FakeBackend(Flaw.NONE))


def test_every_supported_end_is_stored_with_its_time_and_release_on_sqlite() raises:
    """On the SQLite store, every end the design names, from every state it may follow, is stored
    with its time, result, retention end and allocation release, and the ended job refuses
    every further move. Catches an end that stores a wrong time, result, retention or release,
    and an ended job that moves again."""
    every_supported_end_is_stored_with_its_time_and_release(SqliteBackend())


def test_nothing_is_written_when_the_store_clock_cannot_be_read_on_fake() raises:
    """On the in-memory fake, with the store's clock unreadable every operation that stamps or
    judges a time fails with the store's error and writes nothing, and each succeeds once the
    clock reads again. Catches an operation that stamps a time it did not read, and one that
    commits before it reads the clock."""
    nothing_is_written_when_the_store_clock_cannot_be_read(FakeBackend(Flaw.NONE))


def test_nothing_is_written_when_the_store_clock_cannot_be_read_on_sqlite() raises:
    """On the SQLite store, with the store's clock unreadable every operation that stamps or
    judges a time fails with the store's error and writes nothing, and each succeeds once the
    clock reads again. Catches an operation that stamps a time it did not read, and one that
    commits before it reads the clock."""
    nothing_is_written_when_the_store_clock_cannot_be_read(SqliteBackend())


def main() raises:
    test_every_time_is_the_store_clock_at_its_step_on_fake()
    test_every_time_is_the_store_clock_at_its_step_on_sqlite()
    test_every_supported_end_is_stored_with_its_time_and_release_on_fake()
    test_every_supported_end_is_stored_with_its_time_and_release_on_sqlite()
    test_nothing_is_written_when_the_store_clock_cannot_be_read_on_fake()
    test_nothing_is_written_when_the_store_clock_cannot_be_read_on_sqlite()
    print("test_clock: PASS")
