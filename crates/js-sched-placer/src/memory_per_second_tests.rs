//! A host's jobs summed second by second over the rest of their lives, under
//! `--placement-curves on` (`memory_sum`, `docs/design/memory-host-charge.md`, section 1): each
//! job on a host is its class's curve at the age it will be there, and the host's sum adds them
//! offset by offset, so compiles whose peaks come at different times are counted each at its own
//! time.
//!
//! The rig is the farm's, as the job service's ended runs recorded it: a host that books 219,119
//! MiB, whose reading shows 13,486 MiB beyond what its jobs hold, and two classes of Mojo
//! compiles each taught the series of its own runs, a point every 16 s:
//! - `so`, the compile of one readme test: three runs of 1,152 to 1,248 s that hold about
//!   5.8 GiB for most of their lives and rise to 9.5 to 10.1 GiB in their last three minutes;
//! - `bench`, the compile of a benchmark's runner: two runs of 1,040 and 1,088 s of the same
//!   shape.
//!
//! Compiles of `so` run on the host, placed 50 s apart (50 s to 17.5 minutes old), each holding
//! what the run it follows held at its age, the runs taken in turn. A compile of `bench` waits.
//! No two of the compiles reach their late peaks together, so the host's sum at each offset is
//! the sum of what each holds at its own age there, and the waiting compile is placed while that
//! sum and its own curve fit, and refused only where they do not.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};

