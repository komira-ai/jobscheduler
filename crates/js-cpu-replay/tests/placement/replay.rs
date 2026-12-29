//! The replay: the runs of a file placed again by the placer's own engine (`SchedPlacer`, the code
//! the job server runs), through the pass the server runs over its job tables, here on the
//! in-memory fake store, on a clock the replay moves.
//!
//! Before the replay opens (`lead_ms` before the window), the runs that ended by then are written
//! to the tables as they ran (submitted, placed on their recorded host with their recorded booking,
//! started and ended with their recorded usage and series), and the placer learns them as the server
//! does when it starts (`learn_ended`). From then on, every `tick_ms`:
//!
//! 1. the runs whose recorded run is over end, with their recorded usage and series, and their
//!    allocations are freed (the next pass teaches them, as the server's does);
//! 2. the runs that arrived are submitted;
//! 3. the placed runs whose recorded start delay is over start;
//! 4. each host reports what its running runs really hold now, from their recorded series: the
//!    sum and each run's figure, as an agent's beat does;
//! 5. the placer's pass places what it will; each placed run starts after its recorded start delay
//!    and runs its recorded wall time, using its recorded series;
//! 6. the measure ([`crate::placement::measure`]) reads each host's real sums.
//!
//! Nothing reads a clock, a random source or the environment: allocation ids are minted in order,
//! and a file of runs gives the same report every time.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use js_cpu_replay::runs::{Host, Run, RunEnd, Runs};
use js_jobs::{
    Booked, Capacity, ClientName, Constraints, EndReason, IdSource, JobEnd, JobFiles, JobId,
    JobSpec, JobState, JobStore, MintError, Needs, NetworkPolicy, NewJob, Output, ResourceUsage,
};
use js_registry::Placer as _;
use js_sched::{Backfill, LoadConfig, MemoryPercent};
use js_sched_placer::curves::CurveSettings;
use js_sched_placer::engine::Settings as EngineSettings;
use js_sched_placer::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use js_sched_placer::place::SchedPlacer;
use js_sched_placer::sizes::{ColdSize, Curves};
use js_state::Clock as _;
use js_state::fake::{Fake, Flaw};
use js_types::sched::usage::NodeLoad;
use js_types::{
    HistoryKey, HostId, ImageDigestRef, Labels, ManualClock, Resources, SIZE_CLASS_LABEL,
    SIZE_FALLBACK_LABEL, Shape, Timestamp,
};

use super::measure::{Measure, Report, at_age};

/// One MiB.
pub(crate) const MIB: u64 = 1 << 20;

/// How the replay places the runs: the server's settings, the farm's, and the replay's own.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Settings {
    /// The pool's `memory_schedulable_percent`: the share of each host's memory the placer books.
    pub(crate) memory_percent: u8,
    /// What a job booked by its classes books while they have no estimate
    /// (`server.cold_cpu_millis`, `server.cold_memory_bytes`).
    pub(crate) cold: ColdSize,
    /// The CPU slack of the load settings, in thousandths (`--cpu-slack`): a host offers its
    /// cores times one plus this.
    pub(crate) cpu_slack_permille: u64,
    /// What each host holds outside its jobs, as its agent reports it.
    pub(crate) nonjob_bytes: u64,
    /// How often the replay moves on: the server's tick and the agents' beat.
    pub(crate) tick_ms: u64,
    /// How long before the window the replay places runs: the runs that ended before then teach
    /// the placer at its start.
    pub(crate) lead_ms: u64,
    /// Every how many ticks the measure judges whether a waiting run would have fitted a host.
    pub(crate) room_every: u64,
    /// How long after the window the replay goes on for the runs of the window still waiting or
    /// running; a run of the window not placed by then is counted as never placed.
    pub(crate) drain_ms: u64,
}

/// A sink that ignores whatever a pass tells it.
struct Silent;

impl PassMetrics for Silent {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
}

