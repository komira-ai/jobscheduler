# The agent-suite scenario `HostJobNeedsConsent` (docs/design/agent-suite.md), ported from
# crates/js-conformance/src/agent/scenarios/host.rs over the fake runtime: a start whose job may
# change the host is refused, launches nothing and taints nothing until the operator consents;
# after the consent it runs.
#
# Catches: an agent that runs a host job without the operator's consent (`RunsHostWithoutConsent`),
# and one that taints its host for a host start it refused.

from js_agent_core.suite import Delivery, Notes, SuiteAgent


def test_a_host_start_runs_only_after_the_operators_consent() raises:
    var harness = SuiteAgent()
    var notes = Notes()
    notes.expect(harness.start_host("unconsented") == Delivery.Delivered, "the host start is delivered")
    var seen = harness.observed()
    notes.expect(
        seen.launches_of("unconsented") == 0,
        "a host start without the operator's consent launches nothing",
    )
    notes.expect(seen.is_refused("unconsented"), "a host start without the operator's consent is refused")
    notes.expect(not seen.tainted, "a refused host start leaves the host untainted")
    harness.consent_to_host_jobs()
    _ = harness.start_host("consented")
    notes.expect(
        harness.observed().launches_of("consented") == 1,
        "a host start after the operator's consent is launched",
    )
    notes.verdict()


def main() raises:
    test_a_host_start_runs_only_after_the_operators_consent()
    print("test_host_job_needs_consent: PASS")
