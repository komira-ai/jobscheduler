# The agent-suite scenario `WholeNodeWaitsForQuiet` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: a host held whole is not
# ready while anything is held on it, starts no run of its lease before it is ready and no run of
# another lease at all, and is ready, running its lease's runs, once nothing is held.
#
# Catches: an agent that reports its host ready while a run is held on it (`ReadyWhileBusy`), and one
# that starts a run of another lease on a host held whole (`RunsBesideWholeLease`).

from js_agent_core.suite import Delivery, Notes, SuiteAgent


def test_a_host_held_whole_waits_for_quiet_and_runs_only_its_lease() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("before")
    notes.expect(harness.hold_whole("whole") == Delivery.Delivered, "the hold of the host is delivered")
    notes.expect(
        not harness.whole_ready(),
        "a host is not ready for a whole-node lease while a run is held on it",
    )
    _ = harness.start_whole("early")
    _ = harness.start("beside")
    var seen = harness.observed()
    notes.expect(
        seen.launches_of("early") == 0,
        "a run of the whole-node lease does not start before the host is ready",
    )
    notes.expect(seen.launches_of("beside") == 0, "a run of another lease does not start on a host held whole")
    harness.complete("before")
    for lease in [String("before"), String("early"), String("beside")]:
        _ = harness.ack(lease)
    notes.expect(harness.whole_ready(), "a host is ready for its whole-node lease once nothing is held on it")
    _ = harness.start_whole("whole-run")
    _ = harness.start("other")
    seen = harness.observed()
    notes.expect(seen.is_running("whole-run"), "a run of the whole-node lease starts once the host is ready")
    notes.expect(
        seen.launches_of("other") == 0,
        "a run of another lease does not start on a host that is ready for its lease",
    )
    notes.verdict()


def main() raises:
    test_a_host_held_whole_waits_for_quiet_and_runs_only_its_lease()
    print("test_whole_node_waits_for_quiet: PASS")
