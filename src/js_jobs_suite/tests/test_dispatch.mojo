# =============================================================================
# test_dispatch.mojo: every check of the dispatch module of the job store suite on the
# in-memory store and on the SQLite store.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and tests/sqlite_jobs.rs, for the checks of
# the dispatch module (dispatch.rs; its checks are in dispatch_a.mojo and dispatch_b.mojo).
#
# Differences from the Rust tests: Rust's `job_store_tests!` makes one test per check for each
# back end; here each check has a test function per back end, named
# `test_<check>_on_fake` and `test_<check>_on_sqlite`, and `main` calls every one. A failed
# assertion of a check is an Error that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.dispatch_a import (
    two_servers_claiming_one_host_at_once_hand_out_each_message_once,
    a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock,
    an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing,
    every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none,
    a_whole_host_job_queues_its_start_when_it_moves_to_starting,
)
from js_jobs_suite.dispatch_b import (
    an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host,
    an_end_that_loses_to_a_claim_of_its_start_is_stale,
    the_sweep_deletes_a_jobs_messages_with_its_row,
    a_dispatch_row_of_another_build_is_read_or_left,
    a_failed_claim_or_ack_changes_nothing_and_says_so,
)


def test_two_servers_claiming_one_host_at_once_hand_out_each_message_once_on_fake() raises:
    """On the in-memory store, two servers that claim one host's messages at the same moment
    hand out each message to exactly one of them, and a claim whose messages another server
    takes after its read hands out none of them. Catches a message handed out twice at once,
    and a claim decided on the queue as first read."""
    two_servers_claiming_one_host_at_once_hand_out_each_message_once(FakeBackend(Flaw.NONE))


def test_two_servers_claiming_one_host_at_once_hand_out_each_message_once_on_sqlite() raises:
    """On the SQLite store, two servers that claim one host's messages at the same moment
    hand out each message to exactly one of them, and a claim whose messages another server
    takes after its read hands out none of them. Catches a message handed out twice at once,
    and a claim decided on the queue as first read."""
    two_servers_claiming_one_host_at_once_hand_out_each_message_once(SqliteBackend())


def test_a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock_on_fake() raises:
    """On the in-memory store, a claimed message is not handed out again while the store's
    clock reads at or before its claim_until, and is handed out to another server with a new
    hold once the clock passes it. Catches a claim that ignores the hold, one that never
    lets it lapse, and a lapse judged on another clock."""
    a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock(FakeBackend(Flaw.NONE))


def test_a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock_on_sqlite() raises:
    """On the SQLite store, a claimed message is not handed out again while the store's
    clock reads at or before its claim_until, and is handed out to another server with a new
    hold once the clock passes it. Catches a claim that ignores the hold, one that never
    lets it lapse, and a lapse judged on another clock."""
    a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock(SqliteBackend())


def test_an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing_on_fake() raises:
    """On the in-memory store, an acknowledgement deletes only the named messages that were
    handed out, in one commit, and a repeat, an unknown allocation, another host and an
    empty one change nothing and write nothing. Catches an acknowledgement that deletes what
    the agent never saw, and one that is not idempotent."""
    an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing(FakeBackend(Flaw.NONE))


def test_an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing_on_sqlite() raises:
    """On the SQLite store, an acknowledgement deletes only the named messages that were
    handed out, in one commit, and a repeat, an unknown allocation, another host and an
    empty one change nothing and write nothing. Catches an acknowledgement that deletes what
    the agent never saw, and one that is not idempotent."""
    an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing(SqliteBackend())


def test_every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none_on_fake() raises:
    """On the in-memory store, every placement that books a host queues its start in its own
    commit with the body it was given, a whole-host placement queues none, and a refused
    placement queues nothing. Catches a start written outside the placement's transaction,
    one a refused placement leaves, and a body that names another placement."""
    every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none(FakeBackend(Flaw.NONE))


def test_every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none_on_sqlite() raises:
    """On the SQLite store, every placement that books a host queues its start in its own
    commit with the body it was given, a whole-host placement queues none, and a refused
    placement queues nothing. Catches a start written outside the placement's transaction,
    one a refused placement leaves, and a body that names another placement."""
    every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none(SqliteBackend())


def test_a_whole_host_job_queues_its_start_when_it_moves_to_starting_on_fake() raises:
    """On the in-memory store, a whole-host job's start is queued by the move from placed to
    starting, once, and a job of a share is not queued a second start by its moves. Catches
    a whole-host start sent before its host is ready, and one never sent."""
    a_whole_host_job_queues_its_start_when_it_moves_to_starting(FakeBackend(Flaw.NONE))


def test_a_whole_host_job_queues_its_start_when_it_moves_to_starting_on_sqlite() raises:
    """On the SQLite store, a whole-host job's start is queued by the move from placed to
    starting, once, and a job of a share is not queued a second start by its moves. Catches
    a whole-host start sent before its host is ready, and one never sent."""
    a_whole_host_job_queues_its_start_when_it_moves_to_starting(SqliteBackend())


def test_an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host_on_fake() raises:
    """On the in-memory store, each way a job ends or is cancelled leaves a stop only where
    the start may have reached the host, and an acknowledgement that lands between the end's
    read and its commit changes none of it. Catches an orphan start, a stop for a job that
    never reached its host or that the host already ended, two stops, and an end that is
    stale for an acknowledgement of a start it found handed out."""
    an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host(FakeBackend(Flaw.NONE))


