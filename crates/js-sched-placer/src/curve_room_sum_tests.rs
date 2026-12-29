//! What a curve host's sum is built of and how the walk judges a job by it: each live job a term
//! at its own age, a term that ends where its class's runs end, what the scheduler holds beyond
//! the jobs, and the newest reading's correction, signed and faded out over 62 s. The rigs are
//! those of the parent module: hosts of 88 cores (88 000 m, the limit of a curve host).

use std::collections::BTreeMap;

use js_jobs::{JobId, JobRecord, Needs};
use js_sched::{LoadConfig, RefusalKind};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources};

use super::super::HostTable;
use super::{
    GIB, LIMIT, MIB, NOW_MS, engine_in, leased, live, mode, reading, refusal, teach_bursts, walk,
};
use crate::curves::CurveSettings;
use crate::engine::curve_room::CpuStart;
use crate::engine::jobs_walker::walker;
use crate::engine::rig::{Tables, at, host};
use crate::engine::{Engine, Settings};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{booking, burst_at, busy_until, queued_of, series_run, teach};

/// The table of host `on` as the walk at [`NOW_MS`] builds it, after the curves the history holds
/// are read afresh.
fn sum_of(engine: &mut Engine, on: &str) -> HostTable {
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    engine.book.curves.clear();
    engine.table_of(&host(on), at(NOW_MS))
}

/// Host `on` read over its newest window (5 s, closing at [`NOW_MS`]) as `used` busy millicores,
/// after a window with none.
fn read(engine: &mut Engine, on: &str, used: u64) {
    engine.heard(&host(on), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host(on), Some(&reading(2, used)), at(NOW_MS));
}

/// The totals of `table` at `offsets` (milliseconds from now).
fn totals(table: &HostTable, offsets: &[u64]) -> Vec<u64> {
    offsets.iter().map(|at| table.total_at(*at)).collect()
}

/// Teaches `engine` `runs` runs of `class` whose CPU series is `points` sixteenths of a core at
/// `seconds` seconds a point.
fn teach_at(
    engine: &mut Engine,
    tables: &Tables,
    (class, runs): (&str, usize),
    (points, seconds): (&[u16], u32),
) {
    for run in 0..runs {
        let id = format!("{class}-{run:02}");
        let job = series_run(tables, (&id, class), (points, seconds));
        assert!(engine.sizes().observe(&job, booking(2000, 4 * GIB)), "{id}");
    }
}

/// The figures of the latest `cpu-curve` refusal of `on`: the job, what it counted, what the job
/// added and the limit, with the offset and the correction the refusal names.
type Said = ((String, u64, u64, u64), (u64, i128));

/// What `on` refused last as `cpu-curve`, with the terms it names ([`Said`]).
fn said(engine: &mut Engine, on: &str) -> Option<Said> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host(on), RefusalKind::CpuCurve)?;
    let terms = figures.terms.as_ref()?;
    let counted = (job.to_string(), figures.counted, figures.new, figures.limit);
    Some((counted, (terms.offset_ms, terms.correction)))
}

/// A named job of `cpu` millicores, which has no class and so no curve.
fn named(tables: &Tables, id: &str, cpu: u64) -> JobRecord {
    let needs = Needs::Shape(Resources::new(cpu, MIB, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}

/// Asserts that running jobs are summed each at its own age: three jobs of `early` (a burst of 22
/// 000 m from its 20th to its 24th second, a quarter core elsewhere, over runs of 140 s) 1 s, 10 s
/// and 18 s old are at their quarter core now (750 m), and their bursts come 19 s, 10 s and 2 s
/// ahead and last 4 s each: the sum is 22 500 m from 2 s to 6 s, from 10 s to 14 s and from 19
/// s to 23 s and 750 m between; it peaks at 22 500 m first at 2000 ms. The terms end where the
/// class's runs end for each of them, 139 s, 130 s and 122 s ahead: 500 m from 122 s, 250 m from
/// 130 s and nothing from 139 s. Catches jobs charged at the same age, one age's curve for all of
/// them, and a term that goes on past the end of its class's runs.
#[test]
fn running_jobs_of_different_ages_are_summed_each_at_its_own_age() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, &tables);
    let early = queued_of(&tables, "model", "early");
    for (name, age) in [("young", 1_000), ("middle", 10_000), ("old", 18_000)] {
        live(&mut engine, "a", (name, 1_000), (Some(&early), Some(age)));
    }
    let table = sum_of(&mut engine, "a");
    let at_ms = [
        0, 1_999, 2_000, 5_999, 6_000, 9_999, 10_000, 13_999, 14_000, 18_999, 19_000, 22_999,
        23_000,
    ];
    let expected = [
        750, 750, 22_500, 22_500, 750, 750, 22_500, 22_500, 750, 750, 22_500, 22_500, 750,
    ];
    assert_eq!(totals(&table, &at_ms), expected);
    let peak = table.peak();
    assert_eq!((peak.total, peak.at_ms), (22_500, 2_000));
    let ends = [121_999, 122_000, 129_999, 130_000, 138_999, 139_000];
    assert_eq!(totals(&table, &ends), [750, 500, 500, 250, 250, 0]);
}

