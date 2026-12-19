//! The learned sizes a server keeps in its store (`sizes::stored`): a start that loads what the
//! last server wrote books every class from its first pass as that server would have; a start
//! with nothing to load teaches as before and writes what it sizes from; of two servers only the
//! one that started later writes; and every failure leaves the next write to write it. The job
//! tables on the in-memory fake, every clock the test's.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use js_jobs::interfere::Interfere;
use js_jobs::{JobRecord, SizesHead, SizesWrite};
use js_sizing::{
    Basis, CPU_UNIT, Day, HeldOut, Instance, Key, MEMORY_UNIT, PlatformClass, Profile,
    SeriesWindow, StoredClass, StoredMemoryChecks, StoredRunCurves, StoredTailSpans, Summaries,
    Summary,
};
use js_state::fake::Fake;
use js_state::{Cond, Store as _, StoreTime, Txn};
use js_types::{ManualClock, Timestamp};

use super::super::curve_rig::{
    burst_at, failed, memory_run_at, queued_of, run_booking, teach, teach_memory,
};
use super::super::tests::{GIB, Quiet, booked, exited, finish_at, pass, runs, submit};
use super::super::{BRIDGE_PAGES, Curves, JobSizes, Teaching, day_of};
use super::{CLASS, LoadedSizes, MEMORY_CHECKS, RUN_CURVES, SUMMARY, TAIL_SPANS, row_name};
use crate::engine::Settings;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;

/// The farm time of the placers: after every run the tests record.
pub(super) const NOW_MS: u64 = 5_000_000;

/// The head's key, as the job store names it.
pub(super) const HEAD: &str = "sizes/head";

/// The key of the row named `name`, as the job store names it.
pub(super) fn row_key(name: &str) -> String {
    format!("sizes/row/{name}")
}

/// A placer in mode `curves` over the host `a` of 88 cores and 256 GiB.
pub(super) fn placer_in(curves: Curves) -> SchedPlacer {
    let placer = hostless(curves);
    let shape = capped_shape(88_000, 256 * GIB);
    placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
    placer
}

/// A placer in mode `curves` that knows no host.
fn hostless(curves: Curves) -> SchedPlacer {
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    SchedPlacer::new(settings, clock)
}

/// A server's start, as the server makes it (`js-lease-server`'s `job_sizes::begin`): the sizes
/// the store keeps loaded, and else a teaching of the ended jobs begun. Answers the teaching,
/// `None` when the start loaded the sizes.
pub(super) fn start(placer: &SchedPlacer, tables: &Tables) -> Option<Teaching> {
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    loaded
        .is_none()
        .then(|| placer.begin_teaching(&tables.jobs, BRIDGE_PAGES).unwrap())
}

/// Every key `summaries` holds with the stored form of its summary, in key order: what a history
/// holds of its summaries, without the counts of how runs were treated, which start at zero in a
/// server's process.
fn summaries_of(summaries: &Summaries) -> Vec<(Key, Option<Vec<u8>>)> {
    let keys = summaries.keys().cloned();
    keys.map(|key| (key.clone(), summaries.get(&key).map(Summary::encode)))
        .collect()
}

/// What `placer` books for `job` at [`NOW_MS`] and holds of its class, as text: its CPU, its
/// memory and what sized them, its CPU and memory curves, its class's profiles, and the summaries
/// and live allocations of its history.
fn booked_as(placer: &SchedPlacer, job: &JobRecord) -> String {
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    let bounds = sizes.bounds.unwrap();
    let (cpu, memory, from) = sizes.size_of(job, day_of(at(NOW_MS)), &bounds);
    let key = JobSizes::key_of(job);
    let keys = JobSizes::mean_keys_of(job);
    let mut cache = crate::sizes::CurveCache::default();
    let ahead = sizes.ahead_of(
        &keys,
        crate::sizes::Resource::Cpu,
        (0, at(NOW_MS)),
        &mut cache,
    );
    let curve = ahead.and_then(|ahead| ahead.curve);
    let memory_curve = sizes.memory_curve_of(&key, memory, at(NOW_MS));
    let class = sizes.profiles.as_ref().unwrap().get(&key);
    format!(
        "{cpu} {memory} {from:?} {curve:?} {memory_curve:?} {class:?} {:?} {:?}",
        summaries_of(&sizes.summaries),
        sizes.live
    )
}

