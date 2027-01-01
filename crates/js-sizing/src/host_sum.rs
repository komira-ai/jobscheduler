//! What a host is expected to use at each future moment ([`HostSum`]), and whether a new job fits
//! it: the exact sum of its jobs' step functions ([`JobCurve`]).
//!
//! The host's total at offset `s` (milliseconds from now) is
//! `max(0, sum of the jobs' terms + leases + fade(s) * host)`. A job's term is its curve, either
//! corrected by a signed figure that fades to nothing ([`FADE_PERMILLE`]),
//! `max(0, curve(s) + fade(s) * correction)`, or, for a job that reports what it holds, the larger
//! of its curve and the report at every offset before its curve ends, `max(curve(s), report)`,
//! and nothing after ([`JobTerm::reported`]). `leases` is what the scheduler books on the host
//! beyond its jobs, constant over `s`; `host` is the signed difference between the reading of the
//! whole host and what its jobs and leases account for, faded. Past every curve and past the fade,
//! the total is `max(0, leases)`.
//!
//! Every term is a step function, and two terms of different periods change at their own offsets:
//! the total is held as the list of offsets at which it changes, so a maximum over any interval,
//! a fit and a search for the earliest start are exact, to the millisecond.

use std::collections::BTreeSet;

use crate::job_curve::JobCurve;

/// How much of a correction is still there `k * 2` seconds ahead, in thousandths, for `k` from 0
/// to 30; nothing from 62 s on. MEASURED over three hours of the farm's ended jobs on its five
/// 88-core Linux hosts (`docs/design/placement-profiles-live.md`, "The packing rule"): the
/// regression on itself of what the jobs on a host used beyond what they booked, second by second,
/// at lags of 2 to 60 s (0.76 at 2 s, 0.59 at 4 s, 0.48 at 6 s, 0.39 at 8 s, 0.34 at 10 s, 0.29 at
/// 12 s, 0.20 at 16 s, 0.15 at 20 s, 0.10 at 30 and 40 s, 0.02 at 60 s), joined by straight lines.
pub const FADE_PERMILLE: [u64; 31] = [
    1000, 760, 590, 480, 390, 340, 290, 245, 200, 175, 150, 140, 130, 120, 110, 100, 100, 100, 100,
    100, 100, 92, 84, 76, 68, 60, 52, 44, 36, 28, 20,
];

/// The milliseconds one entry of [`FADE_PERMILLE`] covers.
pub(crate) const FADE_STEP_MS: u64 = 2_000;

/// The thousandths of a correction still there `s_ms` ahead ([`FADE_PERMILLE`]): 0 from 62 s on.
#[must_use]
pub(crate) fn fade_permille(s_ms: u64) -> u64 {
    usize::try_from(s_ms / FADE_STEP_MS)
        .ok()
        .and_then(|step| FADE_PERMILLE.get(step))
        .copied()
        .unwrap_or(0)
}

/// `correction` faded to `s_ms` ahead ([`FADE_PERMILLE`]), rounded up (toward the larger figure)
/// whether it is positive or negative.
#[must_use]
pub fn faded(correction: i64, s_ms: u64) -> i64 {
    let scaled = i128::from(correction) * i128::from(fade_permille(s_ms));
    (scaled + 999).div_euclid(1_000) as i64
}

/// One job's term of the host's total: its curve, a correction (signed, in the curve's unit) that
/// fades over the first 62 s, and what the job reports it holds, which the term is never below
/// while the curve runs. A term starts now, or at a later offset: a job held to start there, which
/// uses nothing before it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobTerm {
    curve: JobCurve,
    correction: i64,
    /// What the job reports it holds now: the term is at least this at every offset before the
    /// curve's end, and is not raised by it after (0 for a job that reports nothing).
    report: u64,
    /// The offset, from now, at which the curve's first point begins.
    start_ms: u64,
}

impl JobTerm {
    /// A job with no correction: the host's reading says nothing of it.
    #[must_use]
    pub fn new(curve: JobCurve) -> Self {
        Self::corrected(curve, 0)
    }

    /// A job with the given correction.
    #[must_use]
    pub fn corrected(curve: JobCurve, correction: i64) -> Self {
        Self {
            curve,
            correction,
            report: 0,
            start_ms: 0,
        }
    }

