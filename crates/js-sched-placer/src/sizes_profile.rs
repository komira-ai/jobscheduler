//! The profiles a class learns in shadow and on (`docs/design/cpu-over-time.md`, step 2): for each
//! class, a CPU profile and a memory profile of the series its successful runs recorded
//! ([`js_sizing::Profile`]).
//!
//! Each run the history observes is checked against its class's profiles as they stand, then
//! learned; while the kind mode is not off (`super::kind`) it is checked and learned by its
//! kind's profiles too (the class its `size-fallback` label names, when that is not its own),
//! whose checks are counted and logged nowhere. A run freed while serving (not one read from
//! the history at the start) logs one line with what the profiles predicted and what the run
//! did. The sizes a job books
//! ([`JobSizes::sized`]) are the same in every mode, and no profile is read by anything that
//! books or places under [`Curves::Off`] and [`Curves::Shadow`]. Under [`Curves::On`] the placer
//! reads a class's CPU runs once it has kept one ([`JobSizes::ahead_of`]), to judge the job's CPU
//! by its curve on the curve hosts (`docs/design/placement-profiles-live.md`), its target class's
//! when the class has none, else its target kind class's (`super::target`), and its kind's when
//! none has one and the kind mode says so (`super::kind`); under [`Curves::Shadow`] it reads
//! the same curve only to log each job the curve would place differently from the flat placement
//! it makes. The four checks gate nothing: each class's are
//! logged with its check line and counted on `/metrics` ([`JobSizes::curve_counts`]). Their
//! state, the window of whether each run carried a usable CPU series (check 4), is kept here
//! beside the profile and rebuilt with it. Under [`Curves::Shadow`] and [`Curves::On`] a class's
//! memory profile is read for a prediction's memory ([`JobSizes::memory_curve_of`]), and the
//! held-out checks score each run against the curve the class held before it. A class's memory
//! curve ([`JobSizes::ahead_of`], `docs/design/memory-over-time.md`) is what a host's memory sum
//! reads, each job on a host read by its class's recency-weighted curve at its age and a queued job
//! tested by the same curve from age 0, on the hosts whose memory the walk judges under
//! [`Curves::On`]; the memory shadow counts what that sum would have placed. Its six
//! memory checks ([`MemoryChecks`])
//! gate nothing: each class's are counted on `/metrics`
//! ([`JobSizes::memory_curve_counts`]). Their
//! state is kept here too: whether each of the last runs recorded a whole memory series (check
//! 5), and, for each, whether its series stayed within the remaining maximum the class's curve
//! gave before it was learned (check 3) and whether its exact peak stayed within that curve's
//! age-0 charge (check 4); a run its host's memory ended is scored there by what it held against
//! its booking. A class with no memory run kept yet, a run with no whole series (check 3) and
//! one with no peak (check 4) pass the check they cannot be scored by. The store keeps these two
//! windows in a row of their own beside the class's (`sizes_stored`).
//!
//! A run teaches its class's CPU profile when it succeeded, its CPU series is whole (it does not
//! miss the run's start), the series agrees with the run's exact CPU time, and the run was not
//! slowed by contention or held at a ceiling, or was and used more than the class's level (a
//! slowed run may only raise its class). The series it teaches is the one the run would have
//! recorded on a host with room for it: where the readings of its host showed the host over its
//! cores while it ran, its points are raised and its seconds shortened by how far over ([`demand`]),
//! and the check line logs that series, and after its other fields the mean of the series as the
//! run recorded it (`cpu_recorded_mean_millicores`) and how far over its cores the host was over
//! the run (`cpu_squeeze_permille`, 1000 where it was not or was never heard), so the learned mean
//! can be read beside what the run recorded. Last, when the run recorded a memory series, the line
//! gives where its measured peak came (`memory_peak_offset_ms`, from the run's start to the first
//! point of the series that holds its most memory), so it can be read beside the offset of the
//! peak its placement was charged (`memory_peak_offset_ms` of the line that logged the
//! placement). It teaches the memory profile when it succeeded and
//! its memory series is whole. A run its host's memory ended teaches no profile; it is scored in
//! its class's check 3 (`sizes_kill`), and while that window holds a miss the memory shadow reads
//! no memory curve for the class. The profiles of all classes hold at most their budget
//! ([`ProfileBudget`], a share of the server's memory limit), each class's bytes counted as it
//! learns; past nine tenths of it the classes idle past the history retention are released in the
//! background, and at the budget the classes whose last run ended earliest are evicted, but never
//! a class a job queued, placed or running names ([`bound`]). A restart loads them from the sizes the last server
//! kept in the store (`sizes_stored`); one that finds none kept rebuilds them from the job records
//! the store keeps; the runs freed while it reads them are held, and once the ended jobs are taught
//! one line says the checks start ([`JobSizes::log_checks_start`]), before the held runs' checks.
//! Beside each profile the class keeps the series each of the profile's runs recorded, as the agent
//! sent it ([`RunCurves`]): a run is learned by a profile and its series together or by neither
//! (the CPU series is the one the profile learns, after the host's squeeze is taken out), so they
//! keep the same runs. A server keeps both resources' series in a row of its own (`sizes_stored`),
//! and [`JobSizes::ahead_of`] (in `sizes_profile_ahead.rs`) gives a job's term of either resource
//! from them: the host sum of the placer reads it for each job on a curve host.
//! Every line of this module is logged under the target `js_sched_placer::sizes::profile`.

