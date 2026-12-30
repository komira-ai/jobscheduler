//! The budget of the class profiles as the sizes hold it (`sizes_profile_bound`): the server sets
//! it at its start ([`crate::place::SchedPlacer::with_profile_budget`]), each pass over the queued
//! jobs runs the background release before it writes the sizes, so the rows of the classes it let
//! go are deleted by that write, and `/metrics` reads what the profiles hold against it.
//!
//! The classes in use are the ones the jobs queued, placed or running name: a job names its own
//! class, its target class, its target kind class and its kind, the classes its curves are read
//! from ([`JobSizes::mean_keys_of`]). The walk names the jobs it walks, the pass names every queued
//! job before it teaches the jobs freed and lets go the jobs that are neither queued nor live, and
//! the engine names a live job once it reads its record. A class in use is never let go.

use std::collections::BTreeSet;

use js_jobs::{AllocationRecord, JobId, JobRecord};
use js_sizing::Key;
use js_types::sched::FarmTime;
use tracing::info;

use super::{JobSizes, ProfileBudget};
use crate::telemetry::ProfileMemory;

impl JobSizes {
    /// Bounds the class profiles by `budget` from now on, evicting at once the classes whose last
    /// run ended earliest while they hold more than it. Sizes that keep no profiles
    /// ([`super::Curves::Off`]) have nothing to bound.
    pub(crate) fn set_profile_budget(&mut self, budget: ProfileBudget) {
        if let Some(profiles) = self.profiles.as_mut() {
            profiles.set_budget(budget);
        }
    }

    /// The background release of the class profiles at `now`: once they hold more than nine
    /// tenths of their budget, the classes idle past its keep window go, the one whose last run
    /// ended earliest first, until the profiles hold four fifths of it. A release that let a class
    /// go logs one line with how many, and what the profiles hold now against their budget.
    pub(crate) fn release_profiles(&mut self, now: FarmTime) {
        let Some(profiles) = self.profiles.as_mut() else {
            return;
        };
        let released = profiles.release(now.as_millis());
        if released > 0 {
            let memory = profiles.memory();
            info!(
                released,
                held_bytes = memory.held_bytes,
                budget_bytes = memory.budget_bytes.unwrap_or_default(),
                "class profiles idle past the history retention released"
            );
        }
    }

    /// Names the classes `job`'s curves are read from as in use, until the job is no longer queued
    /// or live ([`JobSizes::retain_in_use`]): its own class, its target class, its target kind
    /// class and its kind. A job named already names nothing more, and sizes that keep no
    /// profiles name nothing.
    pub(crate) fn name_in_use(&mut self, job: &JobRecord) {
        let Some(profiles) = self.profiles.as_mut() else {
            return;
        };
        if !profiles.is_named(&job.id) {
            profiles.name(job.id.clone(), Self::classes_named_by(job));
        }
    }

    /// Names the classes of each of `jobs` as in use ([`JobSizes::name_in_use`]).
    pub(crate) fn name_all_in_use(&mut self, jobs: &[JobRecord]) {
        jobs.iter().for_each(|job| self.name_in_use(job));
    }

    /// Names the classes of every job in `queued` as in use, and lets go the jobs that are neither
    /// in `queued` nor in `live`, the live allocations of the job table: the classes only they
    /// named are not in use any more, and go by their last runs when the profiles hold more than
    /// their budget.
    pub(crate) fn retain_in_use(&mut self, queued: &[JobRecord], live: &[AllocationRecord]) {
        self.name_all_in_use(queued);
        let Some(profiles) = self.profiles.as_mut() else {
            return;
        };
        let kept: BTreeSet<&JobId> = queued
            .iter()
            .map(|job| &job.id)
            .chain(live.iter().map(|allocation| &allocation.job))
            .collect();
        profiles.retain_named(|job| kept.contains(job));
    }

    /// The keys of the classes `job`'s curves are read from.
    fn classes_named_by(job: &JobRecord) -> Vec<Key> {
        let keys = Self::mean_keys_of(job);
        let mut named = vec![keys.own];
        named.extend(keys.target);
        named.extend(keys.target_kind);
        named.extend(keys.fallback);
        named
    }

    /// What the class profiles hold against their budget; `None` when the sizes keep none.
    pub(crate) fn profile_memory(&self) -> Option<ProfileMemory> {
        self.profiles.as_ref().map(super::profile::Profiles::memory)
    }
}