use super::super::Engine;
use super::tests::{
    Refused, charge, hear, memory_refusal_at, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: its schedulable memory, as the farm's hosts booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows beyond what its jobs hold, as the job service recorded it on the
/// host the waiting compile was refused on.
const RESIDUAL_MIB: u64 = 13_486;

/// The seconds of a point of the farm's memory series.
const EVERY: u32 = 16;

/// What each job of `so` on `a` books flat.
const FLAT: u64 = 16 * GIB;

/// The runs of `so`, in MiB, as the job service recorded them.
const SO_A: [u32; 78] = [
    753, 1377, 1440, 3649, 3655, 3706, 3719, 3908, 4919, 5160, 4965, 4970, 4970, 4969, 4970, 4970,
    4970, 4969, 4970, 4969, 4970, 4970, 4970, 5484, 5497, 5059, 5063, 5021, 5020, 5068, 5339, 5552,
    5572, 5574, 5630, 5664, 5682, 5683, 5695, 5703, 5706, 5728, 5731, 5743, 5730, 5731, 5743, 5750,
    5778, 5786, 5795, 5795, 5801, 5839, 5840, 5840, 5840, 5839, 5862, 5850, 5850, 5850, 5883, 6363,
    7049, 6945, 7081, 7270, 7393, 7580, 7764, 7948, 8062, 8558, 9065, 10_364, 8872, 6,
];
const SO_B: [u32; 76] = [
    779, 868, 1470, 3735, 3735, 3772, 3784, 4041, 5074, 5246, 5049, 5055, 5055, 5055, 5055, 5055,
    5055, 5569, 5569, 5078, 5075, 5189, 5581, 5639, 5649, 5724, 5755, 5767, 5780, 5791, 5824, 5827,
    5829, 5829, 5829, 5832, 5835, 5860, 5872, 5871, 5890, 5892, 5893, 5929, 5929, 5929, 5931, 5931,
    5932, 5950, 5918, 5917, 5917, 5917, 5917, 5931, 6401, 7372, 7588, 7588, 7485, 7485, 7485, 7485,
    7485, 7486, 7485, 7496, 7643, 7694, 8192, 8581, 9315, 9962, 8757, 8694,
];
const SO_C: [u32; 72] = [
    763, 894, 1371, 1446, 2529, 3681, 3682, 3688, 3769, 3787, 4044, 4985, 5217, 5020, 5026, 5026,
    5026, 5026, 5026, 5026, 5540, 5102, 5050, 5049, 5177, 5538, 5588, 5600, 5666, 5700, 5701, 5714,
    5722, 5756, 5761, 5763, 5764, 5764, 5768, 5788, 5799, 5802, 5823, 5826, 5839, 5862, 5862, 5862,
    5862, 5862, 5874, 5865, 5865, 5865, 5865, 6097, 7040, 7297, 7210, 7210, 7210, 7210, 7210, 7210,
    7252, 7375, 7499, 7977, 8358, 9151, 9765, 8459,
];

/// The runs of `bench`, in MiB, as the job service recorded them.
const BENCH_A: [u32; 65] = [
    708, 1109, 1715, 2874, 3653, 3654, 3729, 3749, 3754, 4109, 5204, 5369, 5295, 5550, 5929, 6124,
    6803, 5977, 5983, 6278, 6475, 6476, 6478, 6478, 6480, 6478, 6477, 6477, 6478, 6477, 6477, 6477,
    6477, 6477, 6477, 6478, 6478, 6477, 6478, 6478, 6477, 6478, 6478, 6478, 6478, 6477, 6478, 7068,
    7798, 7789, 7790, 7790, 7790, 7789, 7789, 7789, 7881, 8010, 8158, 8523, 8809, 10_353, 9930,
    8854, 2,
];
const BENCH_B: [u32; 68] = [
    699, 851, 1402, 2429, 3319, 3323, 3474, 3517, 3521, 3875, 4928, 5238, 5017, 5020, 5020, 5021,
    5020, 5020, 5546, 5096, 5052, 5047, 5048, 5192, 5457, 5472, 5507, 5535, 5545, 5554, 5568, 5581,
    5584, 5599, 5604, 5628, 5632, 5647, 5649, 5663, 5665, 5684, 5694, 5699, 5699, 5699, 5710, 5710,
    5710, 5710, 5955, 6529, 6545, 6512, 6602, 6719, 6841, 6949, 7090, 7215, 7330, 7470, 7615, 8225,
    8542, 9920, 8482, 8436,
];

/// The runs of `so`, in the order the compiles on `a` follow them.
const SO: [&[u32]; 3] = [&SO_A, &SO_B, &SO_C];

/// The runs of `bench`.
const BENCH: [&[u32]; 2] = [&BENCH_A, &BENCH_B];

/// What a compile following `run` holds `age_s` seconds old, in MiB; 0 once the run has ended.
fn held(run: &[u32], age_s: u64) -> u64 {
    let point = usize::try_from(age_s / u64::from(EVERY)).unwrap();
    run.get(point).map_or(0, |mib| u64::from(*mib))
}

/// Teaches the engine's history `so` and `bench` their runs.
fn teach(engine: &mut Engine, tables: &Tables) {
    let runs = [("so", &SO[..]), ("bench", &BENCH[..])];
    for (class, series) in runs {
        for (n, points) in series.iter().enumerate() {
            let id = format!("{class}-{n}");
            let job = memory_run_at(tables, (&id, class), (EVERY, points));
            assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
        }
    }
}

/// The ages of `count` compiles on `a` at [`NOW_MS`], in seconds: placed `apart` seconds apart,
/// the youngest `apart` seconds old.
fn ages(count: u64, apart: u64) -> Vec<u64> {
    (1..=count).map(|n| apart * n).collect()
}

/// Host `a`, whose memory the walk judges by its charge, with compiles of `so` of `ages` running
/// on it, the `n`th following run `n % 3` of the class and reporting what it held at its age, and
/// the reading of `a` showing [`RESIDUAL_MIB`] beside them, both heard 1 s before [`NOW_MS`]; and
/// one compile of `bench` queued.
struct Host {
    engine: Engine,
    booked: Vec<(&'static str, Booked)>,
    queued: JobRecord,
}

impl Host {
    fn new(ages: &[u64]) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "so");
        let mut booked = Vec::new();
        let mut reports = BTreeMap::new();
        for (n, age_s) in ages.iter().enumerate() {
            let name = format!("so-on-a-{n:02}");
            let age_ms = Some(age_s * 1_000);
            booked.push((
                "a",
                running(&mut engine, ("a", &name), (Some(&model), FLAT), age_ms),
            ));
            reports.insert(name, held(SO[n % 3], *age_s) * MIB);
        }
        let used = reports.values().sum::<u64>() + RESIDUAL_MIB * MIB;
        hear(&mut engine, "a", (1, used), NOW_MS - 1_000);
        engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
        let queued = queued_of(&tables, "bench-next", "bench");
        Self {
            engine,
            booked,
            queued,
        }
    }

    /// Walks the queued compile over `a` at [`NOW_MS`]: where it was placed, and the
    /// `memory-curve` refusal of `a`.
    fn walk(&mut self) -> (Vec<String>, Refused) {
        let open = open_of(&[("a", Some(ROOM))]);
        let queued = [self.queued.clone()];
        let decided = walk(&mut self.engine, &queued, &open, &self.booked, NOW_MS);
        (
            placed_on(&decided),
            memory_refusal_at(&mut self.engine, "a"),
        )
    }
}

/// What the compiles of `ages` (in seconds), each following its run of `so`, and a compile of
/// `bench` started now following `bench`, hold together at their fullest from now to their ends,
/// in MiB, with the host's residual beside them.
fn fullest(ages: &[u64], bench: &[u32]) -> u64 {
    let at = |t: u64| {
        let so = ages.iter().enumerate();
        let so: u64 = so.map(|(n, age)| held(SO[n % 3], age + t)).sum();
        so + held(bench, t)
    };
    (0..2_000).map(at).max().unwrap() + RESIDUAL_MIB
}