/// Asserts that a term ends where its class's runs end and that a job past them is carried by the
/// reading: four jobs of `brief` (20 000 m for the 40 s its runs lasted) 30 s old are 80 000 m for
/// 10 s and nothing after; a job of the class 50 s old has outlived every run and is its flat 19 999 m
/// (the median of its runs' means as sampled, a millicore under the 20 000 m they used) for 62 s,
/// and nothing from 62 s; under a reading of 50 000 m of that one job its host term is 30 001 m, so
/// the sum is 50 000 m now (the reading), 42 800 m at 2 s (19 999 m and 30 001 m at 760
/// thousandths, rounded up), 37 700 m at 4 s, 20 600 m at 60 s and 0 from 62 s on. Catches
/// a term that outlasts the runs it is read from, an outlived job charged nothing, and a reading
/// of such a job that is dropped.
#[test]
fn a_term_ends_where_the_runs_end_and_an_outlived_jobs_reading_is_carried_by_the_host_term() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a", "b"]);
    teach(
        engine.sizes(),
        &tables,
        ("brief", 24),
        &busy_until(40, 320, 40),
    );
    let brief = queued_of(&tables, "model", "brief");
    for at in 0..4 {
        let job = (&format!("running-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&brief), Some(30_000)));
    }
    let a = sum_of(&mut engine, "a");
    assert_eq!(
        totals(&a, &[0, 9_999, 10_000, 100_000]),
        [80_000, 80_000, 0, 0]
    );

    live(
        &mut engine,
        "b",
        ("gone", 20_000),
        (Some(&brief), Some(50_000)),
    );
    let unread = sum_of(&mut engine, "b");
    let flat = [0, 61_999, 62_000];
    assert_eq!(totals(&unread, &flat), [19_999, 19_999, 0]);

    read(&mut engine, "b", 50_000);
    let read = sum_of(&mut engine, "b");
    let offsets = [0, 2_000, 4_000, 60_000, 61_999, 62_000];
    assert_eq!(
        totals(&read, &offsets),
        [50_000, 42_800, 37_700, 20_600, 20_600, 0]
    );
    assert_eq!(read.correction_at(0), 30_001);
    assert_eq!(read.correction_at(2_000), 22_801);
    assert_eq!(read.correction_at(62_000), 0);
}

/// Asserts that a burst a long way ahead is in the sum where it comes and nowhere else, and a job
/// is refused where it meets it: runs of 20 minutes (read 16 s a point, 75 points, so the class
/// has a curve of period 16 s) of a quarter core with a burst of 22 000 m in the point of the 15th
/// minute (896 s to 912 s). Four jobs of that class placed and not started make the sum 1000 m
/// until 896 000 ms, 88 000 m for 16 s and 1000 m after; a new job of it is refused as `cpu-curve`
/// with 88 000 m counted and 22 000 m new at offset 896 000 ms, and not before (its earlier points
/// fit beside 1000 m), and a job that names 87 000 m, charged for its life, is refused at the same
/// burst (88 000 m counted, 87 000 m new).
/// Catches a curve cut off at 128 s, and one that smears its burst over the points before it.
#[test]
fn a_burst_in_the_fifteenth_minute_of_a_twenty_minute_class_refuses_at_the_fifteenth_minute_only() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let mut points = vec![4u16; 75];
    points[56] = 352;
    teach_at(&mut engine, &tables, ("long", 24), (&points, 16));
    let long = queued_of(&tables, "model", "long");
    for at in 0..4 {
        let job = (&format!("running-{at}")[..], 1_000);
        live(&mut engine, "a", job, (Some(&long), None));
    }
    let host_table = sum_of(&mut engine, "a");
    let offsets = [0, 895_999, 896_000, 911_999, 912_000, 1_199_999, 1_200_000];
    let expected = [1_000, 1_000, 88_000, 88_000, 1_000, 1_000, 0];
    assert_eq!(totals(&host_table, &offsets), expected);

    let next = queued_of(&tables, "new-long", "long");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&next), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = said(&mut engine, "a");
    let counted = ("new-long".to_owned(), 88_000, 22_000, LIMIT);
    assert_eq!(figures, Some((counted, (896_000, 0))));

    let beside = named(&tables, "named", 87_000);
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&beside), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = said(&mut engine, "a");
    let counted = ("named".to_owned(), 88_000, 87_000, LIMIT);
    assert_eq!(figures, Some((counted, (896_000, 0))));
}

