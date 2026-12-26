# =============================================================================
# test_claimed.mojo: the checks of crates/js-jobs/src/suite/claimed.rs on the in-memory fake and on SQLite.
#
# The port of the checks of crates/js-jobs/src/suite/claimed.rs, run by the Rust suite runners
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs. One test per check and back end.
#
# Differences from the Rust tests: each check is also a test of its own here, where the Rust runners call
# every check through one macro; a failing check raises an Error that starts with the check's name.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.claimed_a import (
    a_claimed_placement_books_only_what_the_host_has_room_for,
    a_claimed_placement_refuses_a_host_placed_on_since_its_picture,
    a_whole_host_and_a_share_exclude_each_other_in_the_placement,
    a_job_another_writer_placed_is_not_placed_again,
)
from js_jobs_suite.claimed_b import (
    a_claimed_placement_moves_the_hosts_reservation_row,
    a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host,
    a_claimed_placement_deletes_the_marked_jobs_mark,
    a_claimed_placement_calls_the_store_only_through_its_transaction,
    a_claimed_placement_of_a_missing_job_is_stale,
    a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read,
    a_requeued_job_is_placed_again_over_its_freed_allocation,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_claimed_placement_books_only_what_the_host_has_room_for_on_fake() raises:
    """On the in-memory fake, a claimed placement books only what the host has room for: two
    shares fit, the third is HostFull with its job still queued and nothing written, another
    host and a placement with no capacity are not held to it, and a free gives the room back.
    Catches a placement that books past the capacity on a stale picture, a refusal that still
    moves the job, and room that a free does not give back."""
    a_claimed_placement_books_only_what_the_host_has_room_for(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_books_only_what_the_host_has_room_for_on_sqlite() raises:
    """On the SQLite store, a claimed placement books only what the host has room for: two shares
    fit, the third is HostFull with its job still queued and nothing written, another host and
    a placement with no capacity are not held to it, and a free gives the room back. Catches a
    placement that books past the capacity on a stale picture, a refusal that still moves the
    job, and room that a free does not give back."""
    a_claimed_placement_books_only_what_the_host_has_room_for(SqliteBackend())


def test_a_claimed_placement_refuses_a_host_placed_on_since_its_picture_on_fake() raises:
    """On the in-memory fake, a claimed placement given the picture it was decided on is refused
    as HostMoved when the host holds a live allocation the picture misses, with or without a
    capacity, and books once that allocation is freed. Catches a picture the store does not
    check, one checked only beside a capacity, and a freed allocation counted against it."""
    a_claimed_placement_refuses_a_host_placed_on_since_its_picture(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_refuses_a_host_placed_on_since_its_picture_on_sqlite() raises:
    """On the SQLite store, a claimed placement given the picture it was decided on is refused as
    HostMoved when the host holds a live allocation the picture misses, with or without a
    capacity, and books once that allocation is freed. Catches a picture the store does not
    check, one checked only beside a capacity, and a freed allocation counted against it."""
    a_claimed_placement_refuses_a_host_placed_on_since_its_picture(SqliteBackend())


def test_a_whole_host_and_a_share_exclude_each_other_in_the_placement_on_fake() raises:
    """On the in-memory fake, a whole host books only a host nothing is live on, and a share only
    a host no allocation books whole. Catches a whole-host placement beside a share, and a
    share beside a whole host."""
    a_whole_host_and_a_share_exclude_each_other_in_the_placement(FakeBackend(Flaw.NONE))


def test_a_whole_host_and_a_share_exclude_each_other_in_the_placement_on_sqlite() raises:
    """On the SQLite store, a whole host books only a host nothing is live on, and a share only a
    host no allocation books whole. Catches a whole-host placement beside a share, and a share
    beside a whole host."""
    a_whole_host_and_a_share_exclude_each_other_in_the_placement(SqliteBackend())


def test_a_job_another_writer_placed_is_not_placed_again_on_fake() raises:
    """On the in-memory fake, a job another writer placed between this writer's read and its
    placement is answered as no longer queued, writes nothing, and stays where the first
    placement put it. Catches a job placed on two hosts and a second placement that overwrites
    the first."""
    a_job_another_writer_placed_is_not_placed_again(FakeBackend(Flaw.NONE))


def test_a_job_another_writer_placed_is_not_placed_again_on_sqlite() raises:
    """On the SQLite store, a job another writer placed between this writer's read and its
    placement is answered as no longer queued, writes nothing, and stays where the first
    placement put it. Catches a job placed on two hosts and a second placement that overwrites
    the first."""
    a_job_another_writer_placed_is_not_placed_again(SqliteBackend())


def test_a_claimed_placement_moves_the_hosts_reservation_row_on_fake() raises:
    """On the in-memory fake, a claimed placement writes the host's reservation row with the
    allocation's id, every placement on the host moves it, and a placement on another host
    does not. Catches a placement that leaves the reservation row alone."""
    a_claimed_placement_moves_the_hosts_reservation_row(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_moves_the_hosts_reservation_row_on_sqlite() raises:
    """On the SQLite store, a claimed placement writes the host's reservation row with the
    allocation's id, every placement on the host moves it, and a placement on another host
    does not. Catches a placement that leaves the reservation row alone."""
    a_claimed_placement_moves_the_hosts_reservation_row(SqliteBackend())


def test_a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host_on_fake() raises:
    """On the in-memory fake, a claimed placement reads the host's reservation row before it
    reads the host's allocations. Catches a sum taken before the row is locked."""
    a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host_on_sqlite() raises:
    """On the SQLite store, a claimed placement reads the host's reservation row before it reads
    the host's allocations. Catches a sum taken before the row is locked."""
    a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host(SqliteBackend())


def test_a_claimed_placement_deletes_the_marked_jobs_mark_on_fake() raises:
    """On the in-memory fake, a claimed placement of a marked job deletes the job's mark in its
    own transaction. Catches a claimed placement that leaves the mark of the job it placed
    behind."""
    a_claimed_placement_deletes_the_marked_jobs_mark(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_deletes_the_marked_jobs_mark_on_sqlite() raises:
    """On the SQLite store, a claimed placement of a marked job deletes the job's mark in its own
    transaction. Catches a claimed placement that leaves the mark of the job it placed behind."""
    a_claimed_placement_deletes_the_marked_jobs_mark(SqliteBackend())


def test_a_claimed_placement_calls_the_store_only_through_its_transaction_on_fake() raises:
    """On the in-memory fake, a claimed placement makes no call on the store itself while its
    decision runs. Catches a decision that reads the store's time (or anything else) on the
    store instead of through its transaction."""
    a_claimed_placement_calls_the_store_only_through_its_transaction(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_calls_the_store_only_through_its_transaction_on_sqlite() raises:
    """On the SQLite store, a claimed placement makes no call on the store itself while its
    decision runs. Catches a decision that reads the store's time (or anything else) on the
    store instead of through its transaction."""
    a_claimed_placement_calls_the_store_only_through_its_transaction(SqliteBackend())


def test_a_claimed_placement_of_a_missing_job_is_stale_on_fake() raises:
    """On the in-memory fake, a claimed placement of a job that does not exist answers Stale and
    writes nothing. Catches a placement of a missing job that creates rows."""
    a_claimed_placement_of_a_missing_job_is_stale(FakeBackend(Flaw.NONE))


def test_a_claimed_placement_of_a_missing_job_is_stale_on_sqlite() raises:
    """On the SQLite store, a claimed placement of a job that does not exist answers Stale and
    writes nothing. Catches a placement of a missing job that creates rows."""
    a_claimed_placement_of_a_missing_job_is_stale(SqliteBackend())


def test_a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read_on_fake() raises:
    """On the in-memory fake, a stray on-host index entry is passed over when bookings are
    counted, and an allocation row this build cannot read for the job being placed is an error
    that writes nothing. Catches a count that stops at a stray entry, and a placement that
    overwrites a row it cannot read."""
    a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read(FakeBackend(Flaw.NONE))


def test_a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read_on_sqlite() raises:
    """On the SQLite store, a stray on-host index entry is passed over when bookings are counted,
    and an allocation row this build cannot read for the job being placed is an error that
    writes nothing. Catches a count that stops at a stray entry, and a placement that
    overwrites a row it cannot read."""
    a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read(SqliteBackend())


def test_a_requeued_job_is_placed_again_over_its_freed_allocation_on_fake() raises:
    """On the in-memory fake, a job requeued after a failed prepare is placed again by a claimed
    placement over its freed allocation, with an allocation id of its own. Catches a claimed
    placement that cannot place a requeued job, and one that reuses the freed allocation's id."""
    a_requeued_job_is_placed_again_over_its_freed_allocation(FakeBackend(Flaw.NONE))


def test_a_requeued_job_is_placed_again_over_its_freed_allocation_on_sqlite() raises:
    """On the SQLite store, a job requeued after a failed prepare is placed again by a claimed
    placement over its freed allocation, with an allocation id of its own. Catches a claimed
    placement that cannot place a requeued job, and one that reuses the freed allocation's id."""
    a_requeued_job_is_placed_again_over_its_freed_allocation(SqliteBackend())


def main() raises:
    test_a_claimed_placement_books_only_what_the_host_has_room_for_on_fake()
    test_a_claimed_placement_books_only_what_the_host_has_room_for_on_sqlite()
    test_a_claimed_placement_refuses_a_host_placed_on_since_its_picture_on_fake()
    test_a_claimed_placement_refuses_a_host_placed_on_since_its_picture_on_sqlite()
    test_a_whole_host_and_a_share_exclude_each_other_in_the_placement_on_fake()
    test_a_whole_host_and_a_share_exclude_each_other_in_the_placement_on_sqlite()
    test_a_job_another_writer_placed_is_not_placed_again_on_fake()
    test_a_job_another_writer_placed_is_not_placed_again_on_sqlite()
    test_a_claimed_placement_moves_the_hosts_reservation_row_on_fake()
    test_a_claimed_placement_moves_the_hosts_reservation_row_on_sqlite()
    test_a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host_on_fake()
    test_a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host_on_sqlite()
    test_a_claimed_placement_deletes_the_marked_jobs_mark_on_fake()
    test_a_claimed_placement_deletes_the_marked_jobs_mark_on_sqlite()
    test_a_claimed_placement_calls_the_store_only_through_its_transaction_on_fake()
    test_a_claimed_placement_calls_the_store_only_through_its_transaction_on_sqlite()
    test_a_claimed_placement_of_a_missing_job_is_stale_on_fake()
    test_a_claimed_placement_of_a_missing_job_is_stale_on_sqlite()
    test_a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read_on_fake()
    test_a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read_on_sqlite()
    test_a_requeued_job_is_placed_again_over_its_freed_allocation_on_fake()
    test_a_requeued_job_is_placed_again_over_its_freed_allocation_on_sqlite()
    print("test_claimed: PASS")
