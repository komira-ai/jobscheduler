# =============================================================================
# test_paging.mojo: the checks of the job store suite's paging module, each on the
# in-memory store and on the SQLite store.
#
# The ported runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs, which run every check of
# crates/js-jobs/src/suite/paging.rs through `job_store_tests!`, as one test per check and
# back end so that a failure names its check and its store.
#
# Differences from the Rust tests: Rust's macro runs every check of every suite
# file on each store in one test binary; here the checks of this module have a
# file of their own. The SQLite store gets a directory of its own for every check
# (src/js_jobs_suite/js_jobs_suite/sqlite_backend.mojo). A failing check raises
# an `Error` whose text starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.paging import (
    list_jobs_walks_past_pages_with_nothing_to_show,
    list_jobs_is_capped_at_max_page,
    list_jobs_follows_rows_that_change_between_pages,
)


def test_list_jobs_walks_past_pages_with_nothing_to_show_on_fake() raises:
    """On the in-memory store, an empty table is one empty page, a page with no
    job that passes the filter or only rows a later build wrote still leads
    on to the next page, a limit of one walks every job, and a limit equal
    to the table holds it all in one page while one less needs a second.
    Catches a list that ends at a page with nothing to show, one that drops
    the rows a later build wrote without naming them, and an off-by-one at
    the table's size."""
    list_jobs_walks_past_pages_with_nothing_to_show(FakeBackend(Flaw.NONE))


def test_list_jobs_walks_past_pages_with_nothing_to_show_on_sqlite() raises:
    """On the SQLite store, an empty table is one empty page, a page with no
    job that passes the filter or only rows a later build wrote still leads
    on to the next page, a limit of one walks every job, and a limit equal
    to the table holds it all in one page while one less needs a second.
    Catches a list that ends at a page with nothing to show, one that drops
    the rows a later build wrote without naming them, and an off-by-one at
    the table's size."""
    list_jobs_walks_past_pages_with_nothing_to_show(SqliteBackend())


def test_list_jobs_is_capped_at_max_page_on_fake() raises:
    """On the in-memory store, a page never holds more than MAX_PAGE rows
    whatever limit is asked for. Catches a page that grows with the limit
    asked for, and a list that ends at the cap instead of leading on with a
    token."""
    list_jobs_is_capped_at_max_page(FakeBackend(Flaw.NONE))


def test_list_jobs_is_capped_at_max_page_on_sqlite() raises:
    """On the SQLite store, a page never holds more than MAX_PAGE rows whatever
    limit is asked for. Catches a page that grows with the limit asked for,
    and a list that ends at the cap instead of leading on with a token."""
    list_jobs_is_capped_at_max_page(SqliteBackend())


def test_list_jobs_follows_rows_that_change_between_pages_on_fake() raises:
    """On the in-memory store, rows that change between pages are followed as
    the store's scan promises: a job recorded behind the token is not
    returned, one ahead of it is, one deleted ahead of it is not, one
    changed ahead of it shows its new state, and no job is returned twice.
    Catches a walk that returns a row behind its token or twice, one that
    lists a row deleted since the first page, and one that shows a changed
    row in its old state."""
    list_jobs_follows_rows_that_change_between_pages(FakeBackend(Flaw.NONE))


def test_list_jobs_follows_rows_that_change_between_pages_on_sqlite() raises:
    """On the SQLite store, rows that change between pages are followed as the
    store's scan promises: a job recorded behind the token is not returned,
    one ahead of it is, one deleted ahead of it is not, one changed ahead of
    it shows its new state, and no job is returned twice. Catches a walk
    that returns a row behind its token or twice, one that lists a row
    deleted since the first page, and one that shows a changed row in its
    old state."""
    list_jobs_follows_rows_that_change_between_pages(SqliteBackend())


def main() raises:
    test_list_jobs_walks_past_pages_with_nothing_to_show_on_fake()
    test_list_jobs_walks_past_pages_with_nothing_to_show_on_sqlite()
    test_list_jobs_is_capped_at_max_page_on_fake()
    test_list_jobs_is_capped_at_max_page_on_sqlite()
    test_list_jobs_follows_rows_that_change_between_pages_on_fake()
    test_list_jobs_follows_rows_that_change_between_pages_on_sqlite()
    print("test_paging: PASS")