/// The store's time `secs` seconds after its origin.
pub(super) fn secs(secs: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_secs(secs))
}

/// Writes `value` under `key` straight to the store under the job tables, as another server's
/// write would.
pub(super) fn put(tables: &Tables, key: &str, value: Vec<u8>) {
    let txn = Txn::new().put(key, value, Cond::Any);
    tables.store.inner().txn(txn).unwrap().unwrap();
}

/// The names of the rows of the sizes the store holds.
pub(super) fn row_names(tables: &Tables) -> Vec<String> {
    let page = tables.jobs.sizes_rows(None).unwrap();
    page.rows.into_iter().map(|(name, _)| name).collect()
}

/// The head the store holds: its writer and its version.
fn head_of(tables: &Tables) -> (StoreTime, js_state::Version) {
    let stored = tables.jobs.sizes_head().unwrap().unwrap();
    (stored.head.unwrap().writer, stored.version)
}

/// The whole seconds of the start of the server that wrote the head the store holds: the store's
/// clock moves a few milliseconds at each commit, so a start is stamped just after the second it
/// was set to.
fn writer_secs(tables: &Tables) -> u64 {
    head_of(tables).0.as_duration().as_secs()
}

/// Asserts that a restarted server books a class from its first pass exactly as the server before
/// it would have: a class taught 24 runs of a burst, with a curve under `on`, a job of it running
/// and one freed after the last server's last write; the next start loads the sizes and begins no
/// teaching, and after its first pass the CPU, the memory and what sized them, the CPU and memory
/// curves, the class's profiles, the summaries and the live allocations are those of the last
/// server after its own next pass, which taught the same freed job. Catches a start that books
/// from a history rebuilt from the newest runs with no profiles (every class flat, its sizes from
/// fewer runs) until a read of every ended job ends, which releases twenty minutes apart never
/// let end: a restart that changes how the farm is booked.
#[test]
fn a_restarted_server_books_a_class_from_its_first_pass_as_the_last_server_did() {
    let tables = Tables::new();
    let first = placer_in(Curves::On);
    let teaching = start(&first, &tables).expect("an empty store keeps no sizes");
    assert_eq!(first.teach(teaching), 0);
    pass(&first, &tables);
    teach(
        first.engine().sizes(),
        &tables,
        ("burst", 24),
        &burst_at(20, 352, 140),
    );
    submit(&tables, "running", "burst");
    submit(&tables, "freed", "burst");
    assert_eq!(pass(&first, &tables).len(), 2);
    finish_at(&tables, "freed", 2 * GIB);
    let second = placer_in(Curves::On);
    assert!(start(&second, &tables).is_none(), "the sizes were loaded");
    pass(&second, &tables);
    pass(&first, &tables);
    let job = queued_of(&tables, "next", "burst");
    let (before, after) = (booked_as(&first, &job), booked_as(&second, &job));
    assert!(
        before.contains("Some(JobCurve"),
        "the class books its curve: {before}"
    );
    assert!(before.contains("running"), "a job runs: {before}");
    assert_eq!(after, before);
}

/// Asserts that a start with no sizes kept teaches them as before and writes what its passes size
/// from: its first pass writes the interim history (the newest runs it read) and the head, written
/// by this start; the next start loads exactly that history, takes the head over and teaches
/// nothing; and the server before it, whose teaching then ends, writes no more. Catches a teaching
/// server that writes nothing (on a farm whose read never ends, no start would ever load a
/// history), a start that rebuilds what it loaded, and two servers writing.
#[test]
fn a_start_with_no_sizes_kept_writes_what_it_sizes_from_and_the_next_start_takes_them_over() {
    let tables = Tables::new();
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    runs(&tables, "build", 3, "build", booked(2000, 4 * GIB), end);
    let first = placer_in(Curves::On);
    let started = tables.jobs.now().unwrap();
    let mut teaching = start(&first, &tables).expect("no sizes kept");
    pass(&first, &tables);
    assert_eq!(writer_secs(&tables), started.as_duration().as_secs());
    let interim = {
        let mut engine = first.engine();
        summaries_of(&engine.sizes().held.as_ref().unwrap().interim)
    };
    assert_eq!(
        row_names(&tables).len(),
        interim.len(),
        "a row for each key"
    );
    tables.set_ms(600_000);
    let second = placer_in(Curves::On);
    assert!(start(&second, &tables).is_none());
    assert_eq!(summaries_of(&second.engine().sizes().summaries), interim);
    assert!(
        !teaching.read_page(&first, &tables.jobs).unwrap(),
        "one page"
    );
    first.teach(teaching);
    pass(&first, &tables);
    assert!(first.engine().sizes().stored.writer.is_none());
    assert_eq!(writer_secs(&tables), 600);
}