/// Asserts that a class of runs of 3 s is read at 1 s a point and not smeared into slots of 2 s:
/// the class `first` bursts to 60 000 m in its first second and `second` in its second, a quarter
/// core elsewhere. A host holding a running job of `first` at its start takes a job of `second`
/// (60 250 m, then 60 250 m, then 500 m: the bursts do not meet), where slots of 2 s would put both
/// bursts at 120 000 m in the first slot and refuse it; it refuses a second job of `first` as
/// `cpu-curve` with 60 000 m counted and 60 000 m new at offset 0. Catches a class read at a coarser
/// period than its runs have.
#[test]
fn two_jobs_whose_one_second_bursts_do_not_meet_fit_a_host_that_two_second_slots_refused() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_at(&mut engine, &tables, ("first", 24), (&[960, 4, 4], 1));
    teach_at(&mut engine, &tables, ("second", 24), (&[4, 960, 4], 1));
    let first = queued_of(&tables, "model-first", "first");
    live(&mut engine, "a", ("running", 1_000), (Some(&first), None));
    let one = sum_of(&mut engine, "a");
    assert_eq!(
        totals(&one, &[0, 999, 1_000, 2_999, 3_000]),
        [60_000, 60_000, 250, 250, 0]
    );

    let again = queued_of(&tables, "again", "first");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&again), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = said(&mut engine, "a");
    let counted = ("again".to_owned(), 60_000, 60_000, LIMIT);
    assert_eq!(figures, Some((counted, (0, 0))));

    let next = queued_of(&tables, "next", "second");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&next), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(next.id.clone(), host("a"))]));
    let both = engine.book.tables[&host("a")].clone();
    assert_eq!(
        totals(&both, &[0, 1_000, 2_000, 3_000]),
        [60_250, 60_250, 500, 0]
    );
}

/// Asserts that no least figure, percentile or step is put on a class's curve and a figure is
/// rounded to the nearest millicore: a class whose runs used a sixteenth of a core (62.5 m) is 63 m,
/// not a quarter core, and one of 3 sixteenths (187.5 m) is 188 m; two jobs of the first are 126
/// m. Catches a floor of 250 m, a figure rounded up to a step, and one rounded down.
#[test]
fn a_class_curve_has_no_floor_and_rounds_to_the_nearest_millicore() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a", "b"]);
    teach(engine.sizes(), &tables, ("faint", 24), &[1u16; 70]);
    teach(engine.sizes(), &tables, ("quiet", 24), &[3u16; 70]);
    let (faint, quiet) = (
        queued_of(&tables, "model-faint", "faint"),
        queued_of(&tables, "model-quiet", "quiet"),
    );
    for name in ["one", "two"] {
        live(
            &mut engine,
            "a",
            (name, 1_000),
            (Some(&faint), Some(10_000)),
        );
    }
    live(
        &mut engine,
        "b",
        ("quiet", 1_000),
        (Some(&quiet), Some(10_000)),
    );
    let faint = sum_of(&mut engine, "a");
    assert_eq!(
        totals(&faint, &[0, 100_000, 129_999, 130_000]),
        [126, 126, 126, 0]
    );
    let quiet = sum_of(&mut engine, "b");
    assert_eq!(totals(&quiet, &[0, 100_000]), [188, 188]);
}

/// A host `a` of a job that books `flat` millicores, has no class and so is charged that figure
/// for its life, 60 s old (in every reading), read at `used` busy millicores.
fn one_job_read_at(flat: u64, used: u64) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("held", flat), (None, Some(60_000)));
    read(&mut engine, "a", used);
    engine
}

