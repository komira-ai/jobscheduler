//! The registry's placer, with `js-sched` choosing the host.
//!
//! [`SchedPlacer`] keeps one scheduler for the life of the server ([`Engine`]), built once
//! from the server's configuration: the backfill setting (whether bounds are enforced, the
//! ceiling, `server.max_job_wall`, and the margin,
//! `server.backfill_margin`), the CPU slack (`--cpu-slack`, js-sched's default 1.1x unless given) and the share of each
//! host's memory it may book (`memory_schedulable_percent` of the pool). The registry
//! tells it of every hello, accepted heartbeat and host it forgets as they happen
//! ([`Placer::host_up`], [`Placer::heard`], [`Placer::jobs_memory`], [`Placer::host_gone`]),
//! so the engine's picture of the hosts follows the registry's without being rebuilt; a
//! heartbeat's load reading, and what its running jobs hold, reach the engine there, as the
//! registry vetted and converted them.
//!
//! The engine places the queued jobs when the server holds the job tables
//! ([`super::engine::jobs`]), and holds their allocations. A job that needs the whole host is
//! queued, marked and committed by the same engine ([`super::engine::whole_jobs`]), from what
//! the job tables hold, with the server's start ([`SchedPlacer::boot`]) deciding how long a
//! stored mark waits for its host to say hello.
//!
//! A host the registry removes is told to the engine; the job allocations left on it are
//! settled by the job pass from the store's rows, not from anything the placer records (design
//! `multi-instance.md`, G6). A host the engine holds a job allocation on is never forgotten for
//! silence ([`Placer::holds_work_on`]).
//!
//! Locks: the registry tells the placer of its hosts under its own lock, and a pass over the
//! queued jobs ([`super::engine::jobs`]) holds the engine's lock for as long as it decides,
//! which can be long with a long queue. So a call the registry makes never waits for the
//! engine's lock ([`Placer`]): when the engine is free it is told at once, and when a pass
//! holds it the call is kept, in the order the registry made it, and the engine is told
//! first thing when it is next taken ([`SchedPlacer::engine`]). The registry's lock, which the
//! job service's read calls and the agents' heartbeats take on the server's async workers,
//! is so never held while a pass decides. The placer never calls the registry, and a pass
//! takes its own lock, then the engine's, and reads the registry before either. The calls kept
//! for the engine and the record of what pass 2 told of the queued jobs have locks of their
//! own, leaves.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError};

use js_jobs::{JobId, JobRecord, SizedFrom};
use js_registry::Placer;
use js_sched::queue_status::Outcome;
use js_types::Clock;
use js_types::HostId;
use js_types::Shape;
use js_types::sched::FarmTime;
use js_types::sched::usage::NodeLoad;

use super::curves::{CurveSettings, CurveView, MemoryShadowView};
use super::engine::jobs::Decided;
use super::engine::jobs_resume::Resume;
use super::engine::jobs_seen::{Kept, Seen};
use super::engine::{Engine, Settings};
use super::sizes::{ColdCpuOn, ColdMemoryOn, ProfileBudget, day_of};
use super::telemetry::Telemetry;

