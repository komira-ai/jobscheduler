//! One reading of the host's CPU busy time, of the machine's actions cgroup and of each
//! lease's cgroup ([`Sampler`]), and what the collector samples a node with ([`NodeSampler`]:
//! that cgroup tree on Linux, the host's own counters on a Mac,
//! [`HostSampler`](super::HostSampler)).

use crate::facts::FileReader;

pub use js_agent_usage::{LeaseSample, Sample};

use std::path::Path;

use super::cgroup::{
    cpu_limited, layout_of, parse_active_file, parse_inactive_file, parse_oom_events,
    parse_single_u64, parse_usage_usec, working_set,
};
use super::clock::UsageClock;
use super::host::{
    HostCpu, PROC_MEMINFO, PROC_SELF_STATUS, host_cpu, parse_meminfo_nonfile_bytes,
    parse_meminfo_swap_used_bytes, parse_status_rss_bytes,
};
use super::nonfile::{group_nonfile, outside};

/// A lease whose cgroup is to be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseCgroup {
    /// The lease's id as the server knows it.
    pub lease_id: String,
    /// The lease's cgroup directory.
    pub dir: String,
    /// When the lease started, on the [`UsageClock`] that samples are taken with.
    pub started_usec: u64,
}

/// Why a [`Sample`] could not be taken. The text is fixed: no path, no file content.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum SampleError {
    /// The actions cgroup's `cpu.stat` is unreadable or has no `usage_usec`.
    #[error("the node cpu.stat cannot be read")]
    NodeCpuStat,
    /// The host's `/proc/stat` is unreadable or has no `cpu` line of eight numbers.
    #[error("the host /proc/stat cannot be read")]
    HostCpuStat,
    /// The actions cgroup's `memory.current` is unreadable or not a number.
    #[error("the node memory.current cannot be read")]
    NodeMemoryCurrent,
    /// The actions cgroup's `memory.stat` is unreadable or lacks a file cache key.
    #[error("the node memory.stat cannot be read")]
    NodeMemoryStat,
    /// The actions cgroup's `cpu.max` is unreadable or neither `max` nor a number. Whether
    /// the cgroup is limited is not guessed.
    #[error("the node cpu.max cannot be read")]
    NodeCpuMax,
    /// The CPU load of a host with no control groups (a Mac) cannot be read.
    #[error("the host CPU load cannot be read")]
    HostCpuLoad,
    /// The memory statistics of a host with no control groups (a Mac) cannot be read.
    #[error("the host memory statistics cannot be read")]
    HostMemory,
}

/// What the collector samples the node with ([`super::Collector`]): the cgroup tree under the
/// actions group on Linux ([`Sampler`]), the host's own counters on a host with no control
/// groups ([`HostSampler`](super::HostSampler)).
pub trait NodeSampler {
    /// One reading of the node and of each of `leases`, with exactly one read of `clock`,
    /// right after the CPU counters. A node that cannot be read is an error, so that no zero
    /// is invented; a lease that cannot be read is left out and counted.
    ///
    /// # Errors
    ///
    /// The [`SampleError`] that says what could not be read.
    fn sample(
        &mut self,
        clock: &dyn UsageClock,
        leases: &[LeaseCgroup],
    ) -> Result<Sample, SampleError>;

    /// The whole host's CPU counters, for the per-second series; `None` when they cannot be
    /// read (no zero is invented).
    fn host_counters(&mut self) -> Option<HostCpu>;

    /// Whether a reading is of the whole host and so holds every lease's use, though it reads
    /// none on its own (a host with no control groups). By default not: a lease is covered
    /// only when its own group was read.
    fn covers_every_lease(&self) -> bool {
        false
    }
}

impl<F: FileReader> NodeSampler for Sampler<F> {
    fn sample(
        &mut self,
        clock: &dyn UsageClock,
        leases: &[LeaseCgroup],
    ) -> Result<Sample, SampleError> {
        Sampler::sample(self, clock, leases)
    }

    fn host_counters(&mut self) -> Option<HostCpu> {
        Sampler::host_counters(self)
    }
}

/// Reads the cgroup tree under the actions directory through a [`FileReader`].
pub struct Sampler<F: FileReader> {
    files: F,
    actions_dir: String,
}

impl<F: FileReader> Sampler<F> {
    /// A sampler of the cgroup at `actions_dir`, the parent of every lease's cgroup.
    pub fn new(files: F, actions_dir: impl Into<String>) -> Self {
        Self {
            files,
            actions_dir: actions_dir.into(),
        }
    }

