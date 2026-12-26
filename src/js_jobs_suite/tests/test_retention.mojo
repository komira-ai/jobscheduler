# =============================================================================
# test_retention.mojo: the results and retention checks (retention_a.mojo, retention_b.mojo) on the in-memory fake and on SQLite.
#
# The runners of crates/js-jobs/src/suite/retention.rs, run as crates/js-jobs/tests/fake_jobs.rs and tests/sqlite_jobs.rs run the suite: every check of the module runs on
# `FakeBackend(Flaw.NONE)` and on `SqliteBackend()`, one test per check and back end,
# so a failure names the check and the store.
#
# Differences from the Rust tests: Rust runs the whole suite in one test per back
# end (`run_job_store_suite`); here each check of the module is a test of its own.
# A check that fails raises an Error whose text starts with the check's name.
# The golden rows the checks read (`golden/job-before-results.bin`,
# `golden/job-before-network.bin`) are in the working directory of the test.
# =============================================================================

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite.retention_a import (
    a_result_is_readable_until_the_retention_end_and_not_after,
    restart_keeps_results,
    a_result_survives_the_end_of_its_allocation,
    a_boot_raises_floors_and_retention_ends_a_row_to_a_commit,
    retention_ends_are_raised_at_boot_after_a_long_outage,
    retention_uses_the_injected_clock,
    the_result_and_the_state_change_commit_together,
)
from js_jobs_suite.retention_b import (
    an_overlong_tail_is_cut_on_a_character_boundary,
    ending_an_ended_job_keeps_the_first_result,
    a_job_without_a_result_decodes,
    sweep_never_lists_a_job_that_has_not_ended,
    the_tick_deletes_in_batches_and_leaves_what_it_cannot_read,
    a_failed_sweep_or_raise_changes_nothing,
    a_sweep_that_loses_to_a_raise_is_stale,
)
from js_jobs_suite.sqlite_backend import SqliteBackend


def test_a_result_is_readable_until_the_retention_end_and_not_after_on_fake() raises:
    """On the in-memory fake: A result reads whole until its retention end, the sweep and the tick leave it a second before the end, and the sweep lists and deletes the job at the end.
    Catches a result that is readable past its end, deleted early, or not stored with its end."""
    a_result_is_readable_until_the_retention_end_and_not_after(FakeBackend(Flaw.NONE))


def test_a_result_is_readable_until_the_retention_end_and_not_after_on_sqlite() raises:
    """On the SQLite store: A result reads whole until its retention end, the sweep and the tick leave it a second before the end, and the sweep lists and deletes the job at the end.
    Catches a result that is readable past its end, deleted early, or not stored with its end."""
    a_result_is_readable_until_the_retention_end_and_not_after(SqliteBackend())


def test_restart_keeps_results_on_fake() raises:
    """On the in-memory fake: Results of a clean exit, a wall limit and a cancel read as written after a restart of the store.
    Catches a result, tail, truncation mark, timing, usage or retention end that is lost or changed by a restart."""
    restart_keeps_results(FakeBackend(Flaw.NONE))


def test_restart_keeps_results_on_sqlite() raises:
    """On the SQLite store: Results of a clean exit, a wall limit and a cancel read as written after a restart of the store.
    Catches a result, tail, truncation mark, timing, usage or retention end that is lost or changed by a restart."""
    restart_keeps_results(SqliteBackend())


def test_a_result_survives_the_end_of_its_allocation_on_fake() raises:
    """On the in-memory fake: Freeing the allocation leaves the job and its result, and sweeping the job leaves the allocation row.
    Catches a free that rewrites the result, or a sweep that removes the allocation."""
    a_result_survives_the_end_of_its_allocation(FakeBackend(Flaw.NONE))


def test_a_result_survives_the_end_of_its_allocation_on_sqlite() raises:
    """On the SQLite store: Freeing the allocation leaves the job and its result, and sweeping the job leaves the allocation row.
    Catches a free that rewrites the result, or a sweep that removes the allocation."""
    a_result_survives_the_end_of_its_allocation(SqliteBackend())


def test_a_boot_raises_floors_and_retention_ends_a_row_to_a_commit_on_fake() raises:
    """On the in-memory fake: The raise at boot writes one transaction per waiting or ended row in one store batch, leaves running and later-build rows alone, and raises again from the later boot only.
    Catches a boot raise that batches rows into one transaction, writes a running job, repeats, or stretches a floor past the boot plus the grace."""
    a_boot_raises_floors_and_retention_ends_a_row_to_a_commit(FakeBackend(Flaw.NONE))


def test_a_boot_raises_floors_and_retention_ends_a_row_to_a_commit_on_sqlite() raises:
    """On the SQLite store: The raise at boot writes one transaction per waiting or ended row in one store batch, leaves running and later-build rows alone, and raises again from the later boot only.
    Catches a boot raise that batches rows into one transaction, writes a running job, repeats, or stretches a floor past the boot plus the grace."""
    a_boot_raises_floors_and_retention_ends_a_row_to_a_commit(SqliteBackend())


