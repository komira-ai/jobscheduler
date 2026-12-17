//! The lease cgroup, `<actions>/<leaf>` (the caller names the leaf, one per lease).
//!
//! The daemon owns an `actions/` cgroup in its delegated subtree (`crate::delegate`).
//! For each lease the driver makes a child with the lease's limits and puts the
//! container under it (`cgroupsPath`). The lease cgroup outlives the container, so
//! after the action ends its `memory.events` still says whether the kernel OOM killer
//! ran inside it, and whose limit made it run.
//!
//! Memory (the build-host policy): a hard cap per lease, `memory.max` = booking x 1.5 +
//! 512 MiB, with `memory.oom.group=1` on the lease, so an
//! OOM kill takes every process in the lease and none outside it. No `memory.high` and
//! no `memory.swap.max`: zswap stays allowed (`actions/` keeps its pages off the swap
//! disk, `crate::delegate`), so reclaim under host pressure moves a lease's pages to
//! zswap rather than killing it. At its own cap a lease is reclaimed into zswap too, and
//! the kernel kills it only once zswap takes no more; so the driver
//! watches each lease ([`SwapKill`]) and kills one that is pressing its own cap into
//! swap and has itself pushed more than a threshold there at its cap (swap that host
//! pressure put there does not count). The node's backstop is `memory.max` on
//! `actions/`, which the daemon writes from the actions memory limit (or the
//! operator sets). CPU is compressible: `cpu.weight` from the booked CPU, never
//! `cpu.max`.
//!
//! [`LeasePolicy::TrackedMemory`] is the other policy, the agent's for a job: the memory booking
//! is no limit. The lease gets no `memory.max` and no `memory.swap.max`, so a job that uses more
//! than it booked keeps running on what the host has (zswap absorbs a little of it, compressed
//! in memory: `actions/` keeps the leases' pages in zswap off the swap disk, see
//! `crate::delegate`), and its use is measured (`memory.peak`, `memory.swap.peak`) and
//! reported, for the placement to pack hosts by. The bound on all jobs together is the share
//! of the host that the placement books (`memory_schedulable_percent`); nothing in the
//! lease enforces it. A job the
//! kernel's OOM killer picks dies whole (`memory.oom.group`), and since the lease has no limit of
//! its own, the kill is the node's ([`OomOutcome::BusyNode`]), not the lease's, unless the job
//! put a `memory.max` on a cgroup of its own inside the lease. Its CPU booking is what
//! the job is guaranteed (placement packs a host by the bookings), and nothing holds a job below
//! what it needs: there is no `cpu.max`, so a job uses every core no other job wants.
//! `cpu.weight` from the booking is how the kernel keeps the guarantee when the host is busier
//! than planned: leases that all want CPU get the cores in proportion to their bookings. An
//! operator's ceiling, when set ([`CpuCeiling`](crate::CpuCeiling)), is a `cpu.max` beside the
//! weight ([`LeaseCgroup::hold_cpu`]).
//!
//! [`LeasePolicy::Vm`] is the third, the agent's for a VM lease: the memory limits are those of
//! `TrackedMemory` (none: the VM's memory is booked by `memory_schedulable_percent` like a job's,
//! and nothing in the lease enforces it), with `memory.oom.group` 1 and `cpu.weight` from the
//! booking. The lease also gets one child cgroup, [`VMM_CHILD`], made after the lease's own files
//! are written: the VM's monitor process runs in it, so the lease cgroup itself holds no process
//! while it has controllers enabled for its children (cgroup v2 allows a process only in a leaf).

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use js_types::Resources;

use crate::numa::Pin;

/// Controllers the lease hands to the container's cgroup.
const SUBTREE: &str = "+cpu +memory +pids";
/// [`SUBTREE`] and `cpuset`, for a lease pinned to a NUMA node.
const SUBTREE_PINNED: &str = "+cpu +memory +pids +cpuset";
/// 512 MiB, the cap's headroom above 1.5 x the booking.
const HEADROOM: u64 = 512 << 20;
/// The child cgroup of a [`LeasePolicy::Vm`] lease that the VM's monitor process runs in.
pub const VMM_CHILD: &str = "vmm";
/// How often, and how long apart, removal retries a lease cgroup that is still busy:
/// a process still exiting.
const REMOVE_TRIES: u32 = 100;
const REMOVE_PAUSE: Duration = Duration::from_millis(50);

