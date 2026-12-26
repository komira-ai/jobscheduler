# =============================================================================
# test_flawed_fake.mojo: the job store suite on the in-memory fake, with and
# without a deliberate defect.
#
# The port of the tests of crates/js-jobs/tests/fake_jobs.rs: the correct fake
# passes every check (`the_whole_suite_runs_in_one_pass`), and a fake with a
# deliberate defect fails the check that defect breaks, with the text the Rust
# `should_panic(expected = ..)` pins (a substring of the failing assertion's
# message, which starts with the check's name).
#
# Differences from the Rust tests:
# - `should_panic` is a `try`: the check runs on the flawed fake, the `Error`
#   it raised is caught and must contain the Rust text, and a check that does
#   not fail is a test failure that names the flaw.
# - `job_store_tests!(correct)`, one `#[test]` per check on the correct fake,
#   is the per-check tests of each test_<module>.mojo file.
# =============================================================================

from std.testing import assert_true

from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite import run_job_store_suite
from js_jobs_suite.placement_a import (
    placement_and_allocation_commit_together,
)
from js_jobs_suite.lifecycle_b import (
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit,
)
from js_jobs_suite.lifecycle_a import (
    a_freed_allocation_row_is_kept_as_history,
)
from js_jobs_suite.rows import (
    list_jobs_pages_in_key_order_and_filters_by_state,
)
from js_jobs_suite.races import (
    requeue_loses_to_a_change_of_either_row,
)
from js_jobs_suite.marks_b import (
    end_and_unmark_deletes_both_or_neither,
)
from js_jobs_suite.whole import (
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit,
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark,
)
from js_jobs_suite.prepare_b import (
    a_failed_prepare_drops_its_mark_or_writes_nothing,
    a_failed_prepare_loses_to_a_change_of_either_row,
    a_restarted_prepare_loses_to_a_change_of_either_row,
)


def _expect(flaw: String, got: String, expected: String) raises:
    """Requires that the check on the flawed fake raised an Error holding
    `expected`; an empty `got` is a check that passed."""
    assert_true(
        got.byte_length() > 0,
        String("the check did not fail on the fake with flaw ") + flaw,
    )
    assert_true(
        expected in got,
        String("flaw ") + flaw + String(": expected ") + expected
        + String(" in ") + got,
    )


def test_the_whole_suite_runs_in_one_pass() raises:
    """The fake without a defect passes every check of the suite in one run.
    Catches a fake, or a check, that disagrees with the job store's contract."""
    run_job_store_suite(FakeBackend(Flaw.NONE))


def _run_placement_and_allocation_commit_together(flaw: Flaw) -> String:
    """Runs `placement_and_allocation_commit_together` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        placement_and_allocation_commit_together(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_atomic_placement() raises:
    """Catches a placement whose job and allocation are written in
    separate steps: a store that applies a transaction's operations one
    by one until a precondition fails leaves the job placed with no
    allocation of its own."""
    _expect(
        "PARTIAL_TXN",
        _run_placement_and_allocation_commit_together(Flaw.PARTIAL_TXN),
        "placement_and_allocation_commit_together: the job was placed without its allocation",
    )


def _run_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(flaw: Flaw) -> String:
    """Runs `ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_end() raises:
    """Catches an end and its release written in separate steps: the job
    ends while its allocation stays booked."""
    _expect(
        "PARTIAL_TXN",
        _run_ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(Flaw.PARTIAL_TXN),
        "ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit: the job ended without its allocation",
    )


def _run_a_freed_allocation_row_is_kept_as_history(flaw: Flaw) -> String:
    """Runs `a_freed_allocation_row_is_kept_as_history` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_freed_allocation_row_is_kept_as_history(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_an_acknowledgement_before_the_sync_loses_history() raises:
    """Catches history that is acknowledged and not durable: a restart
    loses the freed row."""
    _expect(
        "ACK_BEFORE_SYNC",
        _run_a_freed_allocation_row_is_kept_as_history(Flaw.ACK_BEFORE_SYNC),
        "a_freed_allocation_row_is_kept_as_history: the history did not survive a restart",
    )


def _run_list_jobs_pages_in_key_order_and_filters_by_state(flaw: Flaw) -> String:
    """Runs `list_jobs_pages_in_key_order_and_filters_by_state` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        list_jobs_pages_in_key_order_and_filters_by_state(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_scan_that_resumes_at_its_token_repeats_a_job() raises:
    """Catches pages that resume at their token instead of past it: a
    job is listed twice."""
    _expect(
        "SCAN_RESUMES_AT_TOKEN",
        _run_list_jobs_pages_in_key_order_and_filters_by_state(Flaw.SCAN_RESUMES_AT_TOKEN),
        "list_jobs_pages_in_key_order_and_filters_by_state: the pages do not concatenate",
    )


def _run_requeue_loses_to_a_change_of_either_row(flaw: Flaw) -> String:
    """Runs `requeue_loses_to_a_change_of_either_row` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        requeue_loses_to_a_change_of_either_row(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_requeue() raises:
    """Catches a requeue whose job and allocation are written in
    separate steps: the job goes back to queued while its allocation
    stays booked."""
    _expect(
        "PARTIAL_TXN",
        _run_requeue_loses_to_a_change_of_either_row(Flaw.PARTIAL_TXN),
        "requeue_loses_to_a_change_of_either_row: the job was requeued without its allocation",
    )


def _run_end_and_unmark_deletes_both_or_neither(flaw: Flaw) -> String:
    """Runs `end_and_unmark_deletes_both_or_neither` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        end_and_unmark_deletes_both_or_neither(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_end_and_unmark() raises:
    """Catches an end and its mark's delete written in separate steps:
    the job is cancelled while the mark it held stays."""
    _expect(
        "PARTIAL_TXN",
        _run_end_and_unmark_deletes_both_or_neither(Flaw.PARTIAL_TXN),
        "end_and_unmark_deletes_both_or_neither: the job ended without its mark's delete",
    )


def _run_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(flaw: Flaw) -> String:
    """Runs `a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_placement_that_drops_a_mark() raises:
    """Catches a placement and its mark's delete written in separate
    steps: the job is placed while the mark it held stays."""
    _expect(
        "PARTIAL_TXN",
        _run_a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(Flaw.PARTIAL_TXN),
        "a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark: the job was placed without its mark's delete",
    )