def test_retention_ends_are_raised_at_boot_after_a_long_outage_on_fake() raises:
    """On the in-memory fake: After an outage the retention end is raised to the boot plus the grace, a later end stays, and the sweep lists the job only at the raised end.
    Catches a result deleted at the first tick after an outage, or an end lowered or written for a job with none."""
    retention_ends_are_raised_at_boot_after_a_long_outage(FakeBackend(Flaw.NONE))


def test_retention_ends_are_raised_at_boot_after_a_long_outage_on_sqlite() raises:
    """On the SQLite store: After an outage the retention end is raised to the boot plus the grace, a later end stays, and the sweep lists the job only at the raised end.
    Catches a result deleted at the first tick after an outage, or an end lowered or written for a job with none."""
    retention_ends_are_raised_at_boot_after_a_long_outage(SqliteBackend())


def test_retention_uses_the_injected_clock_on_fake() raises:
    """On the in-memory fake: Retention ends are each store's clock plus the window, whatever the process's real time.
    Catches a retention end computed from the system clock."""
    retention_uses_the_injected_clock(FakeBackend(Flaw.NONE))


def test_retention_uses_the_injected_clock_on_sqlite() raises:
    """On the SQLite store: Retention ends are each store's clock plus the window, whatever the process's real time.
    Catches a retention end computed from the system clock."""
    retention_uses_the_injected_clock(SqliteBackend())


def test_the_result_and_the_state_change_commit_together_on_fake() raises:
    """On the in-memory fake: A failed or stale end writes nothing, and a successful end is one commit holding the state, result and retention end.
    Catches an end that writes its result and its state in separate commits, or part of an end that failed."""
    the_result_and_the_state_change_commit_together(FakeBackend(Flaw.NONE))


def test_the_result_and_the_state_change_commit_together_on_sqlite() raises:
    """On the SQLite store: A failed or stale end writes nothing, and a successful end is one commit holding the state, result and retention end.
    Catches an end that writes its result and its state in separate commits, or part of an end that failed."""
    the_result_and_the_state_change_commit_together(SqliteBackend())


def test_an_overlong_tail_is_cut_on_a_character_boundary_on_fake() raises:
    """On the in-memory fake: A tail one byte over the cap is stored as the last whole characters within the cap and marked truncated; a tail at the cap is stored whole.
    Catches a tail cut inside a character, over the cap, or not marked truncated."""
    an_overlong_tail_is_cut_on_a_character_boundary(FakeBackend(Flaw.NONE))


def test_an_overlong_tail_is_cut_on_a_character_boundary_on_sqlite() raises:
    """On the SQLite store: A tail one byte over the cap is stored as the last whole characters within the cap and marked truncated; a tail at the cap is stored whole.
    Catches a tail cut inside a character, over the cap, or not marked truncated."""
    an_overlong_tail_is_cut_on_a_character_boundary(SqliteBackend())


def test_ending_an_ended_job_keeps_the_first_result_on_fake() raises:
    """On the in-memory fake: A second end of an ended job answers the first record and writes nothing; illegal ends and ends of a missing job are refused.
    Catches a second end that overwrites the first result, or a refused end that writes."""
    ending_an_ended_job_keeps_the_first_result(FakeBackend(Flaw.NONE))


def test_ending_an_ended_job_keeps_the_first_result_on_sqlite() raises:
    """On the SQLite store: A second end of an ended job answers the first record and writes nothing; illegal ends and ends of a missing job are refused.
    Catches a second end that overwrites the first result, or a refused end that writes."""
    ending_an_ended_job_keeps_the_first_result(SqliteBackend())


def test_a_job_without_a_result_decodes_on_fake() raises:
    """On the in-memory fake: Rows written before results read with no result and no retention end, are never swept, and cannot end again.
    Catches a row from before results that fails to decode, is swept, or ends again."""
    a_job_without_a_result_decodes(FakeBackend(Flaw.NONE))


def test_a_job_without_a_result_decodes_on_sqlite() raises:
    """On the SQLite store: Rows written before results read with no result and no retention end, are never swept, and cannot end again.
    Catches a row from before results that fails to decode, is swept, or ends again."""
    a_job_without_a_result_decodes(SqliteBackend())


def test_sweep_never_lists_a_job_that_has_not_ended_on_fake() raises:
    """On the in-memory fake: The sweep and the tick never list or delete a queued, placed, starting or running job.
    Catches a sweep of a job that has not ended."""
    sweep_never_lists_a_job_that_has_not_ended(FakeBackend(Flaw.NONE))


