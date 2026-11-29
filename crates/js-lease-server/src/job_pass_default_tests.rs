//! What the job pass does to a job with no retry policy that its host's loss takes from the farm.

use js_jobs::{AllocationStep, JobId, JobState};
use js_types::HostId;

use super::{NEVER, Provider, Seen, clocked_rig, pass};
use crate::agent_api::job_rig::BOOKED;

// Catches a job with no retry policy that the farm loses (its host read absent) ended lost, as
// before the farm's requeue: it is queued again as the same job, at once, with the lost attempt
// in its history and its allocation freed, and no job is reported lost. Its fourth loss ends it.
#[tokio::test]
async fn absent_requeues_a_job_with_no_policy_until_its_fourth_attempt() {
    let mut rig = clocked_rig("pass_absent_default", true, NEVER);
    rig.register("host-a", true);
    let id = rig.place("job-run", "host-a");
    let provider = Provider::default();
    provider.set("host-a", Ok(Seen::Absent));
    for round in 1..=js_jobs::FARM_REQUEUES {
        let passed = pass(&rig, NEVER, &provider);
        assert_eq!(passed.lost, Vec::<JobId>::new(), "round {round}");
        let job = rig.job(&id);
        assert_eq!(job.state, JobState::Queued, "round {round}");
        assert_eq!(
            job.attempt.history().len(),
            usize::try_from(round).unwrap(),
            "round {round}"
        );
        assert_eq!(rig.allocation(&id).step, AllocationStep::Freed);
        let host = HostId::new("host-a").unwrap();
        rig.jobs.place(&id, host, BOOKED).unwrap();
    }
    let passed = pass(&rig, NEVER, &provider);
    assert_eq!(passed.lost, std::slice::from_ref(&id));
    assert_eq!(rig.job(&id).state, JobState::Lost);
}
