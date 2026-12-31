# =============================================================================
# host_sum.mojo: what a host is expected to use at each future moment
# (`HostSum`), and whether a new job fits it: the exact sum of its jobs' step
# functions (`JobCurve`).
#
# The port of `crates/js-sizing/src/host_sum.rs`.
#
# The host's total at offset `s` (milliseconds from now) is `max(0, sum of the
# jobs' terms + leases + fade(s) * host)`. A job's term is its curve, either
# corrected by a signed figure that fades to nothing (`FADE_PERMILLE`),
# `max(0, curve(s) + fade(s) * correction)`, or, for a job that reports what it
# holds, the larger of its curve and the report at every offset before its
# curve ends, `max(curve(s), report)`, and nothing after (`JobTerm.reported`).
# `leases` is what the scheduler books on the host beyond its jobs, constant
# over `s`; `host` is the signed difference between the reading of the whole
# host and what its jobs and leases account for, faded. Past every curve and
# past the fade, the total is `max(0, leases)`.
#
# Every term is a step function, and two terms of different periods change at
# their own offsets: the total is held as the list of offsets at which it
# changes, so a maximum over any interval, a fit and a search for the earliest
# start are exact, to the millisecond.
#
# What the port does differently from Rust:
#
#   - `FADE_PERMILLE` is the function `fade_table`, which answers the table as
#     a list (Mojo has no constant array to index at run time).
#   - `HostSum.fit` raises the `Binding` where Rust returns it in an `Err`.
#     `Binding` is `Writable` (Rust has only `Debug`) because Mojo's typed
#     raise requires the error type to be `Writable`; its message is not a
#     Rust message.
#   - The set of cut offsets and the set of ruled-out starts are `GrowMap`s
#     (the sorted map that stands in for `BTreeSet` and for the sorted vector
#     of Rust), and a signed 128-bit sum is an `Int128`.
#   - `JobTerm::new` is the constructor `JobTerm(curve)`, and `JobTerm.curve`
#     and `JobTerm.terms` answer copies. `HostSum.horizon_ms`, which Rust
#     compiles for its tests only, is public.
# =============================================================================

from ._arith import U64_MAX, max64, sat_add, sat_mul, sat_sub
from ._tree import GrowMap
from .job_curve import JobCurve

# The milliseconds one entry of `FADE_PERMILLE` covers.
comptime FADE_STEP_MS: UInt64 = 2000
# The entries of the fade table.
comptime FADE_STEPS: Int = 31


def _fade_step(step: Int) -> UInt64:
    """Entry `step` of the fade table."""
    if step <= 14:
        if step == 0:
            return 1000
        if step == 1:
            return 760
        if step == 2:
            return 590
        if step == 3:
            return 480
        if step == 4:
            return 390
        if step == 5:
            return 340
        if step == 6:
            return 290
        if step == 7:
            return 245
        if step == 8:
            return 200
        if step == 9:
            return 175
        if step == 10:
            return 150
        if step == 11:
            return 140
        if step == 12:
            return 130
        if step == 13:
            return 120
        return 110
    if step <= 20:
        return 100
    return 92 - 8 * UInt64(step - 21)


def fade_table() -> List[UInt64]:
    """How much of a correction is still there `k * 2` seconds ahead, in
    thousandths, for `k` from 0 to 30; nothing from 62 s on. Measured over
    three hours of the farm's ended jobs on its five 88-core Linux hosts: the
    regression on itself of what the jobs on a host used beyond what they
    booked, second by second, at lags of 2 to 60 s (0.76 at 2 s, 0.59 at 4 s,
    0.48 at 6 s, 0.39 at 8 s, 0.34 at 10 s, 0.29 at 12 s, 0.20 at 16 s, 0.15
    at 20 s, 0.10 at 30 and 40 s, 0.02 at 60 s), joined by straight lines."""
    var out = List[UInt64](capacity=FADE_STEPS)
    for step in range(FADE_STEPS):
        out.append(_fade_step(step))
    return out^


def fade_permille(s_ms: UInt64) -> UInt64:
    """The thousandths of a correction still there `s_ms` ahead
    (`fade_table`): 0 from 62 s on."""
    var step = s_ms // FADE_STEP_MS
    if step < UInt64(FADE_STEPS):
        return _fade_step(Int(step))
    return 0


