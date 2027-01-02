//! What the replay measures, in both directions, on the same run (`docs/design/placement-replay.md`,
//! section 3).
//!
//! Over-booking: per host and over time, the sum of what its running runs really held, from their
//! recorded memory series, plus what the host holds outside its jobs (the replay's
//! [`Settings::nonjob_bytes`], the reading its agent sends), against the memory the host offers for
//! booking (the server's `js_host_memory_capacity_bytes`: the host's whole memory, its `MemTotal`,
//! at the schedulable share of 100% every recorded part replays at): the host-seconds above it and
//! the most above, the host-seconds above it plus the host's swap and the most above that, and the
//! real CPU sum against the host's cores the same way.
//!
//! Under-booking: the run-seconds a run of the window waited while, with hindsight from the
//! recorded series, some host could have taken it: its own series, from the start it would have
//! had, added to what the runs already on that host really hold over their recorded rest and to
//! what the host holds outside its jobs, stays within the host's memory and CPU capacity at every
//! sampled second. Also the total queue wait of the window's runs, the runs never placed, and the
//! time from the window's start until its last run ends.
//!
//! The figures are sampled at the replay's tick; a run's memory at an age is the largest second
//! its series recorded in the span of that age (a series point is the most of its span), so a
//! sample never reads less than the run held then.

use std::collections::{BTreeMap, BTreeSet};

use js_cpu_replay::runs::{Run, Runs};
use js_sched_placer::telemetry::ProfileMemory;

use super::by_job::{Booking, ByJob};
use super::replay::{MIB, Placed, Settings};
use super::watch::Watched;

/// The most samples the hindsight judges a waiting run by on one host: a long run is sampled
/// coarser, never coarser than its series.
const ROOM_SAMPLES: u64 = 64;

/// What `run` really held and used at `age_ms` of its run: its memory in bytes and its CPU in
/// millicores, from its recorded series (the point whose span holds the age, or the last), else
/// its recorded peak memory and mean CPU; nothing past its recorded end.
pub(crate) fn at_age(run: &Run, age_ms: u64) -> (u64, u64) {
    if age_ms >= run.wall_ms {
        return (0, 0);
    }
    let memory = match &run.memory_series {
        Some(series) if !series.points.is_empty() => {
            let span = u64::from(series.granularity_secs) * 1000;
            let at = usize::try_from(age_ms / span).unwrap_or(usize::MAX);
            u64::from(series.points[at.min(series.points.len() - 1)]) * MIB
        }
        _ => run.peak_mib * MIB,
    };
    let cpu = match &run.cpu_series {
        Some(series) if !series.points.is_empty() => {
            let span = u64::from(series.granularity_secs) * 1000;
            let at = usize::try_from(age_ms / span).unwrap_or(usize::MAX);
            // A point is sixteenths of a core.
            u64::from(series.points[at.min(series.points.len() - 1)]) * 1000 / 16
        }
        _ => run.cpu_usec / run.wall_ms.max(1),
    };
    (memory, cpu)
}

/// What the measure found on one host.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct HostReport {
    /// The memory the host offers for booking, in bytes.
    pub(crate) capacity_bytes: u64,
    /// The host's swap, in bytes.
    pub(crate) swap_bytes: u64,
    /// The seconds its runs' real memory stood above its capacity.
    pub(crate) over_memory_secs: u64,
    /// The most its runs' real memory stood above its capacity, in bytes.
    pub(crate) most_over_memory_bytes: u64,
    /// The seconds its runs' real memory stood above its capacity plus its swap.
    pub(crate) over_swap_secs: u64,
    /// The most its runs' real memory stood above its capacity plus its swap, in bytes.
    pub(crate) most_over_swap_bytes: u64,
    /// The seconds its runs' real CPU stood above its cores.
    pub(crate) over_cpu_secs: u64,
    /// The most its runs' real CPU stood above its cores, in millicores.
    pub(crate) most_over_cpu_millis: u64,
}

/// A stretch of time one host's real memory stood above its capacity.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Episode {
    /// The host.
    pub(crate) host: usize,
    /// The first sample above, in milliseconds since the origin.
    pub(crate) from_ms: u64,
    /// The last sample above.
    pub(crate) to_ms: u64,
    /// The most above, in bytes.
    pub(crate) most_bytes: u64,
}

