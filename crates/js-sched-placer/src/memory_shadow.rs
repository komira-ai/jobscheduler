//! The memory shadow (`docs/design/memory-over-time.md`, section 2, "The shadow's counts"): under
//! `--placement-curves shadow` and `on`, beside the memory test that places each job (flat, or
//! the host's memory sum on the hosts whose memory the walk judges under `on`:
//! [`super::memory_room`]), what the memory sum ([`super::memory_sum`]) would have allowed on every
//! host. Nothing its counts compute reaches a placement, a refusal or an agent. The walk's start
//! here also starts the memory sum's ([`Engine::begin_remaining_walk`]), which judges the named
//! hosts under `on`.
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`] old has the memory sum, judged or not; a host whose memory the walk judges has
//! it from its last reading however old ([`super::memory_room`]). A queued job would fit such a
//! host by it when its memory curve from age 0 fits the sum at every point of it above 0 and the
//! room has space for it on every other axis; a placement on the host adds the same curve to the
//! sum ([`super::memory_sum`]). Each placement
//! is then one of three: `sooner`, when at an earlier walk the job was placed nowhere while its
//! curve fitted a host the flat memory booking refused; `later`, when its curve does not fit the
//! host's sum; else `same`. A `sooner` or `later` placement logs one line. A host with no sum
//! (no reading, or a reading past [`FRESH_MS`] on a host the walk does not judge) books flat by
//! that rule and is never `later`.
//!
//! The counts are kept since the server started, for `/metrics`
//! ([`crate::curves::MemoryShadowView`]), with each host's last reading, the largest total of
//! its sum as the last walk ended and, on a host whose memory the walk judges, the sum as the
//! host's booking ([`crate::curves::SumView`]). Beside them, the recorder
//! ([`super::recorder`]) compares each host's predicted totals with what its readings later showed.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{JobId, JobRecord};
use js_sizing::{JobCurve, Key};
use js_types::HostId;
use js_types::sched::FarmTime;
use js_types::sched::usage::NodeLoad;
use tracing::info;

use super::Engine;
use super::curve_room::leaves_memory;
use super::jobs_walker::Walker;
use super::memory_room::HostCharge;
use crate::curves::{MemoryShadowView, RecordResource};
use crate::sizes::{Curves, JobSizes, MeanKeys, class_name};

/// A reading older than this at a walk is not read into the sum of a host the walk does not
/// judge, and a report of a job's own older than this does not correct its term: three windows of
/// 5 s, the age at which the scheduler takes a reading for stale.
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
    /// What each host held outside its jobs at its last reading
    /// ([`NodeLoad::nonjob_memory_bytes`]), for a host whose last reading carried it with what
    /// its jobs held ([`Engine::memory_heard`]); a host whose last reading did not is absent.
    nonjob: BTreeMap<HostId, u64>,
    /// Each queued job placed nowhere while its memory charge fitted a host the flat memory
    /// booking refused, with the walk time of the first such round.
    remaining_since: BTreeMap<JobId, FarmTime>,
    /// The counts `/metrics` reads.
    view: MemoryShadowView,
    /// What each placement of the walk under way did to the memory sum of its host, by job, for
    /// the line that logs the placement once it is committed ([`Engine::placed_memory`]).
    placed: BTreeMap<JobId, PlacedMemory>,
}

/// What a placement did to its host's memory sum, as the line that logs the committed placement
/// says it (`crate::sizes`'s `log_sized`): the most the job's memory curve reaches from age 0 and
/// the first offset it does, the largest total of the host's sum before the job was added and
/// after, the memory the host can book, and whether the walk judged the host's memory by the sum
/// (else the sum is the shadow's and the host was booked flat).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct PlacedMemory {
    /// The most the job's memory curve reaches, in bytes.
    pub(crate) peak_bytes: u64,
    /// The first offset from the placement, in milliseconds, at which it does.
    pub(crate) peak_offset_ms: u64,
    /// The largest total of the host's sum before the job was added, in bytes.
    pub(crate) booked_max_before_bytes: u64,
    /// The largest total of the host's sum with the job added, in bytes.
    pub(crate) booked_max_after_bytes: u64,
    /// The memory the host can book, in bytes.
    pub(crate) capacity_bytes: u64,
    /// Whether the walk judged the host's memory by the sum.
    pub(crate) judged: bool,
}

impl PlacedMemory {
    /// Logs the committed placement of `job` on `host`, of the class `class` that `sized_from`
    /// sized, with what it did to the host's memory sum: the line `crate::sizes`'s `log_sized`
    /// writes for any placement the history sized, under the same target, with
    /// `memory_peak_bytes`, `memory_peak_offset_ms`, `booked_max_before_bytes`,
    /// `booked_max_after_bytes`, `memory_capacity_bytes` and `memory_judged` after its fields.
    pub(crate) fn log(&self, job: &JobId, host: &HostId, (class, sized_from): (&str, &str)) {
        info!(
            target: "js_sched_placer::sizes",
            job = %job,
            %host,
            %class,
            sized_from,
            memory_peak_bytes = self.peak_bytes,
            memory_peak_offset_ms = self.peak_offset_ms,
            booked_max_before_bytes = self.booked_max_before_bytes,
            booked_max_after_bytes = self.booked_max_after_bytes,
            memory_capacity_bytes = self.capacity_bytes,
            memory_judged = self.judged,
            "a job the history sized was placed"
        );
    }
}

/// The most `curve` reaches and the first offset, in milliseconds, at which it does; 0 at 0 for a
/// curve that holds nothing.
fn curve_peak(curve: &JobCurve) -> (u64, u64) {
    let steps = curve.steps().map(|(from, _, value)| (value, from));
    steps.fold(
        (0, 0),
        |most, (value, from)| {
            if value > most.0 { (value, from) } else { most }
        },
    )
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
        let of = |job: &JobRecord| {
            let mean_keys = leaves_memory(job).then(|| JobSizes::mean_keys_of(job));
            Queued {
                key: mean_keys.as_ref().map(|keys| keys.own.clone()),
                class: class_name(job),
                mean_keys,
            }
        };
        self.memory.queued = queued.iter().map(|job| (job.id.clone(), of(job))).collect();
        self.memory.placed.clear();
        let held_to = hosts.iter().copied();
        let held_to = held_to.filter(|host| self.room.memory_capacity(host).is_some());
        self.memory.hosts = held_to.cloned().collect();
        self.begin_remaining_walk(hosts, now);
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
        let fits = judging.then(|| self.judge_memory(walker, (room, capable)));
        let host = self.try_job(walker, (room, capable), now, settled);
        if let Some(fits) = fits {
            self.memory_decided(walker, fits, host.as_ref(), now);
        }
        host
    }

    /// Whether `walker`'s memory curve fits, by the memory sum, a host of `room` in `capable`
    /// where no allocation holds a host port it declares and that the flat memory booking
    /// refuses.
    fn judge_memory(
        &self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
    ) -> bool {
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
        refused.any(|host| {
            let charge = charges.get(host);
            charge.is_some_and(|charge| charge.fits(&walker.memory))
        })
    }

    /// Records the round of `walker`, which `fits` judged (its memory curve fitted a host the flat
    /// memory booking refused) and that placed it on `host` (`None`: nowhere) at `now`: a job
    /// placed nowhere while its curve fitted such a host starts its time; a placement on a host the
    /// room holds to a memory capacity is counted and logged when it differs
    /// ([`Engine::remaining_decided`]).
    fn memory_decided(
        &mut self,
        walker: &Walker,
        fits: bool,
        host: Option<&HostId>,
        now: FarmTime,
    ) {
        let Some(host) = host else {
            if fits {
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
        self.remaining_decided(walker, host, (remaining_since, now));
    }

    /// Records the verdict of the memory sum on the placement of `walker` on `host`, a host the
    /// room holds to a memory capacity, at `now`, the job's curve having fitted a host the flat
    /// booking refused since `since`: `later` when the host's sum does not fit the job's memory
    /// curve from age 0, else `sooner` when `since` is set, else `same`; a `sooner` or `later` logs
    /// one line. The same curve is then added to the host's sum.
    fn remaining_decided(
        &mut self,
        walker: &Walker,
        host: &HostId,
        (since, now): (Option<FarmTime>, FarmTime),
    ) {
        let judged = self.judges_memory(host);
        let over = match self.remaining.charges.get_mut(host) {
            Some(charge) => {
                let over = !charge.fits(&walker.memory);
                let before = charge.peak().total;
                charge.add(&walker.job, &walker.memory);
                let (peak_bytes, peak_offset_ms) = curve_peak(&walker.memory);
                let placed = PlacedMemory {
                    peak_bytes,
                    peak_offset_ms,
                    booked_max_before_bytes: before,
                    booked_max_after_bytes: charge.peak().total,
                    capacity_bytes: charge.limit(),
                    judged,
                };
                self.memory.placed.insert(walker.job.clone(), placed);
                over
            }
            None => false,
        };
        let held = self.remaining.held.get_mut(host).into_iter();
        held.for_each(|held| held.add(&walker.job, &walker.memory));
        let class = self.memory.queued.get(&walker.job);
        let class = class.map_or("", |queued| queued.class.as_str());
        let view = &mut self.memory.view;
        // The words "remaining maximum" in these lines, and in the metrics' names, predate the memory
        // sum and are kept so that log filters and dashboards keep reading them: what is judged is
        // the job's curve against the host's sum.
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

    /// Ends the memory shadow's walk: keeps, for `/metrics`, the largest total of each host's sum,
    /// and for a host whose memory the walk judges the sum as it booked it (the total now, the
    /// largest total and where it is first reached). A host the room no longer holds to a memory
    /// capacity leaves the view; its last reading is kept until the engine forgets the host
    /// ([`Engine::forget_memory_reading`]). A host the walk did not offer (`offered`; cordoned,
    /// draining or held) whose memory a walk would judge by its sum has that sum built at `now` all
    /// the same ([`Engine::unoffered_charges`]), and the view keeps it as for a judged host: what
    /// `/metrics` books of such a host is its sum, not its flat bookings.
    pub(super) fn end_memory_walk(&mut self, offered: &BTreeSet<HostId>, now: FarmTime) {
        let hosts = &self.memory.hosts;
        self.memory
            .view
            .hosts
            .retain(|host, _| hosts.contains(host));
        for host in &self.memory.hosts {
            let charge = self.remaining.charges.get(host);
            let judged = self.judges_memory(host);
            let seen = self.memory.view.hosts.entry(host.clone()).or_default();
            seen.remaining_bytes = charge.map(|charge| charge.peak().total);
            seen.judged = charge.map(HostCharge::view).filter(|_| judged);
            seen.no_swap = self.remaining.no_swap.contains_key(host);
        }
        for (host, charge) in self.unoffered_charges(offered, now) {
            let seen = self.memory.view.hosts.entry(host).or_default();
            seen.remaining_bytes = Some(charge.peak().total);
            seen.judged = Some(charge.view());
        }
    }

    /// Takes `load`, a reading of `host` heard at `now`, into the memory shadow: the memory the
    /// actions group held ([`NodeLoad::jobs_memory_bytes`], which counts swap and zswap once) when
    /// the agent sends it, else the host's non-file memory and its swap in use together, is kept for
    /// the next walk's host term and taken by the recorder's predictions ([`super::recorder`]). What
    /// the jobs pushed out to swap has left the non-file memory and is still held, so a reading
    /// that fell into swap leaves the host term where it was. What the host held outside its jobs
    /// ([`NodeLoad::nonjob_memory_bytes`]) is kept beside it when the load carries it with what the
    /// jobs held, for the sum's term `N` ([`super::memory_sum`]); a load that carries either alone
    /// drops the host's last one, as a reading of the whole host already holds what it held outside
    /// its jobs. `/metrics` shows the non-file memory alone, as the host's swap in use has its own
    /// line. Nothing under [`Curves::Off`], or without a reading.
    pub(super) fn memory_heard(&mut self, host: &HostId, load: Option<&NodeLoad>, now: FarmTime) {
        let Some(load) = load.filter(|_| self.shadows_memory()) else {
            return;
        };
        let used = load.memory_working_set_bytes;
        let held = load
            .jobs_memory_bytes
            .unwrap_or_else(|| used.saturating_add(load.host_swap_used_bytes));
        self.memory.readings.insert(host.clone(), (now, held));
        match load.jobs_memory_bytes.and(load.nonjob_memory_bytes) {
            Some(nonjob) => self.memory.nonjob.insert(host.clone(), nonjob),
            None => self.memory.nonjob.remove(host),
        };
        self.record_heard(host, RecordResource::Memory, held, now);
        let seen = self.memory.view.hosts.entry(host.clone()).or_default();
        seen.measured_bytes = Some(used);
    }

    /// What the placement of `job` the last walk made did to its host's memory sum
    /// ([`PlacedMemory`]), taken once; `None` for a job the walk did not place on a host with a
    /// memory sum.
    pub(crate) fn placed_memory(&mut self, job: &JobId) -> Option<PlacedMemory> {
        self.memory.placed.remove(job)
    }

    /// Forgets the last reading of `host`, which the engine forgets: a host that comes back under
    /// its name is unread until its first reading.
    pub(super) fn forget_memory_reading(&mut self, host: &HostId) {
        self.memory.readings.remove(host);
        self.memory.nonjob.remove(host);
    }

    /// What `host` held outside its jobs at its last reading, however old, when that reading
    /// carried it with what its jobs held ([`Engine::memory_heard`]); `None` for a host whose last
    /// reading did not, and for a host not read since the engine took it up.
    pub(super) fn nonjob_reading(&self, host: &HostId) -> Option<u64> {
        self.memory.nonjob.get(host).copied()
    }

    /// What `/metrics` reads of the memory shadow; `None` under [`Curves::Off`].
    pub(super) fn memory_shadow_view_of(&self) -> Option<MemoryShadowView> {
        self.shadows_memory().then(|| self.memory.view.clone())
    }
}

#[cfg(test)]
#[path = "memory_shadow_remaining_tests.rs"]
mod remaining_tests;
