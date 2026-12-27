# =============================================================================
# test_silence.mojo: the checks of silence.mojo (the port of
# crates/js-jobs/src/suite/silence.rs) run on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run every check of the suite; here each
# check of this module is one test per back end, so a failure names its check.
#
# Differences from the Rust tests: a check that fails raises an `Error` that the
# test lets out, so the runner shows the check's message.
# =============================================================================

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.silence import (
    forget_silent_nodes_deletes_only_the_rows_that_hold_nothing,
    forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding,
    live_nodes_reusing_takes_only_rows_at_the_stored_version,
    nodes_lists_every_readable_row_heard_or_not,
)
from js_state import Flaw
from js_state_conformance import FakeBackend


def test_nodes_lists_every_readable_row_heard_or_not_on_fake() raises:
    """On the in-memory fake, nodes lists every readable row in host order,
    heard lately or long silent, with the store's time, leaves out a row it
    cannot read, and fails with the store's clock. Catches a list that drops
    a silent row (as the live list does), one that fails on a row it cannot
    read, and one that reads no clock."""
    nodes_lists_every_readable_row_heard_or_not(FakeBackend(Flaw.NONE))


def test_nodes_lists_every_readable_row_heard_or_not_on_sqlite() raises:
    """On the SQLite store, nodes lists every readable row in host order, heard
    lately or long silent, with the store's time, leaves out a row it cannot
    read, and fails with the store's clock. Catches a list that drops a
    silent row (as the live list does), one that fails on a row it cannot
    read, and one that reads no clock."""
    nodes_lists_every_readable_row_heard_or_not(SqliteBackend())


def test_forget_silent_nodes_deletes_only_the_rows_that_hold_nothing_on_fake() raises:
    """On the in-memory fake, forget_silent_nodes deletes only the silent rows
    of hosts that hold nothing, in host order, keeping a row heard exactly
    the time ago and rows with a live allocation, a taint row, a tainted
    binding, a cordon or a scale-down mark. Catches a forget that deletes a
    row the host still holds something under, one that keeps a row that
    holds nothing, and one that counts a freed allocation or an untainted
    binding as held."""
    forget_silent_nodes_deletes_only_the_rows_that_hold_nothing(FakeBackend(Flaw.NONE))


def test_forget_silent_nodes_deletes_only_the_rows_that_hold_nothing_on_sqlite() raises:
    """On the SQLite store, forget_silent_nodes deletes only the silent rows of
    hosts that hold nothing, in host order, keeping a row heard exactly the
    time ago and rows with a live allocation, a taint row, a tainted
    binding, a cordon or a scale-down mark. Catches a forget that deletes a
    row the host still holds something under, one that keeps a row that
    holds nothing, and one that counts a freed allocation or an untainted
    binding as held."""
    forget_silent_nodes_deletes_only_the_rows_that_hold_nothing(SqliteBackend())


def test_forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding_on_fake() raises:
    """On the in-memory fake, forget_silent_nodes keeps a row a beat moved or
    another server deleted between the scan and the delete, answers the
    store's error for a failed commit or clock, and keeps the row of a host
    whose binding cannot be read while forgetting the next silent host.
    Catches a forget that deletes a row a beat has just refreshed, one that
    reports a row it did not delete, one that forgets a host whose binding
    it cannot read, and one that one unreadable row stops for every other
    host."""
    forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding(FakeBackend(Flaw.NONE))


def test_forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding_on_sqlite() raises:
    """On the SQLite store, forget_silent_nodes keeps a row a beat moved or
    another server deleted between the scan and the delete, answers the
    store's error for a failed commit or clock, and keeps the row of a host
    whose binding cannot be read while forgetting the next silent host.
    Catches a forget that deletes a row a beat has just refreshed, one that
    reports a row it did not delete, one that forgets a host whose binding
    it cannot read, and one that one unreadable row stops for every other
    host."""
    forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding(SqliteBackend())


def test_live_nodes_reusing_takes_only_rows_at_the_stored_version_on_fake() raises:
    """On the in-memory fake, live_nodes_reusing hands back a given row only at
    the version the store still holds, the stored row otherwise, and judges
    liveness afresh. Catches a reuse that hands back a row written over
    since, and one that keeps a silent host live."""
    live_nodes_reusing_takes_only_rows_at_the_stored_version(FakeBackend(Flaw.NONE))


def test_live_nodes_reusing_takes_only_rows_at_the_stored_version_on_sqlite() raises:
    """On the SQLite store, live_nodes_reusing hands back a given row only at
    the version the store still holds, the stored row otherwise, and judges
    liveness afresh. Catches a reuse that hands back a row written over
    since, and one that keeps a silent host live."""
    live_nodes_reusing_takes_only_rows_at_the_stored_version(SqliteBackend())


def main() raises:
    test_nodes_lists_every_readable_row_heard_or_not_on_fake()
    test_nodes_lists_every_readable_row_heard_or_not_on_sqlite()
    test_forget_silent_nodes_deletes_only_the_rows_that_hold_nothing_on_fake()
    test_forget_silent_nodes_deletes_only_the_rows_that_hold_nothing_on_sqlite()
    test_forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding_on_fake()
    test_forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding_on_sqlite()
    test_live_nodes_reusing_takes_only_rows_at_the_stored_version_on_fake()
    test_live_nodes_reusing_takes_only_rows_at_the_stored_version_on_sqlite()
    print("test_silence: PASS")