/// The hard memory cap (`memory.max`) for a lease that booked `memory_bytes`: 150% of
/// the booking plus 512 MiB. `None` (no cap) when nothing was booked. This is the one
/// place the cap is computed; a lease's cgroup, and anything that predicts what the cap
/// will be, call it.
#[must_use]
pub fn memory_max(memory_bytes: u64) -> Option<u64> {
    (memory_bytes > 0).then(|| {
        memory_bytes
            .saturating_add(memory_bytes / 2)
            .saturating_add(HEADROOM)
    })
}

/// The `cpu.weight` for a lease that booked `cpu_millis`: one core is the kernel's
/// default weight, 100. `None` (the default) when nothing was booked.
#[must_use]
pub fn cpu_weight(cpu_millis: u64) -> Option<u64> {
    (cpu_millis > 0).then(|| (cpu_millis / 10).clamp(1, 10_000))
}

/// How a lease's cgroup limits follow its booking.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LeasePolicy {
    /// The build-host policy above: `memory.max` 1.5 x the booking + 512 MiB, swap allowed,
    /// `cpu.weight` only.
    #[default]
    BuildHost,
    /// The memory booking is tracked, not enforced, and the CPU booking is the guarantee: no
    /// `memory.max` and no `memory.swap.max` (the job may use more than it booked, swap
    /// included), `memory.oom.group` 1, `cpu.weight` from the booked CPU, and no `cpu.max` (an
    /// operator's ceiling is written apart, [`LeaseCgroup::hold_cpu`]).
    TrackedMemory,
    /// A VM lease: the limits of [`LeasePolicy::TrackedMemory`] (no `memory.max`, no `memory.high`,
    /// no `memory.swap.max`, `memory.oom.group` 1, `cpu.weight` from the booking), and the lease
    /// gets the child cgroup [`VMM_CHILD`] for the VM's monitor process.
    Vm,
}

/// When the driver kills a lease that keeps pushing into swap at its own cap.
///
/// Every `every`, the driver reads the lease cgroup's `memory.events` `max` (times
/// usage reached the lease's `memory.max`) and `memory.swap.current`, and splits what
/// the lease holds in swap into what it pushed there itself at its cap and the rest
/// ([`SwapWatch`]): a rise in swap between two samples across which `max` grew is the
/// lease's own (reclaim at its cap moved it there); a rise across which `max` did not
/// grow is not (host pressure, or the `actions/` limit, moved it there while the lease
/// was below its cap); a fall comes out of the lease's own share first. It kills the
/// lease (`cgroup.kill`, every process in it) when, all three at once, `max` grew
/// since the previous sample, `memory.swap.current` rose since the previous sample,
/// and the lease's own share is above [`SwapKill::threshold`]: the lease is at its
/// own cap now, reclaim at that cap is still moving it into swap, and what it put
/// there itself is past the margin. The kill is reported as the lease's own
/// out-of-memory kill.
///
/// So swap that host pressure moves while the lease is below its cap (no `max`
/// events) is never counted against it, even when it later reaches its cap and pushes
/// a few pages more (only those pages count). Swap host pressure moves in a sample in
/// which `max` also grew is counted as the lease's own (see below). Nor is a lease that booked no memory
/// (it has no cap). The previous sample is the last one read: a sample that cannot be
/// read is skipped and changes nothing. The first sample is compared with zeros,
/// which is what a new lease cgroup counts.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SwapKill {
    /// The least swap a lease at its cap may hold before it is killed, in bytes.
    pub floor_bytes: u64,
    /// The swap a lease at its cap may hold, as a percentage of its booked memory, when
    /// that is more than `floor_bytes`.
    pub percent: u64,
    /// How often each lease is sampled.
    pub every: Duration,
}

impl SwapKill {
    /// 512 MiB or 25 % of the booking, whichever is more, sampled every second. The
    /// floor keeps a small action that brushes its cap (its cap already carries
    /// 512 MiB of headroom above 1.5 x the booking) from being killed for a few cold
    /// pages; the percentage scales it for large bookings, where 512 MiB of swap is a
    /// small share of the working set. A second is short against a build step and long
    /// against the cost of two file reads per lease.
    pub const DEFAULT: Self = Self {
        floor_bytes: 512 << 20,
        percent: 25,
        every: Duration::from_secs(1),
    };

