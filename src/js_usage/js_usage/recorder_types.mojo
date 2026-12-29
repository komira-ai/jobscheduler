# =============================================================================
# recorder_types.mojo: the plain values of the recorder: why a reading was not
# used, what was done with it, the capacity of a node, and what the recorder
# has counted.
#
# The types and constants of crates/js-usage/src/recorder.rs apart from the
# `Recorder` itself (`js_usage.recorder`). The package root re-exports all of
# them.
#
# Differences from the Rust code:
# - `DropReason` and `Observed` are tagged structs: `DropReason.NoBaseline` is
#   the value named after the variant, and `Observed.Accepted` and
#   `Observed.dropped(reason)` the two forms of an `Observed`. They order and
#   compare as the Rust enums do (by declaration order).
# - `Counters.dropped` is an `OrderedMap`; `Counters.dropped_count(reason)` is
#   Rust's `counters.dropped[&reason]` (0 for a reason never counted).
# - `Recorder.observe` answers an `Observation` (the pair `(Observed,
#   Vec<MinuteIn>)` of Rust); the sink seam (`js_usage.sink`) uses the same
#   type. `HostMinute` is Rust's `(HostId, NodeMinute)`.
# =============================================================================

from js_types import HostId

from ._ordered import OrderedMap, map_eq
from .input import MinuteIn
from .minute import NodeMinute

# Microseconds in a minute of a node's monotonic clock.
comptime MINUTE_USEC: UInt64 = 60_000_000

# A reading implying more than this many times the node's threads of CPU, or
# more than this many times its memory, is a lying node.
comptime IMPLAUSIBLE_FACTOR: UInt64 = 4

# How many wall minutes a remembered `(lease, minute)` or lease clock is kept
# without being seen again. The agent drops an unsent minute after ten minutes,
# so a resend always arrives well inside it.
comptime SEEN_RETENTION_MINUTES: UInt64 = 30

# The most `(lease, minute)` records remembered per node: 64 minutes of 96
# leases, the most a node's reading can carry. Beyond it the least recently seen
# are forgotten.
comptime MAX_SEEN_PER_HOST: Int = 96 * 64

# The most lease clocks remembered per node, four times what one reading
# carries.
comptime MAX_CLOCKS_PER_HOST: Int = 4 * 96

# The most ended leases remembered, so that a late reading naming one is
# refused. Past it the least recently ended are forgotten, and a reading that
# late is taken as new.
comptime MAX_ENDED_LEASES: Int = 4096


@fieldwise_init
struct DropReason(
    ImplicitlyCopyable, Copyable, Movable, Comparable, Equatable, Writable
):
    """Why a reading was not used."""

    var _v: UInt8

    # The first reading of a node since this recorder started: it only sets a
    # baseline.
    comptime NoBaseline = DropReason(_v=0)
    # The epoch differs from the one the node was recorded under: the old state
    # is discarded and this reading is the new baseline.
    comptime EpochChanged = DropReason(_v=1)
    # The sequence number is not above the last accepted one (a resend, or out
    # of order).
    comptime SeqNotAbove = DropReason(_v=2)
    # The node's monotonic clock did not advance. The reading becomes the new
    # baseline.
    comptime ClockBack = DropReason(_v=3)
    # The cumulative CPU counter went back. The reading becomes the new
    # baseline.
    comptime CounterBack = DropReason(_v=4)
    # The CPU between two readings implies more than four times the node's
    # threads.
    comptime ImpliedCoresOverFourXThreads = DropReason(_v=5)
    # The working set is more than four times the node's memory.
    comptime MemoryOverFourXCapacity = DropReason(_v=6)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        if self._v == 0:
            writer.write("NoBaseline")
        elif self._v == 1:
            writer.write("EpochChanged")
        elif self._v == 2:
            writer.write("SeqNotAbove")
        elif self._v == 3:
            writer.write("ClockBack")
        elif self._v == 4:
            writer.write("CounterBack")
        elif self._v == 5:
            writer.write("ImpliedCoresOverFourXThreads")
        else:
            writer.write("MemoryOverFourXCapacity")


