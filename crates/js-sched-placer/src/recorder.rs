//! What each prediction of a host's sum later met, under `--placement-curves shadow` and `on`,
//! beside the CPU table ([`super::curve_room`]) and the memory sum ([`super::memory_room`]).
//! Nothing here places, refuses or charges a job: the walks place exactly as they would without it.
//!
//! As a walk begins, each host with a sum and a reading keeps, for each of [`RECORD_OFFSETS_MS`]
//! (now, 60 s, 300 s and 900 s ahead), what the sum says the host holds then, with the moment it is
//! for, the walk's time plus the offset, by two definitions side by side:
//! - [`RecordDefinition::Survivor`], the total of the sum placement reads ([`js_sizing::HostSum`]):
//!   each job its class's curve at its own age, each point the weighted mean over only the runs
//!   that reached it ([`js_sizing::ClassCurve::at`]), `L` and the faded correction of the reading;
//! - [`RecordDefinition::Ended0`], the same sum built again as placement once read it, each job
//!   conditioned on its age and a run that has ended counting 0
//!   ([`js_sizing::ClassCurve::at_ended0`]), corrections and `L` read the same way.
//!
//! The CPU of a host is its table's, kept for a host whose newest window is read (a reading the
//! scheduler took); its memory is its charge's. A walk keeps a prediction at an offset only once
//! the last it kept there is at least its spacing old: the larger of [`FRESH_MS`] and a sixteenth
//! of how far ahead the offset is, so a host keeps at most about sixteen waiting at each offset
//! however often the walks run.
//!
//! The first reading of a host at or after a prediction's moment takes it: when the reading is at
//! most [`FRESH_MS`] after the moment, the pair is recorded ([`Errors`]) for both definitions, what
//! the reading showed less what was predicted; later, it is dropped unrecorded. A CPU reading is
//! the newest window's mean, a memory reading the memory the host's jobs held
//! ([`Engine::memory_heard`]), so a memory prediction is the sum's total less what it charges for
//! the memory outside the jobs (`N`, [`super::memory_sum`]), which that reading does not hold. A
//! job the walk places on the host since the prediction joins each memory prediction the host
//! keeps by what the walk charged it there: its memory curve from age 0 ([`Walker`]'s), read at
//! the prediction's moment less the placement's time (at age 0 for a moment already past), the same
//! figure for both definitions; it drops every CPU prediction the host keeps. A whole-host job
//! committed there outside the walk drops every prediction, as does a job the walks find on the
//! host that its predictions did not know (one another server placed); a walk that does not offer
//! the host (cordoned, draining, held) drops what it kept. So a recorded reading holds no job its
//! prediction did not charge, and a busy host's memory predictions 60, 300 and 900 s ahead live to
//! meet their readings. The records are counted since the server started, for `/metrics`
//! ([`crate::curves::Predictions`]); a host the engine no longer knows leaves them.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use js_jobs::JobId;
use js_sizing::JobCurve;
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::curve_room::reading_of;
use super::jobs_walker::Walker;
use super::memory_shadow::FRESH_MS;
use crate::curves::{HostErrors, Predictions, RECORD_OFFSETS_MS, RecordDefinition, RecordResource};
use crate::map;
use crate::sizes::Curves;

/// The offsets a prediction is kept at.
const OFFSETS: usize = RECORD_OFFSETS_MS.len();

/// A figure at each offset.
type Row = [u64; OFFSETS];

/// One prediction waiting for what it is compared with: the moment it is for, and what each
/// definition predicted there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Predicted {
    for_ms: u64,
    ended0: u64,
    survivor: u64,
}

/// Where the predictions of `resource` at the offset numbered `offset` are kept.
const fn slot(resource: RecordResource, offset: usize) -> usize {
    (resource as usize) * OFFSETS + offset
}

/// How long the offset numbered `offset` waits between the predictions it keeps: the larger of
/// [`FRESH_MS`] and a sixteenth of how far ahead it is.
fn spacing_ms(offset: usize) -> u64 {
    (RECORD_OFFSETS_MS[offset] / 16).max(FRESH_MS)
}

/// The predictions of one host waiting, for each resource and offset, oldest first, and when the
/// last at each was kept.
#[derive(Debug, Default)]
struct Waiting {
    queues: [VecDeque<Predicted>; 2 * OFFSETS],
    kept_ms: [Option<u64>; 2 * OFFSETS],
}

impl Waiting {
    /// Drops each prediction a reading heard at `now_ms` or later could only meet too late
    /// ([`FRESH_MS`] past its moment): it would be dropped unrecorded, so a host whose agent has
    /// gone silent does not keep one for every walk.
    fn expire(&mut self, now_ms: u64) {
        for queue in &mut self.queues {
            queue.retain(|predicted| predicted.for_ms.saturating_add(FRESH_MS) >= now_ms);
        }
    }

