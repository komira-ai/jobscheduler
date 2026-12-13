//! The mean charge of `docs/design/memory-host-charge.md`, section 1: what a running job is
//! charged at a slot ahead by the recency-weighted mean of its class's kept runs
//! ([`MemoryCurve::mean_charge_at`]), and the flat figure where a class has no curve, the plain
//! mean of its last 32 memory samples ([`Summaries::mean_memory`]).

use super::*;

/// When the runs of these tests end and when every curve is read.
const E: u64 = 100 * HALF_LIFE_MS;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// A memory profile that learned each `(mib, secs, ended_ms)` as one clean run holding `mib`
/// for `secs` seconds and ending at `ended_ms`, in order.
fn class(runs: &[(u32, usize, u64)]) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for &(mib, secs, ended_ms) in runs {
        p.check_and_learn(pts(&vec![mib; secs]), ended_ms, true);
    }
    p
}

/// The curve of `p` read at `at_ms`, for a class booked flat at 1 GiB (below every figure here,
/// which the mean charge never caps).
fn curve(p: &Profile, at_ms: u64) -> MemoryCurve {
    MemoryCurve::from_first_run((p, &TailSpans::default()), GIB, at_ms).unwrap()
}

/// Asserts the mean charge slot by slot over two runs of equal weight, one holding 1000 MiB for
/// 10 s and one 3000 MiB for 20 s: a new job is charged their mean, 2000 MiB, at slot 0, above
/// the 1 GiB flat booking; at 10 s ahead the short run has ended and counts 0, so the mean is
/// 1500 MiB, and a job that reports 4000 MiB is charged its report carried by the share still
/// running, 2000 MiB; at 20 s ahead both have ended and nothing is charged, whatever the report.
/// A job 1 s old is charged at slot 4 (8 to 10 s ahead, its ages 9 s to 10.999 s) the mean of
/// the two ages that slot covers, 1750 MiB, not the larger age's 2000 MiB, and its report of
/// 4000 MiB by three quarters of the runs still running there, 3000 MiB. Catches a percentile or
/// a largest run in place of the mean, a margin or a flat cap on the mean, an ended run left out
/// of the population instead of counted 0, a slot that takes its largest age, and a report
/// carried past its class's runs.
#[test]
fn the_mean_charge_is_the_weighted_mean_with_ended_runs_at_zero_and_the_report_by_its_share() {
    let p = class(&[(1000, 10, E), (3000, 20, E)]);
    let c = curve(&p, E);
    assert_eq!(c.mean_charge_at(0, 0, 0), Some(2000 * MIB));
    assert_eq!(c.mean_charge_at(0, 0, 5), Some(1500 * MIB));
    assert_eq!(c.mean_charge_at(0, 4000 * MIB, 5), Some(2000 * MIB));
    assert_eq!(c.mean_charge_at(0, 4000 * MIB, 10), Some(0));
    assert_eq!(c.mean_charge_at(1_000, 0, 4), Some(1750 * MIB));
    assert_eq!(c.mean_charge_at(1_000, 4000 * MIB, 4), Some(3000 * MIB));
    assert_eq!(c.mean_charge_at(0, 1000 * MIB, 0), Some(2000 * MIB));
}

/// Asserts the population is the runs that reached the job's own age: a job 12 s old, which only
/// the 20 s run reached, is charged its 3000 MiB, not the mean with the 10 s run's 0; a job 20 s
/// old has outlived every kept run and has no mean charge. Catches a population of every kept
/// run whatever its length, and a job past every run charged 0 or a curve figure.
#[test]
fn the_population_is_the_runs_that_reached_the_jobs_age() {
    let p = class(&[(1000, 10, E), (3000, 20, E)]);
    let c = curve(&p, E);
    assert_eq!(c.mean_charge_at(12_000, 0, 0), Some(3000 * MIB));
    assert_eq!(c.mean_charge_at(20_000, 0, 0), None);
}

/// Asserts the runs weigh by the age of their end: a run of 1000 MiB that ended a half-life
/// before the read weighs half a run of 4000 MiB that ended at it, so the mean is 3000 MiB; read
/// 100 half-lives later every run is too old to weigh and each counts as one, 2500 MiB. Catches
/// runs counted alike whatever their age, and a class whose runs are all old charged nothing.
#[test]
fn runs_weigh_by_the_age_of_their_end_and_count_alike_when_too_old_to_weigh() {
    let p = class(&[(1000, 10, E - HALF_LIFE_MS), (4000, 10, E)]);
    assert_eq!(curve(&p, E).mean_charge_at(0, 0, 0), Some(3000 * MIB));
    let late = E + 100 * HALF_LIFE_MS;
    assert_eq!(curve(&p, late).mean_charge_at(0, 0, 0), Some(2500 * MIB));
}

/// Asserts the flat figure of the mean charge: no sample gives `None`; samples of 1, 2 and
/// 4 GiB give their plain mean, rounded down to the byte, with no margin, round-up or 1 GiB
/// minimum (a 100 MiB key gives 100 MiB); the mean is over the last 32 samples, so 40 samples of
/// 500 MiB followed by 32 of 3 GiB give 3 GiB. Catches a median, a percentile or a margin in
/// place of the mean, and a mean over the whole history.
#[test]
fn the_flat_figure_is_the_plain_mean_of_the_last_32_samples() {
    let mut s = Summaries::default();
    let k = linux(1);
    assert_eq!(s.mean_memory(&k, DAY), None);
    feed(&mut s, &k, &success(GIB), 1);
    feed(&mut s, &k, &success(2 * GIB), 1);
    feed(&mut s, &k, &success(4 * GIB), 1);
    assert_eq!(s.mean_memory(&k, DAY), Some(7 * GIB / 3));
    let mut small = Summaries::default();
    feed(&mut small, &k, &success(100 * MIB), 1);
    assert_eq!(small.mean_memory(&k, DAY), Some(100 * MIB));
    let mut grown = Summaries::default();
    feed(&mut grown, &k, &success(500 * MIB), 40);
    feed(&mut grown, &k, &success(3 * GIB), 32);
    assert_eq!(grown.mean_memory(&k, DAY), Some(3 * GIB));
}

/// Asserts the levels of the flat figure: a key's own level first; an unseen key of the same
/// L2 reads L2, which holds every member's samples; a key without a configuration reads its one
/// level; and a key not seen for longer than `STALE_DAYS` has none. Catches L2 read before the
/// key's own level, and a stale mean kept.
#[test]
fn the_flat_figure_reads_the_first_fresh_level() {
    let mut s = Summaries::default();
    let k = linux(1);
    feed(&mut s, &k, &success(GIB), 1);
    feed(&mut s, &linux(2), &success(3 * GIB), 1);
    assert_eq!(s.mean_memory(&k, DAY), Some(GIB), "its own level first");
    assert_eq!(s.mean_memory(&linux(3), DAY), Some(2 * GIB), "then L2");
    let lone = key(Basis::Cgroup, None);
    let mut t = Summaries::default();
    feed(&mut t, &lone, &success(2 * GIB), 1);
    assert_eq!(t.mean_memory(&lone, DAY), Some(2 * GIB));
    let late = Day(DAY.0 + STALE_DAYS + 1);
    assert_eq!(t.mean_memory(&lone, late), None);
}
