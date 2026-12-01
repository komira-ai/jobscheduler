//! What the engine does with a host's reading under `--placement-curves on`: a reading above
//! the started jobs' charges is charged in full at slot 0 and fades into the jobs' predictions
//! over the slots ahead, one below their charges lowers them near now and fades back, and a
//! job booked flat is charged by how many runs of its class lasted to each slot ahead. The
//! rigs are those of the parent module: hosts of 88 cores (96 800 m under the default slack).

use std::collections::BTreeMap;

use js_jobs::{JobId, Needs};
use js_sched::RefusalKind;
use js_sizing::CURVE_SLOTS;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::{HostTable, faded};
use super::{
    LIMIT, MIB, NOW_MS, bursts, engine_in, leased, live, mode, reading, refusal, teach_bursts, walk,
};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    burst_at, busy_until, queued_of, run_booking, teach, without_series,
};

const GIB: u64 = 1 << 30;

/// The unread bound of a host of the tests: a quarter of its 88 cores.
const UNREAD_BOUND: u64 = 22_000;

/// A host `a` of three jobs of `early`, 30 s old (past its burst), that book 20 000 m each and are
/// charged 250 m each (750 m) at every slot, under a reading of `used` busy millicores over its
/// last window (and one before it that saw none); `early` and `late` taught.
fn past_burst(used: u64, tables: &Tables) -> Engine {
    past_burst_beside(used, None, tables)
}

/// [`past_burst`], with a lease of `beyond` millicores that no live job accounts for held before
/// the readings, so they cover it, when `beyond` is given.
fn past_burst_beside(used: u64, beyond: Option<u64>, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, tables);
    let early = queued_of(tables, "model", "early");
    for at in 0..3 {
        let job = (&format!("old-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&early), Some(30_000)));
    }
    if let Some(beyond) = beyond {
        leased(&mut engine, "a", ("lease", beyond));
    }
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, used)), at(NOW_MS));
    engine
}

/// Asserts the fade: a reading of 30 000 m over three jobs charged 750 m (and booked 60 000 m
/// flat, so the scheduler books nothing beyond them) is 29 250 m above their charges, charged
/// in full at slot 0 and faded after it to `ceil(29 250 * f / 1000)` with `f` of the table of
/// the design (760 at slot 1, 480 at slot 3, 150 at slot 10, 20 at slot 30, 0 from slot 31):
/// the host's load is 30 000 m at slot 0, 14 790 m at slot 3, 5 138 m at 10, 1 335 m at 30 and
/// its 750 m from slot 31 on; so a job that names 66 800 m fits slot 0 (96 800 m, the limit)
/// and one of 66 801 m is refused as `cpu-curve` with 30 000 m counted, as the reading says the
/// host uses 30 000 m now. The fade itself and `faded` (rounded up, 0 from slot 31, saturating
/// at the top) are asserted on their own too. Catches a reading dropped, one kept at every slot,
/// one faded at slot 0, and a fade rounded down.
#[test]
fn a_reading_above_the_started_jobs_is_charged_in_full_now_and_fades_over_the_next_minute() {
    let tables = Tables::new();
    let mut engine = past_burst(30_000, &tables);
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!((table.booked, table.above, table.below), (0, 29_250, 0));
    assert_eq!((table.seen[0], table.charges[0]), (750, 750));
    let slots = [0usize, 3, 10, 30, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(loads, [30_000, 14_790, 5_138, 1_335, 750, 750]);

    for (cpu, fits) in [(66_800, true), (66_801, false)] {
        let tables = Tables::new();
        let mut engine = past_burst(30_000, &tables);
        let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), 30_000, cpu, LIMIT));
        assert_eq!(refused, counted, "{cpu} m");
    }

    assert_eq!(faded(1, 0), 1);
    assert_eq!(faded(1, 30), 1, "rounded up");
    assert_eq!(faded(1, 31), 0);
    assert_eq!(faded(10, 10), 2);
    assert_eq!(faded(u64::MAX, 0), u64::MAX);
    assert_eq!(faded(u64::MAX, 64), 0);
}

/// Asserts that a reading fades out, so a burst late in the horizon fits under it: the same three
/// jobs under a reading of 80 000 m have nothing booked beyond them (the scheduler books their
/// 60 000 m and no more) and 79 250 m above their charges; the load is 80 000 m at slot 0, 60 980
/// m at slot 1, 38 790 m at slot 3, 12 638 m at slot 10, 2335 m at slot 30 and the jobs' 750 m
/// from slot 31 on. A job of `late` (a burst of 22 000 m at the 30th slot) is placed, with no
/// `cpu-curve` refusal, as 24 335 m at its burst fit; a reading carried to every slot, the code
/// before, put 80 000 m at every slot and refused it there (102 000 m of 96 800). A job that names
/// 16 800 m is placed at slot 0 (96 800 m) and one of 16 801 m refused with 80 000 m counted.
/// Catches a reading carried to every slot, one that does not fade, and one faded at slot 0.
#[test]
fn a_reading_fades_out_so_a_burst_late_in_the_horizon_fits() {
    let tables = Tables::new();
    let mut engine = past_burst(80_000, &tables);
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!((table.booked, table.above, table.below), (0, 79_250, 0));
    let slots = [0usize, 1, 3, 10, 30, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(loads, [80_000, 60_980, 38_790, 12_638, 2_335, 750, 750]);
    let late = queued_of(&tables, "new-late", "late");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&late), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(late.id, host("a"))]));
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);

    for (cpu, fits) in [(16_800, true), (16_801, false)] {
        let tables = Tables::new();
        let mut engine = past_burst(80_000, &tables);
        let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), 80_000, cpu, LIMIT));
        assert_eq!(refused, counted, "{cpu} m");
    }
}