use std::cmp::Reverse;

use js_jobs::{JobId, JobRecord, JobResult};
use js_sizing::{
    CPU_PRESSURE_MAX_PERMILLE, CPU_UNIT, Checks, HeldOut, HeldOutWindow, JobCurve, Key,
    MEMORY_SLOTS, MEMORY_UNIT, MemoryChecks, MemoryCurve, Outcome, Profile, RemainingMax, Run,
    RunCurves, RunSeries, SeriesWindow, StoredClass, StoredMemoryChecks, StoredTailSpans,
    TailSpans, in_curve_slots,
};
use js_types::MemorySeries;
use js_types::sched::FarmTime;
use js_types::{CpuBasis, MemoryBasis, Slots};
use tracing::info;

use super::kill::Kill;
use super::stored::Stored;
use super::{JobSizes, class_name, day_of_millis, micros, millis};
use crate::curves::{ClassChecks, MemoryClassChecks};
use crate::telemetry::CurveChecks;
use ahead::prediction_slots;

#[path = "sizes_profile_ahead.rs"]
pub(super) mod ahead;
#[path = "sizes_profile_bound.rs"]
mod bound;
pub use bound::ProfileBudget;
#[path = "sizes_profile_curves.rs"]
mod curves;
#[path = "sizes_profile_demand.rs"]
pub(super) mod demand;
#[path = "sizes_profile_part.rs"]
mod part;

use demand::Squeeze;
use part::{
    Measured, Part, Shown, cpu_agrees, mebibytes, memory_agrees, millicores, part, series_of,
    usable,
};

/// Whether the history learns profiles, and whether it books from them: the server's
/// `--placement-curves`. Placement is the same with [`Curves::Off`] and [`Curves::Shadow`];
/// [`Curves::On`] books a class that has kept a run by its curve.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Curves {
    /// Learns nothing and logs nothing.
    #[default]
    Off,
    /// Learns a CPU and a memory profile for each class and logs one line for each run it
    /// checks while serving; projects each host's memory by its jobs' memory curves and records
    /// where a booking that followed them would have placed a job differently; and logs one line
    /// for each queued job that [`Curves::On`] would place on another host, or on none, than the
    /// flat placement it makes, placing nothing differently itself.
    Shadow,
    /// Learns and logs as [`Curves::Shadow`] does, and books a class that has kept a run by its
    /// CPU curve on the curve hosts (`docs/design/placement-profiles-live.md`).
    On,
}

impl Curves {
    /// The word the server's flag and file give this mode: `off`, `shadow` or `on`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Shadow => "shadow",
            Self::On => "on",
        }
    }

    /// The mode `word` names: exactly `off`, `shadow` or `on`; `None` for any other.
    #[must_use]
    pub fn parse(word: &str) -> Option<Self> {
        match word {
            "off" => Some(Self::Off),
            "shadow" => Some(Self::Shadow),
            "on" => Some(Self::On),
            _ => None,
        }
    }
}

/// What one class has learned: a profile of its CPU and one of its memory, and when its latest
/// run ended.
#[derive(Debug, Clone)]
pub(super) struct ClassProfile {
    /// The CPU profile, in sixteenths of a core.
    cpu: Profile,
    /// The series each run the CPU profile keeps recorded, in step with it ([`RunCurves`]).
    cpu_curves: RunCurves,
    /// Whether each of the class's last runs carried a usable CPU series (check 4).
    series: SeriesWindow,
    /// The memory profile, in MiB.
    memory: Profile,
    /// The series each run the memory profile keeps recorded, in step with it ([`RunCurves`]).
    memory_curves: RunCurves,
    /// What each run the memory profile keeps held in each span of 32 s after 128 s, in step
    /// with it ([`TailSpans`]): what its memory curve charges a job in its tail by.
    memory_spans: TailSpans,
    /// Whether each of the class's last scored runs held more memory than it was charged
    /// (check 3 of `docs/design/memory-over-time.md`, section 4).
    held_out: HeldOut,
    /// Whether each of the class's last runs recorded a whole memory series (memory check 5).
    memory_series: SeriesWindow,
    /// How each of the class's last successful runs did against the memory curve the class had
    /// before it, and each run its host's memory ended against its booking (memory checks 3 and
    /// 4).
    scored: HeldOutWindow,
    /// The end of the latest run taught or checked, in milliseconds since the epoch.
    last_ended_ms: u64,
}

