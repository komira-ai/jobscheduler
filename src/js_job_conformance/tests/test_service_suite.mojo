# =============================================================================
# test_service_suite.mojo: the Mojo job service passes every scenario.
#
# The port of `the_real_job_service_passes_every_conformance_scenario` of
# crates/js-lease-server/src/job_api/conformance_tests.rs: each of the 15
# scenarios runs on a fresh `ServiceHarness` (the real `JobService` over job
# tables on a fake store, one manual clock, hooks that make the moves only the
# server makes), in the order of `Scenario::ALL`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_job_conformance.service_harness import ServiceHarness
from js_job_conformance.suite import SCENARIO_COUNT, run_all, scenario_names


def test_the_real_job_service_passes_every_conformance_scenario() raises:
    """All 15 scenarios pass against the Mojo job service, each on fresh
    tables, and the report names them in `Scenario::ALL` order. The failure
    text lists every scenario's verdict."""
    var report = run_all[ServiceHarness]()
    assert_equal(len(report.names), SCENARIO_COUNT)
    var names = scenario_names()
    for i in range(SCENARIO_COUNT):
        assert_equal(report.names[i], names[i])
    var failed = report.failed()
    assert_true(len(failed) == 0, report.text())


def test_a_report_tells_each_verdict() raises:
    """A passing run's text has `passed` for every scenario, and `verdict_of`
    is empty for each."""
    var report = run_all[ServiceHarness]()
    var text = report.text()
    for name in scenario_names():
        assert_true((name + ": passed\n") in text, text)
        assert_equal(report.verdict_of(name), "")
    assert_equal(report.verdict_of("NoSuchScenario"), "")


def main() raises:
    test_the_real_job_service_passes_every_conformance_scenario()
    test_a_report_tells_each_verdict()
    print("test_service_suite: PASS")