/// Asserts that a reading raises the sum and fades out by 62 s: one job of 10 000 m, charged for
/// its life, under a reading of 25 000 m has 15 000 m the jobs do not account for, so the sum is 25 000
/// m now, 21 400 m at 2 s (10 000 m and 15 000 m at 760 thousandths), 18 850 m at 4 s, 10 300 m at 60
/// s (the correction at 20 thousandths, 300 m), and 10 000 m from 62 s, where the correction is gone
/// and the job is still charged. The correction is 15 000 m now and 300 m up to 62 s. Catches a
/// correction that is not applied, one that is never faded out, and one that lasts past 62 s.
#[test]
fn a_reading_above_the_jobs_raises_the_sum_and_fades_out_by_62_seconds() {
    let mut engine = one_job_read_at(10_000, 25_000);
    let table = sum_of(&mut engine, "a");
    let offsets = [0, 2_000, 4_000, 60_000, 61_999, 62_000];
    assert_eq!(
        totals(&table, &offsets),
        [25_000, 21_400, 18_850, 10_300, 10_300, 10_000]
    );
    let corrections: Vec<i64> = offsets.iter().map(|at| table.correction_at(*at)).collect();
    assert_eq!(corrections, [15_000, 11_400, 8_850, 300, 300, 0]);
}

/// Asserts that a reading lowers the sum as it raises it, and nothing keeps the sum at what is
/// booked: the same job of 10 000 m under a reading of 4000 m has 6000 m less than it is predicted
/// to use, so the sum is 4000 m now, 5440 m at 2 s (10 000 m less 6000 m at 760 thousandths), 6460
/// m at 4 s, 9880 m at 60 s and 10 000 m from 62 s, where the correction is gone. Catches a reading
/// below the jobs that is kept at the booking, and a correction rounded away from the reading.
#[test]
fn a_reading_below_the_jobs_lowers_the_sum_and_fades_out_by_62_seconds() {
    let mut engine = one_job_read_at(10_000, 4_000);
    let table = sum_of(&mut engine, "a");
    let offsets = [0, 2_000, 4_000, 60_000, 62_000];
    assert_eq!(
        totals(&table, &offsets),
        [4_000, 5_440, 6_460, 9_880, 10_000]
    );
    assert_eq!(table.correction_at(0), -6_000);
}

/// Asserts that the reading the sum is corrected by is the newest window alone: one job of 10 000
/// m 60 s old, a window of 30 000 m and then one of 4000 m (readings 5 s apart), where the larger
/// of the last two windows is 30 000 m. The sum is 4000 m now, 5440 m at 2 s, 6460 m at 4 s, 9880 m at
/// 60 s and 10 000 m from 62 s, as under a single reading of 4000 m, and the correction now is -6000 m (not
/// +20 000 m). Catches a correction read from the larger of two windows, which keeps the sum
/// at the old window's load for as long as it is the larger.
#[test]
fn a_fall_in_the_newest_window_lowers_the_sum_at_once_though_the_larger_of_two_is_higher() {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("held", 10_000), (None, Some(60_000)));
    let on = host("a");
    engine.heard(&on, Some(&reading(1, 0)), at(NOW_MS - 10_000));
    engine.heard(&on, Some(&reading(2, 30_000)), at(NOW_MS - 5_000));
    engine.heard(&on, Some(&reading(3, 34_000)), at(NOW_MS));
    let table = sum_of(&mut engine, "a");
    let offsets = [0, 2_000, 4_000, 60_000, 62_000];
    assert_eq!(
        totals(&table, &offsets),
        [4_000, 5_440, 6_460, 9_880, 10_000]
    );
    assert_eq!(table.correction_at(0), -6_000);
}

/// Asserts which jobs a reading holds: a job placed and not started (age 0, a lease of 8000 m) is
/// not subtracted from it, so on top of a job of 10 000 m under a reading of 25 000 m (15 000 m
/// beyond it) the sum is 10 000 m, 8000 m and 15 000 m, 33 000 m now and 29 400 m at 2 s; a job
/// started 2 s ago, inside the 5 s window, is subtracted by the share of the window it ran,
/// 2000 m of its 5000 m, so with it the host term is 13 000 m and the sum 28 000 m now. Catches
/// a job started after the reading subtracted from it, which would hide 8000 m of the host's use,
/// and one that started inside it subtracted whole or not at all.
#[test]
fn a_job_started_after_the_reading_is_not_subtracted_and_one_inside_it_is_by_its_share() {
    let mut engine = one_job_read_at(10_000, 25_000);
    live(&mut engine, "a", ("late", 8_000), (None, None));
    let after = sum_of(&mut engine, "a");
    assert_eq!(totals(&after, &[0, 2_000]), [33_000, 29_400]);

    let mut engine = one_job_read_at(10_000, 25_000);
    live(&mut engine, "a", ("inside", 5_000), (None, Some(2_000)));
    let inside = sum_of(&mut engine, "a");
    assert_eq!(totals(&inside, &[0, 2_000]), [28_000, 24_880]);
}

