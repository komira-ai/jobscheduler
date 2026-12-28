# =============================================================================
# clock.mojo: the store's clock. Expiry is judged by the store, never by a
# caller, so a back end owns a clock and tests inject komira's `ManualClock`
# that they advance by hand.
#
# The port of `js_state::clock` (crates/js-state/src/clock.rs): `StoreTime`
# and `SystemClock`. The `Clock` trait and `ManualClock` are komira's
# (`clock.Clock`, `clock.ManualClock`).
#
# Differences from the Rust code: a `StoreTime` holds `UInt64` nanoseconds
# since the clock's origin where Rust holds a `Duration` (`saturating_add`
# and `since` take and return nanoseconds); it is written
# `StoreTime(<ns>ns)`. `SystemClock` reads komira's `now_unix_us()` times
# 1000, so its readings are whole microseconds; its copies share the one
# high-water mark, as the Rust clock shared by `Arc` does. `StoreTime.of`
# reads any komira `Clock`.
# =============================================================================

from std.atomic import Atomic
from std.memory import ArcPointer

from clock import Clock, now_unix_us


struct StoreTime(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """A reading of a store's clock: the time since that clock's origin, in
    nanoseconds."""

    # Nanoseconds since the clock's origin.
    var ns: UInt64

    # The origin of a clock.
    comptime ZERO = StoreTime(UInt64(0))

    def __init__(out self, ns: UInt64):
        self.ns = ns

    @staticmethod
    def of[C: Clock](clock: C) -> StoreTime:
        """The reading of `clock` now."""
        return StoreTime(clock.now_ns())

    def saturating_add(self, by_ns: UInt64) -> StoreTime:
        """This reading moved `by_ns` nanoseconds later, saturating at the
        largest representable time."""
        if by_ns > UInt64.MAX - self.ns:
            return StoreTime(UInt64.MAX)
        return StoreTime(self.ns + by_ns)

    def since(self, earlier: StoreTime) -> UInt64:
        """How many nanoseconds after `earlier` this reading is; zero when
        `earlier` is not earlier."""
        if self.ns <= earlier.ns:
            return 0
        return self.ns - earlier.ns

    def __eq__(self, other: Self) -> Bool:
        return self.ns == other.ns

    def __ne__(self, other: Self) -> Bool:
        return self.ns != other.ns

    def __lt__(self, other: Self) -> Bool:
        return self.ns < other.ns

    def __le__(self, other: Self) -> Bool:
        return self.ns <= other.ns

    def __gt__(self, other: Self) -> Bool:
        return self.ns > other.ns

    def __ge__(self, other: Self) -> Bool:
        return self.ns >= other.ns

    def write_to(self, mut writer: Some[Writer]):
        """Writes `StoreTime(<ns>ns)`."""
        writer.write("StoreTime(", self.ns, "ns)")


struct _Latest(Movable):
    """The highest reading every copy of one `SystemClock` has given."""

    var ns: Atomic[UInt64]

    def __init__(out self):
        self.ns = Atomic[UInt64](UInt64(0))


struct SystemClock(Clock, Copyable, Movable):
    """The wall clock, with the Unix epoch as its origin, so a reading means
    the same after a restart (a store that keeps expiry times on disk needs
    that). It never goes backwards: a reading below an earlier one (the system
    clock was set back) repeats the earlier one. Its copies share the one
    high-water mark."""

    var _latest: ArcPointer[_Latest]

    def __init__(out self):
        self._latest = ArcPointer(_Latest())

    def now_ns(self) -> UInt64:
        """Nanoseconds since the Unix epoch, as whole microseconds; never less
        than an earlier reading of this clock or of a copy of it."""
        var micros = now_unix_us()
        var nanos = UInt64(0)
        if micros > 0:
            nanos = UInt64(micros) * UInt64(1000)
        return self._observe(nanos)

    def _observe(self, reading_ns: UInt64) -> UInt64:
        """Takes `reading_ns` into the shared high-water mark and returns the
        mark: `reading_ns` when it is higher, else the earlier, higher
        reading."""
        while True:
            var seen = self._latest[].ns.load()
            if seen >= reading_ns:
                return seen
            var expected = seen
            if self._latest[].ns.compare_exchange(expected, reading_ns):
                return reading_ns
