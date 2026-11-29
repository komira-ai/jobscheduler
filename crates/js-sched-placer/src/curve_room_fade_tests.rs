//! What the engine does with a host's reading under `--placement-curves on`: a reading above
//! the started jobs' charges is charged in full at slot 0 and fades into the jobs' predictions
//! over the slots ahead, one below their charges lowers them near now and fades back, and a
//! job booked flat is charged by how many runs of its class lasted to each slot ahead. The
//! rigs are those of the parent module: hosts of 88 cores (96 800 m under the default slack).

use std::collections::BTreeMap;

use js_jobs::Needs;
use js_sched::RefusalKind;
use js_types::Resources;

use super::super::faded;
use super::{
    LIMIT, MIB, NOW_MS, bursts, engine_in, leased, live, mode, reading, refusal, teach_bursts, walk,
};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{busy_until, queued_of, run_booking, teach, without_series};

/// A host `a` of three jobs of `early`, 30 s old (past its burst), that book 20 000 m each and are
/// charged 250 m each (750 m) at every slot, under a reading of `used` busy millicores over its
/// last window (and one before it that saw none); `early` and `late` taught.
fn past_burst(used: u64, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, tables);
    let early = queued_of(tables, "model", "early");
    for at in 0..3 {
        let job = (&format!("old-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&early), Some(30_000)));
    }
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, used)), at(NOW_MS));
    engine
}

/// Asserts the fade: a reading of 30 000 m over three jobs charged 750 m (and booked 60 000 m
/// flat, so the scheduler books nothing beyond them) is 29 250 m above their charges, charged
/// in full at slot 0 and faded after it to `ceil(29 250 * f / 1000)` with `f` of the table of
/// the design (760 at slot 1, 480 at slot 3, 200 at slot 10, 20 at slot 30, 0 from slot 31):
/// the host's load is 30 000 m at slot 0, 14 790 m at slot 3, 6 600 m at 10, 1 335 m at 30 and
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
    assert_eq!((table.started[0], table.charges[0]), (750, 750));
    let slots = [0usize, 3, 10, 30, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(loads, [30_000, 14_790, 6_600, 1_335, 750, 750]);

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
/// m at slot 1, 38 790 m at slot 3, 16 600 m at slot 10, 2335 m at slot 30 and the jobs' 750 m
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
    assert_eq!(loads, [80_000, 60_980, 38_790, 16_600, 2_335, 750, 750]);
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
/// no further: the same three jobs and a lease of 20 000 m that no live job accounts for, under a
/// reading of 80 000 m, have 20 000 m booked beyond the jobs and 79 250 m above their charges;
/// the load is 80 000 m at slot 0, 60 980 m at slot 1, 38 790 m at slot 3 and 20 750 m (750 m of
/// jobs and the 20 000 m booked) from slot 10 on, where the fade of 79 250 m (15 850 m) is below
/// what is booked. A job of `late` is placed (20 750 m and its burst fit), as the 20 000 m are
/// the larger of the two and not added to the reading's; a job that names 16 800 m is placed at
/// slot 0 and one of 16 801 m refused with 80 000 m counted. Catches a reading faded below what
/// the scheduler books, and one added to it instead of the larger of the two.
#[test]
fn a_reading_fades_to_what_the_scheduler_books_beyond_the_jobs_and_no_further() {
    let beside = |tables: &Tables| {
        let mut engine = past_burst(80_000, tables);
        leased(&mut engine, "a", ("lease", 20_000));
        engine
    };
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

/// Asserts that a reading below the started jobs' charges lowers them near now and fades back,
/// and never lowers a job placed and not started: a host with 60 250 m of started jobs (60 000 m
/// of no class and a job of `early` a second old) under a reading of 2000 m has 58 250 m below
/// their charges and nothing booked or above; its load is 2000 m at slot 0, 32 290 m at slot 3,
/// 70 350 m at slot 10 (the burst of 82 000 m less 11 650 m) and 60 250 m from slot 31 on. Two
/// jobs of `early` are then walked: the first is placed (70 350 m and its burst of 22 000 m fit
/// the 96 800 m), the second is refused as `cpu-curve` at the 10th slot with 92 350 m counted
/// (the first job's 22 000 m is not lowered by the reading, as it has not started), the table
/// holding 104 000 m of charges there of which 82 000 m are the started jobs'. The old rule, a
/// reading below the charges lowering nothing, counted 82 000 m and refused the first job.
/// Catches a reading that lowers nothing, one that lowers a job not started, one not faded back,
/// and one that lowers a slot past the started jobs' charges.
#[test]
fn a_reading_below_the_started_jobs_lowers_their_charges_near_now_and_fades_back() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 2_000)), at(NOW_MS));
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!((table.booked, table.above, table.below), (0, 0, 58_250));
    assert_eq!(table.started[0], 60_250);
    let slots = [0usize, 3, 10, 31, 64];
    let loads: Vec<u64> = slots.iter().map(|slot| table.load(*slot)).collect();
    assert_eq!(loads, [2_000, 32_290, 70_350, 60_250, 60_250]);

    let queued = [
        queued_of(&tables, "new-a", "early"),
        queued_of(&tables, "new-b", "early"),
    ];
    let (placed, waiting) = walk(&mut engine, &queued, (&["a"], NOW_MS));
    assert_eq!((placed.len(), waiting.len()), (1, 1));
    let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(
        figures.map(|f| (f.1, f.2, f.3)),
        Some((92_350, 22_000, LIMIT))
    );
    let table = engine.book.tables[&host("a")].clone();
    assert_eq!((table.charges[10], table.started[10]), (104_000, 82_000));
    assert_eq!(table.started[0], 60_250);
}

