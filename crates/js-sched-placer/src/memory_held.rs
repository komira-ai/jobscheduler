//! What each memory prediction later met (`docs/design/memory-host-charge.md`, section 6, step
//! A), under `--placement-curves shadow` and `on`, beside the memory charge
//! ([`super::memory_room`]) and the memory shadow ([`super::memory_shadow`]). Nothing here
//! places, refuses or charges a job: the walks place exactly as they would without it.
//!
//! As a walk ends, each host with a memory charge (a memory capacity and a reading at most
//! [`FRESH_MS`] old, or of any age on a host whose memory the walk judges) keeps, for each slot `k`
//! of [`HELD_SLOTS`], its charge `H(k)` with the moment it is for, the walk's time plus where slot
//! `k` starts ([`memory_slot_ms`]), by two charges side by side:
//! - `today`, the total of the host's memory sum at that offset
//!   ([`super::memory_room::HostCharge::total_at`]): the jobs' curves at their own ages, `L` and
//!   the faded correction of the readings ([`super::memory_sum`]), the walk's placements on the
//!   host included (a host refused for want of swap has none);
//! - the instant mean charge, `L + R + sum_j b_j(k)`, `b_j(k)` being the mean row of job `j` (what
//!   its class's runs held at each age ahead, an ended run counting 0, where `today` counts only
//!   the runs still running at that age and a slot over several ages takes the largest: the
//!   design's section 1) with its report carried by the share of its class's runs still running
//!   ([`js_sizing::MemoryCurve::mean_charge_at`]); the job's flat booking at every slot when it
//!   named its memory; its report, else its class's flat figure (the plain mean of its last 32
//!   memory samples, [`js_sizing::Summaries::mean_memory`], else its flat booking), when its
//!   class has no kept run or it has outlived every one. `L` is the walk's, and `R` is the reading
//!   beyond `L` and what the jobs it saw hold: each one's fresh report, else its mean charge
//!   now. A job the walk placed adds its mean row from age 0.
//!
//! Each running job (one that has started) keeps the same way its own row at the walk: `today`
//! (its term of the host's sum at that offset, or its flat booking on a host with no sum, which
//! books it flat) and its mean row.
//!
//! A slot keeps a new prediction only once the last it kept is at least its spacing old: the
//! larger of [`FRESH_MS`] and a sixteenth of how far ahead the slot is, so a host or job keeps at
//! most about sixteen waiting at each slot however often the walks run.
//!
//! The first reading of a host at or after a prediction's moment takes it: when the reading is at
//! most [`FRESH_MS`] after the moment, the pair is recorded ([`HeldCount`]) by both charges;
//! later, it is dropped unrecorded. A placement on the host since the prediction drops every
//! prediction the host keeps, as does a job the walks find on the host that its predictions did
//! not know (one another server placed), so a recorded reading holds no job its prediction did
//! not charge. A job's own report from its host takes the job's predictions the same way,
//! whatever was placed since: that series has no placement bias. The records are counted since
//! the server started, for `/metrics` ([`MemoryHeld`]); a host the engine no longer knows leaves
//! them, and a job that leaves the live jobs leaves its predictions.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use js_jobs::JobId;
use js_sizing::{Key, memory_slot_ms};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::memory_room::HostCharge;
use super::memory_shadow::FRESH_MS;
use crate::curves::{HELD_SLOTS, HeldCount, HeldPairs, MemoryHeld};
use crate::sizes::day_of;

/// The number of slots a prediction is kept at.
const SLOTS: usize = HELD_SLOTS.len();

/// A figure at each slot of [`HELD_SLOTS`].
type Row = [u64; SLOTS];

/// One prediction waiting for what it is compared with: the moment it is for, and what the walk's
/// charge and the mean charge predicted there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Predicted {
    for_ms: u64,
    today: u64,
    mean: u64,
}

/// The predictions of one host or job waiting, at each slot of [`HELD_SLOTS`], oldest first,
/// and when the last at each slot was kept.
#[derive(Debug, Default)]
struct Waiting {
    slots: [VecDeque<Predicted>; SLOTS],
    kept_ms: [Option<u64>; SLOTS],
}

/// How long a slot of [`HELD_SLOTS`] waits between the predictions it keeps: the larger of
/// [`FRESH_MS`] and a sixteenth of how far ahead it is.
fn spacing_ms(at: usize) -> u64 {
    let (start, _) = memory_slot_ms(HELD_SLOTS[at]);
    (start / 16).max(FRESH_MS)
}