/// Asserts that a point where the new job's term is 0 is not tested, whatever the host's sum is
/// there: five jobs of `brief` 30 s old (100 000 m for the 10 s their class's runs have left, over
/// the host's 88 000 m) refuse a job of `early` as `cpu-curve` at its first point (100 000 m
/// counted, 250 m new) and place a job of `gap`, whose runs used nothing for their first 10 s and
/// 6000 m for the next 10: its points of 0 are over the full host and fit, and the 6000 m come
/// once the five have ended. Catches a point of nothing refused for the host's load.
#[test]
fn a_point_where_the_new_term_is_zero_does_not_refuse_though_the_host_is_over_there() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, &tables);
    teach(
        engine.sizes(),
        &tables,
        ("brief", 24),
        &busy_until(40, 320, 40),
    );
    let mut gap = vec![0u16; 5];
    gap.extend([96u16; 5]);
    teach(engine.sizes(), &tables, ("gap", 24), &gap);
    let brief = queued_of(&tables, "model", "brief");
    for at in 0..5 {
        let job = (&format!("running-{at}")[..], 20_000);
        live(&mut engine, "a", job, (Some(&brief), Some(30_000)));
    }
    let early = queued_of(&tables, "new-early", "early");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = said(&mut engine, "a");
    let counted = ("new-early".to_owned(), 100_000, 250, LIMIT);
    assert_eq!(figures, Some((counted, (0, 0))));

    let next = queued_of(&tables, "new-gap", "gap");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&next), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(next.id, host("a"))]));
}

/// Asserts that the limit of a curve host is its cores and the CPU slack does not move it: a host
/// of 88 cores holding a job of 60 000 m (60 s old, predicted for 62 s) takes a job that names
/// 28 000 m (88 000 m, the cores) and refuses one of 28 001 m as `cpu-curve` with 60 000 m counted,
/// 28 001 m new and 88 000 m limit, at the default slack (1.1) and with none. Catches a limit
/// of the cores times the slack, 96 800 m, which would place both.
#[test]
fn the_limit_of_the_sum_is_the_hosts_cores_not_its_cores_times_the_slack() {
    for permille in [100, 0] {
        for (cpu, fits) in [(28_000, true), (28_001, false)] {
            let load = LoadConfig {
                s_cpu_permille: permille,
                ..LoadConfig::default()
            };
            let settings = Settings {
                load,
                ..mode(Curves::On)
            };
            let tables = Tables::new();
            let mut engine = engine_in(settings, CurveSettings::default(), &["a"]);
            live(&mut engine, "a", ("held", 60_000), (None, Some(60_000)));
            let job = named(&tables, "named", cpu);
            let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
            assert_eq!(
                placed.contains_key(&job.id),
                fits,
                "{cpu} m, slack {permille}"
            );
            let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
            let counted = (!fits).then(|| ("named".to_owned(), 60_000, cpu, 88_000));
            assert_eq!(refused, counted, "{cpu} m, slack {permille}");
        }
    }
}

/// Asserts what a refusal names of the sum: a host of one job of 70 000 m under a reading of 80 000
/// m has 10 000 m above its job, so the sum is 80 000 m now and a job that names 8001 m is refused
/// as `cpu-curve` with 80 000 m counted, 8001 m new, 88 000 m limit, offset 0 and the correction of
/// +10 000 m; one of 8000 m is placed. Catches a refusal that leaves the correction out, one that
/// counts the sum without it, and a limit above the cores.
#[test]
fn a_refusal_names_the_host_the_sum_the_new_figure_the_offset_and_the_correction() {
    for (cpu, fits) in [(8_000, true), (8_001, false)] {
        let tables = Tables::new();
        let mut engine = one_job_read_at(70_000, 80_000);
        let job = named(&tables, "named", cpu);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let figures = said(&mut engine, "a");
        let counted = ("named".to_owned(), 80_000, cpu, LIMIT);
        let expected = (!fits).then_some((counted, (0, 10_000)));
        assert_eq!(figures, expected, "{cpu} m");
    }
}