impl JobStarts for Silent {
    fn placed(&self, _: &JobId, _: &HostId) {}
    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// Allocation ids minted in order, so two replays mint the same ids.
#[derive(Debug, Default)]
struct InOrder(AtomicU64);

impl IdSource for InOrder {
    fn mint(&self) -> Result<[u8; 16], MintError> {
        let next = self.0.fetch_add(1, Ordering::Relaxed) + 1;
        Ok(u128::from(next).to_be_bytes())
    }
}

/// The name of host `index`.
pub(crate) fn host_id(index: usize) -> HostId {
    HostId::new(&format!("host-{}", index + 1)).unwrap()
}

/// The id of run `index`.
fn job_id(index: usize) -> JobId {
    JobId::parse(&format!("run-{index:07}")).unwrap()
}

/// The run of the job `id`.
fn run_index(id: &JobId) -> usize {
    id.as_str()["run-".len()..].parse().unwrap()
}

/// The shape a host's hello gives: its cores and whole memory, `arch` and `os`, and the memory
/// cap, swap and zswap its agent reports.
fn shape_of(host: &Host) -> Shape {
    let mut caps = BTreeMap::from([
        ("arch".to_owned(), "x86_64".to_owned()),
        ("os".to_owned(), "linux".to_owned()),
    ]);
    if let Some(cap) = host.memory_cap_bytes {
        caps.insert("memory-cap-bytes".to_owned(), cap.to_string());
    }
    if host.swap_bytes > 0 {
        caps.insert(
            js_types::SWAP_BYTES_KEY.to_owned(),
            host.swap_bytes.to_string(),
        );
        caps.insert(js_types::ZSWAP_KEY.to_owned(), "true".to_owned());
    }
    let resources = Resources::new(host.cpu_millis, host.memory_bytes, 0, None).unwrap();
    Shape::new(resources, caps)
}

/// The name of class `class`: one namespace for a run's own class, its target class and its kind,
/// as the placer keys a history key and a label of one text as one class.
fn class_name(class: u32) -> String {
    format!("class-{class}")
}

/// The job of `run`: its classes as its client named them, what it asked for and its wall limit.
fn spec_of(run: &Run) -> JobSpec {
    let mut labels = BTreeMap::new();
    let history_key = match run.target {
        Some(target) => {
            labels.insert(SIZE_CLASS_LABEL.to_owned(), class_name(target));
            Some(HistoryKey::parse(&class_name(run.class)).unwrap())
        }
        None => {
            labels.insert(SIZE_CLASS_LABEL.to_owned(), class_name(run.class));
            None
        }
    };
    if let Some(kind) = run.kind {
        labels.insert(SIZE_FALLBACK_LABEL.to_owned(), class_name(kind));
    }
    let asked = Resources::new(run.asked_milli, run.asked_mib * MIB, 0, None).unwrap();
    JobSpec {
        image: ImageDigestRef::parse(&format!("farm/action@sha256:{}", "a".repeat(64))).ok(),
        command: vec!["run".to_owned()],
        args: Vec::new(),
        env: BTreeMap::new(),
        needs: Needs::Shape(asked),
        constraints: Constraints::default(),
        wall_limit_secs: run.wall_limit_secs.max(1),
        network: NetworkPolicy::None,
        ports: Vec::new(),
        files: JobFiles::default(),
        labels: Labels::from_caller(&labels).unwrap(),
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        history_key,
        retry: None,
        callback: None,
        vm: None,
    }
}

/// How `run` ended, with its recorded usage and series, and the reason its allocation was freed.
fn end_of(run: &Run) -> (JobEnd, EndReason) {
    let usage = ResourceUsage {
        cpu_time: Duration::from_micros(run.cpu_usec),
        peak_memory_bytes: run.peak_mib * MIB,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: run.peak_swap_mib.map(|mib| mib * MIB),
        peak_open_files: None,
    };
    let output = Output {
        usage: Some(usage),
        cpu_series: run.cpu_series.clone(),
        memory_series: run.memory_series.clone(),
        ..Output::default()
    };
    match run.end {
        RunEnd::Ok => (
            JobEnd::Exited {
                exit_code: 0,
                output,
            },
            EndReason::Exited,
        ),
        RunEnd::Failed => (
            JobEnd::Exited {
                exit_code: 1,
                output,
            },
            EndReason::Exited,
        ),
        RunEnd::Memory => (
            JobEnd::Memory {
                exit_code: None,
                output,
            },
            EndReason::Memory,
        ),
        RunEnd::HostMemory => (
            JobEnd::HostMemory {
                exit_code: None,
                output,
            },
            EndReason::Memory,
        ),
        RunEnd::Cancelled => (
            JobEnd::Cancelled {
                exit_code: None,
                output,
            },
            EndReason::Cancelled,
        ),
    }
}

/// A run the replay placed: where, and when it starts and ends, in milliseconds since the origin.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Placed {
    /// The host.
    pub(crate) host: usize,
    /// When the pass placed it.
    pub(crate) placed_ms: u64,
    /// When it starts: its placement and its recorded start delay.
    pub(crate) started_ms: u64,
    /// When it ends: its start and its recorded wall time.
    pub(crate) ends_ms: u64,
}