/// Asserts that a teaching whose read did not end (the server stopped, or a read failed) keeps the
/// interim history the passes sized from as its history, the newest runs and the run a pass freed
/// meanwhile, and teaches that run to the profiles. Catches a stop that drops the history the
/// passes sized from, which a server's last write would then keep for the next start.
#[test]
fn a_teaching_whose_read_did_not_end_keeps_the_history_the_passes_sized_from() {
    let tables = Tables::new();
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    runs(&tables, "build", 3, "build", booked(2000, 4 * GIB), end);
    let placer = placer_in(Curves::On);
    let teaching = placer.begin_teaching(&tables.jobs, BRIDGE_PAGES).unwrap();
    pass(&placer, &tables);
    submit(&tables, "late", "build");
    pass(&placer, &tables);
    finish_at(&tables, "late", 3 * GIB);
    pass(&placer, &tables);
    let interim = {
        let mut engine = placer.engine();
        summaries_of(&engine.sizes().held.as_ref().unwrap().interim)
    };
    assert_eq!(interim.len(), 2, "the client's history and the class's");
    assert_eq!(placer.teach(teaching), 0, "not read through: none");
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    assert_eq!(summaries_of(&sizes.summaries), interim);
    assert!(sizes.held.is_none());
    let late = tables
        .jobs
        .get_job(&js_jobs::JobId::parse("late").unwrap())
        .unwrap()
        .unwrap();
    let class = sizes
        .profiles
        .as_ref()
        .unwrap()
        .get(&JobSizes::key_of(&late));
    assert!(class.is_some(), "the held run taught its class's profiles");
}

/// Asserts that nothing is written before a host is known (runs may wait for the bounds), that a
/// pass that then knows one writes the head, and that a pass that changed nothing writes nothing.
/// Catches a write of runs not yet taught, and a write after every pass whatever it changed.
#[test]
fn nothing_is_written_before_a_host_is_known_or_by_a_pass_that_changed_nothing() {
    let tables = Tables::new();
    let placer = hostless(Curves::Off);
    let teaching = start(&placer, &tables).unwrap();
    placer.teach(teaching);
    placer
        .place_jobs(&tables.jobs, &BTreeMap::new(), (&Quiet, &Quiet))
        .unwrap();
    assert_eq!(tables.jobs.sizes_head().unwrap(), None, "no host known");
    let shape = capped_shape(8000, 16 * GIB);
    placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
    pass(&placer, &tables);
    let written = head_of(&tables);
    pass(&placer, &tables);
    assert_eq!(
        head_of(&tables),
        written,
        "nothing changed: nothing written"
    );
}

/// Asserts that a start that finds the sizes a server that started after it wrote (a server
/// started again late) loads them and writes nothing, its passes included. Catches a stale server
/// that takes the sizes back from the newer one.
#[test]
fn a_start_that_finds_the_sizes_a_later_server_wrote_loads_them_and_writes_nothing() {
    let tables = Tables::new();
    let later = SizesWrite {
        rows: Vec::new(),
        head: SizesHead {
            writer: secs(1_000_000),
            live: BTreeMap::new(),
        },
        after: None,
    };
    let version = tables.jobs.write_sizes(&later).unwrap().unwrap();
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    let expected = LoadedSizes {
        summaries: 0,
        classes: 0,
        unread: 0,
        live: 0,
        writes: false,
    };
    assert_eq!(loaded, Some(expected));
    submit(&tables, "job", "build");
    pass(&placer, &tables);
    assert_eq!(head_of(&tables), (secs(1_000_000), version));
}

