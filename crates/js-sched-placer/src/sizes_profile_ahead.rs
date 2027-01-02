//! What a job's class says of the job, read as the placer's host sum reads it: for a job of a class
//! at an age, its term of one resource at each moment ahead of it ([`JobSizes::ahead_of`]).
//!
//! The term is the class's curve read from the job's age ([`js_sizing::ClassCurve::at`]): at each
//! moment, over the kept runs still running then, weighted by how recently each ended, their mean
//! for CPU and, for memory, the largest mean over the runs at least as long as one of them, so
//! what a job is charged at a moment of its age does not change as it ages. CPU in millicores,
//! memory in bytes, with nothing added to it and nothing held to a floor or a ceiling.
//!
//! A CPU curve is the first that has kept a CPU run of the job's class's, its target class's (its
//! sibling actions', in every kind mode), its target kind class's (every action of its target its
//! kind's program ran, [`JobSizes::target_kind_key_of`]) and (under [`KindCurves::On`]) its kind's:
//! a new action is read by what its siblings used, then by what its target's other actions of its
//! kind used, and by its kind, which mixes every target of the kind, the largest compiles with the
//! smallest, only when its target has kept no run of the kind. Read at the job's age a mixed kind
//! is the mean of its runs at least that long, which past the short compiles are the long ones
//! alone, whatever the job's own target uses. A job none of whose classes has kept a CPU
//! run, or that has outlived every run of the one it is read by, has no curve and is charged its
//! flat CPU (the CPU of the first of its class, its target class, its target kind class, its kind
//! and its client that has a CPU sample, the cold CPU of the server when none has, never more than
//! the cores of a host) for [`FLAT_TERM_MS`] ([`Ahead::term`]).
//!
//! A memory curve is read by one of a job's classes. A job whose own class has kept a memory run is
//! read by its own class's curve alone: the curve to its end, where the class's runs end, and 0
//! past it, with no curve of its target class, target kind class or kind following it, whose late
//! part is the target's largest compiles. A job that has outlived every run its own class kept (or
//! is as old as the longest) has no curve: its memory is its flat figure (its class's last 32
//! samples' mean, [`JobSizes::mean_memory_under`], the cold memory of the server when no history
//! has one), which the host's memory sum charges for as long as the job runs (`crate::engine`'s
//! `memory_sum`). A job whose own class has kept no run and measured no memory figure (a new
//! action) is read by the first, of its
//! target class's, its target kind class's and (under [`KindCurves::On`]) its kind's, that has a
//! point at the job's age, and past that curve's end by the next of them that lasts longer
//! ([`followed_by`]), the curve it is read by once it is that old: a class's runs to finish first
//! are its shortest, and a job that outlives them would otherwise be placed as if it ended with
//! them, then charged its kin's runs once it is older, with no new placement. A job read by the
//! last of them, or by one none after it outlasts, ends where that curve's runs end; a job neither
//! has a point for has no curve and is charged its flat figure as above.
//!
//! A class whose profile keeps no memory run but whose runs measured a memory figure (its fresh
//! summary's mean, else the lower bound of its cancelled or lost runs,
//! [`JobSizes::measured_memory`]: the profiles' bound dropped the class, as it
//! drops a class whose last run is hours old once the farm's classes fill it, or none of its runs
//! recorded a whole series) ends the chain where it stands: no class after it is read, and a job
//! with no curve before it is charged, as its flat figure for as long as it runs, the most that
//! class's last 32 runs measured (`js_sizing::Summaries::max_memory`, its largest sample or its
//! bound, held at the most memory a host has), with no margin. A class whose ended runs were all
//! cancelled is so charged its bound. A coverage compile whose own runs held 16 GB is so charged what they
//! held, not its target's test compiles' curve, which its target kind class keeps; a new action
//! whose target class is so dropped is charged the most its target's coverage compiles held.
//!
//! Whichever of these a job's memory term is, it is never below the lower bound of its own class
//! ([`JobSizes::at_least_bound`]): the most a recent run of the class held before it was cancelled
//! or lost. A term whose largest figure is below the bound is the bound, flat, for as long as the
//! job runs; any other term is as above.

