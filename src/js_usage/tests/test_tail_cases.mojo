# =============================================================================
# test_tail_cases.mojo: the first eight tail counter scenarios on the fake and on SQLite.
#
# The port of the `tail_store_tests!` runs of crates/js-usage/tests/tail.rs
# (`on_fake` and `on_sqlite`): every scenario of `js_usage.tail_cases` once on the
# in-memory fake and once on a real SQLite file, each a test of its own named as
# the Rust test is. The scenarios name the defect each would catch.
#
# Differences from the Rust tests: Rust's macro makes a `#[test]` per scenario and
# per store; here one test runs its scenario on both stores in turn.
# =============================================================================

from js_usage.tail_cases import (
    every_counter_is_stored_in_its_own_row_and_read_back,
    tail_counter_deltas_from_two_writers_both_land,
    a_conflicting_write_is_retried_not_lost,
    a_write_beaten_on_every_try_waits_for_the_next_flush,
    tail_counters_with_other_bucket_edges_are_refused_and_not_misread,
    an_edges_row_that_does_not_read_refuses_the_set,
    counter_rows_with_no_edges_row_are_refused_and_left,
    a_newer_row_version_is_skipped_not_fatal,
)
from js_usage.testkit import FakeFactory, SqliteFactory


def test_every_counter_is_stored_in_its_own_row_and_read_back() raises:  # (ported)
    every_counter_is_stored_in_its_own_row_and_read_back(FakeFactory())
    every_counter_is_stored_in_its_own_row_and_read_back(SqliteFactory())


def test_tail_counter_deltas_from_two_writers_both_land() raises:  # (ported)
    tail_counter_deltas_from_two_writers_both_land(FakeFactory())
    tail_counter_deltas_from_two_writers_both_land(SqliteFactory())


def test_a_conflicting_write_is_retried_not_lost() raises:  # (ported)
    a_conflicting_write_is_retried_not_lost(FakeFactory())
    a_conflicting_write_is_retried_not_lost(SqliteFactory())


def test_a_write_beaten_on_every_try_waits_for_the_next_flush() raises:  # (ported)
    a_write_beaten_on_every_try_waits_for_the_next_flush(FakeFactory())
    a_write_beaten_on_every_try_waits_for_the_next_flush(SqliteFactory())


def test_tail_counters_with_other_bucket_edges_are_refused_and_not_misread() raises:  # (ported)
    tail_counters_with_other_bucket_edges_are_refused_and_not_misread(FakeFactory())
    tail_counters_with_other_bucket_edges_are_refused_and_not_misread(SqliteFactory())


def test_an_edges_row_that_does_not_read_refuses_the_set() raises:  # (ported)
    an_edges_row_that_does_not_read_refuses_the_set(FakeFactory())
    an_edges_row_that_does_not_read_refuses_the_set(SqliteFactory())


def test_counter_rows_with_no_edges_row_are_refused_and_left() raises:  # (ported)
    counter_rows_with_no_edges_row_are_refused_and_left(FakeFactory())
    counter_rows_with_no_edges_row_are_refused_and_left(SqliteFactory())


def test_a_newer_row_version_is_skipped_not_fatal() raises:  # (ported)
    a_newer_row_version_is_skipped_not_fatal(FakeFactory())
    a_newer_row_version_is_skipped_not_fatal(SqliteFactory())



def main() raises:
    test_every_counter_is_stored_in_its_own_row_and_read_back()
    test_tail_counter_deltas_from_two_writers_both_land()
    test_a_conflicting_write_is_retried_not_lost()
    test_a_write_beaten_on_every_try_waits_for_the_next_flush()
    test_tail_counters_with_other_bucket_edges_are_refused_and_not_misread()
    test_an_edges_row_that_does_not_read_refuses_the_set()
    test_counter_rows_with_no_edges_row_are_refused_and_left()
    test_a_newer_row_version_is_skipped_not_fatal()
    print("test_tail_case: PASS")