def test_sweep_never_lists_a_job_that_has_not_ended_on_sqlite() raises:
    """On the SQLite store: The sweep and the tick never list or delete a queued, placed, starting or running job.
    Catches a sweep of a job that has not ended."""
    sweep_never_lists_a_job_that_has_not_ended(SqliteBackend())


def test_the_tick_deletes_in_batches_and_leaves_what_it_cannot_read_on_fake() raises:
    """On the in-memory fake: A tick deletes every job past its end in one commit per batch, leaves a young job and a later build's row, and stops with an error naming a row that does not parse.
    Catches a tick that deletes in one commit, skips a batch, deletes a row it cannot read, or reads past a corrupt row."""
    the_tick_deletes_in_batches_and_leaves_what_it_cannot_read(FakeBackend(Flaw.NONE))


def test_the_tick_deletes_in_batches_and_leaves_what_it_cannot_read_on_sqlite() raises:
    """On the SQLite store: A tick deletes every job past its end in one commit per batch, leaves a young job and a later build's row, and stops with an error naming a row that does not parse.
    Catches a tick that deletes in one commit, skips a batch, deletes a row it cannot read, or reads past a corrupt row."""
    the_tick_deletes_in_batches_and_leaves_what_it_cannot_read(SqliteBackend())


def test_a_failed_sweep_or_raise_changes_nothing_on_fake() raises:
    """On the in-memory fake: Each read and each commit of a sweep, a tick and a raise failing in turn leaves every row and the commit counters as before.
    Catches a sweep or raise that writes part of its work before it fails."""
    a_failed_sweep_or_raise_changes_nothing(FakeBackend(Flaw.NONE))


def test_a_failed_sweep_or_raise_changes_nothing_on_sqlite() raises:
    """On the SQLite store: Each read and each commit of a sweep, a tick and a raise failing in turn leaves every row and the commit counters as before.
    Catches a sweep or raise that writes part of its work before it fails."""
    a_failed_sweep_or_raise_changes_nothing(SqliteBackend())


def test_a_sweep_that_loses_to_a_raise_is_stale_on_fake() raises:
    """On the in-memory fake: A sweep or tick whose job had its end raised in between is stale and deletes nothing; swept again, the raised job is left.
    Catches a sweep that deletes a job whose retention end was raised after it read the row."""
    a_sweep_that_loses_to_a_raise_is_stale(FakeBackend(Flaw.NONE))


def test_a_sweep_that_loses_to_a_raise_is_stale_on_sqlite() raises:
    """On the SQLite store: A sweep or tick whose job had its end raised in between is stale and deletes nothing; swept again, the raised job is left.
    Catches a sweep that deletes a job whose retention end was raised after it read the row."""
    a_sweep_that_loses_to_a_raise_is_stale(SqliteBackend())


def main() raises:
    test_a_result_is_readable_until_the_retention_end_and_not_after_on_fake()
    test_a_result_is_readable_until_the_retention_end_and_not_after_on_sqlite()
    test_restart_keeps_results_on_fake()
    test_restart_keeps_results_on_sqlite()
    test_a_result_survives_the_end_of_its_allocation_on_fake()
    test_a_result_survives_the_end_of_its_allocation_on_sqlite()
    test_a_boot_raises_floors_and_retention_ends_a_row_to_a_commit_on_fake()
    test_a_boot_raises_floors_and_retention_ends_a_row_to_a_commit_on_sqlite()
    test_retention_ends_are_raised_at_boot_after_a_long_outage_on_fake()
    test_retention_ends_are_raised_at_boot_after_a_long_outage_on_sqlite()
    test_retention_uses_the_injected_clock_on_fake()
    test_retention_uses_the_injected_clock_on_sqlite()
    test_the_result_and_the_state_change_commit_together_on_fake()
    test_the_result_and_the_state_change_commit_together_on_sqlite()
    test_an_overlong_tail_is_cut_on_a_character_boundary_on_fake()
    test_an_overlong_tail_is_cut_on_a_character_boundary_on_sqlite()
    test_ending_an_ended_job_keeps_the_first_result_on_fake()
    test_ending_an_ended_job_keeps_the_first_result_on_sqlite()
    test_a_job_without_a_result_decodes_on_fake()
    test_a_job_without_a_result_decodes_on_sqlite()
    test_sweep_never_lists_a_job_that_has_not_ended_on_fake()
    test_sweep_never_lists_a_job_that_has_not_ended_on_sqlite()
    test_the_tick_deletes_in_batches_and_leaves_what_it_cannot_read_on_fake()
    test_the_tick_deletes_in_batches_and_leaves_what_it_cannot_read_on_sqlite()
    test_a_failed_sweep_or_raise_changes_nothing_on_fake()
    test_a_failed_sweep_or_raise_changes_nothing_on_sqlite()
    test_a_sweep_that_loses_to_a_raise_is_stale_on_fake()
    test_a_sweep_that_loses_to_a_raise_is_stale_on_sqlite()
    print("test_retention: PASS")
