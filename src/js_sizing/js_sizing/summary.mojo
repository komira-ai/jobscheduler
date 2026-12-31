# =============================================================================
# summary.mojo: the per-key summary: what is kept, how a run enters it, what it
# estimates.
#
# The port of `crates/js-sizing/src/summary.rs`.
#
# What the port does differently from Rust:
#
#   - The fixed arrays of a summary are `List`s of fixed length (`SLOTS` = 9,
#     `RING` = 32, `DAYS` = 8), made full of zeros and never grown.
#   - The fields and the crate-private methods (`memory`, `cpu`,
#     `peak_memory`, ...) are public, as Mojo has no crate-private
#     visibility; the stored form of a summary is `js_sizing.codec`
#     (`encode_summary`, `decode_summary`), which reads the fields.
#   - Sorting is a small insertion sort of at most 32 numbers.
#   - The lower bounds of a summary (`LowerBounds`, `Summary.memory_lower_bound`)
#     are an `Optional[LowerBounds]` where Rust holds an `Option<Box<..>>`; their
#     stored record is `js_sizing.codec` (`encode_bounds`, `with_bounds`).
# =============================================================================

from ._arith import (
    U32_MAX,
    div_ceil,
    max64,
    min64,
    round_up,
    sat_add,
    sat_mul,
    sat_mul32,
    sat_sub,
    sat_sub32,
)
from .key import Basis, Day
from .run import Bounds, CpuSample, Discard, Observed, Outcome, Run
from .units import GIB, MIB

# The smallest memory estimate.
comptime MIN_MEMORY: UInt64 = GIB
# Samples before the estimate may go below the default booking.
comptime N_MIN: UInt64 = 5
# Samples before there is an estimate at all (unless a kill left a floor).
comptime MIN_SAMPLES: UInt64 = 2
# A run shorter than this (one second) is not a trusted measurement.
comptime MIN_WALL_US: UInt64 = 1000000
comptime CHUNK_RUNS: UInt64 = 32
# Runs a floor must have gone unchallenged by the heavy mode before it halves;
# also the span of the long maximum.
comptime DECAY_RUNS: UInt64 = CHUNK_RUNS * 8
# Days a floor must also have stood before it halves.
comptime DECAY_DAYS: UInt32 = 7
# Two own-limit kill events within this many runs make a key raise-only.
comptime KILL_WINDOW_RUNS: UInt64 = 256
# Days a key stays raise-only after its second kill event.
comptime RAISE_ONLY_DAYS: UInt32 = 7
# CPU is never booked below this: one 250 m step, so a 0.3-core action costs
# 500 m.
comptime CPU_MIN_MILLIS: UInt32 = 250
# What a key with no CPU sample is counted at when a pressured sample is
# compared with its estimate: two cores, the measured mean parallelism of an
# unlearned action.
comptime COLD_CPU_MILLIS: UInt32 = 2000
# A CPU sample whose contention (`Run.node_cpu_pressure_permille`, tenths of a
# percent) is below this is always kept (unless held at a ceiling). At or above
# it, or with no reading, wall inflates under contention and the ratio
# understates the demand: the sample is kept only when it exceeds the key's
# current estimate, so it can only raise it.
comptime CPU_PRESSURE_MAX_PERMILLE: UInt16 = 100
# A key is mixed when the largest of its last 32 samples is over this many
# times their median.
comptime MIXED_RATIO: UInt64 = 4
# A key's CPU has a heavy tail when the 90th percentile of its runs' peaks
# (`Run.cpu_peak_millis`) is over this many times the median of their means:
# such a key books that percentile of its peaks (`Summary.cpu`).
comptime TAIL_RATIO: UInt32 = 2
# The percentile of the peaks a heavy-tail key books, in thousandths: the 90th.
comptime TAIL_PERMILLE: Int = 900
# The percentile of a key's last 32 memory samples its own booking follows
# (`Summaries.peak_memory`), in thousandths: the 95th, nearest-rank. Under 20
# samples that is the largest; from 20 on, the second largest, so one outlier
# run no longer holds the key's booking up. A heavy mode older than these 32
# still books while runs in two chunks of the long span reached it
# (`Summary.returning_max`).
comptime PEAK_PERMILLE: Int = 950
# The fewest of a key's last 32 CPU samples that must carry a peak before its
# tail is judged: below it the key books the median of its means, whatever its
# peaks.
comptime TAIL_MIN_PEAKS: Int = 5
# The latest day a summary accepts (about 2,700 years of days): later days are
# clamped, and a stored row beyond it is corrupt.
comptime MAX_DAY: UInt32 = 1000000
# The most minutes of a lease's life the placement score looks at: `H`, the
# horizon of the placement predicate. `Summary.life_minutes` is clamped to
# `1..=LIFE_HORIZON`.
comptime LIFE_HORIZON: UInt8 = 30

