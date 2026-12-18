//! The learned profile of a class of runs: what its runs used over their first two
//! minutes, and on average after that.
//!
//! A [`Profile`] keeps the last [`MAX_RUNS`] runs of one class as compact records. Every
//! statistic is computed from those records when it is asked for, with each run weighted
//! by the age of its end (it halves every [`HALF_LIFE_MS`]). The profile checks each new
//! run against itself before it learns the run, and keeps the last [`CHECK_RUNS`] checks
//! as its self-check window. All arithmetic is integer, so every architecture agrees.

use std::collections::VecDeque;

use crate::class_curve::KeptRun;
use crate::slots::MAX_TAIL_SPANS;
use crate::stored::{Reader, Writer};
use crate::tail_spans::{
    CPU_SPAN_SCALE, TAIL_SPAN_SECS, TAIL_SPANS, TailSpans, fold_to_v1, with_v1_extended,
};

/// A profile slot is this many seconds of a run's age.
pub const SLOT_SECS: u32 = 2;
/// Slots of ages 0 to 128 s.
pub const START_SLOTS: usize = 64;
/// A profile keeps at most its class's last this many runs.
pub const MAX_RUNS: usize = 64;
/// A run's weight halves every 6 h of age, by its end.
pub const HALF_LIFE_MS: u64 = 21_600_000;
/// With fewer kept runs no run is scored: the checks have nothing to measure yet. The class
/// books its curve from its first kept run all the same.
pub const MIN_RUNS: usize = 8;
/// In a run's score a slot that fewer runs reached predicts the level, and in a
/// [`crate::MemoryCurve`] it books the flat memory booking. The CPU curve does not read it: a
/// slot any run reached is booked from the runs that reached it ([`crate::Curve::of`]).
pub const MIN_SLOT_RUNS: usize = 4;
/// The self-check's window of scored runs.
pub const CHECK_RUNS: usize = 16;
/// A class is shaped when the curve's error is at most this per mille of flat's.
pub const FIT_PERMILLE: u64 = 800;
/// A run overran its predicted peak when its peak is more than this per mille of it
/// (1250: more than 25% above).
pub const OVERRUN_PERMILLE: u64 = 1250;
/// The histogram's log-spaced buckets.
pub const BUCKETS: usize = 64;

/// Milliseconds in 24 hours: the longest a run is taken to have lasted.
const DAY_MS: u64 = 86_400_000;
/// A slot's length in seconds.
const SLOT: u64 = SLOT_SECS as u64;
/// Seconds of a run's age that the start slots cover; the tail is what follows.
const START_SECS: u64 = SLOT * START_SLOTS as u64;
/// 1.0 in Q32 fixed point.
const ONE: u64 = 1 << 32;
/// `round(2^32 * 2^(-2^-m))` for `m` = 1 to 6: the factors of a weight's fraction of a
/// half-life, one per bit of the 6-bit fraction, the highest bit first.
const FRACTION: [u128; 6] = [
    3_037_000_500,
    3_611_622_603,
    3_938_502_376,
    4_112_874_773,
    4_202_935_003,
    4_248_701_965,
];

/// How a 2 s slot reduces its seconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Combine {
    /// The mean of the seconds, rounded half up (CPU).
    Mean,
    /// The largest second (memory).
    Max,
}

/// What a profile measures.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unit {
    /// How a slot reduces its seconds.
    pub combine: Combine,
    /// The value of the histogram's highest bucket; larger values count in it too.
    pub top: u32,
}

/// CPU in sixteenths of a core; the histogram tops at 88 cores.
pub const CPU_UNIT: Unit = Unit {
    combine: Combine::Mean,
    top: 1408,
};
/// Memory in MiB; the histogram tops at 1 TiB.
pub const MEMORY_UNIT: Unit = Unit {
    combine: Combine::Max,
    top: 1 << 20,
};

/// A run's series as the learner reads it: points in the unit, `granularity_secs`
/// seconds a point.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RunSeries<'a> {
    /// Seconds one point covers; 0 reads as 1.
    pub granularity_secs: u32,
    /// The points, oldest first.
    pub points: &'a [u32],
    /// The run's wall time in microseconds; it ends the last point.
    pub run_usec: u64,
}

