# The agent-suite scenario `UnackedResultIsResent` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: an unacknowledged result is
# repeated in every heartbeat, including the first on a new connection, and not while the link is
# down; an acknowledged one is not.
#
# Catches: an agent that forgets an unacknowledged result when the connection drops
# (`ForgetsUnackedResult`), and one that keeps sending a result after its acknowledgement.

from js_agent_core.suite import Delivery, Notes, SuiteAgent


def test_an_unacknowledged_result_is_resent_until_it_is_acknowledged() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("lease")
    harness.complete("lease")
    notes.expect(harness.observed().sent_is("lease", 1), "the result is sent when the job ends")
    harness.heartbeat()
    notes.expect(
        harness.observed().sent_is("lease", 2),
        "an unacknowledged result is repeated in the next heartbeat",
    )
    harness.disconnect()
    harness.heartbeat()
    harness.reconnect()
    notes.expect(
        harness.observed().sent_is("lease", 3),
        "an unacknowledged result is sent again on a new connection, and not while it is down",
    )
    notes.expect(harness.ack("lease") == Delivery.Delivered, "the acknowledgement is delivered")
    harness.heartbeat()
    harness.disconnect()
    harness.reconnect()
    notes.expect(harness.observed().sent_is("lease", 3), "an acknowledged result is not sent again")
    notes.verdict()


def main() raises:
    test_an_unacknowledged_result_is_resent_until_it_is_acknowledged()
    print("test_unacked_result_is_resent: PASS")