/// A host `a` of four jobs of `brief`, a class whose 24 runs all ended by 40 s (its last 16 runs
/// hold 11 usable series, so it books flat), 30 s old and booking 20 000 m each; `early` taught.
fn flat_and_ended(tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, tables);
    let ended = busy_until(20, 128, 40);
    teach(engine.sizes(), tables, ("brief", 24), &ended);
    for at in 0..5 {
        let run = without_series(tables, &format!("brief-none-{at}"), "brief");
        assert!(engine.sizes().observe(&run, run_booking()));
    }
    let brief = queued_of(tables, "model", "brief");
    for at in 0..4 {
        let job = (&format!("old-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&brief), Some(30_000)));
    }
    engine
}

/// Asserts that a running job booked flat is charged less ahead as the runs of its class end:
/// four jobs of `brief` (24 runs, all ended by 40 s; 11 usable series of 16, so it books flat)
/// booking 20 000 m each and 30 s old are charged 20 000 m each for the 5 slots their class's
/// runs reached (80 000 m) and 0 from the 6th slot on and in the slot from 128 s on; a job of
/// `early` (a burst of 22 000 m at the 10th slot) is placed beside them (22 000 m at the burst),
/// where a flat charge of 80 000 m at every slot refused it (102 000 m of 96 800); a job that
/// names 16 800 m is placed at slot 0 and one of 16 801 m is refused with 80 000 m counted, as
/// the charge now is not lowered. Catches a flat job charged at every slot of a class that has
/// ended, and a survival weight that lowers slot 0.
#[test]
fn a_job_booked_flat_is_charged_less_ahead_as_the_runs_of_its_class_end() {
    let tables = Tables::new();
    let mut engine = flat_and_ended(&tables);
    walk(&mut engine, &[], (&["a"], NOW_MS));
    let table = engine.book.tables[&host("a")].clone();
    let mut expected = vec![80_000; 5];
    expected.resize(js_sizing::CURVE_SLOTS, 0);
    assert_eq!(table.charges, expected);
    assert_eq!(table.started, expected);

    let early = queued_of(&tables, "new-early", "early");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(early.id, host("a"))]));
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);

    for (cpu, fits) in [(16_800, true), (16_801, false)] {
        let tables = Tables::new();
        let mut engine = flat_and_ended(&tables);
        let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
        let job = tables.submit_with("named", needs, 600);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
        let counted = (!fits).then(|| ("named".to_owned(), 80_000, cpu, LIMIT));
        assert_eq!(refused, counted, "{cpu} m");
    }
}
