//! The tick's prune of the job store's usage history ([`HistoryTrim`]): the oldest rows past the
//! window, at most [`HISTORY_PAGES`] pages of [`HISTORY_PAGE`] rows a pass.

use std::sync::Arc;
use std::time::Duration;

use js_jobs::interfere::{INJECTED, Interfere};
use js_state::fake::{Fake, Flaw};
use js_state::{Cond, ManualClock, Store, StoreTime, Txn};
use js_types::HostId;
use js_usage::{
    AllocationId, DrainOutcome, ENDED_ID_PREFIX, ENDED_PREFIX, EndedReason, EndedRow, ended_writes,
};

use super::{HISTORY_PAGE, HISTORY_PAGES, HistoryTrim};
use crate::api::rig::{Lines, process_sink};

/// Milliseconds in a day.
const DAY_MS: u64 = 86_400_000;

/// The window of the tests, in days.
const DAYS: u64 = 90;

/// The store's time of the passes: a hundred days in.
const NOW_MS: u64 = 100 * DAY_MS;

/// The record of the allocation of job `id`, ended at `end` ms.
fn ended(id: &str, end: u64) -> EndedRow {
    EndedRow {
        id: AllocationId::parse(id).unwrap(),
        profile: None,
        host: Some(HostId::new("host-a").unwrap()),
        booked: None,
        queued_ms: Some(0),
        run_ms: Some(1),
        ended_reason: EndedReason::Released,
        drain_outcome: DrainOutcome::None,
        give_up_outcome: None,
        estimated_end: None,
        actual_end: end,
        error_ms: None,
        used: None,
        cpu_series: None,
        class: None,
        attempt: None,
        memory_series: None,
        started_ms: None,
        prediction: None,
        end: None,
    }
}

/// A store holding `old` records that ended before the window (at 0 ms to `old - 1` ms), the
/// one that ended exactly at its edge (`edge`) and one inside it (`recent`), each with its
/// index entry, as the free of a job's allocation writes them.
fn store_with(old: usize) -> Arc<Interfere<Fake>> {
    let store = Arc::new(Interfere::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    )));
    let mut rows: Vec<EndedRow> = (0..old)
        .map(|n| ended(&format!("old-{n:05}"), n as u64))
        .collect();
    rows.push(ended("edge", NOW_MS - DAYS * DAY_MS));
    rows.push(ended("recent", NOW_MS - 1));
    for row in &rows {
        let txn = ended_writes(row)
            .into_iter()
            .fold(Txn::new(), |txn, (key, value)| {
                txn.put(key, value, Cond::Any)
            });
        store.txn(txn).unwrap().unwrap();
    }
    store
}

/// The ids the record keys of `store` name, in key order (oldest end first).
fn kept(store: &Interfere<Fake>) -> Vec<String> {
    let rows = store.inner().scan_prefix(ENDED_PREFIX).unwrap();
    let id = |key: &str| key.rsplit('/').next().unwrap_or_default().to_owned();
    rows.iter().map(|(key, _)| id(key)).collect()
}

/// How many index entries `store` holds.
fn entries(store: &Interfere<Fake>) -> usize {
    store.inner().scan_prefix(ENDED_ID_PREFIX).unwrap().len()
}

/// The store's time `ms` milliseconds after its origin.
fn at(ms: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_millis(ms))
}

