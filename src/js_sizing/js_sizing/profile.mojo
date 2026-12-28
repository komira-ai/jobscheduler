# =============================================================================
# profile.mojo: the learned profile of a class of runs: what its runs used over
# their first two minutes, and on average after that.
#
# The port of `crates/js-sizing/src/profile.rs`. (Its `curve_runs.rs`, which
# turns kept runs into series, is ported in `curve_runs.mojo`: `series_of_kept`,
# `converted` and `completed`.)
#
# A `Profile` keeps the last `MAX_RUNS` runs of one class as compact records.
# Every statistic is computed from those records when it is asked for, with
# each run weighted by the age of its end (it halves every `HALF_LIFE_MS`).
# The profile checks each new run against itself before it learns the run, and
# keeps the last `CHECK_RUNS` checks as its self-check window. All arithmetic
# is integer, so every architecture agrees.
#
# The types and constants are in `profile_base`, so that this file stays under
# the length of a source file.
#
# What the port does differently from Rust:
#
#   - A `RunSeries` owns its points (a `List`), where Rust borrows a slice.
#   - `Profile.kept` and `Profile.scores` are public fields, because Mojo has
#     no crate-private visibility and `tail_spans` and `memory_curve` read the
#     kept runs; nothing outside the package changes them.
#   - The crate-private functions `weight`, `edges`, `ratio`, `by_run_p90`,
#     `shaped_by`, `slot_values` and the method `Profile.remaining_p90s` are
#     public here for the same reason. `spans` is `run_spans`, so that a
#     parameter named `spans` does not shadow it; its tuples are `PointSpan`s.
#   - `Profile.held_by_slot` is `held_by_slot` in `tail_spans`, which holds the
#     `TailSpans` it reads.
#   - The generic `p90` is over `Weighted` (a value and a load); every caller
#     of the Rust one has a `u32` value.
#   - `Profile.heap_bytes` counts what the profile holds (a kept run is 64
#     bytes, a score 24, a slot 4) and not the capacity of the lists, which
#     Mojo does not promise; the figure is the one Rust gives once the buffers
#     have grown to what the profile keeps.
#   - A `Kept.read` or `Profile.read` answers None when the `RecordReader` is
#     not `ok`; the lists it reads are bounded by what a profile keeps.
# =============================================================================

from ._arith import U32_MAX, U64_MAX, max64, min64, sat_add, sat_mul, sat_sub
from .record import RecordReader, RecordWriter
from .profile_base import (
    BUCKETS,
    CHECK_RUNS,
    Checked,
    Combine,
    CPU_UNIT,
    FIT_PERMILLE,
    HALF_LIFE_MS,
    Kept,
    _KEPT_BYTES,
    MAX_RUNS,
    MEMORY_UNIT,
    MIN_RUNS,
    MIN_SLOT_RUNS,
    _ONE,
    OVERRUN_PERMILLE,
    _Parsed,
    PointSpan,
    Remaining,
    RunSeries,
    _same32,
    _same64,
    _same_bool,
    _Score,
    _SCORE_BYTES,
    _Scored,
    _SLOT,
    SLOT_SECS,
    SlotValues,
    _START_SECS,
    START_SLOTS,
    _TailSpan,
    Unit,
    Weighted,
    Window,
)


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


def _abs_diff(a: UInt32, b: UInt32) -> UInt64:
    if a > b:
        return UInt64(a - b)
    return UInt64(b - a)


def _sort_weighted(mut items: List[Weighted]):
    """Sorts `items` by value, keeping the order of equal values (insertion
    sort; never more than 64 items)."""
    for i in range(1, len(items)):
        var item = items[i]
        var j = i
        while j > 0 and items[j - 1].value > item.value:
            items[j] = items[j - 1]
            j -= 1
        items[j] = item


