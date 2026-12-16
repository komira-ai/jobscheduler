//! The remaining charge (`docs/design/memory-host-charge.md`, section 1): what a job already on a
//! host is charged at each slot ahead over the rest of its life, second by second: at each age the
//! slot covers, the mean by run of what the kept runs that reached its age and were still running
//! at that age held there, the largest of those ages, with its own report carried ahead by the
//! share of those runs still running ([`MemoryCurve::remaining_charge`]). It has no margin.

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

/// A row given as runs of slots, `(slots, MiB)` each, in order, with 0 from there to the last of
/// the [`MEMORY_SLOTS`] slots.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut slots: Vec<u64> = parts
        .iter()
        .flat_map(|&(count, mib)| std::iter::repeat_n(mib * MIB, count))
        .collect();
    slots.resize(MEMORY_SLOTS, 0);
    slots
}

/// Asserts a run that grows until it ends is charged at each slot what it holds at that age, its
/// peak only at the slots it holds it: one run holds 1000 MiB for 10 s, then 3000 MiB for 10 s. A
/// job just placed is charged 1000 MiB for five slots and 3000 MiB for five, as the mean row.
/// Catches a run's later peak charged at every slot before it (3000 MiB at all ten), which sums
/// the peaks of jobs on a host that never hold them together.
#[test]
fn a_run_that_grows_is_charged_its_peak_only_where_it_reaches_it() {
    let p = class(&[([held(10, 1000), held(10, 3000)].concat(), E)]);
    let c = curve_at(&p, E);
    let growing = row(&[(5, 1000), (5, 3000)]);
    assert_eq!(c.remaining_charge(0, None), Some(growing.clone()));
    assert_eq!(c.mean_charge(0, None), Some(growing));
}

/// Asserts a run past its peak is charged only what it still holds from each slot on, so the row
/// falls with it: one run holds 3000 MiB for 10 s, then 1000 MiB for 10 s, and a job just placed
/// is charged 3000 MiB for five slots and 1000 MiB for five. Catches a run's whole peak charged
/// at every slot of its life (3000 MiB at all ten).
#[test]
fn a_run_past_its_peak_is_charged_what_it_still_holds() {
    let p = class(&[([held(10, 3000), held(10, 1000)].concat(), E)]);
    let c = curve_at(&p, E);
    let falling = row(&[(5, 3000), (5, 1000)]);
    assert_eq!(c.remaining_charge(0, None), Some(falling));
}

/// Asserts runs that ended do not lower what the runs still running hold: two runs hold 1000 MiB
/// for 10 s; two hold 1000 MiB for 10 s, then 4000 MiB to their 40th second. A job just placed is
/// charged 1000 MiB at its first five slots, what all four held, then 4000 MiB, what the two still
/// running held, to the long runs' end, and nothing after. The mean row, counting the ended runs
/// as 0, charges 2000 MiB from 10 s. Catches an ended run counted as holding nothing beside the
/// runs still running (the mean row's 2000 MiB), the long runs' growth charged before they make it
/// (2500 MiB at the first five slots), and a charge kept after every run ended.
#[test]
fn ended_runs_do_not_lower_what_the_runs_still_running_hold() {
    let short = (held(10, 1000), E);
    let long = ([held(10, 1000), held(30, 4000)].concat(), E);
    let p = class(&[short.clone(), short, long.clone(), long]);
    let c = curve_at(&p, E);
    let charged = row(&[(5, 1000), (15, 4000)]);
    assert_eq!(c.remaining_charge(0, None), Some(charged));
    assert_eq!(c.mean_charge(0, None), Some(row(&[(5, 1000), (15, 2000)])));
}

/// Asserts a job's report is carried ahead by the share of its class's runs still running, as in
/// the mean charge: two runs of 1024 MiB, one of 20 s and one of 60 s. A job 10 s old that
/// reports 3 GiB is charged 3 GiB while both run, 1.5 GiB from 20 s and nothing from 60 s; a
/// report below what the runs still running hold leaves their figure, 1024 MiB to 60 s. Catches a
/// report charged at every slot ahead and one not carried at all.
#[test]
fn a_report_is_carried_ahead_by_the_share_of_runs_still_running() {
    let p = class(&[(held(20, 1024), E), (held(60, 1024), E)]);
    let c = curve_at(&p, E);
    let carried = row(&[(5, 3072), (20, 1536)]);
    assert_eq!(c.remaining_charge(10_000, Some(3 * GIB)), Some(carried));
    let most = row(&[(25, 1024)]);
    assert_eq!(c.remaining_charge(10_000, Some(100 * MIB)), Some(most));
}