/// The job tables, the placer and the two clocks of one replay.
struct Farm<'a> {
    runs: &'a Runs,
    settings: Settings,
    store_clock: Arc<js_state::ManualClock>,
    jobs: JobStore<Fake, InOrder>,
    clock: ManualClock,
    placer: SchedPlacer,
    hosts: Vec<HostId>,
    open: BTreeMap<HostId, OpenHost>,
}

impl<'a> Farm<'a> {
    /// The tables and a placer built as the job server builds it from the farm's flags, told of
    /// every host of `runs`.
    fn new(runs: &'a Runs, settings: Settings) -> Self {
        let store_clock = Arc::new(js_state::ManualClock::default());
        let fake = Fake::with_flaw(Arc::clone(&store_clock), Flaw::None);
        let jobs = JobStore::new(Arc::new(fake), InOrder::default()).unwrap();
        let clock = ManualClock::new(Timestamp::from_millis(runs.origin_ms));
        let engine = EngineSettings {
            backfill: Backfill::enforced(Duration::from_secs(30 * 24 * 3600))
                .with_margin(Backfill::DEFAULT_MARGIN),
            load: LoadConfig::default(),
            memory: MemoryPercent::clamped(u32::from(settings.memory_percent)),
            cold: settings.cold,
            curves: Curves::On,
        };
        let placer =
            SchedPlacer::new(engine, clock.clone()).with_curve_settings(CurveSettings::default());
        let mut farm = Self {
            runs,
            settings,
            store_clock,
            jobs,
            clock,
            placer,
            hosts: Vec::new(),
            open: BTreeMap::new(),
        };
        farm.set_ms(0);
        for (index, host) in runs.hosts.iter().enumerate() {
            let id = host_id(index);
            farm.placer.host_up(&id, &shape_of(host));
            let capacity = Capacity {
                cpu_millis: host.cpu_millis * (1000 + settings.cpu_slack_permille) / 1000,
                memory_bytes: host.memory_bytes / 100 * u64::from(settings.memory_percent),
                disk_bytes: 0,
                accelerators: 0,
                open_files: None,
            };
            let offer = OpenHost {
                load_admission: true,
                capacity: Some(capacity),
                ..OpenHost::default()
            };
            farm.open.insert(id.clone(), offer);
            farm.hosts.push(id);
        }
        farm
    }

    /// Moves both clocks to `ms` since the origin; the store's never back (a commit moves it a
    /// little, as the fake's write cost).
    fn set_ms(&self, ms: u64) {
        let at = self.runs.origin_ms + ms;
        self.clock.set(Timestamp::from_millis(at));
        let now = self.store_clock.now().as_duration().as_millis();
        let by = u128::from(at).saturating_sub(now);
        self.store_clock
            .advance(Duration::from_millis(u64::try_from(by).unwrap()));
    }

    /// Submits run `index` at the store's time now.
    fn submit(&self, index: usize) {
        let run = &self.runs.runs[index];
        let new = NewJob {
            id: Some(job_id(index)),
            spec: spec_of(run),
            priority: run.priority,
            client: Some(ClientName::parse(&format!("client-{}", run.client)).unwrap()),
        };
        self.jobs.insert_queued(new).unwrap();
    }