/// Asserts the rig: 21 compiles of `so`, 50 s to 17.5 minutes old, hold 116,735 MiB now, so the
/// reading shows 130,221 MiB; the most each still holds from now to its end sums to 210,637 MiB,
/// but they never hold that together: with a compile of `bench` started now, the host holds at
/// most 145,756 MiB (following `bench`'s first run) or 145,226 MiB (its second), well within the
/// 219,119 MiB it books. Catches a rig whose numbers are not the ones the tests here reason from.
#[test]
fn twenty_one_compiles_never_hold_their_late_peaks_together() {
    let ages = ages(21, 50);
    let now: u64 = ages
        .iter()
        .enumerate()
        .map(|(n, age)| held(SO[n % 3], *age))
        .sum();
    assert_eq!((now, now + RESIDUAL_MIB), (116_735, 130_221));
    let still = |(n, age): (usize, &u64)| {
        let from = usize::try_from(age / u64::from(EVERY)).unwrap();
        let rest = SO[n % 3].get(from..).unwrap_or_default();
        u64::from(rest.iter().copied().max().unwrap_or(0))
    };
    let peaks: u64 = ages.iter().enumerate().map(still).sum();
    assert_eq!(peaks, 210_637);
    let fullest = [fullest(&ages, &BENCH_A), fullest(&ages, &BENCH_B)];
    assert_eq!(fullest, [145_756, 145_226]);
    assert!(fullest.iter().all(|mib| mib * MIB < ROOM));
}

/// Asserts a compile is placed beside compiles whose peaks come at different times, and that the
/// sum it is placed by covers what the host then holds: each of the 21 compiles is its class's
/// curve at the age it will be at each offset, and at least what it reports until its curve ends,
/// and the host term what the reading shows beyond the reports, so the sum at offset 0 is the
/// larger of each compile's curve and its report (11 of the 21 report more than their curve,
/// which is the mean of the class's runs and not one run's figure), 125,840,304,811 bytes, with
/// the residual's 13,486 MiB and the waiting compile's own 703.5 MiB at offset 0:
/// 140,719,073,963 bytes, 3,434,785,451 bytes above the reading and that compile. The waiting
/// compile's own curve fits beside them at every point, so the host's sum with it never goes above
/// the 219,119 MiB it books. Before, each was charged at slot 0 the most its class's runs still
/// held from its age to their ends, 224,123 MiB with the residual there, and the compile was
/// refused as `memory-curve` at slot 0. Catches a running job's later peak charged at every offset
/// before it, which counts the peaks of jobs that never hold them together, and a report lower
/// than the curve that lowers a term (the sum at offset 0 would be the reading's 130,924.5 MiB).
#[test]
fn a_compile_is_placed_beside_compiles_whose_peaks_come_at_different_times() {
    let ages = ages(21, 50);
    let mut a = Host::new(&ages);
    let (placed, refused) = a.walk();
    assert_eq!((placed, refused), (vec!["bench-next@a".to_owned()], None));
    let charged = charge(&a.engine, "a").unwrap();
    let now = |(n, age): (usize, &u64)| largest_mean(&SO, *age).max(held(SO[n % 3], *age) * MIB);
    let jobs: u64 = ages.iter().enumerate().map(now).sum();
    assert_eq!(jobs, 125_840_304_811);
    let beside = jobs + RESIDUAL_MIB * MIB + largest_mean(&BENCH, 0);
    assert_eq!(charged.total_at(0), beside);
    assert_eq!(charged.total_at(0), 140_719_073_963);
    assert!(charged.peak().total <= ROOM);
}

/// Asserts the boundary on the same compiles placed closer: 30 of them, 35 s apart (35 s to 17.5
/// minutes old), leave room for the waiting compile at every offset, so it is placed, and the sum
/// with it is within the memory the host books. Catches a sum that refuses every compile beside a
/// host full of others.
#[test]
fn thirty_compiles_leave_room_for_it_at_every_offset() {
    let mut a = Host::new(&ages(30, 35));
    let (placed, refused) = a.walk();
    assert_eq!((placed, refused), (vec!["bench-next@a".to_owned()], None));
    let charged = charge(&a.engine, "a").unwrap();
    assert!(charged.peak().total <= ROOM);
}

