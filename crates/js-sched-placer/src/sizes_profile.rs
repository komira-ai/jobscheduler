//! The profiles a class learns in shadow and on (`docs/design/cpu-over-time.md`, step 2): for each
//! class, a CPU profile and a memory profile of the series its successful runs recorded
//! ([`js_sizing::Profile`]).
//!
//! Each run the history observes is checked against its class's profiles as they stand, then
//! learned, and a run freed while serving (not one read from the history at the start) logs one
//! line with what the profiles predicted and what the run did. The sizes a job books
//! ([`JobSizes::sized`]) are the same in every mode, and no profile is read by anything that
//! books or places under [`Curves::Off`] and [`Curves::Shadow`]. Under [`Curves::On`] the placer
//! reads a class's CPU profile when the class passes its four checks ([`JobSizes::curve_of`]), to
//! book the job's CPU by curve on the curve hosts (`docs/design/placement-profiles-live.md`);
//! under [`Curves::Shadow`] it reads the same curve only to log each job the curve would place
//! differently from the flat placement it makes; the checks' state,
//! the window of whether each run carried a usable CPU series (check 4), is kept here beside
//! the profile and rebuilt with it. Under [`Curves::Shadow`] and [`Curves::On`] the memory
//! shadow reads a class's memory profile ([`JobSizes::memory_curve_of`]) to project each host's
//! memory and record where a booking that followed it would have placed a job differently; it
//! books nothing. A class that passes its six memory checks ([`MemoryChecks`],
//! `docs/design/memory-over-time.md`, section 4) gives its memory curve to
//! [`JobSizes::memory_charge_of`]: its running jobs are charged their remaining maximum on the
//! hosts `--memory-curve-hosts` names under [`Curves::On`], and the shadow counts what that
//! charge would have placed under [`Curves::Shadow`]. The memory checks' state is kept here too
//! and rebuilt with the profile: whether each of the last runs recorded a whole memory series
//! (check 5), and, for each, whether its series stayed within the remaining maximum the class's
//! curve gave before it was learned (check 3) and whether its exact peak stayed within that
//! curve's age-0 charge (check 4). A run of a class with no memory curve yet passes both, since it
//! was booked flat, and so does a run with no whole series (check 3) or no peak (check 4).
//!
//! A run teaches its class's CPU profile when it succeeded, its CPU series is whole (it does not
//! miss the run's start), the series agrees with the run's exact CPU time, and the run was not
//! slowed by contention or held at a ceiling, or was and used more than the class's level (a
//! slowed run may only raise its class). It teaches the memory profile when it succeeded and
//! its memory series is whole. A run its host's memory ended teaches no profile; it is scored in
//! its class's check 3 (`sizes_kill`), and while that window holds a miss the memory shadow reads
//! no memory curve for the class. A class's profiles are kept for at most [`MAX_PROFILES`] classes.
//! A restart loads them from the sizes the last server kept in the store (`sizes_stored`); one
//! that finds none kept rebuilds them from the job records the store keeps; the runs freed while
//! it reads them are held, and once the ended jobs are taught one line says the checks start
//! ([`JobSizes::log_checks_start`]), before the held runs' checks. Every line of this module is
//! logged under the target `js_sched_placer::sizes::profile`.

use std::collections::BTreeMap;

use js_jobs::{JobRecord, JobResult};
use js_sizing::{
    CPU_PRESSURE_MAX_PERMILLE, CPU_UNIT, Checked, Checks, Clamp, Curve, HeldOut, HeldOutWindow,
    Key, MEMORY_UNIT, MemoryChecks, MemoryCurve, Outcome, Profile, Run, RunSeries, SeriesWindow,
    StoredClass, series_agrees,
};
use js_types::sched::FarmTime;
use tracing::info;

use super::kill::Kill;
use super::stored::Stored;
use super::{CPU_STEP, JobSizes, class_name, day_of_millis, host_share, micros, millis};
use crate::telemetry::CurveChecks;

/// The most classes whose profiles are kept: a class that starts beyond it evicts the class
/// whose last run ended earliest. The farm ran about 2,000 classes an hour, most of them once,
/// so at 2048 a class that runs less often than hourly lost its profile before its next run;
/// 16,384 keeps the classes of several hours' builds.
pub const MAX_PROFILES: usize = 16_384;

