//! What a start the agent refused becomes for a job with no retry policy, through the per-job
//! half of a heartbeat on the job tables alone.

use js_agent_wire::Outcome;
use js_jobs::{JobState, StartFailure};

use super::{Failures, listed_end};
use crate::agent_api::job_rig::{BOOKED, placed, result, spec, tables};

/// A start the agent refused for the host's cause (`input-unavailable`, a code this version does
/// not know, no code) of a job with no retry policy queues the job again as the same job, with
/// the refused attempt in its history marked retried, answers the result accepted and counts no
/// start failure, where a refusal naming the job's own fault (`invalid-job`) ends it failed to
/// start. It catches a job with no policy ended by the host's refusal, and the job's own refusal
/// requeued.
#[test]
fn a_start_refused_for_the_hosts_cause_requeues_a_job_with_no_policy() {
    for (detail, requeued) in [
        (Some("input-unavailable"), true),
        (Some("some-later-code"), true),
        (None, true),
        (Some("invalid-job"), false),
    ] {
        let (_store, jobs) = tables();
        let (job, allocation) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
        let mut refusal = result(
            "job-a",
            &allocation.allocation_id.to_string(),
            Outcome::FailedToStart,
            None,
        );
        refusal.detail = detail.map(str::to_owned);
        let failures = Failures::default();
        let ack = listed_end(&jobs, &failures, refusal);
        assert_eq!(ack, Some(js_agent_wire::Ack::Accepted), "{detail:?}");
        let stored = jobs.get_job(&job.id).unwrap().unwrap();
        let want = match requeued {
            true => JobState::Queued,
            false => JobState::FailedToStart(StartFailure::AgentRefused),
        };
        assert_eq!(stored.state, want, "{detail:?}");
        let attempts = stored.attempt.history();
        assert_eq!(attempts.len(), 1, "{detail:?}");
        assert_eq!(attempts[0].retried, requeued, "{detail:?}");
        assert_eq!(failures.0.lock().unwrap().len(), usize::from(!requeued));
    }
}
