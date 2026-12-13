//! The memory shadow (`docs/design/placement-profiles-live.md`, "Memory over time, in shadow"):
//! under `--placement-curves shadow` and `on`, beside the memory booking that places each job
//! (flat, or by its jobs' memory charges slot by slot on the hosts `--memory-curve-hosts` names
//! whose agent reports a memory cap at or below their memory, under `on`:
//! [`super::memory_room`]), what a booking that follows each class's memory curve per slot
//! ([`js_sizing::MemoryCurve`]) would have allowed. Nothing its per-slot projection or its counts
//! compute reaches a placement, a refusal or an agent; a placement's commit keeps the projection
//! of the host the job was placed on as a record. The walk's start here also starts the memory
//! charge's ([`Engine::begin_remaining_walk`]), which judges the named hosts under `on`.
//!
//! At each walk, each open host the room holds to a memory capacity has a table of
//! [`js_sizing::MEMORY_SLOTS`] slots (64 of 2 s, then 55 of 32 s, then one from 1888 s on:
//! [`js_sizing::memory_slot_ms`]): `P(k) = sum_j M_j(k) + R`, where `M_j(k)` is what its live
//! job `j` is projected to hold `k` slots ahead at its age: its row ahead
//! ([`js_sizing::MemoryCurve::ahead`]), each slot the most over the ages of the job it covers, as
//! the memory charge holds it; its flat memory booking when its class has no memory curve or it
//! named its memory; at every slot at which it will be in its tail at least its class's live
//! floor for its age ([`Engine::class_tail_at_least`]); and at every slot at least what its agent
//! last reported it holds by a fresh report from the host
//! ([`super::memory_room::held_at_least`]).
//! `R` is the residual, what the host's last reading (when it is at most [`FRESH_MS`] old)
//! showed beyond what its live jobs hold now (each job's fresh report, else its `M_j(0)`:
//! [`super::memory_room::present_of`]), carried to every slot. A queued job would fit the host by
//! its curve when, at every slot, `P(k) + B(k)` is within the host's memory capacity, `B` being
//! its own curve's booking, the row a job of its class is charged at age 0
//! ([`js_sizing::MemoryCurve::booking`]; its flat memory booking at every slot when it has
//! none), at every slot from 128 s ahead on at least its class's live floor for age 0
//! ([`Engine::class_tail_at_least`]), and the room has space for it on every other
//! axis. The scheduler's load test is not run for it. Where its class has a curve here, the
//! shadow charges a job what the memory charge charges it ([`super::memory_room`]); it reads a
//! class's curve only once its profile has scored sixteen runs and its held-out check passes
//! ([`crate::sizes::JobSizes::memory_curve_of`]), and builds its own table from its readings, so
//! it stays a check on the memory charge.
//!
//! Each placement is then one of three: `sooner`, when at an earlier walk the job was placed
//! nowhere while its curve fitted a host the flat memory booking refused; `later`, when its curve
//! does not fit the host the flat booking chose; else `same`. A `sooner` or `later` placement logs
//! one line. A `later` placement on a host whose memory the walk judges by the memory charge
//! under `on` is one the charge admitted and the shadow's table refused: it is counted apart too
//! (`on_admitted_shadow_refused`), so the two disagreeing shows on `/metrics`: a class the
//! shadow books flat, or a defect in one of the two tables. Each host's
//! reading is compared with the projection the last walk made of the reading's moment, and a
//! reading above it logs one line. The counts are kept since the server started, for `/metrics`
//! ([`crate::curves::MemoryShadowView`]). Beside them, step A of
//! `docs/design/memory-host-charge.md` records each host's charge and each running job's row
//! against what was later held, by today's charge and by the mean charge ([`super::memory_held`]).
//!
//! Beside those, the same walk counts the booking by each running job's memory charge at each
//! slot ahead (`docs/design/memory-over-time.md`, section 2, [`super::memory_room`]), so the two
//! can be compared on the same days: a host with a fresh reading has a charge `H(k)` at each slot,
//! a queued job would fit it by that booking when `H(k)` plus its own charge from age 0 is within
//! the host's memory capacity at every slot and the room has space for it on every other axis,
//! and a placement on the host adds its charge from age 0 to `H`. Each placement is `sooner`,
//! `later` or `same` by that rule as by the per-slot one. A host with no fresh reading has no `H`:
//! it books flat by that rule and is never `later`.
//!
//! Beside both, the same walk computes the mean charge (`docs/design/memory-host-charge.md`,
//! section 1: each job's recency-weighted mean row with no margin, [`super::memory_mean`]) and
//! logs, once a walk that counted any, its placements sooner, later and same and the jobs it
//! would have placed.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{JobId, JobRecord};
use js_sizing::{Key, MEMORY_SLOTS, MemoryCurve, memory_slot};
use js_types::HostId;
use js_types::sched::FarmTime;
use js_types::sched::usage::NodeLoad;
use tracing::info;