/// Whether the history learns profiles, and whether it books from them: the server's
/// `--placement-curves`. Placement is the same with [`Curves::Off`] and [`Curves::Shadow`];
/// [`Curves::On`] books a class that passes its checks by its curve.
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
    /// Learns and logs as [`Curves::Shadow`] does, and books a class that passes its four
    /// checks by its CPU curve on the curve hosts (`docs/design/placement-profiles-live.md`).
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
    /// Whether each of the class's last runs carried a usable CPU series (check 4).
    series: SeriesWindow,
    /// The memory profile, in MiB.
    memory: Profile,
    /// Whether each of the class's last runs recorded a whole memory series (memory check 5).
    memory_series: SeriesWindow,
    /// How each of the class's last successful runs did against the memory curve the class had
    /// before it (memory checks 3 and 4).
    held_out: HeldOutWindow,
    /// Whether each of the class's last scored runs its host's memory ended held more than its
    /// booking, a scored run that ran to its end passing (`sizes_kill`): while it holds a miss the
    /// memory shadow reads no memory curve for the class ([`JobSizes::memory_curve_of`]).
    kills: HeldOut,
    /// The end of the latest run taught or checked, in milliseconds since the epoch.
    last_ended_ms: u64,
}

impl ClassProfile {
    /// What this class learned, as a server keeps it in its store. The memory checks' windows of
    /// whole series and of held-out scores are not kept: a class loaded from the store starts
    /// them empty, so it books its memory flat until 12 runs have recorded a whole series again.
    pub(super) fn stored(&self) -> StoredClass {
        StoredClass {
            cpu: self.cpu.clone(),
            series: self.series.clone(),
            memory: self.memory.clone(),
            held_out: self.kills.clone(),
            last_ended_ms: self.last_ended_ms,
        }
    }

    /// The class a server kept as `stored`.
    pub(super) fn of_stored(stored: StoredClass) -> Self {
        Self {
            cpu: stored.cpu,
            series: stored.series,
            memory: stored.memory,
            memory_series: SeriesWindow::default(),
            held_out: HeldOutWindow::default(),
            kills: stored.held_out,
            last_ended_ms: stored.last_ended_ms,
        }
    }

    /// A class that has seen no run.
    fn new() -> Self {
        Self {
            cpu: Profile::new(CPU_UNIT),
            series: SeriesWindow::default(),
            memory: Profile::new(MEMORY_UNIT),
            memory_series: SeriesWindow::default(),
            held_out: HeldOutWindow::default(),
            kills: HeldOut::default(),
            last_ended_ms: 0,
        }
    }

    /// Whether the class passes its six memory checks, and none of its last scored runs its host's
    /// memory ended held more than its booking (which a class loaded from the store keeps).
    fn memory_passes(&self) -> bool {
        MemoryChecks::of(&self.memory, &self.memory_series, &self.held_out).pass()
            & self.kills.pass()
    }

    /// Scores the run `memory` records (`run` as the estimator takes it, ended at `ended_ms`)
    /// against the memory curve the class has before it learns the run, read with the run's own
    /// flat booking: whether its series stayed within the remaining maximum (check 3) and its
    /// exact peak within the age-0 charge (check 4). A class with no curve yet, a run with no
    /// whole series and a run with no peak pass the check they cannot be scored by.
    fn hold_out(&mut self, memory: Option<&Read>, run: &Run, ended_ms: u64) {
        // A run booked no memory (a whole host) has no flat to hold the curve to.
        let flat = match run.booked_memory_bytes {
            0 => u64::MAX,
            booked => booked,
        };
        let curve = MemoryCurve::of(&self.memory, flat, ended_ms);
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
        self.held_out.push(held, under_peak);
    }
}

/// The profiles of every class, at most [`MAX_PROFILES`] of them.
#[derive(Debug, Clone, Default)]
pub(super) struct Profiles {
    classes: BTreeMap<Key, ClassProfile>,
    /// How the checks of the runs freed while serving came out.
    pub(super) checks: CurveChecks,
}

/// Makes room in `classes` for `key` under `cap` classes: when `key` is new and the map is full,
/// removes the class whose last run ended earliest (the smallest key of those that tie).
fn evict_for(classes: &mut BTreeMap<Key, ClassProfile>, key: &Key, cap: usize) {
    if classes.contains_key(key) | (classes.len() < cap) {
        return;
    }
    let oldest = classes
        .iter()
        .min_by_key(|(_, class)| class.last_ended_ms)
        .map(|(oldest, _)| oldest.clone());
    if let Some(oldest) = oldest {
        classes.remove(&oldest);
    }
}

/// A series as a result records it, with its points in the profile's unit.
struct Read {
    granularity_secs: u32,
    points: Vec<u32>,
    run_usec: u64,
    partial: bool,
}