/// Asserts where a waiting job's CPU fits as the walk's reservation reads it
/// ([`Engine::cpu_start`]): on a curve host whose sum leaves room for its curve from the start
/// (60 000 m leased beyond its jobs and a burst of 22 000 m: 82 000 m) it is `At(0)`; on one that
/// is leased 80 000 m beyond its jobs, which holds that at every offset and so leaves no start the
/// burst fits, `Never`; and on a host with no table in the walk (here `b`, no curve host of it) it is
/// `NotCurved`, whose CPU the walk cannot tell ahead. Catches a start taken for a host whose sum
/// the job never fits, and a plain host taken for one that has a start.
#[test]
fn a_waiting_jobs_start_is_where_its_curve_fits_never_or_not_told_on_a_plain_host() {
    let now = at(NOW_MS);
    for (beyond, expected) in [(60_000, CpuStart::At(0)), (80_000, CpuStart::Never)] {
        let tables = Tables::new();
        let mut engine = leased_beyond(beyond, &tables);
        let early = queued_of(&tables, "new-early", "early");
        let table = sum_of(&mut engine, "a");
        engine.book.tables = BTreeMap::from([(host("a"), table)]);
        let walker = engine.shaped(walker(&early, now).unwrap(), &early, now);
        assert_eq!(
            engine.cpu_start(&walker, &host("a"), 0),
            expected,
            "{beyond} m"
        );
        assert_eq!(
            engine.cpu_start(&walker, &host("b"), 0),
            CpuStart::NotCurved
        );
    }
}

/// A host `a` with `beyond` millicores leased beyond its jobs and `early` taught.
fn leased_beyond(beyond: u64, tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_bursts(&mut engine, tables);
    leased(&mut engine, "a", ("lease", beyond));
    engine
}

/// Asserts that what the scheduler books beyond the jobs is carried at every offset, and a reading
/// is not: a host with 80 000 m leased beyond its jobs (and no reading) has 80 000 m at every
/// offset, so a job of `early` (a burst of 22 000 m from 20 s) is refused as `cpu-curve` at 20 000
/// ms with 80 000 m counted, and with 60 000 m leased it is placed (82 000 m at the burst). A host
/// holding one job of 1000 m under a reading of 80 000 m has nothing leased beyond it and 79 000 m
/// above it: the sum is 80 000 m now, 61 040 m at 2 s, 12 850 m at 20 s, 2580 m at 60 s and 1000 m from
/// 62 s, where the reading is gone and the job is still charged, so the same job of `early` is placed (34 850 m at the burst). Catches
/// a fade applied to what the scheduler books, a reading carried to every offset, and one added to
/// the jobs twice.
#[test]
fn what_the_scheduler_books_beyond_the_jobs_is_carried_and_a_reading_fades() {
    for (beyond, placed) in [(80_000, false), (60_000, true)] {
        let tables = Tables::new();
        let mut engine = leased_beyond(beyond, &tables);
        let table = sum_of(&mut engine, "a");
        assert_eq!(
            totals(&table, &[0, 40_000, 5_000_000]),
            [beyond; 3],
            "{beyond} m"
        );
        let early = queued_of(&tables, "new-early", "early");
        let (done, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
        let expected = placed.then(|| (early.id.clone(), host("a")));
        assert_eq!(done, expected.into_iter().collect(), "{beyond} m");
        let figures = said(&mut engine, "a");
        let counted = ("new-early".to_owned(), 80_000, 22_000, LIMIT);
        assert_eq!(
            figures,
            (!placed).then_some((counted, (20_000, 0))),
            "{beyond} m"
        );
    }
    let tables = Tables::new();
    let mut engine = one_job_read_at(1_000, 80_000);
    teach_bursts(&mut engine, &tables);
    let read = sum_of(&mut engine, "a");
    let offsets = [0, 2_000, 20_000, 60_000, 62_000];
    assert_eq!(
        totals(&read, &offsets),
        [80_000, 61_040, 12_850, 2_580, 1_000]
    );
    let early = queued_of(&tables, "new-early", "early");
    let (done, _) = walk(&mut engine, std::slice::from_ref(&early), (&["a"], NOW_MS));
    assert_eq!(done, BTreeMap::from([(early.id, host("a"))]));
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);
}

