//! The host memory reading's contract: the `/proc/meminfo` files the memory-reading test binds
//! over the guest's own, the reading the contract says the agent reports for each, and the judge
//! of the readings its heartbeats carried.
//!
//! The agent reports the host's memory that the kernel cannot take back, `host_nonfile_bytes` of
//! its heartbeat's `load`: `MemTotal - MemFree - (Buffers + Cached - Shmem) - SReclaimable`, never
//! below 0. The page cache and the slab the kernel frees before it kills anything are not in it,
//! so a host full of reclaimable slab is not read as full.

/// KiB in one GiB: the fixtures are written in whole GiB, and `/proc/meminfo` counts KiB.
pub const GIB_KIB: u64 = 1 << 20;

/// The reclaimable slab of the first fixture, in KiB: the 18 GiB a farm host held when its jobs
/// were refused for want of memory.
pub const SLAB_KIB: u64 = 18 * GIB_KIB;

/// How many heartbeats must carry each fixture's reading before the next is bound.
pub const READINGS_EACH: usize = 3;

/// The lines of one `/proc/meminfo` that the reading reads, in KiB.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Meminfo {
    /// `MemTotal`.
    pub mem_total_kib: u64,
    /// `MemFree`.
    pub mem_free_kib: u64,
    /// `Buffers`.
    pub buffers_kib: u64,
    /// `Cached`: the page cache, shared memory included.
    pub cached_kib: u64,
    /// `Shmem`: shared memory and tmpfs, which are in `Cached` and which the kernel cannot drop.
    pub shmem_kib: u64,
    /// `SReclaimable`: the slab the kernel frees under pressure.
    pub s_reclaimable_kib: u64,
}

/// One file the test binds over `/proc/meminfo`, and its name in what the driver says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fixture {
    /// What the fixture is for.
    pub name: &'static str,
    /// Its lines.
    pub meminfo: Meminfo,
}

/// The files bound over `/proc/meminfo` in turn: the first before the agent starts, each next one
/// while it runs. A 256 GiB host with little free memory and much page cache:
///
/// - `slab`: 18 GiB of reclaimable slab ([`SLAB_KIB`]); the agent reports 118 GiB.
/// - `no slab`: the same host with none, its twin; the agent reports 136 GiB, exactly the slab
///   more.
/// - `slab over the rest`: more reclaimable slab than the memory left once the free memory and
///   the page cache are taken out; the agent reports 0. An agent that does not take the slab out
///   reports 26 GiB.
pub const FIXTURES: [Fixture; 3] = [
    Fixture {
        name: "slab",
        meminfo: Meminfo {
            mem_total_kib: 256 * GIB_KIB,
            mem_free_kib: 2 * GIB_KIB,
            buffers_kib: GIB_KIB,
            cached_kib: 120 * GIB_KIB,
            shmem_kib: 3 * GIB_KIB,
            s_reclaimable_kib: SLAB_KIB,
        },
    },
    Fixture {
        name: "no slab",
        meminfo: Meminfo {
            mem_total_kib: 256 * GIB_KIB,
            mem_free_kib: 2 * GIB_KIB,
            buffers_kib: GIB_KIB,
            cached_kib: 120 * GIB_KIB,
            shmem_kib: 3 * GIB_KIB,
            s_reclaimable_kib: 0,
        },
    },
    Fixture {
        name: "slab over the rest",
        meminfo: Meminfo {
            mem_total_kib: 256 * GIB_KIB,
            mem_free_kib: 2 * GIB_KIB,
            buffers_kib: GIB_KIB,
            cached_kib: 230 * GIB_KIB,
            shmem_kib: 3 * GIB_KIB,
            s_reclaimable_kib: 30 * GIB_KIB,
        },
    },
];

