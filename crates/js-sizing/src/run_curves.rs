//! The series of a class's kept runs, one resource at a time ([`RunCurves`]): what the agent
//! sent for each run, kept beside the class's [`crate::Profile`] so that a class's curve is read
//! from the runs' own points and never from a re-bucketing of them.
//!
//! The agent records a run as at most [`MAX_POINTS`] points of `granularity_secs` seconds each, a
//! power of two from one second: when the run outlasts its points, neighbouring points are
//! combined in pairs and the granularity doubles. CPU points combine by their mean (the agent
//! keeps sums, so a pair's mean is weighted by the time each point covers, and the last point of
//! a run covers only the part of it the run lived) and memory points by their maximum; a lone
//! last point stays as it is. A run is brought to a longer granularity by pairing too, repeated,
//! and never by interpolation ([`fold_points`]): a class's period ([`crate::ClassCurve`]) takes
//! the larger point of each pair for CPU as for memory, so a burst the agent recorded in a point
//! finer than the period is not averaged away.

use std::collections::VecDeque;

use crate::profile::{Combine, MAX_RUNS, Profile, RunSeries, ratio};
use crate::stored::{Reader, Writer};
use crate::tail_spans::TailSpans;

/// The most points a run's series holds.
pub const MAX_POINTS: usize = 128;
/// The longest a point of a run's series covers, in seconds: a class's period is a `u16`.
pub(crate) const MAX_GRANULARITY_SECS: u32 = 1 << 15;
/// The largest value of a CPU point (sixteenths of a core): the wire holds 16 bits.
const MAX_CPU_POINT: u32 = u16::MAX as u32;

/// One run's series: points in the resource's unit, `granularity_secs` seconds a point, the run
/// lasting `run_ms` (so the last point covers only the part of its span the run lived).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RunPoints {
    /// Seconds a point covers: a power of two, at most [`MAX_GRANULARITY_SECS`].
    pub(crate) granularity_secs: u32,
    /// The run's length in milliseconds: within the last point's span, and past the one before.
    pub(crate) run_ms: u64,
    /// The points, oldest first; at most [`MAX_POINTS`], at least one.
    pub(crate) points: Vec<u32>,
}

/// A point of a run at some granularity: its value is `num / den`. A point folded by the mean (the
/// agent's pairing, which the conversion of a run with no series repeats) holds the sum of its
/// sixteenths over the milliseconds each covers and those milliseconds; a point folded to its
/// largest (memory, and every run at a class's period) holds that point over 1.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Pt {
    pub(crate) num: u128,
    pub(crate) den: u128,
}

impl Pt {
    /// The point's value rounded half up, saturating.
    pub(crate) fn rounded(self) -> u32 {
        ratio(self.num, self.den).unwrap_or(0)
    }
}

/// `points` points of `granularity_secs` seconds, the last of them covering up to `run_ms` of the
/// run, folded `ratio` at a time into one point each (the last group may hold fewer): CPU by its
/// total over the time covered, memory by its maximum. A run's point past its end does not exist;
/// a group covers only the milliseconds of the run it holds.
pub(crate) fn fold_points(
    points: usize,
    granularity_secs: u32,
    run_ms: u64,
    ratio: usize,
    combine: Combine,
    value: impl Fn(usize) -> u32,
) -> Vec<Pt> {
    let width = u64::from(granularity_secs) * 1_000;
    let cover = |i: usize| {
        if i + 1 == points {
            run_ms - width * (points as u64 - 1)
        } else {
            width
        }
    };
    (0..points.div_ceil(ratio))
        .map(|group| {
            let held = group * ratio..((group + 1) * ratio).min(points);
            match combine {
                Combine::Mean => {
                    let (num, den) = held.fold((0u128, 0u128), |(num, den), i| {
                        let ms = u128::from(cover(i));
                        (num + u128::from(value(i).min(MAX_CPU_POINT)) * ms, den + ms)
                    });
                    Pt { num, den }
                }
                Combine::Max => Pt {
                    num: held.map(|i| u128::from(value(i))).max().unwrap_or(0),
                    den: 1,
                },
            }
        })
        .collect()
}

