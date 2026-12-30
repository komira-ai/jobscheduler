# =============================================================================
# class_curve.mojo: a class's curve (`ClassCurve`): what its kept runs used at
# each point of their age, read for a job of any age as a `JobCurve`.
#
# The port of `crates/js-sizing/src/class_curve.rs`.
#
# A class's curve is its kept runs' own series (`RunCurves`) at one period: 128
# points of `period_secs` seconds, the smallest power of two that covers the
# longest kept run in 128 points and is no finer than any kept run's own
# granularity. A run is brought to the period by combining its points in pairs
# as the agent does, never by interpolation: a CPU point is the mean of the
# points it replaces, weighted by the time each covers (the last covers only
# what the run lived), a memory point their maximum. A run has a point at the
# period for each period it reached, and none after: it reaches point `j` when
# `j` periods are less than its length.
#
# A CPU point is the mean of the kept runs still running there, each by the
# decay weight its profile gives it (the most recent run weighs most): a run
# counts at point `j` when it reached it, and a run that ended before a point is
# left out of it, never counted 0. When none of the runs a mean is over has a
# weight, they weigh alike.
#
# A memory point is the largest, over the lengths the kept runs reach past it,
# of that weighted mean over the runs at least that long. A job that is young
# does not know yet which of its class's runs it is like, and the runs that go
# on to the later points are the ones it would be if it goes on: of nine runs of
# 2 s at 1 GiB and one of 40 s at 46.5 GiB, a new job is charged 46.5 GiB from
# its first second (the mean of the ten, 5.5 GiB, is what let six such jobs
# share a host until the five older ones ended), and of a 10 s run at 300 MiB
# and a 30 s run at 100 MiB it is charged their mean, 200 MiB, for 10 s, the
# longer run holding less. The figure is a mean of what runs used, so it is
# never above the largest run, and never below the mean of the runs still
# running there (the lengths it is the largest over include the point's own).
#
# A run that reached point `j` was at least `j` periods long, so a point's
# figure is the same whatever the age of the job it is read for: a job of age
# `t` reads the curve from the point it is in, and what it is charged at a
# moment of its age does not change as it outlives the shorter runs. When no
# kept run is `t` long the job has outlived all of them and has no curve.
#
# `ClassCurve.at_ended0` reads the curve as placement once did: a job of age `t`
# is the mean over the kept runs at least `t` long, a run that ended counting 0
# at each point past its end. Nothing places by it; the record of what a host's
# sum predicted measures it beside the curve placement reads.
#
# A CPU figure leaves in millicores and a memory figure in bytes, rounded to the
# nearest (half up) once, from the weighted mean; there is no floor, margin or
# percentile. A run's CPU point enters the mean to 2^-32 of a millicore, rounded
# up: the mean is exact whenever the points are (the agent's sixteenths over
# whole periods are), and a mean that is exactly half a millicore of points that
# are not rounds up as it should; a mean that falls short of a half by less than
# the 2^-32 of a millicore a point can be off by also rounds up.
#
# What the port does differently from Rust: `ClassCurve.of` answers an
# `Optional`, and the kept runs are in a list of `_CurveRun`s the curve builds
# itself.
# =============================================================================

from ._arith import U64_MAX
from .curve_runs import series_of_kept
from .job_curve import JobCurve
from .profile import Profile
from .profile_base import Combine
from .run_curves import Pt, RunCurves, period_of
from .tail_spans import TailSpans

# The fraction bits a run's point is held to in the weighted mean.
comptime FRACTION_BITS: UInt128 = 32


def _rounded(total: UInt128, weight: UInt128) -> UInt64:
    """`total` over `weight` (each in `FRACTION_BITS` fraction bits), rounded to
    the nearest, half up."""
    var whole = weight << FRACTION_BITS
    var mean = (2 * total + whole) // (2 * whole)
    if mean > UInt128(U64_MAX):
        return U64_MAX
    return UInt64(mean)