def ratio(num: UInt128, den: UInt128) -> Optional[UInt32]:
    """`num / den` rounded half up; None when `den` is 0."""
    if den == 0:
        return None
    var quotient = (num * 2 + den) // (den * 2)
    if quotient > UInt128(U32_MAX):
        return Optional[UInt32](U32_MAX)
    return Optional[UInt32](UInt32(quotient))


def _p90(items: List[Weighted]) -> Optional[UInt32]:
    """The first item, in the order given, at which the cumulative load
    reaches 90% of the total; None when the total is 0."""
    var total = UInt128(0)
    for i in range(len(items)):
        total += items[i].load
    if total == 0:
        return None
    var cum = UInt128(0)
    var found = Optional[UInt32]()
    for i in range(len(items)):
        cum += items[i].load
        if not found and cum * 10 >= total * 9:
            found = Optional[UInt32](items[i].value)
    return found


def _p90_or_zero(items: List[Weighted]) -> Optional[UInt32]:
    """`_p90`, or 0 when the total load is 0 and there is an item."""
    var found = _p90(items)
    if not found and len(items) > 0:
        return Optional[UInt32](0)
    return found


def by_run_p90(var samples: List[Weighted]) -> Optional[UInt32]:
    """The 90th percentile of `samples`, each a value and its run's weight (the
    90th percentile of them sorted by value); their largest value when every
    weight is 0, and None with no sample."""
    _sort_weighted(samples)
    var found = _p90(samples)
    if not found and len(samples) > 0:
        return Optional[UInt32](samples[len(samples) - 1].value)
    return found


def _fraction(i: Int) -> UInt128:
    """`round(2^32 * 2^(-2^-m))` for `m` = 1 to 6, as `i` = 0 to 5: the
    factors of a weight's fraction of a half-life, one per bit of the 6-bit
    fraction, the highest bit first."""
    if i == 0:
        return 3037000500
    if i == 1:
        return 3611622603
    if i == 2:
        return 3938502376
    if i == 3:
        return 4112874773
    if i == 4:
        return 4202935003
    return 4248701965


def weight(age_ms: UInt64) -> UInt64:
    """The weight of a run `age_ms` old in Q32: `2^(-age / HALF_LIFE_MS)`.
    Whole half-lives shift; the fraction (in 64ths) multiplies the factor of
    each of its set bits."""
    var whole = age_ms // HALF_LIFE_MS
    var base = UInt128(0)
    if whole < 64:
        base = UInt128(_ONE >> whole)
    var fraction = (age_ms % HALF_LIFE_MS) * 64 // HALF_LIFE_MS
    var one = UInt128(_ONE)
    var w = base
    for i in range(6):
        var bit = UInt128((fraction >> UInt64(5 - i)) & 1)
        w = (w * (one - bit * (one - _fraction(i)))) >> 32
    if w > UInt128(U64_MAX):
        return U64_MAX
    return UInt64(w)


def _sat_mul128(a: UInt128, b: UInt128) -> UInt128:
    var most = ~UInt128(0)
    if a != 0 and b > most // a:
        return most
    return a * b


def _power(r: UInt128, n: Int) -> UInt128:
    """`r` to the power `n` in Q32, saturating."""
    var p = UInt128(_ONE)
    for _ in range(n):
        p = _sat_mul128(p, r) >> 32
    return p


def edges(unit: Unit) -> List[UInt32]:
    """The histogram's upper edges: edge 0 is 1, the last is the unit's top,
    and between them each is the ceiling of a Q32 power of the ratio whose
    63rd power is the top. Edges never fall, and several low ones may be
    equal."""
    var top = unit.top
    if top < 1:
        top = 1
    var target = UInt128(top) << 32
    var lo = UInt128(_ONE)
    var hi = 2 * UInt128(_ONE)
    for _ in range(40):
        var mid = (lo + hi) // 2
        if _power(mid, BUCKETS - 1) <= target:
            lo = mid
        else:
            hi = mid
    var out = List[UInt32](capacity=BUCKETS)
    for _ in range(BUCKETS):
        out.append(top)
    out[0] = 1
    for b in range(1, BUCKETS - 1):
        var ceil = (_power(lo, b) + UInt128(_ONE) - 1) >> 32
        var edge = top
        if ceil <= UInt128(U32_MAX):
            edge = UInt32(ceil)
        if edge > top:
            edge = top
        if edge < out[b - 1]:
            edge = out[b - 1]
        out[b] = edge
    return out^