/// Before each of the next `left` commits, another server, one that started at 1 s, writes the
/// head again.
fn moved_under(store: Arc<Interfere<Fake>>, left: usize) {
    if left == 0 {
        return;
    }
    let again = Arc::clone(&store);
    store.before_next(move || {
        let head = SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        };
        let txn = Txn::new().put(HEAD, head.encode(), Cond::Any);
        again.inner().txn(txn).unwrap().unwrap();
        moved_under(again, left - 1);
    });
}

/// Asserts that a start whose take-over of the head another server's write moved reads the head
/// again and takes it over, and that one whose every take-over is moved, eight times, loads what
/// the head holds and writes nothing. Catches a start that fails, or writes over a head it did not
/// take over, when the server before it writes at the same moment.
#[test]
fn a_take_over_another_write_moved_is_tried_again_up_to_eight_times() {
    for (moves, writes) in [(1, true), (8, false)] {
        let tables = Tables::new();
        put(
            &tables,
            HEAD,
            SizesHead {
                writer: secs(1),
                live: BTreeMap::new(),
            }
            .encode(),
        );
        tables.set_ms(10_000);
        moved_under(Arc::clone(&tables.store), moves);
        let placer = placer_in(Curves::On);
        let loaded = placer.load_sizes(&tables.jobs).unwrap().unwrap();
        assert_eq!(loaded.writes, writes, "{moves} moves");
        let writer = [1, 10][usize::from(writes)];
        assert_eq!(writer_secs(&tables), writer, "{moves} moves");
    }
}

/// A summary's row: a class seen once, on day 3.
pub(super) fn summary_row(name: &str) -> (Key, Vec<u8>) {
    let key = Key::new(
        Instance::new("kbf"),
        PlatformClass::new(name),
        Basis::Cgroup,
        js_sizing::Shape(7),
        None,
    );
    (key, Summary::new(Basis::Cgroup, Day(3)).encode())
}

/// A class's row that learned no run.
pub(super) fn class_row() -> Vec<u8> {
    StoredClass {
        cpu: Profile::new(CPU_UNIT),
        series: SeriesWindow::default(),
        memory: Profile::new(MEMORY_UNIT),
        held_out: HeldOut::default(),
        last_ended_ms: 9,
    }
    .encode()
}

/// What a class's memory checks row holds: two runs of its whole-series window and two of its
/// held-out window, one of each a miss.
fn memory_checks() -> StoredMemoryChecks {
    let mut checks = StoredMemoryChecks::default();
    checks.series.push(true);
    checks.series.push(false);
    checks.scored.push(false, true);
    checks.scored.push(true, false);
    checks
}

/// The key of the class `class`, as a job of it is keyed.
pub(super) fn key_of_class(class: &str) -> Key {
    let tables = Tables::new();
    JobSizes::key_of(&queued_of(&tables, "probe", class))
}

/// What `placer` holds of the memory checks of the class `key`.
fn memory_of(placer: &SchedPlacer, key: &Key) -> StoredMemoryChecks {
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    let class = sizes.profiles.as_ref().unwrap().get(key);
    class.expect("the class is held").stored_memory()
}

/// Asserts that a class's memory checks are written in a row of their own beside its class row,
/// and that a restarted server loads them as the last server held them: a class taught 24 runs
/// with a whole memory series (16 runs in each window) has one row of each kind, and the next
/// start loads the class with the same windows and no row unread. Catches a row that is not written, a load that gives the class empty windows, and a
/// window that is not kept as it was.
#[test]
fn a_classs_memory_checks_are_written_beside_its_class_row_and_loaded_with_it() {
    let tables = Tables::new();
    let first = placer_in(Curves::On);
    let teaching = start(&first, &tables).unwrap();
    first.teach(teaching);
    pass(&first, &tables);
    teach_memory(
        first.engine().sizes(),
        &tables,
        ("link", 24),
        &[512, 1024, 2048],
    );
    pass(&first, &tables);
    let key = key_of_class("link");
    let names = row_names(&tables);
    let of_kind = |kind: char| names.iter().filter(|name| name.starts_with(kind)).count();
    assert_eq!(
        (of_kind(CLASS), of_kind(MEMORY_CHECKS)),
        (1, 1),
        "{names:?}"
    );
    assert!(names.contains(&row_name(MEMORY_CHECKS, &key)), "{names:?}");
    let held = memory_of(&first, &key);
    assert_eq!((held.series.runs(), held.scored.runs()), (16, 16));
    assert!(held.series.usable() >= 12, "{held:?}");
    tables.set_ms(600_000);
    let second = placer_in(Curves::On);
    let loaded = second.load_sizes(&tables.jobs).unwrap().unwrap();
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(memory_of(&second, &key), held);
}

