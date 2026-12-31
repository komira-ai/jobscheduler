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
//! [`ClassCurve::stand_in_at`] reads the curve for a job whose own class has kept no run, which the
//! class stands in for (its target class, target kind class or kind): the same points over the
//! same runs, the runs that had ended left out as above. A point is the larger of two figures:
//! the nearest-rank 90th percentile ([`crate::STAND_IN_PERMILLE`]: the `ceil(0.9 x n)`-th
//! smallest) of the runs' figures, unweighted, and the point [`ClassCurve::at`] reads there. For
//! CPU the percentile is over the runs still running at the point; for memory it is the largest,
//! over the lengths the kept runs reach past the point, of the percentile over the runs at least
//! that long. So a new job is charged at least the 90th percentile and never below the class's
//! own reading, which is the larger where the heavy runs are few and the recent ones, weighing the
//! most. Of ten runs at a point, eight at 2 GiB and two at 20 GiB, all of one weight, a new job is
//! charged 20 GiB there, where their mean is 5.6 GiB. A point's figure is still the same whatever
//! the age of the job it is read for.
//!
//! [`ClassCurve::at_ended0`] reads the curve as placement once did: a job of age `t` is the mean
//! over the kept runs at least `t` long, a run that ended counting 0 at each point past its end.
//! Nothing places by it; the record of what a host's sum predicted measures it beside the curve
//! placement reads.
//!
//! A CPU figure leaves in millicores and a memory figure in bytes, rounded to the nearest (half
//! up) once, from the weighted mean or from the run at the percentile; there is no floor or
//! margin. A run's CPU point at the period is one of the points the agent sent, a whole number of
//! sixteenths of a core, and enters the mean exactly, to 2^-32 of a millicore, so a mean that is
//! exactly half a millicore rounds up.