/// The smallest period, in seconds, at which `runs` fit [`MAX_POINTS`] points: the smallest power
/// of two (at least 1) with `MAX_POINTS` periods covering the longest run (in whole seconds, rounded
/// up), and never below the largest granularity among the runs. 1 for no run.
pub(crate) fn period_of<'a>(runs: impl Iterator<Item = &'a RunPoints>) -> u16 {
    let (longest, coarsest) = runs.fold((1u64, 1u64), |(longest, coarsest), run| {
        (
            longest.max(run.run_ms.div_ceil(1_000)),
            coarsest.max(u64::from(run.granularity_secs)),
        )
    });
    let period = longest
        .div_ceil(MAX_POINTS as u64)
        .next_power_of_two()
        .max(coarsest);
    u16::try_from(period).unwrap_or(u16::MAX)
}

impl RunPoints {
    /// The series as the agent sent it, kept whole; `None` for one a class cannot keep: no point,
    /// more than [`MAX_POINTS`], a granularity that is not a power of two (0 reads as 1) or is past
    /// [`MAX_GRANULARITY_SECS`]. The run's length is its wall time rounded up to a millisecond,
    /// within its last point's span: a CPU point folded by the mean is weighed by the milliseconds
    /// it covers, so a last point of a fraction of a millisecond weighs a whole one, and a memory
    /// series whose last sampled point ends before the run did (the agent samples at its own
    /// interval) gives a run as long as that point's span, so a job older than that is read as past
    /// the run.
    fn of(run: RunSeries<'_>) -> Option<Self> {
        if run.points.len() > MAX_POINTS {
            return None;
        }
        let granularity_secs = run.granularity_secs.max(1);
        let points = run.points.len() as u64;
        let width = u64::from(granularity_secs) * 1_000;
        let first_of_last = width
            .saturating_mul(points.saturating_sub(1))
            .saturating_add(1);
        let run_ms = run
            .run_usec
            .div_ceil(1_000)
            .clamp(first_of_last, width.saturating_mul(points).max(1));
        let whole = Self {
            granularity_secs,
            run_ms,
            points: run.points.to_vec(),
        };
        whole.valid().then_some(whole)
    }

    /// Whether this is a series a class keeps: [`RunPoints::of`]'s rules, and a length within the
    /// last point's span.
    pub(crate) fn valid(&self) -> bool {
        let points = self.points.len() as u64;
        let granularity = u64::from(self.granularity_secs);
        let width = granularity * 1_000;
        [
            (1..=MAX_POINTS as u64).contains(&points),
            granularity.is_power_of_two(),
            self.granularity_secs <= MAX_GRANULARITY_SECS,
            width.saturating_mul(points.saturating_sub(1)) < self.run_ms,
            self.run_ms <= width.saturating_mul(points),
        ]
        .into_iter()
        .all(|ok| ok)
    }

    /// The series at a period of `period_secs` seconds, as a class's curve reads it: its points
    /// folded in pairs, each pair to its larger point whatever the resource, until each covers the
    /// period (a period under the series' granularity folds nothing). A CPU point the agent sent
    /// is the mean over its own span, so a burst it holds stays whole at the period. Points are
    /// taken as stored, with no cap: the agent's CPU points are 16 bits, and a job's term is
    /// capped at its host's cores.
    pub(crate) fn at_period(&self, period_secs: u32) -> Vec<Pt> {
        let fold = (period_secs / self.granularity_secs).max(1) as usize;
        fold_points(
            self.points.len(),
            self.granularity_secs,
            self.run_ms,
            fold,
            Combine::Max,
            |i| self.points[i],
        )
    }

    /// Reads one run: its end time and its series.
    fn read(input: &mut Reader<'_>) -> Option<(u64, Self)> {
        let ended_ms = input.varint()?;
        let granularity_secs = input.u32()?;
        let run_ms = input.varint()?;
        let points = input.list(MAX_POINTS, Reader::u32)?;
        let run = Self {
            granularity_secs,
            run_ms,
            points,
        };
        run.valid().then_some((ended_ms, run))
    }

    /// Writes one run's series (after its end time).
    fn write(&self, out: &mut Writer) {
        out.varint(u64::from(self.granularity_secs));
        out.varint(self.run_ms);
        out.len(self.points.len());
        self.points
            .iter()
            .for_each(|point| out.varint(u64::from(*point)));
    }
}

/// The series of one resource's kept runs for a class: each run's end time and the series the
/// agent sent for it, the oldest first, kept in step with the class's profile of that resource
/// (learn a run here when, and only when, the profile learned it, with the same end time; the
/// oldest run leaves at [`MAX_RUNS`] as the profile's does).
///
/// The profile keeps the runs coarser, as 2 s slots and a tail; a run of the profile with no
/// series here (a class a server kept before it kept series, or a run whose series a class
/// cannot keep) is read from the profile's own record of it ([`RunCurves::completed`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RunCurves {
    runs: VecDeque<(u64, RunPoints)>,
}

