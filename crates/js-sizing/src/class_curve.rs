//! A class's curve ([`ClassCurve`]): what its kept runs used at each point of their age, read for a
//! job of any age as a [`JobCurve`].
//!
//! A class's curve is its kept runs' own series ([`RunCurves`]) at one period: 128 points of
//! `period_secs` seconds, the smallest power of two that covers the longest kept run in 128 points
//! and is no finer than any kept run's own granularity. A run is brought to the period by
//! combining its points in pairs, never by interpolation, and a point at the period is the largest
//! of the run's points it covers, for CPU as for memory: a CPU point the agent sent is already the
//! mean over its own span, so a burst a run recorded in points finer than the period stays whole
//! there instead of being averaged with the idle seconds beside it, and jobs started together
//! are summed with the bursts their runs recorded. A run has a point at the period for each period
//! it reached, and none after: it reaches point `j` when `j` periods are less than its length.
//!
//! A CPU point is the mean of the kept runs still running there, each by the decay weight its
//! profile gives it (the most recent run weighs most): a run counts at point `j` when it reached
//! it, and a run that ended before a point is left out of it, never counted 0. When none of the
//! runs a mean is over has a weight, they weigh alike.
//!
//! A memory point is the largest, over the lengths the kept runs reach past it, of that weighted
//! mean over the runs at least that long. A job that is young does not know yet which of its
//! class's runs it is like, and the runs that go on to the later points are the ones it would be
//! if it goes on: of nine runs of 2 s at 1 GiB and one of 40 s at 46.5 GiB, a new job is charged
//! 46.5 GiB from its first second (the mean of the ten, 5.5 GiB, is what let six such jobs share a
//! host until the five older ones ended), and of a 10 s run at 300 MiB and a 30 s run at 100 MiB
//! it is charged their mean, 200 MiB, for 10 s, the longer run holding less. The figure is a mean
//! of what runs used, so it is never above the largest run, and never below the mean of the runs
//! still running there (the lengths it is the largest over include the point's own).
//!
//! A run that reached point `j` was at least `j` periods long, so a point's figure is the same
//! whatever the age of the job it is read for: a job of age `t` reads the curve from the point it
//! is in, and what it is charged at a moment of its age does not change as it outlives the shorter
//! runs. When no kept run is `t` long the job has outlived all of them and has no curve.
//!
//! [`ClassCurve::at_ended0`] reads the curve as placement once did: a job of age `t` is the mean
//! over the kept runs at least `t` long, a run that ended counting 0 at each point past its end.
//! Nothing places by it; the record of what a host's sum predicted measures it beside the curve
//! placement reads.
//!
//! A CPU figure leaves in millicores and a memory figure in bytes, rounded to the nearest (half
//! up) once, from the weighted mean; there is no floor, margin or percentile. A run's CPU point at
//! the period is one of the points the agent sent, a whole number of sixteenths of a core, and
//! enters the mean exactly, to 2^-32 of a millicore, so a mean that is exactly half a millicore
//! rounds up.

use crate::job_curve::JobCurve;
use crate::profile::{Combine, Profile};
use crate::run_curves::{Pt, RunCurves, period_of};
use crate::tail_spans::TailSpans;

/// The fraction bits a run's point is held to in the weighted mean.
const FRACTION_BITS: u32 = 32;

/// One kept run at the class's period.
#[derive(Debug, Clone, PartialEq, Eq)]
struct CurveRun {
    /// The run's decay weight (Q32).
    weight: u64,
    /// How long the run lasted, in milliseconds.
    length_ms: u64,
    /// The run's points at the period: one for each period it reached.
    points: Vec<Pt>,
}

/// A class's kept runs of one resource at the class's period.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassCurve {
    combine: Combine,
    period_secs: u16,
    runs: Vec<CurveRun>,
    /// Each point of the curve as [`ClassCurve::at`] reads it, from the first to the last a kept
    /// run reached: what a point reads is the same whatever the age of the job it is read for (the
    /// module docs), so the points are read once, when the curve is made, for every job of every
    /// age it is read for.
    points: Vec<u64>,
}

