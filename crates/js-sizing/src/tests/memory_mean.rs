//! The mean charge (`docs/design/memory-host-charge.md`, sections 1 and 3.4): a job's mean row by
//! run over the kept runs that reached its age, with its own report carried ahead by the share of
//! them still running ([`MemoryCurve::mean_charge`]), the flat figure, the plain mean of a key's
//! last 32 memory samples ([`Summaries::mean_memory`]), and the most they measured
//! ([`Summaries::max_memory`]). None has a margin.

use super::*;

/// When the runs of these tests end unless a test says otherwise, and when every profile is read.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// A memory profile that learned each `(points, ended_ms)` as one clean run ending then, in
/// order.
fn class(runs: &[(Vec<u32>, u64)]) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for (points, ended_ms) in runs {
        p.check_and_learn(pts(points), *ended_ms, true);
    }
    p
}

/// `secs` one-second points of `mib`.
fn held(secs: usize, mib: u32) -> Vec<u32> {
    vec![mib; secs]
}

/// The curve of `p` read at `at_ms`, from its first kept run, for a class booked flat at 4 GiB.
fn curve_at(p: &Profile, at_ms: u64) -> MemoryCurve {
    MemoryCurve::from_first_run((p, &TailSpans::default()), 4 * GIB, at_ms).unwrap()
}

/// A row given as runs of slots, `(slots, bytes)` each, in order, with 0 from there to the last
/// of the [`MEMORY_SLOTS`] slots.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut slots: Vec<u64> = parts
        .iter()
        .flat_map(|&(count, bytes)| std::iter::repeat_n(bytes, count))
        .collect();
    slots.resize(MEMORY_SLOTS, 0);
    slots
}

/// Asserts a class of two kept runs charges their mean by weight, with no margin and not the
/// larger: one run held 4000 MiB for 20 s and ended a half-life before the read, so it weighs
/// half of the other, which held 1000 MiB for 20 s and ended at the read. A new job is charged
/// (4000 / 2 + 1000) / 1.5 = 2000 MiB, exactly, for its first ten slots and nothing after.
/// Catches the 90th percentile (the larger run, 4000 MiB), a margin (`x1.2 + 128 MiB`), and runs
/// counted alike whatever their age (2500 MiB).
#[test]
fn two_kept_runs_are_charged_their_weighted_mean_with_no_margin() {
    let p = class(&[(held(20, 4000), E - HALF_LIFE_MS), (held(20, 1000), E)]);
    let c = curve_at(&p, E);
    assert_eq!(c.mean_charge(0, None), Some(row(&[(10, 2000 * MIB)])));
}

/// Asserts the population: two runs of 1200 MiB last 10 s and two last 40 s. A new job is charged
/// 1200 MiB for its first five slots, then 600 MiB (the two runs that had ended count 0) until
/// 40 s, then nothing; a job 20 s old, which the short runs did not reach, is charged the long
/// runs' 1200 MiB until they end, 20 s on, and nothing after. Catches a run that ended left out of
/// the mean (1200 MiB from 10 s), a run that did not reach the job's age counted in it (600 MiB
/// for the older job), and a charge kept after every run ended.
#[test]
fn an_ended_run_counts_nothing_and_a_run_short_of_the_job_s_age_is_left_out() {
    let (short, long) = ((held(10, 1200), E), (held(40, 1200), E));
    let p = class(&[short.clone(), short, long.clone(), long]);
    let c = curve_at(&p, E);
    let young = row(&[(5, 1200 * MIB), (15, 600 * MIB)]);
    assert_eq!(c.mean_charge(0, None), Some(young));
    assert_eq!(c.mean_charge(20_000, None), Some(row(&[(10, 1200 * MIB)])));
}

