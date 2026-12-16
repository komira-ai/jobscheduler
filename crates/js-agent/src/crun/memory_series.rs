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
//! its compressed copy is charged to the group's memory (`zswap` of `memory.stat`); a page in
//! the swap cache is in memory and keeps its slot, so both files count it (`swapcached`). Each
//! counts once: the compressed copies and the swap cache come off the memory side when the swap
//! side is read. A group without `memory.swap.current` (a kernel that does not account a
//! group's swap) counts its non-file memory alone, its compressed copies included.

use std::path::Path;

use crate::usage::{parse_single_u64, parse_stat_key};

/// What the group at `dir` holds, as read now: its non-file memory ([`nonfile`]) plus its
/// pages in swap ([`with_swap`]), or its non-file memory alone when `memory.swap.current`
/// cannot be read. `None` when `memory.current` or `memory.stat` cannot be read or lacks the
/// figure.
pub(super) fn nonfile_of(dir: &Path) -> Option<u64> {
    let current = parse_single_u64(&std::fs::read_to_string(dir.join("memory.current")).ok()?)?;
    let stat = std::fs::read_to_string(dir.join("memory.stat")).ok()?;
    let held = nonfile(current, &stat)?;
    let swap = std::fs::read_to_string(dir.join("memory.swap.current"))
        .ok()
        .and_then(|text| parse_single_u64(&text));
    Some(swap.map_or(held, |swap| with_swap(held, swap, &stat)))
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

/// The non-file memory `held` plus `swap`, the group's `memory.swap.current`, less what both
/// count: the compressed copies of its pages in zswap (`zswap` of the `memory.stat` text
/// `stat`), whose pages `swap` counts at their whole size, and its swap cache (`swapcached`),
/// pages in memory that keep their swap slot. A key the text lacks, or that is not a number,
/// counts 0 (a kernel without zswap, or from before the key). The subtraction stops at 0.
fn with_swap(held: u64, swap: u64, stat: &str) -> u64 {
    let zswap = parse_stat_key(stat, "zswap").unwrap_or(0);
    let cached = parse_stat_key(stat, "swapcached").unwrap_or(0);
    held.saturating_sub(zswap)
        .saturating_sub(cached)
        .saturating_add(swap)
}

#[cfg(test)]
#[path = "memory_series_tests.rs"]
mod tests;