impl ClassProfile {
    /// What this class learned, as a server keeps it in its store.
    pub(super) fn stored(&self) -> StoredClass {
        StoredClass {
            cpu: self.cpu.clone(),
            series: self.series.clone(),
            memory: self.memory.clone(),
            held_out: self.held_out.clone(),
            last_ended_ms: self.last_ended_ms,
        }
    }

    /// The class a server kept as `stored`.
    pub(super) fn of_stored(stored: StoredClass) -> Self {
        Self {
            cpu: stored.cpu,
            cpu_curves: RunCurves::default(),
            series: stored.series,
            memory: stored.memory,
            memory_curves: RunCurves::default(),
            memory_spans: TailSpans::default(),
            held_out: stored.held_out,
            memory_series: SeriesWindow::default(),
            scored: HeldOutWindow::default(),
            last_ended_ms: stored.last_ended_ms,
        }
    }

    /// A class that has seen no run.
    fn new() -> Self {
        Self {
            cpu: Profile::new(CPU_UNIT),
            cpu_curves: RunCurves::default(),
            series: SeriesWindow::default(),
            memory: Profile::new(MEMORY_UNIT),
            memory_curves: RunCurves::default(),
            memory_spans: TailSpans::default(),
            held_out: HeldOut::default(),
            memory_series: SeriesWindow::default(),
            scored: HeldOutWindow::default(),
            last_ended_ms: 0,
        }
    }

    /// What the class's memory checks measured, as a server keeps it beside the class's
    /// [`StoredClass`] (a row of its own, `sizes_stored`).
    pub(super) fn stored_memory(&self) -> StoredMemoryChecks {
        StoredMemoryChecks {
            series: self.memory_series.clone(),
            scored: self.scored.clone(),
        }
    }

    /// Takes the memory checks a server kept for the class as `stored`, in place of its own.
    pub(super) fn take_memory(&mut self, stored: StoredMemoryChecks) {
        self.memory_series = stored.series;
        self.scored = stored.scored;
    }

    /// What the class's memory runs held span by span after 128 s, as a server keeps it beside
    /// the class's [`StoredClass`] (a row of its own, `sizes_stored`).
    pub(super) fn stored_spans(&self) -> StoredTailSpans {
        StoredTailSpans {
            spans: self.memory_spans.clone(),
        }
    }

    /// Takes the spans a server kept for the class as `stored`, in place of its own. Spans out of
    /// step with the memory profile are read for no run ([`TailSpans`]).
    pub(super) fn take_spans(&mut self, stored: StoredTailSpans) {
        self.memory_spans = stored.spans;
    }

    /// The class's memory profile and the spans kept beside it, as a memory curve reads them.
    fn memory_runs(&self) -> (&Profile, &TailSpans) {
        (&self.memory, &self.memory_spans)
    }

    /// The class's six memory checks, as they measure its memory curve.
    fn memory_checks(&self) -> MemoryChecks {
        MemoryChecks::of(&self.memory, &self.memory_series, &self.scored)
    }

    /// Scores the run `memory` records (`run` as the estimator takes it, ended at `ended_ms`)
    /// against the memory curve the class has before it learns the run, read with the run's own
    /// flat booking ([`RemainingMax`], all of the curve the checks read): whether its series
    /// stayed within the remaining maximum (check 3) and its exact peak within the age-0 charge
    /// (check 4). A class with no curve yet, a run with no whole series and a run with no peak
    /// pass the check they cannot be scored by.
    fn hold_out(&mut self, memory: Option<&Read>, run: &Run, ended_ms: u64) {
        // A run booked no memory (a whole host) has no flat to hold the curve to.
        let flat = match run.booked_memory_bytes {
            0 => u64::MAX,
            booked => booked,
        };
        let curve = RemainingMax::from_first_run(&self.memory, flat, ended_ms);
        let whole = memory.filter(|read| !read.partial).map(|read| RunSeries {
            granularity_secs: read.granularity_secs,
            points: &read.points,
            run_usec: read.run_usec,
        });
        let held = curve
            .as_ref()
            .zip(whole)
            .is_none_or(|(curve, series)| !curve.misses(series));
        let under_peak = curve
            .as_ref()
            .zip(run.peak_memory_bytes)
            .is_none_or(|(curve, peak)| peak <= curve.age0());
        self.scored.push(held, under_peak);
    }
}

/// The profiles of every class, holding at most their budget's bytes in all ([`ProfileBudget`]).
#[derive(Debug, Clone, Default)]
pub(super) struct Profiles {
    classes: bound::Classes,
    /// How the checks of the runs freed while serving came out.
    pub(super) checks: CurveChecks,
}

/// A series as a result records it, with its points in the profile's unit.
#[derive(Debug, PartialEq, Eq)]
struct Read {
    granularity_secs: u32,
    points: Vec<u32>,
    run_usec: u64,
    partial: bool,
}

