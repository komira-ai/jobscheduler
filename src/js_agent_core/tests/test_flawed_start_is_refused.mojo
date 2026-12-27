# The agent-suite scenario `FlawedStartIsRefused` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a start with no wall time, a
# reserved label, a fence with no allocation, a mount outside the agent's roots, a GPU on an agent
# with none, or a VM on an agent with no VM backend is refused and launches nothing; a well-formed
# start after them runs.
#
# Catches: an agent that launches a start breaking any one of those six rules (`RunsFlawedStart`,
# one per flaw), and one that stops taking starts after refusing one.

from js_agent_core.suite import Delivery, Flaw, Notes, SuiteAgent


def test_each_flawed_start_is_refused_and_a_sound_one_runs() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    for flaw in Flaw.all():
        var lease = String(flaw.name())
        notes.expect(
            harness.start_flawed(lease, flaw) == Delivery.Delivered,
            "the start with " + lease + " is delivered",
        )
        var seen = harness.observed()
        notes.expect(seen.launches_of(lease) == 0, "a start with " + lease + " launches nothing")
        notes.expect(seen.is_refused(lease), "a start with " + lease + " is refused")
    _ = harness.start("sound")
    notes.expect(harness.observed().is_running("sound"), "a well-formed start after the refused ones runs")
    notes.verdict()


def main() raises:
    test_each_flawed_start_is_refused_and_a_sound_one_runs()
    print("test_flawed_start_is_refused: PASS")
