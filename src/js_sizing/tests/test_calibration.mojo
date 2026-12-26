# =============================================================================
# test_calibration.mojo: how often the next run exceeds the build-host limit of
# the estimate (1.5 x the booking + 512 MiB), by distribution and by number of
# samples seen. `EPSILON` is the declared bound, in tenths of a percent.
#
# The ported test of crates/js-sizing/src/tests/calibration.rs:
# the_kill_rate_stays_within_the_declared_bound.
# =============================================================================

from std.math import cos, exp, log, sqrt

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    MIB,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
)


comptime DAY = Day(100)


def _key(basis: Basis, cfg: Optional[UInt64]) -> Key:
    var hash = Optional[Cfg]()
    if cfg:
        hash = Cfg(cfg.value())
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), hash)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


struct _Answer(Copyable, Movable):
    """What `Summaries.estimate` answered: an estimate, or the fallback it
    raised."""

    var ok: Bool
    var fallback: Fallback
    var est: Estimate

    def __init__(out self, ok: Bool, fallback: Fallback, est: Estimate):
        self.ok = ok
        self.fallback = fallback
        self.est = est


def _ask(s: Summaries, key: Key, day: Day, bounds: Bounds, hint: Hint) -> _Answer:
    try:
        return _Answer(True, Fallback.Missing, s.estimate(key, day, bounds, hint))
    except e:
        return _Answer(False, e, Estimate(0, 0, Level.L1, 0))


struct Rng(Movable):
    """A small deterministic generator (xorshift64): the tests are repeatable
    and the package itself stays free of randomness."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state

    def below(mut self, n: UInt64) -> UInt64:
        return self.next() % n

    def size(mut self, scale: UInt64) -> UInt64:
        """Mostly a plausible size, sometimes an extreme."""
        var pick = self.below(20)
        if pick == 0:
            return UInt64(18446744073709551615)
        if pick == 1:
            return 0
        var bound = scale * 2
        if scale > UInt64(9223372036854775807):
            bound = UInt64(18446744073709551615)
        if bound < 1:
            bound = 1
        return self.below(bound)


comptime TRIALS = 10000
comptime TWO_53: Float64 = 9007199254740992.0
comptime PI: Float64 = 3.141592653589793


def _build_host_limit(booked: UInt64) -> UInt64:
    """The build-host limit of a booking: half as much again plus 512 MiB."""
    return booked + booked // 2 + 512 * MIB


def _unit(mut rng: Rng) -> Float64:
    """Uniform in (0, 1)."""
    return (Float64(rng.next() >> 11) + 0.5) / TWO_53


def _normal(mut rng: Rng) -> Float64:
    """Standard normal (Box-Muller)."""
    var a = _unit(rng)
    var b = _unit(rng)
    return sqrt(-2.0 * log(a)) * cos(2.0 * PI * b)


def _draw(mut rng: Rng, sigma: Float64, tail: Bool) -> UInt64:
    """Peaks are lognormal around 1 GiB; a mixture has a 3% tail four times
    larger."""
    var peak = Float64(GIB) * exp(sigma * _normal(rng))
    if tail and _unit(rng) < 0.03:
        peak *= 4.0
    var out = UInt64(peak)
    if out < MIB:
        return MIB
    return out


def _kill_rate(sigma: Float64, tail: Bool, seen: Int, seed: UInt64) -> UInt64:
    """The fraction (in tenths of a percent, rounded up) of trials in which the
    run after `seen` samples needs more than the limit of the booking the
    package gives it."""
    var b = Bounds.default()
    b.host_memory = UInt64(1) << 40
    var rng = Rng(seed)
    var kills = 0
    var k = _key(Basis.Cgroup, None)
    for _ in range(TRIALS):
        var s = Summaries()
        for _ in range(seen):
            var run = _success(_draw(rng, sigma, tail))
            run.booked_memory_bytes = UInt64(1) << 38
            _ = s.observe(k, run, DAY, b)
        var booked = b.default_memory
        var answer = _ask(s, k, DAY, b, Hint())
        if answer.ok:
            booked = answer.est.memory_bytes
        if _draw(rng, sigma, tail) > _build_host_limit(booked):
            kills += 1
    return UInt64((kills * 1000 + TRIALS - 1) // TRIALS)


def test_the_kill_rate_stays_within_the_declared_bound() raises:
    var sigmas: List[Float64] = [0.1, 0.3, 0.6, 1.0, 0.1, 0.3, 0.6, 1.0]
    var counts: List[Int] = [3, 4, 5, 10, 32]
    var epsilon: List[List[UInt64]] = [
        [1, 1, 1, 1, 1],
        [1, 1, 2, 2, 1],
        [2, 2, 18, 8, 3],
        [35, 34, 63, 38, 36],
        [1, 1, 30, 27, 12],
        [2, 2, 21, 17, 9],
        [10, 8, 32, 18, 9],
        [43, 41, 68, 45, 43],
    ]
    for row in range(8):
        for col in range(5):
            var rate = _kill_rate(sigmas[row], row >= 4, counts[col], UInt64(11 + row))
            if rate > epsilon[row][col]:
                raise Error(
                    "row " + String(row) + " after " + String(counts[col])
                    + " samples: " + String(rate) + " per mille > "
                    + String(epsilon[row][col])
                )


def main() raises:
    test_the_kill_rate_stays_within_the_declared_bound()
    print("test_calibration: PASS")
