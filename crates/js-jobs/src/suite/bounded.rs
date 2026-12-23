//! What keeps the job store's rows, and what a boot reads, bounded by the live work and not by
//! the jobs that ran: the tick drains a backlog of finished rows at a fixed rate in commits a
//! page bounds, a boot over a store this build's index layout opened reads the live rows and no
//! finished one, and a forgotten host takes its reservation row with it.

use std::sync::Arc;
use std::time::Duration;

use js_state::conformance::Backend;
use js_state::{Cond, Store, Txn};

use super::pools::hello_in;
use super::{Rig, exited, host, job_id, rig};
use crate::codec::{encode_allocation, encode_job};
use crate::interfere::Read;
use crate::store::SWEEP_PAGES;
use crate::{EndReason, JobId, JobStore, RandomIds, SWEEP_BATCH, keys};

/// Past both default windows (a week for an ended job, two weeks for a freed allocation).
const PAST_EVERY_WINDOW: Duration = Duration::from_secs(15 * 24 * 3600);

/// The job `text` run to its end on `rig`, its allocation freed: the rows the tick deletes once
/// their windows pass.
fn finished<S: Store>(rig: &Rig<S>, text: &str) -> JobId {
    let id = rig.running(text);
    rig.jobs.end_job(&id, exited(0)).expect("ends");
    rig.jobs.free(&id, EndReason::Exited).expect("frees");
    id
}

/// How many rows of the table under `prefix` there are.
fn rows_under<S: Store>(rig: &Rig<S>, prefix: &str) -> usize {
    rig.store
        .scan_prefix(prefix)
        .expect("the store is reachable")
        .len()
}

/// A backlog of ended jobs and freed allocations past their windows, more than two ticks
/// delete, drains at [`SWEEP_PAGES`] pages of [`SWEEP_BATCH`] rows of each a tick, every tick
/// but the last a full one, in as many ticks as that rate takes and no more; and no commit of
/// any tick carries more changes than a page of the rows does, so no transaction of the drain
/// grows with the backlog (what holds each one inside the store's statement timeout, however
/// many rows wait). Catches a sweep that takes one page a tick from the start (a backlog that
/// drains over weeks), one that takes every due row in one tick (a transaction as long as the
/// backlog), and one that commits a whole tick's pages at once.
pub fn a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds<B: Backend>(
    backend: &B,
) {
    let name = "a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds";
    let rig = rig(backend);
    // One finished job alone: the changes the tick's commit of one row of each kind makes.
    let one = finished(&rig, "fx-one");
    let job = rig.jobs.get_job(&one).expect("reads").expect("kept");
    let allocation = rig.jobs.get_allocation(&one).expect("reads").expect("kept");
    rig.clock.advance(PAST_EVERY_WINDOW);
    rig.store.take_widest_batch();
    assert_eq!(
        rig.jobs.tick(),
        Ok(vec![one.clone()]),
        "{name}: the tick did not delete the one finished job"
    );
    let per_row = rig.store.take_widest_batch();
    assert!(per_row > 0, "{name}: the tick deleted nothing");
    let page = u64::try_from(SWEEP_BATCH.get()).expect("fits") * per_row;

    let rate = SWEEP_PAGES * SWEEP_BATCH.get();
    let backlog = 2 * rate + 3;
    let ids: Vec<JobId> = (0..backlog)
        .map(|n| job_id(&format!("fx-{n:05}")))
        .collect();
    for chunk in ids.chunks(SWEEP_BATCH.get()) {
        let mut bulk = Txn::new();
        for id in chunk {
            let copy = crate::JobRecord {
                id: id.clone(),
                ..job.clone()
            };
            let freed = crate::AllocationRecord {
                job: id.clone(),
                ..allocation.clone()
            };
            bulk = bulk
                .put(
                    keys::job(id),
                    encode_job(&copy).expect("encodes"),
                    Cond::Any,
                )
                .put(
                    keys::allocation(id),
                    encode_allocation(&freed).expect("encodes"),
                    Cond::Any,
                );
        }
        rig.store
            .inner()
            .txn(bulk)
            .expect("reachable")
            .expect("unconditional puts commit");
    }
    rig.reindex();

    let count = || {
        (
            rows_under(&rig, keys::JOB),
            rows_under(&rig, keys::ALLOCATION),
        )
    };
    let mut left = count();
    assert_eq!(
        left,
        (backlog, backlog),
        "{name}: the backlog was not written"
    );
    let mut ticks = 0;
    while left != (0, 0) {
        ticks += 1;
        assert!(
            ticks <= backlog.div_ceil(rate),
            "{name}: the backlog took more ticks than its rate"
        );
        rig.jobs.tick().expect("the tick runs");
        let now = count();
        assert_eq!(
            (left.0 - now.0, left.1 - now.1),
            (rate.min(left.0), rate.min(left.1)),
            "{name}: tick {ticks} did not delete a full tick's rows of each kind"
        );
        let widest = rig.store.take_widest_batch();
        assert!(
            widest <= page,
            "{name}: tick {ticks} sent a commit of {widest} changes, more than a page's {page}"
        );
        left = now;
    }
    assert_eq!(
        ticks,
        backlog.div_ceil(rate),
        "{name}: the backlog did not drain in the ticks its rate takes"
    );
    let commits = rig.store.commit_stats();
    rig.jobs.tick().expect("the tick runs");
    assert_eq!(
        rig.store.commit_stats(),
        commits,
        "{name}: a tick with nothing left to delete committed"
    );
}