impl Waiting {
    /// Which slots keep a prediction at a walk at `now_ms`: those whose last is at least their
    /// spacing old, or that kept none.
    fn due(&self, now_ms: u64) -> [bool; SLOTS] {
        std::array::from_fn(|at| {
            let kept = self.kept_ms[at];
            kept.is_none_or(|kept| now_ms >= kept.saturating_add(spacing_ms(at)))
        })
    }

    /// Keeps, at each slot `due` names, the prediction of a walk at `now_ms`: `today` and
    /// `mean` there, for the walk's time plus where the slot starts.
    fn keep(&mut self, now_ms: u64, due: [bool; SLOTS], (today, mean): (Row, Row)) {
        for at in (0..SLOTS).filter(|at| due[*at]) {
            let (start, _) = memory_slot_ms(HELD_SLOTS[at]);
            self.slots[at].push_back(Predicted {
                for_ms: now_ms.saturating_add(start),
                today: today[at],
                mean: mean[at],
            });
            self.kept_ms[at] = Some(now_ms);
        }
    }

    /// Takes the predictions whose moment `held`, seen at `at_ms`, is at or after, recording in
    /// `pairs` each that is at most [`FRESH_MS`] before it.
    fn meet(&mut self, held: u64, at_ms: u64, pairs: &mut HeldPairs) {
        for (at, waiting) in self.slots.iter_mut().enumerate() {
            while let Some(predicted) = waiting.front().copied() {
                if predicted.for_ms > at_ms {
                    break;
                }
                waiting.pop_front();
                if at_ms - predicted.for_ms <= FRESH_MS {
                    record(&mut pairs.today[at], held, predicted.today);
                    record(&mut pairs.mean[at], held, predicted.mean);
                }
            }
        }
    }
}

/// Records one pair in `count`: `held` against `predicted`, both in bytes.
fn record(count: &mut HeldCount, held: u64, predicted: u64) {
    let permille = u128::from(held) * 1000 / u128::from(predicted.max(1));
    count
        .ratio
        .observe(u64::try_from(permille).unwrap_or(u64::MAX));
    if held > predicted {
        count.above += 1;
        count.above_bytes = count.above_bytes.saturating_add(held - predicted);
    }
}

/// What a live job the reading saw is taken to hold in it, the figure the reading is netted of to
/// find what the host holds beyond its jobs (`R`): what the job reports holding by a fresh report,
/// else its mean charge now (`ahead`'s first slot).
fn present_of(ahead: &[u64], now_held: Option<u64>) -> u64 {
    now_held.unwrap_or_else(|| ahead.first().copied().unwrap_or(0))
}

/// Where slot `k` of the memory slots starts ([`memory_slot_ms`]), in milliseconds from now.
fn offset_ms(k: usize) -> u64 {
    memory_slot_ms(k).0
}

/// `row` with `more` added at each slot.
fn add(row: &mut Row, more: &Row) {
    for (figure, more) in row.iter_mut().zip(more) {
        *figure = figure.saturating_add(*more);
    }
}

/// What a walk placed on a host: the job, its class's memory key (`None`: it named its memory)
/// and its flat booking.
#[derive(Debug)]
struct Placed {
    host: HostId,
    job: JobId,
    key: Option<Key>,
    flat: u64,
}

/// What step A keeps beside the memory shadow.
#[derive(Debug, Default)]
pub(super) struct HeldBook {
    /// Each host's predictions waiting, with the jobs they knew on the host.
    hosts: BTreeMap<HostId, (BTreeSet<JobId>, Waiting)>,
    /// Each running job's predictions waiting, with the host they were made on.
    jobs: BTreeMap<JobId, (HostId, Waiting)>,
    /// The placements of the walk under way.
    placed: Vec<Placed>,
    /// The records `/metrics` reads.
    pub(super) view: MemoryHeld,
}

impl Engine {
    /// Begins step A's part of a walk: it has placed nothing yet.
    pub(super) fn begin_held_walk(&mut self) {
        self.memory.held.placed.clear();
    }

    /// Keeps `job`, which the walk places on `host` with `key`'s class (`None`: it named its
    /// memory) and a flat booking of `flat`, for the host's mean charge, and drops every
    /// prediction `host` keeps: the readings after it hold a job those did not charge.
    pub(super) fn held_placed(&mut self, host: &HostId, job: &JobId, key: Option<Key>, flat: u64) {
        let held = &mut self.memory.held;
        if let Some((_, waiting)) = held.hosts.get_mut(host) {
            *waiting = Waiting::default();
        }
        held.placed.push(Placed {
            host: host.clone(),
            job: job.clone(),
            key,
            flat,
        });
    }