impl RunCurves {
    /// Learns the series of `run`, which the class's profile of this resource has just learned as
    /// ended at `ended_ms`; returns whether it was kept. A series a class cannot keep (no point,
    /// more than [`MAX_POINTS`], a granularity that is not a power of two or is past
    /// [`MAX_GRANULARITY_SECS`]) is not, and the profile's record of the run stands in for it.
    pub fn learn(&mut self, run: RunSeries<'_>, ended_ms: u64) -> bool {
        let Some(points) = RunPoints::of(run) else {
            return false;
        };
        if self.runs.len() == MAX_RUNS {
            self.runs.pop_front();
        }
        self.runs.push_back((ended_ms, points));
        true
    }

    /// Runs whose series are kept.
    #[must_use]
    pub fn len(&self) -> usize {
        self.runs.len()
    }

    /// Whether no run's series is kept.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.runs.is_empty()
    }

    /// The period, in seconds, these series alone give: the smallest power of two with 128 periods
    /// covering the longest of them (rounded up to a second) and no less than the coarsest
    /// granularity among them; 1 with no run. This is the period [`crate::StoredRunCurves`]
    /// stores and checks. A class's own is [`crate::ClassCurve::period_secs`], which also counts the
    /// runs of the profile that have no series here, converted, and so can be longer.
    #[must_use]
    pub fn period_secs(&self) -> u16 {
        period_of(self.runs.iter().map(|(_, run)| run))
    }

    /// The bytes the series hold outside themselves: the buffer of the runs and each run's points,
    /// by their capacity. At most [`MAX_RUNS`] runs of [`MAX_POINTS`] points each.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        let points: usize = self
            .runs
            .iter()
            .map(|(_, run)| run.points.capacity() * size_of::<u32>())
            .sum();
        self.runs.capacity() * size_of::<(u64, RunPoints)>() + points
    }

    /// These series completed from `profile`, which keeps the same runs of the same resource: one
    /// series for each run the profile keeps, the oldest first, each as kept here for the run
    /// ended at the same time (the first not yet taken, when several ended together) or, for a run
    /// with none, converted from the profile's record of it. The conversion: the run's 2 s start
    /// slots are points of 2 s; what follows 128 s is, for memory, the run's `spans` (one per 32 s
    /// of age, the last holding to the end of the run) or else its peak after 128 s, and for CPU
    /// its mean after 128 s, each held over every 2 s point it covers; the run lasts the seconds
    /// the profile kept of it; and points are folded in pairs, as the agent folds them (CPU
    /// rounded half up), until at most 128 remain. Runs kept here that the profile no longer
    /// keeps are dropped. A server that stores the result stores the conversion once.
    #[must_use]
    pub fn completed(&self, profile: &Profile, spans: &TailSpans) -> Self {
        Self {
            runs: profile.series_of_kept(self, spans).into_iter().collect(),
        }
    }

    /// The series ended at `ended_ms` that `used` does not mark taken, marking it taken.
    pub(crate) fn take(&self, ended_ms: u64, used: &mut [bool]) -> Option<&RunPoints> {
        let at = self
            .runs
            .iter()
            .zip(used.iter())
            .position(|((ended, _), taken)| (*ended == ended_ms) & !*taken)?;
        used[at] = true;
        self.runs.get(at).map(|(_, run)| run)
    }

    /// Writes the stored form ([`crate::StoredRunCurves`]) of one resource: its period, then each
    /// run's end time and series, the oldest first.
    pub(crate) fn write(&self, out: &mut Writer) {
        out.varint(u64::from(self.period_secs()));
        out.len(self.runs.len());
        for (ended_ms, run) in &self.runs {
            out.varint(*ended_ms);
            run.write(out);
        }
    }

    /// Reads the series [`RunCurves::write`] wrote: at most [`MAX_RUNS`] runs, each a series a
    /// class keeps, and the period the runs give.
    pub(crate) fn read(input: &mut Reader<'_>) -> Option<Self> {
        let period = input.varint()?;
        let read = Self {
            runs: input.list(MAX_RUNS, RunPoints::read)?,
        };
        (u64::from(read.period_secs()) == period).then_some(read)
    }
}