/// Asserts that a memory checks row of a class with no class row is unread: a load counts it
/// with the rows it cannot read, gives no class its windows, and the first write deletes it while
/// the rows of the class that has both stay, and that a row that does not decode is unread the
/// same. Catches a load that keeps a row of a class it does not hold, one that fails on a damaged
/// row, and a class given the windows of another's row.
#[test]
fn a_memory_checks_row_of_a_class_with_no_class_row_is_unread_and_deleted() {
    let tables = Tables::new();
    put(
        &tables,
        HEAD,
        SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        }
        .encode(),
    );
    let (good, bytes) = summary_row("good");
    let (orphan, _) = summary_row("orphan");
    let (damaged, _) = summary_row("damaged");
    put(&tables, &row_key(&row_name(SUMMARY, &good)), bytes);
    put(&tables, &row_key(&row_name(CLASS, &good)), class_row());
    let checks = memory_checks();
    let row = |key: &Key| row_key(&row_name(MEMORY_CHECKS, key));
    put(&tables, &row(&good), checks.encode());
    put(&tables, &row(&orphan), checks.encode());
    put(&tables, &row(&damaged), vec![1, 2]);
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    let expected = LoadedSizes {
        summaries: 1,
        classes: 1,
        unread: 2,
        live: 0,
        writes: true,
    };
    assert_eq!(loaded, Some(expected));
    assert_eq!(memory_of(&placer, &good), checks);
    pass(&placer, &tables);
    let kept = [
        row_name(CLASS, &good),
        row_name(MEMORY_CHECKS, &good),
        row_name(RUN_CURVES, &good),
        row_name(SUMMARY, &good),
    ];
    assert_eq!(row_names(&tables), kept);
}

/// What `placer` holds of the spans of the class `key`, and how many memory runs its profile keeps.
fn spans_of(placer: &SchedPlacer, key: &Key) -> (StoredTailSpans, usize) {
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    let class = sizes.profiles.as_ref().unwrap().get(key);
    let class = class.expect("the class is held");
    (class.stored_spans(), class.stored().memory.runs())
}

/// Asserts that what a class's memory runs held span by span after 128 s is written in a row of
/// its own beside its class row, and that a restarted server loads it as the last server held it:
/// a class taught 24 runs of 200 s (2 s a point: 1 GiB to their 128th second, then 4 GiB) has
/// one spans row, holding a run for each memory run its profile keeps, and the next start loads
/// the class with the same spans and no row unread. Catches a spans row that is not written, a
/// load that gives the class no spans or another's, and spans out of step with the runs kept.
#[test]
fn a_classs_spans_are_written_beside_its_class_row_and_loaded_with_it() {
    let tables = Tables::new();
    let first = placer_in(Curves::On);
    let teaching = start(&first, &tables).unwrap();
    first.teach(teaching);
    pass(&first, &tables);
    let points = [vec![1_024; 64], vec![4_096; 36]].concat();
    for at in 0..24 {
        let id = format!("long-{at:02}");
        let job = memory_run_at(&tables, (&id, "long"), (2, &points));
        assert!(first.engine().sizes().observe(&job, run_booking()), "{id}");
    }
    pass(&first, &tables);
    let key = key_of_class("long");
    let names = row_names(&tables);
    assert!(names.contains(&row_name(TAIL_SPANS, &key)), "{names:?}");
    let (held, runs) = spans_of(&first, &key);
    assert!(runs > 0);
    assert_eq!(held.spans.len(), runs);
    tables.set_ms(600_000);
    let second = placer_in(Curves::On);
    let loaded = second.load_sizes(&tables.jobs).unwrap().unwrap();
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(spans_of(&second, &key), (held, runs));
}

