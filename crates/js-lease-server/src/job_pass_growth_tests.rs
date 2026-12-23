//! What the job store holds after many jobs: every row a job leaves behind (its record, its
//! attempts, its allocation, their index entries and the allocation's usage history) is
//! deleted by the ticks once the window that keeps it has passed, so what the store holds then
//! does not depend on how many jobs ran.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{JobEnd, JobState, Output};
use js_state::Store;

use crate::agent_api::job_rig::{Rig, clocked_rig};
use crate::job_alloc::{Freed, free_allocation};
use crate::job_expiry::JobLimits;

/// Longer than every window that keeps a row of a job that ended, at its default: the job's
/// record (`--job-retention`, seven days), its allocation's row (`--job-allocation-retention`,
/// fourteen days) and the allocation's usage history (`--history-retention-days`, ninety days).
const PAST_EVERY_WINDOW: Duration = Duration::from_secs(91 * 24 * 3600);

/// Ticks after the windows: more than the rows of the runs below need at the tick's rate.
const TICKS: usize = 3;

/// Runs `count` jobs named `<prefix>-<n>` to completion on `host-a`: each placed, started,
/// exited 0 and its allocation freed on its host's confirmation, which writes the allocation's
/// usage history row in the same commit, as the server's heartbeat path does.
fn run_to_completion(rig: &Rig, prefix: &str, count: usize) {
    for n in 0..count {
        let id = rig.place(&format!("{prefix}-{n}"), "host-a");
        rig.jobs
            .transition(&id, JobState::Placed, JobState::Starting)
            .unwrap();
        rig.jobs
            .transition(&id, JobState::Starting, JobState::Running)
            .unwrap();
        let exited = JobEnd::Exited {
            exit_code: 0,
            output: Output::default(),
        };
        rig.jobs.end_job(&id, exited).unwrap();
        free_allocation(&rig.jobs, &id, Freed::HostConfirmed).unwrap();
    }
}

/// How many rows the store holds of each kind (a key's first component).
fn rows_by_kind(rig: &Rig) -> BTreeMap<String, usize> {
    let mut kinds = BTreeMap::new();
    for (key, _) in rig.store.inner().scan_prefix("").unwrap() {
        let kind = key.split('/').next().unwrap_or_default().to_owned();
        *kinds.entry(kind).or_default() += 1;
    }
    kinds
}

/// The rows by kind once the clock is past every window and the ticks have run.
fn after_every_window(rig: &Rig) -> BTreeMap<String, usize> {
    rig.advance(PAST_EVERY_WINDOW);
    for _ in 0..TICKS {
        rig.tick();
    }
    rows_by_kind(rig)
}

/// Asserts that once every window has passed the store holds the same rows after a few jobs as
/// after ten times as many, and none of the kinds a job's life writes: no job, attempt or
/// allocation row, no index entry and no usage history row. Catches a kind of row a job leaves
/// that no tick deletes (the usage history of a freed allocation, when the server keeps no
/// usage sink in the job store's database to prune it) and a sweep that falls behind.
#[test]
fn the_rows_of_finished_jobs_are_gone_once_their_windows_pass() {
    let rig = clocked_rig("growth_bounded", false, JobLimits::default());
    run_to_completion(&rig, "few", 3);
    let few = after_every_window(&rig);
    run_to_completion(&rig, "many", 30);
    let many = after_every_window(&rig);
    assert_eq!(many, few, "the rows left grew with the jobs run");
    for kind in [
        "job", "attempt", "alloc", "idx", "usage", "callback", "dispatch",
    ] {
        assert!(!many.contains_key(kind), "{kind} rows are left: {many:?}");
    }
}
