//! What keeps the job store's rows, and what a start reads, bounded by the live work and not by
//! the jobs that ran: the tick drains a backlog of finished rows at a fixed rate in commits a
//! page bounds, a start reads the live rows and no finished one whatever store it opens, the
//! ticks pass over a store an older build kept a few pages at a time, and a forgotten host
//! takes its reservation row with it.

use std::sync::Arc;
use std::time::Duration;

use js_state::conformance::Backend;
use js_state::{Cond, Store, Txn};

use super::pools::hello_in;
use super::{Rig, exited, host, job_id, rig};
use crate::codec::{encode_allocation, encode_job};
use crate::interfere::Read;
use crate::store::{PASS_PAGES, SWEEP_PAGES};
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

/// How many pages of `prefix` `reads` scanned.
fn pages_of(reads: &[Read], prefix: &str) -> usize {
    let page = Read::Scan(prefix.to_owned());
    reads.iter().filter(|read| **read == page).count()
}

/// Whether `reads` read the row `key`.
fn got(reads: &[Read], key: &str) -> bool {
    reads.contains(&Read::Get(key.to_owned()))
}

/// The tables and index spaces a start must not read whole.
const HISTORY: [&str; 5] = [
    keys::ALLOCATION,
    keys::CALLBACK,
    keys::INDEX,
    keys::FREED,
    keys::JOB,
];

/// Panics unless `reads` (an open and a boot raise) scanned none of [`HISTORY`] whole, read
/// neither row of the finished job `done`, and read every row of `live`.
fn read_only_live(name: &str, reads: &[Read], done: &JobId, live: &[String]) {
    for whole in HISTORY {
        assert!(
            !scanned(reads, whole),
            "{name}: the start scanned all of {whole}: {reads:?}"
        );
    }
    for history in [keys::job(done), keys::allocation(done)] {
        assert!(
            !got(reads, &history),
            "{name}: the start read {history}, a row of a finished job"
        );
    }
    for row in live {
        assert!(got(reads, row), "{name}: the start did not read {row}");
    }
}

/// A start (an open of the job store and its boot raise) reads the rows of the live jobs and
/// allocations and of no finished job: no scan of the job, allocation, callback or freed
/// spaces or of the index spaces whole, and no read of the row of a job that ended inside its
/// window or of its freed allocation, while the rows of a queued job and of a running one and
/// its booking are read. That holds over a store this build's layout passed over (whose ticks
/// then pass over nothing), and over one whose layout row names another layout or none (a
/// store an older build kept): there the first tick passes over the tables instead, puts the
/// entry a row lacks and deletes the one no row calls for, and writes this build's layout, and
/// the next tick passes over nothing. Catches a start that reads the history the windows keep
/// (a start that grows with every job that ran), and a store an old build kept that is never
/// passed over or passed over at every tick.
pub fn a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store<B: Backend>(backend: &B) {
    let name = "a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store";
    let rig = rig(backend);
    let done = finished(&rig, "bt-done");
    let queued = rig.queue("bt-queued");
    let running = rig.running("bt-running");
    let live = [
        keys::job(&queued),
        keys::job(&running),
        keys::allocation(&running),
    ];
    let boot = || rig.store.now().expect("the store's clock");
    let start = || {
        rig.tick();
        rig.store.take_reads();
        let jobs = JobStore::new(Arc::clone(&rig.store), RandomIds).expect("reopens");
        assert_eq!(
            jobs.raise_at_boot(boot()),
            Ok(1),
            "{name}: the queued job's floor"
        );
        jobs
    };

    let jobs = start();
    read_only_live(name, &rig.store.take_reads(), &done, &live);
    jobs.tick().expect("the tick runs");
    assert!(
        !scanned(&rig.store.take_reads(), keys::JOB),
        "{name}: a tick over a store this layout passed over passed over it again"
    );

    let ended = rig.jobs.get_job(&done).expect("reads").expect("kept");
    let due = keys::due(ended.retention_ends.expect("an end"), &done);
    let stale = keys::due(js_state::StoreTime::ZERO, &job_id("bt-gone"));
    for layout in [Some(b"0\nidx/job/active/".to_vec()), None] {
        // What an older build can leave: an ended job without its entry, an entry no row is
        // behind, and the layout row of another layout or none.
        let txn =
            Txn::new()
                .delete(due.as_str(), Cond::Any)
                .put(stale.as_str(), Vec::new(), Cond::Any);
        let txn = match &layout {
            Some(value) => txn.put(keys::INDEXED, value.clone(), Cond::Any),
            None => txn.delete(keys::INDEXED, Cond::Any),
        };
        rig.store
            .inner()
            .txn(txn)
            .expect("reachable")
            .expect("unconditional writes commit");
        let jobs = start();
        read_only_live(name, &rig.store.take_reads(), &done, &live);
        assert_eq!(
            rig.raw(keys::INDEXED).map(|row| row.value),
            layout,
            "{name}: the start wrote the layout row"
        );

        jobs.tick().expect("the tick runs");
        let reads = rig.store.take_reads();
        assert!(
            scanned(&reads, keys::JOB)
                & scanned(&reads, keys::ALLOCATION)
                & scanned(&reads, keys::INDEX),
            "{name}: the first tick over the layout row {layout:?} did not pass over the tables"
        );
        assert_eq!(
            (rig.raw(&due).is_some(), rig.raw(&stale).is_some()),
            (true, false),
            "{name}: the pass did not put the missing entry and delete the stale one"
        );
        assert_eq!(
            jobs.index_entries().expect("reads"),
            jobs.index_by_scan().expect("reads"),
            "{name}: the pass left the entries unlike the rows"
        );
        assert_eq!(
            rig.raw(keys::INDEXED).map(|row| row.value),
            Some(keys::index_layout().into_bytes()),
            "{name}: the pass did not write this build's layout"
        );
        rig.store.take_reads();
        jobs.tick().expect("the tick runs");
        assert!(
            !scanned(&rig.store.take_reads(), keys::JOB),
            "{name}: the tick after the pass ended passed over the tables again"
        );
    }
}

