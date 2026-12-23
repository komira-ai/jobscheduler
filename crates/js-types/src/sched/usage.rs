//! Measured and predicted load: the types a node reports about itself, the per-minute
//! record of one lease, and the learned cost curve of an action key.
//!
//! These are plain values with pure arithmetic. Collection fills them (an agent samples
//! its cgroups and sends them in its heartbeat), and admission reads them; neither lives
//! here.

use thiserror::Error;

use super::{LeaseId, WorkKey};

/// A signal older than this many windows is stale.
pub const STALE_WINDOWS: u64 = 3;

/// The most points a [`Curve`] holds: minutes 0 to 63 since the lease's start.
pub const MAX_CURVE_POINTS: usize = 64;

/// What admission charged one lease when it placed it: fixed then, kept until the lease's
/// result, and written into the grant record so that a scheduler rebuilt from the log or
/// the state store holds the same figure and never asks the estimator again.
///
/// The three memory-like figures are kept apart on purpose: the predicted peak is what
/// admission sums, the limit is the memory the lease first runs under (the rung of the
/// memory ladder), and neither is the other.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LeaseCost {
    /// Predicted cores, in millicores (`p`).
    pub cpu_millis: u64,
    /// Predicted memory peak, in bytes (`m`); 0 when nothing predicted it.
    pub memory_bytes: u64,
    /// The memory limit the lease runs under, in bytes: the rung it was granted at.
    pub limit_bytes: u64,
    /// The key had no usable estimate: the cold costs were charged, and the lease counted
    /// against the worker's cold cap.
    pub cold: bool,
    /// The lease is a rerun up the memory ladder, charged at its rung (at least the
    /// limit) rather than at the learned peak. Apart from `cold`, which marks an
    /// unlearned key and drives the cold cap.
    pub retry: bool,
    /// [`key_hash`] of the action key the lease runs: the identity the scoring counts
    /// same-key leases by. 0 when unknown (a cost built by hand).
    pub key_hash: u64,
}

/// The 64-bit FNV-1a offset basis.
const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;

/// The 64-bit FNV-1a prime.
const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;

/// The byte between a key's class and its dedup text; it is not valid UTF-8, so no pair
/// of keys feeds the same bytes.
const KEY_SEPARATOR: u8 = 0xff;

/// A fixed 64-bit hash of an action key: FNV-1a over the class, a separator byte and the
/// dedup text. It is the same on every machine and in every release (it is stored in the
/// lease's cost), unlike `std`'s hashers; two keys may share a value, so it counts
/// same-key leases and never decides identity.
#[must_use]
pub fn key_hash(key: &WorkKey) -> u64 {
    key.class
        .bytes()
        .chain(std::iter::once(KEY_SEPARATOR))
        .chain(key.dedup.bytes())
        .fold(FNV_OFFSET, |h, b| {
            (h ^ u64::from(b)).wrapping_mul(FNV_PRIME)
        })
}