# The most samples a stored row may claim (far beyond any real count).
comptime MAX_SAMPLES: UInt64 = 1 << 48

comptime MEMORY_STEP: UInt64 = 256 * MIB
# Eight full chunks and the one being filled.
comptime SLOTS: Int = 9
comptime RING: Int = 32
# Days kept in `day_max`: today and the seven before.
comptime DAYS: Int = 8
comptime SLACK: UInt64 = 128 * MIB
comptime CPU_STEP: UInt32 = 250


def _zeros64(count: Int) -> List[UInt64]:
    var out = List[UInt64](capacity=count)
    for _ in range(count):
        out.append(0)
    return out^


def _zeros32(count: Int) -> List[UInt32]:
    var out = List[UInt32](capacity=count)
    for _ in range(count):
        out.append(0)
    return out^


def _zeros8(count: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=count)
    for _ in range(count):
        out.append(0)
    return out^


def _sort64(mut values: List[UInt64]):
    """Sorts `values` ascending (insertion sort; never more than 32)."""
    for i in range(1, len(values)):
        var item = values[i]
        var j = i
        while j > 0 and values[j - 1] > item:
            values[j] = values[j - 1]
            j -= 1
        values[j] = item


def _sort32(mut values: List[UInt32]):
    """Sorts `values` ascending (insertion sort; never more than 32)."""
    for i in range(1, len(values)):
        var item = values[i]
        var j = i
        while j > 0 and values[j - 1] > item:
            values[j] = values[j - 1]
            j -= 1
        values[j] = item


def _min_int(a: UInt64, b: Int) -> Int:
    """The smaller of a count and a bound, as an `Int`."""
    if a < UInt64(b):
        return Int(a)
    return b


def cpu_millis(run: Run) -> UInt32:
    """The run's CPU sample in millicores: its mean parallelism (CPU time over
    wall time), capped to `UInt32` so the cast cannot truncate."""
    var millis = UInt128(run.cpu_usage_us) * 1000 // UInt128(run.wall_us)
    if millis > UInt128(U32_MAX):
        return U32_MAX
    return UInt32(millis)


def percentile(var values: List[UInt32], permille: Int) -> UInt32:
    """The nearest-rank `permille`th percentile of `values` (the
    `ceil(permille / 1000 * n)`-th smallest). Every caller holds at least one
    value."""
    _sort32(values)
    var rank = div_ceil(UInt64(len(values) * permille), 1000)
    var at = Int(rank)
    if at > 0:
        at -= 1
    return values[at]


def minutes_reached(run: Run) -> UInt8:
    """The last minute (0-indexed) a run reached: its wall time in whole
    minutes, saturating at 255. A run under a minute reached minute 0."""
    var minutes = run.wall_us // 60000000
    if minutes > 255:
        return 255
    return UInt8(minutes)


def sized(sample: UInt64) -> UInt64:
    """A memory sample with the usual margin: `1.2 * sample + 128 MiB` in
    integer arithmetic (`sample + ceil(sample / 5)`), saturating; not yet
    rounded to a step."""
    return sat_add(sat_add(sample, div_ceil(sample, 5)), SLACK)