/// Asserts that a spans row of a class with no class row is unread: a load counts it with the
/// rows it cannot read and the first write deletes it while the rows of the class that has both
/// stay, and that a spans row that does not decode is unread the same. Catches a load that keeps
/// a spans row of a class it does not hold, and one that fails on a damaged row.
#[test]
fn a_spans_row_of_a_class_with_no_class_row_is_unread_and_deleted() {
    let tables = Tables::new();
    put(
        &tables,
        HEAD,
        SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        }
        .encode(),
    );
    let (good, bytes) = summary_row("good");
    let (orphan, _) = summary_row("orphan");
    let (damaged, _) = summary_row("damaged");
    put(&tables, &row_key(&row_name(SUMMARY, &good)), bytes);
    put(&tables, &row_key(&row_name(CLASS, &good)), class_row());
    let spans = StoredTailSpans::default();
    let row = |key: &Key| row_key(&row_name(TAIL_SPANS, key));
    put(&tables, &row(&good), spans.encode());
    put(&tables, &row(&orphan), spans.encode());
    put(&tables, &row(&damaged), vec![1, 2]);
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    let expected = LoadedSizes {
        summaries: 1,
        classes: 1,
        unread: 2,
        live: 0,
        writes: true,
    };
    assert_eq!(loaded, Some(expected));
    assert_eq!(spans_of(&placer, &good), (spans, 0));
    pass(&placer, &tables);
    let kept = [
        row_name(CLASS, &good),
        row_name(RUN_CURVES, &good),
        row_name(SUMMARY, &good),
        row_name(TAIL_SPANS, &good),
    ];
    assert_eq!(row_names(&tables), kept);
}

/// Asserts that a class row with no memory checks row (a server of a build before the row kept
/// none) loads with its two windows empty, with nothing unread, and the first write writes no
/// memory checks row for it. Catches a load that fails on a class with no such row, and windows
/// given a class from nowhere.
#[test]
fn a_class_row_with_no_memory_checks_row_loads_with_empty_windows() {
    let tables = Tables::new();
    put(
        &tables,
        HEAD,
        SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        }
        .encode(),
    );
    let (good, bytes) = summary_row("good");
    put(&tables, &row_key(&row_name(SUMMARY, &good)), bytes);
    put(&tables, &row_key(&row_name(CLASS, &good)), class_row());
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap().unwrap();
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(memory_of(&placer, &good), StoredMemoryChecks::default());
    pass(&placer, &tables);
    // The class has no series row either, so its first write stores the series made from its
    // profiles, in the row of that kind alone: it still writes no memory checks row.
    let kept = [
        row_name(CLASS, &good),
        row_name(RUN_CURVES, &good),
        row_name(SUMMARY, &good),
    ];
    assert_eq!(row_names(&tables), kept);
}

/// Asserts that a load reads every row, a page at a time, takes the summaries and classes that
/// decode, leaves out every other row (a summary or a class whose bytes do not decode, a name of
/// no kind this build writes, one that is not hex, and 1001 more that fill a second page) and
/// counts them, and that the first write deletes them while the rows that decoded stay. Catches a
/// load that fails on a damaged row, stops at its first page, or keeps rows it can never read.
#[test]
fn rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write() {
    let tables = Tables::new();
    put(
        &tables,
        HEAD,
        SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        }
        .encode(),
    );
    let (good, bytes) = summary_row("good");
    put(&tables, &row_key(&row_name(SUMMARY, &good)), bytes);
    let (bad, _) = summary_row("bad");
    put(&tables, &row_key(&row_name(SUMMARY, &bad)), vec![1, 2]);
    put(&tables, &row_key(&row_name(CLASS, &good)), class_row());
    put(&tables, &row_key(&row_name(CLASS, &bad)), vec![1, 2]);
    put(&tables, &row_key(&row_name('z', &good)), class_row());
    put(&tables, &row_key("snothex"), vec![]);
    for at in 0..1001 {
        put(&tables, &row_key(&format!("x{at:04}")), vec![]);
    }
    tables.set_ms(10_000);
    let placer = placer_in(Curves::On);
    let loaded = placer.load_sizes(&tables.jobs).unwrap();
    let expected = LoadedSizes {
        summaries: 1,
        classes: 1,
        unread: 1005,
        live: 0,
        writes: true,
    };
    assert_eq!(loaded, Some(expected));
    pass(&placer, &tables);
    // The class that decoded had no series row: its first write stores the series made from its
    // profiles.
    let kept = vec![
        row_name(CLASS, &good),
        row_name(RUN_CURVES, &good),
        row_name(SUMMARY, &good),
    ];
    assert_eq!(row_names(&tables), kept);
}

