//! The egress class of a job start (`JobStartSpec::egress_class`) as the runtime is told it: a
//! label on the run the lifecycle asks the runtime to create, which the crun runtime reads to
//! choose the allow-list its wiring uses and which is kept with the run for an agent that
//! adopts it.

use js_agent::lifecycle::egress_label;
use js_agent_wire::EgressClass;

use super::Harness;
use super::per_job::{job_start, start};

/// Asserts that a start of the class `target` is created with the egress class label and the
/// value the runtime reads, and that a start of no class is created without the label (so a
/// job of the default class is wired as it always was). Catches a class dropped between the
/// start and the run's creation, and a start of no class that is given one.
#[test]
fn a_start_of_the_class_target_is_created_with_the_egress_class_label() {
    let mut h = Harness::new("egress-class-label");
    let mut target = start("t1");
    target.egress_class = Some(EgressClass::Target);
    h.apply(vec![job_start(target), job_start(start("d1"))]);
    let made = h.fake.created();
    let labels_of = |run: &str| {
        made.iter()
            .find(|spec| spec.run_id == run)
            .map(|spec| spec.labels.clone())
            .expect("a run was created")
    };
    assert_eq!(
        labels_of("t1")[egress_label::EGRESS_CLASS],
        egress_label::EGRESS_TARGET
    );
    assert_eq!(egress_label::EGRESS_TARGET, "target");
    assert!(!labels_of("d1").contains_key(egress_label::EGRESS_CLASS));
}