use super::Engine;
use super::curve_room::leaves_memory;
use super::jobs_walker::Walker;
use super::memory_held::HeldBook;
use super::memory_mean::{MeanBook, MeanJudged};
use super::memory_room::{held_at_least, present_of};
use super::memory_terms::Part;
use crate::curves::MemoryShadowView;
use crate::sizes::{Curves, JobSizes, MeanKeys, class_name};

/// One mebibyte, the unit of the lines.
const MIB: u64 = 1 << 20;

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

/// A host's projected memory at each slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct MemoryTable {
    /// `sum_j M_j(k)` of the host's live jobs and the walk's placements on it, at each slot.
    pub(super) held: Vec<u64>,
    /// What the host's fresh reading showed beyond `held[0]`, at every slot.
    pub(super) residual: u64,
    /// The memory the host can book.
    pub(super) limit: u64,
}

impl MemoryTable {
    /// The first slot at which `booking` does not fit with the projection.
    fn first_over(&self, booking: &[u64]) -> Option<usize> {
        let over = |(held, new): (&u64, &u64)| {
            held.saturating_add(self.residual).saturating_add(*new) > self.limit
        };
        self.held.iter().zip(booking).position(over)
    }

    /// The projection at each slot: the jobs' and the residual.
    fn projected(&self) -> Vec<u64> {
        let with = |held: &u64| held.saturating_add(self.residual);
        self.held.iter().map(with).collect()
    }
}

/// What the memory shadow keeps beside the scheduler.
#[derive(Debug, Default)]
pub(super) struct MemoryShadow {
    /// The queued jobs of the walk under way.
    queued: BTreeMap<JobId, Queued>,
    /// Each class's memory curve for a flat booking, as the walk under way read it.
    curves: BTreeMap<(Key, u64), Option<MemoryCurve>>,
    /// Each queued job placed nowhere while its curve fitted a host the flat memory booking
    /// refused, with the walk time of the first such round.
    fits_since: BTreeMap<JobId, FarmTime>,
    /// The table of each host of the walk under way, or of the last walk.
    pub(super) tables: BTreeMap<HostId, MemoryTable>,
    /// The projection of each host as the last walk ended, with that walk's time.
    projections: BTreeMap<HostId, (FarmTime, Vec<u64>)>,
    /// Each host's last reading: its time and the memory it showed in use.
    readings: BTreeMap<HostId, (FarmTime, u64)>,
    /// Each queued job placed nowhere while its memory charge fitted a host the flat memory
    /// booking refused, with the walk time of the first such round.
    remaining_since: BTreeMap<JobId, FarmTime>,
    /// The fullest slot of the charge `H` of each host as the last walk ended, for the readings
    /// that follow.
    remaining_projections: BTreeMap<HostId, u64>,
    /// The counts `/metrics` reads.
    view: MemoryShadowView,
    /// What each prediction of a host's or a running job's memory later met
    /// ([`super::memory_held`]).
    pub(super) held: HeldBook,
    /// The mean charge's books ([`super::memory_mean`]).
    pub(super) mean: MeanBook,
}

