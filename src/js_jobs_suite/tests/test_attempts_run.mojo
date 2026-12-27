# =============================================================================
# test_attempts_run.mojo: every check of attempts_run of the job store suite, on the in-memory fake
# and on SQLite.
#
# The runner side of crates/js-jobs/src/suite/attempts_run.rs: the Rust runners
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
from js_jobs_suite.attempts_run_a import (
    a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts,
    a_resubmit_with_another_policy_conflicts,
    a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result,
    job_that_exits_ends_after_one_attempt,
)
from js_jobs_suite.attempts_run_b import (
    a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not,
    a_retry_keeps_files_and_sets_no_retention_end,
    a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred,
    a_retry_stops_its_start_only_where_the_server_decided_its_end,
)
from js_jobs_suite.attempts_run_c import (
    a_cancel_and_a_retry_on_one_version_make_one_change,
    cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt,
    two_retry_decisions_on_one_version_make_one_attempt,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_job_that_exits_ends_after_one_attempt_on_fake() raises:
    """On the in-memory fake, a job with no retry policy that exits ends after
    one attempt with its state, result, history and attempt row, and a retry
    of the ended job is refused. Catches an exit that is retried, an end
    that does not append the attempt it ended, and an attempt row not
    written with the end.
    """
    job_that_exits_ends_after_one_attempt(FakeBackend(Flaw.NONE))


def test_job_that_exits_ends_after_one_attempt_on_sqlite() raises:
    """On SQLite, a job with no retry policy that exits ends after one attempt
    with its state, result, history and attempt row, and a retry of the
    ended job is refused. Catches an exit that is retried, an end that does
    not append the attempt it ended, and an attempt row not written with the
    end.
    """
    job_that_exits_ends_after_one_attempt(SqliteBackend())


def test_a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts_on_fake() raises:
    """On the in-memory fake, a job without a policy is requeued as the same
    job at once on a farm fault until it has run four attempts, the fourth
    requeue is refused without writing, and a policy of one attempt opts
    out. Catches a default that requeues a job without bound or not at all,
    one that waits, one that makes a new job of the requeue, and an opt-out
    the default overrides.
    """
    a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts(FakeBackend(Flaw.NONE))


def test_a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts_on_sqlite() raises:
    """On SQLite, a job without a policy is requeued as the same job at once on
    a farm fault until it has run four attempts, the fourth requeue is
    refused without writing, and a policy of one attempt opts out. Catches a
    default that requeues a job without bound or not at all, one that waits,
    one that makes a new job of the requeue, and an opt-out the default
    overrides.
    """
    a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts(SqliteBackend())


def test_a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result_on_fake() raises:
    """On the in-memory fake, an attempt retried with the usage its host
    reported keeps it in the history through the next attempt and the job's
    end, and the ending attempt keeps none of its own. Catches a retry that
    drops the usage on the way to the row, a later write of the job that
    loses it, and an end that stores the result's usage twice.
    """
    a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result(FakeBackend(Flaw.NONE))


def test_a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result_on_sqlite() raises:
    """On SQLite, an attempt retried with the usage its host reported keeps it
    in the history through the next attempt and the job's end, and the
    ending attempt keeps none of its own. Catches a retry that drops the
    usage on the way to the row, a later write of the job that loses it, and
    an end that stores the result's usage twice.
    """
    a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result(SqliteBackend())


def test_a_resubmit_with_another_policy_conflicts_on_fake() raises:
    """On the in-memory fake, a resubmit with the same retry policy is the same
    job and any other policy is an id conflict that writes nothing, also
    once the job ended. Catches a spec comparison that leaves the policy
    out, or reads it as a priority is read.
    """
    a_resubmit_with_another_policy_conflicts(FakeBackend(Flaw.NONE))


def test_a_resubmit_with_another_policy_conflicts_on_sqlite() raises:
    """On SQLite, a resubmit with the same retry policy is the same job and any
    other policy is an id conflict that writes nothing, also once the job
    ended. Catches a spec comparison that leaves the policy out, or reads it
    as a priority is read.
    """
    a_resubmit_with_another_policy_conflicts(SqliteBackend())


def test_a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred_on_fake() raises:
    """On the in-memory fake, a retry of a whole-host job refused and requeued
    before is one commit that queues it with its counts reset, its bars
    kept, its attempt recorded as retried, its row written, its queue place
    right and its allocation releasing. Catches a retry that keeps the
    refusal counts of the attempt before, shortens or drops a bar, or leaves
    the job out of the queue index.
    """
    a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred(FakeBackend(Flaw.NONE))


def test_a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred_on_sqlite() raises:
    """On SQLite, a retry of a whole-host job refused and requeued before is
    one commit that queues it with its counts reset, its bars kept, its
    attempt recorded as retried, its row written, its queue place right and
    its allocation releasing. Catches a retry that keeps the refusal counts
    of the attempt before, shortens or drops a bar, or leaves the job out of
    the queue index.
    """
    a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred(SqliteBackend())


def test_a_retry_keeps_files_and_sets_no_retention_end_on_fake() raises:
    """On the in-memory fake, a retried job keeps its files' contents, has no
    retention end, end time, result or due entry, and the files become
    digests when its next attempt ends. Catches a retry that digests the
    files the next attempt needs, or makes the job due for the sweep.
    """
    a_retry_keeps_files_and_sets_no_retention_end(FakeBackend(Flaw.NONE))


def test_a_retry_keeps_files_and_sets_no_retention_end_on_sqlite() raises:
    """On SQLite, a retried job keeps its files' contents, has no retention
    end, end time, result or due entry, and the files become digests when
    its next attempt ends. Catches a retry that digests the files the next
    attempt needs, or makes the job due for the sweep.
    """
    a_retry_keeps_files_and_sets_no_retention_end(SqliteBackend())


def test_a_retry_stops_its_start_only_where_the_server_decided_its_end_on_fake() raises:
    """On the in-memory fake, a retry leaves a stop for the attempt's start
    only where the server decided the end and the start may have reached the
    host, and always deletes the start message. Catches a retry that leaves
    a start for the host to run behind the next attempt, that stops a start
    a host refused, or that forgets the stop of a start the host has.
    """
    a_retry_stops_its_start_only_where_the_server_decided_its_end(FakeBackend(Flaw.NONE))


def test_a_retry_stops_its_start_only_where_the_server_decided_its_end_on_sqlite() raises:
    """On SQLite, a retry leaves a stop for the attempt's start only where the
    server decided the end and the start may have reached the host, and
    always deletes the start message. Catches a retry that leaves a start
    for the host to run behind the next attempt, that stops a start a host
    refused, or that forgets the stop of a start the host has.
    """
    a_retry_stops_its_start_only_where_the_server_decided_its_end(SqliteBackend())


def test_a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not_on_fake() raises:
    """On the in-memory fake, a placement after a retry counts the next attempt
    once the old allocation is freed and is refused before, while a requeue
    does not count one. Catches a requeue that counts as an attempt, a
    placement after a retry that does not, and two attempts of one job at
    once.
    """
    a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not(FakeBackend(Flaw.NONE))


def test_a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not_on_sqlite() raises:
    """On SQLite, a placement after a retry counts the next attempt once the
    old allocation is freed and is refused before, while a requeue does not
    count one. Catches a requeue that counts as an attempt, a placement
    after a retry that does not, and two attempts of one job at once.
    """
    a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not(SqliteBackend())


def test_cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt_on_fake() raises:
    """On the in-memory fake, a cancel of a job waiting in backoff ends it
    cancelled at once in one commit without counting or recording an
    attempt. Catches a cancel in backoff that counts or records an attempt
    that never ran, or that waits for a host that holds nothing.
    """
    cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt(FakeBackend(Flaw.NONE))


def test_cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt_on_sqlite() raises:
    """On SQLite, a cancel of a job waiting in backoff ends it cancelled at
    once in one commit without counting or recording an attempt. Catches a
    cancel in backoff that counts or records an attempt that never ran, or
    that waits for a host that holds nothing.
    """
    cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt(SqliteBackend())


def test_a_cancel_and_a_retry_on_one_version_make_one_change_on_fake() raises:
    """On the in-memory fake, a cancel and a retry decided on one version of a
    running job make one change, and the loser is stale. Catches a retry
    that overrides a cancel, a cancel lost behind a retry, and either write
    made on a row that moved.
    """
    a_cancel_and_a_retry_on_one_version_make_one_change(FakeBackend(Flaw.NONE))


def test_a_cancel_and_a_retry_on_one_version_make_one_change_on_sqlite() raises:
    """On SQLite, a cancel and a retry decided on one version of a running job
    make one change, and the loser is stale. Catches a retry that overrides
    a cancel, a cancel lost behind a retry, and either write made on a row
    that moved.
    """
    a_cancel_and_a_retry_on_one_version_make_one_change(SqliteBackend())


def test_two_retry_decisions_on_one_version_make_one_attempt_on_fake() raises:
    """On the in-memory fake, two retries decided on one version make one
    attempt, one row and the winner's next placement time, and the loser is
    stale. Catches a retry that writes over the winner's, one that appends
    its attempt twice, and a row written for a retry that lost.
    """
    two_retry_decisions_on_one_version_make_one_attempt(FakeBackend(Flaw.NONE))


def test_two_retry_decisions_on_one_version_make_one_attempt_on_sqlite() raises:
    """On SQLite, two retries decided on one version make one attempt, one row
    and the winner's next placement time, and the loser is stale. Catches a
    retry that writes over the winner's, one that appends its attempt twice,
    and a row written for a retry that lost.
    """
    two_retry_decisions_on_one_version_make_one_attempt(SqliteBackend())


def main() raises:
    """Runs every test of the file and prints `test_attempts_run: PASS`."""
    test_job_that_exits_ends_after_one_attempt_on_fake()
    test_job_that_exits_ends_after_one_attempt_on_sqlite()
    test_a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts_on_fake()
    test_a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts_on_sqlite()
    test_a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result_on_fake()
    test_a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result_on_sqlite()
    test_a_resubmit_with_another_policy_conflicts_on_fake()
    test_a_resubmit_with_another_policy_conflicts_on_sqlite()
    test_a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred_on_fake()
    test_a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred_on_sqlite()
    test_a_retry_keeps_files_and_sets_no_retention_end_on_fake()
    test_a_retry_keeps_files_and_sets_no_retention_end_on_sqlite()
    test_a_retry_stops_its_start_only_where_the_server_decided_its_end_on_fake()
    test_a_retry_stops_its_start_only_where_the_server_decided_its_end_on_sqlite()
    test_a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not_on_fake()
    test_a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not_on_sqlite()
    test_cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt_on_fake()
    test_cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt_on_sqlite()
    test_a_cancel_and_a_retry_on_one_version_make_one_change_on_fake()
    test_a_cancel_and_a_retry_on_one_version_make_one_change_on_sqlite()
    test_two_retry_decisions_on_one_version_make_one_attempt_on_fake()
    test_two_retry_decisions_on_one_version_make_one_attempt_on_sqlite()
    print("test_attempts_run: PASS")