@fieldwise_init
struct Observed(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What `Recorder.observe` did with a reading."""

    # Whether the reading went into the node's minute.
    var _accepted: Bool
    # Why it was not used (`NoBaseline` when it was).
    var _reason: DropReason

    # The reading went into the node's minute.
    comptime Accepted = Observed(_accepted=True, _reason=DropReason.NoBaseline)

    @staticmethod
    def dropped(reason: DropReason) -> Self:
        """The reading was not used, for `reason`."""
        return Self(_accepted=False, _reason=reason)

    def is_accepted(self) -> Bool:
        """Whether the reading went into the node's minute."""
        return self._accepted

    def reason(self) -> Optional[DropReason]:
        """Why the reading was not used; empty when it was."""
        if self._accepted:
            return Optional[DropReason]()
        return Optional[DropReason](self._reason)

    def __eq__(self, other: Self) -> Bool:
        if self._accepted != other._accepted:
            return False
        return self._accepted or self._reason == other._reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Accepted` or `Dropped(<reason>)`."""
        if self._accepted:
            writer.write("Accepted")
        else:
            writer.write("Dropped(", self._reason, ")")


@fieldwise_init
struct Limits(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The capacity the server knows for a node, for the checks against a lying
    agent. A zero field means unknown: that check is skipped, never failed."""

    # Hardware threads.
    var threads: UInt32
    # Memory in bytes.
    var memory_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.threads == other.threads
            and self.memory_bytes == other.memory_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Counters(Copyable, Movable, Equatable):
    """What the recorder has counted since it was made."""

    # Readings not used, by reason.
    var dropped: OrderedMap[DropReason, UInt64]
    # Lease minutes that repeated one already seen and added nothing.
    var minutes_deduped: UInt64
    # Lease minutes past `TAIL_MINUTE`, which a valid agent never sends.
    var minutes_invalid: UInt64
    # Lease minutes naming a lease already reported ended by
    # `Recorder.lease_ended`; they are left out, so an ended lease is not
    # counted again.
    var minutes_after_end: UInt64
    # Remembered `(lease, minute)` records forgotten for age or for the cap.
    var seen_evicted: UInt64
    # Remembered lease clocks forgotten for age or for the cap.
    var clocks_evicted: UInt64

    def __init__(out self):
        """Counters that have counted nothing."""
        self.dropped = OrderedMap[DropReason, UInt64]()
        self.minutes_deduped = 0
        self.minutes_invalid = 0
        self.minutes_after_end = 0
        self.seen_evicted = 0
        self.clocks_evicted = 0

    def dropped_total(self) -> UInt64:
        """Readings not used, all reasons together."""
        var total = UInt64(0)
        var counts = self.dropped.values()
        for i in range(len(counts)):
            total += counts[i]
        return total

    def dropped_count(self, reason: DropReason) -> UInt64:
        """Readings not used for `reason`; 0 for a reason never counted."""
        var found = self.dropped.get(reason)
        if found:
            return found.value()
        return 0

    def count_drop(mut self, reason: DropReason):
        """Counts one more reading not used, for `reason`."""
        _ = self.dropped.insert(reason, self.dropped_count(reason) + 1)

    def __eq__(self, other: Self) -> Bool:
        return (
            map_eq(self.dropped, other.dropped)
            and self.minutes_deduped == other.minutes_deduped
            and self.minutes_invalid == other.minutes_invalid
            and self.minutes_after_end == other.minutes_after_end
            and self.seen_evicted == other.seen_evicted
            and self.clocks_evicted == other.clocks_evicted
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Observation(Copyable, Movable, Equatable):
    """What a recorder or a sink answers to a reading: what it did, and the
    lease minutes it had not seen before (a resent minute is not fresh)."""

    # What was done with the reading.
    var observed: Observed
    # The lease minutes of the reading that are new.
    var fresh: List[MinuteIn]

    def __eq__(self, other: Self) -> Bool:
        return self.observed == other.observed and self.fresh == other.fresh

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostMinute(Copyable, Movable, Equatable):
    """A closed wall minute of a node, as `Recorder.node_minutes_due` and a
    sink's `flush` hand it out."""

    # The node.
    var host: HostId
    # Its minute.
    var minute: NodeMinute

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.minute == other.minute

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
