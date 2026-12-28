# The agent-suite scenario `AnsweredResultIsDropped` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios.rs over the fake runtime: a result answered with a
# verdict the agent knows (accepted, duplicate, stale, mismatch) is not sent again; one answered with
# a verdict it does not know is; an answer for a lease with no result, or one the agent does not
# hold, changes nothing.
#
# Catches: an agent that keeps sending a result the scheduler refused as duplicate, stale or a
# mismatch (`KeepsRefusedResult`), and one that drops a result on a verdict it cannot read
# (`DropsUnrecognisedAnswer`).

from js_agent_core.suite import Answer, Delivery, Notes, SuiteAgent


def test_a_known_verdict_ends_the_resending_and_an_unknown_one_does_not() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    for answer in Answer.known():
        var lease = String(answer.name())
        _ = harness.start(lease)
        harness.complete(lease)
        notes.expect(
            harness.answer(lease, answer) == Delivery.Delivered,
            "the answer " + lease + " is delivered",
        )
        harness.heartbeat()
        notes.expect(
            harness.observed().sends(lease) == 1,
            "a result answered " + lease + " is not sent again",
        )
    _ = harness.start("unrecognised")
    harness.complete("unrecognised")
    _ = harness.answer("unrecognised", Answer.Unrecognised)
    harness.heartbeat()
    notes.expect(
        harness.observed().sends("unrecognised") == 2,
        "a result answered with a verdict the agent does not know is sent again",
    )
    _ = harness.start("running")
    _ = harness.answer("running", Answer.Duplicate)
    notes.expect(
        harness.answer("stranger", Answer.Accepted) == Delivery.Delivered,
        "an answer for a lease the agent does not hold is delivered",
    )
    var seen = harness.observed()
    notes.expect(seen.is_running("running"), "an answer for a lease that has no result leaves it running")
    notes.expect(
        seen.launches_of("running") == 1,
        "an answer for a lease that has no result launches nothing more",
    )
    notes.expect(
        seen.sends("stranger") == 0,
        "an answer for a lease the agent does not hold makes no result",
    )
    notes.verdict()


def main() raises:
    test_a_known_verdict_ends_the_resending_and_an_unknown_one_does_not()
    print("test_answered_result_is_dropped: PASS")