/// One reading of the node, taken by the agent: the whole host's CPU, its memory in use, and
/// the leases.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NodeLoad {
    /// Counts readings within one agent process, one more for each. A reading whose `seq`
    /// is not above the last accepted one is dropped; a new session starts again.
    pub seq: u64,
    /// The agent's monotonic clock, in microseconds, when the reading was taken. The only
    /// time base used for windows.
    pub mono_usec: u64,
    /// Cumulative CPU busy time of the whole host, in microseconds: every process counts,
    /// the leases and everything else (the agent, the storage service, the kernel). From an
    /// agent of an earlier release, which sends no host counter, the actions cgroup's
    /// cumulative CPU time instead.
    pub cpu_usage_usec: u64,
    /// Memory in use that cannot simply be dropped: the whole host's non-file memory (its
    /// anonymous memory, the kernel memory the kernel cannot free and its shared memory and
    /// tmpfs, no page cache or reclaimable slab) from an agent that sends it; from one that
    /// does not, the actions cgroup's `memory.current` minus its inactive file pages, clamped
    /// at 0 when the inactive file is the larger.
    pub memory_working_set_bytes: u64,
    /// The active file pages counted in `memory_working_set_bytes` (`active_file` of the
    /// actions cgroup's `memory.stat`), in bytes; 0 with the whole host's non-file memory,
    /// which counts none. Hot page cache; admission caps this part.
    pub memory_active_file_bytes: u64,
    /// The whole host's swap in use, in bytes (`SwapTotal - SwapFree` of `/proc/meminfo`): the
    /// memory that left `memory_working_set_bytes` for swap and is still held. A page in zswap
    /// counts here at its whole size while its compressed copy counts in the non-file memory. 0
    /// when not measured (an agent that does not send it, a Mac's agent) and on a host with none
    /// in use.
    pub host_swap_used_bytes: u64,
    /// What the jobs hold, in bytes: the actions cgroup measured as a job's memory series is
    /// (its non-file memory less its `zswap` plus its swap in use), so a page in zswap counts
    /// once at its whole size and nothing outside the jobs counts; the same measure as the
    /// jobs' memory capacity. `None` when not measured (an agent that does not send it, one
    /// that could not read the group's files, a Mac's agent), never a zero in its place.
    pub jobs_memory_bytes: Option<u64>,
    /// What the host holds outside the jobs, in bytes: the whole host's non-file memory (the
    /// figure an agent sends as `memory_working_set_bytes`) less what the actions cgroup holds
    /// of it (its non-file memory, the compressed copies of its pages in zswap included, and its
    /// pages in the swap cache), never below 0: the storage service, the agent, the system's
    /// services and the kernel. A job's page in swap is in neither figure, so nothing of it is
    /// taken off. A reading, not a margin. `None` when not measured (an agent that does not
    /// send it, one that could not read the files, a Mac's agent), never a zero in its place.
    pub nonjob_memory_bytes: Option<u64>,
    /// The leases that ran for the whole window since the previous reading, by the
    /// agent's own start.
    pub covered: Vec<LeaseId>,
    /// Whether the actions cgroup has a CPU limit.
    pub actions_cpu_limited: bool,
    /// Cumulative time the actions cgroup was throttled, in microseconds. Telemetry only. A node whose agent
    /// does not send it (the lease server's wire load) reads 0: not measured.
    pub cpu_throttled_usec: u64,
    /// Cumulative `some` total of the whole host's CPU pressure (`/proc/pressure/cpu`), in
    /// microseconds: how long some task of the host waited for a CPU. Admission reads it in
    /// [`NodeLoad::demand_millicores_since`]. 0 when not measured (an agent that does not
    /// send it, a host without pressure accounting), which adds nothing.
    pub cpu_pressure_some_total_usec: u64,
    /// When each running lease started, on the agent's clock.
    pub lease_clocks: Vec<LeaseClock>,
    /// Closed per-minute records of running leases, oldest first.
    pub minutes: Vec<LeaseMinute>,
}

impl NodeLoad {
    /// The cores busy between `earlier` and this reading, in millicores, rounded down and
    /// saturating at `u32::MAX`. `None` when `seq` does not increase, a counter or the
    /// clock went backwards, or the window is empty.
    #[must_use]
    pub fn busy_millicores_since(&self, earlier: &Self) -> Option<u32> {
        if self.seq <= earlier.seq {
            return None;
        }
        let window = self.mono_usec.checked_sub(earlier.mono_usec)?;
        let used = self.cpu_usage_usec.checked_sub(earlier.cpu_usage_usec)?;
        if window == 0 {
            return None;
        }
        let milli = u128::from(used) * 1000 / u128::from(window);
        Some(u32::try_from(milli).unwrap_or(u32::MAX))
    }