    /// The swap above which a lease that booked `memory_bytes` and is at its cap is
    /// killed: the larger of the floor and the percentage of the booking.
    #[must_use]
    pub fn threshold(&self, memory_bytes: u64) -> u64 {
        let share = u64::try_from(u128::from(memory_bytes) * u128::from(self.percent) / 100)
            .unwrap_or(u64::MAX);
        share.max(self.floor_bytes)
    }
}

/// One sample of a lease cgroup for [`SwapKill`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Pressure {
    /// `memory.events` `max`.
    pub max: u64,
    /// `memory.current`: what the lease holds in RAM.
    pub current: u64,
    /// `memory.swap.current`: what the lease holds in swap.
    pub swap: u64,
}

/// What [`SwapKill`] has seen of one lease: its last sample, and how much of the swap
/// it held then it did not push there itself at its cap. A pure state machine over
/// samples; [`presses_into_swap`] feeds it.
///
/// Both counters are the lease cgroup's, which take in the container's cgroup below
/// it: `memory.swap.current` is the swap of every process in the lease, and
/// `memory.events` `max` counts reclaim at the lease's own `memory.max` (and at any
/// limit below it, which the driver does not set). A limit above the lease, the
/// `actions/` backstop or the host, counts no `max` event in the lease, so swap it
/// moves is never the lease's own.
///
/// The split is cumulative over the lease's life, not reset when its `max` events
/// pause: a lease that presses its cap into swap in bursts, with quiet samples between
/// them, is judged on all it pushed. A fall in swap (pages read back, or a process
/// exiting) is taken from the lease's own share first, so pages read back at the cap
/// and pushed out again (churn) never add up past what the lease holds; only once
/// its own share is 0 does a fall reduce the rest. Swap that rose across a sample in
/// which `max` also grew is all the lease's own, even if host pressure moved some of
/// it in the same interval: the lease was at its cap then.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SwapWatch {
    /// The swap the lease may push itself at its cap: [`SwapKill::threshold`].
    threshold: u64,
    /// The last sample read: zeros, a new lease cgroup's counts, before the first.
    last: Pressure,
    /// Of `last.swap`, what the lease did not push there at its cap.
    not_own: u64,
}

impl SwapWatch {
    /// The watch of a new lease, killed past `threshold` bytes of its own swap.
    pub fn new(threshold: u64) -> Self {
        Self {
            threshold,
            last: Pressure::default(),
            not_own: 0,
        }
    }

    /// Takes the sample `now` and says whether [`SwapKill`] kills the lease: what it
    /// pushed into swap itself at its cap ([`SwapWatch::own`]) is now above the
    /// threshold. That share grows only across a sample in which `max` grew and swap
    /// rose, so the kill comes only at such a sample: the lease is pressing its cap
    /// into swap now.
    pub fn kills(&mut self, now: Pressure) -> bool {
        let pressed = now.max > self.last.max;
        if now.swap > self.last.swap && !pressed {
            self.not_own = self.not_own.saturating_add(now.swap - self.last.swap);
        }
        // A fall comes out of the lease's own share first: the rest is what is left.
        self.not_own = self.not_own.min(now.swap);
        self.last = now;
        self.own() > self.threshold
    }

    /// What the lease holds in swap now that it pushed there itself, at its cap.
    pub fn own(&self) -> u64 {
        self.last.swap - self.not_own
    }
}

/// Returns the sample at which the lease in `cgroup`, capped at `cap`, pressed its cap
/// into swap past `threshold` ([`SwapKill`]), with what of its swap it pushed there
/// itself ([`SwapWatch::own`]); sampled every `every`. Never returns for a lease with
/// no cap. A sample that cannot be read is skipped: the kernel's own OOM kill at the
/// cap still ends such a lease once swap is full.
pub async fn presses_into_swap(
    cgroup: &LeaseCgroup,
    cap: Option<u64>,
    threshold: u64,
    every: Duration,
) -> (Pressure, u64) {
    if cap.is_none() {
        return std::future::pending().await;
    }
    // The lease cgroup is new, so its `max` events and its swap count from 0.
    let mut watch = SwapWatch::new(threshold);
    loop {
        tokio::time::sleep(every).await;
        let Ok(now) = cgroup.pressure() else {
            continue;
        };
        if watch.kills(now) {
            return (now, watch.own());
        }
    }
}

/// The files of a cgroup directory that make it the job user's to manage, for a root daemon
/// whose `crun` runs as that user: the directory itself, and the files a process is moved
/// with and controllers are enabled through. The lease's cgroup, and the cgroup the leases
/// are made in, are given with these.
pub const JOB_OWNED_FILES: [&str; 4] = [
    "",
    "cgroup.procs",
    "cgroup.threads",
    "cgroup.subtree_control",
];

