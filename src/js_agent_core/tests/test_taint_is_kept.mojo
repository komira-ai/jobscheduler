# The agent-suite scenario `TaintIsKept` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: a taint is in every
# heartbeat until acknowledged; the acknowledgement stops the report, not the taint; a restart (a new
# lifecycle over the same runtime and state root) reports it again and the answer to its first
# heartbeat does not clear it; a tainted host refuses a start.
#
# Catches: an agent that stops reporting an unacknowledged taint (`ForgetsUnackedTaint`), one whose
# acknowledgement clears the taint (`AckClearsTaint`), one that forgets its taint at a restart
# (`ForgetsTaintAtRestart`), and one that starts a job on a tainted host (`StartsOnTaintedHost`).

from js_agent_core.suite import Delivery, Notes, SuiteAgent


def test_a_taint_is_reported_until_acknowledged_and_kept_through_a_restart() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    harness.consent_to_host_jobs()
    _ = harness.start_host("host")
    harness.complete("host")
    var reports = harness.observed().taint_reports
    harness.heartbeat()
    notes.expect(
        harness.observed().taint_reports == reports + 1,
        "an unacknowledged taint is in every heartbeat",
    )
    notes.expect(harness.ack_taint() == Delivery.Delivered, "the acknowledgement of the taint is delivered")
    harness.heartbeat()
    var seen = harness.observed()
    notes.expect(seen.taint_reports == reports + 1, "an acknowledged taint is not reported again")
    notes.expect(seen.tainted, "the acknowledgement stops the report, not the taint")
    harness.restart()
    seen = harness.observed()
    notes.expect(
        seen.taint_reports == reports + 2,
        "the first heartbeat after a restart reports the taint again",
    )
    notes.expect(seen.tainted, "a restart, and the answer to its first heartbeat, leave the host tainted")
    _ = harness.start("after")
    seen = harness.observed()
    notes.expect(seen.launches_of("after") == 0, "a tainted host launches no start")
    notes.expect(seen.is_refused("after"), "a tainted host refuses a start")
    notes.verdict()


def main() raises:
    test_a_taint_is_reported_until_acknowledged_and_kept_through_a_restart()
    print("test_taint_is_kept: PASS")
