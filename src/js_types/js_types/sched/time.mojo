# =============================================================================
# time.mojo: farm time, the only notion of time a pure core sees.
#
# The port of `js_types::sched::time` (crates/js-types/src/sched/time.rs).
# A duration is UInt64 nanoseconds: `saturating_add` takes one and drops its
# sub-millisecond part, and `saturating_duration_since` returns one, saturating
# at UInt64.MAX nanoseconds where the Rust Duration would be longer.
# =============================================================================

# Nanoseconds in a millisecond.
comptime _NS_PER_MS: UInt64 = 1_000_000


@fieldwise_init
struct FarmTime(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """A point in time, in milliseconds, supplied by the caller.

    Pure cores never read a clock. The caller (the server, or the simulator
    with a seeded virtual clock) passes the current farm time in with each
    input, so replaying the same inputs replays the same decisions. The epoch
    is the caller's; values are only compared and subtracted, never turned
    into a calendar date here."""

    var _v: UInt64

    @staticmethod
    def default() -> Self:
        """The farm time at the epoch (0 milliseconds)."""
        return Self(_v=0)

    @staticmethod
    def from_millis(millis: UInt64) -> Self:
        """The farm time `millis` milliseconds after the epoch."""
        return Self(_v=millis)

    def as_millis(self) -> UInt64:
        """Milliseconds since the epoch."""
        return self._v

    def saturating_add(self, d_ns: UInt64) -> Self:
        """This time plus the duration `d_ns` (nanoseconds), saturating at the
        largest representable time. Sub-millisecond parts of `d_ns` are
        dropped."""
        var millis = d_ns // _NS_PER_MS
        var room = UInt64.MAX - self._v
        if millis > room:
            return Self(_v=UInt64.MAX)
        return Self(_v=self._v + millis)

    def saturating_duration_since(self, earlier: Self) -> UInt64:
        """The time elapsed from `earlier` to `self` in nanoseconds, or zero if
        `earlier` is later. An elapsed time too long for UInt64 nanoseconds
        saturates at UInt64.MAX."""
        if self._v <= earlier._v:
            return 0
        var millis = self._v - earlier._v
        if millis > UInt64.MAX // _NS_PER_MS:
            return UInt64.MAX
        return millis * _NS_PER_MS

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
        """Writes `FarmTime(<millis>)`, the Rust `Debug` text."""
        writer.write("FarmTime(", self._v, ")")
