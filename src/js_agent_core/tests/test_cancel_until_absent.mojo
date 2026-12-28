# The agent-suite scenario `CancelUntilAbsent` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a Cancel lost on a dropped
# connection changes nothing; resent while the lease is listed, the lease leaves the listing; a
# further Cancel is harmless, and a Start for the cancelled id does not run (the id is retired).
#
# Catches: a cancelled lease that stays listed (`CancelKeepsListed`), and an agent that forgets
# the ids it retired and runs a later Start of one (`ForgetsRetiredIds`).

from js_agent_core.suite import Delivery, Notes, SuiteAgent

# How many times the scenario resends a Cancel while the lease is still listed.
comptime CANCEL_ROUNDS = 3


def test_a_cancel_resent_until_absent_retires_the_lease() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("lease")
    harness.disconnect()
    notes.expect(
        harness.cancel("lease") == Delivery.Lost,
        "a Cancel on a dropped connection is not delivered",
    )
    harness.reconnect()
    notes.expect(
        harness.observed().is_running("lease"),
        "a Cancel that never arrived left the lease running",
    )
    for _ in range(CANCEL_ROUNDS):
        if harness.observed().is_running("lease"):
            _ = harness.cancel("lease")
        harness.advance(1_000)
    notes.expect(
        not harness.observed().is_running("lease"),
        "the lease left the listing after the Cancel was resent",
    )
    notes.expect(
        harness.cancel("lease") == Delivery.Delivered,
        "a Cancel for an absent lease is acknowledged",
    )
    _ = harness.start("lease")
    var seen = harness.observed()
    notes.expect(
        not seen.is_running("lease"),
        "a cancelled lease id is retired: a later Start does not run it",
    )
    notes.expect(seen.launches_of("lease") == 1, "a Cancel and a later Start launch nothing more")
    notes.verdict()


def main() raises:
    test_a_cancel_resent_until_absent_retires_the_lease()
    print("test_cancel_until_absent: PASS")