/// Asserts that a reading fades to what the scheduler books beyond the jobs, not to nothing, and
/// no further: the same three jobs and a lease of 20 000 m that no live job accounts for (held
/// before the readings, which cover it, so the unread bound does not refuse the jobs), under a
/// reading of 80 000 m, have 20 000 m booked beyond the jobs and 79 250 m above their charges;
/// the load is 80 000 m at slot 0, 60 980 m at slot 1, 38 790 m at slot 3 and 20 750 m (750 m of
/// jobs and the 20 000 m booked) from slot 10 on (from slot 7, where the fade of 79 250 m is 19 416
/// m, below what is booked; it is 11 888 m at slot 10). A job of `late` is placed (20 750 m and
/// its burst fit), as the 20 000 m are
/// the larger of the two and not added to the reading's; a job that names 16 800 m is placed at
/// slot 0 and one of 16 801 m refused with 80 000 m counted. Catches a reading faded below what
/// the scheduler books, and one added to it instead of the larger of the two.
#[test]
fn a_reading_fades_to_what_the_scheduler_books_beyond_the_jobs_and_no_further() {
    let beside = |tables: &Tables| past_burst_beside(80_000, Some(20_000), tables);
    let tables = Tables::new();
    let mut engine = beside(&tables);
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!(
        (table.booked, table.above, table.below),
        (20_000, 79_250, 0)
    );
    let slots = [0usize, 1, 3, 10, 30, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(
        loads,
        [80_000, 60_980, 38_790, 20_750, 20_750, 20_750, 20_750]
    );
    let late = queued_of(&tables, "new-late", "late");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&late), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(late.id, host("a"))]));
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);

    for (cpu, fits) in [(16_800, true), (16_801, false)] {
        let tables = Tables::new();
        let mut engine = beside(&tables);
        let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), 80_000, cpu, LIMIT));
        assert_eq!(refused, counted, "{cpu} m");
    }
}

/// Asserts that a reading below the started jobs' charges never lowers the jobs that book flat: a
/// host with 60 250 m of started jobs (60 000 m of no class, booked flat, a minute old, and a job
/// of `early`, a class that books its curve, a second old and charged 250 m now) under a reading
/// of 2000 m has nothing below their charges, booked or above: the reading holds the 60 000 m of
/// jobs that ran its whole window and none of the job of `early`, which started inside it, so no
/// charge it covers books a curve and nothing can be lowered; its load is its charges, 60 250 m
/// at slots 0 and 3, 82 000 m at slot 10 (the burst of the job of `early`) and 60 250 m from slot 31 on. Two jobs
/// of `early` are then walked: the first is refused as `cpu-curve` at the 10th slot with 82 000 m
/// counted (its burst of 22 000 m does not fit the 96 800 m) and the second waits behind it. The
/// rule before lowered the flat jobs by the reading, 58 250 m below their charges, a load of
/// 2000 m at slot 0 and 73 262 m at slot 10, and placed the first job of `early` on a host whose
/// flat jobs were about to use what they book. Catches a reading that lowers a job booked flat.
#[test]
fn a_reading_below_the_started_jobs_never_lowers_those_that_book_flat() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 2_000)), at(NOW_MS));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!((table.booked, table.above, table.below), (0, 0, 0));
    assert_eq!((table.seen[0], table.covered[0]), (60_000, 0));
    let slots = [0usize, 3, 10, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(loads, [60_250, 60_250, 82_000, 60_250, 60_250]);

    let queued = [
        queued_of(&tables, "new-a", "early"),
        queued_of(&tables, "new-b", "early"),
    ];
    let (placed, waiting) = walk(&mut engine, &queued, (&["a"], NOW_MS));
    assert_eq!((placed.len(), waiting.len()), (0, 2));
    let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(figures, Some(("new-a".to_owned(), 82_000, 22_000, LIMIT)));
}

/// Teaches `engine` `early` and `late`, `brief`, a class whose 24 runs used 20 000 m and all ended
/// by 40 s, and `bare`, a class whose 5 runs recorded no CPU series (its profile has kept no CPU
/// run, so it has no curve and books flat).
fn teach_brief(engine: &mut Engine, tables: &Tables) {
    teach_bursts(engine, tables);
    teach(
        engine.sizes(),
        tables,
        ("brief", 24),
        &busy_until(40, 320, 40),
    );
    for at in 0..5 {
        let run = without_series(tables, &format!("bare-none-{at}"), "bare");
        assert!(engine.sizes().observe(&run, run_booking()));
    }
}