/// What a check found and what was learned.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Checked {
    /// Whether the run was added to the profile.
    pub learned: bool,
    /// Kept runs after the call.
    pub runs: usize,
    /// The run's mean (its total over its seconds), rounded half up.
    pub actual_mean: u32,
    /// The run's largest 2 s slot value (start) or point (tail).
    pub actual_peak: u32,
    /// The level before learning; `None` for an empty profile, or when every kept run is too
    /// old to weigh.
    pub predicted_level: Option<u32>,
    /// The largest `slot_p90` over the start slots the run reached, before learning;
    /// `None` when the run was not scored.
    pub predicted_peak: Option<u32>,
    /// The curve's error in unit-seconds; `None` when not scored (fewer than
    /// [`MIN_RUNS`] kept runs before the run).
    pub curve_error: Option<u64>,
    /// The flat level's error in unit-seconds; `None` when not scored.
    pub flat_error: Option<u64>,
    /// Whether the run's peak overran its predicted peak (see [`OVERRUN_PERMILLE`]); `None`
    /// when the run was not scored, `Some(false)` for a scored run with no predicted peak.
    pub overran: Option<bool>,
    /// The self-check window after the call.
    pub window: Window,
    /// Whether the profile is shaped after the call.
    pub shaped: bool,
}

/// The sum of the last scored runs' errors.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Window {
    /// Scored runs in the window, at most [`CHECK_RUNS`].
    pub runs: usize,
    /// The curve's error over them, in unit-seconds.
    pub curve_error: u64,
    /// The flat level's error over them, in unit-seconds.
    pub flat_error: u64,
}

impl Window {
    /// The curve's error per mille of flat's; `None` when flat's error is 0.
    pub fn fit_permille(self) -> Option<u64> {
        (u128::from(self.curve_error) * 1000)
            .checked_div(u128::from(self.flat_error))
            .map(|q| u64::try_from(q).unwrap_or(u64::MAX))
    }
}

/// A kept run: what the profile needs of it, not the series.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Kept {
    /// When the run ended, in ms since the epoch.
    ended_ms: u64,
    /// The value of each start slot the run reached.
    slots: Vec<u32>,
    /// Seconds of the last slot the run covered (1 or 2); the other slots have 2.
    covered_last: u8,
    /// The sum of the per-second values of the seconds before 128 s.
    start_sum: u64,
    /// The sum of the per-second values from 128 s on.
    tail_sum: u64,
    /// Seconds from 128 s on.
    tail_secs: u64,
    /// The largest point from 128 s on; 0 for a run that ended before.
    tail_peak: u32,
}

impl Kept {
    /// Seconds slot `s` holds of this run.
    fn cover(&self, s: usize) -> u64 {
        if s + 1 == self.slots.len() {
            u64::from(self.covered_last)
        } else {
            SLOT
        }
    }

    /// The run's seconds.
    fn secs(&self) -> u64 {
        let full = self.slots.len().saturating_sub(1) as u64;
        full * SLOT + u64::from(self.covered_last) + self.tail_secs
    }

    /// The sum of the run's per-second values.
    fn total(&self) -> u128 {
        u128::from(self.start_sum) + u128::from(self.tail_sum)
    }
}

/// A run read for checking: the record to keep and what the check needs besides.
struct Parsed {
    kept: Kept,
    /// Each tail span as its seconds in the tail and its value.
    tail_spans: Vec<(u64, u32)>,
    peak: u32,
    secs: u64,
}

/// A class's profile in one unit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Profile {
    unit: Unit,
    runs: VecDeque<Kept>,
    /// Each scored run's curve error, flat error and whether it overran its predicted peak.
    scores: VecDeque<(u64, u64, bool)>,
}

impl Kept {
    /// Writes this run's stored form ([`crate::StoredClass`]).
    fn write(&self, out: &mut Writer) {
        out.varint(self.ended_ms);
        out.len(self.slots.len());
        self.slots
            .iter()
            .for_each(|slot| out.varint(u64::from(*slot)));
        out.varint(u64::from(self.covered_last));
        out.varint(self.start_sum);
        out.varint(self.tail_sum);
        out.varint(self.tail_secs);
        out.varint(u64::from(self.tail_peak));
    }

    /// Reads a run [`Kept::write`] wrote: at most [`START_SLOTS`] slots, the last of them
    /// covering at most [`SLOT`] seconds.
    fn read(input: &mut Reader<'_>) -> Option<Self> {
        let ended_ms = input.varint()?;
        let slots = input.list(START_SLOTS, Reader::u32)?;
        let covered_last = input.u8().filter(|covered| u64::from(*covered) <= SLOT)?;
        Some(Self {
            ended_ms,
            slots,
            covered_last,
            start_sum: input.varint()?,
            tail_sum: input.varint()?,
            tail_secs: input.varint()?,
            tail_peak: input.u32()?,
        })
    }
}

