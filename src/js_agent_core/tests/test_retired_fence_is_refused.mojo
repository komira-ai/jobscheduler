# The agent-suite scenario `RetiredFenceIsRefused` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a fenced start (a job start
# naming the job and its allocation) repeated while its job runs launches it once; one whose fence
# the agent retired, the job having ended and its result been acknowledged, launches nothing; the
# same job under a new allocation runs.
#
# Catches: an agent that runs a start whose fence it retired (`RunsRetiredFence`), and one that keys
# its retired fences on the job alone and refuses the job's next allocation (`FenceKeyedByJobAlone`).

from js_agent_core.suite import Delivery, Notes, SuiteAgent


def test_a_retired_fence_is_refused_and_a_new_allocation_runs() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start_fenced("job", "first")
    _ = harness.start_fenced("job", "first")
    var seen = harness.observed()
    notes.expect(seen.is_running("job"), "the job runs under its first allocation")
    notes.expect(
        seen.launches_of("job") == 1,
        "a fenced start repeated while the job runs launches it once",
    )
    harness.complete("job")
    notes.expect(
        harness.ack("job") == Delivery.Delivered,
        "the acknowledgement of the result is delivered",
    )
    harness.heartbeat()
    _ = harness.start_fenced("job", "first")
    seen = harness.observed()
    notes.expect(not seen.is_running("job"), "a start whose fence is retired does not run")
    notes.expect(seen.launches_of("job") == 1, "a start whose fence is retired launches nothing")
    _ = harness.start_fenced("job", "second")
    seen = harness.observed()
    notes.expect(seen.is_running("job"), "the same job under a new allocation is a new fence and runs")
    notes.expect(seen.launches_of("job") == 2, "the new fence launches the job once more")
    notes.verdict()


def main() raises:
    test_a_retired_fence_is_refused_and_a_new_allocation_runs()
    print("test_retired_fence_is_refused: PASS")
