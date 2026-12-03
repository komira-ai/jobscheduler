//! The non-file memory of a lease's group ([`nonfile_of`]), which the crun runtime samples at
//! each poll into the run's [`MemoryRecorder`](crate::series::memory::MemoryRecorder): what the
//! job's result reports as
//! [`JobResult::memory_series`](js_agent_wire::JobResult::memory_series).
//!
//! Non-file memory is `memory.current - (file - shmem) - slab_reclaimable` of the lease's
//! group: anonymous memory, the kernel memory the kernel cannot free, and shared memory and
//! tmpfs pages, which the kernel cannot drop, and none of the page cache of the files the job
//! read or of the slab the kernel can free (cached dentries and inodes), which it takes back
//! before it kills anything.

use std::path::Path;

use crate::usage::{parse_single_u64, parse_stat_key};

/// The non-file memory of the group at `dir`, as read now: `memory.current` less the file
/// pages of its `memory.stat` that are not shared memory (`file - shmem`) and less its
/// reclaimable slab (`slab_reclaimable`), never below 0. `None` when either file cannot be
/// read or lacks the figure.
pub(super) fn nonfile_of(dir: &Path) -> Option<u64> {
    let current = parse_single_u64(&std::fs::read_to_string(dir.join("memory.current")).ok()?)?;
    nonfile(
        current,
        &std::fs::read_to_string(dir.join("memory.stat")).ok()?,
    )
}

/// `current` less `file - shmem` and less `slab_reclaimable` of the `memory.stat` text
/// `stat`, never below 0. `None` when the text lacks `file` or `shmem`; a text without a
/// readable `slab_reclaimable` counts the slab as held.
fn nonfile(current: u64, stat: &str) -> Option<u64> {
    let file = parse_stat_key(stat, "file")?;
    let shmem = parse_stat_key(stat, "shmem")?;
    let slab = parse_stat_key(stat, "slab_reclaimable").unwrap_or(0);
    let held = current.saturating_sub(file.saturating_sub(shmem));
    Some(held.saturating_sub(slab))
}

#[cfg(test)]
#[path = "memory_series_tests.rs"]
mod tests;