/// What the measure found.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Report {
    /// The origin of the file of runs, in milliseconds since the Unix epoch.
    pub(crate) origin_ms: u64,
    /// The window, in milliseconds since the origin.
    pub(crate) window_ms: (u64, u64),
    /// The replay's tick, in milliseconds.
    pub(crate) tick_ms: u64,
    /// Per host.
    pub(crate) hosts: Vec<HostReport>,
    /// The stretches above capacity, in time order.
    pub(crate) episodes: Vec<Episode>,
    /// The runs that arrived in the window.
    pub(crate) window_runs: u64,
    /// The runs of the window the replay placed.
    pub(crate) placed: u64,
    /// The runs of the window never placed before the replay stopped.
    pub(crate) never_placed: u64,
    /// The run-seconds a run of the window waited while some host could have taken it.
    pub(crate) room_job_secs: u64,
    /// The run-seconds the runs of the window waited in all.
    pub(crate) wait_job_secs: u64,
    /// From the window's start until the last run of the window ended, in seconds.
    pub(crate) makespan_secs: u64,
    /// The most runs that waited at once, from the opening.
    pub(crate) most_waiting: u64,
    /// When the replay stopped because more runs waited than its bound (`Settings::most_waiting`),
    /// in milliseconds since the origin; `None` when it ran to its end.
    pub(crate) overflowed_ms: Option<u64>,
    /// What the replay read of the placer's walks: the backfill and the aging of the sums hosts
    /// admitted against, which the gate does not hold ([`super::watch`]).
    pub(crate) watched: Watched,
    /// The host-seconds above capacity by the runs that held more than their booked curves
    /// ([`super::by_job`]), which the gate does not hold.
    pub(crate) by_job: String,
    /// What the placer's class profiles held at the end of the replay against the budget the
    /// server derives from its memory limit, and the classes let go: the gate holds none let go
    /// ([`super::gate::judge`]).
    pub(crate) profiles: Option<ProfileMemory>,
    /// The placements the passes made ([`Placements`]), which the gate does not hold.
    pub(crate) placements: Placements,
}

/// The placements the passes of a replay made, in the order they made them, each as its run, its
/// host and when, in milliseconds since the origin: how many, and the 64-bit FNV-1a digest of that
/// log, each number in 8 bytes little-endian, so that the placements of two placers are compared
/// byte for byte.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Placements {
    /// How many placements the passes made.
    pub(crate) count: u64,
    /// The digest of their log.
    pub(crate) digest: u64,
}

impl Default for Placements {
    fn default() -> Self {
        Self {
            count: 0,
            digest: 0xcbf2_9ce4_8422_2325,
        }
    }
}

impl Placements {
    /// Adds the placement of run `run` on host `host` at `ms` to the log.
    pub(crate) fn add(&mut self, run: usize, host: usize, ms: u64) {
        for word in [run as u64, host as u64, ms] {
            for byte in word.to_le_bytes() {
                self.digest = (self.digest ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
            }
        }
        self.count += 1;
    }
}

impl std::fmt::Display for Placements {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "placements: {} by the passes, digest {:016x}",
            self.count, self.digest
        )
    }
}

impl Report {
    /// The host-seconds above capacity, over every host.
    pub(crate) fn over_memory_secs(&self) -> u64 {
        self.hosts.iter().map(|host| host.over_memory_secs).sum()
    }

    /// The most any host stood above its capacity, in bytes.
    pub(crate) fn most_over_memory_bytes(&self) -> u64 {
        let most = self.hosts.iter().map(|host| host.most_over_memory_bytes);
        most.max().unwrap_or(0)
    }

    /// The host-seconds above capacity plus swap, over every host.
    pub(crate) fn over_swap_secs(&self) -> u64 {
        self.hosts.iter().map(|host| host.over_swap_secs).sum()
    }

    /// The host-seconds of real CPU above the cores, over every host.
    pub(crate) fn over_cpu_secs(&self) -> u64 {
        self.hosts.iter().map(|host| host.over_cpu_secs).sum()
    }