/// What one dimension (CPU or memory) of a run came to.
#[derive(Debug, Clone, Copy)]
struct Part {
    /// `learned`, `not-learned`, `no-series`, `partial`, `disagrees` or `not-a-success`.
    status: &'static str,
    /// What the check found; `None` when the run was not checked.
    checked: Option<Checked>,
}

impl Part {
    /// A dimension that was not checked, for `status`.
    const fn skipped(status: &'static str) -> Self {
        Self {
            status,
            checked: None,
        }
    }
}

/// What a dimension logs: each field of its check, in the unit of the log, absent when the run
/// was not checked or the profile had nothing to predict from.
struct Shown {
    status: &'static str,
    runs: Option<usize>,
    shaped: Option<bool>,
    mean: Option<u64>,
    level: Option<u64>,
    peak: Option<u64>,
    predicted_peak: Option<u64>,
    curve_error: Option<u64>,
    flat_error: Option<u64>,
    fit_permille: Option<u64>,
}

impl Shown {
    /// `part` with each value in the unit `scale` converts the profile's to.
    fn of(part: Part, scale: fn(u64) -> u64) -> Self {
        let checked = part.checked;
        let value = |sixteenths: u32| scale(u64::from(sixteenths));
        Self {
            status: part.status,
            runs: checked.map(|checked| checked.runs),
            shaped: checked.map(|checked| checked.shaped),
            mean: checked.map(|checked| value(checked.actual_mean)),
            level: checked
                .and_then(|checked| checked.predicted_level)
                .map(value),
            peak: checked.map(|checked| value(checked.actual_peak)),
            predicted_peak: checked
                .and_then(|checked| checked.predicted_peak)
                .map(value),
            curve_error: checked.and_then(|checked| checked.curve_error).map(scale),
            flat_error: checked.and_then(|checked| checked.flat_error).map(scale),
            fit_permille: checked.and_then(|checked| checked.window.fit_permille()),
        }
    }
}

/// A CPU value in sixteenths of a core as millicores.
fn millicores(sixteenths: u64) -> u64 {
    sixteenths.saturating_mul(1000) / 16
}

/// Whether a CPU series of the status `status` is usable (check 4): it was learned, or the profile
/// chose not to learn it; not one that was missing, partial or disagreed with the run's CPU
/// time, nor a run that was no success.
fn usable(status: &str) -> bool {
    matches!(status, "learned" | "not-learned")
}

/// A memory value, which the log gives in the profile's own unit (MiB).
fn mebibytes(value: u64) -> u64 {
    value
}

/// Whether a CPU series agrees with the run's exact CPU time, in microseconds; a run with no
/// usage has none to agree with.
fn cpu_agrees(series: RunSeries<'_>, usage_usec: Option<u64>) -> bool {
    usage_usec.is_some_and(|usec| series_agrees(series, usec))
}

/// A memory series has no exact figure to agree with.
fn memory_agrees(_: RunSeries<'_>, _: Option<u64>) -> bool {
    true
}

