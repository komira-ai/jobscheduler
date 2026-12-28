# =============================================================================
# series.mojo: a job's memory and CPU over its run, as its host reports them in
# the job's result: `MemorySeries`, `CpuSeries`, and the two counters of a job's
# usage, `CpuPeak` and `CpuThrottle`.
#
# The port of crates/js-agent-wire/src/per_job_memory_series.rs and of the
# CPU-series part of crates/js-agent-wire/src/per_job.rs (`CpuPeak`,
# `CpuSeries`, `CpuThrottle`), plus `CpuThrottle::throttled_permille` of
# sizing.rs.
#
# A series decodes only when well formed (a granularity that is a power of two
# and at most 128 points): `from_json` raises a `DecodeError` otherwise, which
# the reader of a `JobResult` takes as the series being absent (Rust's
# `try_from = "..."` with the lenient reader of `log_sink`).
# =============================================================================

from json import JsonValue

from .codec import (
    DecodeError,
    begin_array,
    begin_object,
    def_bool,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    put_bool,
    put_u32s,
    put_u64,
    read_u16,
    read_u32s,
    req_items,
    req_u32,
    req_u64,
    req_value,
    write_u64,
)

# The most points a `MemorySeries` holds.
comptime MEMORY_SERIES_MAX_POINTS: Int = 128

# The bytes of one unit of a `MemorySeries` point: one MiB.
comptime MEMORY_SERIES_BYTES_PER_POINT: UInt64 = 1 << 20

# The most points a `CpuSeries` holds.
comptime CPU_SERIES_MAX_POINTS: Int = 128

# The points of a `CpuSeries` in one core: a point is in sixteenths of a core.
comptime CPU_SERIES_POINTS_PER_CORE: UInt64 = 16


def _is_power_of_two(value: UInt32) -> Bool:
    """Whether `value` is 1, 2, 4, 8 and so on (zero is not)."""
    return value != 0 and (value & (value - 1)) == 0


def _check_shape(granularity_secs: UInt32, points: Int) raises DecodeError:
    """The checks both series share: a power-of-two granularity and at most
    128 points."""
    if not _is_power_of_two(granularity_secs):
        raise DecodeError(String("granularity_secs ") + String(granularity_secs) + " is not a power of two")
    if points > MEMORY_SERIES_MAX_POINTS:
        raise DecodeError(String(points) + " points, more than " + String(MEMORY_SERIES_MAX_POINTS))


