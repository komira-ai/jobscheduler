//! A start the agent refused with its reason after the code: the job's end is read by the
//! code, the part of the detail before its first `:`, and keeps the detail whole.

use js_agent_wire::Outcome;
use js_jobs::{JobEnd, JobState, StartFailure};

use super::end_of;
use super::tests::{Failures, ended, listed_end};
use crate::agent_api::job_rig::{BOOKED, placed, result, spec, spec_once, tables};

/// The detail of an `input-unavailable` refusal from an agent that sends its reason.
const WITH_REASON: &str =
    "input-unavailable: the job cannot reach the source of <path>: Permission denied (os error 13)";

/// A refusal `input-unavailable` with the agent's reason after the code is the host's input
/// failing, keeping the detail whole, while a code that only starts with `input-unavailable`
/// is the agent's refusal. It catches a refusal of the host's input blamed on the agent once
/// its reason follows the code, and a code matched by its first letters.
#[test]
fn a_reason_after_the_input_unavailable_code_keeps_the_failure_the_hosts_input() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let refused = |detail: &str| {
        let mut refusal = ended(Outcome::FailedToStart, None);
        refusal.detail = Some(detail.to_owned());
        end_of(&job, &refusal)
    };
    let kept = |failure, detail: &str| {
        Some(JobEnd::Refused {
            failure,
            detail: detail.to_owned(),
        })
    };
    assert_eq!(
        refused(WITH_REASON),
        kept(StartFailure::InputUnavailable, WITH_REASON)
    );
    assert_eq!(
        refused("input-unavailable-later: why"),
        kept(StartFailure::AgentRefused, "input-unavailable-later: why")
    );
}

/// A start the agent refused `input-unavailable` with its reason (a host path replaced, as
/// the agent sends it) ends the job failed to start for its input, stores the detail whole as
/// the start failure detail, and counts the start failure once as the input's. It catches a
/// reason the job's record drops and a refusal counted as the agent's once a reason follows
/// the code.
#[test]
fn a_refused_start_with_its_reason_is_stored_whole_and_counted_as_the_inputs() {
    let detail = "input-unavailable: <path>: No such file or directory (os error 2)";
    let (_store, jobs) = tables();
    // One attempt: a job with no policy would be requeued by the farm's requeue after a refusal of
    // the host's input, and this test reads how the job ends.
    let (job, allocation) = placed(&jobs, "job-a", "host-a", spec_once(), BOOKED);
    let allocation = allocation.allocation_id.to_string();
    let mut refusal = result("job-a", &allocation, Outcome::FailedToStart, None);
    refusal.detail = Some(detail.to_owned());
    let failures = Failures::default();
    let ack = listed_end(&jobs, &failures, refusal);
    assert_eq!(ack, Some(js_agent_wire::Ack::Accepted));
    let stored = jobs.get_job(&job.id).unwrap().unwrap();
    let input = StartFailure::InputUnavailable;
    assert_eq!(stored.state, JobState::FailedToStart(input));
    assert_eq!(stored.start_failure_detail.as_deref(), Some(detail));
    assert_eq!(*failures.0.lock().unwrap(), [input]);
}