impl Read {
    /// The run's seconds as the learner reads the series ([`js_sizing::RunSeries`]):
    /// `granularity_secs` a point, the last point up to the run rounded up to a whole second, at
    /// least one second and at most a point; 0 for a series with no point.
    fn secs(&self) -> u64 {
        let g = u64::from(self.granularity_secs.max(1));
        match self.points.len() as u64 {
            0 => 0,
            n => self
                .run_usec
                .div_ceil(1_000_000)
                .clamp((n - 1) * g + 1, n * g),
        }
    }

    /// The series' mean as the learner reads it ([`js_sizing::Checked::actual_mean`]): its work over its
    /// seconds ([`Read::secs`]), rounded half up, in its unit; `None` for a series with no point.
    fn mean(&self) -> Option<u32> {
        let (secs, g) = (self.secs(), u64::from(self.granularity_secs.max(1)));
        let work: u128 = (self.points.iter().enumerate())
            .map(|(i, point)| {
                let len = secs.saturating_sub(i as u64 * g).min(g);
                u128::from(*point) * u128::from(len)
            })
            .sum();
        let secs = u128::from(secs);
        let mean = (work * 2 + secs).checked_div(secs * 2)?;
        Some(u32::try_from(mean).unwrap_or(u32::MAX))
    }
}

impl Profiles {
    /// How many classes have profiles.
    pub(super) fn len(&self) -> usize {
        self.classes.len()
    }

    /// The profiles of the class `key`, if it has them.
    pub(super) fn get(&self, key: &Key) -> Option<&ClassProfile> {
        self.classes.get(key)
    }

    /// Bounds the classes at one byte under what they hold, so that the next class put drops the
    /// one whose last run ended earliest.
    #[cfg(test)]
    pub(in crate::sizes) fn bound_under_held(&mut self) {
        let held = self.classes.bytes();
        self.classes.set_bound(held - 1);
    }

    /// Every class that has profiles, in key order.
    pub(super) fn keys(&self) -> impl Iterator<Item = &Key> {
        self.classes.keys()
    }

    /// Takes the place of `replaced`: held to its budget, counting on its counters.
    pub(super) fn carry_from(&mut self, replaced: &Profiles) {
        self.classes.carry_from(&replaced.classes);
    }

    /// Bounds the profiles by `budget`, evicting at once while they hold more than it.
    pub(super) fn set_budget(&mut self, budget: ProfileBudget) {
        self.classes.set_budget(budget);
    }

    /// The background release of the profiles at `now_ms` ([`bound`]); how many classes went.
    pub(super) fn release(&mut self, now_ms: u64) -> usize {
        self.classes.release(now_ms)
    }

    /// Whether `job` names its classes already ([`bound::Classes::name`]).
    pub(super) fn is_named(&self, job: &JobId) -> bool {
        self.classes.is_named(job)
    }

    /// Names the classes `keys` as in use by `job` ([`bound::Classes::name`]).
    pub(super) fn name(&mut self, job: JobId, keys: Vec<Key>) {
        self.classes.name(job, keys);
    }

    /// Lets go the jobs `keep` does not say are queued, placed or running
    /// ([`bound::Classes::retain_named`]).
    pub(super) fn retain_named(&mut self, keep: impl Fn(&JobId) -> bool) {
        self.classes.retain_named(keep);
    }

    /// What the profiles hold against their budget.
    pub(super) fn memory(&self) -> crate::telemetry::ProfileMemory {
        self.classes.memory()
    }

    /// Gives the class `key` the memory checks a server kept for it as `checks`, counting its bytes
    /// again; `false` when the profiles hold no such class.
    pub(super) fn take_memory(&mut self, key: &Key, checks: StoredMemoryChecks) -> bool {
        let Some(mut class) = self.classes.take(key) else {
            return false;
        };
        class.take_memory(checks);
        self.classes.put(key.clone(), class);
        true
    }

    /// Gives the class `key` the spans a server kept for it as `spans`, counting its bytes again;
    /// `false` when the profiles hold no such class.
    pub(super) fn take_spans(&mut self, key: &Key, spans: StoredTailSpans) -> bool {
        let Some(mut class) = self.classes.take(key) else {
            return false;
        };
        class.take_spans(spans);
        self.classes.put(key.clone(), class);
        true
    }

    /// Holds `class` as the profiles of the class `key`, in place of any it had, then drops the
    /// classes whose last run ended earliest while the profiles hold more than their bound, as
    /// after a class's run.
    pub(super) fn insert(&mut self, key: Key, class: ClassProfile) {
        self.classes.take(&key);
        self.classes.put(key, class);
    }

    /// Teaches the class `key` (made when it has none) a run that ended at `ended_ms` by `teach`,
    /// then counts its bytes again and, when the profiles now hold more than their bound, drops
    /// the classes whose last run ended earliest (the module docs): this one too, when its own
    /// last run ended before every other's. Answers what `teach` answers.
    fn learn<R>(
        &mut self,
        key: Key,
        ended_ms: u64,
        teach: impl FnOnce(&mut ClassProfile) -> R,
    ) -> R {
        let mut class = self.classes.take(&key).unwrap_or_else(ClassProfile::new);
        class.last_ended_ms = class.last_ended_ms.max(ended_ms);
        let learned = teach(&mut class);
        self.classes.put(key, class);
        learned
    }

