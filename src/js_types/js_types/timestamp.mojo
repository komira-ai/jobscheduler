# =============================================================================
# timestamp.mojo: `Timestamp`, a wall-clock instant.
#
# The port of `Timestamp` of `js_types::clock` (crates/js-types/src/clock.rs).
# Nothing else of `clock.rs` is ported: the `Clock` and `Monotonic` traits and
# `ManualClock` are replaced by komira's `clock` package.
#
# What differs from the Rust crate: `Timestamp.plus` takes a duration as a
# `UInt64` of nanoseconds (`after_ns`) and adds its whole milliseconds, rounding
# down as `Duration::as_millis` does. A `UInt64` of nanoseconds is at most
# 18446744073709 milliseconds, so the `Duration` past `u64::MAX` milliseconds
# that Rust saturates cannot arise.
# =============================================================================

# The largest millisecond count a `Timestamp` holds. TOML integers are signed
# 64-bit, and timestamps are written to TOML files, so a timestamp saturates
# here instead of overflowing into a value such a file cannot hold.
comptime _MAX_MILLIS: UInt64 = 9223372036854775807

# Nanoseconds in a millisecond.
comptime _NS_PER_MS: UInt64 = 1000000


struct Timestamp(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """A wall-clock instant: milliseconds since the Unix epoch.

    Wall time and not a monotonic instant, because an instant that is written
    to a file must mean the same moment after a restart; a monotonic reading
    has no meaning in another process. The cost is that a clock stepped
    backwards stretches a bound computed from it and one stepped forwards cuts
    it short."""

    var _v: UInt64

    # The largest instant a timestamp holds, where `Timestamp.plus` saturates.
    comptime MAX = Timestamp(_raw=_MAX_MILLIS)

    def __init__(out self, *, _raw: UInt64):
        self._v = _raw

    @staticmethod
    def from_millis(millis: UInt64) -> Self:
        """The instant `millis` milliseconds after the epoch, saturating at
        the largest instant a timestamp holds."""
        if millis > _MAX_MILLIS:
            return Self(_raw=_MAX_MILLIS)
        return Self(_raw=millis)

    def millis(self) -> UInt64:
        """Milliseconds since the epoch."""
        return self._v

    def plus(self, after_ns: UInt64) -> Self:
        """This instant plus `after_ns` nanoseconds, rounded down to whole
        milliseconds, saturating at the largest instant."""
        # `_v` is at most 2^63 - 1 and the milliseconds at most 1.8e13, so the
        # sum fits a `UInt64`; `from_millis` does the saturating.
        return Self.from_millis(self._v + after_ns // _NS_PER_MS)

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
        """Writes `Timestamp(<millis>)`, as the Rust `Debug` does."""
        writer.write("Timestamp(", self._v, ")")