/// The placer the registry is given: it keeps the engine, the scheduler that places the
/// queued jobs, and follows the registry's hosts.
pub struct SchedPlacer {
    pub(crate) clock: Arc<dyn Clock + Send + Sync>,
    engine: Mutex<Engine>,
    /// The registry's calls that found the engine held by a pass, in the order the registry
    /// made them, until the engine is next taken ([`SchedPlacer::engine`]). Its lock is a
    /// leaf.
    kept: Mutex<Vec<Tell>>,
    /// Held for each pass over the queued jobs, so two passes never decide at once
    /// ([`super::engine::jobs`]); taken before the engine's lock, never under it.
    passes: Mutex<()>,
    /// What pass 2 told of each job since the last pass over the queued jobs, in the order it
    /// came ([`SchedPlacer::note_outcomes`]); the pass takes them all. Its lock is a leaf.
    pub(crate) outcomes: Mutex<BTreeMap<JobId, Vec<Outcome>>>,
    /// How many times the registry changed the engine: the calls the passes over the queued
    /// jobs depend on, a call kept while the engine was held counted when it is told
    /// ([`SchedPlacer::engine_changes`]).
    changes: AtomicU64,
    /// What the last pass over the queued jobs that ran found, while it failed nothing
    /// (`engine::jobs_seen`). Its lock is a leaf.
    pub(crate) seen: Mutex<Option<Seen>>,
    /// The job tables the last pass read ([`SchedPlacer::tables`]). Its lock is a leaf, held
    /// while the tables are read.
    pub(crate) tables: Mutex<Option<Kept>>,
    /// How many changes of what the job tables hold were counted: each read of them in full,
    /// each job a submit added, and each bringing up to date from the store's feed that changed
    /// a row they hold ([`SchedPlacer::tables`]).
    pub(crate) tables_changed: AtomicU64,
    /// How many of those changes were other than a job newly queued: each read in full, and
    /// each bringing up to date that changed a row the tables held or a mark or a cordon
    /// ([`SchedPlacer::tables`]).
    pub(crate) tables_reshaped: AtomicU64,
    /// Where the walk of the last pass that ran ended, while that pass placed nothing and failed
    /// nothing (`engine::jobs_resume`): the next pass after a heartbeat or a submit walks only
    /// the jobs queued since, from there, when nothing else changed. Its lock is a leaf.
    pub(crate) resume: Mutex<Option<Resume>>,
    /// How many passes over the queued jobs were skipped, counted for the tests.
    #[cfg(any(test, feature = "test-support"))]
    pub(crate) skipped: AtomicU64,
}

impl SchedPlacer {
    /// A placer whose engine is built with `settings`, on `clock` (the registry's).
    pub fn new(settings: Settings, clock: impl Clock + Send + Sync + 'static) -> Self {
        let clock: Arc<dyn Clock + Send + Sync> = Arc::new(clock);
        let now = farm_time(&*clock);
        Self {
            engine: Mutex::new(Engine::build(settings, now)),
            kept: Mutex::default(),
            passes: Mutex::new(()),
            clock,
            outcomes: Mutex::default(),
            changes: AtomicU64::new(0),
            seen: Mutex::default(),
            tables: Mutex::default(),
            tables_changed: AtomicU64::new(0),
            tables_reshaped: AtomicU64::new(0),
            resume: Mutex::default(),
            #[cfg(any(test, feature = "test-support"))]
            skipped: AtomicU64::new(0),
        }
    }

    /// The same placer, its engine booking a job of an operating system `on` names that cold
    /// memory while the job's class has no estimate ([`Engine::with_cold_memory_on`]).
    #[must_use]
    pub fn with_cold_memory_on(self, on: ColdMemoryOn) -> Self {
        let engine = self
            .engine
            .into_inner()
            .unwrap_or_else(PoisonError::into_inner);
        Self {
            engine: Mutex::new(engine.with_cold_memory_on(on)),
            ..self
        }
    }

    /// The same placer, its engine booking a job of an operating system `on` names that cold
    /// CPU while the job's class has no CPU sample ([`Engine::with_cold_cpu_on`]).
    #[must_use]
    pub fn with_cold_cpu_on(self, on: ColdCpuOn) -> Self {
        let engine = self
            .engine
            .into_inner()
            .unwrap_or_else(PoisonError::into_inner);
        Self {
            engine: Mutex::new(engine.with_cold_cpu_on(on)),
            ..self
        }
    }

    /// The same placer, its engine booking by curve under [`crate::sizes::Curves::On`] as
    /// `curve` says ([`Engine::with_curve_settings`]).
    #[must_use]
    pub fn with_curve_settings(self, curve: CurveSettings) -> Self {
        let engine = self
            .engine
            .into_inner()
            .unwrap_or_else(PoisonError::into_inner);
        Self {
            engine: Mutex::new(engine.with_curve_settings(curve)),
            ..self
        }
    }

