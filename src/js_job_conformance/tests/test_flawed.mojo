# =============================================================================
# test_flawed.mojo: the scenarios can fail.
#
# The port of the tests of crates/js-conformance/tests that run the suite
# against a service that breaks one rule (`Defect`): a check that cannot fail
# proves nothing. Each harness here is the real service harness with one hook
# broken (flawed.mojo), and the test names exactly the scenarios that must
# fail against it; every other scenario still passes.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_job_conformance.flawed import (
    ALWAYS_TAKEN,
    Flawed,
    NO_SWEEP,
    NO_TIME,
    OTHER_CLIENT,
    STEP_ERROR,
)
from js_job_conformance.harness import JobHarness
from js_job_conformance.suite import Report, run_all


def _only_fails[H: JobHarness](expected: List[String]) raises -> Report:
    """Runs the suite on `H` and asserts that the scenarios that failed are
    `expected`, in `Scenario::ALL` order."""
    var report = run_all[H]()
    var failed = report.failed()
    assert_equal(len(failed), len(expected), report.text())
    for i in range(len(expected)):
        assert_equal(failed[i], expected[i], report.text())
    return report^


def test_a_step_that_always_reports_taken_fails_the_scenarios_that_see_a_refusal() raises:
    """When every step reports taken, the scenarios that hold a refused move to
    be refused fail: the illegal moves, a retry placed before its wait, a host
    lost twice, a start that cannot fail, and a callback delivered with none
    due. The scenarios that only drive moves still pass."""
    var report = _only_fails[Flawed[ALWAYS_TAKEN]](
        [
            "IllegalMovesAreRefused",
            "RetryOnHostLoss",
            "RetryOnStartFailure",
            "CallbackOnceAfterRetries",
        ]
    )
    assert_true(
        "Place is refused" in report.verdict_of("IllegalMovesAreRefused"),
        report.text(),
    )


def test_a_client_named_other_than_the_caller_fails_only_the_client_scenario() raises:
    """When the harness names a client other than the caller the service
    records, only `ClientIsRecorded` fails, and it names the submit answer, the
    read and the listing."""
    var report = _only_fails[Flawed[OTHER_CLIENT]](["ClientIsRecorded"])
    var verdict = report.verdict_of("ClientIsRecorded")
    assert_equal(
        verdict,
        "ClientIsRecorded: the submit answer names the client; GetJob names"
        " the client; ListJobs names the client",
    )


def test_a_clock_that_does_not_advance_fails_the_scenarios_that_wait() raises:
    """When time never passes, the times of the moves, the retention bound and
    every retry's wait are never reached, so those scenarios fail."""
    var report = _only_fails[Flawed[NO_TIME]](
        [
            "StatesMoveInOrder",
            "RetentionHoldsUntilItsBound",
            "RetryOnHostLoss",
            "RetryOnStartFailure",
            "CallbackOnceAfterRetries",
        ]
    )
    assert_true(
        "the job's times are those of its moves"
        in report.verdict_of("StatesMoveInOrder"),
        report.text(),
    )


def test_a_sweep_that_does_nothing_fails_only_the_retention_scenario() raises:
    """When the sweep deletes nothing, an ended job is never unknown and its id
    is never free: only `RetentionHoldsUntilItsBound` fails."""
    var report = _only_fails[Flawed[NO_SWEEP]](
        ["RetentionHoldsUntilItsBound"]
    )
    assert_true(
        "GetJob after the sweep: was answered, expected NotFound"
        in report.verdict_of("RetentionHoldsUntilItsBound"),
        report.text(),
    )


def test_a_scenario_that_fails_with_no_text_is_named_in_its_verdict() raises:
    """A hook that fails with an error that has no text still fails the
    scenarios that call it, each with its own name and `failed with no text`,
    so a verdict is never empty."""
    var report = run_all[Flawed[STEP_ERROR]]()
    assert_equal(
        report.verdict_of("StatesMoveInOrder"),
        "StatesMoveInOrder: failed with no text",
    )
    assert_true(len(report.failed()) > 0, report.text())


def main() raises:
    test_a_step_that_always_reports_taken_fails_the_scenarios_that_see_a_refusal()
    test_a_client_named_other_than_the_caller_fails_only_the_client_scenario()
    test_a_clock_that_does_not_advance_fails_the_scenarios_that_wait()
    test_a_sweep_that_does_nothing_fails_only_the_retention_scenario()
    test_a_scenario_that_fails_with_no_text_is_named_in_its_verdict()
    print("test_flawed: PASS")
