# =============================================================================
# usage.mojo: measured and predicted load: the types a node reports about
# itself, the per-minute record of one lease, and the learned cost curve of an
# action key.
#
# The port of `js_types::sched::usage` (crates/js-types/src/sched/usage.rs).
# These are plain values with pure arithmetic. Collection fills them (an agent
# samples its cgroups and sends them in its heartbeat), and admission reads
# them; neither lives here.
#
# `LeaseCost` is declared in `work.mojo` (the Rust `LeaseGrant` holds one and
# `usage` holds a `WorkKey`); it is imported here, so `js_types.sched.usage`
# still names it.
#
# `CurveSource` and `KeySource` are traits; `wall_minutes_p90` has the Rust
# default (no life known). `key_hash` is FNV-1a written here, as the Rust code
# writes it. `Curve` keeps its fields private (`_points`, `_runs`,
# `_cores_known`): build one with `Curve.new` or `Curve.memory_only`, which
# refuse more than `MAX_CURVE_POINTS` points.
# =============================================================================

from .lease import LeaseId
from .work import LeaseCost, WorkKey

# A signal older than this many windows is stale.
comptime STALE_WINDOWS: UInt64 = 3

# The most points a `Curve` holds: minutes 0 to 63 since the lease's start.
comptime MAX_CURVE_POINTS: Int = 64

# The 64-bit FNV-1a offset basis.
comptime _FNV_OFFSET: UInt64 = 0xCBF29CE484222325

# The 64-bit FNV-1a prime.
comptime _FNV_PRIME: UInt64 = 0x00000100000001B3

# The byte between a key's class and its dedup text; it is not valid UTF-8, so
# no pair of keys feeds the same bytes.
comptime _KEY_SEPARATOR: UInt64 = 0xFF


def key_hash(key: WorkKey) -> UInt64:
    """A fixed 64-bit hash of an action key: FNV-1a over the class, a
    separator byte and the dedup text. It is the same on every machine and in
    every release (it is stored in the lease's cost); two keys may share a
    value, so it counts same-key leases and never decides identity."""
    var h = _FNV_OFFSET
    for b in key.class_.as_bytes():
        h = (h ^ UInt64(b)) * _FNV_PRIME
    h = (h ^ _KEY_SEPARATOR) * _FNV_PRIME
    for b in key.dedup.as_bytes():
        h = (h ^ UInt64(b)) * _FNV_PRIME
    return h