/// Reads one score [`Profile::write`] wrote: the curve's error, the flat level's and whether the
/// run overran.
fn read_score(input: &mut Reader<'_>) -> Option<(u64, u64, bool)> {
    Some((input.varint()?, input.varint()?, input.flag()?))
}

impl Profile {
    /// An empty profile.
    pub fn new(unit: Unit) -> Self {
        Self {
            unit,
            runs: VecDeque::new(),
            scores: VecDeque::new(),
        }
    }

    /// Checks `run`, ended at `ended_ms` (ms since the epoch), against the profile as it
    /// stands, then learns it when `clean`, or when not clean and the run's mean is above
    /// the current level (a run slowed by contention or held at a ceiling may only raise
    /// its class). A series with no point teaches and scores nothing.
    pub fn check_and_learn(&mut self, run: RunSeries<'_>, ended_ms: u64, clean: bool) -> Checked {
        let mut out = Checked {
            learned: false,
            runs: self.runs.len(),
            actual_mean: 0,
            actual_peak: 0,
            predicted_level: None,
            predicted_peak: None,
            curve_error: None,
            flat_error: None,
            overran: None,
            window: self.window(),
            shaped: self.shaped(),
        };
        let Some(parsed) = parse(self.unit, run, ended_ms) else {
            return out;
        };
        let weights = self.weights(ended_ms);
        let level = self.level_with(&weights);
        out.predicted_level = level;
        out.actual_peak = parsed.peak;
        out.actual_mean = ratio(parsed.kept.total(), u128::from(parsed.secs)).unwrap_or(0);
        let scored = self.runs.len() >= MIN_RUNS;
        if let Some((curve, flat, peak)) = scored.then(|| self.score(&parsed, &weights, level)) {
            let overran = peak
                .is_some_and(|p| u64::from(parsed.peak) * 1000 > u64::from(p) * OVERRUN_PERMILLE);
            // The oldest leaves before the newest enters, so the window never holds more than
            // CHECK_RUNS and its buffer never grows past them.
            if self.scores.len() == CHECK_RUNS {
                self.scores.pop_front();
            }
            self.scores.push_back((curve, flat, overran));
            out.curve_error = Some(curve);
            out.flat_error = Some(flat);
            out.predicted_peak = peak;
            out.overran = Some(overran);
        }
        let raises = level.is_some_and(|l| out.actual_mean > l);
        out.learned = clean | raises;
        if out.learned {
            if self.runs.len() == MAX_RUNS {
                self.runs.pop_front();
            }
            self.runs.push_back(parsed.kept);
        }
        out.runs = self.runs.len();
        out.window = self.window();
        out.shaped = self.shaped();
        out
    }

    /// The bytes the profile holds outside itself: the buffers of its kept runs and of its
    /// scores, by their capacity, and each kept run's start slots. A run keeps at most
    /// [`START_SLOTS`] slots and the profile at most [`MAX_RUNS`] runs and [`CHECK_RUNS`]
    /// scores, so this is bounded, and it changes only when the profile learns or scores a run.
    pub fn heap_bytes(&self) -> usize {
        let slots: usize = self
            .runs
            .iter()
            .map(|run| run.slots.capacity() * size_of::<u32>())
            .sum();
        self.runs.capacity() * size_of::<Kept>()
            + slots
            + self.scores.capacity() * size_of::<(u64, u64, bool)>()
    }

    /// Writes the profile's stored form, its unit aside ([`crate::StoredClass`]): its kept runs,
    /// oldest first, and its scores, oldest first.
    pub(crate) fn write(&self, out: &mut Writer) {
        out.len(self.runs.len());
        self.runs.iter().for_each(|run| run.write(out));
        out.len(self.scores.len());
        for (curve, flat, overran) in &self.scores {
            out.varint(*curve);
            out.varint(*flat);
            out.flag(*overran);
        }
    }

