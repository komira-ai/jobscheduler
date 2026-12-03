//! The brake on mass absence in the job pass of the tick, end to end: a server holding the job
//! tables on one manual clock, hosts registered by their hellos, their `node/` rows deleted as
//! the scaler's removal deletes them, and each host read from its row ([`super::Rows`]), the
//! production reading. Nothing sleeps.

use std::sync::Arc;
use std::time::Duration;

use js_jobs::{AllocationStep, EndReason, JobId, JobSpec, JobState};
use js_types::{HostId, Monotonic, RetryPolicy};

use crate::agent_api::job_rig::{BOOKED, Rig, clocked_rig, placed, spec};
use crate::api::rig::{Lines, process_sink};
use crate::job_expiry::JobLimits;
use crate::metrics::{Meter, Recorder};
use crate::store_health::Pass;

/// The registry's grace: a host not heard for longer is silent.
const GRACE: Duration = Duration::from_millis(js_agent_wire::DEFAULT_GRACE_MS);

/// Limits long enough that no job of a test runs out of time.
const NEVER: JobLimits = JobLimits {
    max_queue_wait: Duration::from_secs(365 * 24 * 3600),
    start_timeout: Duration::from_secs(365 * 24 * 3600),
    ..JobLimits::DEFAULT
};

/// The meter's clock, which never moves: the tests here time nothing.
#[derive(Debug)]
struct Still;

impl Monotonic for Still {
    fn reading(&self) -> Duration {
        Duration::ZERO
    }
}

/// The spec of the tests' jobs: a retry policy of one attempt, the opt-out of the farm's
/// default requeue, so a job whose host is settled is lost rather than queued again.
fn once() -> JobSpec {
    let one = RetryPolicy {
        max_attempts: 1,
        initial_backoff: None,
        max_backoff: None,
    };
    JobSpec {
        retry: Some(one),
        ..spec()
    }
}

/// A server of `count` registered hosts (its pool takes four at most), `host-0` to `host-<count - 1>`, each holding one placed
/// job named after it, whose agent side counts on the recorder returned: the rig, the hosts,
/// their jobs and the recorder.
fn farm(name: &str, count: usize) -> (Rig, Vec<HostId>, Vec<JobId>, Arc<Recorder>) {
    let mut rig = clocked_rig(name, false, NEVER);
    let recorder = Arc::new(Recorder::default());
    rig.agents
        .set_meter(Meter::new(recorder.clone(), Arc::new(Still)));
    let mut hosts = Vec::new();
    let mut ids = Vec::new();
    for at in 0..count {
        let host = format!("host-{at}");
        rig.register(&host, true);
        let job = placed(&rig.jobs, &format!("job-{at}"), &host, once(), BOOKED).0;
        ids.push(job.id);
        hosts.push(HostId::new(&host).unwrap());
    }
    (rig, hosts, ids, recorder)
}

/// Deletes the `node/` row of each of `hosts` at the version it stands at, as the scaler's
/// removal of a host whose machine the cloud confirmed gone does.
fn delete_rows(rig: &Rig, hosts: &[HostId]) {
    for host in hosts {
        let row = rig.jobs.read_node(host).unwrap().unwrap();
        assert_eq!(rig.jobs.forget_node(host, row.version), Ok(true));
    }
}

/// Runs the server's job pass, which must run.
fn job_pass(rig: &Rig) {
    assert!(matches!(rig.agents.job_pass(), Some(Pass::Ran(_))));
}

/// The jobs of `ids` that are lost with their allocation freed for the host's absence, and
/// asserts that every other is placed with its allocation booked.
fn lost_of(rig: &Rig, ids: &[JobId]) -> Vec<JobId> {
    let mut lost = Vec::new();
    for id in ids {
        match rig.states(id) {
            (JobState::Lost, AllocationStep::Freed) => {
                assert_eq!(rig.allocation(id).end_reason, Some(EndReason::HostAbsent));
                lost.push(id.clone());
            }
            states => assert_eq!(states, (JobState::Placed, AllocationStep::Booked), "{id}"),
        }
    }
    lost
}

// Four hosts hold allocations and every one of their rows is deleted at once, as a table
// restored without its node rows reads: the server's job pass ends nothing, logs one error
// line naming the counts and the four hosts, counts the pass and sets the gauge to four, and
// the next pass holds them again. Catches a pass that ends every running job of the farm when
// the store loses its node rows, and a brake that says nothing.
#[test]
fn a_pass_over_a_store_without_its_node_rows_ends_no_job() {
    let lines = Lines::default();
    process_sink();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_ansi(false)
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let (rig, hosts, ids, recorder) = farm("brake_all_rows", 4);
    lines.take();
    delete_rows(&rig, &hosts);

    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (1, 4));
    let text = lines.take();
    let errors: Vec<&str> = text.lines().filter(|line| line.contains("ERROR")).collect();
    assert_eq!(errors.len(), 1, "{text}");
    let names: Vec<String> = hosts
        .iter()
        .map(|host| format!("{:?}", host.as_str()))
        .collect();
    let named = format!("absent=4 holding=4 hosts=[{}]", names.join(", "));
    assert!(errors[0].contains(&named), "{text}");
    assert!(
        errors[0].contains("POST /v1/hosts/{host}/absent/settle"),
        "{text}"
    );

    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (2, 4));
}

// Three of four rows are deleted: the pass ends nothing and holds the three. Two of the three
// hosts then say hello again, writing their rows: one of four is absent, so the next pass
// loses that host's job, once, and the gauge goes back to 0. Catches a brake that a returning
// row does not release, a release that ends the hosts that came back, and a gauge left set.
#[test]
fn rows_that_come_back_release_the_brake_for_the_host_still_absent() {
    let (mut rig, hosts, ids, recorder) = farm("brake_three_rows", 4);
    delete_rows(&rig, &hosts[..3]);
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (1, 3));

    rig.advance(GRACE + Duration::from_secs(1));
    for host in &hosts[..2] {
        rig.register(host.as_str(), true);
    }
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), [ids[2].clone()]);
    assert_eq!(recorder.absent_brakes(), (1, 0));
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), [ids[2].clone()]);
}
// The farms of one and two hosts. A farm of one host whose row is deleted loses the host's
// job at the next pass: one absent host is never held, so a single-host installation is
// never braked. Of two hosts, one deleted is lost too (half is not more than half), and both
// deleted at once are held. Catches a brake that would hold a single-host farm for ever, and
// one that holds one host of two.
#[test]
fn a_farm_of_one_host_is_never_held_and_of_two_only_both_are() {
    let (rig, hosts, ids, recorder) = farm("brake_one_host", 1);
    delete_rows(&rig, &hosts);
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), ids);
    assert_eq!(recorder.absent_brakes(), (0, 0));

    let (rig, hosts, ids, recorder) = farm("brake_two_hosts_one", 2);
    delete_rows(&rig, &hosts[..1]);
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), ids[..1]);
    assert_eq!(recorder.absent_brakes(), (0, 0));

    let (rig, hosts, ids, recorder) = farm("brake_two_hosts_both", 2);
    delete_rows(&rig, &hosts);
    job_pass(&rig);
    assert_eq!(lost_of(&rig, &ids), Vec::<JobId>::new());
    assert_eq!(recorder.absent_brakes(), (1, 2));
}
