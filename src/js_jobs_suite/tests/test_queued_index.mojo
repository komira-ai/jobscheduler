# =============================================================================
# test_queued_index.mojo: the checks of the queued entries between this build and an earlier one and the count of the job store's writes, on the fake and on SQLite.
#
# Runs every check of crates/js-jobs/src/suite/queued_index.rs (ported in
# js_jobs_suite) once on the in-memory fake without a flaw and once on the SQLite
# back end, one test per check and back end, as crates/js-jobs/tests/fake_jobs.rs
# and sqlite_jobs.rs run them.
#
# Differences from the Rust tests: the fake runs without a flaw only; the checks
# that Rust runs against a fake with a deliberate defect are in the package's
# flawed-fake tests. A failed assertion of a check is an Error whose text starts
# with the check's name, which the runner shows.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.queued_index import (
    a_queued_job_stays_under_the_active_space_an_earlier_build_reads,
    a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open,
    another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head,
    every_write_moves_the_written_mark_and_no_read_does,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open_on_fake() raises:
    """A store an earlier build wrote has no queued entries, and one it wrote to
    after this build may keep a queued entry of a job it placed: a job store
    that opens it reads its whole queue and none of the jobs that left it;
    before the open the queue is read through the entries alone. On the in-
    memory fake without a flaw. Catches an open that leaves a queued job
    without its entry, keeps the entry of a placed job, or a queue read that
    misjudges a row."""
    a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open(FakeBackend(Flaw.NONE))


def test_a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open_on_sqlite() raises:
    """A store an earlier build wrote has no queued entries, and one it wrote to
    after this build may keep a queued entry of a job it placed: a job store
    that opens it reads its whole queue and none of the jobs that left it;
    before the open the queue is read through the entries alone. On the SQLite
    back end. Catches an open that leaves a queued job without its entry,
    keeps the entry of a placed job, or a queue read that misjudges a row."""
    a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open(SqliteBackend())


def test_a_queued_job_stays_under_the_active_space_an_earlier_build_reads_on_fake() raises:
    """A queued job is under the active space too, and each write that moves it
    on (placed, ended, cancelled while queued) moves both of its entries, as
    an earlier build reads the queue through the active entries. On the in-
    memory fake without a flaw. Catches a write that leaves an earlier build's
    active entry of a job behind or removes it while the job is live."""
    a_queued_job_stays_under_the_active_space_an_earlier_build_reads(FakeBackend(Flaw.NONE))


def test_a_queued_job_stays_under_the_active_space_an_earlier_build_reads_on_sqlite() raises:
    """A queued job is under the active space too, and each write that moves it
    on (placed, ended, cancelled while queued) moves both of its entries, as
    an earlier build reads the queue through the active entries. On the SQLite
    back end. Catches a write that leaves an earlier build's active entry of a
    job behind or removes it while the job is live."""
    a_queued_job_stays_under_the_active_space_an_earlier_build_reads(SqliteBackend())


def test_every_write_moves_the_written_mark_and_no_read_does_on_fake() raises:
    """Every write of the job store moves where its writes stand, whatever the
    store answered (a commit, a conflict, a failure), the index backfill's
    among them; no read does; and two job stores over the same store never
    read the same. On the in-memory fake without a flaw. Catches a write that
    leaves the mark where it was, a read that moves it, and two job stores
    that read the same so that one's reading stands for the other's tables."""
    every_write_moves_the_written_mark_and_no_read_does(FakeBackend(Flaw.NONE))


def test_every_write_moves_the_written_mark_and_no_read_does_on_sqlite() raises:
    """Every write of the job store moves where its writes stand, whatever the
    store answered (a commit, a conflict, a failure), the index backfill's
    among them; no read does; and two job stores over the same store never
    read the same. On the SQLite back end. Catches a write that leaves the
    mark where it was, a read that moves it, and two job stores that read the
    same so that one's reading stands for the other's tables."""
    every_write_moves_the_written_mark_and_no_read_does(SqliteBackend())


def test_another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head_on_fake() raises:
    """A write by another job store over the same store moves where the first
    one's writes stand, as far as the store tells its head; a store that tells
    no head leaves the mark where it was; a read by the other moves nothing.
    On the in-memory fake without a flaw. Catches a mark that counts only this
    job store's own writes, which hides another server's submit from a cached
    read of the queue."""
    another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head(FakeBackend(Flaw.NONE))


def test_another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head_on_sqlite() raises:
    """A write by another job store over the same store moves where the first
    one's writes stand, as far as the store tells its head; a store that tells
    no head leaves the mark where it was; a read by the other moves nothing.
    On the SQLite back end. Catches a mark that counts only this job store's
    own writes, which hides another server's submit from a cached read of the
    queue."""
    another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head(SqliteBackend())


def main() raises:
    """Runs every test of the file."""
    test_a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open_on_fake()
    test_a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open_on_sqlite()
    test_a_queued_job_stays_under_the_active_space_an_earlier_build_reads_on_fake()
    test_a_queued_job_stays_under_the_active_space_an_earlier_build_reads_on_sqlite()
    test_every_write_moves_the_written_mark_and_no_read_does_on_fake()
    test_every_write_moves_the_written_mark_and_no_read_does_on_sqlite()
    test_another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head_on_fake()
    test_another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head_on_sqlite()
    print("test_queued_index: PASS")