    /// The cores demanded between `earlier` and this reading, in millicores, given
    /// `busy_millicores`, the busy cores [`NodeLoad::busy_millicores_since`] gave for the same
    /// two readings: those busy cores plus the busy cores times the share of the window in
    /// which some task waited for a CPU (`cpu_pressure_some_total_usec`, at most the whole
    /// window). The kernel weighs each CPU's waiting time by the time it was not idle, so that
    /// product is at most the mean number of tasks that waited: the figure is a lower bound on
    /// the runnable tasks, and unlike busy cores it can exceed the host's cores. A window in
    /// which either reading has no pressure counter (0) or the counter went back adds nothing:
    /// it is `busy_millicores`. Saturates at `u32::MAX`.
    #[must_use]
    pub fn demand_millicores_since(&self, earlier: &Self, busy_millicores: u32) -> u32 {
        let (now, then) = (
            self.cpu_pressure_some_total_usec,
            earlier.cpu_pressure_some_total_usec,
        );
        let waited = if now == 0 || then == 0 {
            0
        } else {
            now.saturating_sub(then)
        };
        // A window `busy_millicores_since` gave is not empty; 1 keeps any other from dividing by 0.
        let window = self.mono_usec.saturating_sub(earlier.mono_usec).max(1);
        let busy = u128::from(busy_millicores);
        let waiting = busy * u128::from(waited.min(window)) / u128::from(window);
        u32::try_from(busy + waiting).unwrap_or(u32::MAX)
    }

    /// The working set admission counts: `memory_working_set_bytes` less the active file pages
    /// beyond `file_share_permille` thousandths of `mem_capacity_bytes`, which are page
    /// cache and not demand. Saturates at 0.
    #[must_use]
    pub fn admission_working_set(&self, mem_capacity_bytes: u64, file_share_permille: u32) -> u64 {
        let share = u128::from(mem_capacity_bytes) * u128::from(file_share_permille) / 1000;
        let excess = u128::from(self.memory_active_file_bytes).saturating_sub(share);
        let excess = u64::try_from(excess).unwrap_or(u64::MAX);
        self.memory_working_set_bytes.saturating_sub(excess)
    }

    /// Whether this reading is older than [`STALE_WINDOWS`] windows of `window_usec` at
    /// `now_mono_usec` on the same clock. A reading from the future is not stale.
    #[must_use]
    pub fn is_stale(&self, window_usec: u64, now_mono_usec: u64) -> bool {
        let limit = window_usec.saturating_mul(STALE_WINDOWS);
        now_mono_usec.saturating_sub(self.mono_usec) > limit
    }
}

/// What one lease used during one minute of its own life.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LeaseMinute {
    /// The lease.
    pub lease: LeaseId,
    /// The minute since the lease's own start, from 0.
    pub minute: u32,
    /// Mean cores over the minute, in millicores.
    pub cpu_mean_millis: u32,
    /// The busiest single sampling window of the minute, in millicores.
    pub cpu_peak_window_millis: u32,
    /// The largest working set seen in the minute, in bytes.
    pub ws_max_bytes: u64,
}

/// When a running lease started, on the agent's monotonic clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LeaseClock {
    /// The lease.
    pub lease: LeaseId,
    /// The agent's monotonic clock, in microseconds, at the lease's actual start.
    pub started_mono_usec: u64,
}

/// One minute of a [`Curve`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MinutePoint {
    /// Cores, in millicores.
    pub cores_milli: u32,
    /// Working set, in bytes.
    pub working_set_bytes: u64,
}

/// A curve is longer than [`MAX_CURVE_POINTS`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Error)]
#[error("a curve holds at most {MAX_CURVE_POINTS} points, got {len}")]
pub struct CurveTooLong {
    /// The number of points given.
    pub len: usize,
}

/// The learned load of an action key by minute since its start.
///
/// Point `i` is minute `i`; the last point stands for every later minute, so a run that
/// outlives the curve is charged the last point. At most [`MAX_CURVE_POINTS`] points.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Curve {
    points: Vec<MinutePoint>,
    runs: u16,
    cores_known: bool,
}

impl Curve {
    /// A curve of `points`, fitted from `runs` runs.
    ///
    /// # Errors
    /// [`CurveTooLong`] when there are more than [`MAX_CURVE_POINTS`] points.
    pub fn new(points: Vec<MinutePoint>, runs: u16) -> Result<Self, CurveTooLong> {
        if points.len() > MAX_CURVE_POINTS {
            return Err(CurveTooLong { len: points.len() });
        }
        Ok(Self {
            points,
            runs,
            cores_known: true,
        })
    }

