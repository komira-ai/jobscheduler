# =============================================================================
# test_memory_retry.mojo: the memory retry checks, run on the
# in-memory fake and on the SQLite store.
#
# The port of the checks of crates/js-jobs/src/suite/memory_retry.rs as run by
# crates/js-jobs/tests/fake_jobs.rs and crates/js-jobs/tests/sqlite_jobs.rs
# (`job_store_tests!`).
#
# Differences from the Rust tests: Rust runs every check through one macro per
# back end; each check is its own test here on each back end
# (`test_<check>_on_fake`, `test_<check>_on_sqlite`), so a failure names its
# check. A check that fails raises an `Error` that the test lets out.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.memory_retry import (
    a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least,
    a_retry_for_memory_is_refused_unless_its_booking_grows,
    a_retry_for_memory_leaves_the_policy_its_whole_budget,
    a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking,
    run_memory_retry_checks,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking_on_fake() raises:
    """A retry for memory of a running job with no policy queues its next attempt
    at once, keeps its host, raises the least booking, and is not counted by
    the policy. Catches a retry for memory that needs a policy, bars the host,
    waits out a backoff, loses the memory its next attempt books, or charges
    the policy for it."""
    a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking(FakeBackend(Flaw.NONE))


def test_a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking_on_sqlite() raises:
    """A retry for memory of a running job with no policy queues its next attempt
    at once, keeps its host, raises the least booking, and is not counted by
    the policy. Catches a retry for memory that needs a policy, bars the host,
    waits out a backoff, loses the memory its next attempt books, or charges
    the policy for it."""
    a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking(SqliteBackend())


def test_a_retry_for_memory_is_refused_unless_its_booking_grows_on_fake() raises:
    """A retry for memory is refused as the move to queued, writing nothing, for
    a queued job, a cancel asked for, another end, or a booking that does not
    grow. Catches a retry that loops at one booking, one that ignores a
    cancel, one that takes another end outside the policy, and one that writes
    before it refuses."""
    a_retry_for_memory_is_refused_unless_its_booking_grows(FakeBackend(Flaw.NONE))


def test_a_retry_for_memory_is_refused_unless_its_booking_grows_on_sqlite() raises:
    """A retry for memory is refused as the move to queued, writing nothing, for
    a queued job, a cancel asked for, another end, or a booking that does not
    grow. Catches a retry that loops at one booking, one that ignores a
    cancel, one that takes another end outside the policy, and one that writes
    before it refuses."""
    a_retry_for_memory_is_refused_unless_its_booking_grows(SqliteBackend())


def test_a_retry_for_memory_leaves_the_policy_its_whole_budget_on_fake() raises:
    """A job whose policy allows two attempts keeps both after a retry for
    memory. Catches a retry for memory counted against max_attempts."""
    a_retry_for_memory_leaves_the_policy_its_whole_budget(FakeBackend(Flaw.NONE))


def test_a_retry_for_memory_leaves_the_policy_its_whole_budget_on_sqlite() raises:
    """A job whose policy allows two attempts keeps both after a retry for
    memory. Catches a retry for memory counted against max_attempts."""
    a_retry_for_memory_leaves_the_policy_its_whole_budget(SqliteBackend())


def test_a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least_on_fake() raises:
    """A retry for the host's memory with more memory bars its host, keeps the
    larger least booking, is not counted by the policy, and is refused for a
    job or end it does not fit. Catches a host-memory retry that needs a
    policy, keeps its host, loses or lowers the memory its next attempt books,
    charges the policy for it, ignores a cancel, or writes before it refuses."""
    a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least(FakeBackend(Flaw.NONE))


def test_a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least_on_sqlite() raises:
    """A retry for the host's memory with more memory bars its host, keeps the
    larger least booking, is not counted by the policy, and is refused for a
    job or end it does not fit. Catches a host-memory retry that needs a
    policy, keeps its host, loses or lowers the memory its next attempt books,
    charges the policy for it, ignores a cancel, or writes before it refuses."""
    a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least(SqliteBackend())


def test_run_memory_retry_checks_on_fake() raises:
    """Every memory retry check run one after another, as the suite runs them. Catches a check that depends on the state an earlier one left."""
    run_memory_retry_checks(FakeBackend(Flaw.NONE))


def test_run_memory_retry_checks_on_sqlite() raises:
    """Every memory retry check run one after another, as the suite runs them. Catches a check that depends on the state an earlier one left."""
    run_memory_retry_checks(SqliteBackend())


def main() raises:
    test_a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking_on_fake()
    test_a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking_on_sqlite()
    test_a_retry_for_memory_is_refused_unless_its_booking_grows_on_fake()
    test_a_retry_for_memory_is_refused_unless_its_booking_grows_on_sqlite()
    test_a_retry_for_memory_leaves_the_policy_its_whole_budget_on_fake()
    test_a_retry_for_memory_leaves_the_policy_its_whole_budget_on_sqlite()
    test_a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least_on_fake()
    test_a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least_on_sqlite()
    test_run_memory_retry_checks_on_fake()
    test_run_memory_retry_checks_on_sqlite()
    print("test_memory_retry: PASS")
