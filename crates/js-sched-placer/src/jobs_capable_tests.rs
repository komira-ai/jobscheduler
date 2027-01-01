//! The warning a walk logs for a queued job that no open host can run: once while the job stays
//! so, naming the rule that left it no host and what it asks that the first open host lacks.

use super::*;
use crate::sizes::curve_rig::capture;

/// The start of the warning.
const WARNING: &str = " WARN no open host can run the job";

/// Behaviour: a job asking for the FUSE device, which neither open host reports, logs one
/// warning in the pass that first finds it no host, naming the job, the rule that left it none
/// (`capabilities`), what it asks that the first open host lacks (`fuse-device=true`) and the
/// number of open hosts, while a job a host can run is placed and logs none; the next pass, the
/// job still queued and still without a host, logs none; a job larger than either host logs its
/// own, naming `size` and nothing it lacks. Catches a job that waits for ever with no line
/// saying why, and a line repeated every pass.
#[test]
fn a_job_no_open_host_can_run_is_warned_of_once_naming_the_rule() {
    let (lines, _guard) = capture();
    let warned = || -> Vec<String> {
        let taken = lines.taken().into_iter();
        taken.filter(|line| line.starts_with(WARNING)).collect()
    };
    let rig = Rig::reporting([&[], &[]]);
    let pass = |ms: u64| {
        rig.at(ms);
        rig.go(&Recorder::default());
    };
    let device = share_with(&rig, "device", |spec| {
        let caps = &mut spec.constraints.capabilities;
        caps.insert("fuse-device".to_owned(), "true".to_owned());
    });
    let plain = share_with(&rig, "plain", |_| {});
    pass(1_000);
    assert_eq!(read(&rig, &device).host, None);
    assert!(read(&rig, &plain).host.is_some());
    let first =
        format!("{WARNING} job=device rule=capabilities unmet=[\"fuse-device=true\"] hosts=2");
    assert_eq!(warned(), [first]);
    pass(2_000);
    assert_eq!(read(&rig, &device).state, JobState::Queued);
    assert_eq!(warned(), Vec::<String>::new());
    let big = share_with(&rig, "big", |spec| {
        let resources = Resources::new(64_000, 1 << 30, 0, None).unwrap();
        spec.needs = Needs::Shape(resources);
    });
    pass(3_000);
    assert_eq!(read(&rig, &big).host, None);
    assert_eq!(
        warned(),
        [format!("{WARNING} job=big rule=size unmet=[] hosts=2")]
    );
}
