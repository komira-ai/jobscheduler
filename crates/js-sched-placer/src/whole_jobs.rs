//! The queued jobs that need the whole host, queued, marked and committed by the engine
//! (design sections 5.4, 6.2 and 6.7).
//!
//! A queued whole-host job is an ordinary row of the job table, and the job table is the one
//! record of it: the engine keeps a scheduler operation for each, which is a cache of the
//! table. A pass over the tables ([`Engine::whole_jobs`], called by the placer's pass) hands
//! the engine the queued jobs, the stored marks and the hosts that said hello, and the engine
//! answers the writes the pass makes, in order ([`WholeJobStep`]); the caller commits each and
//! tells the engine how the commit went ([`Engine::whole_job_placed`],
//! [`Engine::whole_job_failed`]). The pass:
//!
//! 1. Takes the pool's whole-node settings. With none, only step 2 runs.
//! 2. Unmarks every stored mark whose job is not a queued whole-host job (the table holds
//!    none in normal operation: a cancel, a placement and a failed prepare delete the mark in
//!    the commit that writes the job).
//! 3. Cordons in the scheduler each tainted host ([`WholeJobs::tainted`]) and uncordons each
//!    one whose taint was cleared, and puts back every grant a job holds on a tainted host,
//!    keeping its queue time: a tainted host never becomes open, so a job granted it would
//!    wait there for ever while another host could take it. Then cancels the operation of
//!    every job that is no longer a queued whole-host job, and of one the scheduler finished.
//! 4. Queues each queued whole-host job the engine does not queue yet, as a whole-machine
//!    request held to the time the job was submitted, with the bars its row holds (its failed
//!    prepares, and the hosts that refused its start as held) and the mark the table holds
//!    for it. A mark is taken back only once its host said hello ([`WholeJobs::hello`]: its
//!    row is live, whichever server took the hello); one whose host has not waits for it until
//!    the mark's stored [`MarkRecord::hello_by`], its row standing meanwhile and the job not
//!    queued. A mark with no such time is given one, the store's time of the pass plus
//!    `regain_grace` ([`WholeJobStep::WaitForHello`]), and waits; at or after it the mark is
//!    deleted and the job is queued without it, to be marked again. Both are judged on the
//!    store's clock ([`WholeJobs::store_now`]), so every server judges one wait alike and a
//!    restart does not begin it again; a pass that could not read that clock leaves each
//!    waiting mark as it is. The deadline of a stored mark was raised at boot by the store
//!    ([`js_jobs::JobStore::raise_at_boot`]): the engine takes it as it is stored.
//! 5. Runs one placement round of the queue, in the term of the whole-host grants
//!    ([`super::whole::WHOLE_TERM`]).
//! 6. Reads the round, for each job in queue order: a job granted a quiet host that may take
//!    a job now is committed there; a job granted any other host keeps the grant; a job with a
//!    mark has it written when it differs from the stored one (at millisecond precision, so an
//!    unchanged mark is never rewritten; a stored mark taken back that still holds a hello
//!    wait differs, and is written without it); a job with no mark and a stored mark has the
//!    mark deleted.
//!
//! A failed prepare of a job is decided by [`failed_prepare`] (the registry's table of causes
//! and `max_replace`); the count and the bars it gives are written
//! to the job's row with the requeue, so a restart loses neither.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_agent_wire::RefusalReason;
use js_jobs::{Exclusion, FailedPrepare, JobId, JobRecord, MarkRecord, Needs};
use js_registry::{Exclusion as Barred, WholeNodeConfig, prepare_exclusion};
use js_sched::queue_status::{self, Outcome};
use js_sched::{Bar, Event, Request, RestoredMark, RestoredWhole};
use js_state::StoreTime;
use js_types::HostId;
use js_types::Timestamp;
use js_types::sched::{
    FarmTime, LeaseKind, OperationId, Qos, Resources, WaiterId, WorkKey, WorkerId,
};
use tracing::warn;

use super::jobs::job_capabilities;
use super::{Engine, Placed};
use crate::map;

