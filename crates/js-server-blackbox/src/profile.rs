//! The replay profile: the hosts the stand-in agents play, the job classes the test teaches the
//! server, what each run of each class measures (its CPU second by second and the memory it holds),
//! and the bounds the server's bookings are held to, each worked out from those runs and from the
//! sizing rules the design pages state, never from the server's code.
//!
//! A job's id names its class, its phase and its number (`compile-burst-00007`), so a stand-in
//! agent that is told to start a job knows, from the id alone, what that run measures.

/// A gibibyte.
pub const GIB: u64 = 1 << 30;

/// A mebibyte: the unit of a memory series' points.
pub const MIB: u64 = 1 << 20;

/// The hosts the stand-in agents play, in the farm's pool.
pub const HOSTS: [&str; 3] = ["placer-node-1", "placer-node-2", "placer-node-3"];

/// Each host's cores, in thousandths: a farm build node's 88.
pub const HOST_CPU_MILLIS: u64 = 88_000;

/// Each host's memory: a farm build node's 256 GiB.
pub const HOST_MEMORY_BYTES: u64 = 256 * GIB;

/// The share of a host's memory the server books, in percent: the pool's
/// `memory_schedulable_percent`, which the farm's pool file leaves at its default (100 since
/// komira-ai/jobscheduler#1530; a server before it books 90, within every bound of this one).
pub const SCHEDULABLE_PERCENT: u64 = 100;

/// The CPU slack, in thousandths: the server's `--cpu-slack`, which the farm's command line leaves
/// at its default of 1.1.
pub const CPU_SLACK_PERMILLE: u64 = 1_100;

/// The points of a CPU series per core: each point is the mean CPU of its second in sixteenths of
/// a core (the agent wire's `CpuSeries`).
pub const POINTS_PER_CORE: u64 = 16;

/// The window of a run's CPU peak, in seconds: the agent's five-second peak.
pub const PEAK_WINDOW_SECS: usize = 5;

/// How many runs of the heavy-tail class the test teaches before its burst.
pub const COMPILE_TEACH: u32 = 16;

/// How many runs of the bimodal class the test teaches, in three chunks of [`LINK_CHUNK`].
pub const LINK_TEACH: u32 = 96;

/// The size of a chunk of the bimodal class's teaching: the server judges a heavy mode that came
/// back by the 32-run chunks it appeared in.
pub const LINK_CHUNK: u32 = 32;

/// How many runs of the young class the test teaches: nine short and one long.
pub const YOUNG_TEACH: u32 = 10;

/// How many runs of the small class the test teaches.
pub const SMALL_TEACH: u32 = 4;

/// The heavy-tail class's mean CPU in its peak seconds, over the peaks its runs take (20 to 38
/// cores): what its curve books there, and the one job's peak the CPU bound allows past the
/// capacity for the server's two-second slots.
pub const COMPILE_PEAK_MEAN_MILLIS: u64 = 29_000;

/// The seconds of a heavy-tail run that peak: five, from the twentieth.
const COMPILE_PEAK: std::ops::Range<usize> = 20..25;

/// A heavy-tail run's length in seconds.
const COMPILE_SECS: usize = 48;

/// A heavy-tail run's CPU outside its peak, in sixteenths of a core (0.625 cores).
const COMPILE_BASE_POINTS: u16 = 10;

/// A heavy-tail run's memory, in MiB.
const COMPILE_MIB: u32 = 2048;

/// The young class's long run: 40 seconds holding 46.5 GiB, the jobs of the incident.
const YOUNG_LONG_SECS: usize = 40;

/// The young class's long run's memory, in MiB (46.5 GiB).
const YOUNG_LONG_MIB: u32 = 47_616;

/// The run of the young class's teaching that is long: the last.
const YOUNG_LONG_INDEX: u32 = 9;

