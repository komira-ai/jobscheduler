//! The series a class keeps beside its profiles, as a server stores and loads them (`r` rows,
//! [`js_sizing::StoredRunCurves`]): written with the class's other rows, read in preference to the
//! profiles' own record of the runs, converted from the profiles when a class has none, and
//! deleted with the class. The job tables on the in-memory fake, every clock the test's.

use std::collections::BTreeMap;

use js_jobs::SizesHead;
use js_sizing::{Key, StoredClass, StoredMemoryChecks, StoredRunCurves, StoredTailSpans};
use js_state::{Cond, Store as _, Txn};
use js_types::sched::FarmTime;

use super::super::curve_rig::{memory_run_at, run_booking, series_run, teach_both};
use super::super::profile::ahead::{CurveCache, Resource};
use super::super::tests::pass;
use super::super::{Curves, MeanKeys};
use super::tests::{
    HEAD, NOW_MS, class_row, key_of_class, placer_in, put, row_key, row_names, secs, start,
    summary_row,
};
use super::{CLASS, LoadedSizes, MEMORY_CHECKS, RUN_CURVES, SUMMARY, TAIL_SPANS, row_name};
use crate::engine::rig::Tables;
use crate::place::SchedPlacer;

/// What `placer` holds of the series of the class `key`.
fn curves_of(placer: &SchedPlacer, key: &Key) -> StoredRunCurves {
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    let class = sizes.profiles.as_ref().unwrap().get(key);
    class.expect("the class is held").stored_curves()
}

/// A period in seconds and its points.
type Curve = (u16, Vec<u64>);

/// What `placer` holds of the curves of the class `key`: its CPU period and points in millicores,
/// and its memory period and points in MiB, as a new job of it is charged ([`JobSizes::ahead_of`]).
fn curves_at_0(placer: &SchedPlacer, key: &Key) -> (Option<Curve>, Option<Curve>) {
    let keys = MeanKeys {
        own: key.clone(),
        target: None,
        target_kind: None,
        fallback: None,
        client: key.clone(),
        os: String::new(),
    };
    let mut engine = placer.engine();
    let sizes = engine.sizes();
    let read = |resource, mib: bool| {
        let now = FarmTime::from_millis(NOW_MS);
        let mut cache = CurveCache::default();
        let ahead = sizes
            .ahead_of(&keys, resource, (0, now), &mut cache)
            .unwrap();
        let shift = if mib { 20 } else { 0 };
        ahead.curve.map(|curve| {
            let values = curve.values().iter().map(|value| value >> shift);
            (
                u16::try_from(curve.period_ms() / 1_000).unwrap(),
                values.collect(),
            )
        })
    };
    (read(Resource::Cpu, false), read(Resource::Memory, true))
}

/// Deletes the row `name` of the sizes the store holds, as a server of a build that never wrote
/// it would have left the store.
fn delete(tables: &Tables, name: &str) {
    let txn = Txn::new().delete(row_key(name), Cond::Any);
    tables.store.inner().txn(txn).unwrap().unwrap();
}

/// A first server over a store with nothing: it teaches `class` `runs` runs of 20 s that used a
/// core and 1 GiB, and its pass writes the rows.
fn first_server(tables: &Tables, (class, runs): (&str, usize)) -> SchedPlacer {
    let first = placer_in(Curves::On);
    let teaching = start(&first, tables).unwrap();
    first.teach(teaching);
    pass(&first, tables);
    teach_both(
        first.engine().sizes(),
        tables,
        (class, runs),
        (16, 1024, 20),
    );
    pass(&first, tables);
    first
}

/// A next server over the store, started `at_ms` after the store's origin: it loads the sizes.
fn next_server(tables: &Tables, at_ms: u64) -> (SchedPlacer, LoadedSizes) {
    tables.set_ms(at_ms);
    let next = placer_in(Curves::On);
    let loaded = next.load_sizes(&tables.jobs).unwrap().unwrap();
    (next, loaded)
}