/// Asserts a job that has outlived every kept run of its class has no remaining row: runs of 60
/// s, a job 70 s old. The caller then charges what it reports, or its flat figure. Catches a job
/// past its runs charged nothing.
#[test]
fn a_job_past_every_kept_run_has_no_remaining_row() {
    let p = class(&[(held(60, 1024), E)]);
    let c = curve_at(&p, E);
    assert_eq!(c.remaining_charge(70_000, Some(GIB)), None);
}

/// Asserts runs count by their weight: one run that grows from 1000 to 4000 MiB at 4 s ended a
/// half-life before the read and weighs half of one that holds 1000 MiB throughout and ended at
/// the read; a job just placed is charged 1000 MiB at its first two slots and
/// (4000 / 2 + 1000) / 1.5 = 2000 MiB at the next three. Catches runs counted alike whatever
/// their age (2500 MiB).
#[test]
fn runs_count_by_their_weight() {
    let grows = ([held(4, 1000), held(6, 4000)].concat(), E - HALF_LIFE_MS);
    let p = class(&[grows, (held(10, 1000), E)]);
    let c = curve_at(&p, E);
    let charged = row(&[(2, 1000), (3, 2000)]);
    assert_eq!(c.remaining_charge(0, None), Some(charged));
}

/// Asserts runs too old to weigh anything still count, alike: a run that grows to 3000 MiB at 4 s
/// and one that holds 1000 MiB, ended 40 half-lives before the read, when every weight is 0; a job
/// just placed is charged their plain mean while they ran, 1000 MiB at its first two slots and
/// 2000 MiB at the next three. Catches a class whose runs are all old charged nothing (or a
/// division by a total weight of 0).
#[test]
fn runs_too_old_to_weigh_anything_count_alike() {
    let grows = [held(4, 1000), held(6, 3000)].concat();
    let p = class(&[(grows, E), (held(10, 1000), E)]);
    let c = curve_at(&p, E + 40 * HALF_LIFE_MS);
    let charged = row(&[(2, 1000), (3, 2000)]);
    assert_eq!(c.remaining_charge(0, None), Some(charged));
}

/// Asserts the growth a run makes after its 128th second is charged at the span it is made in: a
/// run holds 1000 MiB to 128 s and 2000 MiB to 160 s. A job just placed is charged 1000 MiB at the
/// 64 start slots, 2000 MiB at the span after them, and nothing from the next span, which no run
/// reached, as the mean row. Catches a row read from the start slots alone, and the tail's growth
/// charged at the start slots.
#[test]
fn growth_in_the_tail_is_charged_at_its_span() {
    let p = class(&[([held(128, 1000), held(32, 2000)].concat(), E)]);
    let c = curve_at(&p, E);
    let instant = row(&[(64, 1000), (1, 2000)]);
    assert_eq!(c.remaining_charge(0, None), Some(instant.clone()));
    assert_eq!(c.mean_charge(0, None), Some(instant));
}

/// Asserts a slot that covers two ages of a job charges the larger of what the runs held at them:
/// one run holds 1000 MiB for 2 s, then 3000 MiB to its 10th second. A job 1 s old is charged
/// 3000 MiB at its first slot ahead, which covers its ages 1 s to 3 s, and to the run's end; the
/// mean row takes the mean of the two ages there, 2000 MiB, and 1500 MiB at its fifth slot, half
/// of which is past the run's end. Catches a slot charged the mean of its ages, below the most the
/// job holds within it.
#[test]
fn a_slot_over_two_ages_charges_the_larger() {
    let p = class(&[([held(2, 1000), held(8, 3000)].concat(), E)]);
    let c = curve_at(&p, E);
    assert_eq!(c.remaining_charge(1_000, None), Some(row(&[(5, 3000)])));
    let mean = row(&[(1, 2000), (3, 3000), (1, 1500)]);
    assert_eq!(c.mean_charge(1_000, None), Some(mean));
}