    /// A curve of `points` whose cores are unknown: only the working sets are learned, and
    /// the cores of every point are to be ignored (the caller charges the request's own).
    ///
    /// # Errors
    /// [`CurveTooLong`] when there are more than [`MAX_CURVE_POINTS`] points.
    pub fn memory_only(points: Vec<MinutePoint>, runs: u16) -> Result<Self, CurveTooLong> {
        Self::new(points, runs).map(|c| Self {
            cores_known: false,
            ..c
        })
    }

    /// Whether the cores of the points were learned; false for a [`Curve::memory_only`].
    #[must_use]
    pub const fn cores_known(&self) -> bool {
        self.cores_known
    }

    /// The points, minute 0 first.
    #[must_use]
    pub fn points(&self) -> &[MinutePoint] {
        &self.points
    }

    /// How many runs the curve was fitted from.
    #[must_use]
    pub const fn runs(&self) -> u16 {
        self.runs
    }

    /// The point for `minute`, the last point for a minute past the end; `None` for a
    /// curve with no points.
    #[must_use]
    pub fn at(&self, minute: u32) -> Option<MinutePoint> {
        self.remaining(minute).first().copied()
    }

    /// The points from `minute` on; for a minute past the end, just the last point,
    /// which stands for all later minutes.
    fn remaining(&self, minute: u32) -> &[MinutePoint] {
        let last = self.points.len().saturating_sub(1);
        let from = usize::try_from(minute).map_or(last, |m| m.min(last));
        &self.points[from..]
    }

    /// The most cores, in millicores, the curve asks for from `minute` on; 0 for a curve
    /// with no points.
    #[must_use]
    pub fn remaining_max_cores(&self, minute: u32) -> u32 {
        self.remaining(minute)
            .iter()
            .map(|p| p.cores_milli)
            .max()
            .unwrap_or(0)
    }

    /// The largest working set, in bytes, the curve asks for from `minute` on; 0 for a
    /// curve with no points.
    #[must_use]
    pub fn remaining_max_ws(&self, minute: u32) -> u64 {
        self.remaining(minute)
            .iter()
            .map(|p| p.working_set_bytes)
            .max()
            .unwrap_or(0)
    }
}

/// Where admission finds the learned curve of an action key.
pub trait CurveSource {
    /// The curve for `key`, or `None` when the key has none (cold, too few runs, or
    /// demoted): the caller charges it flat.
    fn curve(&self, key: &WorkKey) -> Option<Curve>;

    /// The P90 of the wall minutes the runs of `key` lasted, rounded up, or `None` when
    /// the key's life is not known. Only an operator who has turned on ending a new
    /// lease's charge at its expected life reads it; a source that does not know it keeps
    /// the default.
    fn wall_minutes_p90(&self, _key: &WorkKey) -> Option<u32> {
        None
    }
}

/// A [`CurveSource`] that knows no curve: every key is charged flat.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NoCurves;

impl CurveSource for NoCurves {
    fn curve(&self, _key: &WorkKey) -> Option<Curve> {
        None
    }
}

/// How a run ended, as far as the per-minute store cares: it decides which of the run's
/// minutes are learned from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunEnd {
    /// The run ended on its own.
    Clean,
    /// The run was killed at its memory limit.
    KilledAtLimit,
    /// The run was cancelled.
    Cancelled,
    /// The run was requeued.
    Requeued,
    /// The run was killed by the node's pressure backstop.
    BackstopKilled,
}

impl RunEnd {
    /// Whether the run's CPU minutes enter the key's ring: only a run that ended on its
    /// own, since any other end truncates it and would bias the curve low.
    #[must_use]
    pub const fn enters_cpu(&self) -> bool {
        matches!(self, Self::Clean)
    }

    /// Whether the run's memory minutes enter the key's memory column: a clean run and
    /// one killed at its limit, whose peak is real.
    #[must_use]
    pub const fn enters_memory(&self) -> bool {
        matches!(self, Self::Clean | Self::KilledAtLimit)
    }
}

/// What the per-minute store asks the scheduler about a lease: which action key it ran
/// and how its run ended.
pub trait KeySource {
    /// The key of `lease`, or `None` when the scheduler does not know the lease.
    fn key_of(&self, lease: &LeaseId) -> Option<WorkKey>;