    /// Which offsets of `resource` keep a prediction at a walk at `now_ms`: those whose last is at
    /// least their spacing old, or that kept none.
    fn due(&self, resource: RecordResource, now_ms: u64) -> [bool; OFFSETS] {
        std::array::from_fn(|offset| {
            let kept = self.kept_ms[slot(resource, offset)];
            kept.is_none_or(|kept| now_ms >= kept.saturating_add(spacing_ms(offset)))
        })
    }

    /// Keeps, at each offset `due` names, the prediction of a walk at `now_ms`: `ended0` and
    /// `survivor` there, for the walk's time plus the offset.
    fn keep(
        &mut self,
        resource: RecordResource,
        (now_ms, due): (u64, [bool; OFFSETS]),
        (ended0, survivor): (Row, Row),
    ) {
        for offset in (0..OFFSETS).filter(|offset| due[*offset]) {
            let at = slot(resource, offset);
            self.queues[at].push_back(Predicted {
                for_ms: now_ms.saturating_add(RECORD_OFFSETS_MS[offset]),
                ended0: ended0[offset],
                survivor: survivor[offset],
            });
            self.kept_ms[at] = Some(now_ms);
        }
    }

    /// Takes a job placed at `now_ms` whose memory is charged `memory` from age 0 into what waits:
    /// each memory prediction is raised by that curve at its moment less `now_ms` (at age 0 for a
    /// moment already past), by both definitions, and every CPU prediction is dropped.
    fn placed(&mut self, now_ms: u64, memory: &JobCurve) {
        for offset in 0..OFFSETS {
            let cpu = slot(RecordResource::Cpu, offset);
            self.queues[cpu].clear();
            self.kept_ms[cpu] = None;
            for predicted in &mut self.queues[slot(RecordResource::Memory, offset)] {
                let held = memory.value_at(predicted.for_ms.saturating_sub(now_ms));
                predicted.ended0 = predicted.ended0.saturating_add(held);
                predicted.survivor = predicted.survivor.saturating_add(held);
            }
        }
    }

    /// Takes the predictions of `resource` whose moment `read`, seen at `at_ms`, is at or after,
    /// recording in `errors` each that is at most [`FRESH_MS`] before it.
    fn meet(
        &mut self,
        resource: RecordResource,
        (read, at_ms): (u64, u64),
        errors: &mut HostErrors,
    ) {
        for offset in 0..OFFSETS {
            let queue = &mut self.queues[slot(resource, offset)];
            while let Some(predicted) = queue.front().copied() {
                if predicted.for_ms > at_ms {
                    break;
                }
                queue.pop_front();
                if at_ms - predicted.for_ms <= FRESH_MS {
                    let ended0 = (resource, offset, RecordDefinition::Ended0);
                    errors.add(ended0, (read, predicted.ended0));
                    let survivor = (resource, offset, RecordDefinition::Survivor);
                    errors.add(survivor, (read, predicted.survivor));
                }
            }
        }
    }
}

/// What the recorder keeps beside the engine.
#[derive(Debug, Default)]
pub(super) struct RecordBook {
    /// Each host's predictions waiting, with the jobs they knew on the host.
    hosts: BTreeMap<HostId, (BTreeSet<JobId>, Waiting)>,
    /// The records `/metrics` reads.
    pub(super) view: Predictions,
}

/// The total of a sum at each of [`RECORD_OFFSETS_MS`].
fn row(total_at: impl Fn(u64) -> u64) -> Row {
    RECORD_OFFSETS_MS.map(total_at)
}

impl Engine {
    /// Keeps the predictions of the walk beginning at `now`, after the hosts' sums are built: each
    /// host that has a sum and a reading keeps what it is predicted to hold at the offsets due. A
    /// host the walks find a job on that its predictions did not know drops them first; what a
    /// host the engine no longer holds kept is dropped, and so is what a host kept that the walk
    /// does not offer (`offered` are the hosts it does). Nothing under [`Curves::Off`].
    pub(super) fn record_walk(&mut self, offered: &BTreeSet<HostId>, now: FarmTime) {
        if self.curves == Curves::Off {
            return;
        }
        let mut on: BTreeMap<HostId, BTreeSet<JobId>> = BTreeMap::new();
        for (job, held) in &self.book.live {
            on.entry(held.host.clone()).or_default().insert(job.clone());
        }
        let known = &self.hosts;
        let records = &mut self.records;
        records.hosts.retain(|host, _| known.contains_key(host));
        records.view.retain(|host, _| known.contains_key(host));
        for (host, (knew, waiting)) in &mut records.hosts {
            let jobs = on.get(host).cloned().unwrap_or_default();
            // A host the walk does not offer (cordoned, draining, held, or booked whole) is not
            // predicted: what it kept waiting would meet readings of what the walks no longer see.
            if !jobs.is_subset(knew) || !offered.contains(host) {
                *waiting = Waiting::default();
            }
            *knew = jobs;
        }
        self.record_cpu(&on, now);
        self.record_memory(&on, now);
    }

