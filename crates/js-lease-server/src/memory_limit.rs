//! The memory limit of the server's own process, read once at its start: what the budget of the
//! placer's class profiles is a share of (`js_sched_placer::sizes::ProfileBudget`). The profiles
//! live in the server's memory (and a copy of them in the job store's rows of the learned sizes,
//! which hold what the memory holds), so the limit they guard is the memory the server may use.
//!
//! The limit is the lowest of two, each read under a root directory (`/` for the server, a test's
//! own directory for a test):
//!
//! - the `memory.max` of the server's cgroup and of each cgroup above it, where it is a number
//!   (`max` sets none): cgroup v2, the cgroup named by the `0::` line of `proc/self/cgroup`, under
//!   `sys/fs/cgroup`. A server in a container with a memory limit has its container's;
//! - the host's memory: the `MemTotal` line of `proc/meminfo`, in KiB.
//!
//! A file that cannot be read or parsed gives no limit. With neither (a host with no procfs, as
//! macOS) the server has none to share, and the profiles are not bounded: the start says so in a
//! warning. Only the limit is read: nothing here writes a limit or books memory, and no job's
//! booking reads it.

use std::fmt;
use std::path::Path;

use js_sched_placer::sizes::ProfileBudget;
use tracing::{info, warn};

/// The root the server reads its memory limit under.
pub(crate) const SYSTEM_ROOT: &str = "/";

/// Where a memory limit was read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Source {
    /// The `memory.max` of the server's cgroup or of one above it.
    Cgroup,
    /// The host's memory, `MemTotal` of `proc/meminfo`.
    Host,
}

impl fmt::Display for Source {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Cgroup => "cgroup",
            Self::Host => "meminfo",
        })
    }
}

/// The memory limit of the server's process, and where it was read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct MemoryLimit {
    /// The most bytes the process may hold.
    pub(crate) bytes: u64,
    /// Where it was read.
    pub(crate) source: Source,
}

/// The memory limit of the process whose system is at `root` (the module docs): the lowest of its
/// cgroups' `memory.max` and the host's memory, the cgroup's when they are equal; `None` when
/// neither can be read.
pub(crate) fn read(root: &Path) -> Option<MemoryLimit> {
    let cgroup = cgroup_limit(root).map(|bytes| MemoryLimit {
        bytes,
        source: Source::Cgroup,
    });
    let host = host_memory(root).map(|bytes| MemoryLimit {
        bytes,
        source: Source::Host,
    });
    cgroup
        .into_iter()
        .chain(host)
        .min_by_key(|limit| limit.bytes)
}

/// The budget of the class profiles of a server whose system is at `root` and which keeps its
/// history `retention_days` days (`--history-retention-days`): a share of its memory limit
/// ([`ProfileBudget::of_memory_limit`]), logged at the start with the limit, where it was read and
/// the keep window; with no limit, no budget, and a warning.
pub(crate) fn profile_budget(root: &Path, retention_days: u64) -> ProfileBudget {
    let Some(limit) = read(root) else {
        warn!(
            root = %root.display(),
            "no memory limit of the server could be read: the class profiles are not bounded"
        );
        return ProfileBudget::default();
    };
    let budget = ProfileBudget::of_memory_limit(limit.bytes, retention_days);
    info!(
        limit_bytes = limit.bytes,
        source = %limit.source,
        budget_bytes = budget.bytes().unwrap_or_default(),
        keep_days = retention_days,
        "the class profiles hold at most this share of the server's memory limit"
    );
    budget
}

/// The lowest numeric `memory.max` of the cgroup `proc/self/cgroup` names (its `0::` line) and of
/// every cgroup above it, under `root`; `None` when the file names none or no cgroup has a number.
fn cgroup_limit(root: &Path) -> Option<u64> {
    let text = std::fs::read_to_string(root.join("proc/self/cgroup")).ok()?;
    let own = text.lines().find_map(|line| line.strip_prefix("0::"))?;
    let mounted = root.join("sys/fs/cgroup");
    Path::new(own.trim())
        .ancestors()
        .filter_map(|cgroup| {
            let relative = cgroup.strip_prefix("/").unwrap_or(cgroup);
            let text = std::fs::read_to_string(mounted.join(relative).join("memory.max")).ok()?;
            text.trim().parse::<u64>().ok()
        })
        .min()
}

/// The host's memory under `root`, in bytes: the `MemTotal` line of `proc/meminfo`, in KiB.
fn host_memory(root: &Path) -> Option<u64> {
    let text = std::fs::read_to_string(root.join("proc/meminfo")).ok()?;
    let total = text
        .lines()
        .find_map(|line| line.strip_prefix("MemTotal:"))?;
    let kib = total
        .trim()
        .strip_suffix("kB")?
        .trim()
        .parse::<u64>()
        .ok()?;
    kib.checked_mul(1024)
}

#[cfg(test)]
#[path = "memory_limit_tests.rs"]
mod tests;
