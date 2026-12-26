//! The swap-margin contract of the jobs' slice: when the jobs touch more memory than the host has,
//! the slice holds no memory limit to end one at, their pages go to zswap and, past what zswap
//! keeps, to the swap file, and the kernel ends none of them; a unit outside the slice whose memory
//! is protected (`MemoryMin=`) keeps its pages resident. What the slice test sizes its load by,
//! reads from the kernel, and judges.

use std::collections::BTreeMap;

/// The cgroup of the jobs' slice, as the kernel names it in `/sys/fs/cgroup` and in its OOM
/// records.
pub const SLICE: &str = "/jobscheduler.slice";

/// The cgroup every lease of the package's crun unit is made under, whose
/// `memory.zswap.writeback` the agent writes.
pub const ACTIONS: &str = "/jobscheduler.slice/js-agent-crun.service/actions";

/// The whole CPUs the slice test's VM books.
pub const VM_CPUS: u64 = 2;

/// The GiB of memory the slice test's VM books.
pub const VM_MEMORY_GIB: u64 = 4;

/// The part of a VM's booked memory that is not the guest's: the VMM's allowance, in MiB (the
/// agent's `VMM_ALLOWANCE_MIB`, `crates/js-agent/src/vm/runtime.rs`).
pub const VMM_ALLOWANCE_MIB: u64 = 64;

/// The swap file the driver makes and turns on in the guest before the agent starts, in bytes:
/// the guest's stand-in for a farm host's `/swap.img`.
pub const SWAP_BYTES: u64 = 2 << 30;

/// What the guest's own system, the agent and the driver hold beside the jobs and the neighbour,
/// in bytes: an allowance, not a reading, that sizes the load so the guest's memory and swap
/// together hold it with room to spare.
pub const SYSTEM_ALLOWANCE_BYTES: u64 = 768 << 20;

/// How many jobs the test starts, all of one class (one booking, one image, one command).
pub const JOBS: usize = 4;

/// What each job books, in bytes.
pub const BOOKED_BYTES: u64 = 512 << 20;

/// What each job touches, in bytes: twice its booking.
pub const TOUCHED_BYTES: u64 = 2 * BOOKED_BYTES;

/// Of every [`PAGES_IN_A_ROUND`] pages a job touches, how many hold bytes no compressor can
/// shrink, which zswap cannot keep: those reach the swap file once they leave memory.
pub const RANDOM_PAGES: usize = 3;

/// The pages of a job's block, taken in rounds of this many: [`RANDOM_PAGES`] of each round hold
/// random bytes, the rest a pattern that compresses.
pub const PAGES_IN_A_ROUND: usize = 4;

/// The memory the stand-in neighbour outside the slice holds, in bytes.
pub const NEIGHBOUR_BYTES: u64 = 256 << 20;

/// The neighbour unit's `MemoryMin=`, and its slice's, in bytes: its block and 64 MiB for the rest
/// of the process.
pub const NEIGHBOUR_MIN_BYTES: u64 = NEIGHBOUR_BYTES + (64 << 20);

/// What the stand-in neighbour says when every page of its block still holds what it wrote.
pub const INTACT: &str = "intact";

/// The counters of a cgroup's `memory.events` (`oom`, `oom_kill`, ...) or `memory.stat` (`anon`,
/// `zswapped`, ...), by name; a line that is not a name and a number is left out.
#[must_use]
pub fn memory_events(text: &str) -> BTreeMap<String, u64> {
    text.lines()
        .filter_map(|line| {
            let (name, count) = line.split_once(' ')?;
            Some((name.to_owned(), count.trim().parse().ok()?))
        })
        .collect()
}

/// One kill of the kernel's OOM killer, from the line it logs for each (`oom-kill:...`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OomKill {
    /// Why the killer ran: `CONSTRAINT_MEMCG` at a cgroup's limit, `CONSTRAINT_NONE` when the
    /// whole host ran out.
    pub constraint: String,
    /// The cgroup whose limit was reached; empty for a kill of the whole host.
    pub oom_memcg: String,
    /// The cgroup of the process killed.
    pub task_memcg: String,
    /// The name of the process killed.
    pub task: String,
}

/// The kill a `/dev/kmsg` record logs (`<prefix>;oom-kill:constraint=...,task=...`), or `None`
/// for any other record. Fields are `key=value`, split at commas; a part with no `=` (a comma
/// inside `mems_allowed`) is skipped.
#[must_use]
pub fn oom_kill(record: &str) -> Option<OomKill> {
    let message = record
        .split_once(';')
        .map_or(record, |(_, message)| message);
    let fields: BTreeMap<&str, &str> = message
        .strip_prefix("oom-kill:")?
        .trim_end()
        .split(',')
        .filter_map(|part| part.split_once('='))
        .collect();
    let field = |key: &str| fields.get(key).copied().unwrap_or_default().to_owned();
    Some(OomKill {
        constraint: field("constraint"),
        oom_memcg: field("oom_memcg"),
        task_memcg: field("task_memcg"),
        task: field("task"),
    })
}

/// How one job ended, as the agent reported it in a heartbeat.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobEnd {
    /// The job.
    pub job_id: String,
    /// The result's `outcome`.
    pub outcome: String,
    /// The result's `exit_code`, if it had one.
    pub exit_code: Option<i64>,
    /// The result's `host_memory`: the job was killed for the host's memory.
    pub host_memory: bool,
}

