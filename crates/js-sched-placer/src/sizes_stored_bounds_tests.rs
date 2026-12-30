//! The lower bounds of the learned sizes a server keeps in its store (`sizes::stored`): a `b` row
//! beside a summary's `s` row, written with it, deleted once its key has no bound, and given back to
//! the summary a start loads, so a restart charges a class whose runs were cancelled what they held.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::JobRecord;
use js_jobs::SizesHead;
use js_sizing::{
    Bounds, Day, Key, Outcome, Run, StoredClass, StoredMemoryChecks, StoredRunCurves,
    StoredTailSpans, Summaries,
};

use super::super::curve_rig::cancelled_of;
use super::super::tests::{GIB, booked, exited, needs, of_class, pass, runs};
use super::super::{Curves, JobSizes, day_of};
use super::tests::{HEAD, NOW_MS, placer_in, put, row_key, row_names, secs, start, summary_row};
use super::{
    BOUNDS, CLASS, LoadedSizes, MEMORY_CHECKS, RUN_CURVES, SUMMARY, TAIL_SPANS, parse_name,
    row_name,
};
use crate::engine::rig::{Tables, at};
use crate::place::SchedPlacer;

/// The day the placers size on.
fn today() -> Day {
    day_of(at(NOW_MS))
}

/// A placer that started on an empty store and taught what it found.
fn started(tables: &Tables) -> SchedPlacer {
    let placer = placer_in(Curves::On);
    let teaching = start(&placer, tables).expect("an empty store keeps no sizes");
    placer.teach(teaching);
    placer
}

/// Teaches `placer` a run of `class` cancelled after it held `peak`: the run.
fn cancel(
    placer: &SchedPlacer,
    tables: &Tables,
    (id, class): (&str, &str),
    peak: u64,
) -> JobRecord {
    let job = cancelled_of(tables, (id, of_class(class, needs(0, 0))), (peak, None, 60));
    assert!(!placer.engine().sizes().observe(&job, booked(2000, 4 * GIB)));
    job
}

/// The lower bound `placer`'s history reads for `key` today.
fn bound_of(placer: &SchedPlacer, key: &Key) -> Option<u64> {
    let mut engine = placer.engine();
    engine.sizes().summaries.memory_lower_bound(key, today())
}

/// The names of the `b` rows the store holds.
fn bounds_rows(tables: &Tables) -> Vec<String> {
    let names = row_names(tables).into_iter();
    names.filter(|name| name.starts_with(BOUNDS)).collect()
}