    /// Reads a profile in `unit` that [`Profile::write`] wrote: at most [`MAX_RUNS`] runs and
    /// [`CHECK_RUNS`] scores.
    pub(crate) fn read(unit: Unit, input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            unit,
            runs: input.list(MAX_RUNS, Kept::read)?,
            scores: input.list(CHECK_RUNS, read_score)?,
        })
    }

    /// Kept runs.
    pub fn runs(&self) -> usize {
        self.runs.len()
    }

    /// The decayed mean of the per-second samples at `at_ms`; `None` with no run, or when every run is
    /// too old to weigh.
    pub fn level(&self, at_ms: u64) -> Option<u32> {
        self.level_with(&self.weights(at_ms))
    }

    /// The decayed mean of start slot `slot` at `at_ms`; `None` when no run reached it,
    /// every run is too old to weigh, or `slot` is not a start slot.
    pub fn slot_mean(&self, slot: usize, at_ms: u64) -> Option<u32> {
        self.mean_with(&self.weights(at_ms), slot)
    }

    /// The load-weighted 90th percentile of start slot `slot` at `at_ms`: the first value,
    /// from the lowest, at which the runs' loads (weight x seconds x value) reach 90% of
    /// all. `Some(0)` when runs reached the slot but their total load is 0 (all values 0,
    /// or every run too old to weigh); `None` when no run reached it.
    pub fn slot_p90(&self, slot: usize, at_ms: u64) -> Option<u32> {
        self.p90_with(&self.weights(at_ms), slot)
    }

    /// [`Profile::slot_mean`] of every start slot at `at_ms`, the runs weighed once.
    pub(crate) fn slot_means(&self, at_ms: u64) -> Vec<Option<u32>> {
        let weights = self.weights(at_ms);
        (0..START_SLOTS)
            .map(|slot| self.mean_with(&weights, slot))
            .collect()
    }

    /// Kept runs that reached start slot `slot`.
    pub fn slot_runs(&self, slot: usize) -> usize {
        self.runs.iter().filter(|r| r.slots.len() > slot).count()
    }

    /// The largest value at start slot `slot` among the kept runs that reached it, unweighted
    /// and undecayed; `None` when no kept run reached it (or `slot` is not a start slot).
    pub fn slot_max(&self, slot: usize) -> Option<u32> {
        self.runs
            .iter()
            .filter_map(|r| r.slots.get(slot))
            .copied()
            .max()
    }

    /// The largest peak after 128 s among the kept runs that lasted past it, unweighted and
    /// undecayed; `None` when no kept run did.
    pub fn tail_max(&self) -> Option<u32> {
        self.runs
            .iter()
            .filter(|r| r.tail_secs > 0)
            .map(|r| r.tail_peak)
            .max()
    }

    /// Each kept run's peak (the largest of its start slots and its peak after 128 s), the
    /// oldest kept run first.
    pub fn peaks(&self) -> Vec<u32> {
        self.runs
            .iter()
            .map(|r| r.slots.iter().copied().fold(r.tail_peak, u32::max))
            .collect()
    }

    /// What the kept runs still held from each start slot on, and in the tail, at `at_ms`: for
    /// each start slot, the 90th percentile by run of the remaining peaks of the kept runs that
    /// reached it (a run's remaining peak at a slot is its largest value from that slot to its
    /// end, its peak after 128 s included), and the 90th percentile by run of the peaks after
    /// 128 s of the kept runs that lasted past it. Each run weighs its decay weight, not its
    /// load: the value is the first, from the lowest, at which the weights of the runs reach 90%
    /// of all (nearest rank), so with fewer than ten runs of equal weight it is their largest. A
    /// slot whose runs all weigh 0 (every one too old) reads their largest; one no kept run
    /// reached reads `None`.
    pub(crate) fn remaining_p90s(&self, at_ms: u64) -> (Vec<Option<u32>>, Option<u32>) {
        let weights = self.weights(at_ms);
        let mut slots: Vec<Vec<(u32, u128)>> = vec![Vec::new(); START_SLOTS];
        let mut tail = Vec::new();
        for (run, &w) in self.runs.iter().zip(&weights) {
            let w = u128::from(w);
            let mut most = run.tail_peak;
            for (slot, &value) in run.slots.iter().enumerate().rev() {
                most = most.max(value);
                slots[slot].push((most, w));
            }
            if run.tail_secs > 0 {
                tail.push((run.tail_peak, w));
            }
        }
        (
            slots.into_iter().map(by_run_p90).collect(),
            by_run_p90(tail),
        )
    }

    /// What each kept run held at each memory slot it reached ([`crate::memory_slot`]), with its
    /// decay weight at `at_ms`, the oldest kept run first: its value at each start slot it
    /// reached, then the most it held in each tail span it reached, as `spans` hold it
    /// ([`TailSpans`]), or, for a run they do not hold, its peak after 128 s in each span its
    /// seconds past 128 s reached.
    pub(crate) fn held_by_slot(&self, at_ms: u64, spans: &TailSpans) -> Vec<(u128, Vec<u32>)> {
        let weights = self.weights(at_ms);
        let kept = self.runs.len();
        let runs = self.runs.iter().zip(weights).enumerate();
        runs.map(|(at, (run, w))| {
            let back = kept - 1 - at;
            let reached = run.tail_secs.div_ceil(TAIL_SPAN_SECS);
            let reached = usize::try_from(reached).map_or(TAIL_SPANS, |n| n.min(TAIL_SPANS));
            let tail = spans
                .of(back, run.ended_ms)
                .map_or_else(|| vec![run.tail_peak; reached], fold_to_v1);
            (u128::from(w), [run.slots.as_slice(), &tail].concat())
        })
        .collect()
    }

    /// What each kept run held at each slot of the one layout ([`crate::slot_of`]) it reached,
    /// with its decay weight at `at_ms` and how long it lasted (at most 24 hours), the oldest kept
    /// run first: its start slots, then its span in each span of 32 s it reached, as `spans` hold
    /// them ([`TailSpans`]; a list of the length a stored `t` row holds is read with its last
    /// span's value for each later span the run reached), or, for a run they do not hold, what it
    /// held after 128 s in each span it reached: its peak there for memory, its mean there (rounded
    /// half up) for CPU. CPU figures are in thousandths of a sixteenth of a core, the start slots
    /// too, though a profile keeps those to whole sixteenths (its stored form, which does not
    /// change).
    pub(crate) fn curve_runs(&self, at_ms: u64, spans: &TailSpans) -> Vec<KeptRun> {
        let weights = self.weights(at_ms);
        let kept = self.runs.len();
        let runs = self.runs.iter().zip(weights).enumerate();
        runs.map(|(at, (run, w))| {
            let reached = usize::try_from(run.tail_secs.div_ceil(TAIL_SPAN_SECS))
                .map_or(MAX_TAIL_SPANS, |n| n.min(MAX_TAIL_SPANS));
            let (scale, after_128_s) = match self.unit.combine {
                Combine::Max => (1u32, run.tail_peak),
                Combine::Mean => {
                    let scaled = u128::from(run.tail_sum) * u128::from(CPU_SPAN_SCALE);
                    (
                        CPU_SPAN_SCALE,
                        ratio(scaled, u128::from(run.tail_secs)).unwrap_or(0),
                    )
                }
            };
            let starts = run.slots.iter().map(|&v| v.saturating_mul(scale));
            let tail = spans.of(kept - 1 - at, run.ended_ms).map_or_else(
                || vec![after_128_s; reached],
                |held| with_v1_extended(held, reached),
            );
            KeptRun {
                weight: w,
                lasted_ms: run.secs().saturating_mul(1_000).min(DAY_MS),
                values: starts.chain(tail).collect(),
            }
        })
        .collect()
    }

    /// How the profile reduces a slot's seconds: what it measures.
    pub(crate) fn combine(&self) -> Combine {
        self.unit.combine
    }

    /// The decayed mean after 128 s at `at_ms`; `None` when no run lasted past
    /// 128 s, or every such run is too old to weigh.
    pub fn tail(&self, at_ms: u64) -> Option<u32> {
        self.tail_with(&self.weights(at_ms))
    }

    /// The load-weighted 90th percentile at `at_ms` of the peaks after 128 s of the kept runs
    /// that lasted past it, each run's load being its weight x its seconds past 128 s x its
    /// peak there: the high end of what a run of the class holds at once after its start
    /// slots, which [`Profile::tail`], a mean, is not. `Some(0)` when such runs' total load is
    /// 0; `None` when no kept run lasted past 128 s.
    pub fn tail_p90(&self, at_ms: u64) -> Option<u32> {
        let weights = self.weights(at_ms);
        let mut samples: Vec<(u32, u128)> = self
            .runs
            .iter()
            .zip(&weights)
            .filter(|(r, _)| r.tail_secs > 0)
            .map(|(r, &w)| {
                let load = u128::from(w) * u128::from(r.tail_secs) * u128::from(r.tail_peak);
                (r.tail_peak, load)
            })
            .collect();
        samples.sort_by_key(|s| s.0);
        p90(&samples).or(samples.first().map(|_| 0))
    }

    /// The decayed seconds of every kept run's samples in each log-spaced bucket at
    /// `at_ms` (weight in Q32 x seconds). Each run adds, per start slot, the slot's
    /// seconds at its value, and its tail seconds at the tail's mean.
    pub fn histogram(&self, at_ms: u64) -> [u64; BUCKETS] {
        let weights = self.weights(at_ms);
        let edges = edges(self.unit);
        let mut hist = [0u64; BUCKETS];
        for (run, &w) in self.runs.iter().zip(&weights) {
            for (s, &v) in run.slots.iter().enumerate() {
                let b = bucket(&edges, v);
                hist[b] = hist[b].saturating_add(w.saturating_mul(run.cover(s)));
            }
            if let Some(v) = ratio(u128::from(run.tail_sum), u128::from(run.tail_secs)) {
                let b = bucket(&edges, v);
                hist[b] = hist[b].saturating_add(w.saturating_mul(run.tail_secs));
            }
        }
        hist
    }

    /// The load-weighted 90th percentile of all samples at `at_ms`, read from the
    /// histogram: the upper edge of the first bucket at which the load (seconds x the
    /// edge) reaches 90% of all. `None` when the load is 0.
    pub fn level_p90(&self, at_ms: u64) -> Option<u32> {
        let items: Vec<(u32, u128)> = self
            .histogram(at_ms)
            .iter()
            .zip(edges(self.unit))
            .map(|(&n, edge)| (edge, u128::from(n) * u128::from(edge)))
            .collect();
        p90(&items)
    }

    /// The sum of the last [`CHECK_RUNS`] scored runs' errors.
    pub fn window(&self) -> Window {
        let sum = |pick: fn(&(u64, u64, bool)) -> u64| {
            self.scores
                .iter()
                .fold(0u64, |a, s| a.saturating_add(pick(s)))
        };
        Window {
            runs: self.scores.len(),
            curve_error: sum(|s| s.0),
            flat_error: sum(|s| s.1),
        }
    }

    /// Scored runs in the window that overran their predicted peak: the peak was more than
    /// [`OVERRUN_PERMILLE`] per mille of it.
    pub fn overruns(&self) -> usize {
        self.scores.iter().filter(|s| s.2).count()
    }

    /// Kept runs that lasted past 128 s: the runs the tail is a mean of.
    pub fn tail_runs(&self) -> usize {
        self.runs.iter().filter(|r| r.tail_secs > 0).count()
    }

    /// Whether the class has a shape: it keeps [`MIN_RUNS`] runs, the window is full and
    /// the curve's error is at most [`FIT_PERMILLE`] per mille of flat's.
    pub fn shaped(&self) -> bool {
        shaped_by(self.runs.len(), self.window())
    }

    /// The weight of each kept run at `at_ms`, in Q32.
    fn weights(&self, at_ms: u64) -> Vec<u64> {
        self.runs
            .iter()
            .map(|r| weight(at_ms.saturating_sub(r.ended_ms)))
            .collect()
    }

    fn level_with(&self, weights: &[u64]) -> Option<u32> {
        let (num, den) = self
            .runs
            .iter()
            .zip(weights)
            .fold((0u128, 0u128), |a, (r, &w)| {
                let w = u128::from(w);
                (a.0 + w * r.total(), a.1 + w * u128::from(r.secs()))
            });
        ratio(num, den)
    }

    fn tail_with(&self, weights: &[u64]) -> Option<u32> {
        let (num, den) = self
            .runs
            .iter()
            .zip(weights)
            .fold((0u128, 0u128), |a, (r, &w)| {
                let w = u128::from(w);
                (
                    a.0 + w * u128::from(r.tail_sum),
                    a.1 + w * u128::from(r.tail_secs),
                )
            });
        ratio(num, den)
    }

    /// The runs that reached `slot` as value, weight and seconds.
    fn samples(&self, weights: &[u64], slot: usize) -> Vec<(u32, u128, u128)> {
        self.runs
            .iter()
            .zip(weights)
            .filter_map(|(r, &w)| {
                r.slots
                    .get(slot)
                    .map(|&v| (v, u128::from(w), u128::from(r.cover(slot))))
            })
            .collect()
    }

    fn mean_with(&self, weights: &[u64], slot: usize) -> Option<u32> {
        let (num, den) = self
            .samples(weights, slot)
            .iter()
            .fold((0u128, 0u128), |a, &(v, w, c)| {
                (a.0 + w * c * u128::from(v), a.1 + w * c)
            });
        ratio(num, den)
    }

    fn p90_with(&self, weights: &[u64], slot: usize) -> Option<u32> {
        let mut samples = self.samples(weights, slot);
        samples.sort_by_key(|s| s.0);
        let items: Vec<(u32, u128)> = samples
            .iter()
            .map(|&(v, w, c)| (v, w * c * u128::from(v)))
            .collect();
        p90(&items).or(items.first().map(|_| 0))
    }

    /// The curve's and the flat level's errors for `run`, and its predicted peak, against
    /// the profile as it stands.
    fn score(&self, run: &Parsed, weights: &[u64], level: Option<u32>) -> (u64, u64, Option<u32>) {
        let flat = level.unwrap_or(0);
        let tail = self.tail_with(weights).unwrap_or(flat);
        let starts = run.kept.slots.iter().enumerate().map(|(s, &v)| {
            let c = run.kept.cover(s);
            let curve = self
                .mean_with(weights, s)
                .filter(|_| self.slot_runs(s) >= MIN_SLOT_RUNS)
                .unwrap_or(flat);
            (
                c * u64::from(v.abs_diff(curve)),
                c * u64::from(v.abs_diff(flat)),
            )
        });
        let tails = run.tail_spans.iter().map(|&(secs, v)| {
            (
                secs.saturating_mul(u64::from(v.abs_diff(tail))),
                secs.saturating_mul(u64::from(v.abs_diff(flat))),
            )
        });
        let (curve, flat_err) = starts.chain(tails).fold((0u64, 0u64), |a, e| {
            (a.0.saturating_add(e.0), a.1.saturating_add(e.1))
        });
        let peak = (0..run.kept.slots.len())
            .filter_map(|s| self.p90_with(weights, s))
            .max();
        (curve, flat_err, peak)
    }
}