struct _CurveRun(Copyable, Equatable, Movable):
    """One kept run at the class's period."""

    var weight: UInt64
    """The run's decay weight (Q32)."""
    var length_ms: UInt64
    """How long the run lasted, in milliseconds."""
    var points: List[Pt]
    """The run's points at the period: one for each period it reached."""

    def __init__(out self, weight: UInt64, length_ms: UInt64, var points: List[Pt]):
        """A run of this weight and length at the period."""
        self.weight = weight
        self.length_ms = length_ms
        self.points = points^

    def __eq__(self, other: Self) -> Bool:
        if len(self.points) != len(other.points):
            return False
        for i in range(len(self.points)):
            if self.points[i] != other.points[i]:
                return False
        return self.weight == other.weight and self.length_ms == other.length_ms

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct ClassCurve(Copyable, Equatable, Movable):
    """A class's kept runs of one resource at the class's period."""

    var _combine: Combine
    var _period_secs: UInt16
    var _runs: List[_CurveRun]

    def __init__(out self, combine: Combine, period_secs: UInt16, var runs: List[_CurveRun]):
        """A curve of these runs at this period; `ClassCurve.of` builds it."""
        self._combine = combine
        self._period_secs = period_secs
        self._runs = runs^

    @staticmethod
    def of(profile: Profile, runs: RunCurves, spans: TailSpans, at_ms: UInt64) -> Optional[Self]:
        """The curve of the class `profile` keeps, as its runs weigh at
        `at_ms`: the series `runs` keeps for each kept run, or the profile's
        own record of it (`completed`, with `spans`, the class's memory tail
        spans, which a CPU curve ignores). None for a profile with no kept
        run."""
        var series = series_of_kept(profile, runs, spans)
        if len(series) == 0:
            return None
        var period_secs = period_of(series)
        var combine = profile.unit.combine
        var weights = profile.weights(at_ms)
        var kept = List[_CurveRun]()
        for i in range(len(series)):
            kept.append(_CurveRun(
                weights[i],
                series[i].run.run_ms,
                series[i].run.at_period(UInt32(period_secs), combine),
            ))
        return Optional[Self](Self(combine, period_secs, kept^))

    def period_secs(self) -> UInt16:
        """The seconds a point of the curve covers."""
        return self._period_secs

    def runs(self) -> Int:
        """Kept runs the curve is read from."""
        return len(self._runs)

    def at(self, age_ms: UInt64) -> Optional[JobCurve]:
        """The curve of a job `age_ms` old (the module docs): from the point
        the job is in on, each point over the kept runs that reached it, the
        runs that had ended left out: for CPU their weighted mean, for memory
        the largest weighted mean over the runs at least as long as one of
        them. It ends where the longest run ends. None when no kept run is
        `age_ms` long: the job has outlived every one."""
        return self._mean_at(age_ms, False)

    def at_ended0(self, age_ms: UInt64) -> Optional[JobCurve]:
        """The curve of a job `age_ms` old as placement once read it (the module
        docs): each point the weighted mean of the kept runs at least `age_ms`
        long, a run that ended before the point counting 0 there. For measuring
        against `ClassCurve.at`, not for placing. None when no kept run is that
        long."""
        return self._mean_at(age_ms, True)

    def _mean_at(self, age_ms: UInt64, ended0: Bool) -> Optional[JobCurve]:
        """The curve of a job `age_ms` old: each point read over the kept runs
        that reached it (`ClassCurve.at`), or, when `ended0` is set, the mean
        over the runs at least `age_ms` long, a run that ended counting 0."""
        var counted = List[Int]()
        var any_long = False
        for i in range(len(self._runs)):
            if self._runs[i].length_ms >= age_ms:
                any_long = True
            if (not ended0) or self._runs[i].length_ms >= age_ms:
                counted.append(i)
        if not any_long:
            return None
        var period_ms = UInt64(self._period_secs) * 1000
        var first = age_ms // period_ms
        var last = 0
        for i in range(len(counted)):
            if len(self._runs[counted[i]].points) > last:
                last = len(self._runs[counted[i]].points)
        var values = List[UInt64]()
        var point = first
        if ended0 or self._combine != Combine.Max:
            while point < UInt64(last):
                values.append(self._mean_of(counted, Int(point), not ended0))
                point += 1
        else:
            var longest_first = self._longest_first(counted)
            while point < UInt64(last):
                values.append(self._longest_mean_of(longest_first, Int(point)))
                point += 1
        return Optional[JobCurve](JobCurve(period_ms, age_ms % period_ms, values^))

    def _mean_of(self, counted: List[Int], point: Int, survivors: Bool) -> UInt64:
        """The weighted mean of point `point` over `counted`, or over those of
        them that reached it when `survivors` is set, rounded to the nearest
        (half up) in the output unit. The runs it is over weigh alike when none
        has a weight."""
        var over = List[Int]()
        for i in range(len(counted)):
            if (not survivors) or len(self._runs[counted[i]].points) > point:
                over.append(counted[i])
        var sum = UInt128(0)
        for i in range(len(over)):
            sum += UInt128(self._runs[over[i]].weight)
        var alike = sum == 0
        var total = UInt128(0)
        var weights = UInt128(0)
        for i in range(len(over)):
            var weight = UInt128(self._runs[over[i]].weight)
            if alike:
                weight = 1
            var figure = UInt128(0)
            if point < len(self._runs[over[i]].points):
                figure = self._figure(self._runs[over[i]].points[point])
            total += weight * figure
            weights += weight
        return _rounded(total, weights)

    def _longest_first(self, counted: List[Int]) -> List[Int]:
        """`counted` with the longest run first (a stable order)."""
        var sorted = List[Int]()
        for i in range(len(counted)):
            var at = len(sorted)
            var length = len(self._runs[counted[i]].points)
            while at > 0 and len(self._runs[sorted[at - 1]].points) < length:
                at -= 1
            sorted.insert(at, counted[i])
        return sorted^

    def _longest_mean_of(self, longest_first: List[Int], point: Int) -> UInt64:
        """Point `point` of the curve: the largest, over the lengths
        `longest_first` (the kept runs, longest first) reach past the point, of
        the weighted mean of the point over the runs at least that long, each
        rounded as `_mean_of` rounds; 0 when no run reached it."""
        var weight = UInt128(0)
        var total = UInt128(0)
        var count = UInt128(0)
        var plain = UInt128(0)
        var most = UInt64(0)
        for at in range(len(longest_first)):
            var run = longest_first[at]
            if len(self._runs[run].points) <= point:
                break
            var figure = self._figure(self._runs[run].points[point])
            weight += UInt128(self._runs[run].weight)
            total += UInt128(self._runs[run].weight) * figure
            count += 1
            plain += figure
            var length = len(self._runs[run].points)
            var last_of_length = at + 1 == len(longest_first)
            if not last_of_length:
                last_of_length = len(self._runs[longest_first[at + 1]].points) != length
            if last_of_length:
                var mean = _rounded(plain, count)
                if weight != 0:
                    mean = _rounded(total, weight)
                if mean > most:
                    most = mean
        return most

    def _figure(self, point: Pt) -> UInt128:
        """A point's figure in the output unit (millicores or bytes) to
        `FRACTION_BITS` fraction bits, a CPU figure that is not a whole number
        of them rounded up: a mean that is exactly half a millicore over such
        figures then reaches the half and rounds up, where figures rounded down
        would leave it just below."""
        if self._combine == Combine.Mean:
            var num = (point.num * 1000) << FRACTION_BITS
            var den = point.den * 16
            return (num + den - 1) // den
        return (point.num << 20) << FRACTION_BITS

    def __eq__(self, other: Self) -> Bool:
        if len(self._runs) != len(other._runs):
            return False
        for i in range(len(self._runs)):
            if self._runs[i] != other._runs[i]:
                return False
        return self._combine == other._combine and self._period_secs == other._period_secs

    def __ne__(self, other: Self) -> Bool:
        return not self == other