@fieldwise_init
struct KillFloor(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What an own-limit kill does to a floor: the new floor, and whether the
    kill opens a new kill event."""

    var floor: UInt64
    """The floor after the kill: never below the one before it."""
    var raised: Bool
    """Whether the kill raised the floor."""
    var new_event: Bool
    """Whether the kill is a new event. A kill of an attempt booked below the
    floor already in force was granted before that floor was set, so it
    belongs to the event that set it."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.floor == other.floor
            and self.raised == other.raised
            and self.new_event == other.new_event
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def kill_floor(
    current: UInt64, booked: UInt64, raised: Optional[UInt64], host_memory: UInt64
) -> KillFloor:
    """The floor after an own-limit kill of an attempt booked at `booked`, when
    `current` is the floor in force (0: none), the caller's ladder retries at
    `raised`, and the largest live node that could run the attempt has
    `host_memory`. The retry books the ladder's next rung; with none given, the
    first step above the booking. The floor stays strictly below `host_memory`
    (`floor_ceiling`): a booking at a node's whole memory owns the node, and
    that stays the digest floor's business."""
    var above = round_up(sat_add(booked, 1), MEMORY_STEP)
    var candidate = above
    if Bool(raised) and raised.value() > candidate:
        candidate = raised.value()
    candidate = min64(candidate, floor_ceiling(host_memory))
    return KillFloor(max64(current, candidate), candidate > current, booked >= current)


def floor_ceiling(host_memory: UInt64) -> UInt64:
    """The largest key floor under a node of `host_memory` bytes: the biggest
    256 MiB step strictly below it (0 for a node of no memory)."""
    return sat_sub(host_memory, 1) // MEMORY_STEP * MEMORY_STEP


struct LowerBounds(Copyable, Equatable, Movable):
    """The lower bounds of a summary's last 32 runs that gave a memory sample or
    a lower bound (`Summary.memory_lower_bound`), held apart from the summary so
    that a key none of whose recent runs was cancelled or lost keeps none."""

    var ring: List[UInt64]
    """Run `i` of them (counted from 0 over both, `n_total + runs` in all) is
    slot `i % 32`, which holds its lower bound and 0 for a sample, so a bound
    leaves the ring once 32 later runs gave either. At least one slot is above
    0."""
    var runs: UInt64
    """Runs that gave a lower bound since the ring was last empty."""

    def __init__(out self):
        """No bound and no run."""
        self.ring = _zeros64(RING)
        self.runs = 0

    def __init__(out self, var ring: List[UInt64], runs: UInt64):
        """Bounds with this ring and count of runs."""
        self.ring = ring^
        self.runs = runs

    def __eq__(self, other: Self) -> Bool:
        return self.ring == other.ring and self.runs == other.runs

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def bound_slot(samples: UInt64, bounds: UInt64) -> Int:
    """The slot of a lower bounds' ring that the next run giving a sample or a
    bound takes, after `samples` samples and `bounds` bounds."""
    return Int((samples + bounds) % UInt64(RING))


def _bounds_eq(a: Optional[LowerBounds], b: Optional[LowerBounds]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if Bool(a):
        return a.value() == b.value()
    return True


struct Summary(Copyable, Equatable, Movable):
    """Everything the estimator keeps for one key (about 850 bytes, and 264
    more on the heap for a key with lower bounds, which the stores' byte bounds
    do not count)."""

    var _basis: Basis
    var n_total: UInt64
    """Memory samples seen (kills and held successes included)."""
    var chunk_max: List[UInt64]
    """Maximum of each chunk of 32 measured (not held) memory samples, slot
    `chunk % 9`."""
    var chunk_held: List[UInt64]
    """Maximum of each chunk's held samples, lower bounds of a run's need
    (`max(peak, limit)` of a run that reached its limit, its peak plus its swap
    peak for one that swapped), sized with the usual margin."""
    var ring: List[UInt64]
    """The last 32 samples as contributed, for the dispersion test."""
    var bounds: Optional[LowerBounds]
    """The lower bounds of the last 32 runs that gave a memory sample or a lower
    bound, None when none of them gave a bound (`Summary.memory_lower_bound`)."""
    var day_stamp: List[UInt32]
    """The day each `day_max` slot was last written (slot `day % 8`)."""
    var day_max: List[UInt64]
    """Largest sample of that day."""
    var cpu_n: UInt64
    """CPU samples seen."""
    var cpu_ring: List[UInt32]
    """The last 32 CPU samples, in millicores."""
    var cpu_peak_ring: List[UInt32]
    """For each sample in `cpu_ring`, the peak of its run in millicores; 0 when
    the run had none measured. Parallel to `cpu_ring`."""
    var minute_ring: List[UInt8]
    """For each run in `ring`, the last minute (0-indexed) it reached: its wall
    time in whole minutes, saturating at 255. Parallel to `ring`."""
    var _oom_floor: UInt64
    """The memory a retry after an own-limit kill needs at least (0: none)."""
    var floor_anchor: UInt64
    """`n_total` when `oom_floor` was last raised or halved."""
    var floor_day: Day
    """The day `oom_floor` was last raised or halved."""
    var last_kill_n: Optional[UInt64]
    """`n_total` at the latest own-limit kill event."""
    var raise_only_until: Day
    """The key is raise-only on every day before this one."""
    var _last_seen: Day

    def __init__(out self, basis: Basis, now: Day):
        """An empty summary for `basis`, first seen on `now`."""
        self._basis = basis
        self.n_total = 0
        self.chunk_max = _zeros64(SLOTS)
        self.chunk_held = _zeros64(SLOTS)
        self.ring = _zeros64(RING)
        self.bounds = None
        self.day_stamp = _zeros32(DAYS)
        self.day_max = _zeros64(DAYS)
        self.cpu_n = 0
        self.cpu_ring = _zeros32(RING)
        self.cpu_peak_ring = _zeros32(RING)
        self.minute_ring = _zeros8(RING)
        self._oom_floor = 0
        self.floor_anchor = 0
        self.floor_day = Day(0)
        self.last_kill_n = None
        self.raise_only_until = Day(0)
        self._last_seen = now

    def basis(self) -> Basis:
        """The instrument this summary's samples come from."""
        return self._basis

    def samples(self) -> UInt64:
        """Memory samples seen."""
        return self.n_total

    def oom_floor(self) -> UInt64:
        """The memory floor an own-limit kill left (0: none)."""
        return self._oom_floor

    def last_seen(self) -> Day:
        """The last day this summary saw a run."""
        return self._last_seen

    def raise_only(self, now: Day) -> Bool:
        """Whether the key may not be lowered on `now` (a clock behind the last
        sighting counts as the sighting)."""
        var at = now
        if self._last_seen > at:
            at = self._last_seen
        return at < self.raise_only_until

    def holds_safety_state(self) -> Bool:
        """Whether this summary holds safety state (a floor or a raise-only
        window) that must outlive the main table's eviction by last run."""
        return self._oom_floor > 0 or self.raise_only(self._last_seen)

    def long_max(self) -> UInt64:
        """The maximum measured (not held) memory sample over the last 257 to
        288 runs (at least 256)."""
        var best = UInt64(0)
        for i in range(SLOTS):
            best = max64(best, self.chunk_max[i])
        return best

    def returning_max(self) -> UInt64:
        """The heavy mode that came back over the span of `long_max`: the
        second largest of the maxima of its nine chunks of 32 measured samples,
        so the most that runs in two different chunks reached; 0 while fewer
        than two chunks hold a sample. One outlier reaches one chunk and does
        not count."""
        var maxima = self.chunk_max.copy()
        _sort64(maxima)
        return maxima[SLOTS - 2]

    def mixed(self) -> Bool:
        """Whether the last 32 samples are far apart: such a key (a shared or
        bimodal shape) is never lowered."""
        var kept = _min_int(self.n_total, RING)
        if kept == 0:
            return False
        var sorted = self.recent_samples()
        return sorted[kept - 1] > sat_mul(sorted[kept // 2], MIXED_RATIO)

    def observe(mut self, run: Run, now: Day, bounds: Bounds) -> Observed:
        """Feeds one finished run in. Safety effects of an own-limit kill (the
        floor, the raise-only state) apply whatever the run's wall time. `now`
        never runs behind the last sighting."""
        var clamped = now
        if clamped.value > MAX_DAY:
            clamped = Day(MAX_DAY)
        if clamped > self._last_seen:
            self._last_seen = clamped
        var at = self._last_seen
        var host = bounds.host_memory
        var trusted = run.wall_us >= MIN_WALL_US
        var memory = Optional[Discard]()
        if run.outcome == Outcome.Success:
            if Bool(run.peak_memory_bytes) and trusted and run.peak_memory_bytes.value() > 0:
                var peak = run.peak_memory_bytes.value()
                if peak >= host:
                    memory = Discard.OverCap
                else:
                    self.record_success(run, peak, at, host)
                    self.decay(at)
            else:
                memory = Discard.Untrusted
        elif run.outcome == Outcome.OwnLimitKill:
            # The kill's use is rarely known; it died at its limit, which is
            # its booking (a host that kills a job for memory holds it at its
            # booking).
            var used = UInt64(0)
            if run.peak_memory_bytes:
                used = run.peak_memory_bytes.value()
            var sample = min64(max64(used, run.booked_memory_bytes), sat_sub(host, 1))
            if sample == 0:
                # Nothing booked and nothing measured: not a kill we can act on.
                memory = Discard.Untrusted
            else:
                self.record_memory(sample, False, at, minutes_reached(run))
                self.record_kill(run, at, bounds)
        elif run.outcome == Outcome.NodePressureKill:
            # Ended because its host ran short of memory, not at a limit of its
            # own: what it held until then is a lower bound of its need, so it
            # is a held sample of its peak plus its swap peak, as a success that
            # swapped is, whatever its wall time. It sets no floor.
            if Bool(run.peak_memory_bytes) and run.peak_memory_bytes.value() > 0:
                var need = min64(
                    sat_add(run.peak_memory_bytes.value(), run.swap_peak_bytes),
                    sat_sub(host, 1),
                )
                self.record_memory(need, True, at, minutes_reached(run))
            else:
                memory = Discard.Untrusted
        elif run.outcome == Outcome.Lost or run.outcome == Outcome.Cancelled:
            # Ended for an outside reason (its client cancelled it, or its host
            # was lost) while it ran: what it held until then is a lower bound
            # of its need, as a node-pressure kill's is, but not a sample: it
            # enters no sample, mean, curve or floor of the key.
            if Bool(run.peak_memory_bytes) and run.peak_memory_bytes.value() > 0:
                var held = sat_add(run.peak_memory_bytes.value(), run.swap_peak_bytes)
                var bound = min64(held, sat_sub(host, 1))
                if bound > 0:
                    self.record_bound(bound)
            memory = Discard.NotASample
        else:
            memory = Discard.NotASample
        var cpu = CpuSample.Skipped
        if run.outcome == Outcome.Success and trusted and run.cpu_usage_us > 0:
            cpu = self.observe_cpu(run, bounds)
        return Observed(memory, cpu)

    def observe_cpu(mut self, run: Run, bounds: Bounds) -> CpuSample:
        """A CPU measurement: kept when the node was quiet and the run was not
        held at a ceiling, otherwise only when its mean exceeds the median of
        the key's means (a starved or held run never overstates its demand, it
        only understates it). Its peak, if measured, is kept or dropped with
        it."""
        var millis = cpu_millis(run)
        var peak = UInt32(0)
        if run.cpu_peak_millis:
            peak = run.cpu_peak_millis.value()
        var quiet = False
        if not run.cpu_held and Bool(run.node_cpu_pressure_permille):
            quiet = run.node_cpu_pressure_permille.value() < CPU_PRESSURE_MAX_PERMILLE
        if quiet:
            self.record_cpu(millis, peak)
            return CpuSample.Kept
        if millis > self.median_cpu(bounds):
            self.record_cpu(millis, peak)
            return CpuSample.Raised
        return CpuSample.Dropped

    def life_minutes(self) -> UInt8:
        """`L`, the life of an action of this key in whole minutes, from the
        runs in the ring: the number of leading minutes `t` (0-indexed) that at
        least half of them reached, clamped to `1..=LIFE_HORIZON`. A key whose
        runs are all under a minute, a key with no runs, and a record stored
        before wall time was kept have `L = 1`."""
        var kept = _min_int(self.n_total, RING)
        var life = 0
        if kept > 0:
            for t in range(Int(LIFE_HORIZON)):
                var reached = 0
                for i in range(kept):
                    if Int(self.minute_ring[i]) >= t:
                        reached += 1
                if reached * 2 < kept:
                    break
                life += 1
        if life < 1:
            return 1
        if life > Int(LIFE_HORIZON):
            return LIFE_HORIZON
        return UInt8(life)

    def has_cpu_sample(self) -> Bool:
        """Whether the key has at least one CPU sample."""
        return self.cpu_n > 0

    def record_success(mut self, run: Run, peak: UInt64, now: Day, host: UInt64):
        """A success whose peak does not show what it needed contributes a held
        sample, which the estimate sizes with the usual margin: one that
        swapped (`Run.swap_peak_bytes`) had part of what it held pushed out of
        memory, so its peak alone is short of its need; it contributes its peak
        plus its swap peak (two high-water marks that need not fall at the same
        moment, so the most it can have held at once, which errs toward booking
        more). One that reached its booking (`Run.limit_hits`) needed at least
        the booking, so it contributes the larger of that and its booking, and
        its class books a step above that booking next. A held sample is kept
        below the host. Any other success contributes its peak as measured."""
        var swapped = run.swap_peak_bytes > 0
        if run.limit_hits > 0 or swapped:
            var used = sat_add(peak, run.swap_peak_bytes)
            var floor = UInt64(0)
            if run.limit_hits > 0:
                floor = run.booked_memory_bytes
            var need = min64(max64(used, floor), sat_sub(host, 1))
            self.record_memory(need, True, now, minutes_reached(run))
        else:
            self.record_memory(peak, False, now, minutes_reached(run))

    def record_memory(mut self, sample: UInt64, held: Bool, now: Day, minute: UInt8):
        """Enters one memory sample (a measured one, or a held one)."""
        # A sample takes the next slot of the bounds' ring too, with no bound; a
        # ring left with no bound is let go.
        if self.bounds:
            self.bounds.value().ring[bound_slot(self.n_total, self.bounds.value().runs)] = 0
            var any_bound = False
            for i in range(RING):
                if self.bounds.value().ring[i] > 0:
                    any_bound = True
            if not any_bound:
                self.bounds = None
        var slot = Int((self.n_total // CHUNK_RUNS) % UInt64(SLOTS))
        if self.n_total % CHUNK_RUNS == 0:
            self.chunk_max[slot] = 0
            self.chunk_held[slot] = 0
        if held:
            self.chunk_held[slot] = max64(self.chunk_held[slot], sample)
        else:
            self.chunk_max[slot] = max64(self.chunk_max[slot], sample)
        var at = Int(self.n_total % UInt64(RING))
        self.ring[at] = sample
        self.minute_ring[at] = minute
        var day = Int(now.value % UInt32(DAYS))
        if self.day_stamp[day] != now.value:
            self.day_stamp[day] = now.value
            self.day_max[day] = 0
        self.day_max[day] = max64(self.day_max[day], sample)
        self.n_total += 1

    def record_bound(mut self, bound: UInt64):
        """A lower bound of `bound` bytes, above 0, from a run that ended for an
        outside reason (`Summary.memory_lower_bound`)."""
        if not self.bounds:
            self.bounds = Optional[LowerBounds](LowerBounds())
        var runs = self.bounds.value().runs
        self.bounds.value().ring[bound_slot(self.n_total, runs)] = bound
        self.bounds.value().runs = sat_add(runs, 1)

    def memory_lower_bound(self) -> Optional[UInt64]:
        """The largest lower bound of the key's last 32 runs that gave a memory
        sample or a lower bound, in bytes: the peak plus the swap peak of a run
        that ended cancelled or lost after its memory was measured, kept below
        the host as a held sample is, with no margin, step or least booking.
        None when none of those runs gave one. It is no sample: it changes no
        estimate, mean, curve or floor of the key, and only the caller raises a
        figure to it."""
        if not self.bounds:
            return None
        var most = UInt64(0)
        for i in range(RING):
            most = max64(most, self.bounds.value().ring[i])
        return Optional[UInt64](most)

    def record_cpu(mut self, millis: UInt32, peak: UInt32):
        """Enters one CPU sample with the peak of its run (0: none)."""
        var slot = Int(self.cpu_n % UInt64(RING))
        self.cpu_ring[slot] = millis
        self.cpu_peak_ring[slot] = peak
        self.cpu_n += 1

    def record_kill(mut self, run: Run, now: Day, bounds: Bounds):
        """An own-limit kill. A kill of an attempt booked below the floor
        already in force was granted before that floor was set: it belongs to
        the event that set it, so 50 concurrent operations killed together are
        one event, not 50."""
        var kill = kill_floor(
            self._oom_floor,
            run.booked_memory_bytes,
            run.raised_memory_bytes,
            bounds.host_memory,
        )
        self._oom_floor = kill.floor
        if kill.raised or kill.new_event:
            self.floor_anchor = self.n_total
            self.floor_day = now
        if kill.new_event:
            if Bool(self.last_kill_n) and self.n_total - self.last_kill_n.value() < KILL_WINDOW_RUNS:
                var until = now.value + RAISE_ONLY_DAYS
                if until < now.value:
                    until = 4294967295
                if Day(until) > self.raise_only_until:
                    self.raise_only_until = Day(until)
            self.last_kill_n = self.n_total

    def recent_day_max(self, now: Day) -> UInt64:
        """The largest sample of today and the seven days before."""
        var best = UInt64(0)
        for i in range(DAYS):
            var stamp = self.day_stamp[i]
            if now.value >= stamp and now.value - stamp < UInt32(DAYS):
                best = max64(best, self.day_max[i])
        return best

    def decay(mut self, now: Day):
        """Halves the floor once the heavy mode has been absent for 256 runs
        and 7 days; a raise-only key therefore keeps its floor."""
        var quiet = (
            self.n_total - self.floor_anchor >= DECAY_RUNS
            and sat_sub32(now.value, self.floor_day.value) >= DECAY_DAYS
        )
        var heaviest = max64(self.long_max(), self.recent_day_max(now))
        var light = sat_mul(heaviest, 2) < self._oom_floor
        # No raise-only test is needed: a raise-only window ends 7 days after
        # the kill event that opened it, and that event stamped `floor_day`.
        if self._oom_floor > 0 and quiet and light:
            var half = round_up(self._oom_floor // 2, MEMORY_STEP)
            if half < MIN_MEMORY:
                self._oom_floor = 0
            else:
                self._oom_floor = half
            self.floor_anchor = self.n_total
            self.floor_day = now

    def strip_samples(mut self):
        """Forgets the samples and the lower bounds but keeps the safety state
        (floor, its day, raise-only), as an idle summary does: the floor then
        needs 256 new runs and 7 days to decay."""
        self.bounds = None
        self.n_total = 0
        self.chunk_max = _zeros64(SLOTS)
        self.chunk_held = _zeros64(SLOTS)
        self.ring = _zeros64(RING)
        self.day_stamp = _zeros32(DAYS)
        self.day_max = _zeros64(DAYS)
        self.cpu_n = 0
        self.cpu_ring = _zeros32(RING)
        self.cpu_peak_ring = _zeros32(RING)
        self.minute_ring = _zeros8(RING)
        self.floor_anchor = 0
        self.last_kill_n = None

    def usable(self) -> Bool:
        """Whether this summary can answer: enough samples, or a floor to
        honour."""
        return self.n_total >= MIN_SAMPLES or self._oom_floor > 0

    def floor(self, bounds: Bounds) -> UInt64:
        """The floor, kept strictly below the host."""
        return min64(self._oom_floor, floor_ceiling(bounds.host_memory))

    def memory(self, bounds: Bounds, raise_only: Bool) -> UInt64:
        """The memory estimate; `raise_only` is the key's state over the level
        pair. It can reach the host: the caller turns that into
        `Fallback.OverCap`."""
        var floor = self.floor(bounds)
        var sized_memory = self.sized_memory()
        var memory: UInt64
        if self.mixed():
            # Never lowered by samples and raised by a kill, but its own largest
            # recent peak with the usual margin raises it.
            memory = max64(max64(bounds.default_memory, floor), sized_memory)
        else:
            memory = round_up(max64(sized_memory, floor), MEMORY_STEP)
            if self.n_total < N_MIN or raise_only:
                memory = max64(memory, bounds.default_memory)
        return max64(memory, MIN_MEMORY)

    def held_max(self) -> UInt64:
        """The largest held sample of the nine chunks."""
        var best = UInt64(0)
        for i in range(SLOTS):
            best = max64(best, self.chunk_held[i])
        return best

    def sized_memory(self) -> UInt64:
        """The largest recent peaks and held samples with the usual margin,
        rounded up to a step: `round_up(1.2 * max(long_max, held) + 128 MiB)`."""
        return round_up(sized(max64(self.long_max(), self.held_max())), MEMORY_STEP)

    def peak_memory(self, bounds: Bounds) -> Optional[UInt64]:
        """What the high end of the recent samples asks for whatever their
        number or dispersion: `round_up(max(1.2 * max(p95, returning, held) +
        128 MiB, floor))`, at least `MIN_MEMORY`, where `p95` is the
        nearest-rank 95th percentile of the last 32 memory samples (kills and
        held samples as recorded: the largest under 20 samples, the second
        largest from 20 on), `returning` the heavy mode that came back over the
        last 256 or more runs (`Summary.returning_max`: what runs in two
        different chunks of 32 reached) and `held` the largest held sample of
        those runs; None when the summary holds no memory sample. One outlier
        among 20 or more runs does not hold it up, nor does a heavy run older
        than the last 32 that no run of another chunk of the span matched; a
        heavy mode that comes back between longer stretches of light runs (a
        target's few large compile actions after its many small ones) does, as
        do a held sample (a run that reached its booking) and a kill's floor."""
        var samples = self.recent_samples()
        if len(samples) == 0:
            return None
        var held = self.held_max()
        var returning = self.returning_max()
        var rank = Int(div_ceil(UInt64(len(samples) * PEAK_PERMILLE), 1000))
        var high = samples[rank - 1]
        var booked = round_up(sized(max64(max64(high, returning), held)), MEMORY_STEP)
        booked = max64(booked, round_up(self.floor(bounds), MEMORY_STEP))
        return max64(booked, MIN_MEMORY)

    def median_memory(self, bounds: Bounds, now: Day) -> Optional[UInt64]:
        """What a typical recent sample asks for: the median of the last 32
        memory samples (the middle one, the larger of the two middle ones for
        an even count; kills and held samples as recorded) with the usual
        margin: `round_up(1.2 * median + 128 MiB)`, at least `MIN_MEMORY`; None
        when the summary holds no memory sample. The figure of a key that
        stands in for others, so its floor counts only while its kills are
        frequent, while it is raise-only on `now` (two own-limit kill events
        within `KILL_WINDOW_RUNS` runs, for `RAISE_ONLY_DAYS` days): a kill
        raises the key that was killed, not every key it stands in for."""
        var floor = UInt64(0)
        if self.raise_only(now):
            floor = round_up(self.floor(bounds), MEMORY_STEP)
        var samples = self.recent_samples()
        if len(samples) == 0:
            return None
        var median = samples[len(samples) // 2]
        return max64(max64(round_up(sized(median), MEMORY_STEP), floor), MIN_MEMORY)

    def mean_memory(self) -> Optional[UInt64]:
        """The flat figure of the mean memory charge: the plain mean of the
        last 32 memory samples (fewer while fewer were seen; kills and held
        samples as recorded), rounded to the nearest byte, with no margin, step,
        least booking or floor; None when the summary holds no memory sample."""
        var samples = self.recent_samples()
        var total = UInt128(0)
        for i in range(len(samples)):
            total += UInt128(samples[i])
        var count = UInt128(len(samples))
        if count == 0:
            return None
        var mean = (total * 2 + count) // (count * 2)
        if mean > UInt128(18446744073709551615):
            return UInt64(18446744073709551615)
        return UInt64(mean)

    def max_memory(self) -> Optional[UInt64]:
        """The highest measured memory peak in the summary: the largest of the
        last 32 memory samples (fewer while fewer were seen; kills and held
        samples as recorded), with no margin, step, least booking or floor; None
        when the summary holds no memory sample."""
        var samples = self.recent_samples()
        if len(samples) == 0:
            return None
        return Optional[UInt64](samples[len(samples) - 1])

    def recent_samples(self) -> List[UInt64]:
        """The last 32 memory samples (fewer while fewer were seen), smallest
        first."""
        var kept = _min_int(self.n_total, RING)
        var samples = List[UInt64](capacity=kept)
        for i in range(kept):
            samples.append(self.ring[i])
        _sort64(samples)
        return samples^

    def cpu(self, bounds: Bounds) -> UInt32:
        """The CPU estimate in millicores: `COLD_CPU_MILLIS` while there is no
        CPU sample; else, for a key with a heavy tail, the 90th percentile of
        its recent runs' peaks (`TAIL_PERMILLE`), and for any other key the
        median (P50) of their means; rounded up to 250 m, between
        `CPU_MIN_MILLIS` and the node's CPUs. A key has a heavy tail when at
        least `TAIL_MIN_PEAKS` of its last 32 samples carry a peak and the
        percentile of those peaks is over `TAIL_RATIO` times the median
        booking."""
        var median = self.median_cpu(bounds)
        var kept = _min_int(self.cpu_n, RING)
        var peaks = List[UInt32]()
        for i in range(kept):
            if self.cpu_peak_ring[i] > 0:
                peaks.append(self.cpu_peak_ring[i])
        if len(peaks) < TAIL_MIN_PEAKS:
            return median
        var tail = percentile(peaks^, TAIL_PERMILLE)
        if tail > sat_mul32(median, TAIL_RATIO):
            return Self.booking(tail, bounds)
        return median

    def curve_cpu_millis(self, bounds: Bounds) -> UInt32:
        """What a job of the class is charged flat by a curve host, in
        millicores: the median of the recent runs' means, as sampled (no
        rounding, no floor, no ceiling and no 90th percentile of peaks);
        `COLD_CPU_MILLIS` (at most the node's CPUs) while there is no CPU
        sample."""
        if not self.has_cpu_sample():
            if COLD_CPU_MILLIS < bounds.node_cpu_millis:
                return COLD_CPU_MILLIS
            return bounds.node_cpu_millis
        return self.median_of_means()

    def median_of_means(self) -> UInt32:
        """The median of the recent runs' mean CPU, in millicores, as
        sampled."""
        var kept = _min_int(self.cpu_n, RING)
        var means = List[UInt32](capacity=kept)
        for i in range(kept):
            means.append(self.cpu_ring[i])
        return percentile(means^, 500)

    def median_cpu(self, bounds: Bounds) -> UInt32:
        """The median (P50) of the recent samples' means rounded up to 250 m,
        between `CPU_MIN_MILLIS` and the node's CPUs; `COLD_CPU_MILLIS` while
        there is no CPU sample. A pressured or held sample is kept only above
        it."""
        if not self.has_cpu_sample():
            # No measurement: the key is counted at what an unlearned action
            # costs.
            if COLD_CPU_MILLIS < bounds.node_cpu_millis:
                return COLD_CPU_MILLIS
            return bounds.node_cpu_millis
        return Self.booking(self.median_of_means(), bounds)

    @staticmethod
    def booking(millis: UInt32, bounds: Bounds) -> UInt32:
        """`millis` rounded up to 250 m, between `CPU_MIN_MILLIS` and the
        node's CPUs."""
        var node = bounds.node_cpu_millis
        var low = CPU_MIN_MILLIS
        if node < low:
            low = node
        var rounded = sat_mul32(UInt32(div_ceil(UInt64(millis), UInt64(CPU_STEP))), CPU_STEP)
        if rounded < low:
            return low
        if rounded > node:
            return node
        return rounded

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.last_kill_n) != Bool(other.last_kill_n):
            return False
        if Bool(self.last_kill_n) and self.last_kill_n.value() != other.last_kill_n.value():
            return False
        return (
            self._basis == other._basis
            and self.n_total == other.n_total
            and self.chunk_max == other.chunk_max
            and self.chunk_held == other.chunk_held
            and self.ring == other.ring
            and _bounds_eq(self.bounds, other.bounds)
            and self.day_stamp == other.day_stamp
            and self.day_max == other.day_max
            and self.cpu_n == other.cpu_n
            and self.cpu_ring == other.cpu_ring
            and self.cpu_peak_ring == other.cpu_peak_ring
            and self.minute_ring == other.minute_ring
            and self._oom_floor == other._oom_floor
            and self.floor_anchor == other.floor_anchor
            and self.floor_day == other.floor_day
            and self.raise_only_until == other.raise_only_until
            and self._last_seen == other._last_seen
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other
