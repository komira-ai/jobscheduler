//! How a heartbeat's listing is read: the listed jobs' rows are read together before the first
//! commit ([`super::listed_rows`]), and each entry is still judged and committed as if its job
//! were read by itself just before it.

use js_agent_wire::{Ack, HeldJob, HeldState, NetworkCeiling, Outcome};
use js_jobs::{JobState, JobStoreError, keys};
use js_state::{Cond, Store, Txn};
use js_types::HostId;

use super::{BeatContext, JobReply, RowState, serve};
use crate::agent_api::job_rig::{BOOKED, placed, result, spec, tables};
use crate::job_start::StartClasses;
use crate::job_store::ServerJobs;
use crate::metrics::NoMetrics;

/// The job `job_id` as `host-a` lists it, in `state`, with no result.
fn held(job_id: &str, state: HeldState) -> HeldJob {
    HeldJob {
        memory_bytes: None,
        job_id: job_id.to_owned(),
        state,
        result: None,
    }
}

/// One heartbeat of `host-a` listing `listing`.
fn beat(jobs: &ServerJobs, listing: &[HeldJob]) -> Result<JobReply, JobStoreError> {
    let host = HostId::new("host-a").unwrap();
    let ceiling = NetworkCeiling::default();
    let context = BeatContext {
        host: &host,
        ceiling: &ceiling,
        host_jobs: false,
        shape: None,
        os: None,
        logs: None,
        polls_dispatch: false,
        metrics: &NoMetrics,
        layered_rootfs: false,
        vm_mounts: false,
        mount_providers: &[],
        xcodes: &[],
        vm_images: &[],
        classes: StartClasses::none(),
        limits: crate::job_expiry::JobLimits::DEFAULT,
    };
    serve(jobs, &context, (listing, &[]), 8, RowState::default())
}

/// A listing that names one job twice, running and then with its result, ends the job: its
/// second entry is judged against what its first committed. It catches a second entry judged
/// against the rows read before the first commit, which would try to move the job from placed
/// again and fail the beat.
#[test]
fn a_job_listed_twice_is_judged_again_after_its_first_entry_committed() {
    let (_store, jobs) = tables();
    let (job, allocation) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let allocation = allocation.allocation_id.to_string();
    let mut ended = held("job-a", HeldState::ExitedUnacked);
    ended.result = Some(result("job-a", &allocation, Outcome::Succeeded, Some(0)));
    let listing = [held("job-a", HeldState::Running), ended];
    let reply = beat(&jobs, &listing).unwrap();
    let acks: Vec<Ack> = reply.job_acks.iter().map(|ack| ack.ack).collect();
    assert_eq!(acks, [Ack::Accepted]);
    let stored = jobs.get_job(&job.id).unwrap().unwrap();
    assert_eq!(stored.state, JobState::Succeeded);
}

/// A listed job whose row this build cannot read fails the beat with that row's error, and
/// what the listing committed of the jobs listed before it stays committed, as when each job
/// was read by itself. It catches a beat that commits nothing once any listed row is
/// unreadable, and one that takes the unreadable job as unknown.
#[test]
fn an_unreadable_listed_row_fails_the_beat_after_the_jobs_listed_before_it() {
    let (store, jobs) = tables();
    let (first, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let (broken, _) = placed(&jobs, "job-b", "host-a", spec(), BOOKED);
    let (after, _) = placed(&jobs, "job-c", "host-a", spec(), BOOKED);
    let key = keys::job(&broken.id);
    // The row's format byte and a field cut short.
    let cut = Txn::new().put(&key, vec![1, 0], Cond::Any);
    store.txn(cut).unwrap().unwrap();
    let listing = [
        held("job-a", HeldState::Running),
        held("job-b", HeldState::Running),
        held("job-c", HeldState::Running),
    ];
    let error = beat(&jobs, &listing).unwrap_err();
    assert!(
        matches!(&error, JobStoreError::Corrupt { key: named, .. } if *named == key),
        "{error:?}"
    );
    let state = |id| jobs.get_job(id).unwrap().unwrap().state;
    assert_eq!(state(&first.id), JobState::Running);
    assert_eq!(state(&after.id), JobState::Placed);
}

/// Listed ids that are no job ids, between and around listed jobs, leave each job judged by its
/// own rows: both jobs move to running and the ids are named unknown. It catches the rows read
/// for the jobs handed to the wrong entries when an id that is no job id reads none.
#[test]
fn ids_that_are_no_job_ids_leave_each_listed_job_its_own_rows() {
    let (_store, jobs) = tables();
    let (first, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let (second, _) = placed(&jobs, "job-b", "host-a", spec(), BOOKED);
    let long = "x".repeat(101);
    let longer = "y".repeat(102);
    let listing = [
        held(&long, HeldState::Running),
        held("job-a", HeldState::Starting),
        held(&longer, HeldState::Running),
        held("job-b", HeldState::Running),
    ];
    let reply = beat(&jobs, &listing).unwrap();
    assert_eq!(reply.unknown_jobs, [long, longer]);
    let state = |id| jobs.get_job(id).unwrap().unwrap().state;
    assert_eq!(state(&first.id), JobState::Starting);
    assert_eq!(state(&second.id), JobState::Running);
}