/// A host `a` of four jobs of `class`, `age_ms` old (not started when `None`) and booking 20 000 m
/// each; the classes of [`teach_brief`] taught.
fn flat_and_ended(age_ms: Option<u64>, class: &str, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_brief(&mut engine, tables);
    let brief = queued_of(tables, "model", class);
    for at in 0..4 {
        let job = (&format!("old-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&brief), age_ms));
    }
    engine
}

/// Asserts that a running job is charged less ahead as the runs of its class end: four jobs of
/// `brief` (24 runs at 20 000 m, all ended by 40 s) booking 20 000 m each and 30 s old are charged
/// 20 000 m each for the 5 slots their class's
/// runs reached (80 000 m) and 0 from the 6th slot on and in the slot from 128 s on; a job of
/// `early` (a burst of 22 000 m at the 10th slot) is placed beside them (22 000 m at the burst),
/// where a flat charge of 80 000 m at every slot refused it (102 000 m of 96 800); a job that
/// names 16 800 m is placed at slot 0 and one of 16 801 m is refused with 80 000 m counted, as
/// the charge now is not lowered. Catches a job charged at every slot of a class that has ended,
/// and a survival weight that lowers slot 0.
#[test]
fn a_running_job_is_charged_less_ahead_as_the_runs_of_its_class_end() {
    let tables = Tables::new();
    let mut engine = flat_and_ended(Some(30_000), "brief", &tables);
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    let mut expected = vec![80_000; 5];
    expected.resize(js_sizing::CURVE_SLOTS, 0);
    assert_eq!(table.charges, expected);
    assert_eq!(
        table.seen,
        vec![0; js_sizing::CURVE_SLOTS],
        "no reading covers them"
    );

    let early = queued_of(&tables, "new-early", "early");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(early.id, host("a"))]));
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);

    for (cpu, fits) in [(16_800, true), (16_801, false)] {
        let tables = Tables::new();
        let mut engine = flat_and_ended(Some(30_000), "brief", &tables);
        let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), 80_000, cpu, LIMIT));
        assert_eq!(refused, counted, "{cpu} m");
    }
}

/// Asserts what a live job whose start is or is not read is charged. Four jobs of `brief`
/// (20 000 m each) 30 s old are charged 80 000 m for the 5 slots their class's runs reached and 0
/// after; the same four with no start read are charged their curve from age 0, 80 000 m for the
/// 20 slots of their class's runs and 0 after (with no reading, none of it netted from one). Four
/// jobs of `bare`, whose profile has kept no CPU run and so books flat, are charged 80 000 m at every one
/// of the 65 slots, started or not. A job of `late` (a burst of 22 000 m at the 30th slot) is
/// placed beside the jobs of `brief`, and refused as `cpu-curve` at the 30th slot beside those of
/// `bare`, with 80 000 m counted and 22 000 m new (102 000 m of 96 800). Catches an unstarted job
/// of a curve class charged flat, and a flat job charged by a survival its class has no runs for.
#[test]
fn a_live_job_is_charged_by_its_curve_from_its_age_and_a_flat_job_at_every_slot() {
    let curve = |slots: usize| {
        let mut charges = vec![80_000; slots];
        charges.resize(js_sizing::CURVE_SLOTS, 0);
        charges
    };
    let all = vec![80_000; js_sizing::CURVE_SLOTS];
    let none = vec![0; js_sizing::CURVE_SLOTS];
    let cases = [
        ("brief", Some(30_000), curve(5), true),
        ("brief", None, curve(20), true),
        ("bare", Some(30_000), all.clone(), false),
        ("bare", None, all, false),
    ];
    for (class, age, charges, placed) in cases {
        let tables = Tables::new();
        let mut engine = flat_and_ended(age, class, &tables);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        assert_eq!(table.charges, charges, "{class} {age:?}");
        assert_eq!(table.seen, none, "{class} {age:?}: no reading covers them");

        let late = queued_of(&tables, "new-late", "late");
        let (done, _) = walk(&mut engine, std::slice::from_ref(&late), (&["a"], NOW_MS));
        let expected = placed.then(|| (late.id.clone(), host("a")));
        assert_eq!(done, expected.into_iter().collect(), "{class} {age:?}");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!placed).then(|| ("new-late".to_owned(), 80_000, 22_000, LIMIT));
        assert_eq!(refused, counted, "{class} {age:?}");
    }
}

/// A host `a` of 40 jobs of no class booking `flat` millicores each, started a minute ago, that
/// has never sent a reading: the scheduler charges each lease at least 1000 m there.
fn never_read(flat: u64) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    for at in 0..40 {
        let job = (&format!("held-{at}")[..], flat);
        live(&mut engine, "a", job, (None, Some(60_000)));
    }
    engine
}

