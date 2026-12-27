# The agent-suite scenario `TaintingCheckTaintsOnItsOwn` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: a process of the job's
# user left after the job, and a check that could not run, each taint the host on its own, are a
# finding of the run, and keep its slot (each on a fresh host).
#
# Catches: an agent whose post-job check finding of a leftover process taints nothing
# (`LeftoverProcessTaintsNothing`), and one that passes a check that could not run (`UnrunCheckPasses`).

from js_agent_core.suite import Cleanup, HostCheck, Notes, SuiteAgent


def test_each_check_finding_taints_is_a_finding_and_keeps_the_slot() raises:
    var notes = Notes()
    for check in HostCheck.all():
        var name = String(check.name())
        var harness = SuiteAgent()
        _ = harness.start("job")
        harness.check_finds("job", check)
        harness.complete("job")
        var seen = harness.observed()
        notes.expect(seen.tainted, "a check that finds " + name + " taints the host on its own")
        notes.expect(seen.has_finding("job"), "a check that finds " + name + " is a finding of the run")
        var freed = False
        for step in seen.cleanup_of("job"):
            if step == Cleanup.SlotFreed:
                freed = True
        notes.expect(not freed, "a check that finds " + name + " keeps the run's slot")
    notes.verdict()


def main() raises:
    test_each_check_finding_taints_is_a_finding_and_keeps_the_slot()
    print("test_tainting_check_taints_on_its_own: PASS")