/// The files of the daemon's own delegated cgroup the job user is given: `crun` moves its
/// first process from the daemon's cgroup into the container's, which the kernel allows
/// only with write access to the `cgroup.procs` of their nearest common ancestor.
pub const ROOT_OWNED_FILES: [&str; 1] = ["cgroup.procs"];

/// One lease's cgroup.
#[derive(Debug)]
pub struct LeaseCgroup {
    /// The directory, under the cgroup filesystem's mount.
    dir: PathBuf,
    /// The same cgroup as the bundle's `cgroupsPath` parent names it: relative to the
    /// mount, starting with `/`.
    name: String,
}

impl LeaseCgroup {
    /// The cgroup `<parent>/<leaf>` under the cgroup mount `root`; nothing is created
    /// yet, so cleaning up after a lease that never got this far finds nothing.
    pub fn at(root: &Path, parent: &str, leaf: &str) -> Self {
        let name = format!("{}/{leaf}", parent.trim_end_matches('/'));
        let dir = root.join(name.trim_start_matches('/'));
        Self { dir, name }
    }

    /// Creates the cgroup and sets its limits. A cgroup left half-made is removed by
    /// [`LeaseCgroup::remove`] like a whole one.
    ///
    /// With a `pin` (the `numa-node` lease placement) the lease also gets `cpuset.cpus` and
    /// `cpuset.mems`, and hands `cpuset` to the container's cgroup, which inherits both.
    pub fn create(&self, resources: &Resources, pin: Option<&Pin>) -> io::Result<()> {
        self.create_with(resources, pin, LeasePolicy::BuildHost)
    }

    /// [`LeaseCgroup::create`] with the limits `policy` derives from the booking.
    pub fn create_with(
        &self,
        resources: &Resources,
        pin: Option<&Pin>,
        policy: LeasePolicy,
    ) -> io::Result<()> {
        std::fs::create_dir(&self.dir)?;
        let subtree = if pin.is_some() {
            SUBTREE_PINNED
        } else {
            SUBTREE
        };
        self.write("cgroup.subtree_control", subtree)?;
        // Before the container exists, so nothing in the lease ever runs without it.
        self.write("memory.oom.group", "1")?;
        match policy {
            LeasePolicy::BuildHost => {
                if let Some(max) = memory_max(resources.memory_bytes()) {
                    self.write("memory.max", &max.to_string())?;
                }
            }
            // No memory limit of the lease's own: the booking is what placement counted, not a
            // bound, and the kernel's `max` stands for both memory and swap.
            LeasePolicy::TrackedMemory | LeasePolicy::Vm => {}
        }
        if let Some(weight) = cpu_weight(resources.cpu_millis()) {
            self.write("cpu.weight", &weight.to_string())?;
        }
        if let Some(pin) = pin {
            self.write("cpuset.cpus", &pin.cpus().to_string())?;
            self.write("cpuset.mems", &pin.node().to_string())?;
        }
        if policy == LeasePolicy::Vm {
            // After the lease's files, so the child is made in a cgroup that has its limits.
            std::fs::create_dir(self.vmm_dir())?;
        }
        Ok(())
    }

    /// Holds the lease to `cpu_millis` thousandths of a core: its `cpu.max`
    /// ([`cpu_max`](crate::cpu_ceiling::cpu_max)), for an operator's optional ceiling
    /// ([`CpuCeiling`](crate::CpuCeiling)). Nothing is written for 0.
    pub fn hold_cpu(&self, cpu_millis: u64) -> io::Result<()> {
        match crate::cpu_ceiling::cpu_max(cpu_millis) {
            Some(max) => self.write("cpu.max", &max),
            None => Ok(()),
        }
    }

    /// The name the bundle's `cgroupsPath` is made under.
    pub fn name(&self) -> &str {
        &self.name
    }

    /// The directory under the cgroup mount.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// The child cgroup the VM's monitor process runs in, `<lease dir>/vmm` ([`VMM_CHILD`]). It
    /// exists only for a lease made with [`LeasePolicy::Vm`].
    pub fn vmm_dir(&self) -> PathBuf {
        self.dir.join(VMM_CHILD)
    }

