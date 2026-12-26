# =============================================================================
# test_bounded.mojo: every check of bounded of the job store suite, on the in-memory fake
# and on SQLite.
#
# The runner side of crates/js-jobs/src/suite/bounded.rs: the Rust runners
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs call every
# check of the suite on the correct fake and on SQLite; here one test per check and
# back end, so a failure names its check.
#
# Differences from the Rust tests: the Rust runners call the whole suite in one test;
# these run the checks of one module each. Time is the rig's manual clock; no test
# sleeps.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.bounded import (
    a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds,
    a_forgotten_host_takes_its_reservation_row_with_it,
    a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store,
    the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds_on_fake() raises:
    """On the in-memory fake, a backlog of finished rows past their windows
    drains at a fixed rate a tick in commits no wider than a page of rows.
    Catches a sweep that takes one page a tick from the start, one that
    takes every due row in one tick, and one that commits a whole tick's
    pages at once.
    """
    a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds(FakeBackend(Flaw.NONE))


def test_a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds_on_sqlite() raises:
    """On SQLite, a backlog of finished rows past their windows drains at a
    fixed rate a tick in commits no wider than a page of rows. Catches a
    sweep that takes one page a tick from the start, one that takes every
    due row in one tick, and one that commits a whole tick's pages at once.
    """
    a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds(SqliteBackend())


def test_a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store_on_fake() raises:
    """On the in-memory fake, a start reads the live rows and no finished one,
    and a store an older build kept is passed over once and then not again.
    Catches a start that reads the history the windows keep, and a store an
    old build kept that is never passed over or passed over at every tick.
    """
    a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store(FakeBackend(Flaw.NONE))


def test_a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store_on_sqlite() raises:
    """On SQLite, a start reads the live rows and no finished one, and a store
    an older build kept is passed over once and then not again. Catches a
    start that reads the history the windows keep, and a store an old build
    kept that is never passed over or passed over at every tick.
    """
    a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store(SqliteBackend())


def test_the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end_on_fake() raises:
    """On the in-memory fake, the pass over an old store goes a few pages a
    tick to its end and writes the layout row only when done. Catches a pass
    that reads the tables in one tick, one that starts over at each tick,
    and one that marks the store before it has passed over all of it.
    """
    the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end(FakeBackend(Flaw.NONE))


def test_the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end_on_sqlite() raises:
    """On SQLite, the pass over an old store goes a few pages a tick to its end
    and writes the layout row only when done. Catches a pass that reads the
    tables in one tick, one that starts over at each tick, and one that
    marks the store before it has passed over all of it.
    """
    the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end(SqliteBackend())


def test_a_forgotten_host_takes_its_reservation_row_with_it_on_fake() raises:
    """On the in-memory fake, a host forgotten by any of the three ways takes
    its reservation row with it and a kept host keeps its own. Catches a
    reservation row that outlives its host, one row for every host that ever
    came and went.
    """
    a_forgotten_host_takes_its_reservation_row_with_it(FakeBackend(Flaw.NONE))


def test_a_forgotten_host_takes_its_reservation_row_with_it_on_sqlite() raises:
    """On SQLite, a host forgotten by any of the three ways takes its
    reservation row with it and a kept host keeps its own. Catches a
    reservation row that outlives its host, one row for every host that ever
    came and went.
    """
    a_forgotten_host_takes_its_reservation_row_with_it(SqliteBackend())


def main() raises:
    """Runs every test of the file and prints `test_bounded: PASS`."""
    test_a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds_on_fake()
    test_a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds_on_sqlite()
    test_a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store_on_fake()
    test_a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store_on_sqlite()
    test_the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end_on_fake()
    test_the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end_on_sqlite()
    test_a_forgotten_host_takes_its_reservation_row_with_it_on_fake()
    test_a_forgotten_host_takes_its_reservation_row_with_it_on_sqlite()
    print("test_bounded: PASS")