/// Asserts that a host with no usable reading keeps the scheduler's own charge as the floor of
/// what it books beyond its jobs: 40 jobs booking 500 m each (20 000 m, charged 500 m each at
/// every slot) on a host that never sent a reading are charged by the scheduler 1000 m each
/// (40 000 m), so 20 000 m are booked beyond the jobs and the load is 40 000 m at every slot (not
/// the 20 000 m of the leases' own flat numbers); with jobs booking 1000 m each the floor changes
/// nothing (40 000 m of jobs, none beyond them, the same 40 000 m). In both a job that names
/// 56 800 m fills the host to its 96 800 m and is placed, and one of 56 801 m is refused as
/// `cpu-curve` at slot 0 with 40 000 m counted. Catches a host with no reading booked by the
/// leases' flat numbers where the scheduler charges more, which admits a job the scheduler's own
/// charge would not.
#[test]
fn a_host_with_no_usable_reading_books_what_the_scheduler_charges_beyond_its_jobs() {
    for (flat, booked) in [(500, 20_000), (1_000, 0)] {
        let mut engine = never_read(flat);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        let split = (table.booked, table.above, table.below);
        assert_eq!(split, (booked, 0, 0), "{flat} m");
        assert_eq!(table.charges[0], 40 * flat, "{flat} m");
        assert_eq!(
            (table.load(0), table.load(64)),
            (40_000, 40_000),
            "{flat} m"
        );

        for (cpu, fits) in [(56_800, true), (56_801, false)] {
            let tables = Tables::new();
            let mut engine = never_read(flat);
            let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
            let job = tables.submit_with("named", needs, 600);
            let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
            assert_eq!(placed.contains_key(&job.id), fits, "{flat} m, {cpu} m");
            let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
            let counted = (!fits).then(|| ("named".to_owned(), 40_000, cpu, LIMIT));
            assert_eq!(refused, counted, "{flat} m, {cpu} m");
        }
    }
}

/// A host `a` of ten jobs of `bare` booking 4000 m each, started 4 s ago, placed after its
/// readings 1 and 2 (windows of 5000 m busy) and before the rest of the `readings` readings, one
/// every 5 s, the last at [`NOW_MS`]: the leases a reading covers are those that ran its whole
/// window, so the jobs are covered by the 4th reading and by no earlier one.
fn started_inside_the_window(readings: u64, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_brief(&mut engine, tables);
    let heard = |engine: &mut Engine, seq: u64| {
        let at_ms = NOW_MS - 5_000 * (readings - seq);
        engine.heard(
            &host("a"),
            Some(&reading(seq, (seq - 1) * 5_000)),
            at(at_ms),
        );
    };
    heard(&mut engine, 1);
    heard(&mut engine, 2);
    let brief = queued_of(tables, "model", "bare");
    for at in 0..10 {
        let job = (&format!("new-{at}")[..], 4_000);
        live(&mut engine, "a", job, (Some(&brief), Some(4_000)));
    }
    for seq in 3..=readings {
        heard(&mut engine, seq);
    }
    engine
}

/// What the curve rule says of a job that names `cpu` on `table`: the figures of its first slot
/// over the cap (counted, new, limit), or `None` when it fits at every slot.
fn curve_verdict(table: &HostTable, cpu: u64) -> Option<(u64, u64, u64)> {
    let booking = table.held(&[cpu; CURVE_SLOTS]);
    let over = table.first_over(&booking);
    over.map(|refusal| (refusal.counted, refusal.new, refusal.limit))
}

/// The latest refusals of `kind`, `cpu-curve` and `unread-cpu`, the last walk booked for host `a`.
fn curve_and_unread(engine: &mut Engine) -> [Option<(String, u64, u64, u64)>; 2] {
    let refused = engine.take_refused();
    [RefusalKind::CpuCurve, RefusalKind::UnreadCpu].map(|kind| {
        let latest = refused.latest(&host("a"), kind);
        latest.map(|(job, f)| (job.to_string(), f.counted, f.new, f.limit))
    })
}

