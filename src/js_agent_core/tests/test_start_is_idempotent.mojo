# The agent-suite scenario `StartIsIdempotent` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a Start repeated for the
# same lease launches the job once.
#
# Catches: an agent that launches a job again for a repeated Start (`StartRunsTwice`).

from js_agent_core.suite import Notes, SuiteAgent


def test_a_repeated_start_launches_the_job_once() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("lease")
    _ = harness.start("lease")
    var seen = harness.observed()
    notes.expect(seen.launches_of("lease") == 1, "the job is launched once for two Starts")
    notes.expect(seen.is_running("lease"), "the lease is running")
    notes.verdict()


def main() raises:
    test_a_repeated_start_launches_the_job_once()
    print("test_start_is_idempotent: PASS")