/// Asserts that the series a class kept are written in a row of their own beside its class row,
/// and that a restarted server loads them as the last server held them: a class taught three runs
/// of 20 s (a core, 1 GiB) has one series row, holding three CPU series and three memory series,
/// and the next start loads the class with the same series, reads its curves as they were (CPU in
/// 2 s points of 1,000 millicores, memory in 1 s points of 1,024 MiB), has nothing unread, and its
/// first pass writes nothing, having nothing to convert. Catches a series row that is not
/// written, a load that gives the class no series or another's, and a restart that rewrites
/// every class.
#[test]
fn the_series_of_a_class_are_written_beside_its_class_row_and_loaded_with_it() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    let names = row_names(&tables);
    assert!(names.contains(&row_name(RUN_CURVES, &key)), "{names:?}");
    let held = curves_of(&first, &key);
    assert_eq!((held.cpu.len(), held.memory.len()), (3, 3));
    let curves = curves_at_0(&first, &key);
    assert_eq!(
        curves,
        (Some((2, vec![1_000; 10])), Some((1, vec![1_024; 20])))
    );
    let (second, loaded) = next_server(&tables, 600_000);
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(curves_of(&second, &key), held);
    let head = tables.jobs.sizes_head().unwrap().unwrap().version;
    // A curve is read once a host is known: after a pass.
    pass(&second, &tables);
    assert_eq!(curves_at_0(&second, &key), curves);
    assert_eq!(tables.jobs.sizes_head().unwrap().unwrap().version, head);
}

/// Asserts that a class with no series row (a server of the build before it wrote the class) has
/// its series converted from its profiles when it is loaded, and that its first pass stores them
/// once: a class taught three runs of 20 s, its series row deleted, loads with its CPU series as
/// the agent sent them (2 s points of a core, the profile's slots being 2 s) and its memory as the
/// profile's 2 s slots (ten points of 1,024 MiB where the agent sent twenty of a second); the pass
/// writes the row, and the start after it loads the same series, converts nothing and writes
/// nothing. Catches a class that restarts with no curve, a conversion that is not stored, and one
/// stored again by every start.
#[test]
fn a_class_with_no_series_row_has_them_converted_from_its_profiles_and_stored_once() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    let held = curves_of(&first, &key);
    delete(&tables, &row_name(RUN_CURVES, &key));
    let (second, loaded) = next_server(&tables, 600_000);
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    let converted = curves_of(&second, &key);
    assert_eq!(converted.cpu, held.cpu);
    pass(&second, &tables);
    assert_eq!(
        curves_at_0(&second, &key),
        (Some((2, vec![1_000; 10])), Some((2, vec![1_024; 10])))
    );
    let names = row_names(&tables);
    assert!(names.contains(&row_name(RUN_CURVES, &key)), "{names:?}");
    let (third, loaded) = next_server(&tables, 1_200_000);
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(curves_of(&third, &key), converted);
    let head = tables.jobs.sizes_head().unwrap().unwrap().version;
    pass(&third, &tables);
    assert_eq!(tables.jobs.sizes_head().unwrap().unwrap().version, head);
}

/// Asserts how a memory run's part after 128 s is converted when a class has no series row: a class
/// taught three runs of 200 s at 2 s a point (1,024 MiB to the 128th second, 2,048 MiB to the 168th,
/// then 4,096 MiB), with its series row deleted, is read from its spans row (the most in each span
/// of 32 s: 2,048 in the first, 4,096 after) as 64 points of 1,024, 16 of 2,048 and 20 of 4,096, and,
/// with its spans row deleted too (a build before the spans), from its peak after 128 s over the
/// whole tail: 64 of 1,024 and 36 of 4,096. Catches a conversion that ignores the spans the class
/// kept and one that reads a tail as flat when it has spans.
#[test]
fn a_memory_runs_tail_is_converted_from_its_spans_or_else_its_peak() {
    let tables = Tables::new();
    let first = placer_in(Curves::On);
    let teaching = start(&first, &tables).unwrap();
    first.teach(teaching);
    pass(&first, &tables);
    let points = [vec![1_024; 64], vec![2_048; 20], vec![4_096; 16]].concat();
    for at in 0..3 {
        let id = format!("tail-{at}");
        let job = memory_run_at(&tables, (&id, "tail"), (2, &points));
        assert!(first.engine().sizes().observe(&job, run_booking()), "{id}");
    }
    pass(&first, &tables);
    let key = key_of_class("tail");
    let whole = curves_at_0(&first, &key).1;
    assert_eq!(whole, Some((2, to_u64(&points))));
    delete(&tables, &row_name(RUN_CURVES, &key));
    let (second, _) = next_server(&tables, 600_000);
    pass(&second, &tables);
    let spans = [vec![1_024; 64], vec![2_048; 16], vec![4_096; 20]].concat();
    assert_eq!(curves_at_0(&second, &key).1, Some((2, to_u64(&spans))));
    delete(&tables, &row_name(RUN_CURVES, &key));
    delete(&tables, &row_name(TAIL_SPANS, &key));
    let (third, _) = next_server(&tables, 1_200_000);
    pass(&third, &tables);
    let peak = [vec![1_024; 64], vec![4_096; 36]].concat();
    assert_eq!(curves_at_0(&third, &key).1, Some((2, to_u64(&peak))));
}