/// Asserts a slot ahead that covers two slots of the job's age takes their mean: runs hold 1000
/// MiB for 10 s, then 3000 MiB for 10 s. A job 1 s old is between two slots of its age at every
/// slot ahead: 1000 MiB for four slots, 2000 MiB where it crosses from the low part to the high,
/// 3000 MiB for four slots, then 1500 MiB where it crosses past the runs' end, and nothing after.
/// Catches the largest of the ages a slot covers (3000 MiB at the fifth slot, and at the tenth).
#[test]
fn a_slot_that_covers_two_ages_takes_their_mean() {
    let p = class(&[([held(10, 1000), held(10, 3000)].concat(), E)]);
    let c = curve_at(&p, E);
    let expected = row(&[
        (4, 1000 * MIB),
        (1, 2000 * MIB),
        (4, 3000 * MIB),
        (1, 1500 * MIB),
    ]);
    assert_eq!(c.mean_charge(1_000, None), Some(expected));
}

/// Asserts a job's report is carried ahead by the share of its class's runs still running: two
/// runs of 1 GiB, one of 20 s and one of 60 s, weigh alike. A job 10 s old that reports 3 GiB is
/// charged 3 GiB while both runs run, 1.5 GiB (half the weight) from 20 s, when the short run had
/// ended and the mean row is 512 MiB, and nothing from 60 s, when both had. A report below the mean
/// row leaves the row. Catches a report charged at every slot ahead (3 GiB after every run ended),
/// a report not carried at all (the 1 GiB mean row at the first slot), and a report not lowered
/// as runs end.
#[test]
fn a_report_is_carried_ahead_by_the_share_of_runs_still_running() {
    let p = class(&[(held(20, 1024), E), (held(60, 1024), E)]);
    let c = curve_at(&p, E);
    let carried = row(&[(5, 3 * GIB), (20, 3 * GIB / 2)]);
    assert_eq!(c.mean_charge(10_000, Some(3 * GIB)), Some(carried));
    let mean = row(&[(5, GIB), (20, GIB / 2)]);
    assert_eq!(c.mean_charge(10_000, Some(100 * MIB)), Some(mean.clone()));
    assert_eq!(c.mean_charge(10_000, None), Some(mean));
}

/// Asserts a job that has outlived every kept run of its class has no mean row: runs of 60 s, a
/// job 70 s old. The caller then charges what it reports, or its flat figure. Catches a job past
/// its runs charged nothing.
#[test]
fn a_job_past_every_kept_run_has_no_mean_row() {
    let p = class(&[(held(60, 1024), E)]);
    let c = curve_at(&p, E);
    assert_eq!(c.mean_charge(70_000, Some(GIB)), None);
}

/// Asserts runs too old to weigh anything still count, alike: runs of 1000 and 3000 MiB ended 40
/// half-lives before the read, when every weight is 0; a new job is charged their plain mean,
/// 2000 MiB, while they ran. Catches a class whose runs are all old charged nothing (or a division
/// by a total weight of 0).
#[test]
fn runs_too_old_to_weigh_anything_count_alike() {
    let p = class(&[(held(10, 1000), E), (held(10, 3000), E)]);
    let c = curve_at(&p, E + 40 * HALF_LIFE_MS);
    assert_eq!(c.mean_charge(0, None), Some(row(&[(5, 2000 * MIB)])));
}

/// Asserts a run past 128 s is charged in its tail by what it held in each span: runs hold 1000
/// MiB to 128 s and 2000 MiB to 160 s; a job 130 s old is charged their 2000 MiB for the 15 slots
/// to the span's end, 30 s on, and nothing from the next span, which no run reached. Catches a
/// tail read from the start slots.
#[test]
fn a_job_in_its_tail_is_charged_what_the_runs_held_in_its_span() {
    let p = class(&[([held(128, 1000), held(32, 2000)].concat(), E)]);
    let c = curve_at(&p, E);
    assert_eq!(c.mean_charge(130_000, None), Some(row(&[(15, 2000 * MIB)])));
}

/// The history of `runs`, each a success of the key that peaked at its bytes, fed once on [`DAY`]
/// in order.
fn fed(runs: &[(Key, u64)]) -> Summaries {
    let mut s = Summaries::default();
    for (key, peak) in runs {
        feed(&mut s, key, &success(*peak), 1);
    }
    s
}

