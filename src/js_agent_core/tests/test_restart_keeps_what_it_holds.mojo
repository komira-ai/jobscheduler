# The agent-suite scenario `RestartKeepsWhatItHolds` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: the first heartbeat after
# a restart (a new lifecycle over the same runtime and state root, which takes over the containers
# it made) lists the run that kept running, which is not launched again, and repeats the
# unacknowledged result.
#
# Catches: an agent that forgets its runs at a restart (`ForgetsRunsAtRestart`) or launches them
# again, and one that forgets its unacknowledged results (`ForgetsResultsAtRestart`).

from js_agent_core.suite import Notes, SuiteAgent


def test_a_restart_lists_the_run_that_kept_running_and_repeats_the_result() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("running")
    _ = harness.start("ended")
    harness.complete("ended")
    var before = harness.observed().sends("ended")
    harness.restart()
    var seen = harness.observed()
    notes.expect(
        seen.is_running("running"),
        "the first heartbeat after a restart lists the run that kept running",
    )
    notes.expect(
        seen.launches_of("running") == 1,
        "a run that kept running through a restart is not launched again",
    )
    notes.expect(
        seen.sends("ended") == before + 1,
        "the first heartbeat after a restart repeats the unacknowledged result",
    )
    notes.verdict()


def main() raises:
    test_a_restart_lists_the_run_that_kept_running_and_repeats_the_result()
    print("test_restart_keeps_what_it_holds: PASS")
