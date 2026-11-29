//! The place in the queue a submitted job asks for (`validate.rs`): its queue lead and the
//! earlier job it reruns, passed on beside the job, and the field a bad rerun id is refused by.

use std::time::Duration;

use js_callback::AddressRule;
use js_jobs::{JobId, QueueHint};
use js_proto::v1;

use super::{Fault, Valid, job};
use crate::job_api::writes_rig::{CEILING, wire};

/// The job `spec` changed by `change` becomes, or its fault.
fn checked(change: impl FnOnce(&mut v1::JobSpec)) -> Result<Valid, Fault> {
    let mut spec = wire("job-1");
    change(&mut spec);
    job(Some(&spec), CEILING, &AddressRule::new([]))
}

/// Asserts that the place in the queue a job asks for is passed on as given, outside the job:
/// the lead in seconds whole (none, one second, and the largest the wire carries, which the
/// store cuts), the earlier job it reruns by its id, and none when the id is empty; and that a
/// rerun id that is no job id is refused naming spec.rerunOf, never recorded as a job without
/// it. It catches the lead or the rerun dropped, read in another unit, or made part of the job
/// (a resubmit with another lead would then be another job).
#[test]
fn the_place_a_job_asks_for_in_the_queue_is_passed_on_beside_the_job() {
    let plain = checked(|_| {}).expect("the job is valid");
    assert_eq!(plain.hint, QueueHint::default());
    for secs in [0, 1, u32::MAX] {
        let asked = checked(|spec| {
            spec.queue_lead_seconds = secs;
            spec.rerun_of = "k1-7-1".to_owned();
        })
        .expect("the job is valid");
        assert_eq!(
            asked.hint,
            QueueHint {
                lead: Duration::from_secs(u64::from(secs)),
                rerun_of: Some(JobId::parse("k1-7-1").unwrap()),
            },
            "{secs}"
        );
        assert_eq!(asked.spec, plain.spec, "{secs}: the hint changed the job");
    }
    let long = "a".repeat(64);
    for rerun in [long.as_str(), "a b", "a/b", "é"] {
        let refused = checked(|spec| spec.rerun_of = rerun.to_owned()).expect_err("refused");
        assert_eq!(refused, Fault::Field("spec.rerunOf"), "{rerun:?}");
    }
}