/// Checks `read` against `profile`, then learns it as `clean` or not (`ended_ms` is when the run
/// ended), unless the series is missing, partial or disagrees with `usage_usec`.
fn part(
    profile: &mut Profile,
    read: Option<&Read>,
    (ended_ms, clean): (u64, bool),
    usage_usec: Option<u64>,
    agrees: fn(RunSeries<'_>, Option<u64>) -> bool,
) -> Part {
    let Some(read) = read else {
        return Part::skipped("no-series");
    };
    if read.partial {
        return Part::skipped("partial");
    }
    let series = RunSeries {
        granularity_secs: read.granularity_secs,
        points: &read.points,
        run_usec: read.run_usec,
    };
    if !agrees(series, usage_usec) {
        return Part::skipped("disagrees");
    }
    let checked = profile.check_and_learn(series, ended_ms, clean);
    let status = if checked.learned {
        "learned"
    } else {
        "not-learned"
    };
    Part {
        status,
        checked: Some(checked),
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

    /// Every class that has profiles, in key order.
    pub(super) fn keys(&self) -> impl Iterator<Item = &Key> {
        self.classes.keys()
    }

    /// Holds `class` as the profiles of the class `key`, room made first as for a class's run.
    pub(super) fn insert(&mut self, key: Key, class: ClassProfile) {
        evict_for(&mut self.classes, &key, MAX_PROFILES);
        self.classes.insert(key, class);
    }

    /// The profiles of the class `key`, made when it has none (and room made first); its latest
    /// run ended at `ended_ms` or later.
    fn class_mut(&mut self, key: Key, ended_ms: u64) -> &mut ClassProfile {
        evict_for(&mut self.classes, &key, MAX_PROFILES);
        let class = self.classes.entry(key).or_insert_with(ClassProfile::new);
        class.last_ended_ms = class.last_ended_ms.max(ended_ms);
        class
    }

    /// Checks and learns both dimensions of the successful run of `job` that `result` records.
    fn check(&mut self, job: &JobRecord, result: &JobResult, run: &Run) -> (Part, Part) {
        let ended_ms = millis(result.timing.ended_at.as_duration());
        let class = self.class_mut(JobSizes::key_of(job), ended_ms);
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
            &mut class.cpu,
            cpu.as_ref(),
            (ended_ms, clean),
            usage_usec,
            cpu_agrees,
        );
        let memory = part(
            &mut class.memory,
            memory.as_ref(),
            (ended_ms, true),
            None,
            memory_agrees,
        );
        class.series.push(usable(cpu.status));
        class.memory_series.push(usable(memory.status));
        // A run its class booked flat that ran to its end passes the shadow's gate.
        if memory.checked.is_some() {
            class.kills.push(false);
        }
        (cpu, memory)
    }

    /// Scores `kill`, a run of `job` its host's memory ended, in its class's check 3: a miss when
    /// it held more up to the kill than it was charged, its booking ([`Kill::held`]). A kill with
    /// neither a series nor an exact peak is not scored. Logs the score when `log` is set.
    pub(super) fn kill(&mut self, job: &JobRecord, kill: &Kill<'_>, log: bool) {
        let Some(held) = kill.held() else {
            return;
        };
        let class = self.class_mut(JobSizes::key_of(job), kill.ended_ms);
        let charge = kill.run.booked_memory_bytes;
        let missed = held > charge;
        // What it held up to the kill is in `held`: its exact peak is scored there too.
        class.held_out.push(!missed, true);
        class.kills.push(missed);
        if log {
            info!(
                job = %job.id,
                class = %class_name(job),
                held_bytes = held,
                charge_bytes = charge,
                missed,
                misses = class.kills.misses(),
                "a run its host's memory ended was scored against what its class charged it"
            );
        }
    }

    /// Checks and learns the run of `job` that `result` records, `run` as the estimator takes
    /// it; logs the check when `log` is set.
    fn feed(&mut self, job: &JobRecord, result: &JobResult, run: &Run, log: bool) {
        if run.outcome == Outcome::NodePressureKill {
            let ended_ms = millis(result.timing.ended_at.as_duration());
            let kill = Kill {
                run: *run,
                day: day_of_millis(ended_ms),
                ended_ms,
                series: result.memory_series.as_ref(),
                exact_peak: result.usage.map(|usage| usage.peak_memory_bytes),
            };
            self.kill(job, &kill, log);
        }
        let (cpu, memory) = if run.outcome == Outcome::Success {
            self.check(job, result, run)
        } else {
            // A run that is no success starts no class; one of a class that exists is a run
            // with no usable series. A run its host's memory ended does not count in the
            // memory check of whole series (it is scored in check 3 above).
            let counts = run.outcome != Outcome::NodePressureKill;
            let class = self.classes.get_mut(&JobSizes::key_of(job));
            class.into_iter().for_each(|class| {
                class.series.push(false);
                if counts {
                    class.memory_series.push(false);
                }
            });
            (
                Part::skipped("not-a-success"),
                Part::skipped("not-a-success"),
            )
        };
        if log {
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
                "a run was checked against its class's profile"
            );
        }
    }
}

impl JobSizes {
    /// The CPU curve `key`'s class books under [`Curves::On`] for a job whose flat CPU is
    /// `flat_millis`, at `now`: `Some` for a class with a profile (so under [`Curves::Shadow`]
    /// and [`Curves::On`]) that passes all four checks ([`Checks`]) while the bounds of the hosts
    /// are known, held to a quarter core and to a quarter of the largest host's cores. Under
    /// `shadow` the placer only judges by it and books the flat number. `key` is the job's own
    /// class, never its fallback or its client's.
    pub(crate) fn curve_of(&self, key: &Key, flat_millis: u64, now: FarmTime) -> Option<Curve> {
        let (profiles, bounds) = (self.profiles.as_ref()?, self.bounds.as_ref()?);
        let class = profiles.classes.get(key)?;
        let clamp = Clamp {
            least_millis: CPU_STEP,
            most_millis: host_share(bounds),
        };
        let passes = Checks::of(&class.cpu, &class.series).pass();
        passes.then(|| Curve::of(&class.cpu, flat_millis, clamp, now.as_millis()))
    }

