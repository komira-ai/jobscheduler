# =============================================================================
# run.mojo: the package's own input types: what the server tells the estimator
# about a finished run.
#
# The port of `crates/js-sizing/src/run.rs`.
#
# What the port does differently from Rust:
#
#   - The enums are structs with one byte and their variants as constants
#     (`Outcome.Success`).
#   - `Observed.memory` is `Optional[Discard]`: None is Rust's `Ok(())` (the
#     run entered the memory samples), a value is `Err(discard)`.
#   - `Bounds.default()` and `Hint()` are the Rust `Default` values.
# =============================================================================

from .units import GIB


struct Outcome(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How a run ended, as far as sizing cares."""

    var _v: UInt8

    # Exit 0.
    comptime Success = Outcome(0)
    # Killed at its own cgroup memory limit.
    comptime OwnLimitKill = Outcome(1)
    # Killed because the node was short of memory, not at a limit of its own:
    # its peak (and swap peak) up to the kill is a lower bound of what it
    # needs, a held sample.
    comptime NodePressureKill = Outcome(2)
    # Any other failure (an early compile error peaks low).
    comptime Failed = Outcome(3)
    # The worker or lease was lost.
    comptime Lost = Outcome(4)
    # Cancelled by the client.
    comptime Cancelled = Outcome(5)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Success")
        elif self._v == 1:
            writer.write("OwnLimitKill")
        elif self._v == 2:
            writer.write("NodePressureKill")
        elif self._v == 3:
            writer.write("Failed")
        elif self._v == 4:
            writer.write("Lost")
        else:
            writer.write("Cancelled")


@fieldwise_init
struct Run(Copyable, Equatable, Movable):
    """One finished attempt of an action."""

    var outcome: Outcome
    """How it ended."""
    var wall_us: UInt64
    """Wall time in microseconds."""
    var peak_memory_bytes: Optional[UInt64]
    """The whole-tree peak memory of the run on the key's basis, if it was
    measured (for a kill: the memory in use when it died)."""
    var booked_memory_bytes: UInt64
    """The memory it was booked at."""
    var raised_memory_bytes: Optional[UInt64]
    """For an own-limit kill: the booking the caller's ladder retries with."""
    var limit_hits: UInt64
    """How many times the run reached its booking, as the caller judges it (a
    host that holds a job at its booking can count `memory.events` `max`; the
    job service counts one for a run whose group's peak came within 5% of its
    booking without passing it); 0 when none or not measured. A success that
    reached it needed at least its booking, and its key books a step above the
    booking."""
    var swap_peak_bytes: UInt64
    """Swap the run peaked at, in bytes; 0 when none or not measured. A
    success that swapped, and a node-pressure kill, is a held sample of its
    peak plus this: the most it can have held at once."""
    var cpu_usage_us: UInt64
    """CPU time used (user plus system) in microseconds."""
    var cpu_peak_millis: Optional[UInt32]
    """The most CPU the run used over a short window of it (the job server's
    agent measures five seconds), in millicores, if measured. The run's CPU
    sample stays its mean (`cpu_usage_us` over `wall_us`); the peak is kept
    beside it, and a key whose recent peaks are far above the median of its
    means books them (a heavy tail). None and 0 are no peak."""
    var node_cpu_pressure_permille: Optional[UInt16]
    """The CPU contention the run met, in tenths of a percent, if known: the
    node's CPU pressure (`avg10`) when the run started, or the run's own wait
    for a CPU per unit of wall time."""
    var cpu_held: Bool
    """The run's CPU was held at a ceiling, so its mean CPU is a lower bound
    of what it would have used. Such a sample is kept only when it exceeds the
    key's current estimate, whatever the pressure."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.outcome == other.outcome
            and self.wall_us == other.wall_us
            and _same(self.peak_memory_bytes, other.peak_memory_bytes)
            and self.booked_memory_bytes == other.booked_memory_bytes
            and _same(self.raised_memory_bytes, other.raised_memory_bytes)
            and self.limit_hits == other.limit_hits
            and self.swap_peak_bytes == other.swap_peak_bytes
            and self.cpu_usage_us == other.cpu_usage_us
            and _same32(self.cpu_peak_millis, other.cpu_peak_millis)
            and _same16(
                self.node_cpu_pressure_permille,
                other.node_cpu_pressure_permille,
            )
            and self.cpu_held == other.cpu_held
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _same(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _same32(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _same16(a: Optional[UInt16], b: Optional[UInt16]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


@fieldwise_init
struct Bounds(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What the caller books by default and the bound it must stay under."""

    var default_memory: UInt64
    """What an action with no estimate books (today: 4 GiB)."""
    var host_memory: UInt64
    """The memory of the largest live node that matches the request. A booking
    at or above it would own the whole host, so the package's own sizes never
    reach it: key floors stay strictly below it and an estimate that would
    reach it is `Fallback.OverCap`. A client hint is the client's statement:
    the package does not clamp it, and a hint at or above this bound makes the
    estimate `OverCap` too, so the caller's existing over-capacity path
    decides."""
    var node_cpu_millis: UInt32
    """The most CPU any node offers, in millicores."""

    @staticmethod
    def default() -> Self:
        """4 GiB by default, a 64 GiB host and 64 cores."""
        return Self(4 * GIB, 64 * GIB, 64000)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.default_memory == other.default_memory
            and self.host_memory == other.host_memory
            and self.node_cpu_millis == other.node_cpu_millis
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Hint(Copyable, Equatable, Movable):
    """What the client asked for. The estimate never gives less."""

    var memory_bytes: Optional[UInt64]
    """Memory the client asked for, in bytes."""
    var cpu_millis: Optional[UInt32]
    """CPU the client asked for, in millicores."""

    def __init__(out self):
        """No hint: nothing asked for."""
        self.memory_bytes = None
        self.cpu_millis = None

    def __eq__(self, other: Self) -> Bool:
        return _same(self.memory_bytes, other.memory_bytes) and _same32(
            self.cpu_millis, other.cpu_millis
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Discard(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a run did not become a memory sample."""

    var _v: UInt8

    # A failed (not memory-killed), lost or cancelled run. A lost or cancelled
    # run with a measured peak gives its key a lower bound instead
    # (`Summary.memory_lower_bound`).
    comptime NotASample = Discard(0)
    # No measurement, or a wall time under one second (a node-pressure kill
    # counts whatever its wall time, and only needs a peak above 0).
    comptime Untrusted = Discard(1)
    # A success whose peak reaches the host's memory.
    comptime OverCap = Discard(2)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("NotASample")
        elif self._v == 1:
            writer.write("Untrusted")
        else:
            writer.write("OverCap")


struct CpuSample(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `Summaries.observe` did with a run's CPU measurement."""

    var _v: UInt8

    # Kept: the node's CPU pressure was known and below the threshold.
    comptime Kept = CpuSample(0)
    # Kept although the pressure was high or unknown or the run was held at a
    # CPU ceiling, because it exceeded the key's current estimate (a cold key's
    # estimate is its cold cost).
    comptime Raised = CpuSample(1)
    # Dropped: the pressure was high or unknown, or the run was held, and the
    # sample did not exceed the estimate.
    comptime Dropped = CpuSample(2)
    # Not a CPU measurement: not a success, a wall time under one second, or
    # no CPU time read.
    comptime Skipped = CpuSample(3)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def entered(self) -> Bool:
        """Whether the sample entered the key's CPU samples."""
        return self._v == 0 or self._v == 1

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Kept")
        elif self._v == 1:
            writer.write("Raised")
        elif self._v == 2:
            writer.write("Dropped")
        else:
            writer.write("Skipped")


@fieldwise_init
struct Observed(Copyable, Equatable, Movable):
    """What `Summaries.observe` did with a run."""

    var memory: Optional[Discard]
    """None when the run entered the memory samples (Rust's `Ok(())`),
    otherwise why it did not."""
    var cpu: CpuSample
    """What became of the run's CPU measurement."""

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.memory) != Bool(other.memory):
            return False
        if Bool(self.memory) and self.memory.value() != other.memory.value():
            return False
        return self.cpu == other.cpu

    def __ne__(self, other: Self) -> Bool:
        return not self == other
