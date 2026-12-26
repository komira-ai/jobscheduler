# =============================================================================
# test_boot.mojo: every check of boot.mojo, the port of the suite
# module crates/js-jobs/src/suite/boot.rs, on the correct in-memory fake and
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
from js_jobs_suite.boot import (
    a_boot_raise_that_other_writers_beat_reads_each_row_again_alone,
    a_boot_raise_wider_than_a_batch_takes_a_batch_per_group,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_boot_raise_that_other_writers_beat_reads_each_row_again_alone_on_fake() raises:
    """a_boot_raise_that_other_writers_beat_reads_each_row_again_alone
    passes on the correct in-memory fake: a boot raise that four rows of
    another writer beat reads each row again alone, decides each on what
    it holds now and leaves the other writer's changes standing. Catches
    a raise that refuses or starts over when one row changes under it,
    one that overwrites the other writer's change, and one that raises a
    row it did not read again."""
    a_boot_raise_that_other_writers_beat_reads_each_row_again_alone(FakeBackend(Flaw.NONE))


def test_a_boot_raise_that_other_writers_beat_reads_each_row_again_alone_on_sqlite() raises:
    """a_boot_raise_that_other_writers_beat_reads_each_row_again_alone
    passes on the SQLite store: a boot raise that four rows of another
    writer beat reads each row again alone, decides each on what it
    holds now and leaves the other writer's changes standing. Catches a
    raise that refuses or starts over when one row changes under it, one
    that overwrites the other writer's change, and one that raises a row
    it did not read again."""
    a_boot_raise_that_other_writers_beat_reads_each_row_again_alone(SqliteBackend())


def test_a_boot_raise_wider_than_a_batch_takes_a_batch_per_group_on_fake() raises:
    """a_boot_raise_wider_than_a_batch_takes_a_batch_per_group passes on
    the correct in-memory fake: a boot raise of more rows than one store
    batch carries commits a transaction a row, one store batch per group
    of rows, and raises every one. Catches a raise that sends one batch
    of every waiting job, and one that commits a row a round trip."""
    a_boot_raise_wider_than_a_batch_takes_a_batch_per_group(FakeBackend(Flaw.NONE))


def test_a_boot_raise_wider_than_a_batch_takes_a_batch_per_group_on_sqlite() raises:
    """a_boot_raise_wider_than_a_batch_takes_a_batch_per_group passes on
    the SQLite store: a boot raise of more rows than one store batch
    carries commits a transaction a row, one store batch per group of
    rows, and raises every one. Catches a raise that sends one batch of
    every waiting job, and one that commits a row a round trip."""
    a_boot_raise_wider_than_a_batch_takes_a_batch_per_group(SqliteBackend())


def main() raises:
    test_a_boot_raise_that_other_writers_beat_reads_each_row_again_alone_on_fake()
    test_a_boot_raise_that_other_writers_beat_reads_each_row_again_alone_on_sqlite()
    test_a_boot_raise_wider_than_a_batch_takes_a_batch_per_group_on_fake()
    test_a_boot_raise_wider_than_a_batch_takes_a_batch_per_group_on_sqlite()
    print("test_boot: PASS")
