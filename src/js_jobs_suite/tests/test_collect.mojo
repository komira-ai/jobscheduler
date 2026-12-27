# =============================================================================
# test_collect.mojo: the checks of crates/js-jobs/src/suite/collect.rs on the in-memory fake and on SQLite.
#
# The port of the checks of crates/js-jobs/src/suite/collect.rs, run by the Rust suite runners
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs. One test per check and back end.
#
# Differences from the Rust tests: each check is also a test of its own here, where the Rust runners call
# every check through one macro; a failing check raises an Error that starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.collect import (
    the_tick_deletes_only_freed_allocations_past_their_window,
    a_backlog_of_freed_allocations_clears_over_several_ticks,
    a_collection_that_loses_to_a_placement_keeps_the_booking,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_the_tick_deletes_only_freed_allocations_past_their_window_on_fake() raises:
    """On the in-memory fake, the tick deletes freed allocation rows exactly when the store's
    allocation retention has passed since their free, and keeps booked, releasing, unreadable
    and recently freed rows and the usage history. Catches a collection that deletes a row
    inside the window, one that keeps a row past it, one that deletes a row that is not freed
    or cannot be read, and one that touches the history."""
    the_tick_deletes_only_freed_allocations_past_their_window(FakeBackend(Flaw.NONE))


def test_the_tick_deletes_only_freed_allocations_past_their_window_on_sqlite() raises:
    """On the SQLite store, the tick deletes freed allocation rows exactly when the store's
    allocation retention has passed since their free, and keeps booked, releasing, unreadable
    and recently freed rows and the usage history. Catches a collection that deletes a row
    inside the window, one that keeps a row past it, one that deletes a row that is not freed
    or cannot be read, and one that touches the history."""
    the_tick_deletes_only_freed_allocations_past_their_window(SqliteBackend())


def test_a_backlog_of_freed_allocations_clears_over_several_ticks_on_fake() raises:
    """On the in-memory fake, a backlog of freed rows larger than a tick's batches clears over
    several ticks, one commit a batch, and a tick with nothing to collect commits nothing.
    Catches a tick that deletes more than its batches, one that commits a batch in several
    transactions, one that stops short of the backlog, and a tick that commits with nothing to
    do."""
    a_backlog_of_freed_allocations_clears_over_several_ticks(FakeBackend(Flaw.NONE))


def test_a_backlog_of_freed_allocations_clears_over_several_ticks_on_sqlite() raises:
    """On the SQLite store, a backlog of freed rows larger than a tick's batches clears over
    several ticks, one commit a batch, and a tick with nothing to collect commits nothing.
    Catches a tick that deletes more than its batches, one that commits a batch in several
    transactions, one that stops short of the backlog, and a tick that commits with nothing to
    do."""
    a_backlog_of_freed_allocations_clears_over_several_ticks(SqliteBackend())


def test_a_collection_that_loses_to_a_placement_keeps_the_booking_on_fake() raises:
    """On the in-memory fake, a collection that loses to a placement of the same job deletes
    nothing, and the next tick deletes the freed rows and not the booking. Catches a
    collection that deletes a row a placement took back, and one that deletes the rest of the
    batch it lost."""
    a_collection_that_loses_to_a_placement_keeps_the_booking(FakeBackend(Flaw.NONE))


def test_a_collection_that_loses_to_a_placement_keeps_the_booking_on_sqlite() raises:
    """On the SQLite store, a collection that loses to a placement of the same job deletes
    nothing, and the next tick deletes the freed rows and not the booking. Catches a
    collection that deletes a row a placement took back, and one that deletes the rest of the
    batch it lost."""
    a_collection_that_loses_to_a_placement_keeps_the_booking(SqliteBackend())


def main() raises:
    test_the_tick_deletes_only_freed_allocations_past_their_window_on_fake()
    test_the_tick_deletes_only_freed_allocations_past_their_window_on_sqlite()
    test_a_backlog_of_freed_allocations_clears_over_several_ticks_on_fake()
    test_a_backlog_of_freed_allocations_clears_over_several_ticks_on_sqlite()
    test_a_collection_that_loses_to_a_placement_keeps_the_booking_on_fake()
    test_a_collection_that_loses_to_a_placement_keeps_the_booking_on_sqlite()
    print("test_collect: PASS")