    /// Ends step A's part of the walk at `now`: each host with a memory charge and each running
    /// job keep their predictions at the slots due, by the walk's charge and the mean charge. A
    /// host the walks find a job on that its predictions did not know drops them first. What a
    /// host or job the engine no longer holds kept is dropped.
    pub(super) fn end_held_walk(&mut self, now: FarmTime) {
        let now_ms = now.as_millis();
        let mut on: BTreeMap<HostId, BTreeSet<JobId>> = BTreeMap::new();
        let live = self.book.live.iter().map(|(job, held)| (&held.host, job));
        let placed = self.memory.held.placed.iter().map(|p| (&p.host, &p.job));
        for (host, job) in live.chain(placed) {
            on.entry(host.clone()).or_default().insert(job.clone());
        }
        let known = &self.hosts;
        let held = &mut self.memory.held;
        held.hosts.retain(|host, _| known.contains_key(host));
        held.view.hosts.retain(|host, _| known.contains_key(host));
        held.view.jobs.retain(|host, _| known.contains_key(host));
        for (host, (knew, waiting)) in &mut held.hosts {
            let jobs = on.remove(host).unwrap_or_default();
            if !jobs.is_subset(knew) {
                *waiting = Waiting::default();
            }
            *knew = jobs;
        }
        let charged: Vec<(HostId, Row)> = self
            .remaining
            .charges
            .iter()
            .map(|(host, charge)| {
                (
                    host.clone(),
                    HELD_SLOTS.map(|k| charge.total_at(offset_ms(k))),
                )
            })
            .collect();
        for (host, today) in charged {
            let jobs = on.remove(&host).unwrap_or_default();
            let kept = self.memory.held.hosts.remove(&host);
            let (knew, mut waiting) = kept.unwrap_or_else(|| (jobs, Waiting::default()));
            let due = waiting.due(now_ms);
            if due.contains(&true) {
                let mean = self.mean_host(&host, now);
                waiting.keep(now_ms, due, (today, mean));
            }
            self.memory.held.hosts.insert(host, (knew, waiting));
        }
        self.held_jobs(now);
    }

    /// Keeps the predictions of each running job at the slots due at `now`, and drops those of
    /// the jobs that no longer run. A job found on another host than its predictions' drops
    /// them.
    fn held_jobs(&mut self, now: FarmTime) {
        let now_ms = now.as_millis();
        let live = &self.book.live;
        self.memory
            .held
            .jobs
            .retain(|job, _| live.contains_key(job));
        let running: Vec<(JobId, HostId, Option<Key>, u64, u64)> = live
            .iter()
            .filter_map(|(job, held)| {
                let age = now_ms.saturating_sub(held.started_ms?);
                let key = held.memory_key.clone();
                Some((job.clone(), held.host.clone(), key, held.memory_bytes, age))
            })
            .collect();
        for (job, host, key, flat, age) in running {
            let kept = self.memory.held.jobs.remove(&job);
            let kept = kept.filter(|(on, _)| *on == host);
            let (on, mut waiting) = kept.unwrap_or_else(|| (host.clone(), Waiting::default()));
            let due = waiting.due(now_ms);
            if due.contains(&true) {
                let charge = self.remaining.charges.get(&host);
                let term = |k: usize| charge.and_then(|charge| charge.job_at(&job, offset_ms(k)));
                let today = HELD_SLOTS.map(|k| term(k).unwrap_or(flat));
                let now_held = self.held_now(&job, &host, now);
                let mean = self.mean_row(key.as_ref(), flat, (age, now_held), now);
                waiting.keep(now_ms, due, (today, mean));
            }
            self.memory.held.jobs.insert(job, (on, waiting));
        }
    }