/// Whether `reads` scanned the whole of `prefix`.
fn scanned(reads: &[Read], prefix: &str) -> bool {
    reads.contains(&Read::Scan(prefix.to_owned()))
}

/// Whether `reads` read the row `key`.
fn got(reads: &[Read], key: &str) -> bool {
    reads.contains(&Read::Get(key.to_owned()))
}

/// A boot (an open of the job store and its raise) over a store that a job store of this
/// build's index layout opened and a boot raised before reads the rows of the live jobs and
/// allocations and of no finished job: no scan of the job, allocation, callback or freed
/// spaces, and no read of the row of a job that ended inside its window or of its freed
/// allocation, while the rows of a queued job and of a running one and its booking are read.
/// The first open of a store, an open over a store whose layout row names another layout, and
/// the first boot raise read every row as before. Catches a boot that reads the history the
/// windows keep (a start that grows with every job that ran), and one that skips the full
/// backfill or the digest of ended rows where nothing has run them.
pub fn a_boot_over_a_store_this_layout_opened_reads_no_finished_row<B: Backend>(backend: &B) {
    let name = "a_boot_over_a_store_this_layout_opened_reads_no_finished_row";
    let rig = rig(backend);
    let done = finished(&rig, "bt-done");
    let queued = rig.queue("bt-queued");
    let running = rig.running("bt-running");
    let boot = || rig.store.now().expect("the store's clock");

    // The first boot over the store: the digest of every ended job, then its marker.
    rig.store.take_reads();
    assert_eq!(
        rig.jobs.raise_at_boot(boot()),
        Ok(1),
        "{name}: the first raise"
    );
    let first = rig.store.take_reads();
    assert!(
        got(&first, &keys::job(&done)),
        "{name}: the first boot did not read the ended job to digest it"
    );

    rig.tick();
    let reopened = JobStore::new(Arc::clone(&rig.store), RandomIds).expect("reopens");
    assert_eq!(
        reopened.raise_at_boot(boot()),
        Ok(1),
        "{name}: the second raise"
    );
    let reads = rig.store.take_reads();
    for whole in [
        keys::JOB,
        keys::ALLOCATION,
        keys::CALLBACK,
        keys::FREED,
        keys::INDEX,
    ] {
        assert!(
            !scanned(&reads, whole),
            "{name}: the boot scanned all of {whole}: {reads:?}"
        );
    }
    for history in [keys::job(&done), keys::allocation(&done)] {
        assert!(
            !got(&reads, &history),
            "{name}: the boot read {history}, a row of a finished job"
        );
    }
    for live in [
        keys::job(&queued),
        keys::job(&running),
        keys::allocation(&running),
    ] {
        assert!(got(&reads, &live), "{name}: the boot did not read {live}");
    }

    // A layout row of another layout (an older build's open after this one's), and no layout
    // row at all (a store no build of this layout opened): the full backfill.
    for layout in [Some(b"0\nidx/job/active/".to_vec()), None] {
        let txn = match &layout {
            Some(value) => Txn::new().put(keys::INDEXED, value.clone(), Cond::Any),
            None => Txn::new().delete(keys::INDEXED, Cond::Any),
        };
        rig.store
            .inner()
            .txn(txn)
            .expect("reachable")
            .expect("an unconditional write commits");
        JobStore::new(Arc::clone(&rig.store), RandomIds).expect("reopens");
        let reads = rig.store.take_reads();
        assert!(
            scanned(&reads, keys::JOB) & scanned(&reads, keys::ALLOCATION),
            "{name}: an open over the layout row {layout:?} did not backfill every row"
        );
        assert_eq!(
            rig.raw(keys::INDEXED).map(|row| row.value),
            Some(keys::index_layout().into_bytes()),
            "{name}: the backfill did not write this build's layout"
        );
    }
}

