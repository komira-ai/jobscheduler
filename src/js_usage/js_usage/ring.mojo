# =============================================================================
# ring.mojo: the ring of a key's last runs: each run is a fixed number of
# per-minute buckets.
#
# The port of crates/js-usage/src/ring.rs.
#
# Differences from the Rust code:
# - `Admitted` is a tagged struct (`Admitted.Yes`, `Admitted.MissingMinutes`,
#   `Admitted.Empty`); `Run.from_series` raises it where Rust returns it in an
#   `Err`.
# - A bucket that Rust holds as `Option<Bucket>` is an `Optional[Bucket]`; a
#   run compares its buckets by hand.
# - `Ring.runs()` answers a copy of the runs, oldest first, and `Ring.run_at(i)`
#   a copy of one of them; Rust iterates them in place.
# - The Rust test helper `ring::tests::series` is `series` here, in the test
#   support module `js_usage.testkit`.
# =============================================================================

from ._ordered import OrderedSet

# How many runs a key keeps; a new run past this evicts the oldest.
comptime RING_RUNS: Int = 32

# How many minutes a run keeps apart: minutes 0 to 62 are one bucket each, and
# bucket 63 holds every later minute together (the maximum of them, which is
# conservative).
comptime BUCKETS: Int = 64


@fieldwise_init
struct RunMinute(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """One minute of a run, as the lease reported it."""

    # The minute since the lease's own start, from 0.
    var minute: UInt32
    # Mean cores over the minute, in millicores.
    var cores_milli: UInt32
    # The largest working set seen in the minute, in bytes.
    var ws_bytes: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.minute == other.minute
            and self.cores_milli == other.cores_milli
            and self.ws_bytes == other.ws_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct RunSeries(Copyable, Movable, Equatable):
    """What a run that ended on its own used, minute by minute."""

    # Bit 0: the run's memory is censored (it was killed at its limit). The fit
    # does not read it today.
    comptime CENSORED: UInt8 = 1
    # Bit 1: the node was under CPU pressure during the run, so it shows less
    # CPU than it needed. The fit leaves such a run out of the CPU curve.
    comptime NODE_PRESSURE: UInt8 = 1 << 1

    # The minutes the run has records for, in any order. A minute given twice
    # counts once, at the larger of its values.
    var minutes: List[RunMinute]
    # Reserved bits, stored with the run: `CENSORED` and `NODE_PRESSURE`. The
    # fit reads only the second.
    var flags: UInt8

    @staticmethod
    def default() -> Self:
        """A series with no minute and no flag."""
        return Self(minutes=List[RunMinute](), flags=0)

    def __eq__(self, other: Self) -> Bool:
        return self.minutes == other.minutes and self.flags == other.flags

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Bucket(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The use of one minute, or of all minutes from 63 on."""

    # Mean cores, in millicores.
    var cores_milli: UInt32
    # Working set, in bytes.
    var ws_bytes: UInt64

    def join(self, other: Self) -> Self:
        """The larger of each figure of the two."""
        var cores = self.cores_milli
        if other.cores_milli > cores:
            cores = other.cores_milli
        var ws = self.ws_bytes
        if other.ws_bytes > ws:
            ws = other.ws_bytes
        return Self(cores_milli=cores, ws_bytes=ws)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cores_milli == other.cores_milli
            and self.ws_bytes == other.ws_bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_bucket(a: Optional[Bucket], b: Optional[Bucket]) -> Bool:
    """Whether two optional buckets are both empty or hold equal buckets."""
    if a and b:
        return a.value() == b.value()
    return not a and not b


@fieldwise_init
struct Admitted(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a run entered the ring."""

    var _v: UInt8

    # The run entered the ring.
    comptime Yes = Admitted(_v=0)
    # More than a fifth of the minutes up to the run's last are missing: the run
    # would bias the curve, and does not enter.
    comptime MissingMinutes = Admitted(_v=1)
    # The run has no minute at all.
    comptime Empty = Admitted(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        if self._v == 0:
            writer.write("Yes")
        elif self._v == 1:
            writer.write("MissingMinutes")
        else:
            writer.write("Empty")


@fieldwise_init
struct Run(Copyable, Movable, Equatable):
    """One run in the ring."""

    # How many wall minutes the run lasted, rounded up: the last minute it has
    # a record for, plus one.
    var wall_minutes: UInt32
    # The run's reserved flag bits (`RunSeries.flags`).
    var flags: UInt8
    # Bucket `i` is minute `i` (the last one, from 63 on), up to the last minute
    # the run reached. An empty bucket is a minute with no record, which the fit
    # skips.
    var buckets: List[Optional[Bucket]]

    def under_node_pressure(self) -> Bool:
        """Whether the node was under CPU pressure during the run
        (`RunSeries.NODE_PRESSURE`)."""
        return self.flags & RunSeries.NODE_PRESSURE != 0

    @staticmethod
    def from_series(series: RunSeries) raises Admitted -> Self:
        """The run `series` makes. Raises `Admitted.Empty` or
        `Admitted.MissingMinutes`, never `Admitted.Yes`."""
        if len(series.minutes) == 0:
            raise Admitted.Empty
        var last = UInt32(0)
        var distinct = OrderedSet[UInt32]()
        for i in range(len(series.minutes)):
            var minute = series.minutes[i].minute
            if minute > last:
                last = minute
            _ = distinct.insert(minute)
        var seen = UInt64(len(distinct))
        var expected = UInt64(last) + 1
        if (expected - seen) * 5 > expected:
            raise Admitted.MissingMinutes
        var top = BUCKETS - 1
        if Int(last) < top:
            top = Int(last)
        var buckets = List[Optional[Bucket]]()
        for _ in range(top + 1):
            buckets.append(Optional[Bucket]())
        for i in range(len(series.minutes)):
            ref m = series.minutes[i]
            # A minute is at most `last`, so its bucket is at most `top`.
            var at = top
            if Int(m.minute) < top:
                at = Int(m.minute)
            var minute = Bucket(cores_milli=m.cores_milli, ws_bytes=m.ws_bytes)
            if buckets[at]:
                buckets[at] = Optional[Bucket](
                    buckets[at].value().join(minute)
                )
            else:
                buckets[at] = Optional[Bucket](minute)
        var wall = UInt32.MAX
        if last < UInt32.MAX:
            wall = last + 1
        return Self(wall_minutes=wall, flags=series.flags, buckets=buckets^)

    def __eq__(self, other: Self) -> Bool:
        if (
            self.wall_minutes != other.wall_minutes
            or self.flags != other.flags
            or len(self.buckets) != len(other.buckets)
        ):
            return False
        for i in range(len(self.buckets)):
            if not _same_bucket(self.buckets[i], other.buckets[i]):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Ring(Copyable, Movable, Equatable, Sized):
    """The last `RING_RUNS` runs of one key, oldest first."""

    var _runs: List[Run]

    def __init__(out self):
        """An empty ring."""
        self._runs = List[Run]()

    def push(mut self, series: RunSeries) -> Admitted:
        """Adds the run `series` makes, evicting the oldest run when the ring is
        full."""
        try:
            self.push_run(Run.from_series(series))
            return Admitted.Yes
        except refused:
            return refused

    def push_run(mut self, var run: Run):
        """Adds a run already built, evicting the oldest run when the ring is
        full."""
        if len(self._runs) == RING_RUNS:
            _ = self._runs.pop(0)
        self._runs.append(run^)

    def __len__(self) -> Int:
        """How many runs the ring holds."""
        return len(self._runs)

    def is_empty(self) -> Bool:
        """Whether the ring holds no run."""
        return len(self._runs) == 0

    def runs(self) -> List[Run]:
        """The runs, oldest first."""
        return self._runs.copy()

    def run_at(self, index: Int) -> Run:
        """The run at `index`, 0 the oldest; `index` is below the length."""
        return self._runs[index].copy()

    def __eq__(self, other: Self) -> Bool:
        return self._runs == other._runs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