use std::collections::BTreeMap;
use std::sync::Arc;

use js_sizing::{Bounds, ClassCurve, Day, HostSum, JobCurve, JobTerm, Key, TailSpans};
use js_types::sched::FarmTime;
use js_types::{PREDICTION_SLOTS, Slots};

use super::super::{JobSizes, KindCurves, MeanKeys, day_of};
use crate::curves::TermSource;

/// How long a job with no CPU curve is charged its flat CPU, in milliseconds: as long as a reading
/// of the host carries what its jobs do not account for (the span of the fade, 62 s). A job with no
/// memory curve is charged its flat memory for as long as it runs (`crate::engine`'s
/// `memory_sum`).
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
    /// Whether the class has a curve: a kept run of the resource, its own, its target class's, its
    /// target kind class's or (under [`KindCurves::On`]) its kind's.
    pub(crate) has_run: bool,
    /// What the job is charged flat when it has no curve: in millicores for CPU, in bytes for
    /// memory. A CPU figure the history learned is as it learned it, not held to a host's cores
    /// (the caller holds it, per host); the cold CPU is held to the largest host's.
    pub(crate) flat: u64,
    /// The class [`Ahead::curve`] is read from now, [`TermSource::Flat`] when the job has no curve.
    pub(crate) source: TermSource,
}

impl Ahead {
    /// The job's CPU term: its curve, or its flat figure for [`FLAT_TERM_MS`] when it has none.
    pub(crate) fn term(&self) -> JobCurve {
        let flat = || JobCurve::held(self.flat, FLAT_TERM_MS);
        self.curve.clone().unwrap_or_else(flat)
    }
}

/// The curves a walk has read, so that a class's runs are weighed once for all of its jobs at one
/// farm time, and what [`JobSizes::ahead_of`] answered for the jobs of each set of keys, so that
/// the jobs of one class at one age are read once; a cache is emptied when the history or the farm
/// time changes (a walk starts one). It keeps, from one walk to the next, the curves the last walk
/// read: a class whose profiles are as they were and whose runs weigh as they did at the last is
/// read by the curve made then, which is the curve it would make now.
#[derive(Debug, Default)]
pub(crate) struct CurveCache {
    curves: BTreeMap<Resource, BTreeMap<Key, Option<Arc<ClassCurve>>>>,
    ahead: BTreeMap<MeanKeys, BTreeMap<Read, Option<Ahead>>>,
    kept: BTreeMap<Resource, BTreeMap<Key, Kept>>,
    ended0: bool,
}

/// A class's curve made at a walk, kept for the next ([`CurveCache`]).
#[derive(Debug)]
struct Kept {
    /// The stamp of the class's profiles it was made from.
    stamp: u64,
    /// The weights of the class's kept runs it was made with.
    weights: Vec<u64>,
    /// The curve: `None` for a class with no kept run.
    curve: Option<Arc<ClassCurve>>,
    /// Whether a walk read it since the cache was last emptied.
    read: bool,
}

/// What a reading of [`JobSizes::ahead_of`] was asked besides the keys: the resource, the age and
/// the farm time, in milliseconds, and whether ended runs counted 0.
type Read = (Resource, u64, u64, bool);

impl CurveCache {
    /// Forgets every curve and every reading, but for the curves read since it was last emptied,
    /// which are kept for the next walk.
    pub(crate) fn clear(&mut self) {
        self.curves.clear();
        self.ahead.clear();
        for kept in self.kept.values_mut() {
            kept.retain(|_, kept| std::mem::take(&mut kept.read));
        }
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
        let curves = self.curves.get(&resource);
        curves
            .and_then(|curves| curves.get(key))
            .and_then(Option::as_deref)
    }
}