/// What a pass hands the engine for the queued whole-host jobs.
#[derive(Debug, Clone, Copy)]
pub struct WholeJobs<'a> {
    /// Every queued job, in queue order ([`js_jobs::JobStore::queued`]); jobs that do not need
    /// the whole host are passed over.
    pub queued: &'a [JobRecord],
    /// Every stored mark ([`js_jobs::JobStore::marks`]).
    pub marks: &'a [MarkRecord],
    /// The hosts that said hello to this server (a session since its start).
    pub hello: &'a BTreeSet<HostId>,
    /// The hosts that may take a job now (the pass's open hosts).
    pub open: &'a BTreeSet<HostId>,
    /// The hosts a taint closes until it is cleared (a refusal `host-unsafe`, a host job's
    /// run), which no pass offers: they are cordoned in the engine's scheduler, so a
    /// whole-host job is neither marked nor granted there, and a grant a job holds there is
    /// put back. A host closed only for a passing cause (a release under way) is not one.
    pub tainted: &'a BTreeSet<HostId>,
    /// The pool's whole-node settings; `None`: the pool has none, and no whole-host job is
    /// placed.
    pub settings: Option<&'a WholeNodeConfig>,
    /// The store's time of the pass ([`js_jobs::JobStore::now`]), which a stored mark's
    /// [`MarkRecord::hello_by`] is judged by and stamped from; `None` when it could not be
    /// read, and then a mark that waits for its host's hello is neither given a time nor
    /// dropped.
    pub store_now: Option<StoreTime>,
}

/// What the pass writes for one whole-host job, in the order the engine decides them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WholeJobStep {
    /// Write this mark ([`js_jobs::JobStore::put_mark`]): made, moved, or its deadline, tail or
    /// exclusions changed.
    Mark(MarkRecord),
    /// Delete the job's mark ([`js_jobs::JobStore::delete_mark`]).
    Unmark(JobId),
    /// Give the job's stored mark on `host`, whose host has not said hello, the time it waits
    /// for that hello until ([`js_jobs::JobStore::wait_for_hello`]).
    WaitForHello {
        /// The job.
        job: JobId,
        /// The host of its stored mark.
        host: HostId,
        /// Until when the mark waits: the store's time of the pass plus `regain_grace`.
        by: StoreTime,
    },
    /// Commit the job placed on the host with the whole host booked
    /// ([`js_jobs::JobStore::place_with`]).
    Commit {
        /// The job.
        job: JobId,
        /// The host its grant is on.
        host: HostId,
    },
}

/// Why a whole-host prepare failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrepareCause {
    /// The agent refused it with this code (`exclusive_refused`).
    Refused(RefusalReason),
    /// No ready report came by the allocation's prepare deadline.
    Timeout,
}

impl Engine {
    /// One pass of the whole-host jobs at `now` (see the module documentation): the writes it
    /// makes, in order.
    pub fn whole_jobs(&mut self, input: &WholeJobs<'_>, now: FarmTime) -> Vec<WholeJobStep> {
        if let Some(settings) = input.settings {
            self.take_settings(settings);
        }
        let queue: Vec<&JobRecord> = input
            .queued
            .iter()
            .filter(|job| job.spec.needs == Needs::WholeHost)
            .collect();
        let wanted: BTreeSet<&JobId> = queue.iter().map(|job| &job.id).collect();
        let marks = input.marks.iter();
        let unwanted = marks.filter(|mark| !wanted.contains(&mark.job));
        let mut steps: Vec<WholeJobStep> = unwanted.map(|mark| unmark(&mark.job)).collect();
        if self.whole_settings.is_none() {
            return steps;
        }
        self.sync_taints(input.tainted, now);
        self.cancel_jobs(&wanted);
        steps.extend(self.queue_jobs(input, &queue, now));
        self.whole_tick(now);
        steps.extend(self.decide_jobs(input, &queue, now));
        steps
    }