    /// How the run of `lease` ended, or `None` while it runs or when it is unknown.
    fn run_end(&self, lease: &LeaseId) -> Option<RunEnd>;
}

/// A [`KeySource`] that knows no lease.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NoKeys;

impl KeySource for NoKeys {
    fn key_of(&self, _lease: &LeaseId) -> Option<WorkKey> {
        None
    }

    fn run_end(&self, _lease: &LeaseId) -> Option<RunEnd> {
        None
    }
}

#[cfg(test)]
mod tests {

    use super::*;

    fn load(cpu: u64, mono: u64) -> NodeLoad {
        NodeLoad {
            seq: 1,
            cpu_usage_usec: cpu,
            mono_usec: mono,
            ..NodeLoad::default()
        }
    }

    fn later(mut n: NodeLoad) -> NodeLoad {
        n.seq += 1;
        n
    }

    fn pt(cores_milli: u32, working_set_bytes: u64) -> MinutePoint {
        MinutePoint {
            cores_milli,
            working_set_bytes,
        }
    }

    fn curve(points: &[(u32, u64)]) -> Curve {
        let points = points.iter().map(|&(c, w)| pt(c, w)).collect();
        Curve::new(points, 5).unwrap()
    }

    /// Catches: a memory-only curve claiming known cores, a plain curve claiming unknown
    /// ones, and the points, runs or length limit not carried over.
    #[test]
    fn a_memory_only_curve_says_its_cores_are_unknown() {
        let points = vec![pt(0, 5), pt(0, 6)];
        let full = Curve::new(points.clone(), 4).unwrap();
        let mem = Curve::memory_only(points.clone(), 4).unwrap();
        assert!(full.cores_known());
        assert!(!mem.cores_known());
        assert_eq!((mem.points(), mem.runs()), (points.as_slice(), 4));
        assert_ne!(full, mem);
        let over = vec![MinutePoint::default(); MAX_CURVE_POINTS + 1];
        assert!(Curve::memory_only(over, 4).is_err());
    }

    #[test]
    fn a_normal_window_gives_millicores() {
        // 15 cpu-seconds in 10 seconds is 1.5 cores.
        let a = load(1_000_000, 5_000_000);
        let b = load(16_000_000, 15_000_000);
        assert_eq!(later(b).busy_millicores_since(&a), Some(1500));
        // Rounds down.
        assert_eq!(
            later(load(1, 3)).busy_millicores_since(&load(0, 0)),
            Some(333)
        );
    }

    fn pressed(cpu: u64, mono: u64, pressure: u64) -> NodeLoad {
        NodeLoad {
            cpu_pressure_some_total_usec: pressure,
            ..load(cpu, mono)
        }
    }

    /// The demand of the window from `earlier` to `now`, with the busy cores that pair gives.
    fn demand(now: &NodeLoad, earlier: &NodeLoad) -> u32 {
        let busy = now.busy_millicores_since(earlier).expect("a window");
        now.demand_millicores_since(earlier, busy)
    }

    /// Asserts the demand of a window is the busy cores plus the busy cores times the share of
    /// the window with a task waiting: 87 cores busy with a task waiting all the window is
    /// 174 cores, more than an 88-core host has; half the window is 130.5; none is 87. Catches
    /// a demand that stays at busy cores (which cannot see a host past its cores) and a share
    /// taken over the wrong figure.
    #[test]
    fn the_demand_is_the_busy_cores_and_the_share_that_waited() {
        let a = pressed(0, 10_000_000, 1_000);
        let busy = |pressure| later(pressed(870_000_000, 20_000_000, pressure));
        assert_eq!(busy(1_000).busy_millicores_since(&a), Some(87_000));
        assert_eq!(demand(&busy(1_000), &a), 87_000);
        assert_eq!(demand(&busy(5_001_000), &a), 130_500);
        assert_eq!(demand(&busy(10_001_000), &a), 174_000);
        // Rounds down: 3,333,333 of 10,000,000 us waited is 28,999.99 m; 1 m busy adds 0.
        assert_eq!(demand(&busy(3_334_333), &a), 115_999);
        assert_eq!(
            demand(&later(pressed(10_000, 20_000_000, 10_000_000)), &a),
            1
        );
    }