impl JobSizes {
    /// What the class of a job whose keys are `keys`, `age_ms` old at `now`, says of its `resource`
    /// ([`Ahead`]); `None` while no host's bounds are known. `cache` holds the curves read so far
    /// at `now`, and what this answered for the same keys at the same age: the jobs of one class
    /// are read once.
    ///
    /// A CPU curve is the first of its own class's, its target class's, its target kind class's and
    /// (under [`KindCurves::On`]) its kind's that has kept a CPU run, read at `age_ms`: a job that
    /// has outlived that one's runs has no curve, and is not read by the next. A memory curve is
    /// its own class's alone when that has kept a run (none past its end, and none once the job has
    /// outlived every run: its flat figure); for a class that has kept none it is the first of the
    /// target class's, the target kind class's and the kind's with a point at `age_ms`, followed
    /// past its end by the next that lasts longer ([`followed_by`]). A class of the memory chain
    /// with no curve but a memory figure its runs measured ([`JobSizes::measured_memory`]) ends the
    /// chain: no curve after it is read, and a job none of whose classes before it has one has no
    /// curve (its flat figure). Whatever a class's checks say, a class that has kept a run has its
    /// curve. A memory term whose largest figure is below the lower bound of the job's own class is
    /// that bound, flat ([`JobSizes::at_least_bound`]).
    pub(crate) fn ahead_of(
        &self,
        keys: &MeanKeys,
        resource: Resource,
        (age_ms, now): (u64, FarmTime),
        cache: &mut CurveCache,
    ) -> Option<Ahead> {
        let asked = (resource, age_ms, now.as_millis(), cache.ended0);
        let read = cache.ahead.get(keys).and_then(|reads| reads.get(&asked));
        if let Some(read) = read {
            return read.clone();
        }
        let read = self.ahead_read(keys, resource, (age_ms, now), cache);
        let reads = cache.ahead.entry(keys.clone()).or_default();
        reads.insert(asked, read.clone());
        read
    }

    /// [`JobSizes::ahead_of`], read from the curves in `cache` rather than from what it answered
    /// before.
    fn ahead_read(
        &self,
        keys: &MeanKeys,
        resource: Resource,
        (age_ms, now): (u64, FarmTime),
        cache: &mut CurveCache,
    ) -> Option<Ahead> {
        counted!("ahead.read", 1);
        let bounds = self.bounds.as_ref()?;
        let kind = keys
            .fallback
            .as_ref()
            .filter(|_| self.kind_curves() == KindCurves::On);
        let ended0 = cache.ended0;
        let at = |curve: &ClassCurve| {
            if ended0 {
                curve.at_ended0(age_ms)
            } else {
                curve.at(age_ms)
            }
        };
        let (curve, has_run, flat) = match resource {
            Resource::Cpu => {
                let chain = [keys.target.as_ref(), keys.target_kind.as_ref(), kind];
                let held = self.curve_key(keys, chain, (resource, now), cache);
                let curve = held.and_then(|key| cache.get(key, resource));
                let read = curve.and_then(at).zip(held);
                let flat = self.flat_cpu_of(keys, day_of(now), bounds);
                (read, curve.is_some(), flat)
            }
            Resource::Memory => {
                let chain = [
                    Some(&keys.own),
                    keys.target.as_ref(),
                    keys.target_kind.as_ref(),
                    kind,
                ];
                let chain: Vec<&Key> = chain.into_iter().flatten().collect();
                for key in &chain {
                    self.load(key, resource, now, cache);
                }
                // A class whose runs measured a memory figure but whose profile keeps no run of
                // it (the profiles' bound dropped the class, or no run recorded a whole series)
                // ends the chain: no class after it is read, and a job with no curve before it
                // is charged the most that class's recent runs measured, with no margin.
                let day = day_of(now);
                let ends = chain.iter().position(|key| {
                    cache.get(key, resource).is_none()
                        && self.measured_memory(keys, key, day, bounds).is_some()
                });
                let read = &chain[..ends.unwrap_or(chain.len())];
                let kept = read
                    .iter()
                    .filter_map(|key| Some((*key, cache.get(key, resource)?)));
                let kept: Vec<(&Key, &ClassCurve)> = kept.collect();
                let own = kept.first().filter(|(key, _)| **key == keys.own);
                let curve = if let Some((key, own)) = own {
                    // A job whose own class has kept a run is read by that class alone: its
                    // curve to its end, nothing past it, and, once it has outlived every run,
                    // no curve (its flat figure). The curves of its target and kind past that
                    // are the target's longest compiles, not this action's.
                    at(own)
                        .filter(|curve| !curve.is_empty())
                        .map(|curve| (curve, *key))
                } else {
                    // A job of a class that has kept no run is read by the first of its target
                    // class's, its target kind class's and its kind's with a point at its age,
                    // and past that curve's end by the next one that lasts longer.
                    let mut read = kept
                        .iter()
                        .filter_map(|(key, curve)| Some((at(curve)?, *key)))
                        .filter(|(curve, _)| !curve.is_empty());
                    read.next().map(|(first, by)| {
                        let whole =
                            read.fold(first, |near, (far, _)| followed_by(near, &far, age_ms));
                        (whole, by)
                    })
                };
                let mean = self.mean_memory_under(keys, day, bounds);
                let ended_by = ends.filter(|_| kept.is_empty());
                let most = ended_by.and_then(|at| self.sizing().max_memory(chain[at], day));
                let flat = most.map_or(mean, |most| most.min(bounds.host_memory));
                (curve, !kept.is_empty(), flat)
            }
        };
        let (curve, flat) = match resource {
            Resource::Memory => self.at_least_bound(keys, day_of(now), bounds, (curve, flat)),
            Resource::Cpu => (curve, flat),
        };
        let source = curve
            .as_ref()
            .map_or(TermSource::Flat, |(_, key)| source_of(keys, key));
        Some(Ahead {
            curve: curve.map(|(curve, _)| curve),
            has_run,
            flat,
            source,
        })
    }