def test_an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host_on_sqlite() raises:
    """On the SQLite store, each way a job ends or is cancelled leaves a stop only where the
    start may have reached the host, and an acknowledgement that lands between the end's
    read and its commit changes none of it. Catches an orphan start, a stop for a job that
    never reached its host or that the host already ended, two stops, and an end that is
    stale for an acknowledgement of a start it found handed out."""
    an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host(SqliteBackend())


def test_an_end_that_loses_to_a_claim_of_its_start_is_stale_on_fake() raises:
    """On the in-memory store, an end that read its job's start as never handed out loses to
    a claim of it: the end is stale and writes nothing, and asked again it sends the stop.
    Catches a start deleted at no precondition."""
    an_end_that_loses_to_a_claim_of_its_start_is_stale(FakeBackend(Flaw.NONE))


def test_an_end_that_loses_to_a_claim_of_its_start_is_stale_on_sqlite() raises:
    """On the SQLite store, an end that read its job's start as never handed out loses to a
    claim of it: the end is stale and writes nothing, and asked again it sends the stop.
    Catches a start deleted at no precondition."""
    an_end_that_loses_to_a_claim_of_its_start_is_stale(SqliteBackend())


def test_the_sweep_deletes_a_jobs_messages_with_its_row_on_fake() raises:
    """On the in-memory store, the retention sweep deletes a job's messages, handed out or
    not, in the commit that deletes its row, and leaves another job's. Catches a stop no
    agent ever acknowledged kept forever."""
    the_sweep_deletes_a_jobs_messages_with_its_row(FakeBackend(Flaw.NONE))


def test_the_sweep_deletes_a_jobs_messages_with_its_row_on_sqlite() raises:
    """On the SQLite store, the retention sweep deletes a job's messages, handed out or not,
    in the commit that deletes its row, and leaves another job's. Catches a stop no agent
    ever acknowledged kept forever."""
    the_sweep_deletes_a_jobs_messages_with_its_row(SqliteBackend())


def test_a_dispatch_row_of_another_build_is_read_or_left_on_fake() raises:
    """On the in-memory store, a message an earlier build wrote is handed out, one with a
    field a later build adds keeps the field, and rows of a later format or under another
    message's key are left as they are. Catches a release that cannot deliver what the
    release before queued, and one that drops or deletes what the release after wrote."""
    a_dispatch_row_of_another_build_is_read_or_left(FakeBackend(Flaw.NONE))


def test_a_dispatch_row_of_another_build_is_read_or_left_on_sqlite() raises:
    """On the SQLite store, a message an earlier build wrote is handed out, one with a field
    a later build adds keeps the field, and rows of a later format or under another
    message's key are left as they are. Catches a release that cannot deliver what the
    release before queued, and one that drops or deletes what the release after wrote."""
    a_dispatch_row_of_another_build_is_read_or_left(SqliteBackend())


def test_a_failed_claim_or_ack_changes_nothing_and_says_so_on_fake() raises:
    """On the in-memory store, a claim whose read or store clock fails answers the failure
    and hands out nothing, and an acknowledgement whose commit fails deletes nothing.
    Catches a failure taken for an empty queue, and a message lost to a failed write."""
    a_failed_claim_or_ack_changes_nothing_and_says_so(FakeBackend(Flaw.NONE))


def test_a_failed_claim_or_ack_changes_nothing_and_says_so_on_sqlite() raises:
    """On the SQLite store, a claim whose read or store clock fails answers the failure and
    hands out nothing, and an acknowledgement whose commit fails deletes nothing. Catches a
    failure taken for an empty queue, and a message lost to a failed write."""
    a_failed_claim_or_ack_changes_nothing_and_says_so(SqliteBackend())


def main() raises:
    """Runs every test of the file and prints `test_dispatch: PASS`."""
    test_two_servers_claiming_one_host_at_once_hand_out_each_message_once_on_fake()
    test_two_servers_claiming_one_host_at_once_hand_out_each_message_once_on_sqlite()
    test_a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock_on_fake()
    test_a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock_on_sqlite()
    test_an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing_on_fake()
    test_an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing_on_sqlite()
    test_every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none_on_fake()
    test_every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none_on_sqlite()
    test_a_whole_host_job_queues_its_start_when_it_moves_to_starting_on_fake()
    test_a_whole_host_job_queues_its_start_when_it_moves_to_starting_on_sqlite()
    test_an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host_on_fake()
    test_an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host_on_sqlite()
    test_an_end_that_loses_to_a_claim_of_its_start_is_stale_on_fake()
    test_an_end_that_loses_to_a_claim_of_its_start_is_stale_on_sqlite()
    test_the_sweep_deletes_a_jobs_messages_with_its_row_on_fake()
    test_the_sweep_deletes_a_jobs_messages_with_its_row_on_sqlite()
    test_a_dispatch_row_of_another_build_is_read_or_left_on_fake()
    test_a_dispatch_row_of_another_build_is_read_or_left_on_sqlite()
    test_a_failed_claim_or_ack_changes_nothing_and_says_so_on_fake()
    test_a_failed_claim_or_ack_changes_nothing_and_says_so_on_sqlite()
    print("test_dispatch: PASS")
