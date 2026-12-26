# =============================================================================
# test_attempts.mojo: the checks of attempts.mojo (the port of crates/js-jobs/src/suite/attempts.rs),
# each on the in-memory store without a deliberate defect and on SQLite.
#
# Differences from the Rust tests: the Rust runners (tests/fake_jobs.rs and
# tests/sqlite_jobs.rs, `job_store_tests!`) run every check on a back end as
# one test each; here a check is one test per back end, `test_<check>_on_fake`
# and `test_<check>_on_sqlite`, and a failing check raises the `Error` with the
# check's own message. Time is the `ManualClock` the back end is opened with.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.attempts import (
    a_retry_is_refused_as_an_illegal_move_and_writes_nothing,
    a_host_memory_retry_needs_no_policy_and_has_no_bound,
    no_job_has_an_attempt_row_or_a_callback_yet,
    an_answer_to_a_claim_no_row_holds_is_stale,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_retry_is_refused_as_an_illegal_move_and_writes_nothing_on_fake() raises:
    """On the in-memory store: A retry of a queued job, a job with no attempt left, a job whose cancel was asked for
    or a cancelled job is refused as the move to queued and writes nothing, a missing job
    is not found, a failed read is the store's error, and a policy of two attempts and the
    largest count are accepted.
    Catches a retry that takes a job its policy has no attempt left for, one that ignores a cancel, and a retry that writes before it refuses."""
    a_retry_is_refused_as_an_illegal_move_and_writes_nothing(FakeBackend(Flaw.NONE))


def test_a_retry_is_refused_as_an_illegal_move_and_writes_nothing_on_sqlite() raises:
    """On the SQLite store: A retry of a queued job, a job with no attempt left, a job whose cancel was asked for
    or a cancelled job is refused as the move to queued and writes nothing, a missing job
    is not found, a failed read is the store's error, and a policy of two attempts and the
    largest count are accepted.
    Catches a retry that takes a job its policy has no attempt left for, one that ignores a cancel, and a retry that writes before it refuses."""
    a_retry_is_refused_as_an_illegal_move_and_writes_nothing(SqliteBackend())


def test_a_host_memory_retry_needs_no_policy_and_has_no_bound_on_fake() raises:
    """On the in-memory store: A retry of an attempt the kernel ended for its host's memory is taken with no retry
    policy and after any number of such attempts, is refused for a job whose cancel was
    asked for, and does not use up a policy's attempts.
    Catches a host-memory end that needs a policy, one that ends the job after a count of them, one that ignores a cancel, and one that eats the policy's attempts."""
    a_host_memory_retry_needs_no_policy_and_has_no_bound(FakeBackend(Flaw.NONE))


def test_a_host_memory_retry_needs_no_policy_and_has_no_bound_on_sqlite() raises:
    """On the SQLite store: A retry of an attempt the kernel ended for its host's memory is taken with no retry
    policy and after any number of such attempts, is refused for a job whose cancel was
    asked for, and does not use up a policy's attempts.
    Catches a host-memory end that needs a policy, one that ends the job after a count of them, one that ignores a cancel, and one that eats the policy's attempts."""
    a_host_memory_retry_needs_no_policy_and_has_no_bound(SqliteBackend())


def test_no_job_has_an_attempt_row_or_a_callback_yet_on_fake() raises:
    """On the in-memory store: No job has an attempt row or a callback, no callback is due for any instance, an absent
    job is not found, a failed read is the store's error, and nothing is written.
    Catches an attempt row or callback status made up for a job that has none, a claim that hands out a callback no job asked for, and a read that writes."""
    no_job_has_an_attempt_row_or_a_callback_yet(FakeBackend(Flaw.NONE))


def test_no_job_has_an_attempt_row_or_a_callback_yet_on_sqlite() raises:
    """On the SQLite store: No job has an attempt row or a callback, no callback is due for any instance, an absent
    job is not found, a failed read is the store's error, and nothing is written.
    Catches an attempt row or callback status made up for a job that has none, a claim that hands out a callback no job asked for, and a read that writes."""
    no_job_has_an_attempt_row_or_a_callback_yet(SqliteBackend())


def test_an_answer_to_a_claim_no_row_holds_is_stale_on_fake() raises:
    """On the in-memory store: An answer of each kind to a claim that no callback row holds is refused as stale for
    its job and writes nothing.
    Catches an answer to a claim no row holds that is taken, or that writes."""
    an_answer_to_a_claim_no_row_holds_is_stale(FakeBackend(Flaw.NONE))


def test_an_answer_to_a_claim_no_row_holds_is_stale_on_sqlite() raises:
    """On the SQLite store: An answer of each kind to a claim that no callback row holds is refused as stale for
    its job and writes nothing.
    Catches an answer to a claim no row holds that is taken, or that writes."""
    an_answer_to_a_claim_no_row_holds_is_stale(SqliteBackend())


def main() raises:
    test_a_retry_is_refused_as_an_illegal_move_and_writes_nothing_on_fake()
    test_a_retry_is_refused_as_an_illegal_move_and_writes_nothing_on_sqlite()
    test_a_host_memory_retry_needs_no_policy_and_has_no_bound_on_fake()
    test_a_host_memory_retry_needs_no_policy_and_has_no_bound_on_sqlite()
    test_no_job_has_an_attempt_row_or_a_callback_yet_on_fake()
    test_no_job_has_an_attempt_row_or_a_callback_yet_on_sqlite()
    test_an_answer_to_a_claim_no_row_holds_is_stale_on_fake()
    test_an_answer_to_a_claim_no_row_holds_is_stale_on_sqlite()
    print("test_attempts: PASS")