@fieldwise_init
struct LeaseMinute(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What one lease used during one minute of its own life."""

    # The lease.
    var lease: LeaseId
    # The minute since the lease's own start, from 0.
    var minute: UInt32
    # Mean cores over the minute, in millicores.
    var cpu_mean_millis: UInt32
    # The busiest single sampling window of the minute, in millicores.
    var cpu_peak_window_millis: UInt32
    # The largest working set seen in the minute, in bytes.
    var ws_max_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.minute == other.minute
            and self.cpu_mean_millis == other.cpu_mean_millis
            and self.cpu_peak_window_millis == other.cpu_peak_window_millis
            and self.ws_max_bytes == other.ws_max_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct LeaseClock(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """When a running lease started, on the agent's monotonic clock."""

    # The lease.
    var lease: LeaseId
    # The agent's monotonic clock, in microseconds, at the lease's actual
    # start.
    var started_mono_usec: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.started_mono_usec == other.started_mono_usec
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct MinutePoint(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """One minute of a `Curve`."""

    # Cores, in millicores.
    var cores_milli: UInt32
    # Working set, in bytes.
    var working_set_bytes: UInt64

    @staticmethod
    def default() -> Self:
        """The point of no cores and no working set."""
        return Self(cores_milli=0, working_set_bytes=0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cores_milli == other.cores_milli
            and self.working_set_bytes == other.working_set_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct NodeLoad(Copyable, Movable, Equatable):
    """One reading of the node, taken by the agent: the whole host's CPU, its
    memory in use, and the leases."""

    # Counts readings within one agent process, one more for each. A reading
    # whose `seq` is not above the last accepted one is dropped; a new session
    # starts again.
    var seq: UInt64
    # The agent's monotonic clock, in microseconds, when the reading was
    # taken. The only time base used for windows.
    var mono_usec: UInt64
    # Cumulative CPU busy time of the whole host, in microseconds: every
    # process counts, the leases and everything else (the agent, the storage
    # service, the kernel). From an agent of an earlier release, which sends
    # no host counter, the actions cgroup's cumulative CPU time instead.
    var cpu_usage_usec: UInt64
    # Memory in use that cannot simply be dropped: the whole host's non-file
    # memory (its anonymous memory, the kernel memory the kernel cannot free
    # and its shared memory and tmpfs, no page cache or reclaimable slab) from
    # an agent that sends it; from one that does not, the actions cgroup's
    # `memory.current` minus its inactive file pages, clamped at 0 when the
    # inactive file is the larger.
    var memory_working_set_bytes: UInt64
    # The active file pages counted in `memory_working_set_bytes` (`active_file`
    # of the actions cgroup's `memory.stat`), in bytes; 0 with the whole host's
    # non-file memory, which counts none. Hot page cache; admission caps this
    # part.
    var memory_active_file_bytes: UInt64
    # The whole host's swap in use, in bytes (`SwapTotal - SwapFree` of
    # `/proc/meminfo`): the memory that left `memory_working_set_bytes` for
    # swap and is still held. A page in zswap counts here at its whole size
    # while its compressed copy counts in the non-file memory. 0 when not
    # measured (an agent that does not send it, a Mac's agent) and on a host
    # with none in use.
    var host_swap_used_bytes: UInt64
    # What the jobs hold, in bytes: the actions cgroup measured as a job's
    # memory series is (its non-file memory less its `zswap` plus its swap in
    # use), so a page in zswap counts once at its whole size and nothing
    # outside the jobs counts; the same measure as the jobs' memory capacity.
    # Empty when not measured (an agent that does not send it, one that could
    # not read the group's files, a Mac's agent), never a zero in its place.
    var jobs_memory_bytes: Optional[UInt64]
    # What the host holds outside the jobs, in bytes: the whole host's non-file
    # memory (the figure an agent sends as `memory_working_set_bytes`) less
    # what the actions cgroup holds of it (its non-file memory, the compressed
    # copies of its pages in zswap included, and its pages in the swap cache),
    # never below 0: the storage service, the agent, the system's services and
    # the kernel. A job's page in swap is in neither figure, so nothing of it
    # is taken off. A reading, not a margin. Empty when not measured (an agent
    # that does not send it, one that could not read the files, a Mac's
    # agent), never a zero in its place.
    var nonjob_memory_bytes: Optional[UInt64]
    # The leases that ran for the whole window since the previous reading, by
    # the agent's own start.
    var covered: List[LeaseId]
    # Whether the actions cgroup has a CPU limit.
    var actions_cpu_limited: Bool
    # Cumulative time the actions cgroup was throttled, in microseconds.
    # Telemetry only. A node whose agent does not send it (the lease server's
    # wire load) reads 0: not measured.
    var cpu_throttled_usec: UInt64
    # Cumulative `some` total of the whole host's CPU pressure
    # (`/proc/pressure/cpu`), in microseconds: how long some task of the host
    # waited for a CPU. Admission reads it in
    # `NodeLoad.demand_millicores_since`. 0 when not measured (an agent that
    # does not send it, a host without pressure accounting), which adds
    # nothing.
    var cpu_pressure_some_total_usec: UInt64
    # When each running lease started, on the agent's clock.
    var lease_clocks: List[LeaseClock]
    # Closed per-minute records of running leases, oldest first.
    var minutes: List[LeaseMinute]

    @staticmethod
    def default() -> Self:
        """The empty reading: every figure 0, nothing measured, no leases."""
        return Self(
            seq=0,
            mono_usec=0,
            cpu_usage_usec=0,
            memory_working_set_bytes=0,
            memory_active_file_bytes=0,
            host_swap_used_bytes=0,
            jobs_memory_bytes=Optional[UInt64](),
            nonjob_memory_bytes=Optional[UInt64](),
            covered=List[LeaseId](),
            actions_cpu_limited=False,
            cpu_throttled_usec=0,
            cpu_pressure_some_total_usec=0,
            lease_clocks=List[LeaseClock](),
            minutes=List[LeaseMinute](),
        )

    def busy_millicores_since(self, earlier: Self) -> Optional[UInt32]:
        """The cores busy between `earlier` and this reading, in millicores,
        rounded down and saturating at `UInt32.MAX`. Empty when `seq` does not
        increase, a counter or the clock went backwards, or the window is
        empty."""
        if self.seq <= earlier.seq:
            return Optional[UInt32]()
        if self.mono_usec < earlier.mono_usec:
            return Optional[UInt32]()
        var window = self.mono_usec - earlier.mono_usec
        if self.cpu_usage_usec < earlier.cpu_usage_usec:
            return Optional[UInt32]()
        var used = self.cpu_usage_usec - earlier.cpu_usage_usec
        if window == 0:
            return Optional[UInt32]()
        var milli = UInt128(used) * UInt128(1000) // UInt128(window)
        return Optional[UInt32](_clamp_u32(milli))

    def demand_millicores_since(
        self, earlier: Self, busy_millicores: UInt32
    ) -> UInt32:
        """The cores demanded between `earlier` and this reading, in
        millicores, given `busy_millicores`, the busy cores
        `NodeLoad.busy_millicores_since` gave for the same two readings: those
        busy cores plus the busy cores times the share of the window in which
        some task waited for a CPU (`cpu_pressure_some_total_usec`, at most the
        whole window). The kernel weighs each CPU's waiting time by the time it
        was not idle, so that product is at most the mean number of tasks that
        waited: the figure is a lower bound on the runnable tasks, and unlike
        busy cores it can exceed the host's cores. A window in which either
        reading has no pressure counter (0) or the counter went back adds
        nothing: it is `busy_millicores`. Saturates at `UInt32.MAX`."""
        var now = self.cpu_pressure_some_total_usec
        var then = earlier.cpu_pressure_some_total_usec
        var waited = UInt64(0)
        if now != 0 and then != 0:
            waited = _saturating_sub(now, then)
        # A window `busy_millicores_since` gave is not empty; 1 keeps any
        # other from dividing by 0.
        var window = _saturating_sub(self.mono_usec, earlier.mono_usec)
        if window < 1:
            window = 1
        var busy = UInt128(busy_millicores)
        var share = waited
        if window < share:
            share = window
        var waiting = busy * UInt128(share) // UInt128(window)
        return _clamp_u32(busy + waiting)

    def admission_working_set(
        self, mem_capacity_bytes: UInt64, file_share_permille: UInt32
    ) -> UInt64:
        """The working set admission counts: `memory_working_set_bytes` less
        the active file pages beyond `file_share_permille` thousandths of
        `mem_capacity_bytes`, which are page cache and not demand. Saturates
        at 0."""
        var share = (
            UInt128(mem_capacity_bytes)
            * UInt128(file_share_permille)
            // UInt128(1000)
        )
        var active = UInt128(self.memory_active_file_bytes)
        var excess = UInt64(0)
        if active > share:
            excess = (active - share).cast[DType.uint64]()
        return _saturating_sub(self.memory_working_set_bytes, excess)

    def is_stale(self, window_usec: UInt64, now_mono_usec: UInt64) -> Bool:
        """Whether this reading is older than `STALE_WINDOWS` windows of
        `window_usec` at `now_mono_usec` on the same clock. A reading from the
        future is not stale."""
        var limit = UInt64.MAX
        if window_usec <= UInt64.MAX // STALE_WINDOWS:
            limit = window_usec * STALE_WINDOWS
        return _saturating_sub(now_mono_usec, self.mono_usec) > limit

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq
            and self.mono_usec == other.mono_usec
            and self.cpu_usage_usec == other.cpu_usage_usec
            and self.memory_working_set_bytes == other.memory_working_set_bytes
            and self.memory_active_file_bytes == other.memory_active_file_bytes
            and self.host_swap_used_bytes == other.host_swap_used_bytes
            and self.jobs_memory_bytes == other.jobs_memory_bytes
            and self.nonjob_memory_bytes == other.nonjob_memory_bytes
            and self.covered == other.covered
            and self.actions_cpu_limited == other.actions_cpu_limited
            and self.cpu_throttled_usec == other.cpu_throttled_usec
            and self.cpu_pressure_some_total_usec
            == other.cpu_pressure_some_total_usec
            and self.lease_clocks == other.lease_clocks
            and self.minutes == other.minutes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    """`a - b`, 0 when `b` is the larger."""
    if a < b:
        return 0
    return a - b


def _clamp_u32(value: UInt128) -> UInt32:
    """`value`, or `UInt32.MAX` when it does not fit."""
    if value > UInt128(UInt32.MAX):
        return UInt32.MAX
    return value.cast[DType.uint32]()


@fieldwise_init
struct CurveTooLong(Copyable, Movable, Equatable, Writable):
    """A curve is longer than `MAX_CURVE_POINTS`."""

    # The number of points given.
    var len: Int

    def __eq__(self, other: Self) -> Bool:
        return self.len == other.len

    def __ne__(self, other: Self) -> Bool:
        return self.len != other.len

    def write_to(self, mut writer: Some[Writer]):
        """Writes `a curve holds at most 64 points, got <len>`."""
        writer.write(
            "a curve holds at most ",
            MAX_CURVE_POINTS,
            " points, got ",
            self.len,
        )


@fieldwise_init
struct Curve(Copyable, Movable, Equatable):
    """The learned load of an action key by minute since its start.

    Point `i` is minute `i`; the last point stands for every later minute, so
    a run that outlives the curve is charged the last point. At most
    `MAX_CURVE_POINTS` points."""

    var _points: List[MinutePoint]
    var _runs: UInt16
    var _cores_known: Bool

    @staticmethod
    def new(
        var points: List[MinutePoint], runs: UInt16
    ) raises CurveTooLong -> Self:
        """A curve of `points`, fitted from `runs` runs. Raises `CurveTooLong`
        when there are more than `MAX_CURVE_POINTS` points."""
        if len(points) > MAX_CURVE_POINTS:
            raise CurveTooLong(len=len(points))
        return Self(_points=points^, _runs=runs, _cores_known=True)

    @staticmethod
    def memory_only(
        var points: List[MinutePoint], runs: UInt16
    ) raises CurveTooLong -> Self:
        """A curve of `points` whose cores are unknown: only the working sets
        are learned, and the cores of every point are to be ignored (the
        caller charges the request's own). Raises `CurveTooLong` when there
        are more than `MAX_CURVE_POINTS` points."""
        var curve = Self.new(points^, runs)
        curve._cores_known = False
        return curve^

    def cores_known(self) -> Bool:
        """Whether the cores of the points were learned; false for a
        `Curve.memory_only`."""
        return self._cores_known

    def points(self) -> List[MinutePoint]:
        """The points, minute 0 first."""
        return self._points.copy()

    def runs(self) -> UInt16:
        """How many runs the curve was fitted from."""
        return self._runs

    def at(self, minute: UInt32) -> Optional[MinutePoint]:
        """The point for `minute`, the last point for a minute past the end;
        empty for a curve with no points."""
        if len(self._points) == 0:
            return Optional[MinutePoint]()
        return Optional[MinutePoint](self._points[self._from(minute)])

    def _from(self, minute: UInt32) -> Int:
        """The index of the first remaining point for `minute`: the minute
        itself, or the last point's index for a minute past the end (0 for a
        curve with no points)."""
        var last = 0
        if len(self._points) > 0:
            last = len(self._points) - 1
        var from_ = Int(minute)
        if from_ > last:
            from_ = last
        return from_

    def remaining_max_cores(self, minute: UInt32) -> UInt32:
        """The most cores, in millicores, the curve asks for from `minute` on;
        0 for a curve with no points."""
        var best = UInt32(0)
        for i in range(self._from(minute), len(self._points)):
            if self._points[i].cores_milli > best:
                best = self._points[i].cores_milli
        return best

    def remaining_max_ws(self, minute: UInt32) -> UInt64:
        """The largest working set, in bytes, the curve asks for from `minute`
        on; 0 for a curve with no points."""
        var best = UInt64(0)
        for i in range(self._from(minute), len(self._points)):
            if self._points[i].working_set_bytes > best:
                best = self._points[i].working_set_bytes
        return best

    def __eq__(self, other: Self) -> Bool:
        return (
            self._points == other._points
            and self._runs == other._runs
            and self._cores_known == other._cores_known
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait CurveSource:
    """Where admission finds the learned curve of an action key."""

    def curve(self, key: WorkKey) -> Optional[Curve]:
        """The curve for `key`, or empty when the key has none (cold, too few
        runs, or demoted): the caller charges it flat."""
        ...

    def wall_minutes_p90(self, key: WorkKey) -> Optional[UInt32]:
        """The P90 of the wall minutes the runs of `key` lasted, rounded up,
        or empty when the key's life is not known. Only an operator who has
        turned on ending a new lease's charge at its expected life reads it; a
        source that does not know it keeps this default."""
        return Optional[UInt32]()


struct NoCurves(ImplicitlyCopyable, Copyable, Movable, Equatable, CurveSource):
    """A `CurveSource` that knows no curve: every key is charged flat."""

    def __init__(out self):
        pass

    @staticmethod
    def default() -> Self:
        """The source that knows no curve."""
        return Self()

    def curve(self, key: WorkKey) -> Optional[Curve]:
        """Always empty."""
        return Optional[Curve]()

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False


@fieldwise_init
struct RunEnd(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a run ended, as far as the per-minute store cares: it decides which
    of the run's minutes are learned from."""

    var _v: UInt8

    # The run ended on its own.
    comptime Clean = RunEnd(_v=0)
    # The run was killed at its memory limit.
    comptime KilledAtLimit = RunEnd(_v=1)
    # The run was cancelled.
    comptime Cancelled = RunEnd(_v=2)
    # The run was requeued.
    comptime Requeued = RunEnd(_v=3)
    # The run was killed by the node's pressure backstop.
    comptime BackstopKilled = RunEnd(_v=4)

    def enters_cpu(self) -> Bool:
        """Whether the run's CPU minutes enter the key's ring: only a run that
        ended on its own, since any other end truncates it and would bias the
        curve low."""
        return self == Self.Clean

    def enters_memory(self) -> Bool:
        """Whether the run's memory minutes enter the key's memory column: a
        clean run and one killed at its limit, whose peak is real."""
        return self == Self.Clean or self == Self.KilledAtLimit

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self == Self.Clean:
            writer.write("Clean")
        elif self == Self.KilledAtLimit:
            writer.write("KilledAtLimit")
        elif self == Self.Cancelled:
            writer.write("Cancelled")
        elif self == Self.Requeued:
            writer.write("Requeued")
        else:
            writer.write("BackstopKilled")


trait KeySource:
    """What the per-minute store asks the scheduler about a lease: which
    action key it ran and how its run ended."""

    def key_of(self, lease: LeaseId) -> Optional[WorkKey]:
        """The key of `lease`, or empty when the scheduler does not know the
        lease."""
        ...

    def run_end(self, lease: LeaseId) -> Optional[RunEnd]:
        """How the run of `lease` ended, or empty while it runs or when it is
        unknown."""
        ...


struct NoKeys(ImplicitlyCopyable, Copyable, Movable, Equatable, KeySource):
    """A `KeySource` that knows no lease."""

    def __init__(out self):
        pass

    @staticmethod
    def default() -> Self:
        """The source that knows no lease."""
        return Self()

    def key_of(self, lease: LeaseId) -> Optional[WorkKey]:
        """Always empty."""
        return Optional[WorkKey]()

    def run_end(self, lease: LeaseId) -> Optional[RunEnd]:
        """Always empty."""
        return Optional[RunEnd]()

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False