    /// The memory curve `key`'s class would hold for a job whose flat memory booking is
    /// `flat_bytes`, at `now` ([`MemoryCurve::of`]): `Some` while profiles are kept (under
    /// [`Curves::Shadow`] and [`Curves::On`]) for a class whose memory profile has scored enough
    /// runs and none of whose last scored runs its host's memory ended held more than its
    /// booking (such a run keeps its class flat for the next 16 scored runs). Nothing
    /// books it: only the memory shadow reads it (`crate::engine`'s `memory_shadow`). `key` is
    /// the job's own class, never its fallback or its client's.
    pub(crate) fn memory_curve_of(
        &self,
        key: &Key,
        flat_bytes: u64,
        now: FarmTime,
    ) -> Option<MemoryCurve> {
        let class = self.profiles.as_ref()?.classes.get(key)?;
        let class = Some(class).filter(|class| class.kills.pass())?;
        MemoryCurve::of(&class.memory, flat_bytes, now.as_millis())
    }

    /// The memory curve `key`'s class charges its running jobs by remaining maximum
    /// (`docs/design/memory-over-time.md`, section 2) for a job whose flat memory booking is
    /// `flat_bytes`, at `now`: [`JobSizes::memory_curve_of`], when the class passes its six memory
    /// checks ([`MemoryChecks`]). `None` books flat: profiles not kept, no profile, or a check
    /// failed. The placer charges it on the hosts `--memory-curve-hosts` names under
    /// [`Curves::On`], and the memory shadow counts it under [`Curves::Shadow`] and [`Curves::On`].
    pub(crate) fn memory_charge_of(
        &self,
        key: &Key,
        flat_bytes: u64,
        now: FarmTime,
    ) -> Option<MemoryCurve> {
        let class = self.profiles.as_ref()?.classes.get(key)?;
        let passes = class.memory_passes();
        let curve = passes.then(|| MemoryCurve::of(&class.memory, flat_bytes, now.as_millis()));
        curve.flatten()
    }

    /// How many classes with a profile pass their six memory checks (charged their remaining
    /// maximum on the named hosts under [`Curves::On`]), and how many do not (charged flat); both
    /// 0 when profiles are not kept.
    pub(crate) fn memory_curve_counts(&self) -> (u64, u64) {
        let classes = self
            .profiles
            .iter()
            .flat_map(|profiles| profiles.classes.values());
        let passing = classes
            .clone()
            .filter(|class| class.memory_passes())
            .count();
        let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
        (count(passing), count(classes.count() - passing))
    }

    /// How many classes with a profile pass their four checks (book their curve under
    /// [`Curves::On`]), and how many do not (book flat); both 0 when profiles are not kept.
    pub(crate) fn curve_counts(&self) -> (u64, u64) {
        let classes = self
            .profiles
            .iter()
            .flat_map(|profiles| profiles.classes.values());
        let passing = classes
            .clone()
            .filter(|class| Checks::of(&class.cpu, &class.series).pass())
            .count();
        let count = |n: usize| u64::try_from(n).unwrap_or(u64::MAX);
        (count(passing), count(classes.count() - passing))
    }

    /// Scores `kill`, a run of `job` its host's memory ended, in its class's check 3, when
    /// profiles are kept; logs the score when `log` is set.
    pub(super) fn profile_kill(&mut self, job: &JobRecord, kill: &Kill<'_>, log: bool) {
        if let Some(profiles) = self.profiles.as_mut() {
            profiles.kill(job, kill, log);
            class_changed(&mut self.stored, profiles, job);
        }
    }

    /// Checks the run of `job`, `run` as the estimator takes it, against its class's profiles and
    /// learns it, when profiles are kept; logs the check when `log` is set. A job with no result
    /// has no run.
    pub(super) fn profile_run(&mut self, job: &JobRecord, run: &Run, log: bool) {
        let Some(profiles) = self.profiles.as_mut() else {
            return;
        };
        job.result
            .iter()
            .for_each(|result| profiles.feed(job, result, run, log));
        class_changed(&mut self.stored, profiles, job);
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

/// Counts the profiles of `job`'s class changed in `stored`, when `profiles` hold them (a run that
/// made no class changed none).
fn class_changed(stored: &mut Stored, profiles: &Profiles, job: &JobRecord) {
    let key = JobSizes::key_of(job);
    if profiles.classes.contains_key(&key) {
        stored.class_changed(&key);
    }
}

#[cfg(test)]
#[path = "sizes_profile_tests.rs"]
pub(super) mod tests;

#[cfg(test)]
#[path = "sizes_curve_tests.rs"]
mod curve_tests;

#[cfg(test)]
#[path = "sizes_memory_checks_tests.rs"]
mod memory_checks_tests;
