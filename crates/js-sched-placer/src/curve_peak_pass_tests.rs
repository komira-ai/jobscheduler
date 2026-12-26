//! The retries of jobs an agent's restart stopped, placed by whole passes over the job tables on
//! the in-memory fake: the jobs of a class whose runs burst briefly ([`teach_brief_burst`]: 40
//! cores from 20 s to 28 s of each job's age, a quarter core around it), each stopped on the host
//! `b` and queued again, placed on the host `a` of 88 cores, whose agent has just started and sent
//! no reading.

use js_jobs::{AttemptOutcome, AttemptRecord, EndReason, JobId, JobState, NewJob};

use super::{MIB, NOW_MS, Silent, offering, pass, placer_in};
use crate::curves::CurveSettings;
use crate::engine::rig::{Tables, host, store};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{booking, spec_of_class, teach_brief_burst};

/// The end of an attempt its agent stopped for its host's sake (`host-stop`): its host lost.
fn host_stop() -> AttemptRecord {
    AttemptRecord {
        outcome: AttemptOutcome::HostLost,
        exit_code: None,
        reason: None,
        start_failure: None,
        start_failure_detail: None,
        usage: None,
    }
}

/// Records the job `id` of the class `compile`, which leaves its CPU to its class's history, runs
/// it on `b`, stops it there as a restart of `b`'s agent does, queues its next attempt at once and
/// frees the stopped attempt's allocation, as the host's confirmation does, the store's clock at
/// `now_ms`.
fn stopped_by_restart(tables: &Tables, id: &str, now_ms: u64) {
    let id = JobId::parse(id).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec_of_class("compile", 0, 64 * MIB),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    tables
        .jobs
        .place(&id, host("b"), booking(2_000, 64 * MIB))
        .unwrap();
    tables
        .jobs
        .transition(&id, JobState::Placed, JobState::Starting)
        .unwrap();
    tables
        .jobs
        .transition(&id, JobState::Starting, JobState::Running)
        .unwrap();
    tables
        .jobs
        .retry_txn(&id, host_stop(), store(now_ms))
        .unwrap();
    tables.jobs.free(&id, EndReason::HostAbsent).unwrap();
}

/// The names of `jobs`, in order.
fn names(jobs: &[JobId]) -> Vec<String> {
    let mut names: Vec<String> = jobs.iter().map(ToString::to_string).collect();
    names.sort();
    names
}

/// Asserts that the retries of jobs a restart stopped are placed only while their summed burst
/// fits: three jobs of the class, each stopped on `b` a minute before the pass and queued again
/// (their second attempt), and the host `a`, whose agent has just started (no reading). The
/// first pass places two (80 000 m at 20 s to 28 s ahead, within the 88 000 m) and leaves the third
/// queued; the next pass, the two placed and not yet started (each a term at age 0, its burst
/// still 20 s ahead), places nothing. Catches a class curve that averages each run's burst away,
/// under which the first pass places all three retries on the one host and their bursts ask
/// 120 000 m of its 88 000 m together.
#[test]
fn the_retries_of_jobs_a_restart_stopped_are_placed_only_while_their_summed_burst_fits() {
    let tables = Tables::new();
    let (placer, _clock) = placer_in(Curves::On, CurveSettings::default());
    teach_brief_burst(placer.engine().sizes(), &tables, "compile");
    let stopped_ms = NOW_MS - 60_000;
    tables.set_ms(stopped_ms);
    let ids = ["compile-job-0", "compile-job-1", "compile-job-2"];
    for id in ids {
        stopped_by_restart(&tables, id, stopped_ms);
    }
    tables.set_ms(NOW_MS);
    let first = pass(&placer, &tables, offering(88_000), &Silent);
    assert_eq!(names(&first), ["compile-job-0", "compile-job-1"]);
    let next = pass(&placer, &tables, offering(88_000), &Silent);
    assert_eq!(names(&next), Vec::<String>::new());
    let third = tables.jobs.get_job(&JobId::parse(ids[2]).unwrap());
    let third = third.unwrap().unwrap();
    assert_eq!(third.state, JobState::Queued);
    assert_eq!(third.attempt.history().len(), 1, "its first attempt ended");
}
