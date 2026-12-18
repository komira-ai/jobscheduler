//! What a lease's group holds ([`nonfile_of`]), which the crun runtime samples at each poll into
//! the run's [`MemoryRecorder`](crate::series::memory::MemoryRecorder): what the job's result
//! reports as [`JobResult::memory_series`](js_agent_wire::JobResult::memory_series).
//!
//! It is the group's non-file memory, `memory.current - (file - shmem) - slab_reclaimable`
//! (anonymous memory, the kernel memory the kernel cannot free, and shared memory and tmpfs
//! pages, which the kernel cannot drop, and none of the page cache of the files the job read or
//! of the slab the kernel can free, which it takes back before it kills anything), plus the
//! group's pages in swap (`memory.swap.current`): `memory.current` does not count a page the
//! kernel moved to swap, which the job still holds and needs back.
//!
//! A page in zswap holds a swap slot, so `memory.swap.current` counts it at its whole size, and
//! its compressed copy is charged to the group's memory (`zswap` of `memory.stat`): the
//! compressed copies come off the memory side when the swap side is read, so each such page
//! counts once. A page in the swap cache is in memory and keeps its slot, so both files count
//! it; the kernel counts the swap cache among the group's file pages (`file` of `memory.stat`,
//! which `swapcached` is part of), so the non-file memory has it off already and it counts
//! once, through swap. A group without `memory.swap.current` (a kernel that does not account a
//! group's swap) counts its non-file memory alone, its compressed copies included.

use std::path::Path;

use crate::usage::nonfile::group_nonfile;
use crate::usage::parse_single_u64;

/// What the group at `dir` holds, as read now: its non-file memory plus its pages in swap
/// ([`group_nonfile`]), or its non-file memory alone when `memory.swap.current` cannot be
/// read. `None` when `memory.current` or `memory.stat` cannot be read or lacks the figure.
pub(super) fn nonfile_of(dir: &Path) -> Option<u64> {
    let current = parse_single_u64(&std::fs::read_to_string(dir.join("memory.current")).ok()?)?;
    let stat = std::fs::read_to_string(dir.join("memory.stat")).ok()?;
    let swap = std::fs::read_to_string(dir.join("memory.swap.current"))
        .ok()
        .and_then(|text| parse_single_u64(&text));
    group_nonfile(current, &stat, swap)
}

#[cfg(test)]
#[path = "memory_series_tests.rs"]
mod tests;