    /// Checks and learns both dimensions of the successful run of `job` that `result` records,
    /// in its class, target class and (with `kinds`) kind ([`also_of`]); answers its class's.
    fn check(
        &mut self,
        job: &JobRecord,
        (result, run): (&JobResult, &Run),
        kinds: bool,
        squeeze: Option<&Squeeze>,
    ) -> (Part, Part) {
        let ended_ms = millis(result.timing.ended_at.as_duration());
        let parts = self.learn(JobSizes::key_of(job), ended_ms, |class| {
            Self::check_class(class, (result, run), ended_ms, squeeze)
        });
        for also in also_of(job, kinds) {
            self.learn(also, ended_ms, |class| {
                Self::check_class(class, (result, run), ended_ms, squeeze)
            });
        }
        parts
    }

    /// Checks and learns both dimensions of `class` from the successful run `result` records,
    /// which ended at `ended_ms`: its CPU as it would have run with room for it when `squeeze`
    /// says its host squeezed it, its memory as recorded.
    fn check_class(
        class: &mut ClassProfile,
        (result, run): (&JobResult, &Run),
        ended_ms: u64,
        squeeze: Option<&Squeeze>,
    ) -> (Part, Part) {
        // A run slowed by contention or held at a ceiling may only raise its class.
        let quiet = run
            .node_cpu_pressure_permille
            .is_some_and(|permille| permille < CPU_PRESSURE_MAX_PERMILLE);
        let clean = quiet & !run.cpu_held;
        let cpu = result.cpu_series.as_ref().map(|series| Read {
            granularity_secs: series.granularity_secs,
            points: series
                .points
                .iter()
                .map(|point| u32::from(*point))
                .collect(),
            run_usec: series.run_usec,
            partial: series.partial,
        });
        let memory = result.memory_series.as_ref().map(|series| Read {
            granularity_secs: series.granularity_secs,
            points: series.points.clone(),
            run_usec: series.run_usec,
            partial: series.partial,
        });
        let usage_usec = result.usage.map(|usage| micros(usage.cpu_time));
        class.hold_out(memory.as_ref(), run, ended_ms);
        let cpu = part(
            (&mut class.cpu, &mut class.cpu_curves),
            cpu.as_ref(),
            (ended_ms, clean),
            usage_usec,
            cpu_agrees,
            squeeze,
        )
        .recorded(cpu.as_ref(), squeeze);
        let learned = part(
            (&mut class.memory, &mut class.memory_curves),
            memory.as_ref(),
            (ended_ms, true),
            None,
            memory_agrees,
            None,
        );
        // The spans learn the run the memory profile learned, so they keep the same runs.
        if let Some(read) = memory.as_ref().filter(|_| learned.status == "learned") {
            class.memory_spans.learn(series_of(read), ended_ms);
        }
        let memory = learned;
        class.series.push(usable(cpu.status));
        class.memory_series.push(usable(memory.status));
        // A run its class booked flat that ran to its end passes check 3: memory is booked flat.
        if memory.checked.is_some() {
            class.held_out.push(false);
        }
        (cpu, memory)
    }

    /// Scores `kill`, a run of `job` its host's memory ended, in its class's check 3 (and its
    /// target class's, and its kind's when `kinds` is set): a miss when it held more up to the
    /// kill than it was charged, its booking ([`Kill::held`]). A kill with neither a series nor an
    /// exact peak is not scored. Logs its class's score when `log` is set.
    pub(super) fn kill(&mut self, job: &JobRecord, kill: &Kill<'_>, (log, kinds): (bool, bool)) {
        let Some(held) = kill.held() else {
            return;
        };
        let charge = kill.run.booked_memory_bytes;
        let missed = held > charge;
        // What it held up to the kill is in `held`: its exact peak is scored there too.
        let score = |class: &mut ClassProfile| {
            class.held_out.push(missed);
            class.scored.push(!missed, true);
            class.held_out.misses()
        };
        let misses = self.learn(JobSizes::key_of(job), kill.ended_ms, score);
        for also in also_of(job, kinds) {
            self.learn(also, kill.ended_ms, score);
        }
        if log {
            info!(
                job = %job.id,
                class = %class_name(job),
                held_bytes = held,
                charge_bytes = charge,
                missed,
                misses,
                "a run its host's memory ended was scored against what its class charged it"
            );
        }
    }