    /// Asserts the boundary and failure cases of the share: a pressure counter that moved more
    /// than the window counts the whole window and no more; one that is 0 in either reading
    /// (not measured, though the other has the count since boot) or went back adds nothing;
    /// the sum saturates; and an empty window divides by nothing. Catches a counter since
    /// boot read as one window's pressure, a share above 1, and an overflow.
    #[test]
    fn a_pressure_not_measured_or_going_back_adds_nothing() {
        let a = pressed(0, 10_000_000, 1_000);
        let busy = |pressure| later(pressed(870_000_000, 20_000_000, pressure));
        assert_eq!(demand(&busy(99_000_000), &a), 174_000);
        assert_eq!(demand(&busy(0), &a), 87_000);
        assert_eq!(demand(&busy(999), &a), 87_000);
        let unmeasured = pressed(0, 10_000_000, 0);
        assert_eq!(demand(&busy(9_000_000_000), &unmeasured), 87_000);
        let most = later(pressed(u64::MAX, 10_000_001, u64::MAX));
        assert_eq!(demand(&most, &a), u32::MAX);
        assert_eq!(
            a.demand_millicores_since(&a, 5),
            5,
            "an empty window adds nothing"
        );
    }

    #[test]
    fn a_counter_going_backwards_or_an_empty_window_is_none() {
        let a = load(10_000, 10_000);
        assert_eq!(later(load(9_999, 20_000)).busy_millicores_since(&a), None);
        assert_eq!(later(load(20_000, 9_999)).busy_millicores_since(&a), None);
        assert_eq!(later(load(20_000, 10_000)).busy_millicores_since(&a), None);
        assert_eq!(later(a.clone()).busy_millicores_since(&a), None);
    }

    #[test]
    fn no_cpu_in_a_window_is_zero_cores() {
        assert_eq!(
            later(load(7, 20)).busy_millicores_since(&load(7, 10)),
            Some(0)
        );
    }

    #[test]
    fn u64_edges_do_not_overflow_and_saturate() {
        let zero = load(0, 0);
        assert_eq!(
            later(load(u64::MAX, u64::MAX)).busy_millicores_since(&zero),
            Some(1000)
        );
        assert_eq!(
            later(load(u64::MAX, 1)).busy_millicores_since(&zero),
            Some(u32::MAX)
        );
        assert_eq!(
            later(load(u64::MAX, u64::MAX))
                .busy_millicores_since(&load(u64::MAX - 1, u64::MAX - 1)),
            Some(1000)
        );
    }

    #[test]
    fn a_reading_whose_seq_does_not_increase_is_none() {
        let a = load(0, 0);
        let b = load(1_000, 1_000);
        assert_eq!(b.busy_millicores_since(&a), None);
        let mut older = b.clone();
        older.seq = 0;
        assert_eq!(older.busy_millicores_since(&a), None);
        let mut next = b;
        next.seq = 2;
        assert_eq!(next.busy_millicores_since(&a), Some(1000));
    }

    fn with_file(memory_working_set_bytes: u64, memory_active_file_bytes: u64) -> NodeLoad {
        NodeLoad {
            memory_working_set_bytes,
            memory_active_file_bytes,
            ..NodeLoad::default()
        }
    }

    #[test]
    fn active_file_up_to_its_share_is_counted_in_full() {
        // Share is 25% of 1000 = 250.
        assert_eq!(with_file(800, 0).admission_working_set(1000, 250), 800);
        assert_eq!(with_file(800, 249).admission_working_set(1000, 250), 800);
        assert_eq!(with_file(800, 250).admission_working_set(1000, 250), 800);
    }

    #[test]
    fn active_file_beyond_its_share_is_taken_off() {
        assert_eq!(with_file(800, 251).admission_working_set(1000, 250), 799);
        assert_eq!(with_file(800, 600).admission_working_set(1000, 250), 450);
        // A zero share removes all of it; a zero capacity too.
        assert_eq!(with_file(800, 600).admission_working_set(1000, 0), 200);
        assert_eq!(with_file(800, 600).admission_working_set(0, 250), 200);
    }

