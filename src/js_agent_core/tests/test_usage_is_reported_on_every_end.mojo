# The agent-suite scenario `UsageIsReportedOnEveryEnd` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a job's result carries its
# usage when it ended on its own, failed, or was killed by a stop.
#
# Catches: an agent that drops the usage of a failed job (`DropsUsageOnFailure`) or of a job a stop
# killed (`DropsUsageOnKill`).

from js_agent_core.suite import Notes, SuiteAgent


def test_the_result_carries_the_usage_however_the_job_ended() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start_fenced("ends", "first")
    harness.complete("ends")
    _ = harness.start_fenced("fails", "first")
    harness.fail("fails")
    _ = harness.start_fenced("killed", "first")
    _ = harness.cancel("killed")
    var seen = harness.observed()
    notes.expect(seen.has_usage("ends"), "the result of a job that ended carries its usage")
    notes.expect(seen.has_usage("fails"), "the result of a job that failed carries its usage")
    notes.expect(seen.has_usage("killed"), "the result of a job killed by a stop carries its usage")
    notes.verdict()


def main() raises:
    test_the_result_carries_the_usage_however_the_job_ended()
    print("test_usage_is_reported_on_every_end: PASS")
