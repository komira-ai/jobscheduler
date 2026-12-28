# The agent-suite scenario `SilenceKeepsRunningLeases` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime and the manual clock: after
# twice the agent's own fence window of silence (its `--silence-stop` bound, 300 s by default) the
# running lease still runs and is not reported fenced; its own end during the silence is reported
# once the connection is back. The clock is the harness's: nothing sleeps.
#
# Catches: an agent that stops a running job for the scheduler's silence (`StopsRunningOnSilence`),
# and one that loses a result made while the connection was down.

from js_agent_core.suite import DAY_MS, Notes, SuiteAgent


def test_a_running_lease_runs_on_through_twice_the_window_of_silence() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    var window = DAY_MS // 2
    var told = harness.fence_window()
    if told:
        window = told.value()
    _ = harness.start("lease")
    harness.contact()
    harness.disconnect()
    harness.advance(window)
    harness.advance(window)
    var seen = harness.observed()
    notes.expect(seen.is_running("lease"), "the lease still runs after twice the window of silence")
    notes.expect(not seen.is_fenced("lease"), "the lease is not reported fenced after a silence")
    harness.complete("lease")
    harness.reconnect()
    notes.expect(
        harness.observed().sends("lease") > 0,
        "the result of the lease's own end is sent once the connection is back",
    )
    notes.verdict()


def test_the_fence_window_is_the_agents_silence_bound() raises:
    """The harness reports the agent's own default silence bound as its fence window, so the
    scenario runs against the number the agent ships with, and its clock starts at 0. Catches: a
    harness that passes the scenario with a window of its own."""
    var harness = SuiteAgent()
    var window = harness.fence_window()
    if not window or window.value() != 300_000:
        raise Error("the fence window is not the agent's silence bound of 300000 ms")
    if harness.now() != 0:
        raise Error("the harness clock does not start at 0")


def main() raises:
    test_a_running_lease_runs_on_through_twice_the_window_of_silence()
    test_the_fence_window_is_the_agents_silence_bound()
    print("test_silence_keeps_running_leases: PASS")