    #[test]
    fn the_admission_working_set_saturates() {
        // The excess is larger than the working set.
        assert_eq!(with_file(100, 900).admission_working_set(1000, 250), 0);
        // Extremes do not overflow.
        assert_eq!(
            with_file(u64::MAX, u64::MAX).admission_working_set(u64::MAX, 1000),
            u64::MAX
        );
        assert_eq!(with_file(u64::MAX, u64::MAX).admission_working_set(0, 0), 0);
        assert_eq!(
            with_file(u64::MAX, u64::MAX).admission_working_set(u64::MAX, u32::MAX),
            u64::MAX
        );
    }

    #[test]
    fn stale_after_three_windows_not_at_three() {
        let r = load(0, 1_000);
        assert!(!r.is_stale(100, 1_000));
        assert!(!r.is_stale(100, 1_300));
        assert!(r.is_stale(100, 1_301));
        assert!(!r.is_stale(100, 500));
        assert!(!r.is_stale(u64::MAX, u64::MAX));
        assert!(!r.is_stale(0, 1_000));
        assert!(r.is_stale(0, 1_001));
    }

    #[test]
    fn a_curve_longer_than_the_bound_is_refused() {
        let full = vec![MinutePoint::default(); MAX_CURVE_POINTS];
        assert_eq!(
            Curve::new(full, 1).unwrap().points().len(),
            MAX_CURVE_POINTS
        );
        let over = vec![MinutePoint::default(); MAX_CURVE_POINTS + 1];
        let err = Curve::new(over, 1).unwrap_err();
        assert_eq!(err, CurveTooLong { len: 65 });
        assert_eq!(err.to_string(), "a curve holds at most 64 points, got 65");
    }

    #[test]
    fn at_clamps_past_the_end() {
        let c = curve(&[(100, 1), (900, 2), (300, 3)]);
        assert_eq!(c.runs(), 5);
        assert_eq!(c.at(0), Some(pt(100, 1)));
        assert_eq!(c.at(1), Some(pt(900, 2)));
        assert_eq!(c.at(2), Some(pt(300, 3)));
        assert_eq!(c.at(3), Some(pt(300, 3)));
        assert_eq!(c.at(u32::MAX), Some(pt(300, 3)));
    }

    #[test]
    fn remaining_max_is_taken_from_the_minute_on() {
        let c = curve(&[(100, 50), (900, 20), (300, 40), (200, 10)]);
        assert_eq!(c.remaining_max_cores(0), 900);
        assert_eq!(c.remaining_max_ws(0), 50);
        assert_eq!(c.remaining_max_cores(1), 900);
        assert_eq!(c.remaining_max_ws(1), 40);
        assert_eq!(c.remaining_max_cores(2), 300);
        assert_eq!(c.remaining_max_ws(2), 40);
        assert_eq!(c.remaining_max_cores(3), 200);
        assert_eq!(c.remaining_max_cores(1_000), 200);
        assert_eq!(c.remaining_max_ws(u32::MAX), 10);
    }

    #[test]
    fn an_empty_curve_has_no_point_and_no_demand() {
        let c = Curve::new(Vec::new(), 0).unwrap();
        assert_eq!(c.at(0), None);
        assert_eq!(c.at(u32::MAX), None);
        assert_eq!(c.remaining_max_cores(0), 0);
        assert_eq!(c.remaining_max_ws(7), 0);
    }

    #[test]
    fn no_curves_knows_no_key() {
        let key = WorkKey {
            class: "c".to_owned(),
            dedup: "d".to_owned(),
        };
        assert_eq!(NoCurves.curve(&key), None);
        assert_eq!(NoCurves.wall_minutes_p90(&key), None, "no life by default");
    }

    #[test]
    fn a_source_can_hand_out_a_curve() {
        struct One(Curve);
        impl CurveSource for One {
            fn curve(&self, key: &WorkKey) -> Option<Curve> {
                (key.class == "hit").then(|| self.0.clone())
            }
        }
        let source = One(curve(&[(1, 1)]));
        let key = |class: &str| WorkKey {
            class: class.to_owned(),
            dedup: String::new(),
        };
        assert!(source.curve(&key("hit")).is_some());
        assert!(source.curve(&key("miss")).is_none());
    }

