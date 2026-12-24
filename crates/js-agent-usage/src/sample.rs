//! One reading of a node and of its leases, as plain values.

/// One lease's reading.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseSample {
    /// The lease's id.
    pub lease_id: String,
    /// When the lease started, on the sample's clock.
    pub started_usec: u64,
    /// The lease cgroup's `usage_usec`: a counter that only grows.
    pub cpu_usage_usec: u64,
    /// The lease's `memory.current` less its `inactive_file`.
    pub working_set_bytes: u64,
}

/// One reading of the node and of its leases.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Sample {
    /// The clock reading taken right after the CPU counters.
    pub mono_usec: u64,
    /// The actions cgroup's `usage_usec`. It is the cgroup's own counter, never a sum of
    /// the leases', because a removed descendant's usage stays in its parent's counter. A
    /// host with no control groups (a Mac) gives its whole busy time, as `host_cpu_usec`.
    pub cpu_usage_usec: u64,
    /// The whole host's CPU busy time since boot, in microseconds, from `/proc/stat` (on a
    /// Mac its CPU load ticks): every process of the host counts, the jobs and everything
    /// else. A counter that only grows.
    pub host_cpu_usec: u64,
    /// How long some task of the host waited for a CPU since boot, in microseconds: the `some`
    /// total of `/proc/pressure/cpu`, a counter that only grows. `None` when that file cannot be
    /// read (a kernel without pressure accounting) and on a Mac, which has none; the rest of
    /// the sample stands.
    pub host_cpu_pressure_some_usec: Option<u64>,
    /// How many times the kernel's OOM killer ran for the actions cgroup's own limit since the
    /// group was made: the `oom` count of its `memory.events.local`, which does not count a kill
    /// at a lease's own limit. A counter that only grows. `None` when that file cannot be read
    /// or has no `oom` line, and on a Mac, which has no control groups; the rest of the sample
    /// stands.
    pub actions_oom_events: Option<u64>,
    /// The actions cgroup's `memory.current` less its `inactive_file`; on a host with no
    /// control groups (a Mac) its whole non-file memory, as `host_nonfile_bytes`.
    pub working_set_bytes: u64,
    /// The whole host's non-file memory, in bytes: `MemTotal - MemFree - (Buffers + Cached -
    /// Shmem) - SReclaimable` of `/proc/meminfo` (on a Mac its anonymous pages less the purgeable ones, its
    /// wired pages and the compressor's). `None` when that file cannot be read or lacks a line; the
    /// rest of the sample stands.
    pub host_nonfile_bytes: Option<u64>,
    /// The whole host's swap in use, in bytes: `SwapTotal - SwapFree` of `/proc/meminfo`, read
    /// with `host_nonfile_bytes` from the same text. `None` when that file cannot be read or
    /// lacks a swap line, and on a Mac, whose agent does not read it; the rest of the sample
    /// stands.
    pub host_swap_used_bytes: Option<u64>,
    /// What the jobs hold, in bytes: the actions cgroup (the parent of every lease's group)
    /// measured as a job's memory series is: its non-file memory (`memory.current - (file -
    /// shmem) - slab_reclaimable`) less its `zswap` plus its `memory.swap.current`, so a page in
    /// zswap counts once at its whole size; the non-file memory alone when `memory.swap.current`
    /// cannot be read. `None` when `memory.current` or `memory.stat` cannot be read or lacks
    /// `file` or `shmem`, and on a Mac, whose agent has no control groups; the rest of the sample
    /// stands.
    pub jobs_memory_bytes: Option<u64>,
    /// What the host holds outside the jobs, in bytes: `host_nonfile_bytes` less the actions
    /// cgroup's non-file memory (`memory.current - (file - shmem) - slab_reclaimable`, which
    /// holds the compressed copies of its pages in zswap, as the host's figure holds zswap's
    /// pool) and less its `swapcached` (its pages in the swap cache, which the host's figure
    /// holds and the group counts among its file pages), never below 0. A job's page in swap is
    /// in neither figure, so nothing of it is taken off. `None` when `host_nonfile_bytes` is
    /// `None` or the group's non-file memory cannot be read (as for `jobs_memory_bytes`), and on
    /// a Mac, whose agent has no control groups; the rest of the sample stands.
    pub nonjob_memory_bytes: Option<u64>,
    /// The agent process's own resident memory, in bytes: `VmRSS` of `/proc/self/status`. `None`
    /// when that file cannot be read or lacks the line, and on a Mac, whose agent does not read
    /// it; the rest of the sample stands.
    pub agent_rss_bytes: Option<u64>,
    /// The actions cgroup's `active_file`.
    pub active_file_bytes: u64,
    /// Whether the actions cgroup has a CPU limit, from its `cpu.max`. A reader that cannot
    /// tell fails the whole sample instead of guessing.
    pub cpu_limited: bool,
    /// The leases that could be read.
    pub leases: Vec<LeaseSample>,
    /// How many leases were left out because a file could not be read or parsed.
    pub unreadable_leases: u32,
}