    /// The commit of `job` on `host` landed: its pending grant becomes the job's hold, booking
    /// the whole host and the host ports `host_ports` the allocation holds, and the job leaves
    /// the queue. A job whose grant is gone or is on another host (a host the registry forgot
    /// since the pass decided) leaves the queue without a hold; the next pass takes the
    /// allocation up from the table. A job the engine does not queue changes nothing.
    pub fn whole_job_placed(&mut self, job: &JobId, host: &HostId, host_ports: Vec<u16>) {
        let Some(operation) = self.whole_jobs.remove(job) else {
            return;
        };
        let worker = map::worker(host);
        match self.pending(operation).filter(|(_, on)| *on == worker) {
            Some((lease, _)) => {
                let placed = Placed { lease, operation };
                self.hold_job(job, host, host_ports, placed);
            }
            None => {
                let _ = self.sched.cancel_whole(operation);
            }
        }
    }

    /// The commit of `job` failed: its grant is put back and it stays queued, keeping its queue
    /// time. A job with no grant, or one the engine does not queue, changes nothing.
    pub fn whole_job_failed(&mut self, job: &JobId) {
        let operation = self.whole_jobs.get(job).copied();
        let grant = operation.and_then(|operation| self.pending(operation));
        if let Some((lease, _)) = grant {
            let _ = self.sched.unplace_keeping_queued_at(lease);
        }
    }

    /// Cancels and forgets the operation of every job that is not in `wanted`, the queued
    /// whole-host jobs, and of every one the scheduler no longer holds unfinished: the pass
    /// queues that job again.
    fn cancel_jobs(&mut self, wanted: &BTreeSet<&JobId>) {
        let sched = &mut self.sched;
        self.whole_jobs.retain(|job, operation| {
            let state = sched.state(*operation);
            let live = state.is_some_and(|state| !state.is_done());
            let keep = wanted.contains(job) & live;
            if !keep {
                let _ = sched.cancel_whole(*operation);
            }
            keep
        });
    }

    /// Queues each of `queue` the engine does not queue yet (step 4 of the module
    /// documentation) and answers the marks it deletes.
    fn queue_jobs(
        &mut self,
        input: &WholeJobs<'_>,
        queue: &[&JobRecord],
        now: FarmTime,
    ) -> Vec<WholeJobStep> {
        let stored = stored_marks(input);
        let mut steps = Vec::new();
        for job in queue {
            if self.whole_jobs.contains_key(&job.id) {
                continue;
            }
            // A host of another platform cannot run it: the job asks for its `os`, `arch` and
            // `exec` as a queued job does. One whose constraints are no platform requirements
            // is not queued, as a queued job of such constraints is not placed.
            let none = js_types::Resources::default();
            let needs = match map::needs_of(&job_capabilities(&job.spec), &none) {
                Ok(needs) => needs,
                Err(error) => {
                    warn!(job = %job.id, %error, "a whole-host job's constraints are no platform requirements; it is not placed");
                    continue;
                }
            };
            let held = match stored.get(&job.id).copied() {
                Some(mark) if input.hello.contains(&mark.host) => Some(mark),
                Some(mark) => match self.hello_wait(mark, input.store_now) {
                    Some(step) => {
                        steps.extend(step);
                        continue;
                    }
                    None => {
                        steps.push(unmark(&job.id));
                        None
                    }
                },
                None => None,
            };
            let operation = self.submit_job((job, needs), held, now);
            self.whole_jobs.insert(job.id.clone(), operation);
        }
        steps
    }

    /// What a pass at `store_now` does with `mark`, stored for a job the engine does not queue,
    /// whose host has not said hello (step 4 of the module documentation): `Some` while the
    /// mark waits, with the write that gives it its wait when it has none yet; `None` once its
    /// wait has ended, and the mark is deleted. With no reading of the store's clock the mark
    /// waits and nothing is written.
    fn hello_wait(
        &self,
        mark: &MarkRecord,
        store_now: Option<StoreTime>,
    ) -> Option<Option<WholeJobStep>> {
        let Some(now) = store_now else {
            return Some(None);
        };
        match mark.hello_by {
            Some(by) => (now < by).then_some(None),
            None => {
                let grace = self.whole_settings.as_ref();
                let grace = grace.map_or(0, |settings| settings.regain_grace_ms);
                Some(Some(WholeJobStep::WaitForHello {
                    job: mark.job.clone(),
                    host: mark.host.clone(),
                    by: now.saturating_add(Duration::from_millis(grace)),
                }))
            }
        }
    }

