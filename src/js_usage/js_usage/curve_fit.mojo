# =============================================================================
# curve_fit.mojo: the curve fitted from a key's ring: what admission charges a
# new lease of the key, by minute since its start.
#
# The port of crates/js-usage/src/fit.rs; the module is not named `fit`, so
# that the function `fit` it holds does not share its name with it. Per minute
# `t`, over the ring's runs that have a record for it: the cores are the P90
# (the shipped percentile, nearest rank) and the working set is the maximum,
# because memory cannot be compressed and a P90 curve is exceeded by about one
# run in ten by construction. The values are raw: the memory margin and rounding
# are admission's, applied in one place. Each value is then dilated by
# `DILATE_MINUTES` on both sides, so a busy phase that starts a little early or
# late is still covered.
#
# A run flagged as under node pressure (`RunSeries.NODE_PRESSURE`) showed less
# CPU than it needed, so it does not shape the cores: they come from the other
# runs, and a key with fewer than `MIN_RUNS_FOR_CURVE` of those has no learned
# cores (`Fit.cores_learned` is false and the cores of every point are 0). Its
# working set is still real, so it counts toward the memory maximum, the reach
# of a minute, and the wall minutes, and the memory is learned from any
# `MIN_RUNS_FOR_CURVE` runs. The censored bit is not read.
#
# A minute at the start that no clean run recorded takes the first clean value;
# later ones hold the previous minute. A minute reached by fewer than a quarter
# of the runs, and every later one, is not emitted: `Curve` charges its last
# point to every later minute, which is the "holds the previous value" tail. All
# arithmetic is integer.
#
# Differences from the Rust code: `p90` takes a `List[UInt64]` in ascending
# order; `Fit` compares its points by hand.
# =============================================================================

from js_types.sched.usage import MinutePoint

from .ring import BUCKETS, Ring

# The fewest runs in the ring for the memory of a curve, and the fewest of them
# not under node pressure for its cores: with fewer, the key is charged flat in
# that resource.
comptime MIN_RUNS_FOR_CURVE: Int = 3

# How many minutes each side a value is widened by.
comptime DILATE_MINUTES: Int = 2


def p90(sorted: List[UInt64]) -> UInt64:
    """The nearest-rank 90th percentile of `sorted` (ascending): the
    `ceil(0.9 n)`-th smallest, so one to four values give the maximum; 0 for no
    value. It is the definition `js_sizing` uses for a key's flat CPU figure, so
    a flat and a curve charge agree."""
    if len(sorted) == 0:
        return 0
    var rank = (len(sorted) * 9 + 9) // 10
    return sorted[rank - 1]


@fieldwise_init
struct Fit(Copyable, Movable, Equatable):
    """A key's fitted curve and the life of its runs."""

    # Minute `i` is point `i`; at most `BUCKETS` points, at least one. The cores
    # are 0 when `cores_learned` is false.
    var points: List[MinutePoint]
    # Whether the cores were learned: at least `MIN_RUNS_FOR_CURVE` of the
    # ring's runs were not under node pressure. When false only the working sets
    # mean anything.
    var cores_learned: Bool
    # How many runs the ring held, those under node pressure included.
    var runs: UInt16
    # The P90 of the runs' wall minutes (rounded up per run), at least 1: how
    # long a new lease of the key is expected to last.
    var wall_minutes_p90: UInt32

    def __eq__(self, other: Self) -> Bool:
        return (
            self.points == other.points
            and self.cores_learned == other.cores_learned
            and self.runs == other.runs
            and self.wall_minutes_p90 == other.wall_minutes_p90
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _sort(mut values: List[UInt64]):
    """Puts `values` in ascending order (insertion sort: a ring holds at most
    32 runs)."""
    for i in range(1, len(values)):
        var v = values[i]
        var j = i
        while j > 0 and values[j - 1] > v:
            values[j] = values[j - 1]
            j -= 1
        values[j] = v


def _clamp_u32(value: UInt64) -> UInt32:
    """`value`, or `UInt32.MAX` when it does not fit."""
    if value > UInt64(UInt32.MAX):
        return UInt32.MAX
    return UInt32(value)


def fit(ring: Ring) -> Optional[Fit]:
    """The fit of `ring`, or empty when it holds fewer than
    `MIN_RUNS_FOR_CURVE` runs. Its cores are learned only when that many of them
    were not under node pressure."""
    var runs = ring.runs()
    var count = len(runs)
    if count < MIN_RUNS_FOR_CURVE:
        return Optional[Fit]()
    var clean = 0
    for i in range(count):
        if not runs[i].under_node_pressure():
            clean += 1
    var cores_learned = clean >= MIN_RUNS_FOR_CURVE
    var raw = List[MinutePoint]()
    # Leading minutes no clean run recorded: they take the first clean value
    # below.
    var lead = 0
    for t in range(BUCKETS):
        var reached = 0
        for i in range(count):
            if len(runs[i].buckets) > t:
                reached += 1
        if reached * 4 < count:
            break
        var prev = MinutePoint.default()
        if len(raw) > 0:
            prev = raw[len(raw) - 1]
        # Reached but never recorded: hold the previous minute, for each figure
        # apart.
        var cores = List[UInt64]()
        var have_ws = False
        var ws = UInt64(0)
        for i in range(count):
            ref run = runs[i]
            if t >= len(run.buckets) or not run.buckets[t]:
                continue
            var bucket = run.buckets[t].value()
            if cores_learned and not run.under_node_pressure():
                cores.append(UInt64(bucket.cores_milli))
            if not have_ws or bucket.ws_bytes > ws:
                have_ws = True
                ws = bucket.ws_bytes
        _sort(cores)
        if not have_ws:
            ws = prev.working_set_bytes
        var point_cores = prev.cores_milli
        if len(cores) > 0:
            point_cores = _clamp_u32(p90(cores))
        if len(cores) == 0 and lead == len(raw):
            lead += 1
        raw.append(MinutePoint(cores_milli=point_cores, working_set_bytes=ws))
    # Nothing earlier to hold: the start of the curve is the first clean value
    # (0 only when no emitted minute has one), not the default.
    var first = UInt32(0)
    if lead < len(raw):
        first = raw[lead].cores_milli
    for t in range(lead):
        raw[t].cores_milli = first
    var points = List[MinutePoint]()
    for t in range(len(raw)):
        var start = 0
        if t > DILATE_MINUTES:
            start = t - DILATE_MINUTES
        var stop = t + DILATE_MINUTES + 1
        if stop > len(raw):
            stop = len(raw)
        var cores_max = UInt32(0)
        var ws_max = UInt64(0)
        for w in range(start, stop):
            if raw[w].cores_milli > cores_max:
                cores_max = raw[w].cores_milli
            if raw[w].working_set_bytes > ws_max:
                ws_max = raw[w].working_set_bytes
        points.append(
            MinutePoint(cores_milli=cores_max, working_set_bytes=ws_max)
        )
    var lives = List[UInt64]()
    for i in range(count):
        lives.append(UInt64(runs[i].wall_minutes))
    _sort(lives)
    var life = _clamp_u32(p90(lives))
    if life < 1:
        life = 1
    # The ring holds at most 32 runs.
    return Optional[Fit](
        Fit(
            points=points^,
            cores_learned=cores_learned,
            runs=UInt16(count),
            wall_minutes_p90=life,
        )
    )