/// Asserts that a pass over a backlog deletes exactly the oldest [`HISTORY_PAGES`] pages of
/// [`HISTORY_PAGE`] rows, each with its index entry; that the next
/// pass deletes the rest of the backlog and then a pass deletes nothing; and that the row that
/// ended exactly at the window's edge, and the one inside it, are kept. Catches a pass that
/// deletes the whole backlog at once (one long run of the tick), one that deletes the newest
/// rows first, an index entry left behind, and a window read in
/// days for milliseconds or the other way round.
#[test]
fn a_pass_deletes_the_oldest_pages_past_the_window_and_no_more() {
    let per_pass = HISTORY_PAGES * HISTORY_PAGE.get();
    let old = per_pass + 3;
    let store = store_with(old);
    let trim = HistoryTrim::new(Arc::clone(&store) as Arc<dyn Store>, DAYS);
    assert_eq!(trim.pass(at(NOW_MS)), Ok(per_pass as u64));
    let left = kept(&store);
    assert_eq!(left.len(), 3 + 2, "{left:?}");
    assert_eq!(left[0], format!("old-{per_pass:05}"));
    assert_eq!(entries(&store), 3 + 2);
    assert_eq!(trim.pass(at(NOW_MS)), Ok(3));
    assert_eq!(kept(&store), ["edge", "recent"]);
    assert_eq!(entries(&store), 2);
    assert_eq!(
        trim.pass(at(NOW_MS)),
        Ok(0),
        "a pass with nothing past the window"
    );
    assert_eq!(
        trim.pass(at(NOW_MS + 1)),
        Ok(1),
        "the edge goes a millisecond on"
    );
    assert_eq!(kept(&store), ["recent"]);
}

/// Asserts that a pass whose second page's batch fails answers the store's error and keeps the
/// first page's deletes, and that the next pass finishes the backlog. Catches a failure
/// swallowed as success and a failed pass that loses or undoes what it deleted.
#[test]
fn a_pass_that_fails_part_way_keeps_its_first_pages() {
    let old = 2 * HISTORY_PAGE.get();
    let store = store_with(old);
    let trim = HistoryTrim::new(Arc::clone(&store) as Arc<dyn Store>, DAYS);
    store.fail_after(1);
    assert!(trim.pass(at(NOW_MS)).is_err());
    assert_eq!(kept(&store).len(), HISTORY_PAGE.get() + 2);
    assert_eq!(trim.pass(at(NOW_MS)), Ok(HISTORY_PAGE.get() as u64));
    assert_eq!(kept(&store), ["edge", "recent"]);
}

/// Log lines go to `lines` from this thread until the guard drops, without the time or the
/// module path; the process-wide sink is installed first ([`process_sink`]).
fn capture(lines: &Lines) -> tracing::subscriber::DefaultGuard {
    process_sink();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(lines.clone())
        .with_ansi(false)
        .without_time()
        .with_target(false)
        .finish();
    tracing::subscriber::set_default(subscriber)
}

/// Asserts what the job pass's trim logs: nothing when nothing is past the window, one line
/// with the count when it deleted records, and a warning that carries the store's error when
/// the store failed, after which the next trim still deletes the rest. Catches a failure the
/// trim swallows without a word, and a line on every pass of an idle store.
#[test]
fn a_trim_logs_the_records_it_deleted_and_warns_when_the_store_fails() {
    let lines = Lines::default();
    let _guard = capture(&lines);
    let store = store_with(2 * HISTORY_PAGE.get());
    let trim = HistoryTrim::new(Arc::clone(&store) as Arc<dyn Store>, DAYS);
    store.fail_after(0);
    trim.trim(at(NOW_MS));
    let failed = lines.take();
    assert_eq!(failed.lines().count(), 1, "{failed}");
    assert!(failed.contains("WARN"), "{failed}");
    assert!(
        failed.contains("deleting usage history past its retention failed"),
        "{failed}"
    );
    assert!(failed.contains(INJECTED), "{failed}");
    assert_eq!(kept(&store).len(), 2 * HISTORY_PAGE.get() + 2);

    trim.trim(at(NOW_MS));
    let deleted = lines.take();
    let pruned = 2 * HISTORY_PAGE.get();
    assert_eq!(deleted.lines().count(), 1, "{deleted}");
    assert!(deleted.contains("INFO"), "{deleted}");
    assert!(
        deleted
            .trim_end()
            .ends_with(&format!("usage history past its retention deleted pruned={pruned}")),
        "{deleted}"
    );
    assert_eq!(kept(&store), ["edge", "recent"]);

    trim.trim(at(NOW_MS));
    assert_eq!(lines.take(), "", "a trim with nothing past the window");
}