    /// Queues `job`, a whole-host job that requires `needs` of its host, at the back of the
    /// scheduler's queue as a whole-machine request held to the time it was submitted, with
    /// the bars its row holds and those of `mark`, and `mark` itself: its operation.
    fn submit_job(
        &mut self,
        (job, needs): (&JobRecord, js_caps::Request),
        mark: Option<&MarkRecord>,
        now: FarmTime,
    ) -> OperationId {
        let operation = self.sched.next_operation();
        let request = Request {
            key: WorkKey::new("job", job.id.as_str()),
            qos: Qos::Batch,
            kind: LeaseKind::WholeMachine,
            // Every host is booked whole: any worker of its platform fits it.
            resources: Resources::new(0, 0),
            needs,
            hermetic: false,
            do_not_cache: true,
            whole_worker: false,
            pin: None,
        };
        let submit = Event::Submit {
            waiter: WaiterId(operation.0),
            request,
        };
        self.feed(now, submit);
        let wall = Duration::from_secs(job.spec.wall_limit_secs);
        self.sched.set_max_wall(operation, wall);
        let bars = bars_of(job, mark);
        let queued_at = farm_of(job.submitted_at);
        let restored = |mark| RestoredWhole {
            operation,
            queued_at,
            bars: bars.clone(),
            mark,
        };
        let mark = mark.map(|mark| RestoredMark {
            worker: map::worker(&mark.host),
            made: farm_of(mark.made),
            deadline: farm_of(mark.deadline),
            tail_end: mark.tail_end.map(farm_of),
        });
        // A mark the scheduler cannot hold (its host is not a worker, or another request
        // marks it) is let go: the pass deletes it and the job marks again.
        if self.sched.restore_whole(restored(mark)).is_err() {
            let _ = self.sched.restore_whole(restored(None));
        }
        operation
    }

    /// What the round decided for each job of `queue` the engine queues (step 6 of the module
    /// documentation).
    fn decide_jobs(
        &self,
        input: &WholeJobs<'_>,
        queue: &[&JobRecord],
        now: FarmTime,
    ) -> Vec<WholeJobStep> {
        let stored = stored_marks(input);
        let mut steps = Vec::new();
        for job in queue {
            // A job whose stored mark waits for its host's hello is not queued.
            let Some(operation) = self.whole_jobs.get(&job.id).copied() else {
                continue;
            };
            if let Some((_, worker)) = self.pending(operation) {
                let host = map::host_id(&worker).ok();
                let host = host.filter(|host| input.open.contains(host));
                let commit = host.map(|host| WholeJobStep::Commit {
                    job: job.id.clone(),
                    host,
                });
                steps.extend(commit);
                continue;
            }
            let mark = self.job_mark(&job.id, operation, now);
            steps.extend(mark_step(&job.id, mark, stored.get(&job.id).copied()));
        }
        steps
    }

    /// The mark `operation`, the queued operation of `job`, holds now, as the table keeps it:
    /// the host, when it was made, its deadline and tail end, and the hosts the operation is
    /// barred from at `now`.
    fn job_mark(&self, job: &JobId, operation: OperationId, now: FarmTime) -> Option<MarkRecord> {
        let mark = self.sched.whole_mark(operation)?;
        // A worker is named for a host, so its name is a host id.
        let host = map::host_id(&mark.worker).ok();
        host.map(|host| {
            let made = store_of(mark.made);
            let mut record = MarkRecord::new(job.clone(), host, made, store_of(mark.deadline));
            record.tail_end = mark.tail_end.map(store_of);
            let barred = self.sched.whole_barred(operation, now);
            record.exclusions = barred.into_iter().filter_map(excluded).collect();
            record
        })
    }
}

/// The write that deletes the mark of `job`.
fn unmark(job: &JobId) -> WholeJobStep {
    WholeJobStep::Unmark(job.clone())
}