use crate::job_curve::JobCurve;
use crate::profile::{Combine, Profile};
use crate::run_curves::{Pt, RunCurves, period_of};
use crate::summary::{STAND_IN_PERMILLE, stand_in_figure};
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
        Some(Self {
            combine,
            period_secs,
            runs,
        })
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
        self.mean_at(age_ms, false)
    }

    /// The curve of a job `age_ms` old as placement once read it (the module docs): each point the
    /// weighted mean of the kept runs at least `age_ms` long, a run that ended before the point
    /// counting 0 there. For measuring against [`ClassCurve::at`], not for placing. `None` when no
    /// kept run is that long.
    #[must_use]
    pub fn at_ended0(&self, age_ms: u64) -> Option<JobCurve> {
        self.mean_at(age_ms, true)
    }

    /// The curve of a job `age_ms` old whose own class has kept no run, which this class stands in
    /// for (the module docs): from the point the job is in on, each point read over the kept runs
    /// that reached it, the runs that had ended left out, with no weight: for CPU their
    /// nearest-rank [`STAND_IN_PERMILLE`]th percentile (the `ceil(0.9 x n)`-th smallest), for
    /// memory the largest such percentile over the runs at least as long as one of them; each
    /// point then the larger of that and the point [`ClassCurve::at`] reads there
    /// (`stand_in_figure`). It ends where the longest run ends. `None` when no kept run is
    /// `age_ms` long: the job has outlived every one.
    #[must_use]
    pub fn stand_in_at(&self, age_ms: u64) -> Option<JobCurve> {
        if self.runs.iter().all(|run| run.length_ms < age_ms) {
            return None;
        }
        let period_ms = u64::from(self.period_secs) * 1_000;
        let first = usize::try_from(age_ms / period_ms).unwrap_or(usize::MAX);
        let mut longest_first: Vec<&CurveRun> = self.runs.iter().collect();
        longest_first.sort_by_key(|run| std::cmp::Reverse(run.points.len()));
        let last = longest_first.first().map_or(0, |run| run.points.len());
        let values = (first..last)
            .map(|point| {
                let typical = if self.reads_longest() {
                    self.longest_mean_of(&longest_first, point)
                } else {
                    self.mean_of(&longest_first, point, true)
                };
                stand_in_figure(self.stand_in_of(&longest_first, point), typical)
            })
            .collect();
        Some(JobCurve::new(period_ms, age_ms % period_ms, values))
    }

    /// Point `point` of a stand-in's curve over `longest_first` (the kept runs, longest first):
    /// for CPU the percentile over the runs that reached it, for memory the largest percentile over
    /// the lengths those runs reach past the point, each over the runs at least that long; 0 when
    /// no run reached it.
    fn stand_in_of(&self, longest_first: &[&CurveRun], point: usize) -> u64 {
        // The figures of the runs read so far, kept sorted: one pass, a run inserted at a time.
        let mut figures: Vec<u128> = Vec::new();
        let mut most = 0;
        for (at, run) in longest_first.iter().enumerate() {
            let Some(held) = run.points.get(point) else {
                break;
            };
            let figure = self.figure(*held);
            figures.insert(figures.partition_point(|&other| other <= figure), figure);
            let next = longest_first.get(at + 1);
            let length_ends = next.is_none_or(|next| next.points.len() != run.points.len());
            let reach_ends = next.is_none_or(|next| next.points.len() <= point);
            if reach_ends || (length_ends && self.reads_longest()) {
                most = most.max(percentile_of(&figures));
            }
        }
        most
    }

    /// The curve of a job `age_ms` old: each point read over the kept runs that reached it
    /// ([`ClassCurve::at`]), or, when `ended0` is set, the mean over the runs at least `age_ms`
    /// long, a run that ended counting 0.
    fn mean_at(&self, age_ms: u64, ended0: bool) -> Option<JobCurve> {
        let counted: Vec<&CurveRun> = self
            .runs
            .iter()
            .filter(|run| !ended0 | (run.length_ms >= age_ms))
            .collect();
        if self.runs.iter().all(|run| run.length_ms < age_ms) {
            return None;
        }
        let period_ms = u64::from(self.period_secs) * 1_000;
        let first = usize::try_from(age_ms / period_ms).unwrap_or(usize::MAX);
        let last = counted
            .iter()
            .map(|run| run.points.len())
            .max()
            .unwrap_or(0);
        let values = if ended0 || !self.reads_longest() {
            (first..last)
                .map(|point| self.mean_of(&counted, point, !ended0))
                .collect()
        } else {
            let mut longest_first = counted;
            longest_first.sort_by_key(|run| std::cmp::Reverse(run.points.len()));
            (first..last)
                .map(|point| self.longest_mean_of(&longest_first, point))
                .collect()
        };
        Some(JobCurve::new(period_ms, age_ms % period_ms, values))
    }

    /// The weighted mean of point `point` over `counted`, or over those of them that reached it
    /// when `survivors` is set, rounded to the nearest (half up) in the output unit. The runs it
    /// is over weigh alike when none has a weight.
    fn mean_of(&self, counted: &[&CurveRun], point: usize, survivors: bool) -> u64 {
        let over: Vec<&CurveRun> = counted
            .iter()
            .copied()
            .filter(|run| !survivors | (run.points.len() > point))
            .collect();
        let mut weights: Vec<u128> = over.iter().map(|run| u128::from(run.weight)).collect();
        if weights.iter().sum::<u128>() == 0 {
            weights.iter_mut().for_each(|weight| *weight = 1);
        }
        let total: u128 = over
            .iter()
            .zip(&weights)
            .map(|(run, weight)| {
                let figure = run.points.get(point).map_or(0, |held| self.figure(*held));
                weight * figure
            })
            .sum();
        rounded(total, weights.iter().sum::<u128>())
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

/// The nearest-rank [`STAND_IN_PERMILLE`]th percentile of `sorted` (the `ceil(0.9 x n)`-th
/// smallest), rounded to the nearest (half up) in the output unit; 0 for an empty list.
fn percentile_of(sorted: &[u128]) -> u64 {
    // The rank is 0 only for an empty list, which has nothing at 0 either.
    let rank = (sorted.len() * STAND_IN_PERMILLE).div_ceil(1000);
    rounded(sorted.get(rank.saturating_sub(1)).copied().unwrap_or(0), 1)
}

/// `total` over `weight` (each in [`FRACTION_BITS`] fraction bits), rounded to the nearest, half up.
fn rounded(total: u128, weight: u128) -> u64 {
    let whole = weight << FRACTION_BITS;
    u64::try_from((2 * total + whole) / (2 * whole)).unwrap_or(u64::MAX)
}