/// A job class: the `history_key` its jobs are submitted with.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Class {
    /// Heavy-tail CPU: a mean of about 3.6 cores with five-second peaks of 20 to 38 cores, the
    /// Mojo compiles of the farm.
    Compile,
    /// Bimodal memory: 85 percent of its runs hold about 8 GiB, 15 percent about 30 GiB, the
    /// heavy ones in chunks.
    Link,
    /// A young class: nine short runs of 1 GiB and one long one of 46.5 GiB.
    Young,
    /// Small jobs beside the bursts: half a core and 1 GiB for two seconds.
    Small,
    /// The jobs admitted while the server restarts, the same as [`Class::Small`].
    Steady,
    /// The jobs that end after the kept classes' runs, so those runs are older than the newest a
    /// server reads at its start: a quarter core and 1 GiB, ended at once.
    Filler,
    /// One of the classes whose curves a restart must keep: `n` cores and `n` GiB, every run
    /// the same.
    Kept(u8),
}

impl Class {
    /// The class's name: its jobs' `history_key`.
    #[must_use]
    pub fn name(self) -> String {
        match self {
            Class::Compile => "compile".to_owned(),
            Class::Link => "link".to_owned(),
            Class::Young => "young".to_owned(),
            Class::Small => "small".to_owned(),
            Class::Steady => "steady".to_owned(),
            Class::Filler => "filler".to_owned(),
            Class::Kept(n) => format!("kept{n}"),
        }
    }

    /// The class named `name`, if it is one of the test's (`kept1` to `kept9` for [`Class::Kept`]).
    #[must_use]
    pub fn parse(name: &str) -> Option<Class> {
        let fixed = [
            Class::Compile,
            Class::Link,
            Class::Young,
            Class::Small,
            Class::Steady,
            Class::Filler,
        ];
        if let Some(class) = fixed.into_iter().find(|class| class.name() == name) {
            return Some(class);
        }
        let digit = name.strip_prefix("kept")?;
        match digit.as_bytes() {
            [d @ b'1'..=b'9'] => Some(Class::Kept(d - b'0')),
            _ => None,
        }
    }
}

/// What a job is for in the test.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Phase {
    /// A run that teaches its class before a burst: not judged.
    Teach,
    /// A job of a burst: every placement of one is judged.
    Burst,
    /// A job whose booking is read before and after a restart.
    Probe,
    /// A job that is there for the load: admissions and filler.
    Run,
}

impl Phase {
    fn word(self) -> &'static str {
        match self {
            Phase::Teach => "teach",
            Phase::Burst => "burst",
            Phase::Probe => "probe",
            Phase::Run => "run",
        }
    }

    fn parse(word: &str) -> Option<Phase> {
        [Phase::Teach, Phase::Burst, Phase::Probe, Phase::Run]
            .into_iter()
            .find(|phase| phase.word() == word)
    }
}

/// A job of the test, as its id names it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct JobName {
    /// Its class.
    pub class: Class,
    /// What it is for.
    pub phase: Phase,
    /// Its number within its class and phase.
    pub index: u32,
}

impl JobName {
    /// The job `index` of `class` in `phase`.
    #[must_use]
    pub fn new(class: Class, phase: Phase, index: u32) -> Self {
        Self {
            class,
            phase,
            index,
        }
    }

    /// The job's id: `<class>-<phase>-<index, five digits>`.
    #[must_use]
    pub fn id(&self) -> String {
        format!(
            "{}-{}-{:05}",
            self.class.name(),
            self.phase.word(),
            self.index
        )
    }

    /// The job the id `id` names, if it is one of the test's.
    #[must_use]
    pub fn parse(id: &str) -> Option<JobName> {
        let mut parts = id.split('-');
        let class = Class::parse(parts.next()?)?;
        let phase = Phase::parse(parts.next()?)?;
        let digits = parts.next()?;
        if parts.next().is_some()
            || digits.len() != 5
            || !digits.bytes().all(|b| b.is_ascii_digit())
        {
            return None;
        }
        let index = digits.parse().ok()?;
        Some(JobName::new(class, phase, index))
    }

    /// Whether this run of the bimodal class is one of its heavy ones: seven runs of the first
    /// chunk of its teaching and eight of the second (15 of 96, none in the last chunk), and the
    /// first five of its burst (5 of 30). Only [`Class::Link`] has heavy runs.
    #[must_use]
    pub fn heavy(&self) -> bool {
        let at = self.index;
        match (self.class, self.phase) {
            (Class::Link, Phase::Teach) => (3..=9).contains(&at) || (36..=43).contains(&at),
            (Class::Link, Phase::Burst) => at < 5,
            _ => false,
        }
    }

