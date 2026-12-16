//! The memory shadow (`docs/design/memory-over-time.md`, section 2, "The shadow's counts"): under
//! `--placement-curves shadow` and `on`, beside the memory test that places each job (flat, or
//! the mean charge slot by slot on the hosts whose memory the walk judges under `on`:
//! [`super::memory_room`]), what the mean charge ([`super::memory_mean`]) would have allowed on
//! every host. Nothing its counts compute reaches a placement, a refusal or an agent. The walk's
//! start here also starts the memory charge's ([`Engine::begin_remaining_walk`]), which judges the
//! named hosts under `on`.
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`] old has the mean charge `H(k)` at each slot ahead, judged or not; a host
//! whose memory the walk judges has it from its last reading however old
//! ([`super::memory_room`]). A queued job
//! would fit such a host by it when `H(k)` plus its own mean row from age 0 is within the host's
//! memory capacity at every slot and the room has space for it on every other axis; a placement
//! on the host adds its remaining row from age 0 to `H` ([`super::memory_mean`]). Each placement
//! is then one of three: `sooner`, when at an earlier walk the job was placed nowhere while its
//! row fitted a host the flat memory booking refused; `later`, when its row does not fit the
//! host's charge; else `same`. A `sooner` or `later` placement logs one line. A host with no `H`
//! (no reading, or a reading past [`FRESH_MS`] on a host the walk does not judge) books flat by
//! that rule and is never `later`.
//!
//! The counts are kept since the server started, for `/metrics`
//! ([`crate::curves::MemoryShadowView`]), with each host's last reading and the fullest slot of
//! its charge as the last walk ended. Beside them, step A of `docs/design/memory-host-charge.md`
//! records each host's charge and each running job's row against what was later held
//! ([`super::memory_held`]).

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{JobId, JobRecord};
use js_sizing::Key;
use js_types::HostId;
use js_types::sched::FarmTime;
use js_types::sched::usage::NodeLoad;
use tracing::info;

use super::Engine;
use super::curve_room::leaves_memory;
use super::jobs_walker::Walker;
use super::memory_held::HeldBook;
use super::memory_terms::Part;
use crate::curves::MemoryShadowView;
use crate::sizes::{Curves, JobSizes, MeanKeys, class_name};

/// A reading older than this at a walk is not taken into its residual: three windows of 5 s, the
/// age at which the scheduler takes a reading for stale.
pub(super) const FRESH_MS: u64 = 15_000;

/// A queued job of the walk under way: its class, and its class's key and what its flat memory
/// figure is read from when it left its memory at 0.
#[derive(Debug)]
struct Queued {
    key: Option<Key>,
    class: String,
    mean_keys: Option<MeanKeys>,
}

/// What the memory shadow keeps beside the scheduler.
#[derive(Debug, Default)]
pub(super) struct MemoryShadow {
    /// The queued jobs of the walk under way.
    queued: BTreeMap<JobId, Queued>,
    /// The hosts of the walk under way, or of the last walk, that the room holds to a memory
    /// capacity.
    hosts: BTreeSet<HostId>,
    /// Each host's last reading: its time and the memory it showed held, its non-file memory and
    /// its swap in use together ([`Engine::memory_heard`]).
    readings: BTreeMap<HostId, (FarmTime, u64)>,
    /// Each queued job placed nowhere while its memory charge fitted a host the flat memory
    /// booking refused, with the walk time of the first such round.
    remaining_since: BTreeMap<JobId, FarmTime>,
    /// The counts `/metrics` reads.
    view: MemoryShadowView,
    /// What each prediction of a host's or a running job's memory later met
    /// ([`super::memory_held`]).
    pub(super) held: HeldBook,
}

/// How a round's job would fare by the mean charge, judged before the round places it.
pub(super) struct Judged {
    /// What it is tested by at each slot ahead: its mean row from age 0 ([`Engine::mean_age0`]),
    /// which the host's charge is tested against.
    row: Vec<u64>,
    /// What it adds to its host's charge at each slot ahead once placed: its remaining row from
    /// age 0 ([`super::memory_mean::Read::Remaining`]), as the walks after charge it on
    /// its host.
    adds: Vec<u64>,
    /// Whether its row fits, at every slot, a host the flat memory booking refuses.
    remaining_fits: bool,
}

impl Engine {
    /// Whether the memory shadow runs: under [`Curves::Shadow`] and [`Curves::On`].
    fn shadows_memory(&self) -> bool {
        self.curves != Curves::Off
    }

    /// The class key of the queued `job` of the walk under way when it left its memory at 0.
    pub(super) fn memory_key_of(&self, job: &JobId) -> Option<Key> {
        let queued = self.memory.queued.get(job);
        queued.and_then(|queued| queued.key.clone())
    }

    /// What the flat memory figure of the queued `job` of the walk under way is read from, when
    /// it left its memory at 0.
    pub(super) fn mean_keys_of(&self, job: &JobId) -> Option<MeanKeys> {
        let queued = self.memory.queued.get(job);
        queued.and_then(|queued| queued.mean_keys.clone())
    }

    /// Begins the memory shadow's walk at `now` over `hosts`, with `queued` the jobs it walks:
    /// keeps the hosts the room holds to a memory capacity, and begins the memory charge's walk.
    /// The jobs the queue no longer holds leave its books. Nothing under [`Curves::Off`].
    pub(super) fn begin_memory_walk(
        &mut self,
        hosts: &[&HostId],
        queued: &[JobRecord],
        now: FarmTime,
    ) {
        if !self.shadows_memory() {
            return;
        }
        let ids: BTreeSet<&JobId> = queued.iter().map(|job| &job.id).collect();
        self.memory
            .remaining_since
            .retain(|job, _| ids.contains(job));
        let of = |job: &JobRecord| Queued {
            key: leaves_memory(job).then(|| JobSizes::key_of(job)),
            class: class_name(job),
            mean_keys: leaves_memory(job).then(|| JobSizes::mean_keys_of(job)),
        };
        self.memory.queued = queued.iter().map(|job| (job.id.clone(), of(job))).collect();
        let held_to = hosts.iter().copied();
        let held_to = held_to.filter(|host| self.room.memory_capacity(host).is_some());
        self.memory.hosts = held_to.cloned().collect();
        self.begin_remaining_walk(hosts, now);
        self.begin_held_walk();
    }

    /// The last reading of `host` the shadow took, with its time: the memory it showed held, its
    /// non-file memory and its swap in use together.
    pub(super) fn memory_reading(&self, host: &HostId) -> Option<(FarmTime, u64)> {
        self.memory.readings.get(host).copied()
    }

    /// [`Engine::try_job`] for `walker`, with the memory shadow's judgement of the round before
    /// it and the placement's verdict after it. The round places exactly as it would alone.
    pub(super) fn shadowed_try(
        &mut self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
        now: FarmTime,
        settled: &mut bool,
    ) -> Option<HostId> {
        // A walk with no host held to a memory capacity judges nothing: the queue's rounds cost
        // the shadow nothing then.
        let judging = self.shadows_memory() && !self.memory.hosts.is_empty();
        let judged = judging.then(|| self.judge_memory(walker, (room, capable), now));
        let host = self.try_job(walker, (room, capable), now, settled);
        if let Some(judged) = judged {
            self.memory_decided(walker, judged, host.as_ref(), now);
        }
        host
    }

    /// How `walker` would fare by the mean charge on the hosts of `room` in `capable` where no
    /// allocation holds a host port it declares.
    fn judge_memory(
        &mut self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
        now: FarmTime,
    ) -> Judged {
        let row = self.mean_age0(&walker.job, walker.charge.memory_bytes, now);
        let adds = self.remaining_age0(&walker.job, walker.charge.memory_bytes, now);
        let hosts = room.iter().filter(|host| capable.contains(host));
        let hosts = hosts.filter(|host| !self.port_held_on(host, &walker.host_ports));
        let mut refused = hosts
            .filter(|host| self.memory.hosts.contains(*host))
            .filter(|host| self.room.fits_without_memory(host, walker.booked))
            .filter(|host| {
                let flat_refusal = self.room.booked_memory_refusal(host, walker.booked);
                flat_refusal.is_some()
            });
        let charges = &self.remaining.charges;
        let remaining_fits = refused.any(|host| {
            let charge = charges.get(host);
            charge.is_some_and(|charge| charge.fits(&row))
        });
        Judged {
            row,
            adds,
            remaining_fits,
        }
    }

    /// Records the round of `walker` that `judged` judged and that placed it on `host` (`None`:
    /// nowhere) at `now`: a job placed nowhere while its mean row fitted a host the flat memory
    /// booking refused starts its time; a placement on a host the room holds to a memory capacity
    /// is counted and logged when it differs ([`Engine::remaining_decided`]).
    fn memory_decided(
        &mut self,
        walker: &Walker,
        judged: Judged,
        host: Option<&HostId>,
        now: FarmTime,
    ) {
        let Some(host) = host else {
            if judged.remaining_fits {
                self.memory
                    .remaining_since
                    .entry(walker.job.clone())
                    .or_insert(now);
            }
            return;
        };
        let remaining_since = self.memory.remaining_since.remove(&walker.job);
        if !self.memory.hosts.contains(host) {
            return;
        }
        self.remaining_decided(walker, &judged, host, (remaining_since, now));
    }

    /// Records the verdict of the mean charge on the placement of `walker` (that `judged`
    /// judged) on `host`, a host the room holds to a memory capacity, at `now`, the job's row
    /// having fitted a host the flat booking refused since `since`: `later` when the host's charge
    /// does not fit the job's mean row from age 0 at every slot, else `sooner` when `since` is
    /// set, else `same`; a `sooner` or `later` logs one line. The job's remaining row from age 0
    /// is then added to the host's charge.
    fn remaining_decided(
        &mut self,
        walker: &Walker,
        judged: &Judged,
        host: &HostId,
        (since, now): (Option<FarmTime>, FarmTime),
    ) {
        let over = match self.remaining.charges.get_mut(host) {
            Some(charge) => {
                let over = !charge.fits(&judged.row);
                charge.add(&judged.adds);
                over
            }
            None => false,
        };
        self.placed_part(walker, judged, host, now);
        let class = self.memory.queued.get(&walker.job);
        let class = class.map_or("", |queued| queued.class.as_str());
        let view = &mut self.memory.view;
        match (over, since) {
            (true, _) => {
                view.remaining_later = view.remaining_later.saturating_add(1);
                info!(
                    target: "js_sched_placer::sizes::profile",
                    job = %walker.job,
                    %class,
                    %host,
                    "placement curves: a job's remaining maximum would not have placed it on its host"
                );
            }
            (false, Some(since)) => {
                let sooner_ms = now.as_millis().saturating_sub(since.as_millis());
                view.remaining_sooner = view.remaining_sooner.saturating_add(1);
                view.remaining_sooner_ms = view.remaining_sooner_ms.saturating_add(sooner_ms);
                info!(
                    target: "js_sched_placer::sizes::profile",
                    job = %walker.job,
                    %class,
                    %host,
                    sooner_ms,
                    "placement curves: a job's remaining maximum would have placed it sooner"
                );
            }
            (false, None) => view.remaining_same = view.remaining_same.saturating_add(1),
        }
    }

    /// Keeps `walker`, which the walk at `now` placed on `host` and whose remaining row from age 0
    /// `judged` holds, beside the host's jobs, for what a later `memory-curve` refusal of the
    /// host says filled its charge ([`super::memory_terms`]), and for step A's records
    /// ([`super::memory_held`]).
    fn placed_part(&mut self, walker: &Walker, judged: &Judged, host: &HostId, now: FarmTime) {
        let key = self.memory_key_of(&walker.job);
        let flat = walker.charge.memory_bytes;
        let curve = key
            .as_ref()
            .and_then(|key| self.memory_charge(key, flat, now));
        self.held_placed(host, &walker.job, key.clone(), flat);
        let queued = self.memory.queued.get(&walker.job);
        let class = queued.filter(|_| key.is_some()).map(|q| q.class.clone());
        let part = Part {
            job: walker.job.clone(),
            class,
            age_ms: None,
            ahead: judged.adds.clone(),
            base: judged.adds.clone(),
            curved: curve.is_some(),
            held: None,
        };
        self.remaining.placed(host, part);
    }

    /// Ends the memory shadow's walk at `now`: keeps, for `/metrics`, the fullest slot of each
    /// host's charge. A host the room no longer holds to a memory capacity leaves the view; its
    /// last reading is kept until the engine forgets the host
    /// ([`Engine::forget_memory_reading`]), so a walk that did not hold the host does not put it
    /// back on the flat test until its next reading.
    pub(super) fn end_memory_walk(&mut self, now: FarmTime) {
        let hosts = &self.memory.hosts;
        self.memory
            .view
            .hosts
            .retain(|host, _| hosts.contains(host));
        for host in &self.memory.hosts {
            let peak = self.remaining.charges.get(host).map(|charge| charge.peak());
            let seen = self.memory.view.hosts.entry(host.clone()).or_default();
            seen.remaining_bytes = peak;
        }
        self.end_held_walk(now);
    }

    /// Takes `load`, a reading of `host` heard at `now`, into the memory shadow: the memory it
    /// shows held, its non-file memory and its swap in use together, is kept for the next walk's
    /// residual and taken by step A's predictions ([`super::memory_held`]). What the jobs pushed
    /// out to swap has left the non-file memory and is still held, so a reading that fell into
    /// swap leaves the residual where it was. `/metrics` shows the non-file memory alone, as the
    /// host's swap in use has its own line. Nothing under [`Curves::Off`], or without a reading.
    pub(super) fn memory_heard(&mut self, host: &HostId, load: Option<&NodeLoad>, now: FarmTime) {
        let Some(load) = load.filter(|_| self.shadows_memory()) else {
            return;
        };
        let used = load.memory_working_set_bytes;
        let held = used.saturating_add(load.host_swap_used_bytes);
        self.memory.readings.insert(host.clone(), (now, held));
        self.held_heard(host, held, now);
        let seen = self.memory.view.hosts.entry(host.clone()).or_default();
        seen.measured_bytes = Some(used);
    }

    /// Forgets the last reading of `host`, which the engine forgets: a host that comes back under
    /// its name is unread until its first reading.
    pub(super) fn forget_memory_reading(&mut self, host: &HostId) {
        self.memory.readings.remove(host);
    }

    /// What `/metrics` reads of the memory shadow; `None` under [`Curves::Off`].
    pub(super) fn memory_shadow_view_of(&self) -> Option<MemoryShadowView> {
        let with_held = || MemoryShadowView {
            held: self.memory.held.view.clone(),
            ..self.memory.view.clone()
        };
        self.shadows_memory().then(with_held)
    }
}

#[cfg(test)]
#[path = "memory_shadow_remaining_tests.rs"]
mod remaining_tests;