/// `points` as the wider figure the curves are read in.
fn to_u64(points: &[u32]) -> Vec<u64> {
    points.iter().map(|point| u64::from(*point)).collect()
}

/// Asserts that a series row of a class with no class row is unread, and so is one that does not
/// decode (it is cut short): a load counts them with
/// the rows it cannot read, gives no class their series, and the first write deletes them while
/// the rows of the class that has all of its own stay. Catches a load that keeps the row of a
/// class it does not hold, and one that fails on a damaged row.
#[test]
fn a_series_row_of_a_class_with_no_class_row_or_that_does_not_decode_is_unread_and_deleted() {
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
    let row = |key: &Key| row_key(&row_name(RUN_CURVES, key));
    let curves = StoredRunCurves::default();
    put(&tables, &row(&good), curves.encode());
    put(&tables, &row(&orphan), curves.encode());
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
    assert_eq!(curves_of(&placer, &good), curves);
    pass(&placer, &tables);
    let kept = [
        row_name(CLASS, &good),
        row_name(RUN_CURVES, &good),
        row_name(SUMMARY, &good),
    ];
    assert_eq!(row_names(&tables), kept);
}

/// Asserts that the rows of a class an eviction drops are all deleted by the next write, its
/// series row among them: two classes taught three runs each, the bound then set to hold one
/// class less than they hold and a run of the later class learned; the class whose last run ended
/// first is dropped, and the store holds no row of its key, every kind, while the later class
/// keeps its rows. Catches a series row left behind for ever by a class no server holds.
#[test]
fn the_series_row_of_a_class_an_eviction_dropped_is_deleted() {
    let tables = Tables::new();
    let first = first_server(&tables, ("old", 3));
    teach_both(first.engine().sizes(), &tables, ("new", 3), (16, 1024, 20));
    pass(&first, &tables);
    let (old, new) = (key_of_class("old"), key_of_class("new"));
    let names = row_names(&tables);
    for key in [&old, &new] {
        for kind in [CLASS, MEMORY_CHECKS, TAIL_SPANS, RUN_CURVES] {
            assert!(names.contains(&row_name(kind, key)), "{kind} {names:?}");
        }
    }
    let mut engine = first.engine();
    engine.sizes().profiles.as_mut().unwrap().bound_under_held();
    drop(engine);
    let more = ("new-more", "new");
    let job = series_run(&tables, more, (&[16; 10], 2));
    assert!(first.engine().sizes().observe(&job, run_booking()));
    pass(&first, &tables);
    let names = row_names(&tables);
    for kind in [CLASS, MEMORY_CHECKS, TAIL_SPANS, RUN_CURVES] {
        assert!(!names.contains(&row_name(kind, &old)), "{kind} {names:?}");
        assert!(names.contains(&row_name(kind, &new)), "{kind} {names:?}");
    }
}