    /// Catches: a hash that is not the stated FNV-1a (the value is stored with the lease and
    /// must not change between releases), or one that cannot tell where the class ends.
    #[test]
    fn a_key_hash_is_fnv_1a_of_class_separator_dedup() {
        let key = |class: &str, dedup: &str| WorkKey {
            class: class.to_owned(),
            dedup: dedup.to_owned(),
        };
        assert_eq!(
            key_hash(&key("", "")),
            0xaf64_724c_8602_eb6e,
            "separator only"
        );
        assert_eq!(key_hash(&key("a", "")), 0x089b_c907_b544_c769);
        assert_eq!(key_hash(&key("class", "dedup")), 0x1a07_e552_8c45_0fb8);
        assert_ne!(key_hash(&key("ab", "c")), key_hash(&key("a", "bc")));
    }

    #[test]
    fn a_lease_cost_compares_by_every_field() {
        let c = LeaseCost {
            cpu_millis: 1,
            memory_bytes: 2,
            limit_bytes: 3,
            cold: false,
            retry: false,
            key_hash: 4,
        };
        assert_eq!(c, LeaseCost { ..c });
        assert_ne!(c, LeaseCost { cpu_millis: 9, ..c });
        assert_ne!(
            c,
            LeaseCost {
                memory_bytes: 9,
                ..c
            }
        );
        assert_ne!(
            c,
            LeaseCost {
                limit_bytes: 9,
                ..c
            }
        );
        assert_ne!(c, LeaseCost { cold: true, ..c });
        assert_ne!(c, LeaseCost { retry: true, ..c });
        assert_ne!(c, LeaseCost { key_hash: 9, ..c });
        assert!(!LeaseCost::default().retry);
        assert_eq!(LeaseCost::default().cpu_millis, 0);
    }

    #[test]
    fn records_compare_by_value() {
        let lease = LeaseId::new(1, 2);
        let m = LeaseMinute {
            lease,
            minute: 3,
            cpu_mean_millis: 4,
            cpu_peak_window_millis: 5,
            ws_max_bytes: 6,
        };
        let other = LeaseMinute { minute: 4, ..m };
        assert_eq!(m, LeaseMinute { ..m });
        assert_ne!(m, other);
        let c = LeaseClock {
            lease,
            started_mono_usec: 9,
        };
        assert_ne!(
            c,
            LeaseClock {
                started_mono_usec: 10,
                ..c
            }
        );
    }

    #[test]
    fn only_a_clean_run_enters_cpu_and_a_clean_or_limit_kill_enters_memory() {
        let cases = [
            (RunEnd::Clean, true, true),
            (RunEnd::KilledAtLimit, false, true),
            (RunEnd::Cancelled, false, false),
            (RunEnd::Requeued, false, false),
            (RunEnd::BackstopKilled, false, false),
        ];
        for (end, cpu, memory) in cases {
            assert_eq!(end.enters_cpu(), cpu, "{end:?}");
            assert_eq!(end.enters_memory(), memory, "{end:?}");
        }
    }

    #[test]
    fn no_keys_knows_no_lease() {
        let lease = LeaseId::new(1, 1);
        assert_eq!(NoKeys.key_of(&lease), None);
        assert_eq!(NoKeys.run_end(&lease), None);
    }

    #[test]
    fn a_key_source_can_answer() {
        struct One;
        impl KeySource for One {
            fn key_of(&self, lease: &LeaseId) -> Option<WorkKey> {
                (lease.seq == 1).then(|| WorkKey {
                    class: "c".to_owned(),
                    dedup: "d".to_owned(),
                })
            }
            fn run_end(&self, lease: &LeaseId) -> Option<RunEnd> {
                (lease.seq == 1).then_some(RunEnd::Clean)
            }
        }
        assert!(One.key_of(&LeaseId::new(1, 1)).is_some());
        assert_eq!(One.run_end(&LeaseId::new(1, 1)), Some(RunEnd::Clean));
        assert!(One.key_of(&LeaseId::new(1, 2)).is_none());
        assert_eq!(One.run_end(&LeaseId::new(1, 2)), None);
    }
}
