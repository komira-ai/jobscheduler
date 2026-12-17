//! The whole host's CPU ([`host_cpu`]): the busy time of every CPU from `/proc/stat` and the
//! `some` total of `/proc/pressure/cpu`, read through a [`FileReader`]. One reader, so that every
//! number the heartbeat gives for the host counts the same CPU time. And the whole host's
//! non-file memory ([`host_nonfile`]) and swap in use ([`parse_meminfo_swap_used_bytes`]), from
//! `/proc/meminfo`. And the agent's own resident memory ([`parse_status_rss_bytes`]), from
//! `/proc/self/status`.

use crate::Platform;
use crate::facts::{CommandRunner, FileReader, SYSCTL};

use super::cgroup::parse_pressure_some_total;

/// The kernel's CPU accounting, with the time every CPU of the host was busy.
pub const PROC_STAT: &str = "/proc/stat";
/// The host's CPU pressure: how long some task of the host waited for a CPU.
pub const PROC_CPU_PRESSURE: &str = "/proc/pressure/cpu";
/// The kernel's memory accounting of the host.
pub const PROC_MEMINFO: &str = "/proc/meminfo";
/// The kernel's switch for zswap: `Y` when the compressed swap cache is on, `N` when off.
pub const ZSWAP_ENABLED: &str = "/sys/module/zswap/parameters/enabled";
/// The kernel's account of the agent process itself.
pub const PROC_SELF_STATUS: &str = "/proc/self/status";
/// Microseconds in one tick of `/proc/stat`. The kernel reports it in `USER_HZ`, which is 100 a
/// second in its user interface on every architecture Linux builds for.
const USEC_PER_TICK: u64 = 10_000;

/// The whole host's CPU counters, at one reading.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostCpu {
    /// The time every CPU of the host was busy, in microseconds, summed over the CPUs.
    pub busy_usec: u64,
    /// How long some task of the host waited for a CPU, in microseconds, in all (the `some`
    /// total of `/proc/pressure/cpu`). `None` when that file cannot be read (a kernel without
    /// pressure accounting).
    pub pressure_some_usec: Option<u64>,
}

/// The host's CPU counters from `files`, or `None` when `/proc/stat` cannot be read or has no
/// `cpu` line (no zero is invented).
pub fn host_cpu(files: &dyn FileReader) -> Option<HostCpu> {
    let busy_usec = parse_proc_stat_busy_usec(&files.read(PROC_STAT).ok()?)?;
    let pressure = files.read(PROC_CPU_PRESSURE).ok();
    Some(HostCpu {
        busy_usec,
        pressure_some_usec: pressure.as_deref().and_then(parse_pressure_some_total),
    })
}

/// The busy time of every CPU from the text of `/proc/stat`, in microseconds: the `user`,
/// `nice`, `system`, `irq`, `softirq` and `steal` ticks of its first line, `cpu`, the sum over
/// the CPUs. `idle` and `iowait` are not busy; `guest` and `guest_nice` are already in `user`
/// and `nice`. `None` for text whose first line is not `cpu` followed by at least those eight
/// numbers.
pub fn parse_proc_stat_busy_usec(text: &str) -> Option<u64> {
    let mut fields = text.lines().next()?.split_whitespace();
    if fields.next()? != "cpu" {
        return None;
    }
    let ticks: Vec<u64> = fields.map_while(|field| field.parse().ok()).collect();
    let [user, nice, system, _idle, _iowait, irq, softirq, steal, ..] = ticks[..] else {
        return None;
    };
    let busy = [user, nice, system, irq, softirq, steal]
        .into_iter()
        .fold(0_u64, u64::saturating_add);
    Some(busy.saturating_mul(USEC_PER_TICK))
}

/// The whole host's non-file memory from `files`, in bytes ([`parse_meminfo_nonfile_bytes`]),
/// or `None` when `/proc/meminfo` cannot be read or lacks a line it needs (no zero is invented).
pub fn host_nonfile(files: &dyn FileReader) -> Option<u64> {
    parse_meminfo_nonfile_bytes(&files.read(PROC_MEMINFO).ok()?)
}

/// The whole host's non-file memory from the text of `/proc/meminfo`, in bytes: `MemTotal`
/// less `MemFree`, less the page cache that is not shared memory (`Buffers + Cached - Shmem`)
/// and less the reclaimable slab (`SReclaimable`), all in kibibytes, never below 0. What is
/// left is every process's anonymous memory, the kernel's memory it cannot free and the host's
/// shared memory and tmpfs pages, which the kernel cannot drop; the page cache of files read
/// and the slab it can free (cached dentries and inodes, many of them charged to the groups of
/// jobs that have ended), which it takes back before it kills anything, are not in it. `None`
/// when a line other than `SReclaimable` is missing or not a number; a text without a
/// readable `SReclaimable` counts the slab as held.
pub fn parse_meminfo_nonfile_bytes(text: &str) -> Option<u64> {
    let kib = |key: &str| meminfo_kib(text, key);
    let cache = kib("Buffers:")?
        .saturating_add(kib("Cached:")?)
        .saturating_sub(kib("Shmem:")?);
    let held = kib("MemTotal:")?
        .saturating_sub(kib("MemFree:")?)
        .saturating_sub(cache)
        .saturating_sub(kib("SReclaimable:").unwrap_or(0));
    Some(held.saturating_mul(1024))
}

