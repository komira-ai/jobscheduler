//! What a job's class says of the job, read as the placer's host sum reads it: for a job of a class
//! at an age, its term of one resource at each moment ahead of it ([`JobSizes::ahead_of`]).
//!
//! The term is the class's curve read from the job's age ([`js_sizing::ClassCurve::at`]): at each
//! moment, the mean of the kept runs still running then, weighted by how recently each ended, so
//! what a job is charged at a moment of its age does not change as it ages. CPU in millicores,
//! memory in bytes, with nothing added to it and nothing held to a floor or a ceiling. A job whose
//! class has kept no run of the resource, or that has outlived every run the class kept, has no
//! curve: it is charged its flat figure, which this reads from the history beside the curve (the
//! CPU of the first of its class, its kind and its client that has a CPU sample, the cold CPU of
//! the server when none has, never more than the cores of a host; the memory of its class's last 32
//! samples, [`JobSizes::mean_memory_under`], the cold memory of the server when no history has one)
//! and holds for [`FLAT_TERM_MS`] ([`Ahead::term`]).

use std::collections::BTreeMap;

use js_sizing::{Bounds, ClassCurve, Day, HostSum, JobCurve, JobTerm, Key, TailSpans};
use js_types::sched::FarmTime;
use js_types::{PREDICTION_SLOTS, Slots};

use super::super::{JobSizes, KindCurves, MeanKeys, day_of};

/// How long a job with no curve is charged its flat figure, in milliseconds: as long as a reading of
/// the host carries what its jobs do not account for (the span of the fade, 62 s).
pub(crate) const FLAT_TERM_MS: u64 = 62_000;

/// The resource a class's curve is read as.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Resource {
    /// CPU, in millicores.
    Cpu,
    /// Memory, in bytes.
    Memory,
}

/// What a job's class says of the job's term of one resource ([`JobSizes::ahead_of`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Ahead {
    /// The job's curve from the class's: `None` when the class has no curve or the job has
    /// outlived every run it keeps; empty for a job as old as the longest of them (its term is 0).
    pub(crate) curve: Option<JobCurve>,
    /// Whether the class has a curve: a kept run of the resource, its own or, for CPU, its kind's
    /// under [`KindCurves::On`] and, for memory, its target class's.
    pub(crate) has_run: bool,
    /// What the job is charged flat when it has no curve: in millicores for CPU, in bytes for
    /// memory. A CPU figure the history learned is as it learned it, not held to a host's cores
    /// (the caller holds it, per host); the cold CPU is held to the largest host's.
    pub(crate) flat: u64,
}

impl Ahead {
    /// The job's term: its curve, or its flat figure for [`FLAT_TERM_MS`] when it has none.
    pub(crate) fn term(&self) -> JobCurve {
        let flat = || JobCurve::held(self.flat, FLAT_TERM_MS);
        self.curve.clone().unwrap_or_else(flat)
    }
}

/// The curves a walk has read, so that a class's runs are weighed once for all of its jobs at one
/// farm time; a cache is emptied when the history or the farm time changes (a walk starts one).
#[derive(Debug, Default)]
pub(crate) struct CurveCache {
    curves: BTreeMap<(Key, Resource), Option<ClassCurve>>,
    ended0: bool,
}

impl CurveCache {
    /// Forgets every curve.
    pub(crate) fn clear(&mut self) {
        self.curves.clear();
    }

    /// Reads the curves from now on as placement once read them when `on`, with a run that ended
    /// counting 0 ([`js_sizing::ClassCurve::at_ended0`]), and by the runs still running at each
    /// point otherwise ([`js_sizing::ClassCurve::at`]): the recorder measures the first against the
    /// second, and nothing is placed by the first. The curves read so far are kept.
    pub(crate) fn ended0(&mut self, on: bool) {
        self.ended0 = on;
    }

    /// The curve of `resource` read for the class `key`, when one was read and the class has it.
    fn get(&self, key: &Key, resource: Resource) -> Option<&ClassCurve> {
        self.curves
            .get(&(key.clone(), resource))
            .and_then(Option::as_ref)
    }
}

impl JobSizes {
    /// What the class of a job whose keys are `keys`, `age_ms` old at `now`, says of its `resource`
    /// ([`Ahead`]); `None` while no host's bounds are known. `cache` holds the curves read so far
    /// at `now`.
    ///
    /// The curve is its own class's; a CPU curve is its kind's when the class has none and the
    /// kind mode is [`KindCurves::On`], a memory curve is its target class's when the class has
    /// none. Whatever a class's checks say, a class that has kept a run has its curve.
    pub(crate) fn ahead_of(
        &self,
        keys: &MeanKeys,
        resource: Resource,
        (age_ms, now): (u64, FarmTime),
        cache: &mut CurveCache,
    ) -> Option<Ahead> {
        let bounds = self.bounds.as_ref()?;
        let stand_in = match resource {
            Resource::Cpu => keys
                .fallback
                .as_ref()
                .filter(|_| self.kind_curves() == KindCurves::On),
            Resource::Memory => keys.target.as_ref(),
        };
        let held = self.curve_key(keys, stand_in, (resource, now), cache);
        let curve = held.and_then(|key| cache.get(key, resource));
        let flat = match resource {
            Resource::Cpu => self.flat_cpu_of(keys, day_of(now), bounds),
            Resource::Memory => self.mean_memory_under(keys, day_of(now), bounds),
        };
        let ended0 = cache.ended0;
        let at = |curve: &ClassCurve| {
            if ended0 {
                curve.at_ended0(age_ms)
            } else {
                curve.at(age_ms)
            }
        };
        Some(Ahead {
            curve: curve.and_then(at),
            has_run: curve.is_some(),
            flat,
        })
    }

