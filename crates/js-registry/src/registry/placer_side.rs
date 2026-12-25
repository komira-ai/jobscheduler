//! The placer side of the registry: the housekeeping every locking call runs, the tick, and
//! what the placer is told of the hosts ([`crate::Placer::host_up`],
//! [`crate::Placer::heard`], [`crate::Placer::jobs_memory`], [`crate::Placer::host_reshaped`],
//! [`crate::Placer::host_gone`]).

use std::collections::BTreeMap;
use std::sync::{MutexGuard, PoisonError};

use js_types::Timestamp;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Shape};

use super::record::Record;
use super::{Registry, State};
use crate::Placer;

impl Registry {
    /// The placer given at construction.
    pub(super) fn placer(&self) -> &dyn Placer {
        &*self.shared.placer
    }

    /// The registry's state as of `now`: hosts lost for longer than the retention, that the
    /// placer holds no work on, are forgotten first, so no call sees or counts one. Every call
    /// but [`Registry::check_heartbeat`] (which answers as if they were forgotten) locks here.
    pub(super) fn lock_at(&self, now: Timestamp) -> MutexGuard<'_, State> {
        let mut state = self
            .shared
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let placer = self.placer();
        let held = |host: &HostId| placer.holds_work_on(host);
        let timing = |record: &Record| {
            let pool = self.pool_of(record);
            (pool.grace_ms(), pool.lost_retention_ms())
        };
        let forgotten = state.forget_lost(now, &timing, &held);
        forgotten.iter().for_each(|host| self.tell_gone(host));
        state
    }

    /// The registry's housekeeping as of now: forgets the hosts lost past the retention that
    /// the placer holds no work on, as every locking call does first. The server runs it on
    /// each tick, so a silent host leaves even when nothing else calls the registry.
    pub fn advance(&self) {
        drop(self.lock());
    }

    /// Tells the placer that `host` said hello, listed in the book as
    /// `shape`: the pool's booked shape with what of the host's claim the pool places by
    /// (`PoolConfig::list_claimed`).
    pub(super) fn tell_up(&self, host: &HostId, shape: &Shape) {
        self.placer().host_up(host, shape);
    }

    /// Tells the placer that a beat of `host` changed its swap facts: it is now placed as
    /// `shape` ([`crate::Placer::host_reshaped`]).
    pub(super) fn tell_reshaped(&self, host: &HostId, shape: &Shape) {
        self.placer().host_reshaped(host, shape);
    }

    /// Tells the placer that `host` is no longer listed.
    pub(super) fn tell_gone(&self, host: &HostId) {
        self.placer().host_gone(host);
    }

    /// Tells the placer that a heartbeat of `host` was accepted, with
    /// the reading it brought ([`crate::Placer::heard`]).
    pub(super) fn tell_heard(&self, host: &HostId, reading: Option<&NodeLoad>) {
        self.placer().heard(host, reading);
    }

    /// Tells the placer what each running job of an accepted heartbeat of `host` that is not
    /// late holds now ([`crate::Placer::jobs_memory`]).
    pub(super) fn tell_jobs_memory(&self, host: &HostId, memory: &BTreeMap<String, u64>) {
        self.placer().jobs_memory(host, memory);
    }
}
