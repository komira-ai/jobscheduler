# =============================================================================
# job_curve.mojo: what one job is expected to use at each future moment
# (`JobCurve`): a step function of the offset from now, whose steps fall where
# the job's age crosses a point of its class's curve.
#
# The port of `crates/js-sizing/src/job_curve.rs`. What the port does
# differently from Rust: `JobCurve::new` is the constructor
# `JobCurve(period_ms, into_first_ms, values)`, `Default` is `JobCurve()`,
# `steps` answers a list of `Step`s where Rust has an iterator, and `values`
# answers a copy of the list.
# =============================================================================

from ._arith import max64, min64, sat_add, sat_mul, sat_sub


@fieldwise_init
struct Step(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """One point of a job's curve: the offsets, from now, it holds from and to,
    and its value."""

    var from_ms: UInt64
    """The offset the point begins at (0 for a point the job is in)."""
    var to_ms: UInt64
    """The offset the point ends at."""
    var value: UInt64
    """The point's figure."""

    def __eq__(self, other: Self) -> Bool:
        return self.from_ms == other.from_ms and self.to_ms == other.to_ms and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct JobCurve(Copyable, Equatable, Movable):
    """A job's expected use, a step function of the offset `s` (milliseconds
    from now): the job's age is `into_first_ms` into the first of its points,
    each `period_ms` long, and the point `values[k]` holds from offset `k *
    period_ms - into_first_ms` to the next such offset; the term is 0 after the
    last point. Figures are in the unit of the resource the curve was made for
    (millicores or bytes). Trailing zero points are not kept."""

    var _period_ms: UInt64
    var _into_first_ms: UInt64
    var _values: List[UInt64]

    def __init__(out self):
        """A job that uses nothing."""
        self._period_ms = 1
        self._into_first_ms = 0
        self._values = List[UInt64]()

    def __init__(out self, period_ms: UInt64, into_first_ms: UInt64, var values: List[UInt64]):
        """A curve of `values`, one per point of `period_ms` (at least 1), from
        the point the job is `into_first_ms` into (reduced to within one
        period)."""
        self._period_ms = max64(period_ms, 1)
        var kept = len(values)
        while kept > 0 and values[kept - 1] == 0:
            kept -= 1
        self._values = List[UInt64](capacity=kept)
        for i in range(kept):
            self._values.append(values[i])
        self._into_first_ms = into_first_ms % self._period_ms

    @staticmethod
    def held(value: UInt64, for_ms: UInt64) -> Self:
        """A flat curve: `value` from now for `for_ms` milliseconds, then
        nothing."""
        var values = List[UInt64]()
        values.append(value)
        return Self(for_ms, 0, values^)

    def period_ms(self) -> UInt64:
        """The milliseconds one point covers."""
        return self._period_ms

    def into_first_ms(self) -> UInt64:
        """The milliseconds of its first point the job has already lived."""
        return self._into_first_ms

    def values(self) -> List[UInt64]:
        """The points, the first being the one the job is in."""
        return self._values.copy()

    def is_empty(self) -> Bool:
        """Whether the job uses nothing from now on."""
        return len(self._values) == 0

    def value_at(self, s_ms: UInt64) -> UInt64:
        """What the job uses `s_ms` from now."""
        var point = sat_add(self._into_first_ms, s_ms) // self._period_ms
        if point < UInt64(len(self._values)):
            return self._values[Int(point)]
        return 0

    def end_ms(self) -> UInt64:
        """The offset, from now, at which the job's last non-zero point ends;
        0 for a job that uses nothing."""
        return sat_sub(sat_mul(UInt64(len(self._values)), self._period_ms), self._into_first_ms)

    def steps(self) -> List[Step]:
        """Each point as the offsets it holds from and to (from now) and its
        value, in order."""
        var out = List[Step]()
        for at in range(len(self._values)):
            var ends = sat_mul(UInt64(at) + 1, self._period_ms)
            var starts = ends - self._period_ms
            out.append(Step(sat_sub(starts, self._into_first_ms), ends - self._into_first_ms, self._values[at]))
        return out^

    def capped(self, limit: UInt64) -> Self:
        """The same curve with no point above `limit`."""
        var values = List[UInt64]()
        for i in range(len(self._values)):
            values.append(min64(self._values[i], limit))
        return Self(self._period_ms, self._into_first_ms, values^)

    def __eq__(self, other: Self) -> Bool:
        if len(self._values) != len(other._values):
            return False
        for i in range(len(self._values)):
            if self._values[i] != other._values[i]:
                return False
        return self._period_ms == other._period_ms and self._into_first_ms == other._into_first_ms

    def __ne__(self, other: Self) -> Bool:
        return not self == other
