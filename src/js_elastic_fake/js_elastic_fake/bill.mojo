# =============================================================================
# bill.mojo: what the fake cloud charges, kept apart from anything the scaler
# computes: how a provider rounds the time a machine ran (`Billing`) and money
# in cent-milliseconds (`Bill`).
#
# The port of `crates/js-elastic-fake/src/bill.rs`. A `Bill` is ordered by its
# value, as Rust's derived `Ord` does.
# =============================================================================

comptime _SECOND: UInt64 = 1_000
comptime _MINUTE: UInt64 = 60 * _SECOND


def _up(run_ms: UInt64, unit: UInt64) -> UInt64:
    """`run_ms` rounded up to a whole number of `unit`s, stopping at the
    largest value."""
    var parts = run_ms // unit
    if run_ms % unit != 0:
        parts += 1
    if parts > UInt64.MAX // unit:
        return UInt64.MAX
    return parts * unit


struct Billing(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a provider rounds the time a machine ran into the time it bills.

    The fake cloud owns this arithmetic. The scaler has its own (whole
    minutes, then a whole cent); a test that compares the two can catch an
    accounting bug, which a test of the scaler against itself cannot. Written
    as its variant name."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Lambda: one-minute increments, each started minute billed whole, and at
    # least one.
    comptime Lambda = Billing(_v=0)
    # AWS: per second, with a 60-second minimum.
    comptime Aws = Billing(_v=1)
    # Google Compute Engine: per second with no minimum. UNVERIFIED: the real
    # granularity and minimum were not read when this was written, so the fake
    # says so and defaults to per-second. Check it against Google's pricing
    # terms before relying on a number.
    comptime Gce = Billing(_v=2)
    # Google Cloud TPU: per second with no minimum. UNVERIFIED, for the same
    # reason as `Gce`.
    comptime Tpu = Billing(_v=3)

    def billed_ms(self, run_ms: UInt64) -> UInt64:
        """How many milliseconds a machine that ran `run_ms` is billed for."""
        if self._v == 0:
            return max(_up(run_ms, _MINUTE), _MINUTE)
        if self._v == 1:
            return max(_up(run_ms, _SECOND), _MINUTE)
        return _up(run_ms, _SECOND)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Lambda")
        elif self._v == 1:
            writer.write("Aws")
        elif self._v == 2:
            writer.write("Gce")
        else:
            writer.write("Tpu")


struct Bill(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """Money, in cent-milliseconds: a price in cents per hour times a time in
    milliseconds, so that no division rounds anything away. An hour at one
    cent an hour is `Bill.HOUR_MS`."""

    # Milliseconds in an hour: the factor between a bill and cents.
    comptime HOUR_MS: UInt128 = 3_600_000

    # The bill, in cent-milliseconds.
    var value: UInt128

    def __init__(out self):
        """The bill of nothing."""
        self.value = 0

    def __init__(out self, value: UInt128):
        """A bill of `value` cent-milliseconds."""
        self.value = value

    @staticmethod
    def of_cents(cents: UInt64) -> Self:
        """`cents` cents, as a bill."""
        return Self(UInt128(cents) * Self.HOUR_MS)

    def cents_up(self) -> UInt64:
        """The bill in whole cents, rounded up; a bill too large for a
        `UInt64` of cents gives the largest."""
        var cents = self.value // Self.HOUR_MS
        if self.value % Self.HOUR_MS != 0:
            cents += 1
        if cents > UInt128(UInt64.MAX):
            return UInt64.MAX
        return UInt64(cents)

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Bill(<value>)`."""
        writer.write("Bill(", self.value, ")")
