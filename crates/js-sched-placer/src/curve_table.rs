//! A curve host's CPU as the walk judges it: the host's sum over time ([`HostSum`]) in millicores,
//! with the host's cores as its limit.
//!
//! A host the settings book by curve has, for each walk, a table whose total at offset `s` is what
//! its running jobs are predicted to use `s` from now, each at its own age, plus what the scheduler
//! holds on it beyond them, plus the reading's correction faded in ([`HostSum`]). A job's term, and
//! a new job's, is held to the host's cores at every point: a job uses at most every core the host
//! has, so a curve whose peak is above them is the host's cores there and no more, and fits the
//! host once nothing else is predicted there. The host's own use with no job running is in no sum:
//! a reading no job ran in adds nothing above 0 (`curve_reading.rs`). The limit is the host's
//! cores: the CPU slack (`--cpu-slack`) is the setting of a host judged by the scheduler's own
//! test.

use js_sched::{CurveTerms, Refusal, RefusalKind};
use js_sizing::{HostSum, JobCurve, JobTerm, Peak};
use js_types::PREDICTION_SLOTS;

use super::super::memory_room::FOR_LIFE_MS;
use crate::curves::{SumView, TermTotals};
use crate::sizes::PREDICTION_SLOT_MS;

/// A curve host's CPU, in millicores, over the offsets ahead.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::engine) struct HostTable {
    /// What the host's jobs and leases are predicted to use at each offset, the readings'
    /// correction faded in.
    sum: HostSum,
    /// The host's cores, in millicores: the most a job can use there at any offset, and the limit
    /// of the sum.
    cores: u64,
    /// What the live jobs' terms the table was built with add up to, by the history each is read
    /// from: not the jobs the walk adds.
    terms: TermTotals,
}

impl HostTable {
    /// The table of `sum` on a host of `cores` millicores.
    pub(super) fn new(sum: HostSum, cores: u64) -> Self {
        let terms = TermTotals::new();
        Self { sum, cores, terms }
    }

    /// The table with `terms`, what the live jobs' terms of its sum add up to by the history each
    /// is read from.
    pub(super) fn with_terms(self, terms: TermTotals) -> Self {
        Self { terms, ..self }
    }

    /// What the live jobs' terms the table was built with add up to, by the history each is read
    /// from.
    pub(in crate::engine) fn terms(&self) -> &TermTotals {
        &self.terms
    }

    /// The most the host may be predicted to use at an offset: its cores.
    pub(super) fn limit(&self) -> u64 {
        self.cores
    }

    /// `term` with each point held to the host's cores.
    pub(super) fn held(&self, term: &JobCurve) -> JobCurve {
        term.capped(self.cores)
    }

    /// What the scheduler holds on the host beyond its jobs, at every offset.
    pub(super) fn leases(&self) -> u64 {
        self.sum.leases()
    }

    /// Whether a new job's `term`, started now and held to the host's cores, fits at every point
    /// where it is above 0.
    pub(super) fn fits(&self, term: &JobCurve) -> bool {
        self.sum.fit(&self.held(term), 0, self.cores).is_ok()
    }

    /// Why a new job's `term`, started now and held to the host's cores, does not fit: a refusal
    /// that names the sum at the first point that does not, the job's figure there, the limit, the
    /// offset at which the sum is largest over the point and the readings' correction in it
    /// ([`CurveTerms`]). `None` when it fits.
    pub(super) fn first_over(&self, term: &JobCurve) -> Option<Refusal> {
        let over = self.sum.fit(&self.held(term), 0, self.cores).err()?;
        Some(Refusal {
            kind: RefusalKind::CpuCurve,
            counted: over.total,
            new: over.new_term,
            limit: over.limit,
            measured_cpu_millis: None,
            terms: Some(CurveTerms {
                offset_ms: over.at_ms,
                correction: i128::from(over.correction),
            }),
        })
    }

    /// The first start at or after `from_ms`, in milliseconds from now, from which a new job's
    /// `term`, held to the host's cores, fits at every point where it is above 0
    /// ([`HostSum::earliest_start_from`]); `None` when it fits from no start, even once every job
    /// has ended and the fade is gone, and when its first point above 0 would come only where a
    /// job charged for its life ends ([`FOR_LIFE_MS`]), which is no moment the host has room.
    pub(super) fn earliest(&self, term: &JobCurve, from_ms: u64) -> Option<u64> {
        let held = self.held(term);
        let lead = held
            .steps()
            .find(|step| step.2 > 0)
            .map_or(0, |step| step.0);
        let start = self.sum.earliest_start_from(&held, self.cores, from_ms);
        start.filter(|start| start.saturating_add(lead) < FOR_LIFE_MS)
    }

    /// The fullest the sum gets over a new job's `term`, held to the host's cores, with the term
    /// added ([`HostSum::fullest`]). The walk offers a job first the curve host where this is the
    /// lowest ([`super::Engine::by_curve`]), and the pack limit reads it as the host's booked CPU.
    pub(super) fn fullest(&self, term: &JobCurve) -> u64 {
        self.sum.fullest(&self.held(term))
    }

    /// The largest total the sum reaches over all offsets, and where it first does.
    pub(in crate::engine) fn peak(&self) -> Peak {
        self.sum.peak()
    }

    /// The total `s_ms` ahead ([`HostSum::total_at`]).
    pub(in crate::engine) fn total_at(&self, s_ms: u64) -> u64 {
        self.sum.total_at(s_ms)
    }

    /// The sum as `/metrics` reads it: the total now, the largest total and where it first is.
    pub(in crate::engine) fn view(&self) -> SumView {
        let peak = self.peak();
        SumView {
            now: self.sum.total_at(0),
            max: peak.total,
            max_offset_ms: peak.at_ms,
        }
    }

    /// The table with a job that waits for the host in it: its `term`, held to the host's cores,
    /// from `start_ms` from now, when it is expected to start ([`JobTerm::starting`]).
    pub(in crate::engine) fn with_waiter(&self, term: &JobCurve, start_ms: u64) -> Self {
        let mut with = self.clone();
        with.sum.add(JobTerm::starting(self.held(term), start_ms));
        with
    }

    /// Adds a job placed now, its `term` held to the host's cores, with no correction.
    pub(super) fn add(&mut self, term: &JobCurve) {
        self.sum.add(JobTerm::new(self.held(term)));
    }

    /// The sum as a stored prediction records it, in the 65 slots it keeps (the first 64 of 2 s and
    /// one of the rest, each the largest total over it), less what the scheduler holds beyond the
    /// jobs, which the prediction keeps apart ([`HostTable::leases`]).
    pub(super) fn projected(&self) -> Vec<u64> {
        let leases = self.sum.leases();
        let totals = self.sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS);
        totals
            .into_iter()
            .map(|total| total.saturating_sub(leases))
            .collect()
    }
}

#[cfg(test)]
impl HostTable {
    /// The sum now.
    pub(super) fn now(&self) -> u64 {
        self.sum.total_at(0)
    }

    /// What the readings add to the total `s_ms` ahead ([`HostSum::correction_at`]).
    pub(super) fn correction_at(&self, s_ms: u64) -> i64 {
        self.sum.correction_at(s_ms)
    }
}

#[cfg(test)]
#[path = "curve_table_tests.rs"]
mod tests;