    /// Checks and learns the run of `job` that `result` records, `run` as the estimator takes
    /// it, in its class, its target class and, when `kinds` is set, its kind; logs its class's
    /// check when `log` is set.
    fn feed(
        &mut self,
        job: &JobRecord,
        (result, run): (&JobResult, &Run),
        (log, kinds): (bool, bool),
        squeeze: Option<&Squeeze>,
    ) {
        if run.outcome == Outcome::NodePressureKill {
            let ended_ms = millis(result.timing.ended_at.as_duration());
            let kill = Kill {
                run: *run,
                day: day_of_millis(ended_ms),
                ended_ms,
                series: result.memory_series.as_ref(),
                exact_peak: result.usage.map(|usage| usage.peak_memory_bytes),
            };
            self.kill(job, &kill, (log, kinds));
        }
        let (cpu, memory) = if run.outcome == Outcome::Success {
            self.check(job, (result, run), kinds, squeeze)
        } else {
            // A run that is no success starts no class; one of a class that exists is a run
            // with no usable series. It leaves the end of the class's last run as it was. A run
            // its host's memory ended does not count in the memory check of whole series (it is
            // scored in check 3 above).
            let counts = run.outcome != Outcome::NodePressureKill;
            let keys = std::iter::once(JobSizes::key_of(job)).chain(also_of(job, kinds));
            for key in keys {
                if let Some(mut class) = self.classes.take(&key) {
                    class.series.push(false);
                    if counts {
                        class.memory_series.push(false);
                    }
                    self.classes.put(key, class);
                }
            }
            (
                Part::skipped("not-a-success"),
                Part::skipped("not-a-success"),
            )
        };
        if log {
            let after = self.classes.get(&JobSizes::key_of(job)).map(Measured::of);
            let overran = |part: Part| part.checked.is_some_and(|c| c.overran == Some(true));
            self.checks.cpu.count(cpu.status, overran(cpu));
            self.checks.memory.count(memory.status, overran(memory));
            let class = class_name(job);
            let cpu = Shown::of(cpu, millicores);
            let memory = Shown::of(memory, mebibytes);
            info!(
                job = %job.id,
                %class,
                cpu = cpu.status,
                cpu_runs = cpu.runs,
                cpu_shaped = cpu.shaped,
                cpu_mean_millicores = cpu.mean,
                cpu_level_millicores = cpu.level,
                cpu_peak_millicores = cpu.peak,
                cpu_predicted_peak_millicores = cpu.predicted_peak,
                cpu_curve_error = cpu.curve_error,
                cpu_flat_error = cpu.flat_error,
                cpu_fit_permille = cpu.fit_permille,
                cpu_overruns = after.map(|after| after.overruns),
                cpu_usable_series = after.map(|after| after.usable),
                memory = memory.status,
                memory_runs = memory.runs,
                memory_shaped = memory.shaped,
                memory_mean_mib = memory.mean,
                memory_level_mib = memory.level,
                memory_peak_mib = memory.peak,
                memory_predicted_peak_mib = memory.predicted_peak,
                memory_curve_error = memory.curve_error,
                memory_flat_error = memory.flat_error,
                memory_fit_permille = memory.fit_permille,
                cpu_recorded_mean_millicores = cpu.recorded_mean,
                cpu_squeeze_permille = cpu.squeeze_permille,
                memory_peak_offset_ms = result.memory_series.as_ref().and_then(peak_offset_ms),
                "a run was checked against its class's profile"
            );
        }
    }
}

/// Where `series` reached its most memory: the offset from the run's start, in milliseconds, of
/// the first of its points that holds its largest figure; `None` for a series with no point.
fn peak_offset_ms(series: &MemorySeries) -> Option<u64> {
    let step_ms = u64::from(series.granularity_secs) * 1_000;
    let first_most = |(at, point): &(usize, &u32)| (**point, Reverse(*at));
    let most = series.points.iter().enumerate().max_by_key(first_most);
    most.map(|(at, _)| (at as u64).saturating_mul(step_ms))
}

impl JobSizes {
    /// The memory curve `key`'s class would hold for a job whose flat memory booking is
    /// `flat_bytes`, at `now` ([`MemoryCurve::of`]): `Some` while profiles are kept (under
    /// [`Curves::Shadow`] and [`Curves::On`]) for a class whose memory profile has scored enough
    /// runs and none of whose last scored runs held more than it was charged (check 3: a run its
    /// host's memory ended above its booking keeps its class flat for the next 16). Nothing
    /// charges a host by it: it is the basis of a prediction's memory ([`JobSizes::memory_basis`]).
    /// `key` is the job's own class, never its kind or its client's.
    pub(crate) fn memory_curve_of(
        &self,
        key: &Key,
        flat_bytes: u64,
        now: FarmTime,
    ) -> Option<MemoryCurve> {
        let class = self.profiles.as_ref()?.classes.get(key)?;
        let class = Some(class).filter(|class| class.held_out.pass())?;
        MemoryCurve::of(class.memory_runs(), flat_bytes, now.as_millis())
    }