    /// Keeps the CPU predictions of each curve host whose newest window is read, by its table
    /// (the survivors of each class) and by the table built again with ended runs counting 0.
    fn record_cpu(&mut self, on: &BTreeMap<HostId, BTreeSet<JobId>>, now: FarmTime) {
        let tables = self.book.tables.iter();
        let tables: Vec<(HostId, Row)> = tables
            .map(|(host, table)| (host.clone(), row(|offset| table.total_at(offset))))
            .collect();
        for (host, survivor) in tables {
            let view = self.sched.load_view(&map::worker(&host));
            if view.as_ref().and_then(reading_of).is_none() {
                continue;
            }
            let (knew, mut waiting) = self.waiting_of(&host, on);
            waiting.expire(now.as_millis());
            let due = waiting.due(RecordResource::Cpu, now.as_millis());
            if due.contains(&true) {
                self.book.curves.ended0(true);
                let table = self.table_of(&host, now);
                self.book.curves.ended0(false);
                let ended0 = row(|offset| table.total_at(offset));
                let keep = (now.as_millis(), due);
                waiting.keep(RecordResource::Cpu, keep, (ended0, survivor));
            }
            self.records.hosts.insert(host, (knew, waiting));
        }
    }

    /// Keeps the memory predictions of each host with a memory sum, by its sum (each class read
    /// over the runs that reached each point) and by the sum built again with ended runs counting 0.
    fn record_memory(&mut self, on: &BTreeMap<HostId, BTreeSet<JobId>>, now: FarmTime) {
        let charges = self.remaining.charges.iter();
        let charges: Vec<(HostId, Row, u64)> = charges
            .map(|(host, charge)| {
                let survivor = row(|offset| charge.held_at(offset));
                (host.clone(), survivor, charge.limit())
            })
            .collect();
        for (host, survivor, limit) in charges {
            let (knew, mut waiting) = self.waiting_of(&host, on);
            waiting.expire(now.as_millis());
            let due = waiting.due(RecordResource::Memory, now.as_millis());
            if due.contains(&true) {
                let used = self.memory_reading(&host).map(|(_, used)| used);
                self.book.curves.ended0(true);
                let charge = self.charge_of(&host, (limit, used), now);
                self.book.curves.ended0(false);
                let ended0 = row(|offset| charge.held_at(offset));
                let keep = (now.as_millis(), due);
                waiting.keep(RecordResource::Memory, keep, (ended0, survivor));
            }
            self.records.hosts.insert(host, (knew, waiting));
        }
    }

    /// What `host` kept waiting, taken out of the book, and the jobs it knew; a host that kept
    /// none knows the jobs of `on` and waits for nothing.
    fn waiting_of(
        &mut self,
        host: &HostId,
        on: &BTreeMap<HostId, BTreeSet<JobId>>,
    ) -> (BTreeSet<JobId>, Waiting) {
        let kept = self.records.hosts.remove(host);
        kept.unwrap_or_else(|| {
            (
                on.get(host).cloned().unwrap_or_default(),
                Waiting::default(),
            )
        })
    }

    /// Drops every prediction `host` keeps: a job was committed on it outside the walk (a
    /// whole-host job), which the readings after it hold and those did not charge.
    pub(super) fn record_placed(&mut self, host: &HostId) {
        if let Some((_, waiting)) = self.records.hosts.get_mut(host) {
            *waiting = Waiting::default();
        }
    }

    /// Takes `walker`, placed on `host` by the walk at `now`, into what `host` keeps waiting: its
    /// memory predictions are raised by the job's memory curve from age 0, which the walk charges
    /// it, and its CPU predictions are dropped ([`Waiting::placed`]). The job joins the jobs the
    /// predictions know, so the next walk that finds it live keeps them.
    pub(super) fn record_placed_by_walk(&mut self, walker: &Walker, host: &HostId, now: FarmTime) {
        if let Some((knew, waiting)) = self.records.hosts.get_mut(host) {
            waiting.placed(now.as_millis(), &walker.memory);
            knew.insert(walker.job.clone());
        }
    }

    /// Takes the newest window of `host`, which the scheduler has just accepted at `now`, into the
    /// recorder as the host's CPU reading ([`reading_of`]); nothing for a window that is not
    /// usable.
    pub(super) fn cpu_heard(&mut self, host: &HostId, now: FarmTime) {
        if self.curves == Curves::Off {
            return;
        }
        let view = self.sched.load_view(&map::worker(host));
        if let Some(read) = view.as_ref().and_then(reading_of) {
            self.record_heard(host, RecordResource::Cpu, read, now);
        }
    }

    /// Takes `read`, a reading of `resource` of `host` heard at `now`, into the recorder: the
    /// host's predictions whose moment it is at or after are recorded against it, or dropped.
    pub(super) fn record_heard(
        &mut self,
        host: &HostId,
        resource: RecordResource,
        read: u64,
        now: FarmTime,
    ) {
        let records = &mut self.records;
        if let Some((_, waiting)) = records.hosts.get_mut(host) {
            let errors = records.view.entry(host.clone()).or_default();
            waiting.meet(resource, (read, now.as_millis()), errors);
        }
    }
}

#[cfg(test)]
#[path = "recorder_tests.rs"]
mod tests;