    /// A job expected to start `start_ms` from now, with no correction: 0 before then, and its
    /// curve from then on, read from its first point.
    #[must_use]
    pub fn starting(curve: JobCurve, start_ms: u64) -> Self {
        Self {
            curve,
            correction: 0,
            report: 0,
            start_ms,
        }
    }

    /// A job that reports holding `report` now: at every offset before its curve ends, the larger
    /// of its curve there and the report, and nothing after. A report only raises the term: one
    /// below the curve leaves the curve, and one above it is held, not added to a later rise of the
    /// curve. The job is charged what it holds for as long as it is predicted to run.
    #[must_use]
    pub fn reported(curve: JobCurve, report: u64) -> Self {
        Self {
            curve,
            correction: 0,
            report,
            start_ms: 0,
        }
    }

    /// The job's curve.
    #[must_use]
    pub fn curve(&self) -> &JobCurve {
        &self.curve
    }

    /// The job's correction now.
    #[must_use]
    pub fn correction(&self) -> i64 {
        self.correction
    }

    /// The job's term `s_ms` ahead: its curve from its start and its faded correction, never
    /// below 0, and never below its report before its curve ends.
    #[must_use]
    pub fn at(&self, s_ms: u64) -> u64 {
        self.corrected_at(s_ms).max(self.report_at(s_ms))
    }

    /// The job's curve from its start and its faded correction `s_ms` ahead, never below 0: its
    /// term without its report.
    fn corrected_at(&self, s_ms: u64) -> u64 {
        let curve = s_ms
            .checked_sub(self.start_ms)
            .map_or(0, |since| self.curve.value_at(since));
        let held = i128::from(curve) + i128::from(faded(self.correction, s_ms));
        u64::try_from(held.max(0)).unwrap_or(u64::MAX)
    }

    /// The report `s_ms` ahead: the report while the curve runs, 0 before the term starts and from
    /// the curve's end on.
    fn report_at(&self, s_ms: u64) -> u64 {
        let running = s_ms
            .checked_sub(self.start_ms)
            .is_some_and(|since| since < self.curve.end_ms());
        if running { self.report } else { 0 }
    }

    /// What the job's corrections add to its curve `s_ms` ahead: its faded correction, and what its
    /// report lifts the term above that.
    fn correction_at(&self, s_ms: u64) -> i128 {
        let lifted = self.at(s_ms).saturating_sub(self.corrected_at(s_ms));
        i128::from(faded(self.correction, s_ms)) + i128::from(lifted)
    }
}

/// The largest total over an interval and where it is first reached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Peak {
    /// The largest total.
    pub total: u64,
    /// The first offset at which the total is that large: the start of the interval or of the
    /// step of the total that reaches it.
    pub at_ms: u64,
}

/// Why a job does not fit: the first of its points that does not, and the figures there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Binding {
    /// The index of the new job's point.
    pub point: usize,
    /// Where the point starts, from now (the start of the new job's point plus its start offset).
    pub from_ms: u64,
    /// The offset, from now, of the start of the step of the host's total where it is largest over
    /// the point (or the point's start, when that step began before it).
    pub at_ms: u64,
    /// The host's total there.
    pub total: u64,
    /// The new job's figure at the point.
    pub new_term: u64,
    /// What the corrections add to the total there: the host's and the jobs', faded, and what the
    /// jobs' reports lift their terms above their curves.
    pub correction: i64,
    /// The limit the total and the new figure exceed together.
    pub limit: u64,
}

/// A host's total over the offsets ahead: its jobs' terms, what the scheduler books beyond them
/// and the host's own signed term (the module docs).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostSum {
    terms: Vec<JobTerm>,
    leases: u64,
    host: i64,
    /// The offsets at which the sum of the terms, the leases and the faded host term changes and
    /// its value from each, before it is held at 0, from offset 0; the last holds for ever. Adding
    /// a term adds its steps to these, so a term costs its own steps and not a pass over every
    /// other term.
    raw: Vec<(u64, i128)>,
    /// The offsets at which the total changes and its value from each, from offset 0; the last
    /// holds for ever.
    steps: Vec<(u64, u64)>,
}

