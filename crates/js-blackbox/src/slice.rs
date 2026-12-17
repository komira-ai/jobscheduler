//! The slice containment contract: when the jobs of one class touch more memory than the
//! jobscheduler slice may hold, the kernel's OOM killer runs inside the slice, at its limit, and
//! nothing outside it is starved, reclaimed or killed. What the slice-containment test sizes its
//! load by, reads from the kernel, and judges.

use std::collections::BTreeMap;

/// The cgroup of the jobs' slice, as the kernel names it in `/sys/fs/cgroup` and in its OOM
/// records.
pub const SLICE: &str = "/jobscheduler.slice";

/// The whole CPUs the slice-containment test's VM books.
pub const VM_CPUS: u64 = 2;

/// The GiB of memory the slice-containment test's VM books.
pub const VM_MEMORY_GIB: u64 = 12;

/// The part of a VM's booked memory that is not the guest's: the VMM's allowance, in MiB (the
/// agent's `VMM_ALLOWANCE_MIB`, `crates/js-agent/src/vm/runtime.rs`).
pub const VMM_ALLOWANCE_MIB: u64 = 64;

/// How many jobs the test starts, all of one class (one booking, one image, one command).
pub const JOBS: usize = 5;

/// What each job books, in bytes.
pub const BOOKED_BYTES: u64 = 1 << 30;

/// What each job touches, in bytes: three times its booking.
pub const TOUCHED_BYTES: u64 = 3 * BOOKED_BYTES;

/// The memory the stand-in neighbour outside the slice holds, in bytes.
pub const NEIGHBOUR_BYTES: u64 = 256 << 20;

/// What the stand-in neighbour says when every page of its block still holds what it wrote.
pub const INTACT: &str = "intact";

/// The counters of a cgroup's `memory.events` (`oom`, `oom_kill`, ...), by name; a line that is
/// not a name and a number is left out.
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

/// The lease a kill was in: the cgroup of the killed process without its container's own
/// cgroup (`.../actions/<lease>/ctr` is the lease `.../actions/<lease>`).
#[must_use]
pub fn lease_of(task_memcg: &str) -> &str {
    task_memcg.strip_suffix("/ctr").unwrap_or(task_memcg)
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
}

/// Everything the slice-containment test read in the guest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Containment {
    /// `MemTotal` of the guest, in bytes.
    pub mem_total_bytes: u64,
    /// The slice's `memory.max`, as the file says it (`max` for none).
    pub slice_max: String,
    /// How many times `memory.current` of the slice was read while the jobs ran.
    pub samples: u32,
    /// The most any of those reads saw, in bytes.
    pub sampled_peak: u64,
    /// The slice's `memory.peak` at the end, in bytes.
    pub peak: u64,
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

/// What is wrong with `seen` against the contract, one line each: the slice has a limit below
/// the guest's memory; no read of the slice's memory, nor its peak, went over it; the jobs reached
/// it (its `oom` and `oom_kill` grew) and every OOM kill the kernel logged was at that limit, of
/// a process in the slice; the agent reported a kill for the host's memory for each lease the
/// kernel killed in, every other job as the stop the test sent, no job as killed at a limit of
/// its own, and kept beating, its unit active and never restarted; and the neighbour ended 0 with
/// its block intact, never killed or restarted; and no wait of the run ran out.
#[must_use]
pub fn containment_problems(seen: &Containment) -> Vec<String> {
    let mut problems = seen.missed.clone();
    match seen.slice_max.trim().parse::<u64>() {
        Ok(max) if max < seen.mem_total_bytes => {
            if seen.samples == 0 {
                problems.push(format!(
                    "{SLICE}: memory.current was never read while the jobs ran"
                ));
            }
            if seen.sampled_peak > max {
                problems.push(format!(
                    "{SLICE}: memory.current read {} bytes, over its memory.max of {max}",
                    seen.sampled_peak
                ));
            }
            if seen.peak > max {
                problems.push(format!(
                    "{SLICE}: memory.peak is {} bytes, over its memory.max of {max}",
                    seen.peak
                ));
            }
        }
        _ => problems.push(format!(
            "{SLICE}: memory.max is {:?}, no limit below the guest's {} bytes: its jobs take the memory of every unit outside it",
            seen.slice_max.trim(),
            seen.mem_total_bytes
        )),
    }
    if seen.slice_ooms == 0 || seen.slice_oom_kills == 0 {
        problems.push(format!(
            "{SLICE}: memory.events grew by oom {} and oom_kill {}: the jobs never reached its limit, so the test proved nothing",
            seen.slice_ooms, seen.slice_oom_kills
        ));
    }
    let slice_child = format!("{SLICE}/");
    for kill in &seen.kills {
        let at_limit = kill.constraint == "CONSTRAINT_MEMCG" && kill.oom_memcg == SLICE;
        if !at_limit || !kill.task_memcg.starts_with(&slice_child) {
            problems.push(format!(
                "the kernel killed {} in {} with constraint {} at {:?}: not a kill at the slice's limit of a process in the slice",
                kill.task, kill.task_memcg, kill.constraint, kill.oom_memcg
            ));
        }
    }
    let leases: std::collections::BTreeSet<&str> = seen
        .kills
        .iter()
        .map(|kill| lease_of(&kill.task_memcg))
        .collect();
    let reported = seen.ends.iter().filter(|end| end.host_memory).count();
    if leases.is_empty() || reported != leases.len() {
        problems.push(format!(
            "the agent reported {reported} jobs killed for the host's memory; the kernel killed in {} leases: {leases:?}",
            leases.len()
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
        if !end.host_memory && end.outcome != "killed" {
            problems.push(format!(
                "job {} ended {} (exit {:?}): neither a kill for the host's memory nor the stop the test sent",
                end.job_id, end.outcome, end.exit_code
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
    {
        problems.push(format!(
            "the neighbour outside the slice ended {:?} saying {:?}, with {} OOM kills and {} restarts",
            neighbour.status, neighbour.verdict, neighbour.oom_kills, neighbour.restarts
        ));
    }
    problems
}