    /// The curve of the kind of a job of `keys` when the job's class has no CPU curve of its own
    /// and its kind has one, read at age 0, while kinds are taught ([`KindCurves::Off`] teaches
    /// none): the curve a job falls back to under [`KindCurves::On`] and the one a placement
    /// records beside the flat booking under [`KindCurves::Shadow`]. `None` while no host's bounds
    /// are known.
    pub(crate) fn kind_curve_of(
        &self,
        keys: &MeanKeys,
        now: FarmTime,
        cache: &mut CurveCache,
    ) -> Option<JobCurve> {
        self.bounds.as_ref()?;
        let kind = keys.fallback.as_ref().filter(|_| self.teaches_kinds())?;
        self.load(&keys.own, Resource::Cpu, now, cache);
        if cache.get(&keys.own, Resource::Cpu).is_some() {
            return None;
        }
        self.load(kind, Resource::Cpu, now, cache);
        cache.get(kind, Resource::Cpu).and_then(|curve| curve.at(0))
    }

    /// The key whose curve a job of `keys` is read by: its own class's when that has a curve of
    /// `resource`, else `stand_in`'s when that has one; every curve it looked at is in `cache`.
    fn curve_key<'k>(
        &self,
        keys: &'k MeanKeys,
        stand_in: Option<&'k Key>,
        (resource, now): (Resource, FarmTime),
        cache: &mut CurveCache,
    ) -> Option<&'k Key> {
        self.load(&keys.own, resource, now, cache);
        if cache.get(&keys.own, resource).is_some() {
            return Some(&keys.own);
        }
        stand_in.filter(|key| {
            self.load(key, resource, now, cache);
            cache.get(key, resource).is_some()
        })
    }

    /// Reads into `cache` the curve of `resource` the class `key` holds at `now`, unless it is
    /// there.
    fn load(&self, key: &Key, resource: Resource, now: FarmTime, cache: &mut CurveCache) {
        cache
            .curves
            .entry((key.clone(), resource))
            .or_insert_with(|| self.class_curve_of(key, resource, now));
    }

    /// The curve of `resource` the class `key` holds at `now`; `None` while profiles are not kept
    /// or when it has kept no run of the resource.
    fn class_curve_of(&self, key: &Key, resource: Resource, now: FarmTime) -> Option<ClassCurve> {
        let class = self.profiles.as_ref()?.classes.get(key)?;
        let at = now.as_millis();
        match resource {
            Resource::Cpu => {
                ClassCurve::of(&class.cpu, &class.cpu_curves, &TailSpans::default(), at)
            }
            Resource::Memory => {
                ClassCurve::of(&class.memory, &class.memory_curves, &class.memory_spans, at)
            }
        }
    }

    /// What a job whose keys are `keys` is charged flat for its CPU on `day`, in millicores: the
    /// median of the means of the recent runs ([`js_sizing::Summary::curve_cpu_millis`]) of the
    /// first of its class, its fallback class and its client's whole history that has a CPU sample;
    /// else the cold CPU set for its operating system, else the server's, held at the cores of the
    /// largest host. No step, no least booking and no share of a host is applied.
    fn flat_cpu_of(&self, keys: &MeanKeys, day: Day, bounds: &Bounds) -> u64 {
        let chain = [Some(&keys.own), keys.fallback.as_ref(), Some(&keys.client)];
        let summaries = self.sizing();
        let learned = chain
            .into_iter()
            .flatten()
            .find_map(|key| summaries.curve_cpu_millis(key, day, bounds));
        learned.map_or_else(
            || {
                let cold = self.cold_cpu_on.of(&keys.os);
                cold.unwrap_or(self.cold.cpu_millis)
                    .min(u64::from(bounds.node_cpu_millis))
            },
            u64::from,
        )
    }
}

/// The milliseconds one of the first 64 slots of a stored prediction covers.
pub(crate) const PREDICTION_SLOT_MS: u64 = 2_000;

/// What a stored prediction keeps of `curve`, a job's term from its start: its largest figure in
/// each of the first 64 windows of 2 s and in the rest of its life ([`Slots`], so a release that
/// reads the 65 slots of a curve reads this). `None` for a term of fewer or more slots than a
/// prediction holds, which no figure of this module makes.
pub(crate) fn prediction_slots(curve: &JobCurve) -> Option<Slots> {
    let sum = HostSum::new(vec![JobTerm::new(curve.clone())], 0, 0);
    Slots::new(sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS))
}

#[cfg(test)]
#[path = "sizes_profile_ahead_tests.rs"]
mod tests;