    /// Drops from the profiles, as their bound drops classes, every class whose last run ended at
    /// or before `ended_ms`, keeping the others (`bound`); the summaries the flat sizes read keep
    /// every class. The history keeps profiles.
    #[cfg(test)]
    pub(crate) fn drop_profiles_ended_by(&mut self, ended_ms: u64) {
        let profiles = self.profiles.as_mut().expect("profiles are kept");
        profiles.classes.bound_to_ended_after(ended_ms);
    }

    /// The memory curve `key`'s class holds, from the class's first kept memory run
    /// ([`MemoryCurve::from_first_run`]), for a job whose flat memory booking is `flat_bytes`, at
    /// `now`: the rows the tests read the memory checks and the sum against. `None`: profiles not
    /// kept, no profile, or no memory run kept.
    #[cfg(test)]
    pub(crate) fn memory_charge_of(
        &self,
        key: &Key,
        flat_bytes: u64,
        now: FarmTime,
    ) -> Option<MemoryCurve> {
        let class = self.profiles.as_ref()?.classes.get(key)?;
        MemoryCurve::from_first_run(class.memory_runs(), flat_bytes, now.as_millis())
    }

    /// How many classes with a profile have kept a memory run (charged by their rows on the
    /// hosts whose memory the walk judges under [`Curves::On`]) and how many have not (charged
    /// flat), and how many pass each of the six memory checks ([`MemoryClassChecks`]); all 0 when
    /// profiles are not kept. A kind's or target class's profile counts as its own class.
    pub(crate) fn memory_curve_counts(&self) -> (u64, u64, MemoryClassChecks) {
        let classes = self
            .profiles
            .iter()
            .flat_map(|profiles| profiles.classes.values());
        let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
        let mut checks = MemoryClassChecks::default();
        let mut learned = 0;
        for class in classes.clone() {
            learned += usize::from(class.memory.runs() > 0);
            let of = class.memory_checks();
            checks.scored += u64::from(of.scored);
            checks.shaped += u64::from(of.shaped);
            checks.held_out += u64::from(of.held_out);
            checks.exact_peak += u64::from(of.exact_peak);
            checks.series_whole += u64::from(of.series_whole);
            checks.spread += u64::from(of.spread);
            checks.all += u64::from(of.pass() & class.held_out.pass());
        }
        (count(learned), count(classes.count() - learned), checks)
    }

    /// What `key`'s class predicts of a job's CPU, for a job that left its CPU at 0, given
    /// `curve`, the job's term at age 0 ([`JobSizes::ahead_of`]) when its class, its target class
    /// or (under `--placement-kind-curves on`) its kind has a curve: that
    /// curve in the slots of a prediction ([`prediction_slots`]) when there is one; else
    /// [`CpuBasis::NoProfile`] while no profiles are kept or the hosts' bounds are not known, or for
    /// a class with no profile; else (a class whose profile has kept no CPU run)
    /// [`CpuBasis::Gated`] with its four checks, as they measure it.
    pub(crate) fn cpu_basis(&self, key: &Key, curve: Option<&JobCurve>) -> CpuBasis {
        if let Some(slots) = curve.and_then(prediction_slots) {
            return CpuBasis::Curve(slots);
        }
        let profiles = self.profiles.as_ref().filter(|_| self.bounds.is_some());
        let Some(class) = profiles.and_then(|profiles| profiles.classes.get(key)) else {
            return CpuBasis::NoProfile;
        };
        let checks = Checks::of(&class.cpu, &class.series);
        CpuBasis::Gated(js_types::CurveChecks {
            scored: checks.scored,
            shaped: checks.shaped,
            calibrated: checks.calibrated,
            usable: checks.usable,
        })
    }

    /// What `key`'s class predicts of a job's memory, for a job that left its memory at 0 and
    /// whose flat memory booking is `flat_bytes`, at `now`: [`MemoryBasis::NoProfile`] while no
    /// profiles are kept or for a class with no profile; [`MemoryBasis::HeldOut`] while one of its
    /// last scored runs held more than it was charged; [`MemoryBasis::Unscored`] while its memory
    /// profile has no curve ([`JobSizes::memory_curve_of`]); else its curve in MiB per slot,
    /// rounded up: its booking (the 90th percentile by run of what the kept runs held at the
    /// slot, with the flat margin, held to the flat booking) at each slot a kept run reached, and
    /// its flat booking at each slot none did. It is the prediction's basis only: no host is
    /// charged by it.
    pub(crate) fn memory_basis(&self, key: &Key, flat_bytes: u64, now: FarmTime) -> MemoryBasis {
        let known = self
            .profiles
            .as_ref()
            .and_then(|profiles| profiles.classes.get(key));
        let Some(class) = known else {
            return MemoryBasis::NoProfile;
        };
        if !class.held_out.pass() {
            return MemoryBasis::HeldOut;
        }
        let curve = self.memory_curve_of(key, flat_bytes, now);
        let slots = curve.and_then(|curve| {
            let held = |slot| match curve.reach(slot) {
                0 => flat_bytes,
                _ => curve.booking(slot),
            };
            let row: Vec<u64> = (0..MEMORY_SLOTS).map(held).collect();
            let mib = in_curve_slots(&row)
                .iter()
                .map(|bytes| bytes.div_ceil(1 << 20))
                .collect();
            Slots::new(mib)
        });
        slots.map_or(MemoryBasis::Unscored, MemoryBasis::Curve)
    }