impl ClassCurve {
    /// The curve of the class `profile` keeps, as its runs weigh at `at_ms`: the series `runs`
    /// keeps for each kept run, or the profile's own record of it ([`RunCurves::completed`], with
    /// `spans`, the class's memory tail spans, which a CPU curve ignores). `None` for a profile
    /// with no kept run.
    #[must_use]
    pub fn of(profile: &Profile, runs: &RunCurves, spans: &TailSpans, at_ms: u64) -> Option<Self> {
        let series = profile.series_of_kept(runs, spans);
        if series.is_empty() {
            return None;
        }
        let period_secs = period_of(series.iter().map(|(_, run)| run));
        let combine = profile.combine();
        let runs = series
            .iter()
            .zip(profile.weights(at_ms))
            .map(|((_, run), weight)| CurveRun {
                weight,
                length_ms: run.run_ms,
                points: run.at_period(u32::from(period_secs)),
            })
            .collect();
        let mut curve = Self {
            combine,
            period_secs,
            runs,
            points: Vec::new(),
        };
        curve.points = curve.read_points();
        Some(curve)
    }

    /// The curve [`ClassCurve::of`] makes of the profile this curve was made of at a time its kept
    /// runs weigh `weights` ([`Profile::weights`], the oldest first): this curve's runs, read again
    /// by those weights.
    #[must_use]
    pub fn weighed(&self, weights: &[u64]) -> Self {
        let runs = self.runs.iter().zip(weights);
        let runs = runs.map(|(run, weight)| CurveRun {
            weight: *weight,
            ..run.clone()
        });
        let mut curve = Self {
            combine: self.combine,
            period_secs: self.period_secs,
            runs: runs.collect(),
            points: Vec::new(),
        };
        curve.points = curve.read_points();
        curve
    }

    /// Every point of the curve, from the first to the last a kept run reached, each read over
    /// the kept runs that reached it: for CPU their weighted mean, for memory the largest weighted
    /// mean over the runs at least as long as one of them ([`ClassCurve::at`]).
    fn read_points(&self) -> Vec<u64> {
        let counted: Vec<&CurveRun> = self.runs.iter().collect();
        let last = counted.iter().map(|run| run.points.len()).max();
        let points = 0..last.unwrap_or(0);
        if self.reads_longest() {
            let mut longest_first = counted;
            longest_first.sort_by_key(|run| std::cmp::Reverse(run.points.len()));
            let read = |point| self.longest_mean_of(&longest_first, point);
            points.map(read).collect()
        } else {
            points
                .map(|point| self.mean_of(&counted, point, true))
                .collect()
        }
    }

    /// The seconds a point of the curve covers.
    #[must_use]
    pub fn period_secs(&self) -> u16 {
        self.period_secs
    }

    /// Kept runs the curve is read from.
    #[must_use]
    pub fn runs(&self) -> usize {
        self.runs.len()
    }

    /// The curve of a job `age_ms` old (the module docs): from the point the job is in on, each
    /// point over the kept runs that reached it, the runs that had ended left out: for CPU their
    /// weighted mean, for memory the largest weighted mean over the runs at least as long as one
    /// of them. It ends where the longest run ends. `None` when no kept run is `age_ms` long: the
    /// job has outlived every one.
    #[must_use]
    pub fn at(&self, age_ms: u64) -> Option<JobCurve> {
        if self.runs.iter().all(|run| run.length_ms < age_ms) {
            return None;
        }
        let period_ms = u64::from(self.period_secs) * 1_000;
        let first = usize::try_from(age_ms / period_ms).unwrap_or(usize::MAX);
        let values = self.points.get(first..).unwrap_or_default();
        Some(JobCurve::new(
            period_ms,
            age_ms % period_ms,
            values.to_vec(),
        ))
    }

