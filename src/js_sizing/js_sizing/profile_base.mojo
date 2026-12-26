# =============================================================================
# profile_base.mojo: the types and constants of `profile`: the units, the run
# series, the self-check window, what a check found, a kept run, and the shapes
# the profile's statistics return. They sit in their own module so that
# `profile` stays under the length of a source file; `profile` imports every one
# of them and the package exports them from here.
#
# The port of the types of `crates/js-sizing/src/profile.rs`; see `profile` for
# what the port does differently from Rust.
# =============================================================================

from ._arith import U32_MAX, U64_MAX, max64, min64, sat_add, sat_mul, sat_sub
from .record import RecordReader, RecordWriter

# A profile slot is this many seconds of a run's age.
comptime SLOT_SECS: UInt32 = 2
# Slots of ages 0 to 128 s.
comptime START_SLOTS: Int = 64
# A profile keeps at most its class's last this many runs.
comptime MAX_RUNS: Int = 64
# A run's weight halves every 6 h of age, by its end.
comptime HALF_LIFE_MS: UInt64 = 21600000
# With fewer kept runs no run is scored: the checks have nothing to measure
# yet. The class books its curve from its first kept run all the same.
comptime MIN_RUNS: Int = 8
# In a run's score a slot that fewer runs reached predicts the level, and in a
# `MemoryCurve` it books the flat memory booking. The CPU curve does not read
# it: a slot any run reached is booked from the runs that reached it.
comptime MIN_SLOT_RUNS: Int = 4
# The self-check's window of scored runs.
comptime CHECK_RUNS: Int = 16
# A class is shaped when the curve's error is at most this per mille of flat's.
comptime FIT_PERMILLE: UInt64 = 800
# A run overran its predicted peak when its peak is more than this per mille of
# it (1250: more than 25% above).
comptime OVERRUN_PERMILLE: UInt64 = 1250
# The histogram's log-spaced buckets.
comptime BUCKETS: Int = 64

# A slot's length in seconds.
comptime _SLOT: UInt64 = 2
# Seconds of a run's age that the start slots cover; the tail is what follows.
comptime _START_SECS: UInt64 = 128
# 1.0 in Q32 fixed point.
comptime _ONE: UInt64 = 1 << 32
# The bytes a kept run takes in Rust (`size_of::<Kept>()`), and a score.
comptime _KEPT_BYTES: Int = 64
comptime _SCORE_BYTES: Int = 24