    /// How many classes with a profile have kept a CPU run (book their curve under
    /// [`Curves::On`]) and how many have not (book flat), and how many pass each of the four
    /// checks ([`ClassChecks`]); all 0 when profiles are not kept. A kind's or a target class's
    /// profile is counted as the class it is keyed as.
    pub(crate) fn curve_counts(&self) -> (u64, u64, ClassChecks) {
        let classes = self
            .profiles
            .iter()
            .flat_map(|profiles| profiles.classes.values());
        let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
        let mut checks = ClassChecks::default();
        let mut learned = 0;
        for class in classes.clone() {
            learned += usize::from(class.cpu.runs() > 0);
            let of = Checks::of(&class.cpu, &class.series);
            checks.scored += u64::from(of.scored);
            checks.shaped += u64::from(of.shaped);
            checks.calibrated += u64::from(of.calibrated);
            checks.usable += u64::from(of.usable);
            checks.all += u64::from(of.pass());
        }
        (count(learned), count(classes.count() - learned), checks)
    }

    /// Scores `kill`, a run of `job` its host's memory ended, in its class's check 3 (and its
    /// kind's, while kinds are taught), when profiles are kept; logs the score when `log` is set.
    pub(super) fn profile_kill(&mut self, job: &JobRecord, kill: &Kill<'_>, log: bool) {
        let kinds = self.teaches_kinds();
        if let Some(profiles) = self.profiles.as_mut() {
            profiles.kill(job, kill, (log, kinds));
            class_changed(&mut self.stored, profiles, job, kinds);
        }
    }

    /// Checks the run of `job`, `run` as the estimator takes it, against its class's profiles
    /// (its target class's, its kind's while kinds are taught) and learns it, when profiles are
    /// kept; logs the check when `log` is set. A job with no result has no run. Its CPU is learned
    /// as it would have run with room for it, by the squeeze of the host it ran on ([`demand`]).
    pub(super) fn profile_run(&mut self, job: &JobRecord, run: &Run, log: bool) {
        let kinds = self.teaches_kinds();
        let Some(profiles) = self.profiles.as_mut() else {
            return;
        };
        let squeeze = self.squeezes.of(job);
        job.result.iter().for_each(|result| {
            profiles.feed(job, (result, run), (log, kinds), squeeze.as_ref());
        });
        class_changed(&mut self.stored, profiles, job, kinds);
    }

    /// Logs, when profiles are kept, that the checks start: a start's teaching of the ended jobs
    /// ([`crate::place::SchedPlacer::teach`]) has taught `ended_jobs` of them in `took`, and the
    /// profiles hold the classes they made. Called once per teaching, after the ended jobs and
    /// before the runs the passes held, whose check lines follow it.
    pub(super) fn log_checks_start(&self, ended_jobs: usize, took: std::time::Duration) {
        let Some(profiles) = self.profiles.as_ref() else {
            return;
        };
        info!(
            classes = profiles.classes.len(),
            ended_jobs,
            took_secs = took.as_secs(),
            "placement curves: the shadow checks start, the profiles learned from the ended jobs"
        );
    }
}

/// Counts the profiles of `job`'s class, its target class, and its kind when `kinds` is set,
/// changed in `stored`, when `profiles` hold them (a run that made no class changed none).
fn class_changed(stored: &mut Stored, profiles: &Profiles, job: &JobRecord, kinds: bool) {
    for key in std::iter::once(JobSizes::key_of(job)).chain(also_of(job, kinds)) {
        if profiles.classes.get(&key).is_some() {
            stored.class_changed(&key);
        }
    }
}

/// The keys of the other classes a run of `job` teaches: its kind when `kinds` is set (the class
/// its `size-fallback` label names, [`JobSizes::fallback_key_of`]), its target class
/// ([`JobSizes::target_key_of`]) and its target kind class ([`JobSizes::target_kind_key_of`]),
/// whose memory runs charge a job of a class that has kept none.
fn also_of(job: &JobRecord, kinds: bool) -> impl Iterator<Item = Key> {
    let kind = kinds.then(|| JobSizes::fallback_key_of(job)).flatten();
    let target = JobSizes::target_key_of(job);
    kind.into_iter()
        .chain(target)
        .chain(JobSizes::target_kind_key_of(job))
}

#[cfg(test)]
#[path = "sizes_profile_tests.rs"]
pub(super) mod tests;

#[cfg(test)]
#[path = "sizes_curve_tests.rs"]
mod curve_tests;

#[cfg(test)]
#[path = "sizes_profile_curves_tests.rs"]
mod curves_tests;

#[cfg(test)]
#[path = "sizes_memory_checks_tests.rs"]
mod memory_checks_tests;