    /// Reads the node and then each of `leases`, with exactly one read of `clock`, taken
    /// right after the CPU counters (the actions cgroup's, then the host's busy time and CPU
    /// pressure).
    ///
    /// A node file that cannot be read is an error, so that no zero is invented. The host's
    /// `/proc/meminfo`, `/proc/pressure/cpu` and the actions group's `memory.events.local` are
    /// the exceptions: when one cannot be read the sample carries no host memory and no swap in
    /// use, no CPU pressure, or no OOM count, and the rest still counts. `/proc/meminfo` is read
    /// once, so the host's memory and its swap in use are of one reading. The agent's own
    /// resident memory is the `VmRSS` of `/proc/self/status`, read once; when that file cannot
    /// be read or lacks the line the sample carries none. The jobs' memory and what the host holds
    /// outside the jobs ([`outside`]) are taken from one read of the actions group's
    /// `memory.stat`, so the two figures split one reading. A
    /// lease that cannot be read is left out and counted in `unreadable_leases`.
    pub fn sample(
        &self,
        clock: &dyn UsageClock,
        leases: &[LeaseCgroup],
    ) -> Result<Sample, SampleError> {
        let dir = self.actions_dir.as_str();
        let cpu = self
            .value(dir, "cpu.stat", parse_usage_usec)
            .ok_or(SampleError::NodeCpuStat)?;
        let host = host_cpu(&self.files).ok_or(SampleError::HostCpuStat)?;
        let mono_usec = clock.now_usec();
        let current = self
            .value(dir, "memory.current", parse_single_u64)
            .ok_or(SampleError::NodeMemoryCurrent)?;
        let inactive = self
            .value(dir, "memory.stat", parse_inactive_file)
            .ok_or(SampleError::NodeMemoryStat)?;
        let active = self
            .value(dir, "memory.stat", parse_active_file)
            .ok_or(SampleError::NodeMemoryStat)?;
        let limited = self
            .files
            .read(&format!("{dir}/cpu.max"))
            .ok()
            .and_then(|text| cpu_limited(&text))
            .ok_or(SampleError::NodeCpuMax)?;
        let meminfo = self.files.read(PROC_MEMINFO).ok();
        let host_nonfile = meminfo.as_deref().and_then(parse_meminfo_nonfile_bytes);
        let stat = self.files.read(&format!("{dir}/memory.stat")).ok();
        let jobs_memory = stat
            .as_deref()
            .and_then(|stat| self.jobs_memory(current, stat));
        let nonjob_memory = host_nonfile
            .zip(stat.as_deref())
            .and_then(|(host, stat)| outside(host, current, stat));
        let read: Vec<Option<LeaseSample>> = leases.iter().map(|l| self.lease(l)).collect();
        let unreadable = read.iter().filter(|lease| lease.is_none()).count();
        let status = self.files.read(PROC_SELF_STATUS).ok();
        Ok(Sample {
            mono_usec,
            cpu_usage_usec: cpu,
            host_cpu_usec: host.busy_usec,
            host_cpu_pressure_some_usec: host.pressure_some_usec,
            actions_oom_events: self.value(dir, "memory.events.local", parse_oom_events),
            working_set_bytes: working_set(current, inactive),
            host_nonfile_bytes: host_nonfile,
            host_swap_used_bytes: meminfo.as_deref().and_then(parse_meminfo_swap_used_bytes),
            jobs_memory_bytes: jobs_memory,
            nonjob_memory_bytes: nonjob_memory,
            agent_rss_bytes: status.as_deref().and_then(parse_status_rss_bytes),
            active_file_bytes: active,
            cpu_limited: limited,
            leases: read.into_iter().flatten().collect(),
            unreadable_leases: u32::try_from(unreadable).unwrap_or(u32::MAX),
        })
    }

    /// The whole host's CPU counters, for the per-second series ([`host_cpu`]): the busy time
    /// of every CPU and the `some` total of the host's CPU pressure. `None` when `/proc/stat`
    /// cannot be read (no zero is invented); the pressure alone is `None` when
    /// `/proc/pressure/cpu` cannot be read.
    pub fn host_counters(&self) -> Option<HostCpu> {
        host_cpu(&self.files)
    }

    /// What the actions group holds as a job's memory series counts it ([`group_nonfile`]):
    /// `current` is its `memory.current` and `stat` the text of its `memory.stat`; its
    /// `memory.swap.current` is read here. `None` when `stat` lacks `file` or `shmem`; a
    /// `memory.swap.current` that cannot be read leaves the swap out, as it does for a job.
    fn jobs_memory(&self, current: u64, stat: &str) -> Option<u64> {
        let swap = self.value(&self.actions_dir, "memory.swap.current", parse_single_u64);
        group_nonfile(current, stat, swap)
    }

    /// The number `parse` finds in the file `name` of `dir`.
    fn value(&self, dir: &str, name: &str, parse: fn(&str) -> Option<u64>) -> Option<u64> {
        parse(&self.files.read(&format!("{dir}/{name}")).ok()?)
    }

    fn lease(&self, lease: &LeaseCgroup) -> Option<LeaseSample> {
        let dir = lease.dir.as_str();
        // A directory that is not below the actions group is not a lease's: its numbers
        // would be another tree's, or the node's, reported as the lease's.
        layout_of(Path::new(dir), Path::new(&self.actions_dir))?;
        let cpu = self.value(dir, "cpu.stat", parse_usage_usec)?;
        let current = self.value(dir, "memory.current", parse_single_u64)?;
        let inactive = self.value(dir, "memory.stat", parse_inactive_file)?;
        Some(LeaseSample {
            lease_id: lease.lease_id.clone(),
            started_usec: lease.started_usec,
            cpu_usage_usec: cpu,
            working_set_bytes: working_set(current, inactive),
        })
    }
}