/// Asserts that jobs that book flat are charged in full whether or not a reading covers them, and
/// that a host whose jobs no reading covers yet takes no more than the unread bound. Ten jobs of
/// `bare` (a class whose profile has kept no CPU run, so it books flat; 4000 m each, 4 s old, so
/// 40 000 m at every slot) under readings of 5000 m: placed after the newest reading (2
/// readings), after the window the newest reading closes (3), or with their leases covered by the
/// 4th reading but started a second after its window opened, no reading holds their use, so none
/// of it is netted from the reading: the 5000 m it shows is above the charges it covers, nothing
/// is below them, the load is 45 000 m at slot 0, 43 800 m at slot 1 and 40 500 m at slots 15 to
/// 18 (40 000 m and the 5000 m faded), and by the curve rule a job that names 60 000 m does not fit
/// at slot 0 with 45 000 m counted, one of 51 800 m fills the host to its 96 800 m and one of
/// 51 801 m does not. While no reading covers their leases (2 and 3 readings) the host holds
/// 40 000 m of unread work, above the bound of 22 000 m, so the walk places none of the three and
/// refuses each as `unread-cpu` with 40 000 m counted; once the 4th reading covers them it places
/// the one of 51 800 m and refuses the others as `cpu-curve`. An older rule lowered them once
/// covered: 35 000 m below their charges, a load of 5000 m at slot 0, and a job of 60 000 m placed;
/// the rule before this one netted them from the reading as soon as they started, so the 5000 m it
/// showed vanished behind their 40 000 m and a job of 56 800 m was placed. Catches a reading that
/// lowers a job booked flat, a reading netted against jobs it does not hold, and a host that takes
/// work beyond the bound while no reading covers its jobs.
#[test]
fn jobs_that_book_flat_are_charged_in_full_whether_or_not_a_reading_covers_them() {
    let (fit, counted, unread_counted) = (51_800, 45_000, 40_000);
    for readings in [2, 3, 4] {
        let tables = Tables::new();
        let mut engine = started_inside_the_window(readings, &tables);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        let split = (table.booked, table.above, table.below);
        assert_eq!(split, (0, 5_000, 0), "{readings} readings");
        assert_eq!(table.charges[17], 40_000, "{readings} readings");
        assert_eq!(table.charges[18], 40_000, "{readings} readings");
        let slots = [0usize, 1, 15, 17, 18];
        let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
        let expected = [45_000, 43_800, 40_500, 40_500, 40_500];
        assert_eq!(loads, expected, "{readings} readings");

        let unread = readings < 4;
        for cpu in [60_000, fit, fit + 1] {
            let fits = cpu <= fit;
            let over = (!fits).then_some((counted, cpu, LIMIT));
            assert_eq!(curve_verdict(&table, cpu), over, "{readings}: {cpu} m");
            let tables = Tables::new();
            let mut engine = started_inside_the_window(readings, &tables);
            let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
            let job = tables.submit_with("named", needs, 600);
            let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
            let named =
                |figures: (u64, u64, u64)| ("named".to_owned(), figures.0, figures.1, figures.2);
            assert_eq!(
                placed.contains_key(&job.id),
                fits & !unread,
                "{readings}: {cpu} m"
            );
            let expected = [
                over.filter(|_| !unread).map(named),
                unread.then(|| named((unread_counted, cpu, UNREAD_BOUND))),
            ];
            assert_eq!(
                curve_and_unread(&mut engine),
                expected,
                "{readings}: {cpu} m"
            );
        }
    }
}

/// A host `a` of ten jobs of `spike`, 20.5 s old, each leasing 1000 m, placed after the readings 1
/// and 2 (windows of 5000 m busy) and before the rest of the `readings` readings, one every 5 s,
/// the last at [`NOW_MS`], as [`started_inside_the_window`] places them. `spike` is a class taught
/// 24 runs that burst to 4000 m in their 20th second (the 10th and 11th slots) and idle at a
/// quarter core otherwise: a job in its 10th slot is charged 4000 m at slots 0 and 1 and 250 m
/// after, so its charge now is four times what its lease books.
fn spiking_inside_the_window(readings: u64, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach(
        engine.sizes(),
        tables,
        ("spike", 24),
        &burst_at(20, 64, 140),
    );
    let heard = |engine: &mut Engine, seq: u64| {
        let at_ms = NOW_MS - 5_000 * (readings - seq);
        engine.heard(
            &host("a"),
            Some(&reading(seq, (seq - 1) * 5_000)),
            at(at_ms),
        );
    };
    heard(&mut engine, 1);
    heard(&mut engine, 2);
    let spike = queued_of(tables, "model", "spike");
    for at in 0..10 {
        let job = (&format!("new-{at}")[..], 1_000);
        live(&mut engine, "a", job, (Some(&spike), Some(20_500)));
    }
    for seq in 3..=readings {
        heard(&mut engine, seq);
    }
    engine
}