    /// Starts the placed run `index` at the store's time now.
    fn start(&self, index: usize) {
        let id = job_id(index);
        self.jobs
            .transition(&id, JobState::Placed, JobState::Starting)
            .unwrap();
        self.jobs
            .transition(&id, JobState::Starting, JobState::Running)
            .unwrap();
    }

    /// Ends the running run `index` as it ended, and frees its allocation.
    fn end(&self, index: usize) {
        let (end, reason) = end_of(&self.runs.runs[index]);
        self.jobs.end_and_free(&job_id(index), end, reason).unwrap();
    }

    /// Writes the runs that ended before `open_ms` as they ran, in the order of what happened to
    /// them, and teaches the placer from the tables as the server does when it starts.
    fn teach(&self, open_ms: u64) -> Vec<bool> {
        let mut taught = vec![false; self.runs.runs.len()];
        let mut events = Vec::new();
        for (index, run) in self.runs.runs.iter().enumerate() {
            let started = run.arrive_ms + run.wait_ms + run.start_ms;
            let ended = started + run.wall_ms;
            if ended >= open_ms {
                continue;
            }
            taught[index] = true;
            events.push((run.arrive_ms, 0, index));
            events.push((started, 1, index));
            events.push((ended, 2, index));
        }
        events.sort_unstable();
        for (ms, what, index) in events {
            self.set_ms(ms);
            match what {
                0 => self.submit(index),
                1 => {
                    let run = &self.runs.runs[index];
                    let booked = Booked::Shape {
                        cpu_millis: run.booked_milli,
                        memory_bytes: run.booked_mib * MIB,
                        disk_bytes: 0,
                        accelerators: 0,
                        open_files: 0,
                    };
                    let host = host_id(usize::try_from(run.host).unwrap());
                    self.jobs.place(&job_id(index), host, booked).unwrap();
                    self.start(index);
                }
                _ => self.end(index),
            }
        }
        self.placer.learn_ended(&self.jobs).unwrap();
        taught
    }

    /// A beat of host `index` at `ms`, the `seq`-th: what its running runs hold now and the CPU
    /// they used since the last, from their recorded series.
    fn beat(
        &self,
        index: usize,
        seq: u64,
        (ms, cpu_usec): (u64, u64),
        running: &[(usize, Placed)],
    ) {
        let mut held = BTreeMap::new();
        let mut sum = 0;
        for (run, placed) in running {
            let bytes = at_age(&self.runs.runs[*run], ms.saturating_sub(placed.started_ms)).0;
            sum += bytes;
            held.insert(job_id(*run).as_str().to_owned(), bytes);
        }
        let swapped =
            (sum + self.settings.nonjob_bytes).saturating_sub(self.runs.hosts[index].memory_bytes);
        let load = NodeLoad {
            seq,
            mono_usec: ms * 1000,
            cpu_usage_usec: cpu_usec,
            memory_working_set_bytes: sum + self.settings.nonjob_bytes - swapped,
            host_swap_used_bytes: swapped,
            jobs_memory_bytes: Some(sum),
            nonjob_memory_bytes: Some(self.settings.nonjob_bytes),
            ..NodeLoad::default()
        };
        let host = &self.hosts[index];
        self.placer.heard(host, Some(&load));
        self.placer.jobs_memory(host, &held);
    }

    /// One pass of the placer over the tables: the runs it placed, by index.
    fn pass(&self) -> Vec<usize> {
        let none = BTreeSet::new();
        let hosts = JobHosts {
            open: &self.open,
            hello: &none,
            tainted: &none,
            whole: None,
        };
        let placed = self
            .placer
            .place_jobs_with(&self.jobs, &hosts, (&Silent, &Silent))
            .unwrap();
        placed.iter().map(run_index).collect()
    }