    /// The same placer, the class profiles of its sizes bounded by `budget` (a share of the
    /// server's memory limit, [`ProfileBudget::of_memory_limit`]): a class whose last run ended
    /// within the budget's keep window is let go only at the budget itself. A placer whose curve
    /// mode keeps no profiles has nothing to bound. A placer never given one bounds nothing.
    #[must_use]
    pub fn with_profile_budget(self, budget: ProfileBudget) -> Self {
        self.engine().sizes().set_profile_budget(budget);
        self
    }

    /// What `/metrics` reads of the curve mode ([`Engine::curve_view`]): the class counts
    /// under [`crate::sizes::Curves::Shadow`] and [`crate::sizes::Curves::On`], the hosts'
    /// peaks under `On` alone; `None` under [`crate::sizes::Curves::Off`].
    #[must_use]
    pub fn curve_view(&self) -> Option<CurveView> {
        self.engine().curve_view()
    }

    /// What `/metrics` reads of the placement ([`Engine::telemetry`]).
    #[must_use]
    pub fn telemetry(&self) -> Telemetry {
        self.engine().telemetry()
    }

    /// What `/metrics` reads of the memory shadow ([`Engine::memory_shadow_view`]); `None` under
    /// [`crate::sizes::Curves::Off`].
    #[must_use]
    pub fn memory_shadow_view(&self) -> Option<MemoryShadowView> {
        self.engine().memory_shadow_view()
    }

    /// `decided` with each placement's [`Placement::sized_from`](js_jobs::Placement::sized_from):
    /// which history sized the job, read from its record in `queued` (what the walk that
    /// decided it sized it from) as that walk saw the history on the day of `now`; none for a
    /// job that named both its CPU and its memory.
    pub(crate) fn sized_from_of(
        &self,
        queued: &[JobRecord],
        decided: Vec<Decided>,
        now: FarmTime,
    ) -> Vec<Decided> {
        let ids: BTreeSet<&JobId> = decided.iter().map(|(job, ..)| job).collect();
        let (day, mut engine) = (day_of(now), self.engine());
        let sizes = engine.sizes();
        let sized: BTreeMap<&JobId, SizedFrom> = queued
            .iter()
            .filter(|record| ids.contains(&record.id))
            .filter_map(|record| Some((&record.id, sizes.sized_from(record, day)?)))
            .collect();
        decided
            .into_iter()
            .map(|(job, host, booked, placement)| {
                let sized_from = sized.get(&job).copied();
                (
                    job,
                    host,
                    booked,
                    js_jobs::Placement {
                        sized_from,
                        ..placement
                    },
                )
            })
            .collect()
    }

