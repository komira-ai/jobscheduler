# The agent-suite scenario `HostJobTaintsWhateverItsEnd` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: a host job leaves the host
# tainted when it passed, failed, or was cancelled, each on a fresh host.
#
# Catches: an agent that taints its host only when a host job succeeds (`HostJobTaintsOnlyOnSuccess`).

from js_agent_core.suite import Notes, SuiteAgent


def test_a_host_job_taints_the_host_however_it_ends() raises:
    var notes = Notes()
    var ends: List[String] = [String("Completes"), String("Fails"), String("IsCancelled")]
    for end in ends:
        var harness = SuiteAgent()
        harness.consent_to_host_jobs()
        _ = harness.start_host("host")
        if end == "Completes":
            harness.complete("host")
        elif end == "Fails":
            harness.fail("host")
        else:
            _ = harness.cancel("host")
        notes.expect(harness.observed().tainted, "a host job that " + end + " leaves the host tainted")
    notes.verdict()


def main() raises:
    test_a_host_job_taints_the_host_however_it_ends()
    print("test_host_job_taints_whatever_its_end: PASS")