/// Asserts a class's bound is written beside its summary and a start loads it back: a run of
/// `cov` cancelled at 20 GiB writes a `b` row for the class and one for its client's history, each
/// taught the run, and the next start reads 20 GiB for the class, its summaries' rows the same as
/// the last server's. Catches a bound lost at a restart (the class charged as if it had never run
/// until it ends another), and a `b` row written for a key with no bound.
#[test]
fn a_class_s_bound_is_written_beside_its_summary_and_loaded_with_it() {
    let tables = Tables::new();
    let first = started(&tables);
    let job = cancel(&first, &tables, ("cancel", "cov"), 20 * GIB);
    let (key, client) = (JobSizes::key_of(&job), JobSizes::client_key_of(&job));
    pass(&first, &tables);
    let mut expected = vec![row_name(BOUNDS, &key), row_name(BOUNDS, &client)];
    expected.sort();
    assert_eq!(bounds_rows(&tables), expected);
    tables.set_ms(600_000);
    let second = placer_in(Curves::On);
    assert!(start(&second, &tables).is_none(), "the sizes were loaded");
    assert_eq!(bound_of(&second, &key), Some(20 * GIB));
    let summaries = |placer: &SchedPlacer| {
        let mut engine = placer.engine();
        let held = &engine.sizes().summaries;
        let keys: Vec<Key> = held.keys().cloned().collect();
        keys.iter()
            .map(|key| {
                held.get(key)
                    .map(|summary| (summary.encode(), summary.encode_bounds()))
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(summaries(&second), summaries(&first));
}

/// What the release before the `b` kind reads of the store's rows: its loader takes each `s` row
/// by the summary decoder this build keeps unchanged (version 3), each `c`, `m`, `t` and `r` row by
/// the decoders of its kind, which this build does not change, and counts a row of any other kind
/// unread, to delete it with the next write (the loader's arm for a kind it
/// does not know is the one `rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write` in
/// `sizes_stored_tests` runs). Answers the summaries it holds and the names it counts unread.
fn previous_release_reads(tables: &Tables) -> (Summaries, Vec<String>) {
    let (mut summaries, mut unread) = (Summaries::default(), Vec::new());
    for (name, bytes) in tables.jobs.sizes_rows(None).unwrap().rows {
        match parse_name(&name) {
            Some((SUMMARY, key)) => summaries
                .insert_encoded(&key, &bytes)
                .expect("a summary the release before decodes"),
            Some((CLASS, _)) => {
                StoredClass::decode(&bytes).expect("a class");
            }
            Some((MEMORY_CHECKS, _)) => {
                StoredMemoryChecks::decode(&bytes).expect("memory checks");
            }
            Some((TAIL_SPANS, _)) => {
                StoredTailSpans::decode(&bytes).expect("spans");
            }
            Some((RUN_CURVES, _)) => {
                StoredRunCurves::decode(&bytes).expect("series");
            }
            _ => unread.push(name),
        }
    }
    (summaries, unread)
}

/// Asserts that the release before the `b` kind, which a rollback starts on this build's store,
/// reads every summary this build writes and loses only the bounds: after three runs of `cov`
/// that held 2 GiB and one cancelled at 20 GiB, every `s`, `c`, `m`, `t` and `r` row decodes by
/// the decoders that release has, the class's mean and most memory read 2 GiB there as this build's samples do,
/// with no bound, and the only rows it counts unread (and so deletes with its next write) are the
/// class's and its client's `b` rows. Catches a bound kept inside the summary record, which the
/// release before would refuse (the key cold) or read as another figure, and a load that fails
/// on the new kind.
#[test]
fn the_release_before_reads_the_summaries_and_deletes_the_bounds_rows() {
    let tables = Tables::new();
    let first = started(&tables);
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    for job in runs(&tables, "ok", 3, "cov", booked(2000, 4 * GIB), end) {
        assert!(first.engine().sizes().observe(&job, booked(2000, 4 * GIB)));
    }
    let job = cancel(&first, &tables, ("cancel", "cov"), 20 * GIB);
    let (key, client) = (JobSizes::key_of(&job), JobSizes::client_key_of(&job));
    pass(&first, &tables);
    let (summaries, unread) = previous_release_reads(&tables);
    let mut expected = vec![row_name(BOUNDS, &key), row_name(BOUNDS, &client)];
    expected.sort();
    assert_eq!(unread, expected);
    let mut engine = first.engine();
    let held = &engine.sizes().summaries;
    assert_eq!(held.max_memory(&key, today()), Some(20 * GIB));
    assert_eq!(summaries.mean_memory(&key, today()), Some(2 * GIB));
    assert_eq!(
        summaries.mean_memory(&key, today()),
        held.mean_memory(&key, today())
    );
    assert_eq!(summaries.max_memory(&key, today()), Some(2 * GIB));
    assert_eq!(summaries.memory_lower_bound(&key, today()), None);
}

/// Asserts a `b` row is deleted once its key has no bound: a cancel at 20 GiB followed by 32
/// successes of the class (the bound leaves their ring) leaves no `b` row after the next write,
/// though the class's summary row is written again. Catches a bound kept in the store after it
/// left the history, which a restart would charge again.
#[test]
fn a_bounds_row_is_deleted_once_its_key_has_no_bound() {
    let tables = Tables::new();
    let placer = started(&tables);
    let key = JobSizes::key_of(&cancel(&placer, &tables, ("cancel", "cov"), 20 * GIB));
    pass(&placer, &tables);
    assert!(bounds_rows(&tables).contains(&row_name(BOUNDS, &key)));
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    for job in runs(&tables, "ok", 32, "cov", booked(2000, 4 * GIB), end) {
        assert!(placer.engine().sizes().observe(&job, booked(2000, 4 * GIB)));
    }
    assert_eq!(bound_of(&placer, &key), None);
    pass(&placer, &tables);
    assert_eq!(bounds_rows(&tables), Vec::<String>::new());
    assert!(row_names(&tables).contains(&row_name(SUMMARY, &key)));
}

/// Asserts a delete of a `b` row that did not commit is written by a next pass: the store fails
/// the write that deletes it, and the pass after deletes it. Catches a delete counted done when the
/// write failed, which would leave the bound in the store for the next start to charge.
#[test]
fn a_bounds_delete_that_did_not_commit_is_written_by_a_next_pass() {
    let tables = Tables::new();
    let placer = started(&tables);
    let key = JobSizes::key_of(&cancel(&placer, &tables, ("cancel", "cov"), 20 * GIB));
    pass(&placer, &tables);
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    for job in runs(&tables, "ok", 32, "cov", booked(2000, 4 * GIB), end) {
        placer.engine().sizes().observe(&job, booked(2000, 4 * GIB));
    }
    tables.store.fail_next();
    pass(&placer, &tables);
    assert!(
        bounds_rows(&tables).contains(&row_name(BOUNDS, &key)),
        "the write failed"
    );
    pass(&placer, &tables);
    assert_eq!(bounds_rows(&tables), Vec::<String>::new());
}

/// A key of the client `kbf` on the platform `name`, and its summary's record and lower bounds
/// record after a run cancelled at `peak` on day 3.
fn bound_row(name: &str, peak: u64) -> (Key, Vec<u8>, Vec<u8>) {
    let (key, _) = summary_row(name);
    let mut summaries = Summaries::default();
    let run = Run {
        outcome: Outcome::Cancelled,
        wall_us: 60_000_000,
        peak_memory_bytes: Some(peak),
        booked_memory_bytes: 4 * GIB,
        raised_memory_bytes: None,
        limit_hits: 0,
        swap_peak_bytes: 0,
        cpu_usage_us: 0,
        node_cpu_pressure_permille: None,
        cpu_held: false,
        cpu_peak_millis: None,
    };
    summaries.observe(&key, &run, Day(3), &Bounds::default());
    let summary = summaries.get(&key).unwrap();
    (key, summary.encode(), summary.encode_bounds().unwrap())
}

/// Asserts a `b` row is given to the summary of its key once every row is read, whatever their
/// order (its name sorts before the summary's), and one of a key with no summary row, or one that
/// does not decode, is left out and deleted by the next write: the store then holds the good
/// key's `s` and `b` rows alone. Catches a bound dropped because its row came first, a bound read
/// for a key whose summary is gone, and a damaged row read as a bound.
#[test]
fn a_bounds_row_of_a_key_with_no_summary_or_that_does_not_decode_is_unread_and_deleted() {
    let tables = Tables::new();
    let head = SizesHead {
        writer: secs(1),
        live: BTreeMap::new(),
    };
    put(&tables, HEAD, head.encode());
    let (good, summary, bounds) = bound_row("good", 12 * GIB);
    put(
        &tables,
        &row_key(&row_name(SUMMARY, &good)),
        summary.clone(),
    );
    put(&tables, &row_key(&row_name(BOUNDS, &good)), bounds.clone());
    let (bad, _, _) = bound_row("bad", 12 * GIB);
    put(&tables, &row_key(&row_name(SUMMARY, &bad)), summary);
    put(&tables, &row_key(&row_name(BOUNDS, &bad)), vec![1, 2]);
    let (lone, _, lone_bounds) = bound_row("lone", 12 * GIB);
    put(&tables, &row_key(&row_name(BOUNDS, &lone)), lone_bounds);
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    let expected = LoadedSizes {
        summaries: 2,
        classes: 0,
        unread: 2,
        live: 0,
        writes: true,
    };
    assert_eq!(loaded, Some(expected));
    assert_eq!(bound_of(&placer, &good), Some(12 * GIB));
    assert_eq!(bound_of(&placer, &bad), None);
    pass(&placer, &tables);
    let mut kept = vec![
        row_name(BOUNDS, &good),
        row_name(SUMMARY, &bad),
        row_name(SUMMARY, &good),
    ];
    kept.sort();
    assert_eq!(row_names(&tables), kept);
}

/// Asserts the `b` rows written beside a head this build cannot read are deleted with the rest of
/// its rows: nothing is loaded, the start teaches from the ended jobs, and its first write keeps no
/// `b` row of the rows it found. Catches bounds loaded from a later build's sizes.
#[test]
fn the_bounds_rows_beside_a_head_this_build_cannot_read_are_deleted() {
    let tables = Tables::new();
    put(&tables, HEAD, vec![9, 9]);
    let (good, summary, bounds) = bound_row("good", 12 * GIB);
    put(&tables, &row_key(&row_name(SUMMARY, &good)), summary);
    put(&tables, &row_key(&row_name(BOUNDS, &good)), bounds);
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let teaching = start(&placer, &tables).expect("nothing loaded: a teaching");
    placer.teach(teaching);
    pass(&placer, &tables);
    assert_eq!(bound_of(&placer, &good), None);
    assert_eq!(row_names(&tables), Vec::<String>::new());
}
