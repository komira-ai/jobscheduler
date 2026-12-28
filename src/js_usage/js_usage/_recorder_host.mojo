# =============================================================================
# _recorder_host.mojo: what the recorder holds of one node, and the bounds on
# what it remembers. Internal to the package (its name starts with an
# underscore); the root re-exports nothing of it.
#
# The private half of crates/js-usage/src/recorder.rs: `Reading`, `Accum`,
# `Figures`, `Seen`, `Clock`, `HostState` with its `take`, and `trim`.
#
# Differences from the Rust code:
# - `trim` takes no closure: the entries of the two maps it trims answer
#   `touched_at` (the `_Touched` trait), and the least recently touched are
#   found by sorting `(touched, index)` pairs, which is the Rust order (a tie
#   goes to the smaller key, and the map's indexes ascend with its keys).
# - The key `(LeaseId, u16)` of the remembered minutes is the struct
#   `SeenKey`, ordered by lease and then minute.
# - `millis_of` is the CPU of a minute as `node_minutes_due` computes it, in a
#   function of its own.
# =============================================================================

from js_types import LeaseId

from ._ordered import OrderedMap, OrderedSet
from .input import LoadIn, MinuteIn, TAIL_MINUTE
from .recorder_types import (
    Counters,
    MAX_CLOCKS_PER_HOST,
    MAX_SEEN_PER_HOST,
    SEEN_RETENTION_MINUTES,
)


@fieldwise_init
struct Reading(ImplicitlyCopyable, Copyable, Movable):
    """The three counters of a reading the recorder compares."""

    # The agent's sequence number.
    var seq: UInt64
    # The agent's monotonic clock, in microseconds.
    var mono: UInt64
    # The cumulative CPU counter, in microseconds.
    var cpu: UInt64


@fieldwise_init
struct Accum(Copyable, Movable):
    """The sums of the accepted readings of one wall minute."""

    # CPU used over the readings, in microseconds.
    var cpu_usec: UInt128
    # Time the readings span, in microseconds.
    var mono_usec: UInt128
    # The largest working set read.
    var ws_max: UInt64
    # The most leases running in any one reading.
    var leases: UInt32

    @staticmethod
    def empty() -> Self:
        """An accumulator that has seen no reading."""
        return Self(cpu_usec=0, mono_usec=0, ws_max=0, leases=0)