struct MemorySeries(Copyable, Equatable, Movable):
    """A job's non-file memory over its run: at most `MEMORY_SERIES_MAX_POINTS`
    points, each the most the job's group held over `granularity_secs` seconds
    of its run, in order from its start, in MiB rounded up
    (`MEMORY_SERIES_BYTES_PER_POINT`).

    The series starts at one second a point. Each time a run outlasts its
    points, neighbouring points are combined in pairs by their maximum and the
    granularity doubles. It decodes only when well formed: `granularity_secs` a
    power of two and at most `MEMORY_SERIES_MAX_POINTS` points."""

    # The seconds each point covers: 1, 2, 4, 8 and so on.
    var granularity_secs: UInt32
    # The most non-file memory of each span of the run, in MiB rounded up.
    var points: List[UInt32]
    # The job's run as the agent measured it, in microseconds of its monotonic
    # clock.
    var run_usec: UInt64
    # Whether the series misses the start of the run. Left out when false.
    var partial: Bool
    # Whether each point counts the job's pages in swap as well. Left out when
    # false.
    var counts_swap: Bool

    def __init__(
        out self,
        granularity_secs: UInt32,
        var points: List[UInt32],
        run_usec: UInt64,
        partial: Bool = False,
        counts_swap: Bool = False,
    ):
        self.granularity_secs = granularity_secs
        self.points = points^
        self.run_usec = run_usec
        self.partial = partial
        self.counts_swap = counts_swap

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a series; raises when it is not well formed."""
        expect_object(v, "MemorySeries")
        var granularity_secs = req_u32(v, "granularity_secs")
        var points = read_u32s(req_value(v, "points"), "points")
        var run_usec = req_u64(v, "run_usec")
        var partial = def_bool(v, "partial")
        var counts_swap = def_bool(v, "counts_swap")
        _check_shape(granularity_secs, len(points))
        return Self(granularity_secs, points^, run_usec, partial, counts_swap)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the series; `partial` and `counts_swap` only when true."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "granularity_secs", UInt64(self.granularity_secs))
        put_u32s(buf, sep, "points", self.points)
        put_u64(buf, sep, "run_usec", self.run_usec)
        if self.partial:
            put_bool(buf, sep, "partial", True)
        if self.counts_swap:
            put_bool(buf, sep, "counts_swap", True)
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.granularity_secs == other.granularity_secs
            and self.points == other.points
            and self.run_usec == other.run_usec
            and self.partial == other.partial
            and self.counts_swap == other.counts_swap
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct CpuPeak(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """The most CPU a job's group used over any window of `window_usec` of its
    run, in millicores: the largest `(usage_usec[i+k] - usage_usec[i]) * 1000 /
    elapsed` over the agent's one-second samples of `cpu.stat`, with a
    five-second window. A run shorter than the window reports its whole-run
    mean, with the window its wall time."""

    # The peak, in millicores (1000 is one CPU busy for the whole window).
    var millicores: UInt64
    # The window it was measured over, in microseconds.
    var window_usec: UInt64

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a peak; both members are required."""
        expect_object(v, "CpuPeak")
        return Self(req_u64(v, "millicores"), req_u64(v, "window_usec"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the peak."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "millicores", self.millicores)
        put_u64(buf, sep, "window_usec", self.window_usec)
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return self.millicores == other.millicores and self.window_usec == other.window_usec

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CpuSeries(Copyable, Equatable, Movable):
    """A job's CPU over its run: at most `CPU_SERIES_MAX_POINTS` points, each
    the mean CPU of the job's group over `granularity_secs` seconds of its run,
    in order from its start.

    The series starts at one second a point. Each time a run outlasts its
    points, neighbouring points are combined in pairs by their mean and the
    granularity doubles. The last point covers what is left of the run after
    the others. It decodes only when well formed: `granularity_secs` a power of
    two and at most `CPU_SERIES_MAX_POINTS` points."""

    # The seconds each point covers: 1, 2, 4, 8 and so on.
    var granularity_secs: UInt32
    # The mean CPU of each span of the run, in sixteenths of a core
    # (`CPU_SERIES_POINTS_PER_CORE`).
    var points: List[UInt16]
    # The job's run as the agent measured it, in microseconds of its monotonic
    # clock.
    var run_usec: UInt64
    # Whether the series misses the start of the run. Left out when false.
    var partial: Bool

    def __init__(
        out self,
        granularity_secs: UInt32,
        var points: List[UInt16],
        run_usec: UInt64,
        partial: Bool = False,
    ):
        self.granularity_secs = granularity_secs
        self.points = points^
        self.run_usec = run_usec
        self.partial = partial

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a series; raises when it is not well formed."""
        expect_object(v, "CpuSeries")
        var granularity_secs = req_u32(v, "granularity_secs")
        var points = List[UInt16]()
        for x in req_items(v, "points"):
            points.append(read_u16(x, "points"))
        var run_usec = req_u64(v, "run_usec")
        var partial = def_bool(v, "partial")
        _check_shape(granularity_secs, len(points))
        return Self(granularity_secs, points^, run_usec, partial)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the series; `partial` only when true."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "granularity_secs", UInt64(self.granularity_secs))
        member(buf, sep, "points")
        var inner = begin_array(buf)
        for p in self.points:
            item(buf, inner)
            write_u64(buf, UInt64(p))
        end_array(buf)
        put_u64(buf, sep, "run_usec", self.run_usec)
        if self.partial:
            put_bool(buf, sep, "partial", True)
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.granularity_secs == other.granularity_secs
            and self.points == other.points
            and self.run_usec == other.run_usec
            and self.partial == other.partial
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct CpuThrottle(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """The CPU throttle counters of a job's group: `nr_periods` and
    `nr_throttled` of its `cpu.stat` when it ended. `periods` 0 means the group
    had no `cpu.max`."""

    # The scheduling periods the group lived through (`nr_periods`).
    var periods: UInt64
    # The periods among them in which the group was throttled
    # (`nr_throttled`).
    var throttled_periods: UInt64

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the counters; both members are required."""
        expect_object(v, "CpuThrottle")
        return Self(req_u64(v, "periods"), req_u64(v, "throttled_periods"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the counters."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "periods", self.periods)
        put_u64(buf, sep, "throttled_periods", self.throttled_periods)
        end_object(buf)

    def throttled_permille(self) -> UInt64:
        """The throttled share of the periods, in thousandths; 0 for a group
        with no period (no `cpu.max`)."""
        var periods = self.periods
        if periods < 1:
            periods = 1
        var share = UInt128(self.throttled_periods) * 1000 // UInt128(periods)
        if share > UInt128(UInt64.MAX):
            return UInt64.MAX
        return UInt64(share)

    def __eq__(self, other: Self) -> Bool:
        return self.periods == other.periods and self.throttled_periods == other.throttled_periods

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