    /// The figures the gate holds against its baseline, by name, in the baseline's order.
    pub(crate) fn figures(&self) -> Vec<(&'static str, u64)> {
        vec![
            ("over_memory_host_secs", self.over_memory_secs()),
            ("most_over_memory_mib", self.most_over_memory_bytes() / MIB),
            ("over_swap_host_secs", self.over_swap_secs()),
            ("over_cpu_host_secs", self.over_cpu_secs()),
            ("room_job_secs", self.room_job_secs),
            ("wait_job_secs", self.wait_job_secs),
            ("never_placed", self.never_placed),
            ("makespan_secs", self.makespan_secs),
        ]
    }
}

/// A time `ms` since `origin_ms` as UTC, `YYYY-MM-DD hh:mm:ss`.
pub(crate) fn utc(origin_ms: u64, ms: u64) -> String {
    let secs = (origin_ms + ms) / 1000;
    let (days, of_day) = (secs / 86_400, secs % 86_400);
    // Days since the Unix epoch to a civil date (the proleptic Gregorian calendar).
    let z = i64::try_from(days).unwrap() + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02}",
        of_day / 3600,
        of_day / 60 % 60,
        of_day % 60
    )
}

impl std::fmt::Display for Report {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (from, to) = self.window_ms;
        writeln!(
            f,
            "window {} to {} UTC, tick {} s: {} runs, {} placed, {} never placed, at most {} waiting \
             at once",
            utc(self.origin_ms, from),
            utc(self.origin_ms, to),
            self.tick_ms / 1000,
            self.window_runs,
            self.placed,
            self.never_placed,
            self.most_waiting
        )?;
        for (name, value) in self.figures() {
            writeln!(f, "{name} {value}")?;
        }
        if let Some(profiles) = &self.profiles {
            let mib = |bytes: u64| bytes / MIB;
            writeln!(
                f,
                "class profiles: {} MiB held of a budget of {} MiB, {} classes released, {} evicted, \
                 over the budget {} times",
                mib(profiles.held_bytes),
                profiles.budget_bytes.map_or(0, mib),
                profiles.released,
                profiles.evicted,
                profiles.over_budget_total
            )?;
        }
        writeln!(
            f,
            "host  capacity_gib  swap_gib  over_s  most_over_gib  over_swap_s  most_over_swap_gib  over_cpu_s  most_over_cores"
        )?;
        for (index, host) in self.hosts.iter().enumerate() {
            let gib = |bytes: u64| bytes as f64 / f64::from(1u32 << 30);
            writeln!(
                f,
                "host-{:<2} {:>10.1} {:>9.1} {:>7} {:>14.1} {:>12} {:>19.1} {:>11} {:>16.1}",
                index + 1,
                gib(host.capacity_bytes),
                gib(host.swap_bytes),
                host.over_memory_secs,
                gib(host.most_over_memory_bytes),
                host.over_swap_secs,
                gib(host.most_over_swap_bytes),
                host.over_cpu_secs,
                host.most_over_cpu_millis as f64 / 1000.0
            )?;
        }
        write!(f, "{}", self.watched)?;
        writeln!(f, "stretches above capacity:")?;
        for episode in &self.episodes {
            writeln!(
                f,
                "  host-{} {} to {}: up to {:.1} GiB above",
                episode.host + 1,
                utc(self.origin_ms, episode.from_ms),
                utc(self.origin_ms, episode.to_ms),
                episode.most_bytes as f64 / f64::from(1u32 << 30)
            )?;
        }
        Ok(())
    }
}

/// The measure while the replay runs.
pub(crate) struct Measure<'a> {
    runs: &'a Runs,
    settings: Settings,
    /// The memory each host offers for booking.
    capacities: Vec<u64>,
    hosts: Vec<HostReport>,
    episodes: Vec<Episode>,
    /// The open stretch above capacity of each host.
    open: Vec<Option<Episode>>,
    placed: BTreeMap<usize, Placed>,
    room_job_secs: u64,
    last_end_ms: u64,
    by_job: ByJob<'a>,
}

