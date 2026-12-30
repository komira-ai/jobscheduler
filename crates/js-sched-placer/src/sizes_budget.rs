//! The budget of the class profiles as the sizes hold it (`sizes_profile_bound`): the server sets
//! it at its start ([`crate::place::SchedPlacer::with_profile_budget`]), each pass over the queued
//! jobs runs the background release before it writes the sizes, so the rows of the classes it let
//! go are deleted by that write, and `/metrics` reads what the profiles hold against it.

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

    /// What the class profiles hold against their budget; `None` when the sizes keep none.
    pub(crate) fn profile_memory(&self) -> Option<ProfileMemory> {
        self.profiles.as_ref().map(super::profile::Profiles::memory)
    }
}
