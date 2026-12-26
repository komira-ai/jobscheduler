# =============================================================================
# test_attempt_rows.mojo: the checks of attempt_rows.mojo (the port of crates/js-jobs/src/suite/attempt_rows.rs),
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
from js_jobs_suite.attempt_rows import (
    attempt_hosts_outlives_the_history_bound,
    attempt_history_keeps_its_bound_and_counts_the_dropped,
    each_attempt_writes_its_row_in_its_commit,
)
from js_jobs_suite.attempt_rows_b import (
    an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_attempt_hosts_outlives_the_history_bound_on_fake() raises:
    """On the in-memory store: A job retried past the history bound over three hosts in turn still names all three in
    its hosts, though the attempts that named the first fell out of the history.
    Catches a hosts set rebuilt from the bounded history, which forgets a host once its attempts are dropped and lets a later attempt go back to it."""
    attempt_hosts_outlives_the_history_bound(FakeBackend(Flaw.NONE))


def test_attempt_hosts_outlives_the_history_bound_on_sqlite() raises:
    """On the SQLite store: A job retried past the history bound over three hosts in turn still names all three in
    its hosts, though the attempts that named the first fell out of the history.
    Catches a hosts set rebuilt from the bounded history, which forgets a host once its attempts are dropped and lets a later attempt go back to it."""
    attempt_hosts_outlives_the_history_bound(SqliteBackend())


def test_attempt_history_keeps_its_bound_and_counts_the_dropped_on_fake() raises:
    """On the in-memory store: After 300 attempts the history holds the newest 256 in order, the 44 older are counted
    as dropped, every attempt still has its row, and the job's row stops growing.
    Catches a history that grows without a bound, a dropped count that is not kept, an attempt row deleted when its history entry drops, and a job row that gains bytes per attempt past the bound."""
    attempt_history_keeps_its_bound_and_counts_the_dropped(FakeBackend(Flaw.NONE))


def test_attempt_history_keeps_its_bound_and_counts_the_dropped_on_sqlite() raises:
    """On the SQLite store: After 300 attempts the history holds the newest 256 in order, the 44 older are counted
    as dropped, every attempt still has its row, and the job's row stops growing.
    Catches a history that grows without a bound, a dropped count that is not kept, an attempt row deleted when its history entry drops, and a job row that gains bytes per attempt past the bound."""
    attempt_history_keeps_its_bound_and_counts_the_dropped(SqliteBackend())


def test_each_attempt_writes_its_row_in_its_commit_on_fake() raises:
    """On the in-memory store: Every end of an attempt that held a host writes its row in the commit of the end and
    only that commit, a failed commit writes neither the job nor the row, and a job that
    ran nowhere writes no row.
    Catches an end that forgets the row, writes it in a commit of its own, names it by the wrong number, writes it for a job that ran nowhere, or writes it when the commit fails."""
    each_attempt_writes_its_row_in_its_commit(FakeBackend(Flaw.NONE))


def test_each_attempt_writes_its_row_in_its_commit_on_sqlite() raises:
    """On the SQLite store: Every end of an attempt that held a host writes its row in the commit of the end and
    only that commit, a failed commit writes neither the job nor the row, and a job that
    ran nowhere writes no row.
    Catches an end that forgets the row, writes it in a commit of its own, names it by the wrong number, writes it for a job that ran nowhere, or writes it when the commit fails."""
    each_attempt_writes_its_row_in_its_commit(SqliteBackend())


def test_an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job_on_fake() raises:
    """On the in-memory store: An attempt row is read only for an ended attempt of this job: a leftover of an earlier
    job, a row under another name, a later format, a row that does not parse, an absent
    job and a failed read each answer as the row's rules say.
    Catches a row served for an attempt that has not ended, a leftover row of an earlier job served as this job's, a row under another job's name served, and a row that cannot be read answered as absent."""
    an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job(FakeBackend(Flaw.NONE))


def test_an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job_on_sqlite() raises:
    """On the SQLite store: An attempt row is read only for an ended attempt of this job: a leftover of an earlier
    job, a row under another name, a later format, a row that does not parse, an absent
    job and a failed read each answer as the row's rules say.
    Catches a row served for an attempt that has not ended, a leftover row of an earlier job served as this job's, a row under another job's name served, and a row that cannot be read answered as absent."""
    an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job(SqliteBackend())


def main() raises:
    test_attempt_hosts_outlives_the_history_bound_on_fake()
    test_attempt_hosts_outlives_the_history_bound_on_sqlite()
    test_attempt_history_keeps_its_bound_and_counts_the_dropped_on_fake()
    test_attempt_history_keeps_its_bound_and_counts_the_dropped_on_sqlite()
    test_each_attempt_writes_its_row_in_its_commit_on_fake()
    test_each_attempt_writes_its_row_in_its_commit_on_sqlite()
    test_an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job_on_fake()
    test_an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job_on_sqlite()
    print("test_attempt_rows: PASS")