/// How a round's job would fare by its memory curve, judged before the round places it.
pub(super) struct Judged {
    /// What it would book at each slot, and add to its host's projection once placed: its
    /// curve's booking (the row a job of its class is charged at age 0), or its flat booking,
    /// at every slot from 128 s ahead on at least what its class's live jobs in their tail hold
    /// now.
    booking: Vec<u64>,
    /// Whether its curve fits a host the flat memory booking refuses.
    refused_fits: bool,
    /// What it would add to its host's charge at each slot ahead once placed: its charge from
    /// age 0 ([`js_sizing::MemoryCurve::ahead`]), which the host's charge is tested against.
    age0: Vec<u64>,
    /// Whether its charge from age 0 fits, at every slot, a host the flat memory booking refuses.
    remaining_fits: bool,
    /// How it fares by the mean charge.
    mean: MeanJudged,
}

/// What a job books at each slot: `curve`'s booking, or `flat` at every slot.
fn booking_of(curve: Option<&MemoryCurve>, flat: u64) -> Vec<u64> {
    let slots = 0..MEMORY_SLOTS;
    slots
        .map(|slot| curve.map_or(flat, |curve| curve.booking(slot)))
        .collect()
}

/// What a running job `age_ms` old is projected to hold at each slot ahead of its age: `curve`'s
/// row ahead at its age, or `flat` at every slot.
fn row_of(curve: Option<&MemoryCurve>, age_ms: u64, flat: u64) -> Vec<u64> {
    curve.map_or_else(|| vec![flat; MEMORY_SLOTS], |curve| curve.ahead(age_ms))
}

/// `held` with `charges` added at each slot.
fn add(held: &mut [u64], charges: &[u64]) {
    for (held, charge) in held.iter_mut().zip(charges) {
        *held = held.saturating_add(*charge);
    }
}

impl Engine {
    /// Whether the memory shadow runs: under [`Curves::Shadow`] and [`Curves::On`].
    fn shadows_memory(&self) -> bool {
        self.curves != Curves::Off
    }

    /// The memory curve of `key`'s class for a flat booking of `flat` at `now`, read once a walk.
    fn memory_curve(&mut self, key: &Key, flat: u64, now: FarmTime) -> Option<MemoryCurve> {
        let sizes = &self.sizes;
        let cached = self.memory.curves.entry((key.clone(), flat));
        let curve = cached.or_insert_with(|| sizes.memory_curve_of(key, flat, now));
        curve.clone()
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
    /// builds the table of each host the room holds to a memory capacity. The jobs the queue no
    /// longer holds leave its books. Nothing under [`Curves::Off`].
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
        self.memory.fits_since.retain(|job, _| ids.contains(job));
        self.memory
            .remaining_since
            .retain(|job, _| ids.contains(job));
        self.keep_mean_since(&ids);
        self.memory.curves.clear();
        // The tables below read the classes' live floors: read them anew for this walk.
        self.begin_floors();
        let of = |job: &JobRecord| Queued {
            key: leaves_memory(job).then(|| JobSizes::key_of(job)),
            class: class_name(job),
            mean_keys: leaves_memory(job).then(|| JobSizes::mean_keys_of(job)),
        };
        self.memory.queued = queued.iter().map(|job| (job.id.clone(), of(job))).collect();
        let mut tables = BTreeMap::new();
        for host in hosts {
            if let Some(limit) = self.room.memory_capacity(host) {
                tables.insert((*host).clone(), self.memory_table_of(host, limit, now));
            }
        }
        self.memory.tables = tables;
        self.begin_remaining_walk(hosts, now);
        self.begin_mean_walk(hosts, now);
        self.begin_held_walk();
    }

    /// The last reading of `host` the shadow took, with its time: the memory it showed in use.
    pub(super) fn memory_reading(&self, host: &HostId) -> Option<(FarmTime, u64)> {
        self.memory.readings.get(host).copied()
    }