    /// The mean charge of `host` at each slot of [`HELD_SLOTS`] at `now`, a host with a charge
    /// (which holds its leases that are not jobs, `L`) and so a reading: its live
    /// jobs' mean rows, the walk's placements on it from age 0, `L` and what the reading showed
    /// beyond `L` and the jobs it saw (`R`).
    fn mean_host(&mut self, host: &HostId, now: FarmTime) -> Row {
        let leases = self
            .remaining
            .charges
            .get(host)
            .map_or(0, HostCharge::leases);
        let reading = self.memory_reading(host);
        let (read_ms, used) = reading.map_or((0, 0), |(at, used)| (at.as_millis(), used));
        let here = self.book.live.iter().filter(|(_, held)| held.host == *host);
        let jobs: Vec<(JobId, Option<Key>, u64, Option<u64>)> = here
            .map(|(job, held)| {
                let key = held.memory_key.clone();
                (job.clone(), key, held.memory_bytes, held.started_ms)
            })
            .collect();
        let placed: Vec<(Option<Key>, u64)> = self
            .memory
            .held
            .placed
            .iter()
            .filter(|p| p.host == *host)
            .map(|p| (p.key.clone(), p.flat))
            .collect();
        let mut row = [0; SLOTS];
        let mut seen = leases;
        for (job, key, flat, started_ms) in jobs {
            let now_held = self.held_now(&job, host, now);
            let age = started_ms.map_or(0, |at| now.as_millis().saturating_sub(at));
            let mean = self.mean_row(key.as_ref(), flat, (age, now_held), now);
            // Only a job the reading saw is netted from it, as the memory charge nets it.
            if started_ms.is_some_and(|at| at <= read_ms) {
                seen = seen.saturating_add(present_of(&mean, now_held));
            }
            add(&mut row, &mean);
        }
        for (key, flat) in placed {
            let mean = self.mean_row(key.as_ref(), flat, (0, None), now);
            add(&mut row, &mean);
        }
        let residual = used.saturating_sub(seen);
        row.map(|jobs| jobs.saturating_add(leases).saturating_add(residual))
    }

    /// The mean charge's row of a job of `key`'s class (`None`: it named its memory) booking
    /// `flat`, `age_ms` old and holding `held` by a fresh report, at each slot of
    /// [`HELD_SLOTS`] at `now`: its mean row ([`js_sizing::MemoryCurve::mean_charge_at`]); its flat
    /// booking when it named its memory; its report when it has outlived every kept run of its
    /// class; else its class's flat figure, the plain mean of its last 32 memory samples, else its
    /// flat booking.
    fn mean_row(
        &mut self,
        key: Option<&Key>,
        flat: u64,
        (age_ms, held): (u64, Option<u64>),
        now: FarmTime,
    ) -> Row {
        let Some(key) = key else {
            return [flat; SLOTS];
        };
        let curve = self.memory_charge(key, flat, now);
        let reported = held.unwrap_or(0);
        if let Some(curve) = curve.as_ref() {
            let row = HELD_SLOTS.map(|k| curve.mean_charge_at(age_ms, reported, k));
            if row.iter().all(Option::is_some) {
                return row.map(|figure| figure.unwrap_or(0));
            }
        }
        let outlived = held.filter(|_| curve.is_some());
        let figure = self.sizes.class_mean_memory_of(key, day_of(now));
        [outlived.or(figure).unwrap_or(flat); SLOTS]
    }

    /// Takes `used`, a reading of `host` heard at `now`, into step A: the host's predictions
    /// whose moment it is at or after are recorded against it, or dropped.
    pub(super) fn held_heard(&mut self, host: &HostId, used: u64, now: FarmTime) {
        let held = &mut self.memory.held;
        if let Some((_, waiting)) = held.hosts.get_mut(host) {
            let pairs = held.view.hosts.entry(host.clone()).or_default();
            waiting.meet(used, now.as_millis(), pairs);
        }
    }

    /// Takes `memory`, what the running jobs of a beat of `host` heard at `now` reported holding
    /// (bytes by job id), into step A: each such job's predictions made on `host` whose moment
    /// the report is at or after are recorded against it, or dropped.
    pub(super) fn held_reported(
        &mut self,
        host: &HostId,
        memory: &BTreeMap<String, u64>,
        now: FarmTime,
    ) {
        let held = &mut self.memory.held;
        for (job, bytes) in memory {
            let job = JobId::parse(job).ok();
            let kept = job.and_then(|job| held.jobs.get_mut(&job));
            if let Some((_, waiting)) = kept.filter(|(on, _)| on == host) {
                let pairs = held.view.jobs.entry(host.clone()).or_default();
                waiting.meet(*bytes, now.as_millis(), pairs);
            }
        }
    }
}

#[cfg(test)]
#[path = "memory_held_tests.rs"]
mod tests;