    /// The curve of a job `age_ms` old as placement once read it (the module docs): each point the
    /// weighted mean of the kept runs at least `age_ms` long, a run that ended before the point
    /// counting 0 there. For measuring against [`ClassCurve::at`], not for placing. `None` when no
    /// kept run is that long.
    #[must_use]
    pub fn at_ended0(&self, age_ms: u64) -> Option<JobCurve> {
        let counted: Vec<&CurveRun> = self
            .runs
            .iter()
            .filter(|run| run.length_ms >= age_ms)
            .collect();
        let last = counted.iter().map(|run| run.points.len()).max()?;
        let period_ms = u64::from(self.period_secs) * 1_000;
        let first = usize::try_from(age_ms / period_ms).unwrap_or(usize::MAX);
        let values = (first..last)
            .map(|point| self.mean_of(&counted, point, false))
            .collect();
        Some(JobCurve::new(period_ms, age_ms % period_ms, values))
    }

    /// The weighted mean of point `point` over `counted`, or over those of them that reached it
    /// when `survivors` is set, rounded to the nearest (half up) in the output unit. The runs it
    /// is over weigh alike when none has a weight.
    fn mean_of(&self, counted: &[&CurveRun], point: usize, survivors: bool) -> u64 {
        let over = counted
            .iter()
            .filter(|run| !survivors | (run.points.len() > point));
        let weighed = over.clone().any(|run| run.weight != 0);
        let (mut total, mut weights) = (0u128, 0u128);
        for run in over {
            let weight = if weighed { u128::from(run.weight) } else { 1 };
            let figure = run.points.get(point).map_or(0, |held| self.figure(*held));
            total += weight * figure;
            weights += weight;
        }
        rounded(total, weights)
    }

    /// Whether the curve's points are read by [`ClassCurve::longest_mean_of`].
    fn reads_longest(&self) -> bool {
        matches!(self.combine, Combine::Max)
    }

    /// Point `point` of the curve: the largest, over the lengths `longest_first` (the kept runs,
    /// longest first) reach past the point, of the weighted mean of the point over the runs at
    /// least that long, each rounded as [`ClassCurve::mean_of`] rounds; 0 when no run reached it.
    fn longest_mean_of(&self, longest_first: &[&CurveRun], point: usize) -> u64 {
        let (mut weight, mut total, mut count, mut plain) = (0u128, 0u128, 0u128, 0u128);
        let mut most = 0;
        for (at, run) in longest_first.iter().enumerate() {
            let Some(held) = run.points.get(point) else {
                break;
            };
            let figure = self.figure(*held);
            weight += u128::from(run.weight);
            total += u128::from(run.weight) * figure;
            count += 1;
            plain += figure;
            let next = longest_first.get(at + 1);
            if next.is_none_or(|next| next.points.len() != run.points.len()) {
                let mean = if weight == 0 {
                    rounded(plain, count)
                } else {
                    rounded(total, weight)
                };
                most = most.max(mean);
            }
        }
        most
    }

    /// A point's figure in the output unit (millicores or bytes) to [`FRACTION_BITS`] fraction bits,
    /// a CPU figure that is not a whole number of them rounded up (a whole number of sixteenths of a
    /// core is one).
    fn figure(&self, point: Pt) -> u128 {
        match self.combine {
            Combine::Mean => ((point.num * 1_000) << FRACTION_BITS).div_ceil(point.den * 16),
            Combine::Max => (point.num << 20) << FRACTION_BITS,
        }
    }
}

/// `total` over `weight` (each in [`FRACTION_BITS`] fraction bits), rounded to the nearest, half up.
fn rounded(total: u128, weight: u128) -> u64 {
    let whole = weight << FRACTION_BITS;
    u64::try_from((2 * total + whole) / (2 * whole)).unwrap_or(u64::MAX)
}