    /// The table of `host`, which can book `limit`, as the walk at `now` finds it.
    fn memory_table_of(&mut self, host: &HostId, limit: u64, now: FarmTime) -> MemoryTable {
        let here = self.book.live.iter().filter(|(_, held)| held.host == *host);
        let jobs: Vec<(Option<Key>, u64, u64, Option<u64>)> = here
            .map(|(job, held)| {
                let age = held
                    .started_ms
                    .map_or(0, |at| now.as_millis().saturating_sub(at));
                let now_held = self.held_now(job, host, now);
                (held.memory_key.clone(), held.memory_bytes, age, now_held)
            })
            .collect();
        let mut held = vec![0; MEMORY_SLOTS];
        let mut present = 0u64;
        for (key, flat, age, now_held) in jobs {
            let curve = key
                .as_ref()
                .and_then(|key| self.memory_curve(key, flat, now));
            let mut charges = row_of(curve.as_ref(), age, flat);
            self.class_tail_at_least(&mut charges, key.as_ref(), age, now);
            held_at_least(&mut charges, now_held);
            present = present.saturating_add(present_of(&charges, now_held));
            add(&mut held, &charges);
        }
        let fresh = self
            .memory
            .readings
            .get(host)
            .filter(|(at, _)| now.as_millis().saturating_sub(at.as_millis()) <= FRESH_MS);
        let residual = fresh.map_or(0, |(_, used)| used.saturating_sub(present));
        MemoryTable {
            held,
            residual,
            limit,
        }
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
        let judging = self.shadows_memory() && !self.memory.tables.is_empty();
        let judged = judging.then(|| self.judge_memory(walker, (room, capable), now));
        let host = self.try_job(walker, (room, capable), now, settled);
        if let Some(judged) = judged {
            self.memory_decided(walker, judged, host.as_ref(), now);
        }
        host
    }

    /// How `walker` would fare by its memory curve on the hosts of `room` in `capable` where no
    /// allocation holds a host port it declares.
    fn judge_memory(
        &mut self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
        now: FarmTime,
    ) -> Judged {
        let flat = walker.charge.memory_bytes;
        let key = self.memory.queued.get(&walker.job);
        let key = key.and_then(|queued| queued.key.clone());
        let curve = key
            .as_ref()
            .and_then(|key| self.memory_curve(key, flat, now));
        let age0 = self.age0_charge(key.as_ref(), flat, now);
        let mut booking = booking_of(curve.as_ref(), flat);
        self.class_tail_at_least(&mut booking, key.as_ref(), 0, now);
        let hosts = room.iter().filter(|host| capable.contains(host));
        let hosts = hosts.filter(|host| !self.port_held_on(host, &walker.host_ports));
        let refused: Vec<&HostId> = hosts
            .filter(|host| self.memory.tables.contains_key(*host))
            .filter(|host| self.room.fits_without_memory(host, walker.booked))
            .filter(|host| {
                let flat_refusal = self.room.booked_memory_refusal(host, walker.booked);
                flat_refusal.is_some()
            })
            .collect();
        let tables = &self.memory.tables;
        let refused_fits = refused.iter().any(|host| {
            let table = tables.get(*host);
            table.is_some_and(|table| table.first_over(&booking).is_none())
        });
        let mean = self.judge_mean(walker, (room, capable), &age0, now);
        let remaining_fits = refused.iter().any(|host| {
            let own = self.own_row(host, (&age0, &mean.row));
            let charge = self.remaining.charges.get(*host);
            charge.is_some_and(|charge| charge.fits(own))
        });
        Judged {
            booking,
            refused_fits,
            age0,
            remaining_fits,
            mean,
        }
    }

