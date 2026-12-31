//! The crate's own input types: what the server tells the estimator about a finished run.

use crate::GIB;

/// How a run ended, as far as sizing cares.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Exit 0.
    Success,
    /// Killed at its own cgroup memory limit.
    OwnLimitKill,
    /// Killed because the node was short of memory, not at a limit of its own: its peak (and
    /// swap peak) up to the kill is a lower bound of what it needs, a held sample.
    NodePressureKill,
    /// Any other failure (an early compile error peaks low).
    Failed,
    /// The worker or lease was lost.
    Lost,
    /// Cancelled by the client.
    Cancelled,
}

/// One finished attempt of an action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Run {
    /// How it ended.
    pub outcome: Outcome,
    /// Wall time in microseconds.
    pub wall_us: u64,
    /// The whole-tree peak memory of the run on the key's basis, if it was measured
    /// (for a kill: the memory in use when it died).
    pub peak_memory_bytes: Option<u64>,
    /// The memory it was booked at.
    pub booked_memory_bytes: u64,
    /// For an own-limit kill: the booking the caller's ladder retries with.
    pub raised_memory_bytes: Option<u64>,
    /// How many times the run reached its booking, as the caller judges it (a host that holds
    /// a job at its booking can count `memory.events` `max`; the job service counts one for a
    /// run whose group's peak came within 5% of its booking without passing it); 0 when none
    /// or not measured. A success that reached it needed at least its booking, and its key
    /// books a step above the booking.
    pub limit_hits: u64,
    /// Swap the run peaked at, in bytes; 0 when none or not measured. A success that swapped,
    /// and a node-pressure kill, is a held sample of its peak plus this: the most it can have
    /// held at once.
    pub swap_peak_bytes: u64,
    /// CPU time used (user plus system) in microseconds.
    pub cpu_usage_us: u64,
    /// The most CPU the run used over a short window of it (the job server's agent measures
    /// five seconds), in millicores, if measured. The run's CPU sample stays its mean
    /// (`cpu_usage_us` over `wall_us`); the peak is kept beside it, and a key whose recent
    /// peaks are far above the median of its means books them (a heavy tail,
    /// [`crate::Summary`]'s CPU rule in the crate docs). `None` and `Some(0)` are no peak; the
    /// job server's placer teaches `None` (`docs/design/sizing.md`, 7.11).
    pub cpu_peak_millis: Option<u32>,
    /// The CPU contention the run met, in tenths of a percent, if known: the node's CPU
    /// pressure (`avg10`) when the run started, or the run's own wait for a CPU per unit of
    /// wall time (the job server passes the `some` total of the job group's `cpu.pressure`
    /// over the run's wall time).
    pub node_cpu_pressure_permille: Option<u16>,
    /// The run's CPU was held at a ceiling, so its mean CPU is a lower bound of what it
    /// would have used. Such a sample is kept only when it exceeds the key's current
    /// estimate, whatever the pressure.
    pub cpu_held: bool,
}

/// What the caller books by default and the bound it must stay under.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Bounds {
    /// What an action with no estimate books (today: 4 GiB).
    pub default_memory: u64,
    /// The memory of the largest live node that matches the request. A booking at or
    /// above it would own the whole host, so the crate's own sizes never reach it: key
    /// floors stay strictly below it and an estimate that would reach it is
    /// [`crate::Fallback::OverCap`]. A client hint is the client's statement: the crate
    /// does not clamp it, and a hint at or above this bound makes the estimate
    /// `OverCap` too, so the caller's existing over-capacity path decides.
    pub host_memory: u64,
    /// The most CPU any node offers, in millicores.
    pub node_cpu_millis: u32,
}

impl Default for Bounds {
    fn default() -> Self {
        Self {
            default_memory: 4 * GIB,
            host_memory: 64 * GIB,
            node_cpu_millis: 64_000,
        }
    }
}

impl Bounds {
    /// The largest key floor: the biggest 256 MiB step strictly below the host.
    pub(crate) fn floor_ceiling(&self) -> u64 {
        crate::summary::floor_ceiling(self.host_memory)
    }
}

/// What the client asked for. The estimate never gives less.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Hint {
    /// Memory the client asked for, in bytes.
    pub memory_bytes: Option<u64>,
    /// CPU the client asked for, in millicores.
    pub cpu_millis: Option<u32>,
}

/// Why a run did not become a memory sample.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Discard {
    /// A failed (not memory-killed), lost or cancelled run. A lost or cancelled run with a
    /// measured peak gives its key a lower bound instead ([`crate::Summary::memory_lower_bound`]).
    NotASample,
    /// No measurement, or a wall time under one second (a node-pressure kill counts whatever
    /// its wall time, and only needs a peak above 0).
    Untrusted,
    /// A success whose peak reaches the host's memory.
    OverCap,
}

/// What [`crate::Summaries::observe`] did with a run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Observed {
    /// Whether the run entered the memory samples.
    pub memory: Result<(), Discard>,
    /// What became of the run's CPU measurement.
    pub cpu: CpuSample,
}

/// What [`crate::Summaries::observe`] did with a run's CPU measurement.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CpuSample {
    /// Kept: the node's CPU pressure was known and below the threshold.
    Kept,
    /// Kept although the pressure was high or unknown or the run was held at a CPU
    /// ceiling, because it exceeded the key's current estimate (a cold key's estimate
    /// is its cold cost).
    Raised,
    /// Dropped: the pressure was high or unknown, or the run was held, and the sample
    /// did not exceed the estimate.
    Dropped,
    /// Not a CPU measurement: not a success, a wall time under one second, or no CPU
    /// time read.
    Skipped,
}

impl CpuSample {
    /// Whether the sample entered the key's CPU samples.
    pub fn entered(self) -> bool {
        matches!(self, Self::Kept | Self::Raised)
    }
}