    fn write(&self, file: &str, value: &str) -> io::Result<()> {
        std::fs::write(self.dir.join(file), value)
            .map_err(|e| io::Error::new(e.kind(), format!("write {file}: {e}")))
    }

    /// The counters of this cgroup's `memory.events` (this cgroup and below).
    pub fn events(&self) -> io::Result<MemoryEvents> {
        let events = std::fs::read_to_string(self.dir.join("memory.events"))
            .map_err(|e| io::Error::new(e.kind(), format!("read memory.events: {e}")))?;
        MemoryEvents::parse(&events)
    }

    /// The lease's `max` events, memory and swap now, for [`SwapKill`].
    pub fn pressure(&self) -> io::Result<Pressure> {
        Ok(Pressure {
            max: self.events()?.max,
            current: self.read_u64("memory.current")?,
            swap: self.read_u64("memory.swap.current")?,
        })
    }

    fn read_u64(&self, file: &str) -> io::Result<u64> {
        let text = std::fs::read_to_string(self.dir.join(file))
            .map_err(|e| io::Error::new(e.kind(), format!("read {file}: {e}")))?;
        text.trim()
            .parse()
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, format!("{file} {text:?}")))
    }

    /// The most memory the cgroup has held at once (`memory.peak`).
    pub fn peak(&self) -> io::Result<u64> {
        let peak = std::fs::read_to_string(self.dir.join("memory.peak"))?;
        peak.trim().parse().map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidData, format!("memory.peak {peak:?}"))
        })
    }

    /// How many times the OOM killer has run for the parent's (`actions/`) own limit:
    /// `oom` in its `memory.events.local`, which counts no child's limit.
    pub fn parent_ooms(&self) -> io::Result<u64> {
        let parent = self.dir.parent().unwrap_or(&self.dir);
        let events = std::fs::read_to_string(parent.join("memory.events.local"))?;
        count(&events, "oom").ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("no oom count: {events:?}"),
            )
        })
    }

    /// How the kernel's OOM killer ended this lease, for the daemon to report; `None`
    /// when it killed nothing here. `cap` is the lease's `memory.max`, and
    /// `backstop_before` the parent's [`LeaseCgroup::parent_ooms`] when the lease
    /// started, for the busy-node message.
    pub fn oom_outcome(
        &self,
        cap: Option<u64>,
        backstop_before: Option<u64>,
    ) -> io::Result<Option<OomOutcome>> {
        let events = self.events()?;
        Ok(match classify(events) {
            None => None,
            Some(OomKill::OwnCap) => {
                let limit = cap.unwrap_or(0);
                // The usage reached the cap, so the cap is the least it used.
                let used = self.peak().unwrap_or(limit);
                Some(OomOutcome::OwnLimit { used, limit })
            }
            Some(OomKill::BusyNode) => {
                let backstop = match (backstop_before, self.parent_ooms().ok()) {
                    (Some(before), Some(now)) if now > before => format!(
                        "the OOM killer ran {} time(s) for the actions/ cgroup's own limit \
                         during the lease",
                        now - before
                    ),
                    (Some(_), Some(_)) => "the OOM killer did not run for the actions/ \
                                           cgroup's own limit during the lease: a limit \
                                           above it, or the host, ran short"
                        .to_owned(),
                    _ => "the actions/ cgroup's memory.events.local could not be read".to_owned(),
                };
                Some(OomOutcome::BusyNode(format!(
                    "the kernel OOM killer killed {} process(es) in the lease cgroup, \
                     whose own limit did not run it (memory.events: oom {}, max {}); \
                     {backstop}",
                    events.oom_kill, events.oom, events.max
                )))
            }
        })
    }

    /// Kills every process in the cgroup (`cgroup.kill`).
    pub fn kill(&self) -> io::Result<()> {
        self.write("cgroup.kill", "1")
    }

    /// Removes the cgroup and any cgroups left below it, deepest first. A cgroup still
    /// emptying is retried for up to five seconds. Blocking: run it off the async threads.
    pub fn remove(&self) -> io::Result<()> {
        remove_tree(&self.dir)
    }
}

/// How the kernel's OOM killer ended a lease, as [`LeaseCgroup::oom_outcome`] reports it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OomOutcome {
    /// The lease's processes together used more memory than the lease allows and the
    /// kernel killed them at the lease's own cap: the booking was too small, so the
    /// caller may retry with more memory.
    OwnLimit {
        /// The memory in use when the lease died (the cap, when its peak is unreadable).
        used: u64,
        /// The lease's `memory.max`.
        limit: u64,
    },
    /// The kernel's OOM killer ended the lease although it stayed within its own limit:
    /// the node ran short of memory (its cap on all leases, or the host). The string says
    /// which counters showed it; the caller may run the lease again on another host.
    BusyNode(String),
}

