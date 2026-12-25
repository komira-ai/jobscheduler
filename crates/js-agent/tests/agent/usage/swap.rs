//! The gauge of the host's swap facts the session asks before each heartbeat ([`HostSwap`]):
//! what it reads, and how often. The files are fakes the test goes on writing, and the clock a
//! fake it moves.

use std::sync::Arc;

use js_agent::usage::{
    HostSwap, PROC_MEMINFO, SWAP_REREAD_MS, SwapFacts, SwapGauge, ZSWAP_ENABLED,
};

use super::collect::Shared;
use crate::jobs::fake::TestClock;
use crate::support::{FakeFiles, platform};

/// A `/proc/meminfo` with `gib` GiB of swap.
fn meminfo(gib: u64) -> String {
    format!(
        "MemTotal: 16384 kB\nSwapTotal: {} kB\nSwapFree: 0 kB\n",
        gib << 20
    )
}

/// Writes the swap size `gib` and zswap `enabled` into `files`.
fn write(files: &Shared, gib: u64, enabled: &str) {
    let written = std::mem::take(&mut *files.0.borrow_mut());
    let written = written
        .with(PROC_MEMINFO, &meminfo(gib))
        .with(ZSWAP_ENABLED, enabled);
    *files.0.borrow_mut() = written;
}

/// The facts of `gib` GiB of swap and zswap `on`.
fn facts(gib: u64, on: bool) -> SwapFacts {
    SwapFacts {
        swap_bytes: Some(gib << 30),
        zswap: Some(on),
    }
}

/// Asserts the gauge reads the swap size and zswap from the host's files, answers from that
/// reading until [`SWAP_REREAD_MS`] has passed on the agent's clock (the files changed meanwhile),
/// and from then on reads them again: 8 GiB with zswap off, the same a millisecond before the
/// interval though the files say 64 GiB and on, then 64 GiB and on at the interval. Catches a
/// gauge that never reads again (the server would never learn of a swap set up after the start)
/// and one that reads the files at every heartbeat.
#[test]
fn the_gauge_reads_the_files_again_once_a_minute() {
    let files = Shared::default();
    write(&files, 8, "N\n");
    let clock = Arc::new(TestClock::default());
    let linux = platform("linux", "x86_64");
    let gauge = HostSwap::new(&linux, &files, clock.clone());
    assert_eq!(gauge.facts(), facts(8, false));
    write(&files, 64, "Y\n");
    clock.advance(SWAP_REREAD_MS - 1);
    assert_eq!(gauge.facts(), facts(8, false), "within the interval");
    clock.advance(1);
    assert_eq!(gauge.facts(), facts(64, true), "at the interval");
}

/// Asserts a fact the files do not give is none (no `SwapTotal`, no zswap parameter), and that a
/// Mac reads neither even when the files are there. Catches a missing figure read as 0 or as
/// off, and a Mac that reads Linux files.
#[test]
fn an_unreadable_fact_and_a_macs_are_none() {
    let files = FakeFiles::default().with(PROC_MEMINFO, "MemTotal: 16384 kB\n");
    let clock = Arc::new(TestClock::default());
    let linux = platform("linux", "x86_64");
    let gauge = HostSwap::new(&linux, &files, clock.clone());
    assert_eq!(gauge.facts(), SwapFacts::default());
    let files = files
        .with(PROC_MEMINFO, &meminfo(8))
        .with(ZSWAP_ENABLED, "Y\n");
    let mac = platform("macos", "arm64");
    let gauge = HostSwap::new(&mac, &files, clock);
    assert_eq!(gauge.facts(), SwapFacts::default());
}