    /// What this run measures.
    #[must_use]
    pub fn script(&self) -> Script {
        let constant = |secs: usize, cores16: u16, mib: u32| Script {
            wall_ms: secs as u64 * 1000,
            cpu_points: vec![cores16; secs],
            memory_mib: mib,
        };
        match self.class {
            Class::Compile => {
                let peak = compile_peak_points(self.index);
                let cpu_points = (0..COMPILE_SECS)
                    .map(|s| match COMPILE_PEAK.contains(&s) {
                        true => peak,
                        false => COMPILE_BASE_POINTS,
                    })
                    .collect();
                Script {
                    wall_ms: COMPILE_SECS as u64 * 1000,
                    cpu_points,
                    memory_mib: COMPILE_MIB,
                }
            }
            Class::Link => {
                let secs = match self.phase {
                    Phase::Burst => 10,
                    _ => 4,
                };
                constant(secs, 16, link_mib(self.heavy(), self.index))
            }
            Class::Young => match self.phase != Phase::Teach || self.index == YOUNG_LONG_INDEX {
                true => constant(YOUNG_LONG_SECS, 16, YOUNG_LONG_MIB),
                false => constant(2, 16, 1024),
            },
            Class::Small | Class::Steady => constant(2, 8, 1024),
            Class::Filler => Script {
                wall_ms: 0,
                cpu_points: vec![4],
                memory_mib: 1024,
            },
            Class::Kept(n) => constant(2, u16::from(n) * 16, u32::from(n) * 1024),
        }
    }

    /// The CPU the class's curve expects of this job `second` seconds after its start, in
    /// thousandths of a core: the class's mean in that second (its runs are alike, but for the
    /// heavy-tail class's peaks, whose mean is [`COMPILE_PEAK_MEAN_MILLIS`]), and none once
    /// the run has ended.
    #[must_use]
    pub fn expected_cpu_millis(&self, second: u64) -> u64 {
        let script = self.script();
        let Some(at) = usize::try_from(second)
            .ok()
            .filter(|at| *at < script.cpu_points.len())
        else {
            return 0;
        };
        match (self.class, COMPILE_PEAK.contains(&at)) {
            (Class::Compile, true) => COMPILE_PEAK_MEAN_MILLIS,
            _ => u64::from(script.cpu_points[at]) * 1000 / POINTS_PER_CORE,
        }
    }
}

/// The CPU of the heavy-tail run `index` in its peak seconds, in sixteenths: 20 to 38 cores,
/// going round all nineteen values in nineteen runs.
fn compile_peak_points(index: u32) -> u16 {
    let cores = 20 + (index * 7) % 19;
    u16::try_from(cores * 16).unwrap_or(u16::MAX)
}

/// The memory a run of the bimodal class holds, in MiB: 28 to 31 GiB for a heavy run, and
/// 7.75 to 8.25 GiB for a light one.
fn link_mib(heavy: bool, index: u32) -> u32 {
    match heavy {
        true => (28 + index % 4) * 1024,
        false => 8192 - 256 + (index % 5) * 128,
    }
}

/// What one run measures: how long it runs, its CPU second by second, and the memory it holds
/// from its start to its end.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Script {
    /// How long the stand-in agent runs it, in milliseconds.
    pub wall_ms: u64,
    /// Its CPU, one point a second, in sixteenths of a core.
    pub cpu_points: Vec<u16>,
    /// The memory it holds, in MiB.
    pub memory_mib: u32,
}

impl Script {
    /// The CPU time it used, in microseconds: the sum of its series.
    #[must_use]
    pub fn cpu_usage_usec(&self) -> u64 {
        let points: u64 = self.cpu_points.iter().map(|p| u64::from(*p)).sum();
        points * 1_000_000 / POINTS_PER_CORE
    }

    /// The most memory it held, in bytes.
    #[must_use]
    pub fn peak_memory_bytes(&self) -> u64 {
        u64::from(self.memory_mib) * MIB
    }

    /// Its memory series: the memory it holds, once a second.
    #[must_use]
    pub fn memory_points(&self) -> Vec<u32> {
        vec![self.memory_mib; self.cpu_points.len()]
    }