/// Asserts that jobs that started inside the newest reading window are charged their own charges
/// in full, not their leases' flat numbers, until a window they ran whole completes. Ten jobs of
/// `spike` (each leasing 1000 m and charged 4000 m at slots 0 and 1 and 250 m from slot 2 on:
/// 40 000 m, 40 000 m and 2500 m ahead) under readings of 5000 m: placed after the newest reading
/// (3 readings, the third closing a window they were not in), no reading covers them, so none of
/// their charges is netted from it: its 5000 m are above the charges it covers, nothing is below
/// them, and the load is 45 000 m at slot 0, 43 800 m at slot 1, 5450 m at slot 2 (their 2500 m
/// and 5000 m faded to 590 thousandths) and 2500 m at slot 31; by the curve rule a job that names
/// 60 000 m does not fit at slot 0 with 45 000 m counted, and one of 51 800 m (which fills the
/// host to its 96 800 m) fits, but the walk places neither: the ten leases' 10 000 m are unread,
/// and with either job above the bound of 22 000 m, so each is refused as `unread-cpu` with
/// 10 000 m counted. Netting their leases' 10 000 m from their charges, as an older rule did,
/// left 30 000 m of them lowerable, 25 000 m below the reading, a load of 15 000 m at slot 0 and
/// 21 000 m at slot 1, and placed the job of 60 000 m; netting their charges from the reading as
/// started jobs, as the rule before this one did, hid the reading's 5000 m behind them.
/// Once the 4th reading has closed a window they ran whole, 35 000 m are below their charges: the
/// load is 5000 m at slot 0, 13 400 m at slot 1 (40 000 m less 35 000 m faded to 760 thousandths,
/// 26 600 m) and 0 m at slot 2 (the 20 650 m of the shortfall faded there is more than their
/// 2500 m), 2500 m at slot 31, and the job of 60 000 m is placed (83 400 m is the largest that
/// fits, at slot 1; one of 83 401 m is refused there with 13 400 m counted). Catches a reading
/// netted from jobs it has not seen by their leases' flat numbers where their charges are higher,
/// which admits on the strength of CPU that is not used yet.
#[test]
fn jobs_charged_above_their_leases_that_started_inside_the_newest_window_are_charged_in_full() {
    let cases = [
        (
            3,
            (5_000, 0),
            [45_000, 43_800, 5_450, 2_500],
            (51_800, 45_000),
        ),
        (4, (0, 35_000), [5_000, 13_400, 0, 2_500], (83_400, 13_400)),
    ];
    for (readings, (above, below), loads, (fit, counted)) in cases {
        let tables = Tables::new();
        let mut engine = spiking_inside_the_window(readings, &tables);
        walk(&mut engine, &[], (&["a"], NOW_MS));
        let table = engine.book.tables[&host("a")].clone();
        let split = (table.booked, table.above, table.below);
        assert_eq!(split, (0, above, below), "{readings} readings");
        assert_eq!(table.charges[0], 40_000, "{readings} readings");
        assert_eq!(table.charges[1], 40_000, "{readings} readings");
        assert_eq!(table.charges[2], 2_500, "{readings} readings");
        let slots = [0usize, 1, 2, 31];
        let found: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
        assert_eq!(found, loads, "{readings} readings");

        // While no reading covers the ten jobs the host holds their 10 000 m of leases unread.
        let unread = readings < 4;
        for cpu in [60_000, fit, fit + 1] {
            let fits = cpu <= fit;
            let over = (!fits).then_some((counted, cpu, LIMIT));
            assert_eq!(curve_verdict(&table, cpu), over, "{readings}: {cpu} m");
            let tables = Tables::new();
            let mut engine = spiking_inside_the_window(readings, &tables);
            let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
            let job = tables.submit_with("named", needs, 600);
            let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
            let named =
                |figures: (u64, u64, u64)| ("named".to_owned(), figures.0, figures.1, figures.2);
            assert_eq!(
                placed.contains_key(&job.id),
                fits & !unread,
                "{readings}: {cpu} m"
            );
            let expected = [
                over.filter(|_| !unread).map(named),
                unread.then(|| named((10_000, cpu, UNREAD_BOUND))),
            ];
            assert_eq!(
                curve_and_unread(&mut engine),
                expected,
                "{readings}: {cpu} m"
            );
        }
    }
}

/// The same walk in each mode: the host named by `engine`'s `curves` places the jobs of a queue
/// over three hosts (running jobs, readings above and below their bookings, a class of 10 runs that
/// has not passed its checks, a cold class, jobs that name their CPU), and the jobs that wait.
fn farm(curves: Curves) -> (BTreeMap<JobId, HostId>, Vec<(JobId, bool)>) {
    let tables = Tables::new();
    let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a", "b", "c"]);
    teach(
        engine.sizes(),
        &tables,
        ("young", 10),
        &burst_at(20, 352, 140),
    );
    for (on, name, flat) in [
        ("a", "a-0", 20_000),
        ("a", "a-1", 20_000),
        ("b", "b-0", 10_000),
        ("c", "c-0", 40_000),
        ("c", "c-1", 40_000),
    ] {
        live(&mut engine, on, (name, flat), (None, Some(60_000)));
    }
    for (on, seq, used) in [("a", 1, 0), ("a", 2, 50_000), ("c", 1, 0), ("c", 2, 85_000)] {
        let at_ms = NOW_MS - 5_000 * (2 - (seq - 1));
        engine.heard(&host(on), Some(&reading(seq, used)), at(at_ms));
    }
    let named = |id: &str, cpu: u64| {
        let needs = js_jobs::Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        tables.submit_with(id, needs, 600)
    };
    let queued = [
        named("n0", 30_000),
        named("n1", 40_000),
        queued_of(&tables, "n2", "young"),
        queued_of(&tables, "n3", "cold"),
        named("n4", 50_000),
        named("n5", 5_000),
        named("n6", 60_000),
    ];
    walk(&mut engine, &queued, (&["a", "b", "c"], NOW_MS))
}

