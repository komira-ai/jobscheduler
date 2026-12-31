//! A running job's own reading in its host's memory sum (`docs/design/memory-host-charge.md`): a
//! job with a fresh report of its own is charged, at every offset up to its predicted end, the
//! larger of its class's curve there and the report, and nothing past that end; a job that has
//! outlived every run of its class is charged the larger of its flat figure and its report for its
//! life. A report only raises the charge, and the host term nets the report, so the job's bytes
//! are counted once.
//!
//! The classes' runs are 8 s a point of memory in MiB (a series' granularity is a power of two),
//! and every step of their curves falls on a whole multiple of 32 s from a run's start; each job
//! here is 96 s old at the walk, so a step stays where it is if the curve keeps a coarser period.

use js_sched::RefusalKind;

use super::super::Engine;

use super::tests::{GIB, NOW_MS, hear, live, place, report, sum_of, teach, term_of, world};
use crate::engine::rig::{Tables, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The age of each running job at the walk, in milliseconds.
const AGE_MS: u64 = 96_000;

/// What a job of `steady` or `grows` 96 s old has left of its class's runs, in milliseconds: the
/// runs are 896 s long.
const LEFT_MS: u64 = 800_000;

/// Where the curve of a job of `grows` 96 s old rises from 10 GiB to 40 GiB, in milliseconds
/// ahead: its runs rise 512 s after their start.
const RISES_MS: u64 = 416_000;

/// Where the curve of a queued job of `late` peaks, in milliseconds after its start.
const LATE_PEAK_MS: u64 = 576_000;

/// `points` points of `mib` MiB, eight seconds a point.
fn eights(points: usize, mib: u32) -> Vec<u32> {
    vec![mib; points]
}

/// Teaches `class` four runs of `points`, eight seconds a point, the last ending a second before
/// the walk: alike, so the class's curve is the series itself.
fn teach_four(engine: &mut Engine, tables: &Tables, class: &str, points: &[u32]) {
    for n in 0..4u64 {
        let id = format!("{class}-{n}");
        teach(
            engine,
            tables,
            (&id, class),
            (8, points),
            NOW_MS - (4 - n) * 1_000,
        );
    }
}

/// An engine in mode `curves` taught `steady` (10 GiB for 896 s), `grows` (10 GiB for 512 s,
/// then 40 GiB for 384 s), `short` (2 GiB for 64 s) and `late` (1 MiB for 576 s, then 20 GiB for
/// 64 s), with the job `job` of `class`, booked 2 GiB, 96 s old on host `a`.
fn running(curves: Curves, (job, class): (&str, &str)) -> (Engine, Tables) {
    let (mut engine, tables) = world(curves);
    teach_four(&mut engine, &tables, "steady", &eights(112, 10 * 1024));
    let grows = [eights(64, 10 * 1024), eights(48, 40 * 1024)].concat();
    teach_four(&mut engine, &tables, "grows", &grows);
    teach_four(&mut engine, &tables, "short", &eights(8, 2 * 1024));
    let late = [eights(72, 1), eights(8, 20 * 1024)].concat();
    teach_four(&mut engine, &tables, "late", &late);
    let model = queued_of(&tables, &format!("{class}-model"), class);
    live(&mut engine, ("a", job), (Some(&model), 2 * GIB), AGE_MS);
    (engine, tables)
}

/// What the job `job` of `class`, reporting `reported` (none: no report), is charged at each of
/// `offsets_ms` ahead on a host read at `used`.
fn charged(job: (&str, &str), reported: Option<u64>, used: u64, offsets_ms: &[u64]) -> Vec<u64> {
    let (mut engine, _tables) = running(Curves::Shadow, job);
    if let Some(bytes) = reported {
        report(&mut engine, "a", &[(job.0, bytes)]);
    }
    hear(&mut engine, "a", used, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    term_of(&sum_of(&mut engine, "a"), job.0, offsets_ms)
}

/// Asserts a job that holds more than its curve is charged what it holds at every offset up to its
/// predicted end: a job of `steady` (10 GiB to 800 s ahead) that reports 27 GiB is 27 GiB now, at
/// 62 s, at 600 s and at the last millisecond of its curve, and nothing from 800 s. Catches the
/// report's excess faded out over 62 s, which charges the job 10 GiB from then on while it holds
/// 27.
#[test]
fn a_job_holding_more_than_its_curve_is_charged_its_report_until_its_predicted_end() {
    let at = [0, 2_000, 62_000, 600_000, LEFT_MS - 1, LEFT_MS];
    let terms = charged(("holder", "steady"), Some(27 * GIB), 27 * GIB, &at);
    let mut expected = [27 * GIB; 6];
    expected[5] = 0;
    assert_eq!(terms, expected);
}

/// Asserts the report is not added to the curve's later rise: a job of `grows` that reports 27 GiB
/// is 27 GiB until its curve rises to 40 GiB 416 s ahead and 40 GiB from there to its end, not
/// 27 GiB plus the curve's rise (57 GiB) or plus the curve (67 GiB). Catches a term that is the
/// curve plus the report's excess.
#[test]
fn a_job_s_report_is_not_added_to_its_curve_s_later_rise() {
    let at = [0, 62_000, RISES_MS - 1, RISES_MS, LEFT_MS - 1, LEFT_MS];
    let terms = charged(("grower", "grows"), Some(27 * GIB), 27 * GIB, &at);
    let gib = [27, 27, 27, 40, 40, 0].map(|count| count * GIB);
    assert_eq!(terms, gib);
}

/// Asserts a report below the curve leaves the job charged its curve: a job of `grows` that reports
/// 4 GiB is 10 GiB now and at 62 s and 40 GiB from 416 s, as a job with no report is. Catches a
/// report that lowers the term (4 GiB now, fading back to the curve).
#[test]
fn a_job_reporting_less_than_its_curve_is_charged_its_curve() {
    let at = [0, 2_000, 62_000, RISES_MS];
    let gib = [10, 10, 10, 40].map(|count| count * GIB);
    let reported = charged(("lower", "grows"), Some(4 * GIB), 4 * GIB, &at);
    assert_eq!(reported, gib);
    let silent = charged(("lower", "grows"), None, 4 * GIB, &at);
    assert_eq!(silent, gib);
}

/// Asserts the charge follows the job's next fresh report down: a job of `steady` that reported
/// 27 GiB is 27 GiB 600 s ahead; once its host's next beat reports it at 10 GiB it is its curve,
/// 10 GiB, now and 600 s ahead, and at 3 GiB still its curve. Catches a report kept as a high-water
/// mark after the job let its memory go.
#[test]
fn a_job_whose_next_report_falls_is_charged_its_curve_again() {
    let (mut engine, _tables) = running(Curves::Shadow, ("holder", "steady"));
    report(&mut engine, "a", &[("holder", 27 * GIB)]);
    hear(&mut engine, "a", 27 * GIB, NOW_MS - 1_000);
    hear(&mut engine, "b", GIB, NOW_MS - 1_000);
    let at = [0, 600_000];
    assert_eq!(
        term_of(&sum_of(&mut engine, "a"), "holder", &at),
        [27 * GIB; 2]
    );
    for fallen in [10 * GIB, 3 * GIB] {
        report(&mut engine, "a", &[("holder", fallen)]);
        let charge = sum_of(&mut engine, "a");
        assert_eq!(term_of(&charge, "holder", &at), [10 * GIB; 2], "{fallen}");
    }
}

/// Asserts a job that has outlived every run of its class is charged the larger of its flat figure
/// and its report for as long as it runs: a job of `short` (runs of 64 s at 2 GiB) 96 s old that
/// reports 27 GiB is 27 GiB now, 600 s ahead and a day ahead; one that reports 1 GiB, or none, is
/// its flat figure, 2 GiB, at each. Catches the overdue job's report faded to its flat figure after
/// 62 s, and a report that lowers it.
#[test]
fn an_overdue_job_is_charged_the_larger_of_its_flat_figure_and_its_report_for_life() {
    let at = [0, 62_000, 600_000, 86_400_000];
    let over = charged(("overdue", "short"), Some(27 * GIB), 27 * GIB, &at);
    assert_eq!(over, [27 * GIB; 4]);
    let under = charged(("overdue", "short"), Some(GIB), GIB, &at);
    assert_eq!(under, [2 * GIB; 4]);
    let silent = charged(("overdue", "short"), None, GIB, &at);
    assert_eq!(silent, [2 * GIB; 4]);
}

/// Asserts the host term nets a job's report, so the bytes the job holds are counted once: a job of
/// `steady` that reports 27 GiB on a host read at 30 GiB (the job started before the reading) makes
/// a total of 30 GiB now (the job's 27 GiB and the 3 GiB the reading shows beyond it), and 27 GiB
/// 600 s ahead, once the host term has faded. The same job reporting 4 GiB on a host read at 30 GiB
/// is charged its curve, 10 GiB, beside the 26 GiB the reading shows beyond its report: 36 GiB now.
/// Catches the host term taken against the raised term (a total of 30 GiB now whatever the job
/// reports, the job's own 23 GiB beyond its report hidden in it) and a report counted in the job's
/// term and again in the host term (57 GiB).
#[test]
fn the_host_term_nets_the_job_s_report_so_its_bytes_are_counted_once() {
    let totals = |reported: u64| {
        let (mut engine, _tables) = running(Curves::Shadow, ("holder", "steady"));
        report(&mut engine, "a", &[("holder", reported)]);
        hear(&mut engine, "a", 30 * GIB, NOW_MS - 1_000);
        hear(&mut engine, "b", GIB, NOW_MS - 1_000);
        let charge = sum_of(&mut engine, "a");
        [0, 600_000].map(|ms| charge.total_at(ms))
    };
    assert_eq!(totals(27 * GIB), [30 * GIB, 27 * GIB]);
    assert_eq!(totals(4 * GIB), [36 * GIB, 10 * GIB]);
}

/// Asserts a queued job whose peak comes 576 s after its start meets the running job's report
/// there: on host `a` held to 40 GiB, a job of `steady` 96 s old reports 27 GiB (the host's reading),
/// and a queued job of `late` (1 MiB for 576 s, then 20 GiB for 64 s) is refused as `memory-curve`
/// at 576 s ahead, with 27 GiB counted and its 20 GiB new; when the running job reports 10 GiB the
/// queued job is placed. Catches a fit that tests a job's later points against the running job's
/// curve alone (10 GiB + 20 GiB fits) while the running job holds 27 GiB.
#[test]
fn a_queued_job_whose_peak_comes_576_s_ahead_meets_the_running_job_s_report_there() {
    let walk = |reported: u64| {
        let (mut engine, tables) = running(Curves::On, ("holder", "steady"));
        report(&mut engine, "a", &[("holder", reported)]);
        hear(&mut engine, "a", reported, NOW_MS - 1_000);
        let queued = [queued_of(&tables, "q-1", "late")];
        let placed = place(&mut engine, &queued, 40 * GIB);
        let refused = engine.take_refused();
        let refusal = refused.latest(&host("a"), RefusalKind::MemoryCurve);
        let figures = refusal.map(|(_, refusal)| {
            let offset = refusal.terms.as_ref().map(|terms| terms.offset_ms);
            (refusal.counted, refusal.new, refusal.limit, offset)
        });
        (placed, figures)
    };
    let (placed, refusal) = walk(27 * GIB);
    assert_eq!(placed, Vec::<String>::new());
    let expected = (27 * GIB, 20 * GIB, 40 * GIB, Some(LATE_PEAK_MS));
    assert_eq!(refusal, Some(expected));
    let (placed, refusal) = walk(10 * GIB);
    assert_eq!(placed, ["q-1@a"]);
    assert_eq!(refusal, None);
}
