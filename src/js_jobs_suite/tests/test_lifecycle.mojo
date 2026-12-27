# =============================================================================
# test_lifecycle.mojo: the checks of the lifecycle module of the job store suite, run on the
# in-memory fake and on the SQLite back end.
#
# The port of crates/js-jobs/src/suite/lifecycle.rs as crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run it (one test of each per check).
#
# Differences from the Rust tests: a check that fails raises an Error whose text
# starts with the check's name, which the runner shows; the Rust runners call every
# check from one test per back end, these have one test per check and back end.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend

from js_jobs_suite.lifecycle_a import (
    a_freed_allocation_row_is_kept_as_history,
    an_ended_job_cannot_move_again,
    free_twice_keeps_the_first_reason,
    releasing_needs_an_end_or_a_cancel,
)
from js_jobs_suite.lifecycle_b import (
    cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent,
    cancel_twice_is_cancel_once,
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_freed_allocation_row_is_kept_as_history_on_fake() raises:
    """On the in-memory fake: an allocation released and freed after its job
    ended is kept, freed, with its time and reason, books nothing, and is
    still there after the backend restarts. Catches a free that deletes the
    allocation row, forgets its time or reason, goes on booking a freed
    allocation, or loses the history over a restart.
    """
    a_freed_allocation_row_is_kept_as_history(FakeBackend(Flaw.NONE))


def test_a_freed_allocation_row_is_kept_as_history_on_sqlite() raises:
    """On the SQLite back end: an allocation released and freed after its job
    ended is kept, freed, with its time and reason, books nothing, and is
    still there after the backend restarts. Catches a free that deletes the
    allocation row, forgets its time or reason, goes on booking a freed
    allocation, or loses the history over a restart.
    """
    a_freed_allocation_row_is_kept_as_history(SqliteBackend())


def test_free_twice_keeps_the_first_reason_on_fake() raises:
    """On the in-memory fake: freeing a freed allocation answers it as it is,
    unwritten, so the first reason stands; a booked allocation frees
    directly; a job with no allocation has none to free. Catches a second
    free that overwrites the first reason or rewrites the row, a booked
    allocation that cannot free, or a free of a job with no allocation that
    is not refused.
    """
    free_twice_keeps_the_first_reason(FakeBackend(Flaw.NONE))


def test_free_twice_keeps_the_first_reason_on_sqlite() raises:
    """On the SQLite back end: freeing a freed allocation answers it as it is,
    unwritten, so the first reason stands; a booked allocation frees
    directly; a job with no allocation has none to free. Catches a second
    free that overwrites the first reason or rewrites the row, a booked
    allocation that cannot free, or a free of a job with no allocation that
    is not refused.
    """
    free_twice_keeps_the_first_reason(SqliteBackend())


def test_an_ended_job_cannot_move_again_on_fake() raises:
    """On the in-memory fake: an ended job is refused every move with nothing
    written, as is a move from a state the job is not in, a move the design
    does not name, and a move of a missing job. Catches an ended job that
    moves again, a move from the wrong state that is accepted, a refused
    move that writes, or a missing job that moves.
    """
    an_ended_job_cannot_move_again(FakeBackend(Flaw.NONE))


def test_an_ended_job_cannot_move_again_on_sqlite() raises:
    """On the SQLite back end: an ended job is refused every move with nothing
    written, as is a move from a state the job is not in, a move the design
    does not name, and a move of a missing job. Catches an ended job that
    moves again, a move from the wrong state that is accepted, a refused
    move that writes, or a missing job that moves.
    """
    an_ended_job_cannot_move_again(SqliteBackend())


def test_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit_on_fake() raises:
    """On the in-memory fake: ending a placed job moves its booked allocation
    to releasing in one commit; a failed commit or a changed allocation
    leaves the job placed; an end with no allocation, or one already
    releasing, moves the job alone. Catches an end that takes more than one
    commit, a failed or stale end that still ends the job, an end that makes
    an allocation, or one that rewrites an allocation already releasing.
    """
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(FakeBackend(Flaw.NONE))


def test_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit_on_sqlite() raises:
    """On the SQLite back end: ending a placed job moves its booked allocation
    to releasing in one commit; a failed commit or a changed allocation
    leaves the job placed; an end with no allocation, or one already
    releasing, moves the job alone. Catches an end that takes more than one
    commit, a failed or stale end that still ends the job, an end that makes
    an allocation, or one that rewrites an allocation already releasing.
    """
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(SqliteBackend())


def test_cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent_on_fake() raises:
    """On the in-memory fake: a queued job's cancel ends it at once with its
    result and retention end; a placed, starting or running job's cancel
    records the intent and nothing else. Catches a queued cancel left
    pending, a live cancel that ends the job or touches its allocation, or
    an intent that is not stored.
    """
    cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent(FakeBackend(Flaw.NONE))


def test_cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent_on_sqlite() raises:
    """On the SQLite back end: a queued job's cancel ends it at once with its
    result and retention end; a placed, starting or running job's cancel
    records the intent and nothing else. Catches a queued cancel left
    pending, a live cancel that ends the job or touches its allocation, or
    an intent that is not stored.
    """
    cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent(SqliteBackend())


def test_cancel_twice_is_cancel_once_on_fake() raises:
    """On the in-memory fake: a second cancel of a placed job, of a queued (so
    cancelled) one and of an ended one answers the job as it is and writes
    nothing. Catches a second cancel that changes the answer or rewrites the
    row, or a cancel that changes an ended job.
    """
    cancel_twice_is_cancel_once(FakeBackend(Flaw.NONE))


def test_cancel_twice_is_cancel_once_on_sqlite() raises:
    """On the SQLite back end: a second cancel of a placed job, of a queued (so
    cancelled) one and of an ended one answers the job as it is and writes
    nothing. Catches a second cancel that changes the answer or rewrites the
    row, or a cancel that changes an ended job.
    """
    cancel_twice_is_cancel_once(SqliteBackend())


def test_releasing_needs_an_end_or_a_cancel_on_fake() raises:
    """On the in-memory fake: an allocation is released only once its job ended
    or was asked to cancel; releasing twice is releasing once; a freed
    allocation stays freed; a job with no allocation, or none at all, is
    refused. Catches a release of an allocation whose job neither ended nor
    was asked to cancel, a second release that rewrites the row, a freed
    allocation released again, or a missing job released.
    """
    releasing_needs_an_end_or_a_cancel(FakeBackend(Flaw.NONE))


def test_releasing_needs_an_end_or_a_cancel_on_sqlite() raises:
    """On the SQLite back end: an allocation is released only once its job
    ended or was asked to cancel; releasing twice is releasing once; a freed
    allocation stays freed; a job with no allocation, or none at all, is
    refused. Catches a release of an allocation whose job neither ended nor
    was asked to cancel, a second release that rewrites the row, a freed
    allocation released again, or a missing job released.
    """
    releasing_needs_an_end_or_a_cancel(SqliteBackend())


def main() raises:
    test_a_freed_allocation_row_is_kept_as_history_on_fake()
    test_a_freed_allocation_row_is_kept_as_history_on_sqlite()
    test_free_twice_keeps_the_first_reason_on_fake()
    test_free_twice_keeps_the_first_reason_on_sqlite()
    test_an_ended_job_cannot_move_again_on_fake()
    test_an_ended_job_cannot_move_again_on_sqlite()
    test_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit_on_fake()
    test_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit_on_sqlite()
    test_cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent_on_fake()
    test_cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent_on_sqlite()
    test_cancel_twice_is_cancel_once_on_fake()
    test_cancel_twice_is_cancel_once_on_sqlite()
    test_releasing_needs_an_end_or_a_cancel_on_fake()
    test_releasing_needs_an_end_or_a_cancel_on_sqlite()
    print("test_lifecycle: PASS")