impl<'a> Measure<'a> {
    /// The measure of `runs` replayed as `settings` say, on hosts that offer `capacities` of
    /// memory.
    pub(crate) fn new(runs: &'a Runs, settings: Settings, capacities: Vec<u64>) -> Self {
        let hosts = runs
            .hosts
            .iter()
            .zip(&capacities)
            .map(|(host, capacity)| HostReport {
                capacity_bytes: *capacity,
                swap_bytes: host.swap_bytes,
                ..HostReport::default()
            })
            .collect();
        Self {
            runs,
            settings,
            open: vec![None; runs.hosts.len()],
            capacities,
            hosts,
            episodes: Vec::new(),
            placed: BTreeMap::new(),
            room_job_secs: 0,
            last_end_ms: runs.window_ms.0,
            by_job: ByJob::new(runs, settings.tick_ms),
        }
    }

    /// Whether `run` arrived in the window: at or after its start, and before its end (a run that
    /// arrives later is not replayed).
    fn in_window(&self, run: usize) -> bool {
        let (from, to) = self.runs.window_ms;
        (from..to).contains(&self.runs.runs[run].arrive_ms)
    }

    /// The replay's pass placed `run` as `at` says, booked as `booking` says.
    pub(crate) fn placed(&mut self, run: usize, at: Placed, booking: Booking) {
        if self.in_window(run) {
            self.placed.insert(run, at);
        }
        self.by_job.placed(run, at, booking);
    }

    /// `run`, placed as `at` says, ended.
    pub(crate) fn ended(&mut self, run: usize, at: Placed) {
        self.by_job.ended(run);
        if self.in_window(run) {
            self.last_end_ms = self.last_end_ms.max(at.ends_ms);
        }
    }

    /// The CPU a host offers: its cores times one plus the slack, as the server offers it.
    fn cpu_capacity(&self, host: usize) -> u64 {
        self.runs.hosts[host].cpu_millis * (1000 + self.settings.cpu_slack_permille) / 1000
    }

    /// The samples at `ms`: each host's real sums, and, when `judge_room` says, which runs of
    /// `waiting` some host could have taken.
    pub(crate) fn tick(
        &mut self,
        ms: u64,
        placed: &BTreeMap<usize, Placed>,
        (waiting, judge_room): (&BTreeSet<usize>, bool),
    ) {
        if ms < self.runs.window_ms.0 {
            return;
        }
        let tick_secs = self.settings.tick_ms / 1000;
        // A host's real memory is its runs' and what it holds outside them.
        let mut sums = vec![(self.settings.nonjob_bytes, 0u64); self.runs.hosts.len()];
        for (run, at) in placed {
            if at.started_ms <= ms {
                let (memory, cpu) = at_age(&self.runs.runs[*run], ms - at.started_ms);
                sums[at.host].0 += memory;
                sums[at.host].1 += cpu;
            }
        }
        for (host, (memory, cpu)) in sums.into_iter().enumerate() {
            let report = &mut self.hosts[host];
            let capacity = self.capacities[host];
            if memory > capacity {
                let on: Vec<(usize, u64)> = placed
                    .iter()
                    .filter(|(_, at)| at.host == host && at.started_ms <= ms)
                    .map(|(run, at)| (*run, ms - at.started_ms))
                    .collect();
                self.by_job.over(&on);
                let over = memory - capacity;
                report.over_memory_secs += tick_secs;
                report.most_over_memory_bytes = report.most_over_memory_bytes.max(over);
                let open = self.open[host].get_or_insert(Episode {
                    host,
                    from_ms: ms,
                    to_ms: ms,
                    most_bytes: 0,
                });
                open.to_ms = ms;
                open.most_bytes = open.most_bytes.max(over);
            } else if let Some(closed) = self.open[host].take() {
                self.episodes.push(closed);
            }
            if memory > capacity + report.swap_bytes {
                let over = memory - capacity - report.swap_bytes;
                report.over_swap_secs += tick_secs;
                report.most_over_swap_bytes = report.most_over_swap_bytes.max(over);
            }
            let cores = self.runs.hosts[host].cpu_millis;
            if cpu > cores {
                report.over_cpu_secs += tick_secs;
                report.most_over_cpu_millis = report.most_over_cpu_millis.max(cpu - cores);
            }
        }
        if judge_room {
            self.judge_room(ms, placed, waiting);
        }
    }