/// Whether a profile with `runs` kept runs and this window is shaped.
pub(crate) fn shaped_by(runs: usize, window: Window) -> bool {
    [
        runs >= MIN_RUNS,
        window.runs == CHECK_RUNS,
        window.flat_error > 0,
        u128::from(window.curve_error) * 1000
            <= u128::from(FIT_PERMILLE) * u128::from(window.flat_error),
    ]
    .into_iter()
    .all(|b| b)
}

/// `num / den` rounded half up; `None` when `den` is 0.
pub(crate) fn ratio(num: u128, den: u128) -> Option<u32> {
    (num * 2 + den)
        .checked_div(den * 2)
        .map(|q| u32::try_from(q).unwrap_or(u32::MAX))
}

/// The first item, in the order given, at which the cumulative load reaches 90% of the
/// total; `None` when the total is 0.
fn p90<T: Copy>(items: &[(T, u128)]) -> Option<T> {
    let total: u128 = items.iter().map(|i| i.1).sum();
    if total == 0 {
        return None;
    }
    let mut cum = 0u128;
    items
        .iter()
        .find(|i| {
            cum += i.1;
            cum * 10 >= total * 9
        })
        .map(|i| i.0)
}

/// The 90th percentile of `samples`, each a value and its run's weight ([`p90`] over them
/// sorted by value); their largest value when every weight is 0, and `None` with no sample.
pub(crate) fn by_run_p90(mut samples: Vec<(u32, u128)>) -> Option<u32> {
    samples.sort_by_key(|sample| sample.0);
    p90(&samples).or_else(|| samples.last().map(|sample| sample.0))
}