/// Asserts that a head this build cannot read (a later build's) loads nothing, so the start
/// teaches the sizes from the ended jobs, but is taken over, and that the first write deletes
/// the rows that were written beside it (a class's memory checks row and its spans row among
/// them) but for the row of a key its teaching taught, which it writes again and keeps. Catches a
/// start that fails on a later build's head, one that loads rows of a head it cannot read (a
/// memory checks or spans row included), and a write that deletes after it puts the same row.
#[test]
fn a_head_this_build_cannot_read_is_taken_over_and_its_rows_deleted() {
    let tables = Tables::new();
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    let built = runs(&tables, "build", 1, "build", booked(2000, 4 * GIB), end).remove(0);
    put(&tables, HEAD, vec![9, 9]);
    let (good, bytes) = summary_row("good");
    put(&tables, &row_key(&row_name(SUMMARY, &good)), bytes.clone());
    put(&tables, &row_key(&row_name(CLASS, &good)), class_row());
    let checks = memory_checks().encode();
    put(&tables, &row_key(&row_name(MEMORY_CHECKS, &good)), checks);
    let spans = StoredTailSpans::default().encode();
    put(&tables, &row_key(&row_name(TAIL_SPANS, &good)), spans);
    let curves = StoredRunCurves::default().encode();
    put(&tables, &row_key(&row_name(RUN_CURVES, &good)), curves);
    put(&tables, &row_key("x"), vec![]);
    // A row of a key the start's teaching also teaches: rewritten, not deleted.
    let build = row_name(SUMMARY, &JobSizes::key_of(&built));
    put(&tables, &row_key(&build), bytes);
    tables.set_ms(10_000);
    let placer = placer_in(Curves::Off);
    let teaching = start(&placer, &tables).expect("nothing loaded: a teaching");
    placer.teach(teaching);
    pass(&placer, &tables);
    assert_eq!(writer_secs(&tables), 10);
    let mut held: Vec<String> = {
        let mut engine = placer.engine();
        let keys = engine
            .sizes()
            .summaries
            .keys()
            .map(|key| row_name(SUMMARY, key));
        keys.collect()
    };
    held.sort();
    assert!(held.contains(&build), "{held:?}");
    assert_eq!(row_names(&tables), held);
}

/// Asserts that a server with curves off, which keeps no profiles, loads the summaries and none of
/// the classes, and its first write deletes the classes' rows and their memory checks rows.
/// Catches rows of profiles kept that no server holds.
#[test]
fn a_server_that_keeps_no_profiles_deletes_their_rows() {
    let tables = Tables::new();
    let first = placer_in(Curves::On);
    let teaching = start(&first, &tables).unwrap();
    first.teach(teaching);
    pass(&first, &tables);
    teach(
        first.engine().sizes(),
        &tables,
        ("burst", 2),
        &burst_at(20, 352, 140),
    );
    pass(&first, &tables);
    let names = row_names(&tables);
    assert!(
        names.iter().any(|name| name.starts_with(CLASS)),
        "{names:?}"
    );
    assert!(
        names.iter().any(|name| name.starts_with(MEMORY_CHECKS)),
        "{names:?}"
    );
    assert!(
        names.iter().any(|name| name.starts_with(RUN_CURVES)),
        "{names:?}"
    );
    tables.set_ms(600_000);
    let second = placer_in(Curves::Off);
    let loaded = second.load_sizes(&tables.jobs).unwrap().unwrap();
    assert_eq!(loaded.classes, 1);
    assert!(second.engine().sizes().profiles.is_none());
    submit(&tables, "job", "burst");
    pass(&second, &tables);
    let names = row_names(&tables);
    assert!(
        !names.is_empty() & names.iter().all(|name| name.starts_with(SUMMARY)),
        "{names:?}"
    );
}