/// A class's figure `age_s` seconds into its runs, in bytes: the largest, over the lengths the
/// `runs` reach past that age, of the mean of what the runs at least that long held there (the runs
/// weigh alike), each mean rounded to the nearest byte, half up.
fn largest_mean(runs: &[&[u32]], age_s: u64) -> u64 {
    let point = usize::try_from(age_s / u64::from(EVERY)).unwrap();
    let mut longest_first = runs.to_vec();
    longest_first.sort_by_key(|run| std::cmp::Reverse(run.len()));
    let (mut sum, mut count, mut most) = (0, 0, 0);
    for mib in longest_first.iter().map_while(|run| run.get(point)) {
        sum += u64::from(*mib) * MIB;
        count += 1;
        most = most.max((2 * sum + count) / (2 * count));
    }
    most
}

/// What the compiles of `ages` (in seconds), each its class's curve at its own age, hold `t`
/// seconds ahead, in bytes: each holds the largest, over the runs of `so` that reach its age then,
/// of the mean of the runs at least that long, so a run that has ended no longer counts but the
/// longer runs it was shorter than do. The readings' correction has faded by then (beyond 62 s). A
/// compile holds at least what it reported (what the run it follows held at its age) for as long
/// as its curve runs: where the largest mean is below that figure, the figure, and 0 once the curve
/// has ended.
fn held_ahead(ages: &[u64], t: u64) -> u64 {
    let ahead = |(n, age): (usize, &u64)| {
        let curve = largest_mean(&SO, age + t);
        if curve > 0 {
            curve.max(held(SO[n % 3], *age) * MIB)
        } else {
            0
        }
    };
    ages.iter().enumerate().map(ahead).sum()
}

/// Where a compile of `bench` started now first does not fit beside the compiles of `ages` at
/// [`ROOM`], by the model of the sum: its curve is a point of 16 s each, the largest mean of the
/// runs of `bench` at least as long as one of them there. The first point whose figure above 0 is
/// over the room beside the largest the compiles hold over it is the one: the figure the compiles
/// hold there, the point's figure and the first offset, in milliseconds, at which they hold it.
fn first_point_over(ages: &[u64]) -> (u64, u64, u64) {
    let every = u64::from(EVERY);
    let figure = |from: u64| largest_mean(&BENCH, from);
    let largest = |from: u64| {
        let totals = (from..from + every).map(|t| (held_ahead(ages, t), t));
        totals.fold((0, from), |best, at| if at.0 > best.0 { at } else { best })
    };
    (0..)
        .map(|point| {
            let from = point * every;
            let ((counted, at), new) = (largest(from), figure(from));
            (counted, new, at * 1_000)
        })
        .find(|(counted, new, _)| *new > 0 && counted + new > ROOM)
        .unwrap()
}

/// Asserts the failure case: 36 of the compiles, 25 s apart (25 s to 15 minutes old), hold about
/// 200,000 MiB now, within the 219,119 MiB the host books, but their curves together reach the room
/// well before their end: their sum, with the waiting compile's own curve, is over it from about
/// 200 s ahead, where the compiles that began first reach their late peaks as the ones that began
/// last reach their middles. So the compile is refused as `memory-curve`, not at offset 0 where it
/// would fit, and the refusal names the sum there, the point's figure and the limit: the point of
/// 192 s to 208 s, whose figure is 5156 MiB (the mean of the two runs of `bench` there), beside the
/// 226,151,454,038 bytes the compiles hold at its largest, 206 s ahead, as the model above sums
/// them, each compile the largest mean of its class's runs at least as long as one of them at its
/// age (the mean of the three runs where all reach it, a longer run alone where it holds more), or
/// what it reported where that is more, as 12 MiB of the sum there is: the refusal's correction.
/// Catches a sum that lets a job past the offset where the jobs on the host, held point by point,
/// fill it, one that refuses at offset 0 for a host that is full only later, and a report that is
/// faded away or left out of the sum past 62 s.
#[test]
fn thirty_six_compiles_leave_no_room_for_it_where_their_sum_fills_the_host() {
    let mut a = Host::new(&ages(36, 25));
    let (placed, refused) = a.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let ((job, counted, new, limit), (offset_ms, correction)) =
        refused.expect("refused as memory-curve");
    assert_eq!((job.as_str(), limit), ("bench-next", ROOM));
    assert_eq!((counted, new, offset_ms), first_point_over(&ages(36, 25)));
    assert_eq!(counted, 226_151_454_038);
    let curves: u64 = ages(36, 25)
        .iter()
        .map(|age| largest_mean(&SO, age + offset_ms / 1_000))
        .sum();
    assert_eq!(correction, i128::from(counted - curves));
    assert_eq!(correction, i128::from(12 * MIB));
}
