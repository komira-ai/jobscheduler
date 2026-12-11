//! The open files a job that asks for none is charged, learned from its class's runs.
//!
//! A run's result reports the most open files its processes held together at one sample (a
//! Mac's native job, [`js_jobs::ResourceUsage::peak_open_files`]). The engine keeps the last
//! [`RUNS_KEPT`] such peaks of each class ([`JobSizes::key_of`]), whatever the run's outcome,
//! from the runs freed while it serves (a peak of zero, a sample that saw no process, says
//! nothing and is not kept); they are not stored, so after a restart a class is
//! charged its host's default until one of its runs is freed again.
//!
//! A job whose needs ask for no open files is walked asking for its class's learned charge:
//! the largest of the peaks kept, plus a quarter for its next run's growth, at least the
//! largest default of the hosts offered to the pass (a learned charge never holds a job below
//! what a job that asks for nothing gets, as the peaks come from samples about a second apart
//! and can miss a short burst), and held to the most one job may be charged on any host
//! offered, so that a class whose runs came near that ceiling is still capable of a host. A class
//! with no peak kept, and a job that asks for its own number, are walked as they are: the
//! host charges the first its default ([`js_caps::HostOpenFiles::charge`]).

use std::collections::{BTreeMap, VecDeque};

use js_jobs::{JobRecord, Needs};
use js_sizing::{Day, Key};
use js_types::{HostId, MAX_OPEN_FILES, MIN_OPEN_FILES};

use super::Engine;
use crate::room::OpenHost;
use crate::sizes::JobSizes;

/// The runs of a class whose peaks are kept.
pub(crate) const RUNS_KEPT: usize = 16;

/// The last peaks of open files of each class's runs.
#[derive(Debug, Clone, Default)]
pub(crate) struct LearnedOpenFiles {
    peaks: BTreeMap<Key, VecDeque<u64>>,
}

impl LearnedOpenFiles {
    /// Keeps the open-file peak `job`'s result reports under its class, dropping the class's
    /// oldest when it keeps [`RUNS_KEPT`]; a job whose result reports none keeps nothing.
    pub(crate) fn learn(&mut self, job: &JobRecord) {
        let usage = job.result.as_ref().and_then(|result| result.usage);
        let peak = usage.and_then(|used| used.peak_open_files);
        let Some(peak) = peak.filter(|peak| *peak > 0) else {
            return;
        };
        let peaks = self.peaks.entry(JobSizes::key_of(job)).or_default();
        if peaks.len() == RUNS_KEPT {
            peaks.pop_front();
        }
        peaks.push_back(peak);
    }

    /// The charge `job`'s class has learned, held to `bounds` (the floor, then the ceiling):
    /// the largest peak kept plus a quarter, from [`MIN_OPEN_FILES`] to [`MAX_OPEN_FILES`],
    /// at least the floor and at most the ceiling (the ceiling wins); `None` when it keeps none.
    pub(crate) fn charge(&self, job: &JobRecord, bounds: Option<(u64, u64)>) -> Option<u64> {
        let largest = self.peaks.get(&JobSizes::key_of(job))?.iter().max()?;
        let charge = largest.saturating_add(largest.div_ceil(4));
        let charge = charge.clamp(MIN_OPEN_FILES, MAX_OPEN_FILES);
        Some(bounds.map_or(charge, |(floor, ceiling)| {
            charge.max(floor).min(ceiling.max(MIN_OPEN_FILES))
        }))
    }

    /// `job` asking for its class's learned charge, held to `bounds`, when its needs ask for
    /// a share and no open files and the class has learned one; else `job` as it is.
    pub(crate) fn sized(&self, mut job: JobRecord, bounds: Option<(u64, u64)>) -> JobRecord {
        let Needs::Shape(resources) = &job.spec.needs else {
            return job;
        };
        if resources.open_files() != 0 {
            return job;
        }
        if let Some(charge) = self.charge(&job, bounds) {
            job.spec.needs = Needs::Shape(resources.clone().with_open_files(charge));
        }
        job
    }
}

/// The bounds of a learned charge on the hosts `open`: the largest default of their open-file
/// tables, and the most one job may be charged on any of them; `None` when no host books open
/// files.
pub(crate) fn bounds_of<'a>(open: impl IntoIterator<Item = &'a OpenHost>) -> Option<(u64, u64)> {
    let tables = open.into_iter().filter_map(|offer| offer.open_files);
    tables
        .map(|table| (table.default(), table.per_job()))
        .reduce(|(floor, ceiling), (default, per_job)| (floor.max(default), ceiling.max(per_job)))
}

impl Engine {
    /// `job` as the walk of a pass offering `open` books it on `day`: sized from its class's
    /// history ([`JobSizes::sized`]), then asking for its class's learned open files.
    pub(super) fn sized_job<'a>(
        &self,
        job: &JobRecord,
        day: Day,
        open: impl IntoIterator<Item = (&'a HostId, &'a OpenHost)>,
    ) -> JobRecord {
        let bounds = bounds_of(open.into_iter().map(|(_, offer)| offer));
        self.open_files.sized(self.sizes.sized(job, day), bounds)
    }

    /// Keeps the open-file peak of `job`, a run freed while the engine serves
    /// ([`LearnedOpenFiles::learn`]).
    pub(crate) fn learn_open_files(&mut self, job: &JobRecord) {
        self.open_files.learn(job);
    }
}

#[cfg(test)]
#[path = "open_files_learned_tests.rs"]
mod tests;
