# The agent-suite scenario `CleanupFreesTheSlotLast` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: the container and the
# scratch are reported gone before the slot is freed; a container that cannot be removed frees no
# slot and taints the host.
#
# Catches: an agent that frees the slot before the cleanup (`FreesSlotBeforeCleanup`), one that frees
# it after a failed removal (`FreesSlotOnFailedRemoval`), and one that leaves the host untainted after
# a failed removal (`FailedRemovalTaintsNothing`).

from js_agent_core.suite import Cleanup, Notes, SuiteAgent


def test_the_slot_is_freed_last_and_a_failed_removal_keeps_it() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    _ = harness.start("clean")
    harness.complete("clean")
    var steps = harness.observed().cleanup_of("clean")
    notes.expect(
        len(steps) == 3
        and steps[0] == Cleanup.ContainerGone
        and steps[1] == Cleanup.ScratchGone
        and steps[2] == Cleanup.SlotFreed,
        "the container and the scratch are gone before the slot is freed",
    )
    notes.expect(not harness.observed().tainted, "a run whose cleanup passed leaves the host untainted")
    harness.remove_fails("stuck")
    _ = harness.start("stuck")
    harness.complete("stuck")
    var stuck = harness.observed().cleanup_of("stuck")
    var freed = False
    for step in stuck:
        if step == Cleanup.SlotFreed:
            freed = True
    notes.expect(not freed, "a container that could not be removed frees no slot")
    notes.expect(harness.observed().tainted, "a container that could not be removed taints the host")
    notes.verdict()


def main() raises:
    test_the_slot_is_freed_last_and_a_failed_removal_keeps_it()
    print("test_cleanup_frees_the_slot_last: PASS")