    /// The host the pass placed run `index` on.
    fn host_of(&self, index: usize) -> usize {
        let allocation = self.jobs.get_allocation(&job_id(index)).unwrap().unwrap();
        self.hosts
            .iter()
            .position(|host| *host == allocation.host)
            .unwrap()
    }

    /// The memory each host offers for booking, as the server's metrics say
    /// (`js_host_memory_capacity_bytes`).
    fn memory_capacities(&self) -> Vec<u64> {
        let telemetry = self.placer.telemetry();
        self.hosts
            .iter()
            .map(|host| telemetry.hosts[host].memory_capacity_bytes)
            .collect()
    }
}

/// Replays `runs` as `settings` say: what the measure found.
pub(crate) fn replay(runs: &Runs, settings: Settings) -> Report {
    let farm = Farm::new(runs, settings);
    let (window_from, window_to) = runs.window_ms;
    let open_ms = window_from.saturating_sub(settings.lead_ms);
    let taught = farm.teach(open_ms);
    let mut measure = Measure::new(runs, settings, farm.memory_capacities());
    // The runs still to arrive, in arrival order; those that arrived before the replay opens
    // arrive as it opens.
    let mut arrivals = (0..runs.runs.len())
        .filter(|index| !taught[*index])
        .peekable();
    let mut waiting: BTreeSet<usize> = BTreeSet::new();
    let mut placed: BTreeMap<usize, Placed> = BTreeMap::new();
    let mut started: BTreeSet<usize> = BTreeSet::new();
    let mut cpu_used = vec![0u64; runs.hosts.len()];
    let stop_ms = window_to + settings.drain_ms;
    let mut ms = open_ms;
    let mut tick = 0u64;
    loop {
        farm.set_ms(ms);
        // 1. Ends.
        let ended: Vec<usize> = placed
            .iter()
            .filter(|(_, at)| at.ends_ms <= ms)
            .map(|(run, _)| *run)
            .collect();
        for run in ended {
            let at = placed.remove(&run).unwrap();
            if started.remove(&run) {
                farm.end(run);
            } else {
                // Placed and over before its start was due: it starts and ends at once.
                farm.start(run);
                farm.end(run);
            }
            measure.ended(run, at);
        }
        // 2. Arrivals.
        while let Some(run) = arrivals.next_if(|run| runs.runs[*run].arrive_ms <= ms) {
            farm.submit(run);
            waiting.insert(run);
        }
        // 3. Starts.
        for (run, at) in &placed {
            if at.started_ms <= ms && started.insert(*run) {
                farm.start(*run);
            }
        }
        // 4. Beats.
        let mut by_host: Vec<Vec<(usize, Placed)>> = vec![Vec::new(); runs.hosts.len()];
        for (run, at) in &placed {
            if started.contains(run) {
                by_host[at.host].push((*run, *at));
            }
        }
        for (host, running) in by_host.iter().enumerate() {
            let cpu_now: u64 = running
                .iter()
                .map(|(run, at)| at_age(&runs.runs[*run], ms - at.started_ms).1)
                .sum();
            cpu_used[host] += cpu_now * settings.tick_ms;
            farm.beat(host, tick + 1, (ms, cpu_used[host]), running);
        }
        // 5. The pass.
        for run in farm.pass() {
            waiting.remove(&run);
            let host = farm.host_of(run);
            let record = &runs.runs[run];
            let started_ms = ms + record.start_ms;
            let at = Placed {
                host,
                placed_ms: ms,
                started_ms,
                ends_ms: started_ms + record.wall_ms,
            };
            placed.insert(run, at);
            measure.placed(run, at);
        }
        // 6. The measure.
        measure.tick(
            ms,
            &placed,
            (&waiting, tick.is_multiple_of(settings.room_every)),
        );
        let window_done = ms >= window_to
            && !waiting
                .iter()
                .any(|run| runs.runs[*run].arrive_ms >= window_from)
            && !placed.values().any(|at| at.placed_ms >= window_from);
        if window_done || ms >= stop_ms {
            break;
        }
        ms += settings.tick_ms;
        tick += 1;
    }
    measure.report(ms, &waiting)
}