/// The whole host's swap in use from the text of `/proc/meminfo`, in bytes: `SwapTotal` less
/// `SwapFree`, in kibibytes, never below 0; 0 on a host with no swap. `None` when either line is
/// missing or not a number.
pub fn parse_meminfo_swap_used_bytes(text: &str) -> Option<u64> {
    let total = meminfo_kib(text, "SwapTotal:")?;
    let free = meminfo_kib(text, "SwapFree:")?;
    Some(total.saturating_sub(free).saturating_mul(1024))
}

/// The host's swap size, in bytes, 0 for a host with none: `SwapTotal` of `/proc/meminfo`, the
/// host's and not lowered by a container's limit. `None` when the file cannot be read or has no
/// such line, and on a Mac, whose swap grows and shrinks as it runs and whose size is not read.
/// Never an error: a host without the figure still joins.
pub fn host_swap_bytes(platform: &Platform, files: &dyn FileReader) -> Option<u64> {
    match platform.is_macos() {
        true => None,
        false => files
            .read(PROC_MEMINFO)
            .ok()
            .as_deref()
            .and_then(parse_meminfo_swap_total_bytes),
    }
}

/// Whether zswap is on: `/sys/module/zswap/parameters/enabled` reading `Y` or `y` is `Some(true)`,
/// `N` or `n` is `Some(false)` (the text trimmed). `None` when the file cannot be read (a kernel
/// without zswap has none), when it holds anything else, and on a Mac, which has no zswap. Never
/// an error: a host without the figure still joins.
pub fn host_zswap(platform: &Platform, files: &dyn FileReader) -> Option<bool> {
    match platform.is_macos() {
        true => None,
        false => files
            .read(ZSWAP_ENABLED)
            .ok()
            .and_then(|text| match text.trim() {
                "Y" | "y" => Some(true),
                "N" | "n" => Some(false),
                _ => None,
            }),
    }
}

/// Whether a Mac's memory compressor and its swap are active, from the text `sysctl -n` prints
/// for `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active`: exactly
/// two lines (the text trimmed), each `0` or `1`. Both `1` is `Some(true)`; both read with either
/// `0` is `Some(false)`; `None` for anything else, such as fewer or more lines or another number.
pub fn parse_compressor_config(text: &str) -> Option<bool> {
    let mut lines = text.trim().lines().map(str::trim);
    let (compressor, swap) = (lines.next()?, lines.next()?);
    if lines.next().is_some() {
        return None;
    }
    match (compressor, swap) {
        ("1", "1") => Some(true),
        ("0" | "1", "0" | "1") => Some(false),
        _ => None,
    }
}

/// Whether a Mac's memory compressor and its swap are active: `sysctl -n` of
/// `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active`, read by
/// [`parse_compressor_config`]. `None` on Linux, which runs nothing, when the command fails (an
/// unknown oid), and when its output is not two readings. Never an error: a host without the
/// figure still joins.
pub fn host_compressor(platform: &Platform, runner: &dyn CommandRunner) -> Option<bool> {
    match platform.is_macos() {
        false => None,
        true => runner
            .run(
                SYSCTL,
                &[
                    "-n",
                    "vm.compressor.config.compressor_active",
                    "vm.compressor.config.swap_active",
                ],
            )
            .ok()
            .and_then(|text| parse_compressor_config(&text)),
    }
}

/// The host's swap size from the text of `/proc/meminfo`, in bytes: its `SwapTotal`, in
/// kibibytes; 0 on a host with no swap. `None` when the line is missing or not a number.
pub fn parse_meminfo_swap_total_bytes(text: &str) -> Option<u64> {
    meminfo_kib(text, "SwapTotal:").map(|kib| kib.saturating_mul(1024))
}

/// The agent process's own resident memory from the text of `/proc/self/status`, in bytes: its
/// `VmRSS` line, in kibibytes, saturating on overflow. `None` when the line is missing or not a
/// number.
pub fn parse_status_rss_bytes(text: &str) -> Option<u64> {
    meminfo_kib(text, "VmRSS:").map(|kib| kib.saturating_mul(1024))
}

/// The number of kibibytes on the line of `/proc/meminfo`'s (or `/proc/self/status`'s) text that
/// starts with `key` (the key with its colon, so `Cached:` is not `SwapCached:`), or `None` when
/// there is no such line or its value is not a number.
fn meminfo_kib(text: &str, key: &str) -> Option<u64> {
    text.lines()
        .find_map(|line| line.strip_prefix(key))
        .and_then(|rest| {
            rest.trim()
                .trim_end_matches("kB")
                .trim()
                .parse::<u64>()
                .ok()
        })
}