impl HostSum {
    /// The sum of `terms`, `leases` and `host` (the module docs).
    #[must_use]
    pub fn new(terms: Vec<JobTerm>, leases: u64, host: i64) -> Self {
        let fade_cuts = (0..=FADE_PERMILLE.len() as u64).map(|step| step * FADE_STEP_MS);
        let mut raw: Vec<(u64, i128)> = Vec::new();
        for at in fade_cuts {
            let value = i128::from(leases) + i128::from(faded(host, at));
            if raw.last().map(|step| step.1) != Some(value) {
                raw.push((at, value));
            }
        }
        let mut sum = Self {
            terms: Vec::with_capacity(terms.len()),
            leases,
            host,
            raw,
            steps: Vec::new(),
        };
        sum.set_steps();
        for term in terms {
            sum.add(term);
        }
        sum
    }

    /// Adds a job's term, as a job placed in the same walk is.
    pub fn add(&mut self, term: JobTerm) {
        let mut cuts: BTreeSet<u64> = self.raw.iter().map(|step| step.0).collect();
        let start = term.start_ms;
        for (from, to, _) in term.curve.steps() {
            cuts.extend([from, to].map(|at| at.saturating_add(start)));
        }
        if term.correction != 0 {
            cuts.extend((0..=FADE_PERMILLE.len() as u64).map(|step| step * FADE_STEP_MS));
        }
        let mut raw: Vec<(u64, i128)> = Vec::with_capacity(cuts.len());
        for at in cuts {
            let value = self.raw_at(at) + i128::from(term.at(at));
            if raw.last().map(|step| step.1) != Some(value) {
                raw.push((at, value));
            }
        }
        self.raw = raw;
        self.terms.push(term);
        self.set_steps();
    }

    /// The jobs' terms.
    #[must_use]
    pub fn terms(&self) -> &[JobTerm] {
        &self.terms
    }

    /// What the scheduler holds on the host beyond its jobs, at every offset.
    #[must_use]
    pub fn leases(&self) -> u64 {
        self.leases
    }

    /// The sum before it is held at 0, `s_ms` ahead.
    fn raw_at(&self, s_ms: u64) -> i128 {
        self.raw[self.raw.partition_point(|step| step.0 <= s_ms) - 1].1
    }

    /// Sets the total's steps from the sum before it is held at 0.
    fn set_steps(&mut self) {
        let mut steps: Vec<(u64, u64)> = Vec::with_capacity(self.raw.len());
        for &(at, sum) in &self.raw {
            let total = u64::try_from(sum.max(0)).unwrap_or(u64::MAX);
            if steps.last().map(|step| step.1) != Some(total) {
                steps.push((at, total));
            }
        }
        self.steps = steps;
    }

    /// The step the total is in at `s_ms`.
    fn step_at(&self, s_ms: u64) -> usize {
        self.steps.partition_point(|step| step.0 <= s_ms) - 1
    }

    /// The total `s_ms` ahead.
    #[must_use]
    pub fn total_at(&self, s_ms: u64) -> u64 {
        self.steps[self.step_at(s_ms)].1
    }

    /// What the corrections add to the total `s_ms` ahead: the host's and the jobs', each faded, and
    /// what the jobs' reports lift their terms above their curves (the total's clamps at 0 are not
    /// part of it).
    #[must_use]
    pub fn correction_at(&self, s_ms: u64) -> i64 {
        let jobs: i128 = self.terms.iter().map(|term| term.correction_at(s_ms)).sum();
        let sum = jobs + i128::from(faded(self.host, s_ms));
        sum.clamp(i128::from(i64::MIN), i128::from(i64::MAX)) as i64
    }

    /// The offset after which the total no longer changes.
    #[cfg(test)]
    #[must_use]
    pub(crate) fn horizon_ms(&self) -> u64 {
        self.steps.last().map_or(0, |step| step.0)
    }

    /// The largest total over `from_ms..to_ms` (`to_ms` after `from_ms`).
    #[must_use]
    pub fn max_over(&self, from_ms: u64, to_ms: u64) -> Peak {
        let first = self.step_at(from_ms);
        let mut peak = Peak {
            total: self.steps[first].1,
            at_ms: from_ms,
        };
        for &(at_ms, total) in &self.steps[first + 1..] {
            if at_ms >= to_ms {
                break;
            }
            if total > peak.total {
                peak = Peak { total, at_ms };
            }
        }
        peak
    }