/// Asserts what `on` does with the same queue when no class has passed its checks, against
/// `shadow` and `off`: seven jobs over three hosts of 88 cores (`a` holding 40 000 m of jobs under
/// a reading of 50 000 m, `b` 10 000 m with no reading, `c` 80 000 m under a reading of 85 000 m)
/// are placed alike, job for job, by `shadow` and `off`, the scheduler's pack limit choosing the
/// host. Under `on` every host is a curve host and each job goes to the one where its fullest
/// slot with it added is the lowest (a flat job is charged its flat number at every slot, and a
/// reading above the jobs' charges adds its excess at slot 0, 10 000 m on `a` and 5000 m on
/// `c`): `n0` (30 000 m) to `b` (40 000 m, against 80 000 m on `a`; `c` is full at 115 000 m),
/// `n1` (40 000 m) to `b` again (80 000 m, against 90 000 m on `a`), `n2` and `n3` (1000 m each)
/// to `a` (51 000 m, then 52 000 m, against 81 000 m on `b` and 86 000 m on `c`); `n4` (50 000
/// m) fits no host (102 000 m on `a`, 130 000 m on `b`, 135 000 m on `c`), so it waits and holds
/// `a`, the host where it fits first (once the burst of `n2` has passed), from every job behind it
/// whose end the walk cannot tell; `n5` (5000 m) behind it takes `b` (85 000 m), and `n6`
/// (60 000 m) fits no host it is offered and waits. Under `shadow` and `off` no start can be told,
/// so `n4` holds every host and the jobs behind it are placed as before backfill. Catches a curve
/// rule that moves a job of `shadow` or `off`, an `on` that leaves the choice among the curve
/// hosts to the pack limit, a reading left out of the fullest slot, a table that does not follow
/// the walk's own placements, and a waiting job that holds every curve host from the jobs behind
/// it.
#[test]
fn shadow_places_as_off_does_and_on_places_each_job_where_its_fullest_slot_is_lowest() {
    let off = farm(Curves::Off);
    assert_eq!(off.0.len() + off.1.len(), 7);
    assert!(
        !off.0.is_empty() & !off.1.is_empty(),
        "some placed, some wait: {off:?}"
    );
    assert_eq!(farm(Curves::Shadow), off);

    let (placed, waiting) = farm(Curves::On);
    let job = |name: &str| JobId::parse(name).unwrap();
    let expected = [
        ("n0", "b"),
        ("n1", "b"),
        ("n2", "a"),
        ("n3", "a"),
        ("n5", "b"),
    ];
    let expected = expected.map(|(name, on)| (job(name), host(on)));
    assert_eq!(placed, BTreeMap::from(expected));
    let waits = ["n4", "n6"].map(|name| (job(name), true));
    assert_eq!(waiting, waits.to_vec());
}

/// A reading numbered `seq` of a host whose working set is `working_set` bytes and whose CPU was
/// idle since its agent started.
fn holding(seq: u64, working_set: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: working_set,
        ..NodeLoad::default()
    }
}

/// Hosts `a` and `b` under `curves`, `early` and `late` taught, `fuller` holding a job of no class
/// that books 18 000 m (18 000 m at every slot) and `lighter` one that books 2000 m.
fn unevenly_held(curves: Curves, (fuller, lighter): (&str, &str), tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a", "b"]);
    teach_bursts(&mut engine, tables);
    live(&mut engine, fuller, ("fuller-fill", 18_000), (None, None));
    live(&mut engine, lighter, ("lighter-fill", 2_000), (None, None));
    engine
}

/// Asserts that a job its curve fits on two curve hosts is offered first the one where its fullest
/// slot is the lowest, though the pack limit would have packed the fuller one: of hosts `a` and
/// `b`, one holding 18 000 m and the other 2000 m of a job with no class, a job of `early` (a burst
/// of 22 000 m at the 10th and 11th slots, a quarter core elsewhere) fits both; its fullest slot
/// is 40 000 m on the fuller and 24 000 m on the lighter, so it goes to the lighter whichever of
/// the two is first in the walk, and the hosts' peaks after it are 18 000 m and 24 000 m. In
/// `shadow` and `off` the pack limit (both hosts within half their cores) takes the fuller host by
/// the flat numbers (19 000 m against 3000 m) and places the job there. Catches a walk that offers
/// every curve host the job fits and leaves the choice to the pack limit, which packs the host
/// where the burst lands on the 18 000 m, and a choice made by the walk's order.
#[test]
fn a_job_goes_to_the_curve_host_where_its_fullest_slot_is_lowest_though_the_pack_limit_packs_the_fuller()
 {
    for (fuller, lighter) in [("a", "b"), ("b", "a")] {
        let tables = Tables::new();
        let mut engine = unevenly_held(Curves::On, (fuller, lighter), &tables);
        let early = queued_of(&tables, "new-early", "early");
        let queued = std::slice::from_ref(&early);
        let (placed, waiting) = walk(&mut engine, queued, (&["a", "b"], NOW_MS));
        let expected = BTreeMap::from([(early.id.clone(), host(lighter))]);
        assert_eq!(placed, expected, "{fuller} fuller");
        assert_eq!(waiting, Vec::new(), "{fuller} fuller");
        let peaks = engine.curve_view().unwrap().host_peaks;
        let at_peak = BTreeMap::from([(host(fuller), 18_000), (host(lighter), 24_000)]);
        assert_eq!(peaks, at_peak, "{fuller} fuller");

        for curves in [Curves::Off, Curves::Shadow] {
            let tables = Tables::new();
            let mut flat = unevenly_held(curves, (fuller, lighter), &tables);
            let early = queued_of(&tables, "new-early", "early");
            let queued = std::slice::from_ref(&early);
            let (placed, _) = walk(&mut flat, queued, (&["a", "b"], NOW_MS));
            let expected = BTreeMap::from([(early.id.clone(), host(fuller))]);
            assert_eq!(placed, expected, "{curves:?}, {fuller} fuller");
        }
    }
}