def _bucket(edges: List[UInt32], value: UInt32) -> Int:
    """The bucket a value counts in: the first whose edge reaches it, the last
    for a value above the top."""
    var below = 0
    for i in range(len(edges)):
        if edges[i] < value:
            below += 1
    if below > BUCKETS - 1:
        return BUCKETS - 1
    return below


def run_spans(run: RunSeries) -> List[PointSpan]:
    """A run's spans as start second, seconds and value, one per point. A point
    covers `granularity_secs` seconds (at least 1); the last covers up to the
    run's wall time rounded up to a whole second, but at least one second and
    no more than a point."""
    var g = UInt64(run.granularity_secs)
    if g < 1:
        g = 1
    var n = UInt64(len(run.points))
    var out = List[PointSpan]()
    for index in range(len(run.points)):
        var i = UInt64(index)
        var start = i * g
        var length = g
        if i + 1 == n:
            var end = run.run_usec // 1000000
            if run.run_usec % 1000000 != 0:
                end += 1
            var lowest = start + 1
            var highest = n * g
            if end < lowest:
                end = lowest
            if end > highest:
                end = highest
            length = end - start
        out.append(PointSpan(start, length, run.points[index]))
    return out^


def _parse(unit: Unit, run: RunSeries, ended_ms: UInt64) -> Optional[_Parsed]:
    """Reads a run into the record to keep; None for a series with no point."""
    var spans = run_spans(run)
    if len(spans) == 0:
        return None
    var last_span = spans[len(spans) - 1]
    var secs = last_span.start + last_span.secs
    var sum = _zeros64(START_SLOTS)
    var cnt = _zeros64(START_SLOTS)
    var top = _zeros32(START_SLOTS)
    var tail_sum = UInt64(0)
    var tail_secs = UInt64(0)
    var tail_peak = UInt32(0)
    var tail_spans = List[_TailSpan]()
    for k in range(len(spans)):
        var start = spans[k].start
        var v = spans[k].value
        var end = start + spans[k].secs
        var last = (end - 1) // _SLOT
        if last > UInt64(START_SLOTS - 1):
            last = UInt64(START_SLOTS - 1)
        var s = start // _SLOT
        while s <= last:
            var n = min64(end, _SLOT * s + _SLOT) - max64(start, _SLOT * s)
            var i = Int(s)
            sum[i] += n * UInt64(v)
            cnt[i] += n
            if v > top[i]:
                top[i] = v
            s += 1
        var in_tail = sat_sub(end, max64(start, _START_SECS))
        if in_tail > 0:
            tail_sum += in_tail * UInt64(v)
            tail_secs += in_tail
            if v > tail_peak:
                tail_peak = v
            tail_spans.append(_TailSpan(in_tail, v))
    var reached = Int(min64((secs + 1) // _SLOT, UInt64(START_SLOTS)))
    var slots = List[UInt32]()
    var peak = tail_peak
    for s in range(reached):
        var value = top[s]
        if unit.combine == Combine.Mean:
            var mean = (sum[s] + cnt[s] // 2) // cnt[s]
            value = U32_MAX
            if mean <= UInt64(U32_MAX):
                value = UInt32(mean)
        slots.append(value)
        if value > peak:
            peak = value
    var start_sum = UInt64(0)
    for s in range(START_SLOTS):
        start_sum += sum[s]
    var kept = Kept(
        ended_ms,
        slots^,
        UInt8(cnt[reached - 1] & 0xFF),
        start_sum,
        tail_sum,
        tail_secs,
        tail_peak,
    )
    return Optional[_Parsed](_Parsed(kept^, tail_spans^, peak, secs))


def slot_values(unit: Unit, run: RunSeries) -> Optional[SlotValues]:
    """A run's start-slot values as `Profile` would keep them in `unit`, and
    its peak after 128 s when it lasted past it (None otherwise); None for a
    series with no point."""
    var parsed = _parse(unit, run, 0)
    if not parsed:
        return None
    var tail = Optional[UInt32]()
    if parsed.value().kept.tail_secs > 0:
        tail = Optional[UInt32](parsed.value().kept.tail_peak)
    return Optional[SlotValues](SlotValues(parsed.value().kept.slots.copy(), tail))


def series_agrees(run: RunSeries, cpu_usage_usec: UInt64) -> Bool:
    """Whether a CPU series agrees with the run's exact CPU time: its total
    (the sum of each point times the time it covers) differs from
    `cpu_usage_usec` by at most the larger of 5% of `cpu_usage_usec` and what
    the points' rounding can make of the run, half a sixteenth of a core over
    the time they cover. The last point is the mean over the part of its span
    the run lived, so it counts for that part, to the microsecond, and not for
    a whole second."""
    var width = UInt64(run.granularity_secs)
    if width < 1:
        width = 1
    width *= 1000000
    # The microseconds covered, and the total in sixteenths of a core times
    # microseconds.
    var covered = UInt128(0)
    var total = UInt128(0)
    for i in range(len(run.points)):
        var covers = width
        if i + 1 == len(run.points):
            var start = UInt64(i) * width
            var lived = UInt64(0)
            if run.run_usec > start:
                lived = run.run_usec - start
            if lived < covers:
                covers = lived
        covered += UInt128(covers)
        total += UInt128(covers) * UInt128(run.points[i])
    var exact = UInt128(cpu_usage_usec) * 16
    var off = total - exact
    if exact > total:
        off = exact - total
    return off * 20 <= exact or off * 2 <= covered


def shaped_by(runs: Int, window: Window) -> Bool:
    """Whether a profile with `runs` kept runs and this window is shaped."""
    return (
        runs >= MIN_RUNS
        and window.runs == CHECK_RUNS
        and window.flat_error > 0
        and UInt128(window.curve_error) * 1000
        <= UInt128(FIT_PERMILLE) * UInt128(window.flat_error)
    )


struct Profile(Copyable, Equatable, Movable):
    """A class's profile in one unit."""

    var unit: Unit
    """What the profile measures."""
    var kept: List[Kept]
    """The kept runs, oldest first."""
    var scores: List[_Scored]
    """Each scored run's curve error, flat error and whether it overran its
    predicted peak, oldest first."""

    def __init__(out self, unit: Unit):
        """An empty profile."""
        self.unit = unit
        self.kept = List[Kept]()
        self.scores = List[_Scored]()

    def check_and_learn(mut self, run: RunSeries, ended_ms: UInt64, clean: Bool) -> Checked:
        """Checks `run`, ended at `ended_ms` (ms since the epoch), against the
        profile as it stands, then learns it when `clean`, or when not clean
        and the run's mean is above the current level (a run slowed by
        contention or held at a ceiling may only raise its class). A series
        with no point teaches and scores nothing."""
        var out = Checked(
            False,
            len(self.kept),
            0,
            0,
            None,
            None,
            None,
            None,
            None,
            self.window(),
            self.shaped(),
        )
        var read = _parse(self.unit, run, ended_ms)
        if not read:
            return out^
        var parsed = read.take()
        var weights = self.weights(ended_ms)
        var level = self._level_with(weights)
        out.predicted_level = level
        out.actual_peak = parsed.peak
        var mean = ratio(parsed.kept.total(), UInt128(parsed.secs))
        if mean:
            out.actual_mean = mean.value()
        if len(self.kept) >= MIN_RUNS:
            var score = self._score(parsed, weights, level)
            var overran = False
            if score.peak:
                overran = UInt64(parsed.peak) * 1000 > UInt64(score.peak.value()) * OVERRUN_PERMILLE
            # The oldest leaves before the newest enters, so the window never
            # holds more than CHECK_RUNS.
            if len(self.scores) == CHECK_RUNS:
                _ = self.scores.pop(0)
            self.scores.append(_Scored(score.curve, score.flat, overran))
            out.curve_error = Optional[UInt64](score.curve)
            out.flat_error = Optional[UInt64](score.flat)
            out.predicted_peak = score.peak
            out.overran = Optional[Bool](overran)
        var raises = False
        if level:
            raises = out.actual_mean > level.value()
        out.learned = clean or raises
        if out.learned:
            if len(self.kept) == MAX_RUNS:
                _ = self.kept.pop(0)
            self.kept.append(parsed.kept.copy())
        out.runs = len(self.kept)
        out.window = self.window()
        out.shaped = self.shaped()
        return out^

    def heap_bytes(self) -> Int:
        """The bytes the profile holds outside itself: its kept runs (64 bytes
        each), their start slots (4 bytes each) and its scores (24 bytes
        each). A run keeps at most `START_SLOTS` slots and the profile at most
        `MAX_RUNS` runs and `CHECK_RUNS` scores, so this is bounded."""
        var slots = 0
        for i in range(len(self.kept)):
            slots += len(self.kept[i].slots) * 4
        return len(self.kept) * _KEPT_BYTES + slots + len(self.scores) * _SCORE_BYTES

    def write(self, mut out: RecordWriter):
        """Writes the profile's stored form, its unit aside (`StoredClass`):
        its kept runs, oldest first, and its scores, oldest first."""
        out.list_len(len(self.kept))
        for i in range(len(self.kept)):
            self.kept[i].write(out)
        out.list_len(len(self.scores))
        for i in range(len(self.scores)):
            out.varint(self.scores[i].curve)
            out.varint(self.scores[i].flat)
            out.flag(self.scores[i].overran)

    @staticmethod
    def read(unit: Unit, mut input: RecordReader) -> Optional[Self]:
        """Reads a profile in `unit` that `Profile.write` wrote: at most
        `MAX_RUNS` runs and `CHECK_RUNS` scores; None when the reader could
        not."""
        var profile = Self(unit)
        var runs = input.list_len(MAX_RUNS)
        for _ in range(runs):
            var run = Kept.read(input)
            if not run:
                return None
            profile.kept.append(run.take())
        var scores = input.list_len(CHECK_RUNS)
        for _ in range(scores):
            var curve = input.varint()
            var flat = input.varint()
            var overran = input.flag()
            profile.scores.append(_Scored(curve, flat, overran))
        if not input.ok():
            return None
        return Optional[Self](profile^)

    def runs(self) -> Int:
        """Kept runs."""
        return len(self.kept)

    def level(self, at_ms: UInt64) -> Optional[UInt32]:
        """The decayed mean of the per-second samples at `at_ms`; None with no
        run, or when every run is too old to weigh."""
        return self._level_with(self.weights(at_ms))

    def slot_mean(self, slot: Int, at_ms: UInt64) -> Optional[UInt32]:
        """The decayed mean of start slot `slot` at `at_ms`; None when no run
        reached it, every run is too old to weigh, or `slot` is not a start
        slot."""
        return self._mean_with(self.weights(at_ms), slot)

    def slot_p90(self, slot: Int, at_ms: UInt64) -> Optional[UInt32]:
        """The load-weighted 90th percentile of start slot `slot` at `at_ms`:
        the first value, from the lowest, at which the runs' loads (weight x
        seconds x value) reach 90% of all. `Some(0)` when runs reached the
        slot but their total load is 0 (all values 0, or every run too old to
        weigh); None when no run reached it."""
        return self._p90_with(self.weights(at_ms), slot)

    def slot_means(self, at_ms: UInt64) -> List[Optional[UInt32]]:
        """`Profile.slot_mean` of every start slot at `at_ms`, the runs weighed
        once."""
        var weights = self.weights(at_ms)
        var out = List[Optional[UInt32]]()
        for slot in range(START_SLOTS):
            out.append(self._mean_with(weights, slot))
        return out^

    def slot_runs(self, slot: Int) -> Int:
        """Kept runs that reached start slot `slot`."""
        var count = 0
        for i in range(len(self.kept)):
            if len(self.kept[i].slots) > slot:
                count += 1
        return count

    def slot_max(self, slot: Int) -> Optional[UInt32]:
        """The largest value at start slot `slot` among the kept runs that
        reached it, unweighted and undecayed; None when no kept run reached it
        (or `slot` is not a start slot)."""
        var best = Optional[UInt32]()
        for i in range(len(self.kept)):
            if len(self.kept[i].slots) > slot:
                var value = self.kept[i].slots[slot]
                if not best or value > best.value():
                    best = Optional[UInt32](value)
        return best

    def tail_max(self) -> Optional[UInt32]:
        """The largest peak after 128 s among the kept runs that lasted past
        it, unweighted and undecayed; None when no kept run did."""
        var best = Optional[UInt32]()
        for i in range(len(self.kept)):
            if self.kept[i].tail_secs > 0:
                var value = self.kept[i].tail_peak
                if not best or value > best.value():
                    best = Optional[UInt32](value)
        return best

    def peaks(self) -> List[UInt32]:
        """Each kept run's peak (the largest of its start slots and its peak
        after 128 s), the oldest kept run first."""
        var out = List[UInt32]()
        for i in range(len(self.kept)):
            var best = self.kept[i].tail_peak
            for s in range(len(self.kept[i].slots)):
                if self.kept[i].slots[s] > best:
                    best = self.kept[i].slots[s]
            out.append(best)
        return out^

    def remaining_p90s(self, at_ms: UInt64) -> Remaining:
        """What the kept runs still held from each start slot on, and in the
        tail, at `at_ms`: for each start slot, the 90th percentile by run of
        the remaining peaks of the kept runs that reached it (a run's
        remaining peak at a slot is its largest value from that slot to its
        end, its peak after 128 s included), and the 90th percentile by run of
        the peaks after 128 s of the kept runs that lasted past it. Each run
        weighs its decay weight, not its load: the value is the first, from
        the lowest, at which the weights of the runs reach 90% of all (nearest
        rank), so with fewer than ten runs of equal weight it is their
        largest. A slot whose runs all weigh 0 (every one too old) reads their
        largest; one no kept run reached reads None."""
        var weights = self.weights(at_ms)
        var slots = List[List[Weighted]]()
        for _ in range(START_SLOTS):
            slots.append(List[Weighted]())
        var tail = List[Weighted]()
        for k in range(len(self.kept)):
            var w = UInt128(weights[k])
            var most = self.kept[k].tail_peak
            var s = len(self.kept[k].slots)
            while s > 0:
                s -= 1
                var value = self.kept[k].slots[s]
                if value > most:
                    most = value
                slots[s].append(Weighted(most, w))
            if self.kept[k].tail_secs > 0:
                tail.append(Weighted(self.kept[k].tail_peak, w))
        var starts = List[Optional[UInt32]]()
        for s in range(START_SLOTS):
            starts.append(by_run_p90(slots[s].copy()))
        return Remaining(starts^, by_run_p90(tail^))

    def tail(self, at_ms: UInt64) -> Optional[UInt32]:
        """The decayed mean after 128 s at `at_ms`; None when no run lasted
        past 128 s, or every such run is too old to weigh."""
        return self._tail_with(self.weights(at_ms))

    def tail_p90(self, at_ms: UInt64) -> Optional[UInt32]:
        """The load-weighted 90th percentile at `at_ms` of the peaks after
        128 s of the kept runs that lasted past it, each run's load being its
        weight x its seconds past 128 s x its peak there: the high end of what
        a run of the class holds at once after its start slots, which
        `Profile.tail`, a mean, is not. `Some(0)` when such runs' total load
        is 0; None when no kept run lasted past 128 s."""
        var weights = self.weights(at_ms)
        var samples = List[Weighted]()
        for i in range(len(self.kept)):
            if self.kept[i].tail_secs > 0:
                var load = (
                    UInt128(weights[i])
                    * UInt128(self.kept[i].tail_secs)
                    * UInt128(self.kept[i].tail_peak)
                )
                samples.append(Weighted(self.kept[i].tail_peak, load))
        _sort_weighted(samples)
        return _p90_or_zero(samples)

    def histogram(self, at_ms: UInt64) -> List[UInt64]:
        """The decayed seconds of every kept run's samples in each log-spaced
        bucket at `at_ms` (weight in Q32 x seconds). Each run adds, per start
        slot, the slot's seconds at its value, and its tail seconds at the
        tail's mean."""
        var weights = self.weights(at_ms)
        var limits = edges(self.unit)
        var hist = _zeros64(BUCKETS)
        for k in range(len(self.kept)):
            var w = weights[k]
            for s in range(len(self.kept[k].slots)):
                var b = _bucket(limits, self.kept[k].slots[s])
                hist[b] = sat_add(hist[b], sat_mul(w, self.kept[k].cover(s)))
            var v = ratio(UInt128(self.kept[k].tail_sum), UInt128(self.kept[k].tail_secs))
            if v:
                var b = _bucket(limits, v.value())
                hist[b] = sat_add(hist[b], sat_mul(w, self.kept[k].tail_secs))
        return hist^

    def level_p90(self, at_ms: UInt64) -> Optional[UInt32]:
        """The load-weighted 90th percentile of all samples at `at_ms`, read
        from the histogram: the upper edge of the first bucket at which the
        load (seconds x the edge) reaches 90% of all. None when the load is
        0."""
        var hist = self.histogram(at_ms)
        var limits = edges(self.unit)
        var items = List[Weighted]()
        for i in range(BUCKETS):
            items.append(Weighted(limits[i], UInt128(hist[i]) * UInt128(limits[i])))
        return _p90(items)

    def window(self) -> Window:
        """The sum of the last `CHECK_RUNS` scored runs' errors."""
        var curve = UInt64(0)
        var flat = UInt64(0)
        for i in range(len(self.scores)):
            curve = sat_add(curve, self.scores[i].curve)
            flat = sat_add(flat, self.scores[i].flat)
        return Window(len(self.scores), curve, flat)

    def overruns(self) -> Int:
        """Scored runs in the window that overran their predicted peak: the
        peak was more than `OVERRUN_PERMILLE` per mille of it."""
        var count = 0
        for i in range(len(self.scores)):
            if self.scores[i].overran:
                count += 1
        return count

    def tail_runs(self) -> Int:
        """Kept runs that lasted past 128 s: the runs the tail is a mean of."""
        var count = 0
        for i in range(len(self.kept)):
            if self.kept[i].tail_secs > 0:
                count += 1
        return count

    def shaped(self) -> Bool:
        """Whether the class has a shape: it keeps `MIN_RUNS` runs, the window
        is full and the curve's error is at most `FIT_PERMILLE` per mille of
        flat's."""
        return shaped_by(len(self.kept), self.window())

    def weights(self, at_ms: UInt64) -> List[UInt64]:
        """The weight of each kept run at `at_ms`, in Q32."""
        var out = List[UInt64]()
        for i in range(len(self.kept)):
            out.append(weight(sat_sub(at_ms, self.kept[i].ended_ms)))
        return out^

    def _level_with(self, weights: List[UInt64]) -> Optional[UInt32]:
        var num = UInt128(0)
        var den = UInt128(0)
        for i in range(len(self.kept)):
            var w = UInt128(weights[i])
            num += w * self.kept[i].total()
            den += w * UInt128(self.kept[i].secs())
        return ratio(num, den)

    def _tail_with(self, weights: List[UInt64]) -> Optional[UInt32]:
        var num = UInt128(0)
        var den = UInt128(0)
        for i in range(len(self.kept)):
            var w = UInt128(weights[i])
            num += w * UInt128(self.kept[i].tail_sum)
            den += w * UInt128(self.kept[i].tail_secs)
        return ratio(num, den)

    def _mean_with(self, weights: List[UInt64], slot: Int) -> Optional[UInt32]:
        var num = UInt128(0)
        var den = UInt128(0)
        for i in range(len(self.kept)):
            if len(self.kept[i].slots) > slot:
                var wc = UInt128(weights[i]) * UInt128(self.kept[i].cover(slot))
                num += wc * UInt128(self.kept[i].slots[slot])
                den += wc
        return ratio(num, den)

    def _p90_with(self, weights: List[UInt64], slot: Int) -> Optional[UInt32]:
        var items = List[Weighted]()
        for i in range(len(self.kept)):
            if len(self.kept[i].slots) > slot:
                var value = self.kept[i].slots[slot]
                var wc = UInt128(weights[i]) * UInt128(self.kept[i].cover(slot))
                # Sorted by value below; the load is the weighted seconds times
                # the value.
                items.append(Weighted(value, wc * UInt128(value)))
        _sort_weighted(items)
        return _p90_or_zero(items)

    def _score(self, run: _Parsed, weights: List[UInt64], level: Optional[UInt32]) -> _Score:
        """The curve's and the flat level's errors for `run`, and its
        predicted peak, against the profile as it stands."""
        var flat = UInt32(0)
        if level:
            flat = level.value()
        var tail = flat
        var tail_mean = self._tail_with(weights)
        if tail_mean:
            tail = tail_mean.value()
        var curve_error = UInt64(0)
        var flat_error = UInt64(0)
        for s in range(len(run.kept.slots)):
            var v = run.kept.slots[s]
            var c = run.kept.cover(s)
            var curve = flat
            var mean = self._mean_with(weights, s)
            if mean and self.slot_runs(s) >= MIN_SLOT_RUNS:
                curve = mean.value()
            curve_error = sat_add(curve_error, c * _abs_diff(v, curve))
            flat_error = sat_add(flat_error, c * _abs_diff(v, flat))
        for t in range(len(run.tail_spans)):
            var secs = run.tail_spans[t].secs
            var v = run.tail_spans[t].value
            curve_error = sat_add(curve_error, sat_mul(secs, _abs_diff(v, tail)))
            flat_error = sat_add(flat_error, sat_mul(secs, _abs_diff(v, flat)))
        var peak = Optional[UInt32]()
        for s in range(len(run.kept.slots)):
            var p = self._p90_with(weights, s)
            if p and (not peak or p.value() > peak.value()):
                peak = p
        return _Score(curve_error, flat_error, peak)

    def __eq__(self, other: Self) -> Bool:
        if self.unit != other.unit:
            return False
        if len(self.kept) != len(other.kept) or len(self.scores) != len(other.scores):
            return False
        for i in range(len(self.kept)):
            if self.kept[i] != other.kept[i]:
                return False
        for i in range(len(self.scores)):
            if (
                self.scores[i].curve != other.scores[i].curve
                or self.scores[i].flat != other.scores[i].flat
                or self.scores[i].overran != other.scores[i].overran
            ):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