    /// Credits the run-seconds since the last judgement to each run of the window in `waiting`
    /// that some host could have taken at `ms`.
    fn judge_room(&mut self, ms: u64, placed: &BTreeMap<usize, Placed>, waiting: &BTreeSet<usize>) {
        let step = self.settings.tick_ms;
        let judged: Vec<usize> = waiting
            .iter()
            .copied()
            .filter(|run| self.in_window(*run))
            .collect();
        let life = |run: &Run| run.start_ms + run.wall_ms;
        let Some(horizon) = judged.iter().map(|run| life(&self.runs.runs[*run])).max() else {
            return;
        };
        // What the runs already on each host really hold and use from `ms` on, a sample a step,
        // as far as the longest life of a waiting run.
        let horizon = usize::try_from(horizon.div_ceil(step)).unwrap();
        let mut ahead: Vec<Vec<(u64, u64)>> = vec![Vec::new(); self.runs.hosts.len()];
        for (run, at) in placed {
            let profile = &mut ahead[at.host];
            let left = usize::try_from(at.ends_ms.saturating_sub(ms).div_ceil(step)).unwrap();
            let samples = left.min(horizon);
            if profile.len() < samples {
                profile.resize(samples, (0, 0));
            }
            for (sample, slot) in profile.iter_mut().enumerate().take(samples) {
                let then = ms + step * sample as u64;
                if then >= at.started_ms {
                    let (memory, cpu) = at_age(&self.runs.runs[*run], then - at.started_ms);
                    slot.0 += memory;
                    slot.1 += cpu;
                }
            }
        }
        let credit = self.settings.room_every * step / 1000;
        for run in judged {
            let record = &self.runs.runs[run];
            let life = life(record);
            // A sample a step, or coarser for a long run: at most ROOM_SAMPLES.
            let every = life.div_ceil(ROOM_SAMPLES).div_ceil(step).max(1) * step;
            let fits = (0..self.runs.hosts.len()).any(|host| {
                let (memory_room, cpu_room) = (self.capacities[host], self.cpu_capacity(host));
                (0..life.max(1))
                    .step_by(usize::try_from(every).unwrap())
                    .all(|offset| {
                        let own = at_age(record, offset.saturating_sub(record.start_ms));
                        let own = if offset < record.start_ms {
                            (0, 0)
                        } else {
                            own
                        };
                        let sample = usize::try_from(offset / step).unwrap();
                        let (memory, cpu) = ahead[host].get(sample).copied().unwrap_or((0, 0));
                        memory + own.0 + self.settings.nonjob_bytes <= memory_room
                            && cpu + own.1 <= cpu_room
                    })
            });
            if fits {
                self.room_job_secs += credit;
            }
        }
    }

    /// The report, the replay having stopped at `ms` with `waiting` still waiting.
    pub(crate) fn report(
        mut self,
        ms: u64,
        waiting: &BTreeSet<usize>,
        (most_waiting, overflowed_ms): (usize, Option<u64>),
    ) -> Report {
        for open in std::mem::take(&mut self.open).into_iter().flatten() {
            self.episodes.push(open);
        }
        self.episodes
            .sort_by_key(|episode| (episode.from_ms, episode.host));
        let window: Vec<usize> = (0..self.runs.runs.len())
            .filter(|run| self.in_window(*run))
            .collect();
        let wait_ms: u64 = window
            .iter()
            .map(|run| {
                let arrive = self.runs.runs[*run].arrive_ms;
                let placed = self.placed.get(run).map_or(ms, |at| at.placed_ms);
                placed.saturating_sub(arrive)
            })
            .sum();
        let never_placed = waiting.iter().filter(|run| self.in_window(**run)).count();
        Report {
            origin_ms: self.runs.origin_ms,
            window_ms: self.runs.window_ms,
            tick_ms: self.settings.tick_ms,
            hosts: self.hosts,
            episodes: self.episodes,
            window_runs: window.len() as u64,
            placed: self.placed.len() as u64,
            never_placed: never_placed as u64,
            room_job_secs: self.room_job_secs,
            wait_job_secs: wait_ms / 1000,
            makespan_secs: self.last_end_ms.saturating_sub(self.runs.window_ms.0) / 1000,
            most_waiting: most_waiting as u64,
            overflowed_ms,
            watched: Watched::default(),
            by_job: self.by_job.text(),
            profiles: None,
            placements: Placements::default(),
        }
    }
}