/// The write the round's `mark` of `job` calls for, given the `stored` one: the mark when it
/// differs (or there is none stored), the delete of the stored one when the round holds none,
/// and nothing when they agree.
fn mark_step(
    job: &JobId,
    mark: Option<MarkRecord>,
    stored: Option<&MarkRecord>,
) -> Option<WholeJobStep> {
    match (mark, stored) {
        (Some(mark), Some(stored)) if reading(stored) == reading(&mark) => None,
        (Some(mark), _) => Some(WholeJobStep::Mark(mark)),
        (None, Some(_)) => Some(unmark(job)),
        (None, None) => None,
    }
}

/// The hard bar of `exclusion`: the worker is neither marked for the job nor granted to it
/// while it holds.
fn bar_of(exclusion: Barred) -> Bar {
    match exclusion {
        Barred::Until(end) => Bar::Until(FarmTime::from_millis(end.millis())),
        Barred::ForLife => Bar::ForLife,
    }
}

/// The bar a worker keeps when `bar` is set on it over `kept`: a hard bar over a back-off,
/// then the one that ends later (a bar for life never ends).
fn stronger(kept: Option<Bar>, bar: Bar) -> Bar {
    let strength = |bar: Bar| {
        let end = match bar {
            Bar::Backoff(end) | Bar::Until(end) => end.as_millis(),
            Bar::ForLife => u64::MAX,
        };
        (!matches!(bar, Bar::Backoff(_)), end)
    };
    kept.filter(|kept| strength(*kept) > strength(bar))
        .unwrap_or(bar)
}

/// The host and the exclusion of `bar` on `worker`, as the table keeps them.
fn excluded((worker, bar): (WorkerId, Bar)) -> Option<(HostId, Exclusion)> {
    let host = map::host_id(&worker).ok();
    host.map(|host| (host, exclusion_of_bar(bar)))
}

/// The stored marks of `input`, by job.
fn stored_marks<'a>(input: &WholeJobs<'a>) -> BTreeMap<&'a JobId, &'a MarkRecord> {
    input.marks.iter().map(|mark| (&mark.job, mark)).collect()
}

/// A mark as the pass compares it: store times at the millisecond the scheduler counts in,
/// the exclusions as bars.
#[derive(PartialEq)]
struct Reading<'a> {
    host: &'a HostId,
    made: FarmTime,
    deadline: FarmTime,
    tail_end: Option<FarmTime>,
    bars: BTreeMap<WorkerId, Bar>,
    hello_by: Option<FarmTime>,
}

/// `mark` as the pass compares it.
fn reading(mark: &MarkRecord) -> Reading<'_> {
    Reading {
        host: &mark.host,
        made: farm_of(mark.made),
        deadline: farm_of(mark.deadline),
        tail_end: mark.tail_end.map(farm_of),
        bars: bars_of_exclusions(&mark.exclusions),
        hello_by: mark.hello_by.map(farm_of),
    }
}

/// The bars of `exclusions`, by worker.
fn bars_of_exclusions(exclusions: &BTreeMap<HostId, Exclusion>) -> BTreeMap<WorkerId, Bar> {
    let mut bars = BTreeMap::new();
    for (host, exclusion) in exclusions {
        bars.insert(map::worker(host), bar_of_exclusion(*exclusion));
    }
    bars
}

/// The hosts `job` is kept off, as bars: those of its row ([`JobRecord::prepare_bars`]: its
/// failed prepares and the hosts that refused its start as held) and those of `mark`, the
/// stronger of two bars on one host.
fn bars_of(job: &JobRecord, mark: Option<&MarkRecord>) -> BTreeMap<WorkerId, Bar> {
    let marked = mark.into_iter().flat_map(|mark| mark.exclusions.iter());
    let mut bars = BTreeMap::new();
    for (host, exclusion) in job.prepare_bars.iter().chain(marked) {
        let worker = map::worker(host);
        let kept = bars.get(&worker).copied();
        bars.insert(worker, stronger(kept, bar_of_exclusion(*exclusion)));
    }
    bars
}

