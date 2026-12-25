# =============================================================================
# test_reference.mojo: a naive reference model of one key, and random streams
# checked against it.
#
# The reference keeps every sample and recomputes each answer by scanning the
# whole history; it shares no code with the package's chunked summary. The
# streams also run on generated farms (a host memory that changes from step to
# step) and assert the safety properties directly.
#
# The ported test of crates/js-sizing/src/tests/reference.rs:
# the_crate_agrees_with_the_naive_reference_on_generated_farms.
# =============================================================================

from std.testing import assert_true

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
    Summary,
    MAX_DAY,
    N_MIN,
)


def _key(basis: Basis, cfg: Optional[UInt64]) -> Key:
    var hash = Optional[Cfg]()
    if cfg:
        hash = Cfg(cfg.value())
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), hash)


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


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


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


comptime STEP: UInt64 = 256 * MIB


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64(18446744073709551615)
    return sum


def _max(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a
    return b


def _min(a: UInt64, b: UInt64) -> UInt64:
    if a < b:
        return a
    return b


def _below(host: UInt64) -> UInt64:
    """`host` less one, and 0 for no memory."""
    if host == 0:
        return 0
    return host - 1


def _up(value: UInt64) -> UInt64:
    var steps = value // STEP
    if value % STEP != 0:
        steps += 1
    var product = UInt128(steps) * UInt128(STEP)
    if product > UInt128(18446744073709551615):
        return UInt64(18446744073709551615)
    return UInt64(product)


struct _Sample(Copyable, Movable):
    """One memory sample as contributed."""

    var value: UInt64
    var censored: Bool
    var day: UInt32

    def __init__(out self, value: UInt64, censored: Bool, day: UInt32):
        self.value = value
        self.censored = censored
        self.day = day


struct _Reference(Movable):
    var samples: List[_Sample]
    """Every memory sample as contributed."""
    var cpu_means: List[UInt32]
    """Every kept CPU sample's mean."""
    var cpu_peaks: List[UInt32]
    """Every kept CPU sample's peak; 0 for none."""
    var floor: UInt64
    var anchor: Int
    var floor_day: UInt32
    var events: List[Int]
    """`samples.len()` at each kill event."""
    var until: UInt32
    var last_seen: UInt32

    def __init__(out self, day: UInt32):
        self.samples = List[_Sample]()
        self.cpu_means = List[UInt32]()
        self.cpu_peaks = List[UInt32]()
        self.floor = 0
        self.anchor = 0
        self.floor_day = 0
        self.events = List[Int]()
        self.until = 0
        self.last_seen = day

    def window(self, held: Bool) -> UInt64:
        """The largest of the samples of the nine most recent chunks of 32, by
        `held`; 0 for none."""
        var n = len(self.samples)
        var chunk = 0
        if n > 0:
            chunk = (n - 1) // 32
        var best = UInt64(0)
        for i in range(n):
            if self.samples[i].censored == held and i // 32 + 8 >= chunk:
                best = _max(best, self.samples[i].value)
        return best

    def push(mut self, value: UInt64, censored: Bool, day: UInt32):
        self.samples.append(_Sample(value, censored, day))

    def observe(mut self, run: Run, day: UInt32, b: Bounds):
        var capped = day
        if capped > MAX_DAY:
            capped = MAX_DAY
        if capped > self.last_seen:
            self.last_seen = capped
        var now = self.last_seen
        var trusted = run.wall_us >= 1000000
        var host = b.host_memory
        if run.outcome == Outcome.Success:
            if run.peak_memory_bytes:
                var peak = run.peak_memory_bytes.value()
                if trusted and peak > 0 and peak < host:
                    if run.limit_hits > 0:
                        var need = _min(
                            _max(_sat_add(peak, run.swap_peak_bytes), run.booked_memory_bytes),
                            host - 1,
                        )
                        self.push(need, True, now)
                    elif run.swap_peak_bytes > 0:
                        self.push(_min(_sat_add(peak, run.swap_peak_bytes), host - 1), True, now)
                    else:
                        self.push(peak, False, now)
                    self.decay(now)
        elif run.outcome == Outcome.OwnLimitKill:
            var used = UInt64(0)
            if run.peak_memory_bytes:
                used = run.peak_memory_bytes.value()
            var sample = _min(_max(used, run.booked_memory_bytes), _below(host))
            if sample > 0:
                self.push(sample, False, now)
                self.kill(run, now, b)
        elif run.outcome == Outcome.NodePressureKill:
            if run.peak_memory_bytes and run.peak_memory_bytes.value() > 0:
                var need = _min(_sat_add(run.peak_memory_bytes.value(), run.swap_peak_bytes), _below(host))
                self.push(need, True, now)
        if run.outcome == Outcome.Success and trusted and run.cpu_usage_us > 0:
            var mean = UInt128(run.cpu_usage_us) * 1000 // UInt128(run.wall_us)
            if mean > UInt128(4294967295):
                mean = UInt128(4294967295)
            var quiet = False
            if not run.cpu_held and run.node_cpu_pressure_permille:
                quiet = run.node_cpu_pressure_permille.value() < 100
            if quiet or UInt32(mean) > self.cpu_median(b):
                var peak = UInt32(0)
                if run.cpu_peak_millis:
                    peak = run.cpu_peak_millis.value()
                self.cpu_means.append(UInt32(mean))
                self.cpu_peaks.append(peak)

    def last_32(self, values: List[UInt32]) -> List[UInt32]:
        """The last 32 of `values`, smallest first."""
        var out = List[UInt32]()
        var from_at = 0
        if len(values) > 32:
            from_at = len(values) - 32
        for i in range(from_at, len(values)):
            out.append(values[i])
        # Insertion sort.
        for i in range(1, len(out)):
            var item = out[i]
            var j = i
            while j > 0 and out[j - 1] > item:
                out[j] = out[j - 1]
                j -= 1
            out[j] = item
        return out^

    def cpu_median(self, b: Bounds) -> UInt32:
        """The median booking of the last 32 samples' means; 2000 m while there
        are none."""
        if len(self.cpu_means) == 0:
            if UInt32(2000) < b.node_cpu_millis:
                return 2000
            return b.node_cpu_millis
        var last = self.last_32(self.cpu_means)
        return Self.booked(last[(len(last) + 1) // 2 - 1], b)

    def cpu_estimate(self, b: Bounds) -> UInt32:
        """The CPU estimate by scanning the last 32 samples: the 90th
        percentile of their peaks when five or more have one and it is over
        twice the median booking, else the median booking."""
        var median = self.cpu_median(b)
        var from_at = 0
        if len(self.cpu_peaks) > 32:
            from_at = len(self.cpu_peaks) - 32
        var recent = List[UInt32]()
        for i in range(from_at, len(self.cpu_peaks)):
            if self.cpu_peaks[i] > 0:
                recent.append(self.cpu_peaks[i])
        var peaks = self.last_32(recent)
        var n = len(peaks)
        if n >= 5:
            var tail = peaks[(n * 9 + 9) // 10 - 1]
            if UInt64(tail) > UInt64(2) * UInt64(median):
                return Self.booked(tail, b)
        return median

    @staticmethod
    def booked(millis: UInt32, b: Bounds) -> UInt32:
        var steps = (UInt64(millis) + 249) // 250
        var rounded = steps * 250
        if rounded > 4294967295:
            rounded = 4294967295
        var low = UInt32(250)
        if b.node_cpu_millis < low:
            low = b.node_cpu_millis
        var out = UInt32(rounded)
        if out < low:
            return low
        if out > b.node_cpu_millis:
            return b.node_cpu_millis
        return out

    def kill(mut self, run: Run, now: UInt32, b: Bounds):
        var n = len(self.samples)
        var ceiling = _below(b.host_memory) // STEP * STEP
        var above = _up(_sat_add(run.booked_memory_bytes, 1))
        var candidate = above
        if run.raised_memory_bytes and run.raised_memory_bytes.value() > candidate:
            candidate = run.raised_memory_bytes.value()
        candidate = _min(candidate, ceiling)
        var new_event = run.booked_memory_bytes >= self.floor
        var raised = candidate > self.floor
        self.floor = _max(self.floor, candidate)
        if raised or new_event:
            self.anchor = n
            self.floor_day = now
        if new_event:
            if len(self.events) > 0 and n - self.events[len(self.events) - 1] < 256:
                var until = now + 7
                if until < now:
                    until = 4294967295
                if until > self.until:
                    self.until = until
            self.events.append(n)

    def decay(mut self, now: UInt32):
        var n = len(self.samples)
        var since = UInt32(0)
        if now > self.floor_day:
            since = now - self.floor_day
        var quiet = n - self.anchor >= 256 and since >= 7
        var week = UInt64(0)
        for i in range(n):
            if now >= self.samples[i].day and now - self.samples[i].day < 8:
                week = _max(week, self.samples[i].value)
        var long = self.window(False)
        var heaviest = _max(long, week)
        var doubled = UInt128(heaviest) * 2
        if doubled > UInt128(18446744073709551615):
            doubled = UInt128(18446744073709551615)
        if self.floor > 0 and quiet and UInt64(doubled) < self.floor:
            var half = _up(self.floor // 2)
            if half < GIB:
                self.floor = 0
            else:
                self.floor = half
            self.anchor = n
            self.floor_day = now

    def mixed(self) -> Bool:
        var from_at = 0
        if len(self.samples) > 32:
            from_at = len(self.samples) - 32
        var last = List[UInt64]()
        for i in range(from_at, len(self.samples)):
            last.append(self.samples[i].value)
        if len(last) == 0:
            return False
        for i in range(1, len(last)):
            var item = last[i]
            var j = i
            while j > 0 and last[j - 1] > item:
                last[j] = last[j - 1]
                j -= 1
            last[j] = item
        var median = last[len(last) // 2]
        var quadruple = UInt128(median) * 4
        if quadruple > UInt128(18446744073709551615):
            quadruple = UInt128(18446744073709551615)
        return last[len(last) - 1] > UInt64(quadruple)

    def estimate(self, b: Bounds, day: UInt32, hint: Hint) -> _Answer:
        var n = len(self.samples)
        var nothing = Estimate(0, 0, Level.L1, 0)
        if n < 2 and self.floor == 0:
            return _Answer(False, Fallback.Cold, nothing)
        var ceiling = _below(b.host_memory) // STEP * STEP
        var floor = _min(self.floor, ceiling)
        var now = day
        if self.last_seen > now:
            now = self.last_seen
        if now > MAX_DAY:
            now = MAX_DAY
        var raise_only = now < self.until
        var top = _max(self.window(False), self.window(True))
        var sized = _sat_add(_sat_add(top, (top + 4) // 5 if top <= UInt64(18446744073709551610) else top // 5 + 1), 128 * MIB)
        var memory: UInt64
        if self.mixed():
            memory = _max(_max(b.default_memory, floor), _up(sized))
        else:
            memory = _up(_max(sized, floor))
            if n < 5 or raise_only:
                memory = _max(memory, b.default_memory)
        memory = _max(memory, GIB)
        if hint.memory_bytes:
            memory = _max(memory, hint.memory_bytes.value())
        if memory >= b.host_memory:
            return _Answer(False, Fallback.OverCap, nothing)
        var cpu = self.cpu_estimate(b)
        if hint.cpu_millis and hint.cpu_millis.value() > cpu:
            cpu = hint.cpu_millis.value()
        return _Answer(True, Fallback.Missing, Estimate(memory, cpu, Level.L1, 0))


def _host_of_a_farm(mut rng: Rng) -> UInt64:
    """A random farm: nodes with memory, of which a random subset matches the
    request. The bound is the largest matching node's memory."""
    var nodes = 1 + rng.below(6)
    var sizes: List[UInt64] = [2, 4, 8, 16, 33, 64, 256, 512]
    var best = UInt64(0)
    for _ in range(Int(nodes)):
        var size = sizes[Int(rng.below(8))] * GIB
        if size > best:
            best = size
    return best


def _random_run(mut rng: Rng, host: UInt64) -> Run:
    var ladder: List[UInt64] = [GIB, 2 * GIB, 4 * GIB, 8 * GIB, 16 * GIB, 32 * GIB]
    var booked: UInt64
    if rng.below(4) == 0:
        booked = rng.size(host)
    else:
        booked = ladder[Int(rng.below(6))]
    var favourite: List[UInt64] = [500 * MIB, GIB, 3 * GIB, 6 * GIB, 9 * GIB, host // 2]
    var peak: UInt64
    if rng.below(3) == 0:
        peak = rng.size(host)
    else:
        var pick = favourite[Int(rng.below(6))]
        peak = pick + rng.below(3) * MIB
    var outcomes: List[Outcome] = [
        Outcome.Success,
        Outcome.Success,
        Outcome.Success,
        Outcome.Success,
        Outcome.OwnLimitKill,
        Outcome.NodePressureKill,
        Outcome.Failed,
        Outcome.Lost,
        Outcome.Cancelled,
    ]
    var outcome = outcomes[Int(rng.below(9))]
    var wall_us = UInt64(2000000)
    if rng.below(6) == 0:
        wall_us = rng.size(3000000)
    var measured = Optional[UInt64]()
    if rng.below(10) != 0:
        measured = peak
    var raised = Optional[UInt64]()
    if rng.below(3) != 0:
        raised = rng.size(host)
    var limit_hits = rng.below(8) // 7
    var swap = UInt64(0)
    var swap_pick = rng.below(10)
    if swap_pick == 9:
        swap = rng.size(host)
    elif swap_pick == 8:
        swap = UInt64(18446744073709551615)
    var cpu_usage_us = UInt64(0)
    if rng.below(4) != 0:
        cpu_usage_us = rng.size(40000000)
    var pressure = Optional[UInt16]()
    if rng.below(5) != 0:
        pressure = UInt16(rng.below(300))
    var held = rng.below(4) == 0
    var cpu_peak = Optional[UInt32]()
    if rng.below(3) == 0:
        cpu_peak = UInt32(rng.below(16000))
    return Run(outcome, wall_us, measured, booked, raised, limit_hits, swap, cpu_usage_us, cpu_peak, pressure, held)


def _require(ok: Bool, seed: Int, step: Int, what: String) raises:
    if not ok:
        raise Error("seed " + String(seed) + " step " + String(step) + ": " + what)


def test_the_crate_agrees_with_the_naive_reference_on_generated_farms() raises:
    for seed in range(1, 41):
        var rng = Rng(UInt64(seed) * 0x9E3779B97F4A7C15)
        var k = _key(Basis.Cgroup, None)
        var s = Summaries()
        var reference = _Reference(10)
        var day = UInt32(10)
        for step in range(500):
            var jump = UInt32(rng.below(3)) // 2
            if rng.below(40) == 0:
                jump += 8
            day += jump
            var host = _host_of_a_farm(rng)
            var defaults: List[UInt64] = [0, GIB, 4 * GIB, 7 * GIB]
            var cpus: List[UInt32] = [500, 4000, 64000]
            var b = Bounds(defaults[Int(rng.below(4))], host, cpus[Int(rng.below(3))])
            var run = _random_run(rng, host)
            _ = s.observe(k, run, Day(day), b)
            reference.observe(run, day, b)
            var hint = Hint()
            if rng.below(4) == 0:
                hint = Hint(rng.size(host), UInt32(rng.below(9000)))
            var got = _ask(s, k, Day(day), b, hint)
            var want = reference.estimate(b, day, hint)
            if got.ok and want.ok:
                _require(got.est.memory_bytes == want.est.memory_bytes, seed, step, "memory")
                _require(got.est.cpu_millis == want.est.cpu_millis, seed, step, "cpu")
                _require(got.est.memory_bytes < host, seed, step, "under the host")
                _require(got.est.memory_bytes >= s.key_floor(k, b), seed, step, "over the floor")
                if hint.memory_bytes:
                    _require(got.est.memory_bytes >= hint.memory_bytes.value(), seed, step, "memory hint")
                if hint.cpu_millis:
                    _require(got.est.cpu_millis >= hint.cpu_millis.value(), seed, step, "cpu hint")
                if _summary(s, k).samples() < N_MIN:
                    _require(got.est.memory_bytes >= b.default_memory, seed, step, "default")
                var ceiling = _below(host) // STEP * STEP
                if run.outcome == Outcome.OwnLimitKill and run.booked_memory_bytes < ceiling:
                    _require(got.est.memory_bytes > run.booked_memory_bytes, seed, step, "kill")
            else:
                _require(got.ok == want.ok, seed, step, "ok")
                _require(got.fallback == want.fallback, seed, step, "fallback")
            _require(s.key_floor(k, b) < host, seed, step, "floor under the host")


def main() raises:
    test_the_crate_agrees_with_the_naive_reference_on_generated_farms()
    print("test_reference: PASS")
