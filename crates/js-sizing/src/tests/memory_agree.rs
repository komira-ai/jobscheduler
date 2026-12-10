//! The per-slot memory shadow and the booking judge one rule: a queued job is booked by the row a
//! job of its class is charged at age 0 ([`MemoryCurve::booking`] against [`MemoryCurve::ahead`]
//! at age 0), and a running job is projected by its row ahead ([`MemoryCurve::charge`] against
//! [`MemoryCurve::ahead`] at its age), whatever the class's runs. Each row the tests expect is
//! read from the runs here, not from the curve.

use super::*;

/// When the runs of these tests end, and when every profile is read: each run weighs the same.
const E: u64 = 10 * HALF_LIFE_MS;

/// The flat memory booking of the class of [`seen`]: above every run's peak with the margin.
const FLAT: u64 = 16 * GIB;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// `secs` seconds as the parts `(seconds, MiB)` in order.
fn series(parts: &[(usize, u32)]) -> Vec<u32> {
    parts
        .iter()
        .flat_map(|&(secs, mib)| std::iter::repeat_n(mib, secs))
        .collect()
}

/// `mib` with the margin of the flat memory booking, in bytes: `bytes + ceil(bytes / 5) +
/// 128 MiB`.
fn margined(mib: u64) -> u64 {
    let bytes = mib * MIB;
    bytes + bytes.div_ceil(5) + 128 * MIB
}

/// A memory profile that learned each series as a clean run ending at `E`, in order.
fn class(runs: &[Vec<u32>]) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for points in runs {
        p.check_and_learn(pts(points), E, true);
    }
    p
}

/// The 64 runs of one test-execution class, as the memory shadow and the booking last disagreed
/// on: two runs hold 1 GiB for a minute and then 10 GiB until their 900th second; eighteen hold
/// 1 GiB for a minute and then 3 GiB until their 140th second; forty-four short ones hold 1 GiB
/// for 10 s and then their peak for 10 to 90 s, five of them peaking from 8 GiB to 10.6 GiB and
/// the rest from 2 GiB to 6 GiB. The large peaks are few by run and many by load: two in twenty
/// of the runs that last past 128 s, and five of the forty-four short ones.
fn seen() -> Vec<Vec<u32>> {
    let mut runs = vec![series(&[(60, 1_024), (840, 10_240)]); 2];
    runs.extend(vec![series(&[(60, 1_024), (80, 3_072)]); 18]);
    let small = (0..39).map(|i| 2_048 + i * 104);
    let peaks = small.chain([8_192, 9_216, 10_240, 10_854, 10_854]);
    for (i, peak) in peaks.enumerate() {
        let secs = 10 + (i % 6) * 16;
        runs.push(series(&[(10, 1_024), (secs, peak)]));
    }
    runs
}

/// The 90th percentile, by nearest rank, of `values`, each one run.
fn p90_by_run(mut values: Vec<u64>) -> u64 {
    values.sort_unstable();
    let rank = (values.len() * 9).div_ceil(10);
    values[rank - 1]
}

/// The seconds of age memory slot `slot` covers, by the layout the charge is judged at: 2 s each
/// for the 64 start slots, then 32 s each, the last from its start on (`None`: no end).
fn seconds_of(slot: usize) -> (usize, Option<usize>) {
    if slot < 64 {
        return (2 * slot, Some(2 * slot + 2));
    }
    let start = 128 + 32 * (slot - 64);
    (start, (slot + 1 < MEMORY_SLOTS).then_some(start + 32))
}

/// The memory slot of an age of `ms` milliseconds, by the same layout.
fn slot_of(ms: u64) -> usize {
    let secs = usize::try_from(ms / 1_000).unwrap();
    if secs < 128 {
        return secs / 2;
    }
    (64 + (secs - 128) / 32).min(MEMORY_SLOTS - 1)
}

/// What `run` held at memory slot `slot` of its age, in MiB: the largest of the slot's seconds
/// that it lasted; `None` when it had ended by then.
fn held_at(run: &[u32], slot: usize) -> Option<u64> {
    let (start, end) = seconds_of(slot);
    let end = end.map_or(run.len(), |end| end.min(run.len()));
    let most = run.get(start..end).and_then(|seconds| seconds.iter().max());
    most.map(|most| u64::from(*most))
}

/// What a job of the class of `runs` booked `flat`, `age_ms` old, is charged at each memory slot
/// ahead: at each, the most over the slots of its age that slot ahead covers of the 90th
/// percentile by run of what the runs that reached its own age held there, a run that had ended
/// holding nothing, with the margin and at most `flat` (0 where the percentile is 0); `flat` at
/// every slot when no run lasted to its own age.
fn row_of(runs: &[Vec<u32>], age_ms: u64, flat: u64) -> Vec<u64> {
    let own = slot_of(age_ms);
    let reached: Vec<&Vec<u32>> = runs
        .iter()
        .filter(|run| held_at(run, own).is_some())
        .collect();
    if reached.is_empty() {
        return vec![flat; MEMORY_SLOTS];
    }
    let at = |slot: usize| {
        let held = reached.iter().map(|run| held_at(run, slot).unwrap_or(0));
        let p90 = p90_by_run(held.collect());
        Some(if p90 == 0 { 0 } else { margined(p90).min(flat) })
    };
    let ahead = |k: usize| {
        let (start, end) = seconds_of(k);
        let from = slot_of(age_ms + 1_000 * start as u64);
        let to = end.map_or(MEMORY_SLOTS - 1, |end| {
            slot_of(age_ms + 1_000 * end as u64 - 1)
        });
        (from..=to).filter_map(at).max().unwrap_or(0)
    };
    (0..MEMORY_SLOTS).map(ahead).collect()
}