/// How the stand-in neighbour outside the slice came through.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Neighbour {
    /// Its unit's `ExecMainStatus` once it ended; `None` when it had not.
    pub status: Option<i64>,
    /// What it said of its block when it was let go: [`INTACT`], or the first page that changed.
    pub verdict: String,
    /// The `oom_kill` of its cgroup's `memory.events`, read while it held its block.
    pub oom_kills: u64,
    /// Its unit's `NRestarts`.
    pub restarts: u64,
    /// The most its cgroup's `memory.swap.current` read while the jobs ran, in bytes: what of its
    /// memory left the resident set.
    pub swap_peak: u64,
}

/// Everything the slice test read in the guest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SwapMargin {
    /// The slice's `memory.max`, as the file says it (`max` for none).
    pub slice_max: String,
    /// The `memory.zswap.writeback` of [`ACTIONS`], as the file says it.
    pub writeback: String,
    /// How many times the slice's memory was read while the jobs ran.
    pub samples: u32,
    /// The most the slice's `memory.stat` `zswapped` read: the jobs' memory zswap held, in bytes.
    pub zswapped_peak: u64,
    /// The most the slice's `memory.swap.current` less its `zswapped` read: the jobs' memory on
    /// the swap file, in bytes.
    pub swap_file_peak: u64,
    /// How much the slice's `memory.events` `oom` (its limit reached) grew while the jobs ran.
    pub slice_ooms: u64,
    /// How much its `oom_kill` grew.
    pub slice_oom_kills: u64,
    /// Every OOM kill the kernel logged while the jobs ran.
    pub kills: Vec<OomKill>,
    /// How each job the test started ended.
    pub ends: Vec<JobEnd>,
    /// How many jobs the test started.
    pub started: usize,
    /// Every bounded wait of the run that ran out, or read that failed, as it was said.
    pub missed: Vec<String>,
    /// How many heartbeats the agent sent after the last job's result came.
    pub beats_after: u32,
    /// The agent's unit's `ActiveState` at the end.
    pub agent_state: String,
    /// The agent's unit's `NRestarts`.
    pub agent_restarts: u64,
    /// The neighbour.
    pub neighbour: Neighbour,
}

/// What is wrong with `seen` against the contract, one line each: the slice has a memory limit
/// (its `memory.max` is not `max`); the leases' zswap writeback is not on (`1`); the slice's
/// memory was never read, none of the jobs' memory went to zswap, or none reached the swap file
/// (each a load that proved nothing); the slice's `oom` or `oom_kill` grew, or the kernel logged
/// any OOM kill; the agent reported the end of another number of jobs than were started, or a job
/// as anything but the stop the test sent (a kill for the host's memory included), or stopped
/// beating, its unit not active or restarted; and the neighbour did not end 0 with its block
/// intact, was killed or restarted, or had any of its memory swapped out; and any wait of the run
/// ran out.
#[must_use]
pub fn swap_margin_problems(seen: &SwapMargin) -> Vec<String> {
    let mut problems = seen.missed.clone();
    if seen.slice_max.trim() != "max" {
        problems.push(format!(
            "{SLICE}: memory.max is {:?}, not \"max\": the jobs' slice has a limit, and the kernel ends a job when the jobs reach it",
            seen.slice_max.trim()
        ));
    }
    if seen.writeback.trim() != "1" {
        problems.push(format!(
            "{ACTIONS}: memory.zswap.writeback is {:?}, not \"1\": the jobs' pages zswap cannot keep stay in memory",
            seen.writeback.trim()
        ));
    }
    if seen.samples == 0 {
        problems.push(format!(
            "{SLICE}: its memory was never read while the jobs ran"
        ));
    }
    if seen.zswapped_peak == 0 || seen.swap_file_peak == 0 {
        problems.push(format!(
            "{SLICE}: zswap held at most {} bytes of the jobs' memory and the swap file {}: the jobs' memory never went to both, so the test proved nothing",
            seen.zswapped_peak, seen.swap_file_peak
        ));
    }
    if seen.slice_ooms != 0 || seen.slice_oom_kills != 0 {
        problems.push(format!(
            "{SLICE}: memory.events grew by oom {} and oom_kill {}",
            seen.slice_ooms, seen.slice_oom_kills
        ));
    }
    for kill in &seen.kills {
        problems.push(format!(
            "the kernel killed {} in {} with constraint {} at {:?}",
            kill.task, kill.task_memcg, kill.constraint, kill.oom_memcg
        ));
    }
    if seen.ends.len() != seen.started {
        problems.push(format!(
            "the agent reported the end of {} of the {} jobs started",
            seen.ends.len(),
            seen.started
        ));
    }
    for end in &seen.ends {
        if end.host_memory || end.outcome != "killed" {
            problems.push(format!(
                "job {} ended {} (exit {:?}, killed for the host's memory: {}): not the stop the test sent",
                end.job_id, end.outcome, end.exit_code, end.host_memory
            ));
        }
    }
    if seen.beats_after == 0 || seen.agent_state != "active" || seen.agent_restarts != 0 {
        problems.push(format!(
            "the agent beat {} times after the last result; its unit is {} and restarted {} times",
            seen.beats_after, seen.agent_state, seen.agent_restarts
        ));
    }
    let neighbour = &seen.neighbour;
    if neighbour.status != Some(0)
        || neighbour.verdict != INTACT
        || neighbour.oom_kills != 0
        || neighbour.restarts != 0
        || neighbour.swap_peak != 0
    {
        problems.push(format!(
            "the neighbour outside the slice ended {:?} saying {:?}, with {} OOM kills, {} restarts and up to {} bytes of its memory swapped out",
            neighbour.status,
            neighbour.verdict,
            neighbour.oom_kills,
            neighbour.restarts,
            neighbour.swap_peak
        ));
    }
    problems
}