impl Meminfo {
    /// The text of the file, in the kernel's layout (`Key:` padded to 16 columns, the number
    /// right-aligned in 8, then ` kB`), with the lines a real one has around those the reading
    /// reads: `MemAvailable`, `SwapCached` (whose name ends in `Cached:`, so a reader that matches a line's end rather than
    /// its start reads the swap cache's 0 for the page cache), the
    /// slab's total and its unreclaimable part, and no swap.
    #[must_use]
    pub fn text(&self) -> String {
        let available = (self.mem_free_kib + self.cached_kib + self.buffers_kib)
            .saturating_sub(self.shmem_kib)
            + self.s_reclaimable_kib;
        let unreclaimable = 1 << 18;
        [
            ("MemTotal:", self.mem_total_kib),
            ("MemFree:", self.mem_free_kib),
            ("MemAvailable:", available),
            ("Buffers:", self.buffers_kib),
            ("Cached:", self.cached_kib),
            ("SwapCached:", 0),
            ("SwapTotal:", 0),
            ("SwapFree:", 0),
            ("Shmem:", self.shmem_kib),
            ("Slab:", self.s_reclaimable_kib + unreclaimable),
            ("SReclaimable:", self.s_reclaimable_kib),
            ("SUnreclaim:", unreclaimable),
        ]
        .iter()
        .map(|(key, kib)| format!("{key:<16}{kib:>8} kB\n"))
        .collect()
    }

    /// The host memory the agent must report for this file, in bytes: `MemTotal - MemFree -
    /// (Buffers + Cached - Shmem) - SReclaimable`, in KiB, times 1024, and 0 when that is below 0.
    #[must_use]
    pub fn held_bytes(&self) -> u64 {
        let cache =
            i128::from(self.buffers_kib) + i128::from(self.cached_kib) - i128::from(self.shmem_kib);
        let held = i128::from(self.mem_total_kib)
            - i128::from(self.mem_free_kib)
            - cache
            - i128::from(self.s_reclaimable_kib);
        u64::try_from(held.max(0) * 1024).unwrap_or(u64::MAX)
    }
}

/// One heartbeat as the stand-in server received it: which of the fixtures was bound (its index)
/// when it arrived, and the `host_nonfile_bytes` of its `load`, if it carried one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reading {
    /// The index in the fixtures of the one bound over `/proc/meminfo` when the heartbeat came.
    pub bound: usize,
    /// The reading it carried.
    pub host_nonfile_bytes: Option<u64>,
}

/// What is wrong with the readings of `heartbeats`, in the order they came, given `fixtures`, the
/// files bound in turn (the driver moves `bound` on before it binds the next, so a heartbeat may
/// still carry the reading of the file before, sampled before the switch): one line for each
/// heartbeat whose reading is neither its file's nor, before its file's has come, the previous
/// file's, and one for each file whose reading fewer than [`READINGS_EACH`] heartbeats carried.
/// A heartbeat with no reading is not judged; the count of the file's readings says if none came.
#[must_use]
pub fn reading_problems(fixtures: &[Fixture], heartbeats: &[Reading]) -> Vec<String> {
    let mut problems = Vec::new();
    let mut seen = vec![0_usize; fixtures.len()];
    for (at, beat) in heartbeats.iter().enumerate() {
        let Some(got) = beat.host_nonfile_bytes else {
            continue;
        };
        let Some(fixture) = fixtures.get(beat.bound) else {
            problems.push(format!(
                "heartbeat {at} came while fixture {} was bound, and there are {} fixtures",
                beat.bound,
                fixtures.len()
            ));
            continue;
        };
        let want = fixture.meminfo.held_bytes();
        if got == want {
            seen[beat.bound] += 1;
            continue;
        }
        let earlier = beat
            .bound
            .checked_sub(1)
            .map(|before| fixtures[before].meminfo.held_bytes());
        if earlier == Some(got) && seen[beat.bound] == 0 {
            continue;
        }
        problems.push(format!(
            "heartbeat {at}, with the fixture `{}` bound over /proc/meminfo, reported host_nonfile_bytes {got} ({}), not {want} ({}): MemTotal - MemFree - (Buffers + Cached - Shmem) - SReclaimable, at least 0",
            fixture.name,
            gib(got),
            gib(want)
        ));
    }
    for (fixture, count) in fixtures.iter().zip(seen) {
        if count < READINGS_EACH {
            problems.push(format!(
                "{count} heartbeats reported the reading of the fixture `{}`, {} bytes ({}); the test waits for {READINGS_EACH}",
                fixture.name,
                fixture.meminfo.held_bytes(),
                gib(fixture.meminfo.held_bytes())
            ));
        }
    }
    problems
}

/// `bytes` in GiB, to two places, for a message.
fn gib(bytes: u64) -> String {
    format!("{:.2} GiB", bytes as f64 / f64::from(1_u32 << 30))
}