/// Asserts that the class's booking is its age-0 row at every slot, each slot the 90th percentile
/// by run of what its runs held there (every slot was reached), both as the per-slot shadow reads
/// the curve (once sixteen runs are scored) and as the booking reads it (from its first kept
/// run); and that the tail slot charges a job at least the 90th percentile of the peaks after
/// 128 s of the twenty runs that lasted past it: 3 GiB, the value eighteen of them held (3814.4
/// MiB with the margin). Catches a booking that weighs each run by its load (seconds x value),
/// which lets the two 900 s runs carry the tail slot at 10 GiB and the large short runs carry
/// the slots of their peaks, and a slot one to three runs reached booked flat.
#[test]
fn the_age0_row_is_the_booking_wherever_a_kept_run_reached_the_slot() {
    let runs = seen();
    let p = class(&runs);
    let expected = row_of(&runs, 0, FLAT);
    let tail_peaks = [vec![10_240; 2], vec![3_072; 18]].concat();
    let tail_p90 = p90_by_run(tail_peaks);
    assert_eq!(tail_p90, 3_072);
    assert_eq!(expected[TAIL_SLOT], margined(tail_p90));
    let shadow = MemoryCurve::of((&p, &TailSpans::default()), FLAT, E).unwrap();
    let booked = MemoryCurve::from_first_run((&p, &TailSpans::default()), FLAT, E).unwrap();
    for curve in [&shadow, &booked] {
        let booking: Vec<u64> = (0..MEMORY_SLOTS).map(|slot| curve.booking(slot)).collect();
        for slot in 0..=TAIL_SLOT {
            assert!(curve.reach(slot) > 0, "slot {slot}");
        }
        for slot in 0..MEMORY_SLOTS {
            assert_eq!(booking[slot], expected[slot], "slot {slot}");
        }
        assert_eq!(curve.ahead(0), expected);
        assert_eq!(curve.reach(TAIL_SLOT), 20);
        assert!(booking[TAIL_SLOT] >= tail_p90 * MIB);
    }
}

/// Asserts the sparse and empty ends: of 26 runs, 24 end at 20 s and two last to 30 s holding
/// 1500 MiB, so the slots from 20 s to 30 s are reached by two runs and the slots after by none;
/// the booking there is what a job at age 0 is charged: nothing, as 24 of the 26 runs (more than
/// nine in ten) had ended by then, and nothing after. Catches a slot fewer than four runs reached
/// booked flat, a booking that charges a new job the two long runs alone, and a slot no run
/// reached booked though a placed job is charged nothing there.
#[test]
fn a_slot_few_or_no_runs_reached_is_booked_as_a_job_at_age_0_is_charged() {
    let base = series(&[(10, 1000), (10, 3000)]);
    let long = series(&[(10, 1000), (10, 3000), (10, 1500)]);
    let runs = [vec![base; 24], vec![long; 2]].concat();
    let curve =
        MemoryCurve::from_first_run((&class(&runs), &TailSpans::default()), 4 * GIB, E).unwrap();
    assert_eq!((curve.reach(12), curve.reach(15)), (2, 0));
    assert_eq!(curve.booking(12), 0);
    assert_eq!(curve.booking(15), 0);
    assert_eq!(curve.booking(TAIL_SLOT), 0);
    let booking: Vec<u64> = (0..MEMORY_SLOTS).map(|slot| curve.booking(slot)).collect();
    assert_eq!(booking, row_of(&runs, 0, 4 * GIB));
    assert_eq!(curve.ahead(0), booking);
}

/// Asserts that a running job of the class is projected at each slot ahead as it is charged there,
/// the 90th percentile by run of what the runs that reached its age held at each age, a run that
/// had ended holding nothing, the most over the ages each slot ahead covers: at every age from its
/// start to 20 s (on a slot's edge and partway into one, where a slot ahead covers two slots of its
/// age), at 100 s (past the short runs), and in its tail at 130 s (the twenty runs past 128 s for
/// the span they share, then nothing, as eighteen of them had ended) and at 950 s (past every run:
/// the flat booking at every slot); its remaining maximum stays the 3 GiB of the runs past 128 s
/// with the margin. Catches a projection by the load-weighted booking of the slot the job will be
/// in, a job's own slot read as the slot it will be in, a job partway into a slot charged its
/// figure there alone, and a job in its tail charged one figure at every slot ahead.
#[test]
fn a_running_job_is_projected_as_its_row_ahead_at_every_slot() {
    let runs = seen();
    let curve = MemoryCurve::of((&class(&runs), &TailSpans::default()), FLAT, E).unwrap();
    let ages = (0..=20_000).step_by(500).chain([100_000, 130_000, 950_000]);
    for age in ages {
        let expected = row_of(&runs, age, FLAT);
        let projected: Vec<u64> = (0..MEMORY_SLOTS).map(|k| curve.charge(age, k)).collect();
        assert_eq!(projected, expected, "age {age}");
        assert_eq!(curve.ahead(age), expected, "age {age}");
    }
    assert_eq!(row_of(&runs, 950_000, FLAT), vec![FLAT; MEMORY_SLOTS]);
    for age in [130_000, 950_000] {
        assert_eq!(curve.remaining_max(age), margined(3_072), "age {age}");
    }
}
