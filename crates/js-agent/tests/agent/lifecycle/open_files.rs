//! A running job past its share of the host's open-file table through the lifecycle: the
//! runtime says so (`Runtime::open_files_over`, as a native run's sample of its processes
//! finds), the lifecycle notes it once, stops the job with the stop grace, and the job ends
//! `killed` with the detail `open-files-over`; a job that ended by itself first keeps its own
//! end, and the other jobs run on.

use js_agent::lifecycle::{Event, Finding, code};
use js_agent::mac_usage::open_files::OPEN_FILES_LABEL;
use js_agent_wire::{Outcome, refusal};

use super::deferring::Deferring;
use super::per_job::{job_start, listing, start};
use super::{GRACE, Harness, names};

/// What a native runtime says of a run past its share (`OverShare`'s text).
const WHY: &str = "its 3 processes held 900 open files together, more than its share of the \
                   host's open-file table, 400 (the most in one process: 300)";

/// The findings `events` hold about `run_id`, as (code, message).
fn findings(events: &[Event], run_id: &str) -> Vec<(&'static str, String)> {
    let about = |finding: &Finding| finding.run_id.as_deref() == Some(run_id);
    events
        .iter()
        .filter_map(|event| match event {
            Event::Finding(finding) if about(finding) => {
                Some((finding.code, finding.message.clone()))
            }
            _ => None,
        })
        .collect()
}

/// Proves that a running job whose runtime says it is past its share of the open-file table
/// is noted `open-files-over` once, naming the run and what its processes held, is stopped at
/// that step with the stop grace, and ends `killed` with no exit code and the detail
/// `open-files-over` (the job's own end, not a host stop, and no input failure); and that a
/// job beside it within its share runs on and is not stopped. Catches a job past its share
/// left to fill the host's table, a stop reported as the job's own failure or as the host's,
/// and a stop of the wrong job.
#[test]
fn a_job_past_its_open_file_share_is_stopped_and_ends_killed_saying_so() {
    let (mut h, gate) = Deferring::harness("open-files-over");
    for job_id in ["j1", "j2"] {
        let started = names(&h.apply(vec![job_start(start(job_id))]));
        assert_eq!(started, [format!("started {job_id}")]);
    }
    assert!(h.fake.stops().is_empty());
    gate.over_open_files("c1", WHY);
    let events = h.life.step();
    assert_eq!(
        findings(&events, "j1"),
        [(code::OPEN_FILES_OVER, format!("run j1: {WHY}"))]
    );
    assert_eq!(findings(&events, "j2"), []);
    assert!(
        names(&events).contains(&"result j1".to_owned()),
        "{events:?}"
    );
    assert_eq!(h.fake.stops(), [("c1".to_owned(), GRACE)]);
    let result = listing(&h, "j1").result.expect("a result");
    assert_eq!((result.outcome, result.exit_code), (Outcome::Killed, None));
    assert_eq!(result.detail.as_deref(), Some(refusal::OPEN_FILES_OVER));
    assert_eq!(result.input_failure, None);
    assert_eq!(listing(&h, "j2").result, None, "the other job runs on");
    let later = h.life.step();
    assert_eq!(findings(&later, "j1"), [], "noted once");
    assert_eq!(h.fake.stops(), [("c1".to_owned(), GRACE)], "stopped once");
}

/// Proves that a job that ended by itself before the lifecycle looked keeps its own end, a
/// success with its exit code and no detail, though its runtime says it was past its share:
/// nothing is stopped and nothing is noted. Catches an exit read as a stop the agent never
/// sent.
#[test]
fn a_job_that_ended_by_itself_first_keeps_its_own_end() {
    let (mut h, gate) = Deferring::harness("open-files-ended");
    assert_eq!(
        names(&h.apply(vec![job_start(start("j1"))])),
        ["started j1"]
    );
    gate.over_open_files("c1", WHY);
    h.fake.exit("j1", 0);
    let events = h.life.step();
    assert_eq!(findings(&events, "j1"), []);
    assert!(h.fake.stops().is_empty());
    let result = listing(&h, "j1").result.expect("a result");
    assert_eq!(
        (result.outcome, result.exit_code),
        (Outcome::Succeeded, Some(0))
    );
    assert_eq!(result.detail, None);
}

/// Proves that a job start whose booking charges it 16384 open files makes its run labelled
/// with that charge, which a native runtime sets as each process's `RLIMIT_NOFILE` (soft and
/// hard) and holds the processes' sum to; and that a start that carries no charge (an older
/// server's, or one placed on a host that books no open files) makes a run with no such label,
/// which the runtime holds to its slot's share. Catches a charge the agent drops between the
/// start and the run, which would hold a job that asked for 16384 to the share of 2457.
#[test]
fn a_job_starts_labelled_with_the_open_files_its_booking_charges() {
    let mut h = Harness::new("open-files-charged");
    let mut charged = start("j1");
    charged.booked.open_files = Some(16_384);
    let started = names(&h.apply(vec![job_start(charged), job_start(start("j2"))]));
    assert_eq!(started, ["started j1", "started j2"]);
    let made = h.fake.created();
    let label = |n: usize| made[n].labels.get(OPEN_FILES_LABEL).cloned();
    assert_eq!(label(0), Some("16384".to_owned()));
    assert_eq!(label(1), None);
}