@fieldwise_init
struct Figures(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The three figures of a lease minute."""

    # Mean CPU, in millicores.
    var mean: UInt32
    # The busiest window's CPU, in millicores.
    var peak: UInt32
    # The largest working set, in bytes.
    var ws: UInt64

    def larger(self, other: Self) -> Self:
        """The larger of each field: how repeats of the tail minute merge."""
        var mean = self.mean
        if other.mean > mean:
            mean = other.mean
        var peak = self.peak
        if other.peak > peak:
            peak = other.peak
        var ws = self.ws
        if other.ws > ws:
            ws = other.ws
        return Self(mean=mean, peak=peak, ws=ws)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.mean == other.mean
            and self.peak == other.peak
            and self.ws == other.ws
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Touched(Copyable, Movable, Deinitable):
    """An entry that remembers the wall minute it was last seen in."""

    def touched_at(self) -> UInt64:
        """The wall minute the entry was last seen in."""
        ...


@fieldwise_init
struct Seen(Touched, ImplicitlyCopyable, Copyable, Movable):
    """A remembered `(lease, minute)` record."""

    # The figures first reported (or merged, for the tail minute).
    var figures: Figures
    # The wall minute it was last seen in.
    var touched: UInt64

    def touched_at(self) -> UInt64:
        return self.touched


@fieldwise_init
struct ClockSeen(Touched, ImplicitlyCopyable, Copyable, Movable):
    """A remembered lease clock."""

    # The lease's start on the node's own clock, in microseconds.
    var started: UInt64
    # The wall minute it was last seen in.
    var touched: UInt64

    def touched_at(self) -> UInt64:
        return self.touched


@fieldwise_init
struct SeenKey(ImplicitlyCopyable, Copyable, Movable, Comparable, Equatable):
    """The key of a remembered lease minute: the lease, then the minute."""

    # The lease.
    var lease: LeaseId
    # The minute of the lease.
    var minute: UInt16

    def __eq__(self, other: Self) -> Bool:
        return self.lease == other.lease and self.minute == other.minute

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.lease != other.lease:
            return self.lease < other.lease
        return self.minute < other.minute

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or the largest value when the sum does not fit."""
    if a > UInt64.MAX - b:
        return UInt64.MAX
    return a + b


def _sorted(values: List[UInt128]) -> List[UInt128]:
    """`values` in ascending order (a merge sort from the bottom up)."""
    var n = len(values)
    var src = values.copy()
    var dst = List[UInt128](length=n, fill=UInt128(0))
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = lo + width
            if mid > n:
                mid = n
            var hi = lo + 2 * width
            if hi > n:
                hi = n
            var a = lo
            var b = mid
            var out = lo
            while a < mid and b < hi:
                if src[b] < src[a]:
                    dst[out] = src[b]
                    b += 1
                else:
                    dst[out] = src[a]
                    a += 1
                out += 1
            while a < mid:
                dst[out] = src[a]
                a += 1
                out += 1
            while b < hi:
                dst[out] = src[b]
                b += 1
                out += 1
            lo += 2 * width
        src = dst.copy()
        width *= 2
    return src^


def trim[
    K: Copyable & Movable & Comparable & Deinitable, V: Touched
](mut map: OrderedMap[K, V], now: UInt64, cap: Int) -> UInt64:
    """Forgets the entries of `map` not touched within
    `SEEN_RETENTION_MINUTES` of `now`, then the least recently touched (by key
    at a tie) until at most `cap` remain. Returns how many it forgot."""
    var before = len(map)
    var i = len(map)
    while i > 0:
        i -= 1
        var touched = map.value_at(i).touched_at()
        if _sat_add(touched, SEEN_RETENTION_MINUTES) < now:
            map.remove_at(i)
    if len(map) > cap:
        var two64 = UInt128(UInt64.MAX) + UInt128(1)
        var order = List[UInt128]()
        for j in range(len(map)):
            order.append(
                UInt128(map.value_at(j).touched_at()) * two64 + UInt128(j)
            )
        var by_age = _sorted(order)
        var gone = List[Bool](length=len(map), fill=False)
        for j in range(len(map) - cap):
            var index = (by_age[j] % two64).cast[DType.uint64]()
            gone[Int(index)] = True
        var kept = OrderedMap[K, V]()
        for j in range(len(map)):
            if not gone[j]:
                _ = kept.insert(map.key_at(j), map.value_at(j))
        map = kept^
    return UInt64(before - len(map))


def millis_of(cpu_usec: UInt128, mono_usec: UInt128) -> UInt32:
    """The mean CPU, in millicores, of `cpu_usec` of CPU over `mono_usec` of
    time: the product saturates, a zero time gives 0, and a rate past 32 bits
    is the largest."""
    if mono_usec == 0:
        return 0
    var thousand = UInt128(1000)
    var most = UInt128(UInt64.MAX)
    most = most * (most + UInt128(2))
    var scaled = most
    if cpu_usec <= most // thousand:
        scaled = cpu_usec * thousand
    var milli = scaled // mono_usec
    if milli > UInt128(UInt32.MAX):
        return UInt32.MAX
    return milli.cast[DType.uint32]()


struct HostState(Copyable, Movable):
    """What the recorder holds of one node."""

    # The epoch of the agent process the state was recorded under.
    var epoch: UInt64
    # The last accepted reading, the baseline of the next.
    var last: Reading
    # When each running lease started, by lease.
    var clocks: OrderedMap[LeaseId, ClockSeen]
    # The lease minutes seen, by `(lease, minute)`.
    var seen: OrderedMap[SeenKey, Seen]
    # The open wall minutes, by wall minute.
    var minutes: OrderedMap[UInt64, Accum]

    def __init__(out self, epoch: UInt64, last: Reading):
        """The state of a node whose baseline is `last` under `epoch`."""
        self.epoch = epoch
        self.last = last
        self.clocks = OrderedMap[LeaseId, ClockSeen]()
        self.seen = OrderedMap[SeenKey, Seen]()
        self.minutes = OrderedMap[UInt64, Accum]()

    def take(
        mut self,
        load: LoadIn,
        now: UInt64,
        ended: OrderedSet[LeaseId],
        mut counters: Counters,
    ) -> List[MinuteIn]:
        """Records the lease clocks of `load` and returns its lease minutes that
        are new."""
        for i in range(len(load.clocks)):
            _ = self.clocks.insert(
                load.clocks[i].lease,
                ClockSeen(started=load.clocks[i].started_mono_usec, touched=now),
            )
        counters.clocks_evicted += trim(self.clocks, now, MAX_CLOCKS_PER_HOST)
        var fresh = List[MinuteIn]()
        for i in range(len(load.minutes)):
            var minute = load.minutes[i]
            if minute.minute > TAIL_MINUTE:
                counters.minutes_invalid += 1
                continue
            if ended.contains(minute.lease):
                counters.minutes_after_end += 1
                continue
            var figures = Figures(
                mean=minute.mean_cores_milli,
                peak=minute.peak_window_milli,
                ws=minute.working_set_max_bytes,
            )
            var key = SeenKey(lease=minute.lease, minute=minute.minute)
            var held = self.seen.get(key)
            if not held:
                _ = self.seen.insert(key, Seen(figures=figures, touched=now))
                fresh.append(minute)
                continue
            var seen = held.value()
            seen.touched = now
            # Only the tail minute stands for several; any other repeat is a
            # resend.
            var merged = seen.figures
            if minute.minute == TAIL_MINUTE:
                merged = figures.larger(seen.figures)
            if merged == seen.figures:
                counters.minutes_deduped += 1
            else:
                seen.figures = merged
                fresh.append(
                    MinuteIn(
                        lease=minute.lease,
                        minute=minute.minute,
                        mean_cores_milli=merged.mean,
                        peak_window_milli=merged.peak,
                        working_set_max_bytes=merged.ws,
                    )
                )
            _ = self.seen.insert(key, seen)
        counters.seen_evicted += trim(self.seen, now, MAX_SEEN_PER_HOST)
        return fresh^
