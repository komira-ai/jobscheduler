# =============================================================================
# test_rows.mojo: the rows as bytes (rows.mojo) on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/src/suite/rows.rs: every check of the module runs on
# `FakeBackend(Flaw.NONE)` and on `SqliteBackend()`, one test per check and back end,
# so a failure names the check and the store.
#
# Differences from the Rust tests: Rust runs the whole suite in one test per back
# end (`run_job_store_suite`); here each check of the module is a test of its own.
# A check that fails raises an Error whose text starts with the check's name.
# The golden rows the checks read (`golden/job-before-results.bin`,
# `golden/job-before-network.bin`) are in the working directory of the test.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.rows import (
    a_row_with_unknown_tags_is_read_and_rewritten_intact,
    a_row_without_the_newest_tag_reads_with_defaults,
    a_row_with_a_higher_format_byte_is_unknown_not_missing,
    a_row_that_does_not_parse_is_corrupt,
    list_jobs_pages_in_key_order_and_filters_by_state,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_row_with_unknown_tags_is_read_and_rewritten_intact_on_fake() raises:
    """On the in-memory fake: A field this build does not know survives a read and a rewrite of a job row and of an allocation row.
    Catches a rewrite that drops a field a later build added."""
    a_row_with_unknown_tags_is_read_and_rewritten_intact(FakeBackend(Flaw.NONE))


def test_a_row_with_unknown_tags_is_read_and_rewritten_intact_on_sqlite() raises:
    """On the SQLite store: A field this build does not know survives a read and a rewrite of a job row and of an allocation row.
    Catches a rewrite that drops a field a later build added."""
    a_row_with_unknown_tags_is_read_and_rewritten_intact(SqliteBackend())


def test_a_row_without_the_newest_tag_reads_with_defaults_on_fake() raises:
    """On the in-memory fake: A row from before the newest fields reads with their defaults and moves like any other.
    Catches a missing field that reads as an error, or as something other than its default."""
    a_row_without_the_newest_tag_reads_with_defaults(FakeBackend(Flaw.NONE))


def test_a_row_without_the_newest_tag_reads_with_defaults_on_sqlite() raises:
    """On the SQLite store: A row from before the newest fields reads with their defaults and moves like any other.
    Catches a missing field that reads as an error, or as something other than its default."""
    a_row_without_the_newest_tag_reads_with_defaults(SqliteBackend())


def test_a_row_with_a_higher_format_byte_is_unknown_not_missing_on_fake() raises:
    """On the in-memory fake: A row with a later format byte, job state or allocation step is an unknown row: reads name it, the list skips it and says so, and an insert is refused.
    Catches a newer row taken as absent and written over, or read as something else."""
    a_row_with_a_higher_format_byte_is_unknown_not_missing(FakeBackend(Flaw.NONE))


def test_a_row_with_a_higher_format_byte_is_unknown_not_missing_on_sqlite() raises:
    """On the SQLite store: A row with a later format byte, job state or allocation step is an unknown row: reads name it, the list skips it and says so, and an insert is refused.
    Catches a newer row taken as absent and written over, or read as something else."""
    a_row_with_a_higher_format_byte_is_unknown_not_missing(SqliteBackend())


def test_a_row_that_does_not_parse_is_corrupt_on_fake() raises:
    """On the in-memory fake: A row that does not parse is refused by name by a read, a list, an insert and a sum of bookings.
    Catches a corrupt row that is skipped, taken as absent, or read as a default."""
    a_row_that_does_not_parse_is_corrupt(FakeBackend(Flaw.NONE))


def test_a_row_that_does_not_parse_is_corrupt_on_sqlite() raises:
    """On the SQLite store: A row that does not parse is refused by name by a read, a list, an insert and a sum of bookings.
    Catches a corrupt row that is skipped, taken as absent, or read as a default."""
    a_row_that_does_not_parse_is_corrupt(SqliteBackend())


def test_list_jobs_pages_in_key_order_and_filters_by_state_on_fake() raises:
    """On the in-memory fake: The pages of a list concatenate to every job once in key order, with and without a state filter, and the largest limit gives one page.
    Catches a list in commit order, a page that repeats or skips a job, or a filter that drops one."""
    list_jobs_pages_in_key_order_and_filters_by_state(FakeBackend(Flaw.NONE))


def test_list_jobs_pages_in_key_order_and_filters_by_state_on_sqlite() raises:
    """On the SQLite store: The pages of a list concatenate to every job once in key order, with and without a state filter, and the largest limit gives one page.
    Catches a list in commit order, a page that repeats or skips a job, or a filter that drops one."""
    list_jobs_pages_in_key_order_and_filters_by_state(SqliteBackend())


def main() raises:
    test_a_row_with_unknown_tags_is_read_and_rewritten_intact_on_fake()
    test_a_row_with_unknown_tags_is_read_and_rewritten_intact_on_sqlite()
    test_a_row_without_the_newest_tag_reads_with_defaults_on_fake()
    test_a_row_without_the_newest_tag_reads_with_defaults_on_sqlite()
    test_a_row_with_a_higher_format_byte_is_unknown_not_missing_on_fake()
    test_a_row_with_a_higher_format_byte_is_unknown_not_missing_on_sqlite()
    test_a_row_that_does_not_parse_is_corrupt_on_fake()
    test_a_row_that_does_not_parse_is_corrupt_on_sqlite()
    test_list_jobs_pages_in_key_order_and_filters_by_state_on_fake()
    test_list_jobs_pages_in_key_order_and_filters_by_state_on_sqlite()
    print("test_rows: PASS")
