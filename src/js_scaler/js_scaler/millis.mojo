# =============================================================================
# millis.mojo: the instant the scaler is given, and the durations it computes
# with.
#
# The port of crates/js-scaler/src/time.rs. `Millis` is a count of
# milliseconds since the Unix epoch, as the caller's clock reads them, and
# saturates at the largest count a signed 64-bit integer holds (so it converts
# to a `js_types.Timestamp` without overflow): in the constructor, in
# arithmetic and when a file is read. The scaler reads no clock.
#
# Differences from Rust: a duration is a `UInt64` of nanoseconds, as in
# `js_types.sched`, where Rust has a `std::time::Duration`; `since` saturates
# at the largest count of nanoseconds (about 584 years), where a `Duration`
# holds more; `plus` and `back` take whole milliseconds out of the
# nanoseconds, as `Duration::as_millis` does. The duration constants and the
# saturating addition below stand in for `Duration::from_secs` and
# `Duration::saturating_add`.
# =============================================================================

# The largest count of milliseconds an instant holds: the largest a signed
# 64-bit integer holds, which is what a clock's timestamp and a TOML file hold.
comptime _MAX_MILLIS: UInt64 = 9223372036854775807

# Nanoseconds in a millisecond.
comptime NS_PER_MS: UInt64 = 1000000

# A second, a minute, an hour and a day, in nanoseconds.
comptime SECOND_NS: UInt64 = 1000000000
comptime MINUTE_NS: UInt64 = 60000000000
comptime HOUR_NS: UInt64 = 3600000000000
comptime DAY_NS: UInt64 = 86400000000000


def saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a` plus `b` (nanoseconds, cents), saturating at the largest count."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


struct Millis(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """An instant: milliseconds since the Unix epoch, as the caller's clock
    reads them. The scaler reads no clock; the caller passes one in, so a
    records file means the same moment after a restart and a test moves time
    by building a later value."""

    var _v: UInt64

    def __init__(out self, *, _raw: UInt64):
        self._v = _raw

    @staticmethod
    def new(millis: UInt64) -> Self:
        """The instant `millis` after the epoch, saturating at the largest
        instant."""
        if millis > _MAX_MILLIS:
            return Self(_raw=_MAX_MILLIS)
        return Self(_raw=millis)

    def as_millis(self) -> UInt64:
        """Milliseconds since the epoch."""
        return self._v

    def plus(self, after_ns: UInt64) -> Self:
        """This instant plus `after_ns` nanoseconds, rounded down to whole
        milliseconds, saturating at the largest instant."""
        # `_v` is at most 2^63 - 1 and the milliseconds at most 1.8e13, so the
        # sum fits a `UInt64`; `new` does the saturating.
        return Self.new(self._v + after_ns // NS_PER_MS)

    def back(self, before_ns: UInt64) -> Self:
        """This instant minus `before_ns` nanoseconds, rounded down to whole
        milliseconds, saturating at the epoch."""
        var ms = before_ns // NS_PER_MS
        if ms >= self._v:
            return Self(_raw=0)
        return Self(_raw=self._v - ms)

    def since(self, earlier: Self) -> UInt64:
        """How long after `earlier` this instant is, in nanoseconds; zero if
        it is not after it."""
        if self._v <= earlier._v:
            return 0
        var ms = self._v - earlier._v
        if ms > UInt64.MAX // NS_PER_MS:
            return UInt64.MAX
        return ms * NS_PER_MS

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
        """Writes `Millis(<millis>)`, as the Rust `Debug` does."""
        writer.write("Millis(", self._v, ")")


def later_of(a: Millis, b: Millis) -> Millis:
    """The later of two instants (Rust's `Ord::max`)."""
    if b > a:
        return b
    return a