struct Combine(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How a 2 s slot reduces its seconds."""

    var _v: UInt8

    # The mean of the seconds, rounded half up (CPU).
    comptime Mean = Combine(0)
    # The largest second (memory).
    comptime Max = Combine(1)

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
            writer.write("Mean")
        else:
            writer.write("Max")


@fieldwise_init
struct Unit(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a profile measures."""

    var combine: Combine
    """How a slot reduces its seconds."""
    var top: UInt32
    """The value of the histogram's highest bucket; larger values count in it
    too."""

    def __eq__(self, other: Self) -> Bool:
        return self.combine == other.combine and self.top == other.top

    def __ne__(self, other: Self) -> Bool:
        return not self == other


# CPU in sixteenths of a core; the histogram tops at 88 cores.
comptime CPU_UNIT = Unit(Combine.Mean, 1408)
# Memory in MiB; the histogram tops at 1 TiB.
comptime MEMORY_UNIT = Unit(Combine.Max, 1 << 20)


@fieldwise_init
struct RunSeries(Copyable, Movable):
    """A run's series as the learner reads it: points in the unit,
    `granularity_secs` seconds a point."""

    var granularity_secs: UInt32
    """Seconds one point covers; 0 reads as 1."""
    var points: List[UInt32]
    """The points, oldest first."""
    var run_usec: UInt64
    """The run's wall time in microseconds; it ends the last point."""


@fieldwise_init
struct PointSpan(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A run's span: the second it starts at, the seconds it covers and its
    value."""

    var start: UInt64
    """The second the point starts at."""
    var secs: UInt64
    """Seconds the point covers."""
    var value: UInt32
    """The point's value."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.start == other.start
            and self.secs == other.secs
            and self.value == other.value
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Weighted(Copyable, ImplicitlyCopyable, Movable):
    """A value and the load it carries."""

    var value: UInt32
    """The value."""
    var load: UInt128
    """Its load (a weight, or a weight times seconds times the value)."""


@fieldwise_init
struct Window(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The sum of the last scored runs' errors."""

    var runs: Int
    """Scored runs in the window, at most `CHECK_RUNS`."""
    var curve_error: UInt64
    """The curve's error over them, in unit-seconds."""
    var flat_error: UInt64
    """The flat level's error over them, in unit-seconds."""

    def __init__(out self):
        """An empty window."""
        self.runs = 0
        self.curve_error = 0
        self.flat_error = 0

    def fit_permille(self) -> Optional[UInt64]:
        """The curve's error per mille of flat's; None when flat's error is
        0."""
        if self.flat_error == 0:
            return None
        var quotient = UInt128(self.curve_error) * 1000 // UInt128(self.flat_error)
        if quotient > UInt128(U64_MAX):
            return Optional[UInt64](U64_MAX)
        return Optional[UInt64](UInt64(quotient))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.runs == other.runs
            and self.curve_error == other.curve_error
            and self.flat_error == other.flat_error
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _same32(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _same64(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _same_bool(a: Optional[Bool], b: Optional[Bool]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


@fieldwise_init
struct Checked(Copyable, Equatable, Movable):
    """What a check found and what was learned."""

    var learned: Bool
    """Whether the run was added to the profile."""
    var runs: Int
    """Kept runs after the call."""
    var actual_mean: UInt32
    """The run's mean (its total over its seconds), rounded half up."""
    var actual_peak: UInt32
    """The run's largest 2 s slot value (start) or point (tail)."""
    var predicted_level: Optional[UInt32]
    """The level before learning; None for an empty profile, or when every
    kept run is too old to weigh."""
    var predicted_peak: Optional[UInt32]
    """The largest `slot_p90` over the start slots the run reached, before
    learning; None when the run was not scored."""
    var curve_error: Optional[UInt64]
    """The curve's error in unit-seconds; None when not scored (fewer than
    `MIN_RUNS` kept runs before the run)."""
    var flat_error: Optional[UInt64]
    """The flat level's error in unit-seconds; None when not scored."""
    var overran: Optional[Bool]
    """Whether the run's peak overran its predicted peak (see
    `OVERRUN_PERMILLE`); None when the run was not scored, `Some(False)` for a
    scored run with no predicted peak."""
    var window: Window
    """The self-check window after the call."""
    var shaped: Bool
    """Whether the profile is shaped after the call."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.learned == other.learned
            and self.runs == other.runs
            and self.actual_mean == other.actual_mean
            and self.actual_peak == other.actual_peak
            and _same32(self.predicted_level, other.predicted_level)
            and _same32(self.predicted_peak, other.predicted_peak)
            and _same64(self.curve_error, other.curve_error)
            and _same64(self.flat_error, other.flat_error)
            and _same_bool(self.overran, other.overran)
            and self.window == other.window
            and self.shaped == other.shaped
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Kept(Copyable, Equatable, Movable):
    """A kept run: what the profile needs of it, not the series."""

    var ended_ms: UInt64
    """When the run ended, in ms since the epoch."""
    var slots: List[UInt32]
    """The value of each start slot the run reached."""
    var covered_last: UInt8
    """Seconds of the last slot the run covered (1 or 2); the other slots have
    2."""
    var start_sum: UInt64
    """The sum of the per-second values of the seconds before 128 s."""
    var tail_sum: UInt64
    """The sum of the per-second values from 128 s on."""
    var tail_secs: UInt64
    """Seconds from 128 s on."""
    var tail_peak: UInt32
    """The largest point from 128 s on; 0 for a run that ended before."""

    def cover(self, s: Int) -> UInt64:
        """Seconds slot `s` holds of this run."""
        if s + 1 == len(self.slots):
            return UInt64(self.covered_last)
        return _SLOT

    def secs(self) -> UInt64:
        """The run's seconds."""
        var full = UInt64(0)
        if len(self.slots) > 0:
            full = UInt64(len(self.slots) - 1)
        return full * _SLOT + UInt64(self.covered_last) + self.tail_secs

    def total(self) -> UInt128:
        """The sum of the run's per-second values."""
        return UInt128(self.start_sum) + UInt128(self.tail_sum)

    def write(self, mut out: RecordWriter):
        """Writes this run's stored form (`StoredClass`)."""
        out.varint(self.ended_ms)
        out.list_len(len(self.slots))
        for i in range(len(self.slots)):
            out.varint(UInt64(self.slots[i]))
        out.varint(UInt64(self.covered_last))
        out.varint(self.start_sum)
        out.varint(self.tail_sum)
        out.varint(self.tail_secs)
        out.varint(UInt64(self.tail_peak))

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads a run `Kept.write` wrote: at most `START_SLOTS` slots, the
        last of them covering at most 2 seconds; None when the reader could
        not."""
        var ended_ms = input.varint()
        var count = input.list_len(START_SLOTS)
        var slots = List[UInt32]()
        for _ in range(count):
            slots.append(input.u32())
        var covered_last = input.u8()
        if UInt64(covered_last) > _SLOT:
            input.refuse()
        var start_sum = input.varint()
        var tail_sum = input.varint()
        var tail_secs = input.varint()
        var tail_peak = input.u32()
        if not input.ok():
            return None
        return Self(ended_ms, slots^, covered_last, start_sum, tail_sum, tail_secs, tail_peak)

    def __eq__(self, other: Self) -> Bool:
        if len(self.slots) != len(other.slots):
            return False
        for i in range(len(self.slots)):
            if self.slots[i] != other.slots[i]:
                return False
        return (
            self.ended_ms == other.ended_ms
            and self.covered_last == other.covered_last
            and self.start_sum == other.start_sum
            and self.tail_sum == other.tail_sum
            and self.tail_secs == other.tail_secs
            and self.tail_peak == other.tail_peak
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct _TailSpan(Copyable, ImplicitlyCopyable, Movable):
    """A seconds-and-value pair of a run's tail."""

    var secs: UInt64
    var value: UInt32


@fieldwise_init
struct _Parsed(Copyable, Movable):
    """A run read for checking: the record to keep and what the check needs
    besides."""

    var kept: Kept
    var tail_spans: List[_TailSpan]
    var peak: UInt32
    var secs: UInt64


@fieldwise_init
struct _Scored(Copyable, ImplicitlyCopyable, Movable):
    """One scored run: its curve error, its flat error and whether it overran
    its predicted peak."""

    var curve: UInt64
    var flat: UInt64
    var overran: Bool


@fieldwise_init
struct _Score(Copyable, Movable):
    """What `Profile._score` found: the two errors and the predicted peak."""

    var curve: UInt64
    var flat: UInt64
    var peak: Optional[UInt32]


@fieldwise_init
struct Remaining(Copyable, Movable):
    """What the kept runs still held from each start slot on, and in the
    tail."""

    var starts: List[Optional[UInt32]]
    """For each start slot, the 90th percentile by run of the remaining
    peaks."""
    var tail: Optional[UInt32]
    """The 90th percentile by run of the peaks after 128 s."""


@fieldwise_init
struct SlotValues(Copyable, Movable):
    """A run's start-slot values and its peak after 128 s."""

    var slots: List[UInt32]
    """The start slots as a profile would keep them."""
    var tail: Optional[UInt32]
    """The run's peak after 128 s when it lasted past it."""