    /// Records the round of `walker` that `judged` judged and that placed it on `host` (`None`:
    /// nowhere) at `now`: a job placed nowhere while its curve (or its memory charge) fitted a
    /// host the flat memory booking refused starts its time; a placement on a host with a table
    /// is counted, logged when it differs, and projected on that host from age 0, by the per-slot
    /// curve and by the memory charge ([`Engine::remaining_decided`]). A `later` placement on a
    /// host whose memory the walk judges ([`Engine::judges_memory`]) is counted as one the memory
    /// charge admitted and the table refused as well.
    fn memory_decided(
        &mut self,
        walker: &Walker,
        judged: Judged,
        host: Option<&HostId>,
        now: FarmTime,
    ) {
        self.mean_decided(&walker.job, &judged.mean, host, now);
        let Some(host) = host else {
            if judged.refused_fits {
                self.memory
                    .fits_since
                    .entry(walker.job.clone())
                    .or_insert(now);
            }
            if judged.remaining_fits {
                self.memory
                    .remaining_since
                    .entry(walker.job.clone())
                    .or_insert(now);
            }
            return;
        };
        let since = self.memory.fits_since.remove(&walker.job);
        let remaining_since = self.memory.remaining_since.remove(&walker.job);
        let Some(table) = self.memory.tables.get_mut(host) else {
            return;
        };
        let over = table.first_over(&judged.booking);
        add(&mut table.held, &judged.booking);
        // The walk placed the job on a host whose memory it judges only when the job fitted the
        // host's charge: the memory charge admitted it.
        let admitted = self.judges_memory(host);
        self.remaining_decided(walker, &judged, host, (remaining_since, now));
        let class = self.memory.queued.get(&walker.job);
        let class = class.map_or("", |queued| queued.class.as_str());
        let view = &mut self.memory.view;
        match (over, since) {
            (Some(slot), _) => {
                view.later = view.later.saturating_add(1);
                if admitted {
                    view.on_admitted_shadow_refused =
                        view.on_admitted_shadow_refused.saturating_add(1);
                }
                info!(
                    target: "js_sched_placer::sizes::profile",
                    job = %walker.job,
                    %class,
                    %host,
                    slot,
                    "placement curves: a job's memory curve would not have placed it on its host"
                );
            }
            (None, Some(since)) => {
                let sooner_ms = now.as_millis().saturating_sub(since.as_millis());
                view.sooner = view.sooner.saturating_add(1);
                view.sooner_ms = view.sooner_ms.saturating_add(sooner_ms);
                info!(
                    target: "js_sched_placer::sizes::profile",
                    job = %walker.job,
                    %class,
                    %host,
                    sooner_ms,
                    "placement curves: a job's memory curve would have placed it sooner"
                );
            }
            (None, None) => view.same = view.same.saturating_add(1),
        }
    }