/// A host forgotten by any of the three ways a host's row is deleted (silent and holding
/// nothing, by its version, retired by the operator) has its reservation row
/// (`hostbook/<host>`) deleted in the same commit, and a host that is kept keeps its own.
/// Catches a reservation row that outlives its host, one row for every host that ever came and
/// went.
pub fn a_forgotten_host_takes_its_reservation_row_with_it<B: Backend>(backend: &B) {
    let name = "a_forgotten_host_takes_its_reservation_row_with_it";
    let rig = rig(backend);
    let hosts = ["hb-silent", "hb-version", "hb-retired", "hb-kept"];
    for text in hosts {
        rig.jobs
            .hello_node(&host(text), &hello_in("pool-a"))
            .expect("a hello");
        // As a placement on the host leaves it: the allocation id of the last placement.
        rig.store
            .inner()
            .txn(Txn::new().put(keys::hostbook(&host(text)), b"a".to_vec(), Cond::Any))
            .expect("reachable")
            .expect("an unconditional put commits");
    }
    let book = |text: &str| rig.raw(&keys::hostbook(&host(text)));
    let grace = Duration::from_secs(30);
    rig.clock.advance(grace + Duration::from_secs(1));
    rig.jobs
        .hello_node(&host("hb-kept"), &hello_in("pool-a"))
        .expect("a hello");

    let at = rig
        .jobs
        .read_node(&host("hb-version"))
        .expect("reads")
        .expect("a row")
        .version;
    assert_eq!(
        rig.jobs.forget_node(&host("hb-version"), at),
        Ok(true),
        "{name}: the row at its version"
    );
    assert_eq!(book("hb-version"), None, "{name}: forgotten by its version");
    assert_eq!(
        rig.jobs.retire_node(&host("hb-retired"), grace),
        Ok(crate::Retire::Retired),
        "{name}: the lost row"
    );
    assert_eq!(book("hb-retired"), None, "{name}: retired");
    assert_eq!(
        rig.jobs.forget_silent_nodes(grace),
        Ok(vec![host("hb-silent")]),
        "{name}: the silent row alone"
    );
    assert_eq!(book("hb-silent"), None, "{name}: forgotten as silent");
    assert!(
        book("hb-kept").is_some(),
        "{name}: the reservation row of a host heard within the grace was deleted"
    );
}