/// Asserts the flat figure is the plain mean of the key's last 32 memory samples, with no margin,
/// step or least booking: peaks of 1, 2 and 6 GiB give 3 GiB; 100 MiB alone gives 100 MiB (the
/// least booking is 1 GiB); with no sample there is none. Catches the 95th percentile (6 GiB),
/// the median (2 GiB), and a margin, step or least booking.
#[test]
fn the_flat_figure_is_the_mean_of_the_ring() {
    let k = linux(1);
    let s = fed(&[(k.clone(), GIB), (k.clone(), 2 * GIB), (k.clone(), 6 * GIB)]);
    assert_eq!(s.mean_memory(&k, DAY), Some(3 * GIB));
    let small = fed(&[(k.clone(), 100 * MIB)]);
    assert_eq!(small.mean_memory(&k, DAY), Some(100 * MIB));
    assert_eq!(Summaries::default().mean_memory(&k, DAY), None);
}

/// Asserts the ring holds the last 32 samples: 32 samples of 8 GiB, then 32 of 1 GiB, give 1 GiB.
/// Catches a mean over every sample seen (4.5 GiB).
#[test]
fn the_flat_figure_reads_the_last_32_samples() {
    let k = linux(1);
    let mut s = Summaries::default();
    feed(&mut s, &k, &success(8 * GIB), 32);
    feed(&mut s, &k, &success(GIB), 32);
    assert_eq!(s.mean_memory(&k, DAY), Some(GIB));
}

/// Asserts the level read: a key with a configuration reads its own samples first (L1), and one
/// without reads the samples of every configuration (L2). Configuration 1 peaks at 1 GiB and
/// configuration 2 at 3 GiB: `linux(1)` is charged 1 GiB, `linux(2)` 3 GiB, and the key with no
/// configuration their mean, 2 GiB. Catches the larger of the levels (3 GiB for `linux(1)`).
#[test]
fn the_flat_figure_reads_the_first_level_that_holds_a_sample() {
    let s = fed(&[(linux(1), GIB), (linux(2), 3 * GIB)]);
    assert_eq!(s.mean_memory(&linux(1), DAY), Some(GIB));
    assert_eq!(s.mean_memory(&linux(2), DAY), Some(3 * GIB));
    let l2 = key(Basis::Cgroup, None);
    assert_eq!(s.mean_memory(&l2, DAY), Some(2 * GIB));
}

/// Asserts the most a key's runs measured is the largest of its last 32 memory samples, with no
/// margin, step or least booking: peaks of 1, 2 and 6 GiB give 6 GiB; 100 MiB alone gives 100 MiB
/// (the least booking is 1 GiB); with no sample there is none. Catches the mean (3 GiB), the 95th
/// percentile's booking with its margin (`peak_memory`), and a step or least booking.
#[test]
fn the_most_measured_is_the_largest_sample_of_the_ring() {
    let k = linux(1);
    let s = fed(&[(k.clone(), GIB), (k.clone(), 6 * GIB), (k.clone(), 2 * GIB)]);
    assert_eq!(s.max_memory(&k, DAY), Some(6 * GIB));
    let small = fed(&[(k.clone(), 100 * MIB)]);
    assert_eq!(small.max_memory(&k, DAY), Some(100 * MIB));
    assert_eq!(Summaries::default().max_memory(&k, DAY), None);
}

/// Asserts the most measured reads the last 32 samples and the first level that holds one: 32
/// samples of 8 GiB, then 32 of 1 GiB, give 1 GiB; configuration 1 peaking at 1 GiB and 2 at 3 GiB
/// give `linux(1)` 1 GiB and the key with no configuration 3 GiB. Catches the largest sample ever
/// seen (8 GiB) and the larger of the levels (3 GiB for `linux(1)`).
#[test]
fn the_most_measured_reads_the_last_32_samples_of_the_first_level() {
    let k = linux(1);
    let mut s = Summaries::default();
    feed(&mut s, &k, &success(8 * GIB), 32);
    feed(&mut s, &k, &success(GIB), 32);
    assert_eq!(s.max_memory(&k, DAY), Some(GIB));
    let levels = fed(&[(linux(1), GIB), (linux(2), 3 * GIB)]);
    assert_eq!(levels.max_memory(&linux(1), DAY), Some(GIB));
    assert_eq!(
        levels.max_memory(&key(Basis::Cgroup, None), DAY),
        Some(3 * GIB)
    );
}