/// What the build before the `r` kind does with the rows of a store, as a mirror of its loader and
/// not that build's code, which a test of this build cannot run: it reads the rows of the kinds it
/// writes (`s`, `c`, `m` and `t`) by the decoders of this build, which no change here touches, and
/// counts a row of any other kind unread, to delete it with the next write (the loader's arm for a
/// kind it does not know is the one `rows_that_do_not_decode_are_left_out_and_deleted_by_the_next_write`
/// in `sizes_stored_tests` runs). Answers what it read of each class (its profiles, its memory checks, its spans) and the
/// names it counts unread.
fn previous_release_reads(
    tables: &Tables,
) -> (
    Vec<(String, StoredClass)>,
    Vec<StoredTailSpans>,
    Vec<String>,
) {
    let (mut classes, mut spans, mut unread) = (Vec::new(), Vec::new(), Vec::new());
    for (name, bytes) in tables.jobs.sizes_rows(None).unwrap().rows {
        match name.chars().next() {
            Some(CLASS) => classes.push((name, StoredClass::decode(&bytes).expect("a class"))),
            Some(TAIL_SPANS) => spans.push(StoredTailSpans::decode(&bytes).expect("spans")),
            Some(MEMORY_CHECKS) => {
                StoredMemoryChecks::decode(&bytes).expect("memory checks");
            }
            Some(SUMMARY) => {}
            _ => unread.push(name),
        }
    }
    (classes, spans, unread)
}

/// Asserts that the build before the `r` kind reads what this build writes and loses only the
/// series: after a pass of three runs, every `c`, `m` and `t` row decodes by the decoders that
/// build has (the shapes are unchanged), the profiles and spans it reads are what this build
/// holds, and the one row it cannot read is the class's `r` row, which it counts unread and
/// deletes. Catches a change to the shape of a row the build before reads, and a series kept in a
/// row that build would take for its own.
#[test]
fn the_build_before_reads_the_class_and_spans_rows_and_deletes_the_series_row() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    let (classes, spans, unread) = previous_release_reads(&tables);
    assert_eq!(unread, [row_name(RUN_CURVES, &key)]);
    let mut engine = first.engine();
    let class = engine.sizes().profiles.as_ref().unwrap().get(&key).unwrap();
    assert_eq!(classes, [(row_name(CLASS, &key), class.stored())]);
    assert_eq!(spans, [class.stored_spans()]);
}

/// Asserts that a class that learns another run has its series row written again with it: a class
/// taught three runs, then a fourth (a CPU run of 20 s and a memory run of 20 s of one-second
/// points, which a conversion from the profile's two-second slots would read as ten points), is
/// written by the next pass; the start after it holds the four series of each resource as the last
/// server held them, reads the class's curves as it did (memory in one-second points) and writes
/// nothing. Catches a series row that is stored once and not replaced, which would convert the
/// newest run from the profile at every restart and lose what the agent recorded.
#[test]
fn a_class_that_learns_another_run_has_its_series_row_written_again() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    let cpu = series_run(&tables, ("both-cpu", "both"), (&[16; 10], 2));
    assert!(first.engine().sizes().observe(&cpu, run_booking()));
    let memory = memory_run_at(&tables, ("both-mem", "both"), (1, &[1_024; 20]));
    assert!(first.engine().sizes().observe(&memory, run_booking()));
    pass(&first, &tables);
    let held = curves_of(&first, &key);
    assert_eq!((held.cpu.len(), held.memory.len()), (4, 4));
    let read = curves_at_0(&first, &key);
    assert_eq!(read.1, Some((1, vec![1_024; 20])));
    let (second, loaded) = next_server(&tables, 600_000);
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    assert_eq!(curves_of(&second, &key), held);
    let head = tables.jobs.sizes_head().unwrap().unwrap().version;
    pass(&second, &tables);
    assert_eq!(curves_at_0(&second, &key), read);
    assert_eq!(tables.jobs.sizes_head().unwrap().unwrap().version, head);
}

/// The bytes of each row of the sizes the store holds, by name.
fn rows_of(tables: &Tables) -> BTreeMap<String, Vec<u8>> {
    tables
        .jobs
        .sizes_rows(None)
        .unwrap()
        .rows
        .into_iter()
        .collect()
}

