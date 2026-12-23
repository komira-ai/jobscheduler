//! A control group's memory as a job's memory series counts it, shared by the crun runtime
//! (one lease's group, [`crate::crun`]) and the node sampler (the actions group, the parent of
//! every lease's group), so both are measured the same way.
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
//!
//! [`outside`] is the other side: what the host holds that the group does not, the host's
//! non-file memory less the group's resident non-file memory and its swap cache.

use super::cgroup::parse_stat_key;

/// What a group holds, from its `memory.current` (`current`), the text of its `memory.stat`
/// (`stat`) and its `memory.swap.current` (`swap`, `None` when it cannot be read): its non-file
/// memory ([`nonfile`]) plus its pages in swap ([`with_swap`]), or its non-file memory alone
/// when `swap` is `None`. `None` when `stat` lacks `file` or `shmem`.
pub(crate) fn group_nonfile(current: u64, stat: &str, swap: Option<u64>) -> Option<u64> {
    let held = nonfile(current, stat)?;
    Some(swap.map_or(held, |swap| with_swap(held, swap, stat)))
}

/// `current` less `file - shmem` and less `slab_reclaimable` of the `memory.stat` text
/// `stat`, never below 0. `None` when the text lacks `file` or `shmem`; a text without a
/// readable `slab_reclaimable` counts the slab as held.
pub(crate) fn nonfile(current: u64, stat: &str) -> Option<u64> {
    let file = parse_stat_key(stat, "file")?;
    let shmem = parse_stat_key(stat, "shmem")?;
    let slab = parse_stat_key(stat, "slab_reclaimable").unwrap_or(0);
    let held = current.saturating_sub(file.saturating_sub(shmem));
    Some(held.saturating_sub(slab))
}

/// The non-file memory `held` plus `swap`, the group's `memory.swap.current`, less what both
/// count: the compressed copies of its pages in zswap (`zswap` of the `memory.stat` text
/// `stat`), whose pages `swap` counts at their whole size. A `zswap` the text lacks, or that is
/// not a number, counts 0 (a kernel without zswap, or from before the key). The subtraction
/// stops at 0. The swap cache needs nothing taken off: `held` has it off already, with the
/// group's file pages.
pub(crate) fn with_swap(held: u64, swap: u64, stat: &str) -> u64 {
    let zswap = parse_stat_key(stat, "zswap").unwrap_or(0);
    held.saturating_sub(zswap).saturating_add(swap)
}

/// What the host holds outside the jobs: `host_nonfile`, the host's non-file memory
/// (`/proc/meminfo`), less the group's resident non-file memory ([`nonfile`] of `current` and
/// the `memory.stat` text `stat`) and less its `swapcached`, never below 0. The group's
/// compressed zswap copies are in `current`, so they come off once, as the group's; the host's
/// `Cached` leaves out the swap cache while the group counts it among its file pages, so it
/// comes off the host figure once more; a page of the group in swap is in neither figure, so
/// nothing of it is taken off. A `swapcached` the text lacks counts 0. `None` when `stat` lacks
/// `file` or `shmem`.
pub(crate) fn outside(host_nonfile: u64, current: u64, stat: &str) -> Option<u64> {
    let resident = nonfile(current, stat)?;
    let cached = parse_stat_key(stat, "swapcached").unwrap_or(0);
    Some(host_nonfile.saturating_sub(resident.saturating_add(cached)))
}
