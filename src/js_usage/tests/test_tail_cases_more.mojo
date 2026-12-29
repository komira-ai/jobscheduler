# =============================================================================
# test_tail_cases_more.mojo: the last eight tail counter scenarios on the fake and on SQLite.
#
# The port of the `tail_store_tests!` runs of crates/js-usage/tests/tail.rs
# (`on_fake` and `on_sqlite`): every scenario of `js_usage.tail_cases_more` once on the
# in-memory fake and once on a real SQLite file, each a test of its own named as
# the Rust test is. The scenarios name the defect each would catch.
#
# Differences from the Rust tests: Rust's macro makes a `#[test]` per scenario and
# per store; here one test runs its scenario on both stores in turn.
# =============================================================================

from js_usage.tail_cases_more import (
    a_store_that_cannot_be_written_costs_counters_only,
    a_flush_with_nothing_waiting_writes_nothing,
    stored_counters_saturate,
    a_flush_waits_for_one_under_way_and_writes_what_it_put_back,
    counts_added_during_a_write_wait_for_the_next_flush,
    a_conflict_on_one_row_leaves_no_part_of_a_delta_written,
    edges_written_between_a_read_and_a_write_refuse_it,
    tail_rows_leave_the_node_and_profile_rows_as_they_read,
)
from js_usage.testkit import FakeFactory, SqliteFactory


def test_a_store_that_cannot_be_written_costs_counters_only() raises:  # (ported)
    a_store_that_cannot_be_written_costs_counters_only(FakeFactory())
    a_store_that_cannot_be_written_costs_counters_only(SqliteFactory())


def test_a_flush_with_nothing_waiting_writes_nothing() raises:  # (ported)
    a_flush_with_nothing_waiting_writes_nothing(FakeFactory())
    a_flush_with_nothing_waiting_writes_nothing(SqliteFactory())


def test_stored_counters_saturate() raises:  # (ported)
    stored_counters_saturate(FakeFactory())
    stored_counters_saturate(SqliteFactory())


def test_a_flush_waits_for_one_under_way_and_writes_what_it_put_back() raises:  # (ported)
    a_flush_waits_for_one_under_way_and_writes_what_it_put_back(FakeFactory())
    a_flush_waits_for_one_under_way_and_writes_what_it_put_back(SqliteFactory())


def test_counts_added_during_a_write_wait_for_the_next_flush() raises:  # (ported)
    counts_added_during_a_write_wait_for_the_next_flush(FakeFactory())
    counts_added_during_a_write_wait_for_the_next_flush(SqliteFactory())


def test_a_conflict_on_one_row_leaves_no_part_of_a_delta_written() raises:  # (ported)
    a_conflict_on_one_row_leaves_no_part_of_a_delta_written(FakeFactory())
    a_conflict_on_one_row_leaves_no_part_of_a_delta_written(SqliteFactory())


def test_edges_written_between_a_read_and_a_write_refuse_it() raises:  # (ported)
    edges_written_between_a_read_and_a_write_refuse_it(FakeFactory())
    edges_written_between_a_read_and_a_write_refuse_it(SqliteFactory())


def test_tail_rows_leave_the_node_and_profile_rows_as_they_read() raises:  # (ported)
    tail_rows_leave_the_node_and_profile_rows_as_they_read(FakeFactory())
    tail_rows_leave_the_node_and_profile_rows_as_they_read(SqliteFactory())



def main() raises:
    test_a_store_that_cannot_be_written_costs_counters_only()
    test_a_flush_with_nothing_waiting_writes_nothing()
    test_stored_counters_saturate()
    test_a_flush_waits_for_one_under_way_and_writes_what_it_put_back()
    test_counts_added_during_a_write_wait_for_the_next_flush()
    test_a_conflict_on_one_row_leaves_no_part_of_a_delta_written()
    test_edges_written_between_a_read_and_a_write_refuse_it()
    test_tail_rows_leave_the_node_and_profile_rows_as_they_read()
    print("test_tail_cases_mor: PASS")
