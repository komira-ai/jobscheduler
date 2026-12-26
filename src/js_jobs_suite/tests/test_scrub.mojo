# =============================================================================
# test_scrub.mojo: the checks of scrub.mojo (the port of
# crates/js-jobs/src/suite/scrub.rs) run on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/tests/fake_jobs.rs and
# crates/js-jobs/tests/sqlite_jobs.rs run every check of the suite; here each
# check of this module is one test per back end, so a failure names its check.
#
# Differences from the Rust tests: a check that fails raises an `Error` that the
# test lets out, so the runner shows the check's message.
# =============================================================================

from js_jobs_suite.sqlite_backend import SqliteBackend
from js_jobs_suite.scrub import (
    a_boot_digests_the_files_an_ended_row_still_holds,
    an_ended_job_is_matched_by_the_digests_of_its_files,
    ended_job_record_holds_no_file_bytes,
    live_job_keeps_file_bytes,
)
from js_state import Flaw
from js_state_conformance import FakeBackend


def test_ended_job_record_holds_no_file_bytes_on_fake() raises:
    """On the in-memory fake, every way a job ends (each end of end_job from
    each state, the cancel of a queued job, end_and_free) replaces the
    files' contents with their SHA-256 and keeps their names, in the
    returned record, the read, the listing and the stored row. Catches an
    end that keeps the contents (a read token, an upload URL) in the history
    the store holds for the retention window, by any of the paths that end a
    job."""
    ended_job_record_holds_no_file_bytes(FakeBackend(Flaw.NONE))


def test_ended_job_record_holds_no_file_bytes_on_sqlite() raises:
    """On the SQLite store, every way a job ends (each end of end_job from each
    state, the cancel of a queued job, end_and_free) replaces the files'
    contents with their SHA-256 and keeps their names, in the returned
    record, the read, the listing and the stored row. Catches an end that
    keeps the contents (a read token, an upload URL) in the history the
    store holds for the retention window, by any of the paths that end a
    job."""
    ended_job_record_holds_no_file_bytes(SqliteBackend())


def test_live_job_keeps_file_bytes_on_fake() raises:
    """On the in-memory fake, a job that has not ended keeps its files'
    contents byte for byte in every live state, with a cancel asked for, and
    after a whole-host prepare failed. Catches a scrub done too early (at
    placement, at a cancel intent, at a requeue), which would leave the host
    nothing to mount for a job that still runs."""
    live_job_keeps_file_bytes(FakeBackend(Flaw.NONE))


def test_live_job_keeps_file_bytes_on_sqlite() raises:
    """On the SQLite store, a job that has not ended keeps its files' contents
    byte for byte in every live state, with a cancel asked for, and after a
    whole-host prepare failed. Catches a scrub done too early (at placement,
    at a cancel intent, at a requeue), which would leave the host nothing to
    mount for a job that still runs."""
    live_job_keeps_file_bytes(SqliteBackend())


def test_an_ended_job_is_matched_by_the_digests_of_its_files_on_fake() raises:
    """On the in-memory fake, a resubmit of an ended job is matched by the
    SHA-256 of each file: the same files answer the stored job and write
    nothing, and any changed, added, left-out or renamed file, or another
    field, is a conflict that writes nothing. Catches a resubmit compared
    byte for byte against the digests, which refuses every retry of an ended
    job with files, and one compared by names alone, which answers a
    different job."""
    an_ended_job_is_matched_by_the_digests_of_its_files(FakeBackend(Flaw.NONE))


def test_an_ended_job_is_matched_by_the_digests_of_its_files_on_sqlite() raises:
    """On the SQLite store, a resubmit of an ended job is matched by the
    SHA-256 of each file: the same files answer the stored job and write
    nothing, and any changed, added, left-out or renamed file, or another
    field, is a conflict that writes nothing. Catches a resubmit compared
    byte for byte against the digests, which refuses every retry of an ended
    job with files, and one compared by names alone, which answers a
    different job."""
    an_ended_job_is_matched_by_the_digests_of_its_files(SqliteBackend())


def test_a_boot_digests_the_files_an_ended_row_still_holds_on_fake() raises:
    """On the in-memory fake, a boot over a store an old build left digests the
    contents an ended row still holds in one commit with its raised
    retention end, leaves the rows the tick digests, a live job and a job
    without files as they are, and a second boot writes nothing. Catches a
    store upgraded in place that keeps, for the rest of their retention, the
    contents of every job that ended before the upgrade, and a boot that
    reads every ended job to find them."""
    a_boot_digests_the_files_an_ended_row_still_holds(FakeBackend(Flaw.NONE))


def test_a_boot_digests_the_files_an_ended_row_still_holds_on_sqlite() raises:
    """On the SQLite store, a boot over a store an old build left digests the
    contents an ended row still holds in one commit with its raised
    retention end, leaves the rows the tick digests, a live job and a job
    without files as they are, and a second boot writes nothing. Catches a
    store upgraded in place that keeps, for the rest of their retention, the
    contents of every job that ended before the upgrade, and a boot that
    reads every ended job to find them."""
    a_boot_digests_the_files_an_ended_row_still_holds(SqliteBackend())


def main() raises:
    test_ended_job_record_holds_no_file_bytes_on_fake()
    test_ended_job_record_holds_no_file_bytes_on_sqlite()
    test_live_job_keeps_file_bytes_on_fake()
    test_live_job_keeps_file_bytes_on_sqlite()
    test_an_ended_job_is_matched_by_the_digests_of_its_files_on_fake()
    test_an_ended_job_is_matched_by_the_digests_of_its_files_on_sqlite()
    test_a_boot_digests_the_files_an_ended_row_still_holds_on_fake()
    test_a_boot_digests_the_files_an_ended_row_still_holds_on_sqlite()
    print("test_scrub: PASS")