/// The hosts the bars of `job` ([`JobRecord::prepare_bars`]) keep it off at `now` when it books
/// a share of a host: each one barred until after `now`, and each one barred for life. A
/// back-off, which only a failed whole-host prepare sets, keeps a whole-host job off its host
/// only while another host could run it, and keeps a job of a share off no host.
pub(super) fn barred_hosts(job: &JobRecord, now: FarmTime) -> BTreeSet<HostId> {
    let barred = job.prepare_bars.iter().filter(|(_, bar)| match bar {
        Exclusion::Until(end) => farm_of(*end) > now,
        Exclusion::ForLife => true,
        Exclusion::Backoff(_) => false,
    });
    barred.map(|(host, _)| host.clone()).collect()
}

/// The bar of `exclusion`: the kinds are the scheduler's, with the ends on the store's clock.
fn bar_of_exclusion(exclusion: Exclusion) -> Bar {
    match exclusion {
        Exclusion::Backoff(end) => Bar::Backoff(farm_of(end)),
        Exclusion::Until(end) => Bar::Until(farm_of(end)),
        Exclusion::ForLife => Bar::ForLife,
    }
}

/// The exclusion `bar` is kept as in the table.
fn exclusion_of_bar(bar: Bar) -> Exclusion {
    match bar {
        Bar::Backoff(end) => Exclusion::Backoff(store_of(end)),
        Bar::Until(end) => Exclusion::Until(store_of(end)),
        Bar::ForLife => Exclusion::ForLife,
    }
}

/// `at` on the scheduler's clock: the store's and the scheduler's both count milliseconds
/// from the Unix epoch in the server.
pub(super) fn farm_of(at: StoreTime) -> FarmTime {
    let millis = u64::try_from(at.as_duration().as_millis());
    FarmTime::from_millis(millis.unwrap_or(u64::MAX))
}

/// `at` on the store's clock.
pub(super) fn store_of(at: FarmTime) -> StoreTime {
    StoreTime::from_duration(Duration::from_millis(at.as_millis()))
}

/// How the failed prepare of `job` on `host` at `now` ends under `settings`: the job's failed prepares plus this one; the bars the job keeps
/// are its own with the host's exclusion merged in, the registry's table of causes
/// ([`prepare_exclusion`], a back-off ending `reserve_backoff` after `now`) taking the
/// stronger bar of the two on the host; and the job is terminal when the count reaches
/// `max_replace`; a job that is not terminal carries its requeue note
/// ([`js_sched::queue_status::Outcome::Requeued`]). The flag says whether the cause taints the
/// host (the table gives it no exclusion): the caller taints it.
pub fn failed_prepare(
    job: &JobRecord,
    host: &HostId,
    cause: PrepareCause,
    settings: &WholeNodeConfig,
    now: StoreTime,
) -> (FailedPrepare, bool) {
    let failed_prepares = job.failed_prepares.saturating_add(1);
    let refused = match cause {
        PrepareCause::Refused(reason) => Some(reason),
        PrepareCause::Timeout => None,
    };
    let now_ms = farm_of(now).as_millis();
    let backoff = now_ms.saturating_add(settings.reserve_backoff_ms);
    let exclusion = prepare_exclusion(refused, Timestamp::from_millis(backoff));
    let bar = exclusion.map(bar_of);
    let mut prepare_bars = job.prepare_bars.clone();
    if let Some(bar) = bar {
        let kept = prepare_bars.get(host).map(|kept| bar_of_exclusion(*kept));
        prepare_bars.insert(host.clone(), exclusion_of_bar(stronger(kept, bar)));
    }
    let terminal = failed_prepares >= settings.max_replace;
    let requeued = Outcome::Requeued { host: host.clone() };
    let failed = FailedPrepare {
        failed_prepares,
        prepare_bars,
        terminal,
        queue: (!terminal)
            .then(|| queue_status::note(&requeued, job.queue.code()))
            .flatten(),
    };
    (failed, bar.is_none())
}

#[cfg(test)]
#[path = "whole_jobs_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "whole_jobs_taint_tests.rs"]
mod taint_tests;