/// The weight of a run `age_ms` old in Q32: `2^(-age / HALF_LIFE_MS)`. Whole half-lives
/// shift; the fraction (in 64ths) multiplies the factor of each of its set bits.
pub(crate) fn weight(age_ms: u64) -> u64 {
    let whole = u32::try_from(age_ms / HALF_LIFE_MS).unwrap_or(u32::MAX);
    let base = ONE.checked_shr(whole).unwrap_or(0);
    let fraction = (age_ms % HALF_LIFE_MS) * 64 / HALF_LIFE_MS;
    let one = u128::from(ONE);
    let w = FRACTION
        .iter()
        .enumerate()
        .fold(u128::from(base), |w, (i, &f)| {
            let bit = u128::from((fraction >> (5 - i)) & 1);
            (w * (one - bit * (one - f))) >> 32
        });
    u64::try_from(w).unwrap_or(u64::MAX)
}

/// The histogram's upper edges: edge 0 is 1, the last is the unit's top, and between
/// them each is the ceiling of a Q32 power of the ratio whose 63rd power is the top.
/// Edges never fall, and several low ones may be equal.
pub(crate) fn edges(unit: Unit) -> [u32; BUCKETS] {
    let top = unit.top.max(1);
    let target = u128::from(top) << 32;
    let power = |r: u128, n: usize| (0..n).fold(u128::from(ONE), |p, _| p.saturating_mul(r) >> 32);
    let (mut lo, mut hi) = (u128::from(ONE), 2 * u128::from(ONE));
    for _ in 0..40 {
        let mid = (lo + hi) / 2;
        if power(mid, BUCKETS - 1) <= target {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    let mut out = [top; BUCKETS];
    out[0] = 1;
    for b in 1..BUCKETS - 1 {
        let ceil = (power(lo, b) + u128::from(ONE) - 1) >> 32;
        out[b] = u32::try_from(ceil).unwrap_or(top).min(top).max(out[b - 1]);
    }
    out
}

/// The bucket a value counts in: the first whose edge reaches it, the last for a value
/// above the top.
fn bucket(edges: &[u32; BUCKETS], value: u32) -> usize {
    edges.partition_point(|&e| e < value).min(BUCKETS - 1)
}

/// A run's spans as start second, seconds and value, one per point. A point covers
/// `granularity_secs` seconds (at least 1); the last covers up to the run's wall time
/// rounded up to a whole second, but at least one second and no more than a point.
pub(crate) fn spans(run: RunSeries<'_>) -> Vec<(u64, u64, u32)> {
    let g = u64::from(run.granularity_secs.max(1));
    let n = run.points.len() as u64;
    run.points
        .iter()
        .enumerate()
        .map(|(i, &v)| {
            let i = i as u64;
            let start = i * g;
            let len = if i + 1 == n {
                run.run_usec.div_ceil(1_000_000).clamp(start + 1, n * g) - start
            } else {
                g
            };
            (start, len, v)
        })
        .collect()
}

/// Reads a run into the record to keep; `None` for a series with no point.
fn parse(unit: Unit, run: RunSeries<'_>, ended_ms: u64) -> Option<Parsed> {
    let spans = spans(run);
    let secs = spans.last().map(|&(start, len, _)| start + len)?;
    let mut sum = [0u64; START_SLOTS];
    let mut cnt = [0u64; START_SLOTS];
    let mut top = [0u32; START_SLOTS];
    let (mut tail_sum, mut tail_secs, mut tail_peak) = (0u64, 0u64, 0u32);
    let mut tail_spans = Vec::new();
    for &(start, len, v) in &spans {
        let end = start + len;
        let last = ((end - 1) / SLOT).min(START_SLOTS as u64 - 1);
        for s in (start / SLOT)..=last {
            let n = end.min(SLOT * s + SLOT) - start.max(SLOT * s);
            let i = s as usize;
            sum[i] += n * u64::from(v);
            cnt[i] += n;
            top[i] = top[i].max(v);
        }
        let in_tail = end.saturating_sub(start.max(START_SECS));
        if in_tail > 0 {
            tail_sum += in_tail * u64::from(v);
            tail_secs += in_tail;
            tail_peak = tail_peak.max(v);
            tail_spans.push((in_tail, v));
        }
    }
    let reached = secs.div_ceil(SLOT).min(START_SLOTS as u64) as usize;
    let slots: Vec<u32> = (0..reached)
        .map(|s| match unit.combine {
            Combine::Mean => u32::try_from((sum[s] + cnt[s] / 2) / cnt[s]).unwrap_or(u32::MAX),
            Combine::Max => top[s],
        })
        .collect();
    let peak = slots.iter().copied().fold(tail_peak, u32::max);
    Some(Parsed {
        kept: Kept {
            ended_ms,
            covered_last: cnt[reached - 1] as u8,
            start_sum: sum.iter().sum(),
            tail_sum,
            tail_secs,
            tail_peak,
            slots,
        },
        tail_spans,
        peak,
        secs,
    })
}

/// A run's start-slot values as [`Profile`] would keep them in `unit`, and its peak after 128 s
/// when it lasted past it (`None` otherwise); `None` for a series with no point.
pub(crate) fn slot_values(unit: Unit, run: RunSeries<'_>) -> Option<(Vec<u32>, Option<u32>)> {
    let parsed = parse(unit, run, 0)?;
    let tail = (parsed.kept.tail_secs > 0).then_some(parsed.kept.tail_peak);
    Some((parsed.kept.slots, tail))
}

/// Whether a CPU series agrees with the run's exact CPU time: its total (sum of point x
/// span seconds, in sixteenths of a core-second) differs from `cpu_usage_usec` by at most
/// 5% of `cpu_usage_usec` (a zero usage agrees only with a zero total).
pub fn series_agrees(run: RunSeries<'_>, cpu_usage_usec: u64) -> bool {
    let total: u128 = spans(run)
        .iter()
        .map(|&(_, len, v)| u128::from(len) * u128::from(v))
        .sum();
    let exact = u128::from(cpu_usage_usec) * 16;
    (total * 1_000_000).abs_diff(exact) * 20 <= exact
}
