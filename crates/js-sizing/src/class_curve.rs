//! A class's curve ([`ClassCurve`]): what its kept runs used at each point of their age, read for a
//! job of any age as a [`JobCurve`].
//!
//! A class's curve is its kept runs' own series ([`RunCurves`]) at one period: 128 points of
//! `period_secs` seconds, the smallest power of two that covers the longest kept run in 128 points
//! and is no finer than any kept run's own granularity. A run is brought to the period by
//! combining its points in pairs as the agent does, never by interpolation: a CPU point is the
//! mean of the points it replaces, weighted by the time each covers (the last covers only what the
//! run lived), a memory point their maximum. A run has a point at the period for each period it
//! reached, and none after: it reaches point `j` when `j` periods are less than its length.
//!
//! Each point of the curve is the mean of the kept runs still running there, each by the decay
//! weight its profile gives it (the most recent run weighs most): a run counts at point `j` when it
//! reached it, and a run that ended before a point is left out of it, never counted 0. When none
//! of the runs at a point has a weight, they weigh alike. A run that reached point `j` was at least
//! `j` periods long, so a point's figure is the same whatever the age of the job it is read for: a
//! job of age `t` reads the curve from the point it is in, and what it is charged at a moment of
//! its age does not change as it outlives the shorter runs. When no kept run is `t` long the job
//! has outlived all of them and has no curve.
//!
//! [`ClassCurve::at_ended0`] reads the curve as placement once did: a job of age `t` is the mean
//! over the kept runs at least `t` long, a run that ended counting 0 at each point past its end.
//! Nothing places by it; the record of what a host's sum predicted measures it beside the curve
//! placement reads.
//!
//! A CPU figure leaves in millicores and a memory figure in bytes, rounded to the nearest (half
//! up) once, from the weighted mean; there is no floor, margin or percentile. A run's CPU point
//! enters the mean to 2^-32 of a millicore, rounded up: the mean is exact whenever the points are
//! (the agent's sixteenths over whole periods are), and a mean that is exactly half a millicore
//! of points that are not rounds up as it should; a mean that falls short of a half by less than
//! the 2^-32 of a millicore a point can be off by also rounds up.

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
                points: run.at_period(u32::from(period_secs), combine),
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
    /// point the weighted mean of the kept runs that reached it, the runs that had ended left out.
    /// It ends where the longest run ends. `None` when no kept run is `age_ms` long: the job has
    /// outlived every one.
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

    /// The curve of a job `age_ms` old: each point's mean over the kept runs that reached it, or,
    /// when `ended0` is set, over the runs at least `age_ms` long, a run that ended counting 0.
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
        let values = (first..last)
            .map(|point| self.mean_of(&counted, point, !ended0))
            .collect();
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
        let whole = weights.iter().sum::<u128>() << FRACTION_BITS;
        u64::try_from((2 * total + whole) / (2 * whole)).unwrap_or(u64::MAX)
    }

    /// A point's figure in the output unit (millicores or bytes) to [`FRACTION_BITS`] fraction bits,
    /// a CPU figure that is not a whole number of them rounded up: a mean that is exactly half a
    /// millicore over such figures then reaches the half and rounds up, where figures rounded down
    /// would leave it just below.
    fn figure(&self, point: Pt) -> u128 {
        match self.combine {
            Combine::Mean => ((point.num * 1_000) << FRACTION_BITS).div_ceil(point.den * 16),
            Combine::Max => (point.num << 20) << FRACTION_BITS,
        }
    }
}