    /// The largest total over each of `count` windows of `width_ms` from now, the last one open
    /// ended: the window `k` covers offsets `k * width_ms` to `(k + 1) * width_ms`, and the last
    /// covers every offset from `(count - 1) * width_ms` on. No window for a `count` of 0.
    #[must_use]
    pub fn peaks(&self, width_ms: u64, count: usize) -> Vec<u64> {
        let width_ms = width_ms.max(1);
        (0..count)
            .map(|window| {
                let from = (window as u64).saturating_mul(width_ms);
                let to = if window + 1 == count {
                    u64::MAX
                } else {
                    from.saturating_add(width_ms)
                };
                self.max_over(from, to).total
            })
            .collect()
    }

    /// The largest total over all offsets, and the first offset it is reached at.
    #[must_use]
    pub fn peak(&self) -> Peak {
        self.max_over(0, u64::MAX)
    }

    /// Whether `new`, started `start_ms` from now, fits under `limit`: at every point of it that
    /// is above 0, the largest total over the point plus the point's figure is at most `limit`. A
    /// point of 0 is not tested, whatever the host's total there. The first point that does not
    /// fit is the binding one.
    pub fn fit(&self, new: &JobCurve, start_ms: u64, limit: u64) -> Result<(), Binding> {
        let points = new.steps().enumerate().filter(|(_, step)| step.2 > 0);
        for (point, (from, to, new_term)) in points {
            let from_ms = start_ms.saturating_add(from);
            let peak = self.max_over(from_ms, start_ms.saturating_add(to));
            if u128::from(peak.total) + u128::from(new_term) > u128::from(limit) {
                return Err(Binding {
                    point,
                    from_ms,
                    at_ms: peak.at_ms,
                    total: peak.total,
                    new_term,
                    correction: self.correction_at(peak.at_ms),
                    limit,
                });
            }
        }
        Ok(())
    }

    /// The largest, over the points of `new` started now, of the largest total over the point plus
    /// the point's figure: how full the host gets with the job on it. The total now for a job that
    /// uses nothing.
    #[must_use]
    pub fn fullest(&self, new: &JobCurve) -> u64 {
        new.steps()
            .map(|(from, to, new_term)| self.max_over(from, to).total.saturating_add(new_term))
            .max()
            .unwrap_or_else(|| self.total_at(0))
    }

    /// The earliest start of `new` at or after `from_ms` from now at which it fits under `limit`
    /// ([`HostSum::fit`]); `None` when it fits at no start from `from_ms` on. Past the last step the
    /// total is constant, so that is when it does not fit even once every job has ended and the
    /// fade is gone; but where a negative reading correction lowers the total early on, it can fit
    /// there (so a start from 0 is `Some`) and at no start from a later `from_ms`.
    ///
    /// When `new` does not fit at `from_ms`, each of its points above 0 rules out the starts at
    /// which the point meets a run of steps whose total is over what the point leaves of `limit`
    /// (a point over `[from, to)` meets a run over `[a, b)` from every start `t` with
    /// `a < t + to` and `t + from < b`), and the earliest start is the first one no point rules
    /// out: one pass over the steps a point, whatever the number of steps down.
    #[must_use]
    pub fn earliest_start_from(&self, new: &JobCurve, limit: u64, from_ms: u64) -> Option<u64> {
        if self.fit(new, from_ms, limit).is_ok() {
            return Some(from_ms);
        }
        let mut ruled_out: Vec<(u64, u64)> = Vec::new();
        for (from, to, value) in new.steps().filter(|step| step.2 > 0) {
            let room = limit.checked_sub(value)?;
            let mut at = 0;
            while let Some(&(begins, total)) = self.steps.get(at) {
                at += 1;
                if total <= room {
                    continue;
                }
                while self.steps.get(at).is_some_and(|step| step.1 > room) {
                    at += 1;
                }
                let lowest = (begins + 1).saturating_sub(to);
                let past = self
                    .steps
                    .get(at)
                    .map_or(u64::MAX, |step| step.0.saturating_sub(from));
                ruled_out.push((lowest, past));
            }
        }
        ruled_out.sort_unstable();
        let mut start = from_ms;
        for (lowest, past) in ruled_out {
            if lowest > start {
                break;
            }
            start = start.max(past);
        }
        (start != u64::MAX).then_some(start)
    }
}