/// Asserts that a reading above a host's jobs counts in the fullest slot the walk ranks the curve
/// hosts by. Two hosts each hold a job with no class that books 18 000 m and started a minute
/// ago: a job of `early` has a fullest slot of 40 000 m on both (18 000 m and its burst of 22 000
/// m at the 10th slot), a tie that goes to `a`, the first in the walk's order, whose peak after it
/// is 40 000 m. When a reading of 30 000 m shows `a` 12 000 m above its job's charge, its fullest
/// slot is 41 800 m (18 000 m, the 12 000 m faded to 150 thousandths at the 10th slot, which is
/// 1800 m, and the burst) and the job goes to `b`, whose peak after it is 40 000 m while `a`'s
/// stays at its 18 000 m of charges (a reading is no booking). Catches a fullest slot that leaves
/// a reading out, which would put the job on `a` on the tie, and a reading added to a host's peak.
#[test]
fn a_reading_above_a_curve_hosts_jobs_counts_in_the_fullest_slot_the_hosts_are_ranked_by() {
    for (used, goes_to, peaks) in [
        (None, "a", (40_000, 18_000)),
        (Some(30_000), "b", (18_000, 40_000)),
    ] {
        let tables = Tables::new();
        let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a", "b"]);
        teach_bursts(&mut engine, &tables);
        for name in ["a", "b"] {
            let fill = (&format!("{name}-fill")[..], 18_000);
            live(&mut engine, name, fill, (None, Some(60_000)));
        }
        if let Some(used) = used {
            engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
            engine.heard(&host("a"), Some(&reading(2, used)), at(NOW_MS));
        }
        walk(&mut engine, &[], (&["a", "b"], NOW_MS));
        let above = engine.book.tables[&host("a")].above;
        assert_eq!(above, used.map_or(0, |used| used - 18_000), "{used:?}");
        let early = queued_of(&tables, "new-early", "early");
        let queued = std::slice::from_ref(&early);
        let (placed, waiting) = walk(&mut engine, queued, (&["a", "b"], NOW_MS));
        let expected = BTreeMap::from([(early.id.clone(), host(goes_to))]);
        assert_eq!(placed, expected, "{used:?}");
        assert_eq!(waiting, Vec::new(), "{used:?}");
        let at_peak = BTreeMap::from([(host("a"), peaks.0), (host("b"), peaks.1)]);
        assert_eq!(engine.curve_view().unwrap().host_peaks, at_peak, "{used:?}");
    }
}

/// Asserts that when the scheduler refuses the curve host a job is offered first for something
/// else than its CPU, the job goes to the next curve host it fits in the same walk: of `b`, the
/// lighter host (24 000 m at the job's fullest slot, against 40 000 m on `a`), whose readings show
/// 256 GiB of memory in use, the scheduler refuses the job of `early` as `predicted-memory` (once
/// counted, though the walk asked twice) and `a` takes it, the job not waiting and no host refusing
/// it as `cpu-curve`; with `b`'s memory free (a reading of 1 GiB) the job goes to `b`. `a` comes
/// first in the walk, so a choice by order would not tell. Catches a job left waiting while a
/// curve host it fits has room, which nothing would end since its curve fits, and a refusal
/// counted for each try.
#[test]
fn a_job_the_best_fitting_curve_host_refuses_for_memory_goes_to_the_next_curve_host_it_fits() {
    for (working_set, goes_to) in [(256 * GIB, "a"), (GIB, "b")] {
        let tables = Tables::new();
        let mut engine = unevenly_held(Curves::On, ("a", "b"), &tables);
        for seq in [1, 2] {
            let at_ms = NOW_MS - 5_000 * (3 - seq);
            engine.heard(&host("b"), Some(&holding(seq, working_set)), at(at_ms));
        }
        let early = queued_of(&tables, "new-early", "early");
        let queued = std::slice::from_ref(&early);
        let (placed, waiting) = walk(&mut engine, queued, (&["a", "b"], NOW_MS));
        let expected = BTreeMap::from([(early.id.clone(), host(goes_to))]);
        assert_eq!(placed, expected, "{working_set}");
        assert_eq!(waiting, Vec::new(), "{working_set}");
        let refused = engine.take_refused();
        let by_memory = refused.count(&host("b"), RefusalKind::PredictedMemory);
        assert_eq!(by_memory, u64::from(goes_to == "a"), "{working_set}");
        for on in ["a", "b"] {
            let by_curve = refused.count(&host(on), RefusalKind::CpuCurve);
            assert_eq!(by_curve, 0, "{working_set} on {on}");
        }
    }
}