def faded(correction: Int64, s_ms: UInt64) -> Int64:
    """`correction` faded to `s_ms` ahead (`fade_table`), rounded up (toward
    the larger figure) whether it is positive or negative."""
    var scaled = Int128(correction) * Int128(fade_permille(s_ms))
    return Int64((scaled + 999) // 1000)


struct JobTerm(Copyable, Equatable, Movable):
    """One job's term of the host's total: its curve, a correction (signed, in
    the curve's unit) that fades over the first 62 s, and what the job reports
    it holds, which the term is never below while the curve runs. A term starts
    now, or at a later offset: a job held to start there, which uses nothing
    before it."""

    var _curve: JobCurve
    var _correction: Int64
    var _report: UInt64
    """What the job reports it holds now: the term is at least this at every
    offset before the curve's end, and is not raised by it after (0 for a job
    that reports nothing)."""
    var start_ms: UInt64
    """The offset, from now, at which the curve's first point begins."""

    def __init__(out self, var curve: JobCurve):
        """A job with no correction: the host's reading says nothing of it."""
        self._curve = curve^
        self._correction = 0
        self._report = 0
        self.start_ms = 0

    def __init__(out self, var curve: JobCurve, correction: Int64, start_ms: UInt64):
        """A job with this correction, starting at this offset."""
        self._curve = curve^
        self._correction = correction
        self._report = 0
        self.start_ms = start_ms

    @staticmethod
    def corrected(var curve: JobCurve, correction: Int64) -> Self:
        """A job with the given correction."""
        return Self(curve^, correction, 0)

    @staticmethod
    def starting(var curve: JobCurve, start_ms: UInt64) -> Self:
        """A job expected to start `start_ms` from now, with no correction: 0
        before then, and its curve from then on, read from its first point."""
        return Self(curve^, 0, start_ms)

    @staticmethod
    def reported(var curve: JobCurve, report: UInt64) -> Self:
        """A job that reports holding `report` now: at every offset before its
        curve ends, the larger of its curve there and the report, and nothing
        after. A report only raises the term: one below the curve leaves the
        curve, and one above it is held, not added to a later rise of the
        curve. The job is charged what it holds for as long as it is predicted
        to run."""
        var term = Self(curve^, 0, 0)
        term._report = report
        return term^

    def curve(self) -> JobCurve:
        """The job's curve."""
        return self._curve.copy()

    def correction(self) -> Int64:
        """The job's correction now."""
        return self._correction

    def at(self, s_ms: UInt64) -> UInt64:
        """The job's term `s_ms` ahead: its curve from its start and its faded
        correction, never below 0, and never below its report before its curve
        ends."""
        return max64(self._corrected_at(s_ms), self._report_at(s_ms))

    def _corrected_at(self, s_ms: UInt64) -> UInt64:
        """The job's curve from its start and its faded correction `s_ms`
        ahead, never below 0: its term without its report."""
        var curve = UInt64(0)
        if s_ms >= self.start_ms:
            curve = self._curve.value_at(s_ms - self.start_ms)
        var held = Int128(curve) + Int128(faded(self._correction, s_ms))
        if held < 0:
            return 0
        if held > Int128(U64_MAX):
            return U64_MAX
        return UInt64(held)

    def _report_at(self, s_ms: UInt64) -> UInt64:
        """The report `s_ms` ahead: the report while the curve runs, 0 before
        the term starts and from the curve's end on."""
        if s_ms >= self.start_ms and s_ms - self.start_ms < self._curve.end_ms():
            return self._report
        return 0

    def _correction_at(self, s_ms: UInt64) -> Int128:
        """What the job's corrections add to its curve `s_ms` ahead: its faded
        correction, and what its report lifts the term above that."""
        var lifted = sat_sub(self.at(s_ms), self._corrected_at(s_ms))
        return Int128(faded(self._correction, s_ms)) + Int128(lifted)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._curve == other._curve
            and self._correction == other._correction
            and self._report == other._report
            and self.start_ms == other.start_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Peak(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The largest total over an interval and where it is first reached."""

    var total: UInt64
    """The largest total."""
    var at_ms: UInt64
    """The first offset at which the total is that large: the start of the
    interval or of the step of the total that reaches it."""

    def __eq__(self, other: Self) -> Bool:
        return self.total == other.total and self.at_ms == other.at_ms

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Binding(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a job does not fit: the first of its points that does not, and the
    figures there."""

    var point: Int
    """The index of the new job's point."""
    var from_ms: UInt64
    """Where the point starts, from now (the start of the new job's point plus
    its start offset)."""
    var at_ms: UInt64
    """The offset, from now, of the start of the step of the host's total where
    it is largest over the point (or the point's start, when that step began
    before it)."""
    var total: UInt64
    """The host's total there."""
    var new_term: UInt64
    """The new job's figure at the point."""
    var correction: Int64
    """What the corrections add to the total there: the host's and the jobs',
    faded, and what the jobs' reports lift their terms above their curves."""
    var limit: UInt64
    """The limit the total and the new figure exceed together."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the figures of the refusal."""
        writer.write("point ", self.point, " at ", self.at_ms, " ms: total ", self.total)
        writer.write(" + ", self.new_term, " is over ", self.limit)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.point == other.point
            and self.from_ms == other.from_ms
            and self.at_ms == other.at_ms
            and self.total == other.total
            and self.new_term == other.new_term
            and self.correction == other.correction
            and self.limit == other.limit
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct _RawStep(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The sum before it is held at 0, from an offset on."""

    var at: UInt64
    var sum: Int128

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.sum == other.sum

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct _TotalStep(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The total, from an offset on."""

    var at: UInt64
    var total: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.total == other.total

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct _Ruled(Comparable, Copyable, Equatable, Movable):
    """The starts from `lowest` up to `past` a point of the new job rules
    out."""

    var lowest: UInt64
    var past: UInt64

    def __init__(out self, lowest: UInt64, past: UInt64):
        self.lowest = lowest
        self.past = past

    def __eq__(self, other: Self) -> Bool:
        return self.lowest == other.lowest and self.past == other.past

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.lowest != other.lowest:
            return self.lowest < other.lowest
        return self.past < other.past

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


def _add_fade_cuts(mut cuts: GrowMap[UInt64, Bool]):
    """Adds the offsets of the fade table's steps, 0 to 62 s."""
    for step in range(FADE_STEPS + 1):
        cuts.put(UInt64(step) * FADE_STEP_MS, True)


struct HostSum(Copyable, Equatable, Movable):
    """A host's total over the offsets ahead: its jobs' terms, what the
    scheduler books beyond them and the host's own signed term (the module
    docs)."""

    var _terms: List[JobTerm]
    var _leases: UInt64
    var _host: Int64
    # The offsets at which the sum of the terms, the leases and the faded host
    # term changes and its value from each, before it is held at 0, from
    # offset 0; the last holds for ever. Adding a term adds its steps to
    # these, so a term costs its own steps and not a pass over every other
    # term.
    var _raw: List[_RawStep]
    # The offsets at which the total changes and its value from each, from
    # offset 0; the last holds for ever.
    var _steps: List[_TotalStep]

    def __init__(out self, var terms: List[JobTerm], leases: UInt64, host: Int64):
        """The sum of `terms`, `leases` and `host` (the module docs)."""
        self._terms = List[JobTerm](capacity=len(terms))
        self._leases = leases
        self._host = host
        self._raw = List[_RawStep]()
        self._steps = List[_TotalStep]()
        for step in range(FADE_STEPS + 1):
            var at = UInt64(step) * FADE_STEP_MS
            var value = Int128(leases) + Int128(faded(host, at))
            if len(self._raw) == 0 or self._raw[len(self._raw) - 1].sum != value:
                self._raw.append(_RawStep(at, value))
        self._set_steps()
        for i in range(len(terms)):
            self.add(terms[i].copy())

    def add(mut self, var term: JobTerm):
        """Adds a job's term, as a job placed in the same walk is."""
        var cuts = GrowMap[UInt64, Bool]()
        for i in range(len(self._raw)):
            cuts.put(self._raw[i].at, True)
        var start = term.start_ms
        var steps = term._curve.steps()
        for i in range(len(steps)):
            cuts.put(sat_add(steps[i].from_ms, start), True)
            cuts.put(sat_add(steps[i].to_ms, start), True)
        if term._correction != 0:
            _add_fade_cuts(cuts)
        var raw = List[_RawStep]()
        var offsets = cuts.keys()
        for i in range(len(offsets)):
            var at = offsets[i]
            var value = self._raw_at(at) + Int128(term.at(at))
            if len(raw) == 0 or raw[len(raw) - 1].sum != value:
                raw.append(_RawStep(at, value))
        self._raw = raw^
        self._terms.append(term^)
        self._set_steps()

    def terms(self) -> List[JobTerm]:
        """The jobs' terms."""
        return self._terms.copy()

    def leases(self) -> UInt64:
        """What the scheduler holds on the host beyond its jobs, at every
        offset."""
        return self._leases

    def _raw_at(self, s_ms: UInt64) -> Int128:
        """The sum before it is held at 0, `s_ms` ahead."""
        var lo = 0
        var hi = len(self._raw)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._raw[mid].at <= s_ms:
                lo = mid + 1
            else:
                hi = mid
        return self._raw[lo - 1].sum

    def _set_steps(mut self):
        """Sets the total's steps from the sum before it is held at 0."""
        var steps = List[_TotalStep]()
        for i in range(len(self._raw)):
            var total = UInt64(0)
            var sum = self._raw[i].sum
            if sum > Int128(U64_MAX):
                total = U64_MAX
            elif sum > 0:
                total = UInt64(sum)
            if len(steps) == 0 or steps[len(steps) - 1].total != total:
                steps.append(_TotalStep(self._raw[i].at, total))
        self._steps = steps^

    def _step_at(self, s_ms: UInt64) -> Int:
        """The step the total is in at `s_ms`."""
        var lo = 0
        var hi = len(self._steps)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self._steps[mid].at <= s_ms:
                lo = mid + 1
            else:
                hi = mid
        return lo - 1

    def total_at(self, s_ms: UInt64) -> UInt64:
        """The total `s_ms` ahead."""
        return self._steps[self._step_at(s_ms)].total

    def correction_at(self, s_ms: UInt64) -> Int64:
        """What the corrections add to the total `s_ms` ahead: the host's and
        the jobs', each faded, and what the jobs' reports lift their terms
        above their curves (the total's clamps at 0 are not part of it)."""
        var jobs = Int128(0)
        for i in range(len(self._terms)):
            jobs += self._terms[i]._correction_at(s_ms)
        var sum = jobs + Int128(faded(self._host, s_ms))
        if sum > Int128(Int64.MAX):
            return Int64.MAX
        if sum < Int128(Int64.MIN):
            return Int64.MIN
        return Int64(sum)

    def horizon_ms(self) -> UInt64:
        """The offset after which the total no longer changes."""
        return self._steps[len(self._steps) - 1].at

    def max_over(self, from_ms: UInt64, to_ms: UInt64) -> Peak:
        """The largest total over `from_ms..to_ms` (`to_ms` after
        `from_ms`)."""
        var first = self._step_at(from_ms)
        var peak = Peak(self._steps[first].total, from_ms)
        for i in range(first + 1, len(self._steps)):
            var step = self._steps[i]
            if step.at >= to_ms:
                break
            if step.total > peak.total:
                peak = Peak(step.total, step.at)
        return peak

    def peaks(self, width_ms: UInt64, count: Int) -> List[UInt64]:
        """The largest total over each of `count` windows of `width_ms` from
        now, the last one open ended: the window `k` covers offsets `k *
        width_ms` to `(k + 1) * width_ms`, and the last covers every offset
        from `(count - 1) * width_ms` on. No window for a `count` of 0."""
        var width = max64(width_ms, 1)
        var out = List[UInt64]()
        for window in range(count):
            var from_ms = sat_mul(UInt64(window), width)
            var to_ms = U64_MAX
            if window + 1 != count:
                to_ms = sat_add(from_ms, width)
            out.append(self.max_over(from_ms, to_ms).total)
        return out^

    def peak(self) -> Peak:
        """The largest total over all offsets, and the first offset it is
        reached at."""
        return self.max_over(0, U64_MAX)

    def _first_binding(self, new: JobCurve, start_ms: UInt64, limit: UInt64) -> Optional[Binding]:
        """The first point of `new`, started `start_ms` from now, that does not
        fit under `limit`, or None when every point does."""
        var steps = new.steps()
        for point in range(len(steps)):
            var step = steps[point]
            if step.value == 0:
                continue
            var from_ms = sat_add(start_ms, step.from_ms)
            var peak = self.max_over(from_ms, sat_add(start_ms, step.to_ms))
            if UInt128(peak.total) + UInt128(step.value) > UInt128(limit):
                return Optional[Binding](Binding(
                    point,
                    from_ms,
                    peak.at_ms,
                    peak.total,
                    step.value,
                    self.correction_at(peak.at_ms),
                    limit,
                ))
        return None

    def fit(self, new: JobCurve, start_ms: UInt64, limit: UInt64) raises Binding:
        """Whether `new`, started `start_ms` from now, fits under `limit`: at
        every point of it that is above 0, the largest total over the point
        plus the point's figure is at most `limit`. A point of 0 is not tested,
        whatever the host's total there. The first point that does not fit is
        the binding one, which is raised."""
        var found = self._first_binding(new, start_ms, limit)
        if found:
            raise found.take()

    def fullest(self, new: JobCurve) -> UInt64:
        """The largest, over the points of `new` started now, of the largest
        total over the point plus the point's figure: how full the host gets
        with the job on it. The total now for a job that uses nothing."""
        var steps = new.steps()
        if len(steps) == 0:
            return self.total_at(0)
        var most = UInt64(0)
        for i in range(len(steps)):
            var figure = sat_add(self.max_over(steps[i].from_ms, steps[i].to_ms).total, steps[i].value)
            most = max64(most, figure)
        return most

    def earliest_start_from(self, new: JobCurve, limit: UInt64, from_ms: UInt64) -> Optional[UInt64]:
        """The earliest start of `new` at or after `from_ms` from now at which
        it fits under `limit` (`HostSum.fit`); None when it fits at no start
        from `from_ms` on. Past the last step the total is constant, so that is
        when it does not fit even once every job has ended and the fade is
        gone; but where a negative reading correction lowers the total early
        on, it can fit there (so a start from 0 is a start) and at no start from
        a later `from_ms`.

        When `new` does not fit at `from_ms`, each of its points above 0 rules
        out the starts at which the point meets a run of steps whose total is
        over what the point leaves of `limit` (a point over `[from, to)` meets
        a run over `[a, b)` from every start `t` with `a < t + to` and `t +
        from < b`), and the earliest start is the first one no point rules out:
        one pass over the steps a point, whatever the number of steps down."""
        if not self._first_binding(new, from_ms, limit):
            return Optional[UInt64](from_ms)
        var ruled_out = GrowMap[_Ruled, Bool]()
        var points = new.steps()
        for p in range(len(points)):
            var point = points[p]
            if point.value == 0:
                continue
            if point.value > limit:
                return None
            var room = limit - point.value
            var at = 0
            while at < len(self._steps):
                var begins = self._steps[at].at
                var total = self._steps[at].total
                at += 1
                if total <= room:
                    continue
                while at < len(self._steps) and self._steps[at].total > room:
                    at += 1
                var lowest = sat_sub(sat_add(begins, 1), point.to_ms)
                var past = U64_MAX
                if at < len(self._steps):
                    past = sat_sub(self._steps[at].at, point.from_ms)
                ruled_out.put(_Ruled(lowest, past), True)
        var start = from_ms
        var ruled = ruled_out.keys()
        for i in range(len(ruled)):
            if ruled[i].lowest > start:
                break
            start = max64(start, ruled[i].past)
        if start != U64_MAX:
            return Optional[UInt64](start)
        return None

    def __eq__(self, other: Self) -> Bool:
        if len(self._terms) != len(other._terms):
            return False
        for i in range(len(self._terms)):
            if self._terms[i] != other._terms[i]:
                return False
        # The total's steps are set from `_raw`, so they are equal when it is.
        if len(self._raw) != len(other._raw):
            return False
        for i in range(len(self._raw)):
            if self._raw[i] != other._raw[i]:
                return False
        return self._leases == other._leases and self._host == other._host

    def __ne__(self, other: Self) -> Bool:
        return not self == other