/// A host `a` holding 1000 m of one running job, a window of 87 000 m busy (87 of its 88 cores) in
/// which some task waited for a CPU `waited` microseconds of the 5 s, and a queued job that names
/// `cpu` millicores.
fn saturated(waited: u64, cpu: u64, tables: &Tables) -> (Engine, JobRecord) {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("held", 1_000), (None, Some(60_000)));
    let pressed = |seq, used, pressure| NodeLoad {
        cpu_pressure_some_total_usec: pressure,
        ..reading(seq, used)
    };
    let since_boot = 7_000_000_000;
    let (before, now) = (at(NOW_MS - 5_000), at(NOW_MS));
    engine.heard(&host("a"), Some(&pressed(1, 0, since_boot)), before);
    let last = pressed(2, 87_000, since_boot + waited);
    engine.heard(&host("a"), Some(&last), now);
    (engine, named(tables, "named", cpu))
}

/// Asserts that a curve host at 87 of 88 cores busy with a long run queue (some task waiting 950
/// thousandths of the window) is full: it was 87 000 m busy and 82 650 m waiting, of which the one
/// idle core could have taken 1000 m, so it reads 87 000 m and 81 650 m, 168 650 m, 167 650 m
/// above its job of 1000 m; the sum is 168 650 m now and 128 414 m at 2 s, and a job of 2000 m is
/// refused as `cpu-curve` with 168 650 m counted; the same host where nothing waited
/// has 86 000 m above its job, counts 87 000 m and places a job of 1000 m (88 000 m) and refuses
/// one of 1001 m. Catches a reading taken from busy cores, which cannot exceed the host's cores, so
/// that only the booked sum could fill a saturated host.
#[test]
fn a_curve_host_at_87_of_88_busy_with_a_long_run_queue_is_full() {
    let tables = Tables::new();
    let (mut engine, job) = saturated(4_750_000, 2_000, &tables);
    let table = sum_of(&mut engine, "a");
    assert_eq!(totals(&table, &[0, 2_000]), [168_650, 128_414]);
    let (placed, _) = walk(&mut engine, &[job], (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = said(&mut engine, "a");
    let counted = ("named".to_owned(), 168_650, 2_000, LIMIT);
    assert_eq!(figures, Some((counted, (0, 167_650))));

    for (cpu, fits) in [(1_000, true), (1_001, false)] {
        let tables = Tables::new();
        let (mut engine, job) = saturated(0, cpu, &tables);
        let table = sum_of(&mut engine, "a");
        assert_eq!(table.total_at(0), 87_000);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["a"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let figures = said(&mut engine, "a");
        let counted = ("named".to_owned(), 87_000, cpu, LIMIT);
        assert_eq!(
            figures,
            (!fits).then_some((counted, (0, 86_000))),
            "{cpu} m"
        );
    }
}

/// The same walk in each mode: the hosts named by `engine`'s `curves` place the jobs of a queue
/// over three hosts (running jobs, readings above their bookings, a class that has kept runs, jobs
/// that name their CPU), and the jobs that wait.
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
    let queued = [
        named(&tables, "n0", 30_000),
        named(&tables, "n1", 40_000),
        queued_of(&tables, "n2", "young"),
        named(&tables, "n4", 50_000),
        named(&tables, "n6", 60_000),
    ];
    walk(&mut engine, &queued, (&["a", "b", "c"], NOW_MS))
}

/// Asserts what `on` does with a queue against `shadow` and `off`: five jobs over three hosts of
/// 88 cores (`a` holding 40 000 m of jobs under a reading of 50 000 m, `b` 10 000 m with no
/// reading, `c` 80 000 m under a reading of 85 000 m) are placed alike, job for job, by `shadow`
/// and `off`, the scheduler's pack limit choosing the host. Under `on` every host is a curve host
/// and each job goes to the one where the fullest point of its sum with it is the lowest (the
/// readings' excess is in the sum, 10 000 m on `a` and 5000 m on `c`): `n0` (30 000 m for 62 s) to
/// `b` (40 000 m, against 80 000 m on `a`; `c` is over at 115 000 m), `n1` (40 000 m) to `b` again
/// (80 000 m; `a` would be 90 000 m, over the 88 000 m of its cores), and `n2`, a job of a class
/// that has kept runs (a quarter core and a burst of 22 000 m from 20 s), to `a` (63 500 m at the
/// burst, 50 000 m and the 10 000 m of its excess faded to 150 thousandths and the burst), where
/// on `b` the burst meets 80 000 m; `n4` (50 000 m) and `n6` (60 000 m) fit no host and wait.
/// Catches a curve rule that moves a job of `shadow` or `off`, an `on` that leaves the choice
/// among the curve hosts to the pack limit, a reading left out of the fullest point, a table that
/// does not follow the walk's own placements, and a limit of the cores times the slack.
#[test]
fn shadow_places_as_off_does_and_on_places_each_job_where_its_fullest_point_is_lowest() {
    let off = farm(Curves::Off);
    assert_eq!(off.0.len() + off.1.len(), 5);
    assert!(
        !off.0.is_empty() & !off.1.is_empty(),
        "some placed, some wait: {off:?}"
    );
    assert_eq!(farm(Curves::Shadow), off);

    let (placed, waiting) = farm(Curves::On);
    let job = |name: &str| JobId::parse(name).unwrap();
    let expected = [("n0", "b"), ("n1", "b"), ("n2", "a")];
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
/// that books 18 000 m (for 62 s) and `lighter` one that books 2000 m.
fn unevenly_held(curves: Curves, (fuller, lighter): (&str, &str), tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a", "b"]);
    teach_bursts(&mut engine, tables);
    live(&mut engine, fuller, ("fuller-fill", 18_000), (None, None));
    live(&mut engine, lighter, ("lighter-fill", 2_000), (None, None));
    engine
}

/// Asserts that a job its curve fits on two curve hosts is offered first the one where the fullest
/// point of its sum is the lowest, though the pack limit would have packed the fuller one: of hosts
/// `a` and `b`, one holding 18 000 m and the other 2000 m of a job with no class, a job of `early`
/// (a burst of 22 000 m from 20 s, a quarter core elsewhere) fits both; its fullest point is 40 000
/// m on the fuller and 24 000 m on the lighter, so it goes to the lighter whichever of the two is
/// first in the walk, and the hosts' peaks after it are 18 000 m and 24 000 m. In `shadow` and
/// `off` the pack limit (both hosts within half their cores) takes the fuller host by the flat
/// numbers (19 000 m against 3000 m) and places the job there. Catches a walk that offers every
/// curve host the job fits and leaves the choice to the pack limit, which packs the host where the
/// burst lands on the 18 000 m, and a choice made by the walk's order.
#[test]
fn a_job_goes_to_the_curve_host_where_its_fullest_point_is_lowest_though_the_pack_limit_packs_the_fuller()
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

/// Asserts that a reading above a host's jobs counts in the fullest point the walk ranks the curve
/// hosts by. Two hosts each hold a job with no class that books 18 000 m and started a minute ago:
/// a job of `early` has a fullest point of 40 000 m on both (18 000 m and its burst of 22 000 m), a
/// tie that goes to `a`, the first in the walk's order, whose peak after it is 40 000 m. When a
/// reading of 30 000 m shows `a` 12 000 m above its job, its fullest point is 41 800 m (18 000 m,
/// the 12 000 m faded to 150 thousandths at 20 s, which is 1800 m, and the burst) and the job goes
/// to `b`, whose peak after it is 40 000 m while `a`'s is the 30 000 m of its reading now. Catches
/// a fullest point that leaves a reading out, which would put the job on `a` on the tie, and a
/// peak that leaves it out.
#[test]
fn a_reading_above_a_curve_hosts_jobs_counts_in_the_fullest_point_the_hosts_are_ranked_by() {
    for (used, goes_to, peaks) in [
        (None, "a", (40_000, 18_000)),
        (Some(30_000), "b", (30_000, 40_000)),
    ] {
        let tables = Tables::new();
        let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a", "b"]);
        teach_bursts(&mut engine, &tables);
        for name in ["a", "b"] {
            let fill = (&format!("{name}-fill")[..], 18_000);
            live(&mut engine, name, fill, (None, Some(60_000)));
        }
        if let Some(used) = used {
            read(&mut engine, "a", used);
        }
        let held = sum_of(&mut engine, "a");
        assert_eq!(held.total_at(0), used.unwrap_or(18_000), "{used:?}");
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
/// lighter host (24 000 m at the job's fullest point, against 40 000 m on `a`), whose readings
/// show 256 GiB of memory in use, the scheduler refuses the job of `early` as `predicted-memory`
/// (once counted, though the walk asked twice) and `a` takes it, the job not waiting and no host
/// refusing it as `cpu-curve`; with `b`'s memory free (a reading of 1 GiB) the job goes to `b`. `a`
/// comes first in the walk, so a choice by order would not tell. Catches a job left waiting while a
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