/// The `memory.events` counters that say whether, and why, the kernel's OOM killer
/// ended a lease. On cgroup v2 they count this cgroup and every cgroup below it; an
/// event is counted at the cgroup whose limit caused it, and in that cgroup's
/// ancestors, never in its children.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemoryEvents {
    /// Times usage reached a `memory.max`: the lease's own cap (nothing below it has
    /// one). Reclaim (swap) may have resolved them, so on its own this is no kill.
    pub max: u64,
    /// Times the OOM killer was invoked because a limit at or below this cgroup could
    /// not be met: here, the lease's own cap.
    pub oom: u64,
    /// Processes in this cgroup or below that any OOM killer killed: the lease's own,
    /// `actions/`'s, or the host's.
    pub oom_kill: u64,
}

impl MemoryEvents {
    fn parse(events: &str) -> io::Result<Self> {
        let get = |key| {
            count(events, key).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("memory.events has no {key} count: {events:?}"),
                )
            })
        };
        Ok(Self {
            max: get("max")?,
            oom: get("oom")?,
            oom_kill: get("oom_kill")?,
        })
    }
}

/// The value of `key` in a flat-keyed cgroup file (`<key> <n>` per line).
fn count(text: &str, key: &str) -> Option<u64> {
    text.lines()
        .find_map(|line| line.strip_prefix(key)?.strip_prefix(' '))
        .and_then(|n| n.trim().parse().ok())
}

/// How the kernel's OOM killer ended a lease.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OomKill {
    /// The lease reached its own cap and the OOM killer ran for that cap (`oom` and
    /// `max` counted in the lease): the action needs more memory than it booked.
    OwnCap,
    /// Processes of the lease were OOM-killed while the lease's own cap never made the
    /// OOM killer run (no `oom` in the lease): `actions/`'s backstop or the host ran
    /// short. The action's booking was not the cause.
    BusyNode,
}

/// How the OOM killer ended the lease whose `memory.events` read `events`; `None` when
/// it killed nothing there. The exit code plays no part: a busy node's kill and a kill
/// at the lease's cap both end the action with SIGKILL (137).
pub fn classify(events: MemoryEvents) -> Option<OomKill> {
    if events.oom_kill == 0 {
        None
    } else if events.oom > 0 && events.max > 0 {
        Some(OomKill::OwnCap)
    } else {
        Some(OomKill::BusyNode)
    }
}

/// Removes `dir` and the cgroups below it. A busy cgroup (a process still in it, or a
/// child cgroup made after the listing) gets the whole tree killed (`cgroup.kill`: the
/// lease is over) and the removal starts again from a fresh listing.
fn remove_tree(dir: &Path) -> io::Result<()> {
    retry_busy(dir, REMOVE_TRIES, REMOVE_PAUSE, &mut remove_once)
}

/// Runs `remove` on `dir` until it succeeds, fails with anything but EBUSY, or has
/// failed busy `tries` times. Before each retry it writes `cgroup.kill` in `dir`.
fn retry_busy(
    dir: &Path,
    tries: u32,
    pause: Duration,
    remove: &mut dyn FnMut(&Path) -> io::Result<()>,
) -> io::Result<()> {
    let mut busy = 0;
    loop {
        match remove(dir) {
            Ok(()) => return Ok(()),
            Err(e) if busy + 1 < tries && e.kind() == io::ErrorKind::ResourceBusy => {
                busy += 1;
                let _ = std::fs::write(dir.join("cgroup.kill"), "1");
                std::thread::sleep(pause);
            }
            Err(e) => {
                return Err(io::Error::new(
                    e.kind(),
                    format!("remove cgroup {}: {e}", dir.display()),
                ));
            }
        }
    }
}

/// One deepest-first pass of `rmdir` over `dir`; a cgroup already gone is fine.
fn remove_once(dir: &Path) -> io::Result<()> {
    let entries = match std::fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    for entry in entries {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            remove_once(&entry.path())?;
        }
    }
    match std::fs::remove_dir(dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        other => other,
    }
}

#[cfg(test)]
#[path = "cgroup_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "cgroup_lease_tests.rs"]
mod lease_tests;