    /// Records the verdict of the memory charge on the placement of `walker` (that `judged`
    /// judged) on `host`, a host with a table, at `now`, the job's charge having fitted a host the
    /// flat booking refused since `since`: `later` when the host's charge does not fit the job's
    /// charge from age 0 at every slot, else `sooner` when `since` is set, else `same`; a
    /// `sooner` or `later` logs one line. The job's charge from age 0 is then added to the host's
    /// charge.
    fn remaining_decided(
        &mut self,
        walker: &Walker,
        judged: &Judged,
        host: &HostId,
        (since, now): (Option<FarmTime>, FarmTime),
    ) {
        let own = self.own_row(host, (&judged.age0, &judged.mean.row));
        let own = own.to_vec();
        let over = match self.remaining.charges.get_mut(host) {
            Some(charge) => {
                let over = !charge.fits(&own);
                charge.add(&own);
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

    /// The row a job charged `age0` from age 0 by today's charge and `mean` by the mean charge
    /// adds to `host`'s charge when the walk places it there: `mean` on a host the walk charges
    /// by the mean charge ([`Engine::charged_by_mean`]), else `age0`.
    fn own_row<'r>(&self, host: &HostId, (age0, mean): (&'r [u64], &'r [u64])) -> &'r [u64] {
        if self.charged_by_mean(host) {
            mean
        } else {
            age0
        }
    }

    /// Keeps `walker`, which the walk at `now` placed on `host` and whose charge from age 0
    /// `judged` holds, beside the host's jobs, for what a later `memory-curve` refusal of the
    /// host says filled its charge ([`super::memory_terms`]): its class's curve from age 0 (its
    /// flat booking when it has none) before its class's live floor raised it; on a host the walk
    /// charges by the mean charge, its mean row from age 0, which no floor raises.
    fn placed_part(&mut self, walker: &Walker, judged: &Judged, host: &HostId, now: FarmTime) {
        let key = self.memory_key_of(&walker.job);
        let flat = walker.charge.memory_bytes;
        let curve = key
            .as_ref()
            .and_then(|key| self.memory_charge(key, flat, now));
        let base = curve
            .as_ref()
            .map_or_else(|| vec![flat; MEMORY_SLOTS], |curve| curve.ahead(0));
        let mean = self.charged_by_mean(host);
        let base = if mean { judged.mean.row.clone() } else { base };
        self.held_placed(host, &walker.job, key.clone(), flat);
        let queued = self.memory.queued.get(&walker.job);
        let class = queued.filter(|_| key.is_some()).map(|q| q.class.clone());
        let part = Part {
            job: walker.job.clone(),
            class,
            age_ms: None,
            ahead: self
                .own_row(host, (&judged.age0, &judged.mean.row))
                .to_vec(),
            base,
            curved: curve.is_some(),
            held: None,
            floors: !mean,
        };
        self.remaining.placed(host, part);
    }

    /// Ends the memory shadow's walk at `now`: keeps each host's projection, for the readings
    /// that follow, and what its jobs are projected to hold now, for `/metrics`. A host the walk
    /// has no table of leaves the view and its readings.
    pub(super) fn end_memory_walk(&mut self, now: FarmTime) {
        let tables = &self.memory.tables;
        self.memory
            .view
            .hosts
            .retain(|host, _| tables.contains_key(host));
        self.memory
            .readings
            .retain(|host, _| tables.contains_key(host));
        let tables = self.memory.tables.iter();
        let projections = tables.map(|(host, table)| (host.clone(), (now, table.projected())));
        self.memory.projections = projections.collect();
        let charges = self.remaining.charges.iter();
        let charges = charges.map(|(host, charge)| (host.clone(), charge.peak()));
        self.memory.remaining_projections = charges.collect();
        for (host, table) in &self.memory.tables {
            let seen = self.memory.view.hosts.entry(host.clone()).or_default();
            seen.projected_bytes = table.held[0];
            seen.remaining_bytes = self.memory.remaining_projections.get(host).copied();
        }
        self.end_mean_walk();
        self.end_held_walk(now);
    }

    /// Takes `load`, a reading of `host` heard at `now`, into the memory shadow: it is kept for
    /// the next walk's residual and compared with the projection the last walk made of `now`,
    /// and a reading above it is logged. Nothing under [`Curves::Off`], or without a reading.
    pub(super) fn memory_heard(&mut self, host: &HostId, load: Option<&NodeLoad>, now: FarmTime) {
        let Some(load) = load.filter(|_| self.shadows_memory()) else {
            return;
        };
        let used = load.memory_working_set_bytes;
        self.memory.readings.insert(host.clone(), (now, used));
        self.held_heard(host, used, now);
        let seen = self.memory.view.hosts.entry(host.clone()).or_default();
        seen.measured_bytes = Some(used);
        let Some((made, projected)) = self.memory.projections.get(host) else {
            return;
        };
        let ahead_ms = now.as_millis().saturating_sub(made.as_millis());
        let expected = projected[memory_slot(ahead_ms)];
        seen.checks = seen.checks.saturating_add(1);
        if used > expected {
            seen.too_low = seen.too_low.saturating_add(1);
            seen.short_bytes = seen.short_bytes.saturating_add(used - expected);
            info!(
                target: "js_sched_placer::sizes::profile",
                %host,
                projected_mib = expected / MIB,
                measured_mib = used / MIB,
                ahead_ms,
                "placement curves: a host held more memory than its jobs' memory curves projected"
            );
        }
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
#[path = "memory_shadow_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_agree_tests.rs"]
mod agree_tests;

#[cfg(test)]
#[path = "memory_shadow_remaining_tests.rs"]
mod remaining_tests;