/// Over a store whose tables span more pages than a tick passes over, the pass goes a page at
/// a time and at most [`PASS_PAGES`] pages a tick, every tick before the last a full one, from
/// where the last tick stopped; it gives every row the entries it calls for (a row this build
/// cannot read its unread entry), leaves an entry of a space it does not name, and writes the
/// layout row only once its last page is done.
/// Catches a pass that reads the tables in one tick (a tick as long as the history), one that
/// starts over at each tick, and one that marks the store before it has passed over all of it.
pub fn the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end<B: Backend>(backend: &B) {
    let name = "the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end";
    let rig = rig(backend);
    let template = finished(&rig, "ps-template");
    let job = rig.jobs.get_job(&template).expect("reads").expect("kept");
    let rows = 2 * PASS_PAGES * SWEEP_BATCH.get() + 1;
    let ids: Vec<JobId> = (0..rows).map(|n| job_id(&format!("ps-{n:05}"))).collect();
    // Rows as an older build left them, without entries, past the job store.
    for chunk in ids.chunks(SWEEP_BATCH.get()) {
        let bulk = chunk.iter().fold(Txn::new(), |txn, id| {
            let copy = crate::JobRecord {
                id: id.clone(),
                ..job.clone()
            };
            txn.put(
                keys::job(id),
                encode_job(&copy).expect("encodes"),
                Cond::Any,
            )
        });
        rig.store
            .inner()
            .txn(bulk)
            .expect("reachable")
            .expect("unconditional puts commit");
    }
    let later = "job/ps-later";
    // An entry of a space a later build names, which this one leaves as it is.
    let foreign = "idx/later/space/ps-later";
    let old = Txn::new()
        .put(later, vec![crate::codec::LATER_FORMAT], Cond::Any)
        .put(foreign, Vec::new(), Cond::Any)
        .delete(keys::INDEXED, Cond::Any);
    rig.store
        .inner()
        .txn(old)
        .expect("reachable")
        .expect("unconditional writes commit");
    let jobs = JobStore::new(Arc::clone(&rig.store), RandomIds).expect("reopens");

    let pages = |reads: &[Read]| {
        [keys::JOB, keys::ALLOCATION, keys::INDEX]
            .iter()
            .map(|prefix| pages_of(reads, prefix))
            .sum::<usize>()
    };
    let mut ticks = 0;
    while rig.raw(keys::INDEXED).is_none() {
        ticks += 1;
        assert!(ticks <= 40, "{name}: the pass did not end");
        rig.store.take_reads();
        jobs.tick().expect("the tick runs");
        let read = pages(&rig.store.take_reads());
        let ended = rig.raw(keys::INDEXED).is_some();
        assert!(
            (read == PASS_PAGES) | (ended & (read <= PASS_PAGES)),
            "{name}: tick {ticks} read {read} pages of the pass, not {PASS_PAGES}"
        );
    }
    assert!(ticks > 2, "{name}: the pass ended in {ticks} ticks");
    assert_eq!(
        jobs.index_entries().expect("reads"),
        jobs.index_by_scan().expect("reads"),
        "{name}: the pass left the entries unlike the rows"
    );
    assert!(
        rig.raw(&keys::unread(later).expect("an unread entry"))
            .is_some(),
        "{name}: the row this build cannot read has no unread entry"
    );
    assert!(
        rig.raw(foreign).is_some(),
        "{name}: the pass deleted an entry of a space this build does not name"
    );
    rig.store.take_reads();
    jobs.tick().expect("the tick runs");
    assert_eq!(
        pages(&rig.store.take_reads()),
        0,
        "{name}: a tick after the pass ended read a page of it"
    );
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