    /// The curve of the kind of a job of `keys` when none of the job's class, its target class and
    /// its target kind class has a CPU curve and its kind has one, read at age 0, while kinds are
    /// taught ([`KindCurves::Off`] teaches none): the curve a job falls back to under
    /// [`KindCurves::On`] and the one a placement records beside the flat booking under
    /// [`KindCurves::Shadow`]. `None` while no host's bounds are known.
    pub(crate) fn kind_curve_of(
        &self,
        keys: &MeanKeys,
        now: FarmTime,
        cache: &mut CurveCache,
    ) -> Option<JobCurve> {
        self.bounds.as_ref()?;
        let kind = keys.fallback.as_ref().filter(|_| self.teaches_kinds())?;
        let kin = [keys.target.as_ref(), keys.target_kind.as_ref()];
        let read_by = self.curve_key(keys, kin, (Resource::Cpu, now), cache);
        if read_by.is_some() {
            return None;
        }
        self.load(kind, Resource::Cpu, now, cache);
        cache.get(kind, Resource::Cpu).and_then(|curve| curve.at(0))
    }

    /// The key whose curve a job of `keys` is read by: its own class's when that has a curve of
    /// `resource`, else the first of `stand_ins` (in order, `None` skipped) that has one; every
    /// curve it looked at is in `cache`.
    fn curve_key<'k, const N: usize>(
        &self,
        keys: &'k MeanKeys,
        stand_ins: [Option<&'k Key>; N],
        (resource, now): (Resource, FarmTime),
        cache: &mut CurveCache,
    ) -> Option<&'k Key> {
        let mut chain = std::iter::once(&keys.own).chain(stand_ins.into_iter().flatten());
        chain.find(|key| {
            self.load(key, resource, now, cache);
            cache.get(key, resource).is_some()
        })
    }

    /// Reads into `cache` the curve of `resource` the class `key` holds at `now`, unless it is
    /// there.
    fn load(&self, key: &Key, resource: Resource, now: FarmTime, cache: &mut CurveCache) {
        let curves = cache.curves.entry(resource).or_default();
        if !curves.contains_key(key) {
            let kept = cache.kept.entry(resource).or_default();
            let curve = self.class_curve_of(key, resource, now, kept);
            curves.insert(key.clone(), curve);
        }
    }

    /// The curve of `resource` the class `key` holds at `now`; `None` while profiles are not kept
    /// or when it has kept no run of the resource. The curve `kept` holds for the class is read
    /// when it was made from the profiles the class holds now and its runs weighed then as they do
    /// now; any other is made again, and kept.
    fn class_curve_of(
        &self,
        key: &Key,
        resource: Resource,
        now: FarmTime,
        kept: &mut BTreeMap<Key, Kept>,
    ) -> Option<Arc<ClassCurve>> {
        let classes = &self.profiles.as_ref()?.classes;
        let (class, stamp) = classes.get(key).zip(classes.stamp(key))?;
        let no_spans = TailSpans::default();
        let (profile, runs, spans) = match resource {
            Resource::Cpu => (&class.cpu, &class.cpu_curves, &no_spans),
            Resource::Memory => (&class.memory, &class.memory_curves, &class.memory_spans),
        };
        let at = now.as_millis();
        let weights = profile.weights(at);
        if let Some(held) = kept.get_mut(key).filter(|held| held.stamp == stamp) {
            if held.weights != weights {
                counted!("class_curve.weighed", 1);
                let curve = held.curve.as_deref();
                held.curve = curve.map(|curve| Arc::new(curve.weighed(&weights)));
                held.weights = weights;
            }
            held.read = true;
            return held.curve.clone();
        }
        counted!("class_curve.made", 1);
        let curve = ClassCurve::of(profile, runs, spans, at).map(Arc::new);
        let read = true;
        let made = Kept {
            stamp,
            weights,
            curve: curve.clone(),
            read,
        };
        kept.insert(key.clone(), made);
        curve
    }

    /// What a job whose keys are `keys` is charged flat for its CPU on `day`, in millicores: the
    /// median of the means of the recent runs ([`js_sizing::Summary::curve_cpu_millis`]) of the
    /// first of its class, its target class, its target kind class, its fallback class and its
    /// client's whole history
    /// that has a CPU sample; else the cold CPU set for its operating system, else the server's,
    /// held at the cores of the largest host. No step, no least booking and no share of a host is
    /// applied.
    fn flat_cpu_of(&self, keys: &MeanKeys, day: Day, bounds: &Bounds) -> u64 {
        let chain = [
            Some(&keys.own),
            keys.target.as_ref(),
            keys.target_kind.as_ref(),
            keys.fallback.as_ref(),
            Some(&keys.client),
        ];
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

/// What a job `age_ms` old is read by when the curve `near` ends before `far` does, both read at its
/// age: `near` to its end and `far` from there on; `near` alone when `far` ends no later. The points
/// are of the longer of the two periods, counted from the job's start, each the largest figure of
/// what it covers, as a run is brought to its class's period: the point `near` ends in may hold
/// `far`'s figure for the whole of it.
fn followed_by(near: JobCurve, far: &JobCurve, age_ms: u64) -> JobCurve {
    let (near_ends, ends) = (near.end_ms(), far.end_ms());
    if ends <= near_ends {
        return near;
    }
    let period = near.period_ms().max(far.period_ms());
    let into = age_ms % period;
    let mut values = vec![0; (ends + into).div_ceil(period) as usize];
    let after = far.steps().filter(|(_, to, _)| *to > near_ends);
    let after = after.map(|(from, to, value)| (from.max(near_ends), to, value));
    for (from, to, value) in near.steps().chain(after) {
        let covered = (from + into) / period..=(to - 1 + into) / period;
        for point in covered {
            let held = &mut values[point as usize];
            *held = value.max(*held);
        }
    }
    JobCurve::new(period, into, values)
}

/// Which of a job's classes, whose keys are `keys`, `key` is: its own, its target class (its
/// target kind class counted as its target's: both are its target's runs) or (any other) its kind.
fn source_of(keys: &MeanKeys, key: &Key) -> TermSource {
    let target = [keys.target.as_ref(), keys.target_kind.as_ref()];
    if *key == keys.own {
        TermSource::Class
    } else if target.contains(&Some(key)) {
        TermSource::Target
    } else {
        TermSource::Kind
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
#[path = "sizes_lower_bound_tests.rs"]
mod lower_bound_tests;

#[cfg(test)]
#[path = "sizes_profile_ahead_tests.rs"]
mod tests;