def _run_a_failed_prepare_loses_to_a_change_of_either_row(flaw: Flaw) -> String:
    """Runs `a_failed_prepare_loses_to_a_change_of_either_row` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_failed_prepare_loses_to_a_change_of_either_row(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_failed_prepare() raises:
    """Catches a failed prepare whose job and allocation are written in
    separate steps: the job goes back to queued while its allocation
    stays booked."""
    _expect(
        "PARTIAL_TXN",
        _run_a_failed_prepare_loses_to_a_change_of_either_row(Flaw.PARTIAL_TXN),
        "a_failed_prepare_loses_to_a_change_of_either_row: the job was requeued without its allocation",
    )


def _run_a_failed_prepare_drops_its_mark_or_writes_nothing(flaw: Flaw) -> String:
    """Runs `a_failed_prepare_drops_its_mark_or_writes_nothing` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_failed_prepare_drops_its_mark_or_writes_nothing(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_a_failed_prepare_that_drops_a_mark() raises:
    """Catches a failed prepare and its mark's delete written in
    separate steps: the job goes back to queued while the mark it had
    stays."""
    _expect(
        "PARTIAL_TXN",
        _run_a_failed_prepare_drops_its_mark_or_writes_nothing(Flaw.PARTIAL_TXN),
        "a_failed_prepare_drops_its_mark_or_writes_nothing: the job was requeued without its mark's delete",
    )


def _run_a_restarted_prepare_loses_to_a_change_of_either_row(flaw: Flaw) -> String:
    """Runs `a_restarted_prepare_loses_to_a_change_of_either_row` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_restarted_prepare_loses_to_a_change_of_either_row(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_an_atomic_restart_of_a_prepare() raises:
    """Catches a restart whose allocation and job check are applied in
    separate steps: the deadline moves though the job changed."""
    _expect(
        "PARTIAL_TXN",
        _run_a_restarted_prepare_loses_to_a_change_of_either_row(Flaw.PARTIAL_TXN),
        "a_restarted_prepare_loses_to_a_change_of_either_row: the deadline moved though the job changed",
    )


def _run_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(flaw: Flaw) -> String:
    """Runs `a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit` on the fake with `flaw`; returns the text of the
    Error it raised, empty when it passed."""
    try:
        a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_partial_transaction_breaks_the_cancel_of_a_marked_job() raises:
    """Catches a cancel and its mark's delete written in separate steps:
    the queued job is cancelled while the mark it held stays."""
    _expect(
        "PARTIAL_TXN",
        _run_a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(Flaw.PARTIAL_TXN),
        "a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit: the job was cancelled without its mark's delete",
    )


def main() raises:
    test_the_whole_suite_runs_in_one_pass()
    test_a_partial_transaction_breaks_atomic_placement()
    test_a_partial_transaction_breaks_an_atomic_end()
    test_an_acknowledgement_before_the_sync_loses_history()
    test_a_scan_that_resumes_at_its_token_repeats_a_job()
    test_a_partial_transaction_breaks_an_atomic_requeue()
    test_a_partial_transaction_breaks_an_atomic_end_and_unmark()
    test_a_partial_transaction_breaks_an_atomic_placement_that_drops_a_mark()
    test_a_partial_transaction_breaks_an_atomic_failed_prepare()
    test_a_partial_transaction_breaks_a_failed_prepare_that_drops_a_mark()
    test_a_partial_transaction_breaks_an_atomic_restart_of_a_prepare()
    test_a_partial_transaction_breaks_the_cancel_of_a_marked_job()
    print("test_flawed_fake: PASS")