/// Asserts that the row of a summary an eviction dropped is deleted by the next write, whether
/// the summary changed since the last write or not, and that a key counted changed and no longer
/// held writes no row, so the
/// store holds a row for exactly the summaries held; and that a run that makes no class (a
/// failure of a class with no profile) counts no class changed. Catches rows of keys no server
/// holds kept for ever.
#[test]
fn the_row_of_a_summary_an_eviction_dropped_is_deleted() {
    let tables = Tables::new();
    let placer = placer_in(Curves::On);
    let teaching = start(&placer, &tables).unwrap();
    placer.teach(teaching);
    pass(&placer, &tables);
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    let day = 86_400_000;
    // One class a day, each a day after the last: the fifth evicts the first. The summaries hold
    // the bytes of four keys (each of this client's keys takes the same), two of them pinned.
    for (at, class) in ["a", "b", "c", "d", "e"].into_iter().enumerate() {
        tables.set_ms(u64::try_from(at + 10).unwrap() * day);
        let job = runs(&tables, class, 1, class, booked(2000, 4 * GIB), end).remove(0);
        if at == 0 {
            let unit = Summaries::entry_bytes(&JobSizes::key_of(&job));
            placer.engine().sizes().summaries =
                Summaries::with_limits(4 * unit, 4 * unit, 2 * unit);
        }
        placer.engine().sizes().observe(&job, booked(2000, 4 * GIB));
        pass(&placer, &tables);
    }
    // A key counted changed that the history no longer holds by the write, as a key an eviction
    // drops between two passes is: its row is deleted, and none is written.
    let (dropped, _) = summary_row("dropped");
    let failure = failed(&tables, "never-1", "never");
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    sizes.stored.summary_changed(&dropped);
    sizes.observe(&failure, booked(2000, 4 * GIB));
    let never = JobSizes::key_of(&failure);
    assert!(
        !sizes.stored.changed_classes.contains(&never),
        "no class made"
    );
    drop(engine);
    pass(&placer, &tables);
    let mut held: Vec<String> = {
        let mut engine = placer.engine();
        let keys = engine
            .sizes()
            .summaries
            .keys()
            .map(|key| row_name(SUMMARY, key));
        keys.collect()
    };
    held.sort();
    let summaries: Vec<String> = row_names(&tables)
        .into_iter()
        .filter(|name| name.starts_with(SUMMARY))
        .collect();
    assert!(!summaries.contains(&row_name(SUMMARY, &dropped)));
    assert_eq!(summaries, held);
}

/// Asserts that a write that fails is written by the next pass; that a write the head moved
/// under, by a server that started earlier, reads the head and the rows again (a read that fails
/// is let go, and the next pass reads them again), then writes every row it holds over them and
/// deletes the rows it does not hold. Catches a failed write that loses what changed, and rows of
/// another server's left beside this one's.
#[test]
fn a_write_that_did_not_commit_is_written_by_a_next_pass() {
    let tables = Tables::new();
    tables.set_ms(10_000);
    let placer = placer_in(Curves::Off);
    let teaching = start(&placer, &tables).unwrap();
    placer.teach(teaching);
    tables.store.fail_next();
    pass(&placer, &tables);
    assert_eq!(tables.jobs.sizes_head().unwrap(), None, "the write failed");
    let other = SizesWrite {
        rows: vec![("sother".to_owned(), Some(vec![1]))],
        head: SizesHead {
            writer: secs(1),
            live: BTreeMap::new(),
        },
        after: None,
    };
    tables.jobs.write_sizes(&other).unwrap().unwrap();
    let end = || exited(0, 2 * GIB, Duration::from_secs(30));
    let job = runs(&tables, "build", 1, "build", booked(2000, 4 * GIB), end).remove(0);
    placer.engine().sizes().observe(&job, booked(2000, 4 * GIB));
    let store = Arc::clone(&tables.store);
    tables.store.before_next(move || store.fail_read_after(0));
    pass(&placer, &tables);
    assert_eq!(
        writer_secs(&tables),
        1,
        "a conflict, then a read that failed"
    );
    pass(&placer, &tables);
    assert_eq!(writer_secs(&tables), 1, "a conflict, the rows read again");
    pass(&placer, &tables);
    assert_eq!(writer_secs(&tables), 10);
    let held: Vec<String> = {
        let mut engine = placer.engine();
        let keys = engine
            .sizes()
            .summaries
            .keys()
            .map(|key| row_name(SUMMARY, key));
        let mut held: Vec<String> = keys.collect();
        held.sort();
        held
    };
    assert_eq!(row_names(&tables), held);
}