    /// The engine, under its lock, told first of the registry's calls that found it held
    /// ([`Placer`]).
    pub fn engine(&self) -> MutexGuard<'_, Engine> {
        let engine = self.engine.lock().unwrap_or_else(PoisonError::into_inner);
        self.caught_up(engine)
    }

    /// The engine, under its lock and told of the kept calls, when no one holds it; `None`
    /// while a pass does.
    fn free_engine(&self) -> Option<MutexGuard<'_, Engine>> {
        let engine = match self.engine.try_lock() {
            Ok(engine) => engine,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return None,
        };
        Some(self.caught_up(engine))
    }

    /// `engine` told of the calls kept for it, in the order they came, each counted as it
    /// is told when it answers that it changed something ([`SchedPlacer::engine_changes`]).
    /// A pass reads the count after the engine is caught up ([`SchedPlacer::seen_now`]), so a
    /// kept call is counted before it or after it, never missed.
    fn caught_up<'a>(&self, mut engine: MutexGuard<'a, Engine>) -> MutexGuard<'a, Engine> {
        let kept = std::mem::take(&mut *self.kept.lock().unwrap_or_else(PoisonError::into_inner));
        for tell in kept {
            if tell.apply(&mut engine) {
                self.changes.fetch_add(1, Ordering::SeqCst);
            }
        }
        engine
    }

    /// Tells the engine `tell` now when it is free, counting the change when it answers one;
    /// keeps it for the engine's next taker when a pass holds the engine, which counts it when
    /// it is told ([`SchedPlacer::caught_up`]).
    fn tell(&self, tell: Tell) {
        match self.free_engine() {
            Some(mut engine) => {
                if tell.apply(&mut engine) {
                    self.changes.fetch_add(1, Ordering::SeqCst);
                }
            }
            None => {
                self.kept
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push(tell);
                // The holder may have let go between the try and the push: an engine free now
                // is told of the kept calls here rather than at its next taker.
                drop(self.free_engine());
            }
        }
    }

    /// `change` made to the engine under its lock, then counted
    /// ([`SchedPlacer::engine_changes`]) when it answers that it changed something: after the
    /// change, so a pass that read the count before it reads the engine before the change or
    /// counts it.
    fn changing<T>(&self, change: impl FnOnce(&mut Engine) -> (T, bool)) -> T {
        let mut engine = self.engine();
        let (answer, changed) = change(&mut engine);
        if changed {
            self.changes.fetch_add(1, Ordering::SeqCst);
        }
        drop(engine);
        answer
    }

    /// How many times the registry changed the engine, through the [`Placer`] calls that can
    /// change what a pass over the queued jobs reads of it: a hello, a host forgotten and a
    /// heartbeat that gives an allocation up count; a heartbeat that gives none up does not,
    /// whatever load reading it brings ([`Engine::heard_changed`]). A call kept while a pass held
    /// the engine counts when it is told, by what it changes. The passes' own changes are not
    /// counted (`engine::jobs_seen`).
    pub fn engine_changes(&self) -> u64 {
        self.changes.load(Ordering::SeqCst)
    }

    /// `host`, booked as `shape`, is one a pass may offer jobs although its hello may have been
    /// taken by another server (its `node/` row is live): the engine is told of it as at a
    /// hello ([`Placer::host_up`]) when it does not know the host booked as `shape`, and the
    /// change is counted then only ([`SchedPlacer::engine_changes`]).
    pub fn host_seen(&self, host: &HostId, shape: &Shape) {
        let now = self.now();
        self.changing(|engine| {
            let known = engine.knows(host, shape);
            if !known {
                engine.host_up(host, shape, now);
            }
            ((), !known)
        });
    }

    /// How many passes over the queued jobs were skipped
    /// ([`SchedPlacer::place_jobs_if_changed`]).
    #[cfg(any(test, feature = "test-support"))]
    pub fn passes_skipped(&self) -> u64 {
        self.skipped.load(Ordering::Relaxed)
    }

    /// The lock of one pass over the queued jobs.
    pub(super) fn pass(&self) -> MutexGuard<'_, ()> {
        self.passes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The farm time of the placer's clock now.
    pub fn now(&self) -> FarmTime {
        farm_time(&*self.clock)
    }

    /// Notes `outcomes`, what pass 2 reached for jobs (a refused acquire, a launch), for the
    /// next pass over the queued jobs to record on each job's queue status before its own
    /// outcome (`docs/design/queue-status.md`, section 2): pass 2 writes nothing itself, so the
    /// pass is the one writer of a job's status.
    pub fn note_outcomes(&self, outcomes: impl IntoIterator<Item = (JobId, Outcome)>) {
        let mut noted = self.outcomes.lock().unwrap_or_else(PoisonError::into_inner);
        for (job, outcome) in outcomes {
            noted.entry(job).or_default().push(outcome);
        }
    }

    /// Puts back `earlier`, what pass 2 told of jobs whose write did not land, before what it
    /// told of each since, so the next pass takes them in the order they came.
    pub(super) fn restore_outcomes(&self, earlier: BTreeMap<JobId, Vec<Outcome>>) {
        let mut noted = self.outcomes.lock().unwrap_or_else(PoisonError::into_inner);
        for (job, mut outcomes) in earlier {
            let since = noted.entry(job).or_default();
            outcomes.append(since);
            *since = outcomes;
        }
    }

    /// Takes what pass 2 told since the last pass ([`SchedPlacer::note_outcomes`]).
    pub(super) fn take_outcomes(&self) -> BTreeMap<JobId, Vec<Outcome>> {
        std::mem::take(&mut *self.outcomes.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// What the engine charges `host` by its load, for a test that reads it: `None` for a
    /// host that is no worker of the engine.
    #[cfg(any(test, feature = "test-support"))]
    pub fn load_of(&self, host: &str) -> Option<js_sched::LoadView> {
        self.engine().load_of(host)
    }

    /// How many hosts the engine keeps, for a test that holds it to the registry's.
    #[cfg(any(test, feature = "test-support"))]
    pub fn hosts_kept(&self) -> usize {
        self.engine().hosts_kept()
    }
}

#[cfg(any(test, feature = "test-support"))]
impl Default for SchedPlacer {
    /// A placer with the default settings on a clock that stands still at zero.
    fn default() -> Self {
        let clock = js_types::ManualClock::new(js_types::Timestamp::from_millis(0));
        Self::new(Settings::default(), clock)
    }
}

/// The farm time of `clock`: its milliseconds.
fn farm_time(clock: &dyn Clock) -> FarmTime {
    FarmTime::from_millis(clock.now().millis())
}

/// A call of the registry's, as the engine is told it ([`Placer`]).
enum Tell {
    /// [`Placer::host_up`], at the placer's time of the call.
    Up(HostId, Shape, FarmTime),
    /// [`Placer::host_reshaped`], at the placer's time of the call.
    Reshaped(HostId, Shape, FarmTime),
    /// [`Placer::heard`], at the placer's time of the call.
    Heard(HostId, Option<NodeLoad>, FarmTime),
    /// [`Placer::jobs_memory`], at the placer's time of the call.
    JobsMemory(HostId, BTreeMap<String, u64>, FarmTime),
    /// [`Placer::host_gone`].
    Gone(HostId),
}

impl Tell {
    /// Tells `engine`, answering whether that changed what a pass reads of it.
    fn apply(self, engine: &mut Engine) -> bool {
        match self {
            Tell::Up(host, shape, now) => {
                engine.host_up(&host, &shape, now);
                true
            }
            // The host is placed by its new shape from the next pass: a host refused every job
            // for want of swap may take one now.
            Tell::Reshaped(host, shape, now) => {
                engine.host_reshaped(&host, &shape, now);
                true
            }
            Tell::Heard(host, load, now) => engine.heard_changed(&host, load.as_ref(), now),
            // Like a load reading, what the jobs hold is no change a pass waits for: the next
            // pass that runs reads it.
            Tell::JobsMemory(host, memory, now) => {
                engine.jobs_memory_heard(&host, &memory, now);
                false
            }
            Tell::Gone(host) => {
                engine.host_gone(&host);
                true
            }
        }
    }
}

/// Each call is made under the registry's lock and never waits for the engine's: the engine
/// is told at once when it is free, else first thing when it is next taken
/// ([`SchedPlacer::tell`]).
impl Placer for SchedPlacer {
    fn host_up(&self, host: &HostId, shape: &Shape) {
        self.tell(Tell::Up(host.clone(), shape.clone(), self.now()));
    }

    fn host_reshaped(&self, host: &HostId, shape: &Shape) {
        self.tell(Tell::Reshaped(host.clone(), shape.clone(), self.now()));
    }

    fn heard(&self, host: &HostId, load: Option<&NodeLoad>) {
        self.tell(Tell::Heard(host.clone(), load.cloned(), self.now()));
    }

    fn jobs_memory(&self, host: &HostId, memory: &BTreeMap<String, u64>) {
        let told = Tell::JobsMemory(host.clone(), memory.clone(), self.now());
        self.tell(told);
    }

    /// Told to the engine only: a removed host's job allocations are freed by the job pass,
    /// from the store's rows, never here.
    fn host_gone(&self, host: &HostId) {
        self.tell(Tell::Gone(host.clone()));
    }

    /// A host the engine holds a job allocation on is not forgotten for silence: only its
    /// confirmation or the provider's absence frees that allocation (design section 6.3).
    /// While a pass holds the engine the answer is that it holds work there, so the host is
    /// kept until a call that finds the engine free asks again.
    fn holds_work_on(&self, host: &HostId) -> bool {
        self.free_engine()
            .is_none_or(|engine| engine.holds_jobs_on(host))
    }
}

#[cfg(test)]
#[path = "place_tests.rs"]
mod tests;