    /// The span its series covers, in microseconds.
    #[must_use]
    pub fn run_usec(&self) -> u64 {
        self.cpu_points.len() as u64 * 1_000_000
    }

    /// The window of its CPU peak, in seconds: five, or the whole run when it is shorter.
    #[must_use]
    pub fn peak_window_secs(&self) -> usize {
        PEAK_WINDOW_SECS.min(self.cpu_points.len()).max(1)
    }

    /// Its CPU peak, in thousandths of a core: the largest mean of any window of
    /// [`Script::peak_window_secs`] seconds.
    #[must_use]
    pub fn cpu_peak_millicores(&self) -> u64 {
        let window = self.peak_window_secs();
        let most = self
            .cpu_points
            .windows(window)
            .map(|span| span.iter().map(|p| u64::from(*p)).sum::<u64>())
            .max()
            .unwrap_or(0);
        most * 1000 / POINTS_PER_CORE / window as u64
    }

    /// Its mean CPU over its series, in thousandths of a core, rounded up.
    #[must_use]
    pub fn mean_cpu_millis(&self) -> u64 {
        let points: u64 = self.cpu_points.iter().map(|p| u64::from(*p)).sum();
        let seconds = (self.cpu_points.len() as u64).max(1);
        (points * 1000).div_ceil(POINTS_PER_CORE * seconds)
    }
}

/// `value` rounded up to a multiple of `step`.
#[must_use]
pub fn round_up(value: u64, step: u64) -> u64 {
    value.div_ceil(step) * step
}

/// The memory a host's jobs may be booked: [`SCHEDULABLE_PERCENT`] of its memory, rounded down.
#[must_use]
pub fn schedulable_bytes() -> u64 {
    HOST_MEMORY_BYTES * SCHEDULABLE_PERCENT / 100
}

/// The most the server's CPU sum of a host may reach in the test: its cores times the slack, in
/// thousandths of a core. The server holds the sum to the cores; the test's bound stays looser
/// because a reading's lag can carry the sum briefly over the cores until the correction lands.
#[must_use]
pub fn cpu_capacity_millis() -> u64 {
    HOST_CPU_MILLIS * CPU_SLACK_PERMILLE / 1000
}

/// The most CPU a job of the heavy-tail class may be booked: the largest mean any of its runs
/// has, rounded up to a quarter core (`docs/design/sizing.md`, section 7.11: a class books the
/// median of its runs' means, rounded up to a quarter core, whatever their peaks). A booking of
/// its peaks (their 90th percentile, about 36 cores) is far above it.
#[must_use]
pub fn compile_cpu_ceiling() -> u64 {
    let most = (0..19)
        .map(|i| {
            JobName::new(Class::Compile, Phase::Teach, i)
                .script()
                .mean_cpu_millis()
        })
        .max()
        .unwrap_or(0);
    round_up(most, 250)
}

/// The least memory a job of the bimodal class may be booked: the largest peak of its heavy
/// runs (31 GiB). Less books a heavy run below what it holds.
#[must_use]
pub fn link_memory_floor() -> u64 {
    (0..LINK_TEACH)
        .map(|i| {
            JobName::new(Class::Link, Phase::Teach, i)
                .script()
                .peak_memory_bytes()
        })
        .max()
        .unwrap_or(0)
}

/// The most memory a job of the bimodal class may be booked: its largest peak with the sizing
/// margin (a fifth and 128 MiB, `docs/design/sizing.md`), rounded up to 256 MiB. More books
/// every job past anything the class ever held.
#[must_use]
pub fn link_memory_ceiling() -> u64 {
    let peak = link_memory_floor();
    round_up(peak + peak.div_ceil(5) + 128 * MIB, 256 * MIB)
}

/// The most young jobs of one class one host may hold: as many of the class's long runs as fit
/// the host's bookable memory. A young job is charged its class's runs that reach its age, so a
/// burst of them is charged the long run each.
#[must_use]
pub fn young_per_host() -> u64 {
    let long = JobName::new(Class::Young, Phase::Burst, 0)
        .script()
        .peak_memory_bytes();
    schedulable_bytes() / long
}