/// Asserts that a class whose series row holds fewer runs than its profiles keep has the missing
/// ones converted and stored, the others kept: a class taught two runs, whose series row is
/// kept, then a third (a CPU run and a memory run of one-second points) written to its class row
/// only (the series row put back as of two runs), loads with three series of each resource, the
/// two the row held and the third read from the profile (CPU as the agent sent it; memory in
/// two-second points, ten of 1 GiB). Its first pass writes the series row alone, no other row
/// changing, and the start after it converts nothing and writes nothing. Catches a class that
/// restarts without the run its row lacks, a conversion that is not stored, and one that rewrites
/// the rows it did not change.
#[test]
fn a_series_row_that_holds_fewer_runs_than_the_profiles_keep_has_the_missing_ones_converted() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 2));
    let key = key_of_class("both");
    let name = row_name(RUN_CURVES, &key);
    let of_two = rows_of(&tables)[&name].clone();
    let cpu = series_run(&tables, ("both-cpu", "both"), (&[16; 10], 2));
    assert!(first.engine().sizes().observe(&cpu, run_booking()));
    let memory = memory_run_at(&tables, ("both-mem", "both"), (1, &[1_024; 20]));
    assert!(first.engine().sizes().observe(&memory, run_booking()));
    pass(&first, &tables);
    let held = curves_of(&first, &key);
    assert_eq!((held.cpu.len(), held.memory.len()), (3, 3));
    assert_ne!(rows_of(&tables)[&name], of_two);
    put(&tables, &row_key(&name), of_two);
    let before = rows_of(&tables);
    let (second, loaded) = next_server(&tables, 600_000);
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    let completed = curves_of(&second, &key);
    assert_eq!((completed.cpu.len(), completed.memory.len()), (3, 3));
    assert_eq!(completed.cpu, held.cpu);
    assert_ne!(completed.memory, held.memory);
    pass(&second, &tables);
    assert_eq!(
        curves_at_0(&second, &key),
        (Some((2, vec![1_000; 10])), Some((2, vec![1_024; 10])))
    );
    let after = rows_of(&tables);
    let changed: Vec<&String> = after
        .iter()
        .filter(|(row, bytes)| before.get(*row) != Some(*bytes))
        .map(|(row, _)| row)
        .collect();
    assert_eq!(changed, [&name]);
    assert_eq!(after[&name], completed.encode());
    let (third, _) = next_server(&tables, 1_200_000);
    assert_eq!(curves_of(&third, &key), completed);
    let head = tables.jobs.sizes_head().unwrap().unwrap().version;
    pass(&third, &tables);
    assert_eq!(tables.jobs.sizes_head().unwrap().unwrap().version, head);
}

/// Asserts that a conversion a write did not commit is stored by the next pass: a class whose
/// series row is gone loads with its series converted; the pass that writes them fails, so the
/// store holds no series row; the next pass writes it. Catches a converted series that is counted
/// stored when its write failed, and so is lost until the class next learns a run.
#[test]
fn a_conversion_whose_write_did_not_commit_is_written_by_the_next_pass() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    let name = row_name(RUN_CURVES, &key);
    delete(&tables, &name);
    let (second, _) = next_server(&tables, 600_000);
    tables.store.fail_next();
    pass(&second, &tables);
    let names = row_names(&tables);
    assert!(!names.contains(&name), "{names:?}");
    pass(&second, &tables);
    assert_eq!(rows_of(&tables)[&name], curves_of(&second, &key).encode());
    drop(first);
}

/// Asserts that a server that keeps no profiles deletes no series row it never read: a class
/// whose series row is gone (a server of the build before wrote it) is loaded by a server with
/// curves off, which keeps no class; the write it takes deletes the class's rows, and names no
/// series row, as none is stored. Catches a delete for every class of the store that has no
/// series row, however large it is.
#[test]
fn a_server_that_keeps_no_profiles_names_no_series_row_it_never_read() {
    let tables = Tables::new();
    let first = first_server(&tables, ("both", 3));
    let key = key_of_class("both");
    delete(&tables, &row_name(RUN_CURVES, &key));
    tables.set_ms(600_000);
    let second = placer_in(Curves::Off);
    let loaded = second.load_sizes(&tables.jobs).unwrap().unwrap();
    assert_eq!((loaded.classes, loaded.unread), (1, 0));
    let mut engine = second.engine();
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    let taken = engine.sizes().take_write().unwrap();
    let rows = &taken.write.rows;
    assert!(rows.contains(&(row_name(CLASS, &key), None)), "{rows:?}");
    let named: Vec<&String> = rows.iter().map(|(name, _)| name).collect();
    assert!(
        named.iter().all(|name| !name.starts_with(RUN_CURVES)),
        "{named:?}"
    );
    drop(first);
}
