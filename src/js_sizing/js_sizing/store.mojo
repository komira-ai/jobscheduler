# =============================================================================
# store.mojo: the summaries of all keys and the estimate over them.
#
# The port of `crates/js-sizing/src/store.rs`.
#
# What the port does differently from Rust:
#
#   - A table keeps its keys by last run in two `GrowMap`s (`_Table.by_stamp`
#     and `_Table.by_instance`, keyed by the instance and then the stamp)
#     where Rust keeps a `BTreeSet` of stamps in each instance's share: the
#     oldest stamp of an instance is the first key of `by_instance` from
#     `(instance, least stamp)`, found without copying a set, and the answer
#     is the same. An instance's share is its bytes (`_Table.shares`), and is
#     dropped when it holds no key.
#   - `Summaries` has no `Clone`: it is a value that is moved.
#   - `Summaries.observe`, `estimate` and the like take their arguments by
#     value as Rust takes them by reference.
#   - `estimate`, `insert_encoded` and `insert_encoded_bounds` raise the `Fallback` Rust returns in the
#     `Err` of a `Result`.
#   - The bytes of one key (`Summaries.entry_bytes`) count the sizes the Rust
#     build has (`KEY_BYTES`, `SUMMARY_BYTES`, `STAMP_BYTES`), as Mojo has no
#     size of a struct to ask, so the bounds hold the same number of keys.
#   - `Summaries.bytes` is public, as Mojo has no test-only visibility.
# =============================================================================

from ._arith import max64, sat_sub32
from ._tree import GrowMap
from .codec import decode_summary, with_bounds
from .key import Day, Instance, Key, Level
from .run import Bounds, CpuSample, Hint, Observed, Run
from .summary import MAX_DAY, N_MIN, Summary

# A key idle for more than this many days is stale: no estimate, dropped by
# `Summaries.expire`.
comptime STALE_DAYS: UInt32 = 60
# Most bytes the main map holds, every instance's keys together; beyond it the
# keys whose last run is the oldest go. A key takes `Summaries.entry_bytes`
# (about 1.1 KB for a short client and platform name), so this is about 240,000
# keys.
comptime MAX_BYTES: Int = 256 << 20
# Most bytes one instance's keys may hold in that map: a quarter of it, so that
# one tenant cannot flush the others. At about 1.1 KB a key that is about
# 60,000 keys, past the 27,579 classes the farm's one client ran in three days
# and near its whole week (each class is one key; its kind and its client add a
# few hundred more).
comptime MAX_BYTES_PER_INSTANCE: Int = MAX_BYTES // 4
# Most bytes the safety map holds (see `Summaries`): about 4,000 keys.
comptime MAX_PINNED_BYTES: Int = 4 << 20

# The bytes of a key of the Rust build outside its names: two strings, the
# basis, the shape and the optional configuration.
comptime KEY_BYTES: Int = 80
# The bytes of a summary of the Rust build.
comptime SUMMARY_BYTES: Int = 848
# The bytes of a stamp of the Rust build: a day and a sequence number.
comptime STAMP_BYTES: Int = 16


struct Fallback(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why there is no estimate. The caller books what it books today and
    counts the reason."""

    var _v: UInt8

    # No summary at either level.
    comptime Missing = Fallback(0)
    # A summary exists but was last seen over `STALE_DAYS` days ago.
    comptime Stale = Fallback(1)
    # Summaries exist but hold too few samples and no floor.
    comptime Cold = Fallback(2)
    # A stored row did not decode (see `Summaries.insert_encoded`).
    comptime Corrupt = Fallback(3)
    # The size would reach the memory of the largest matching node, which is a
    # whole host: the caller books cold and the ladder and digest floors
    # decide.
    comptime OverCap = Fallback(4)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Missing")
        elif self._v == 1:
            writer.write("Stale")
        elif self._v == 2:
            writer.write("Cold")
        elif self._v == 3:
            writer.write("Corrupt")
        else:
            writer.write("OverCap")


@fieldwise_init
struct Estimate(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A size for an action. Its memory is always strictly below
    `Bounds.host_memory`."""

    var memory_bytes: UInt64
    """Memory to book, in bytes."""
    var cpu_millis: UInt32
    """CPU to book, in millicores."""
    var level: Level
    """The level of the summary the sizes came from."""
    var life_minutes: UInt8
    """`L`, the key's life in minutes, from the level the sizes came from
    (`Summary.life_minutes`)."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.memory_bytes == other.memory_bytes
            and self.cpu_millis == other.cpu_millis
            and self.level == other.level
            and self.life_minutes == other.life_minutes
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct CpuCounts(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How the CPU measurements of finished runs were treated, since the store
    was made. Pure data: the caller exports it."""

    var kept: UInt64
    """Kept because the node was quiet."""
    var kept_under_pressure: UInt64
    """Kept under pressure (or with no reading) because they exceeded the
    estimate."""
    var dropped: UInt64
    """Dropped under pressure (or with no reading) for not exceeding the
    estimate."""

    def __init__(out self):
        """No measurement counted."""
        self.kept = 0
        self.kept_under_pressure = 0
        self.dropped = 0

    def __init__(out self, kept: UInt64, kept_under_pressure: UInt64, dropped: UInt64):
        self.kept = kept
        self.kept_under_pressure = kept_under_pressure
        self.dropped = dropped

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kept == other.kept
            and self.kept_under_pressure == other.kept_under_pressure
            and self.dropped == other.dropped
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Stamp(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """When a key last took a run, the order its table trims in: the day the
    store had reached, then the order the runs came in. The store hands out
    each stamp once, so no two keys tie."""

    var day: Day
    """The latest day the store had seen when the key took its run; for a row
    loaded from the durable store, the day its summary was last seen."""
    var seq: UInt64
    """How many stamps the store had handed out before this one."""

    def __init__(out self, day: Day, seq: UInt64):
        self.day = day
        self.seq = seq

    def __eq__(self, other: Self) -> Bool:
        return self.day == other.day and self.seq == other.seq

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.day != other.day:
            return self.day < other.day
        return self.seq < other.seq

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


struct _InstanceStamp(Comparable, Copyable, Equatable, Movable):
    """A stamp under the instance of its key: the order of one instance's keys
    by last run."""

    var instance: Instance
    var stamp: Stamp

    def __init__(out self, var instance: Instance, stamp: Stamp):
        self.instance = instance^
        self.stamp = stamp

    def __eq__(self, other: Self) -> Bool:
        return self.instance == other.instance and self.stamp == other.stamp

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.instance != other.instance:
            return self.instance < other.instance
        return self.stamp < other.stamp

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


struct _Entry(Copyable, Movable):
    """A key's summary and its stamp."""

    var stamp: Stamp
    var summary: Summary

    def __init__(out self, stamp: Stamp, var summary: Summary):
        self.stamp = stamp
        self.summary = summary^


def entry_bytes(key: Key) -> Int:
    """The bytes one key takes in a table, which its bounds count: its summary,
    its name twice (once in the table and once in the index of last runs) with
    the names of its instance and platform class, and its stamp in both
    indexes. Every summary is the same size, so it depends only on the names.
    The allocator's rounding and the trees' spare slots are not counted."""
    return (
        2 * (KEY_BYTES + key.heap_bytes())
        + SUMMARY_BYTES
        + STAMP_BYTES
        + 2 * STAMP_BYTES
    )


def _fresh(summary: Summary, now: Day) -> Bool:
    return sat_sub32(now.value, summary.last_seen().value) <= STALE_DAYS


def _clamped(now: Day) -> Day:
    if now.value > MAX_DAY:
        return Day(MAX_DAY)
    return now


struct _Table(Movable):
    """Summaries keyed by `Key`, with the bytes they hold in all and per
    instance, and an index of their stamps, so that the key with the oldest
    stamp (of all, or of one instance) is found in `O(log n)`."""

    var map: GrowMap[Key, _Entry]
    var by_stamp: GrowMap[Stamp, Key]
    var by_instance: GrowMap[_InstanceStamp, Bool]
    var shares: GrowMap[Instance, Int]
    var bytes: Int

    def __init__(out self):
        self.map = GrowMap[Key, _Entry]()
        self.by_stamp = GrowMap[Stamp, Key]()
        self.by_instance = GrowMap[_InstanceStamp, Bool]()
        self.shares = GrowMap[Instance, Int]()
        self.bytes = 0

    def get(self, key: Key) -> Optional[Summary]:
        var entry = self.map.get(key)
        if not entry:
            return None
        return entry.value().summary.copy()

    def take(mut self, key: Key) -> Optional[Summary]:
        var entry = self.map.take(key)
        if not entry:
            return None
        var held = entry.value().copy()
        var bytes = entry_bytes(key)
        _ = self.by_stamp.take(held.stamp)
        self.bytes -= bytes
        _ = self.by_instance.take(_InstanceStamp(key.instance(), held.stamp))
        var left = self.bytes_of(key.instance()) - bytes
        if left <= 0:
            _ = self.shares.take(key.instance())
        else:
            self.shares.put(key.instance(), left)
        return held.summary.copy()

    def replace(mut self, key: Key, var summary: Summary) -> Bool:
        """Gives `key`, if held, `summary` in place of its own, keeping its
        stamp; False when the table holds no such key."""
        var entry = self.map.take(key)
        if not entry:
            return False
        var stamp = entry.value().stamp
        self.map.put(key.copy(), _Entry(stamp, summary^))
        return True

    def put(mut self, var key: Key, var summary: Summary, stamp: Stamp):
        """Callers `take` a key before they `put` it, so a put is always a new
        key."""
        var bytes = entry_bytes(key)
        self.shares.put(key.instance(), self.bytes_of(key.instance()) + bytes)
        self.by_instance.put(_InstanceStamp(key.instance(), stamp), True)
        self.bytes += bytes
        self.by_stamp.put(stamp, key.copy())
        self.map.put(key^, _Entry(stamp, summary^))

    def bytes_of(self, instance: Instance) -> Int:
        """The bytes the keys of `instance` hold."""
        var share = self.shares.get(instance)
        if share:
            return share.value()
        return 0

    def oldest_over(mut self, instance: Optional[Instance], limit: Int) -> Optional[Key]:
        """The key with the oldest stamp of those of `instance`, or of all with
        none, while they hold more than `limit` bytes."""
        var bytes = self.bytes
        var oldest = Optional[Stamp]()
        if instance:
            var which = instance.value().copy()
            bytes = self.bytes_of(which)
            var first = self.by_instance.first_from(_InstanceStamp(which.copy(), Stamp(Day(0), 0)))
            if Bool(first) and first.value().instance == which:
                oldest = first.value().stamp
        else:
            oldest = self.by_stamp.first()
        if (not oldest) or bytes <= limit:
            return None
        return self.by_stamp.get(oldest.value())

    def trim(mut self, instance: Optional[Instance], limit: Int):
        """Drops the keys whose stamp is the oldest (of `instance` if given)
        until those in scope hold at most `limit` bytes."""
        while True:
            var oldest = self.oldest_over(instance.copy(), limit)
            if not oldest:
                break
            _ = self.take(oldest.value())

    def expire(mut self, now: Day):
        var keys = self.map.keys()
        for i in range(len(keys)):
            var entry = self.map.get(keys[i]).value().copy()
            var fresh = _fresh(entry.summary, now)
            if not fresh and entry.summary.oom_floor() == 0:
                _ = self.take(keys[i])
            elif not fresh:
                entry.summary.strip_samples()
                self.map.put(keys[i].copy(), entry^)


struct Summaries(Movable, Sized):
    """The summaries of every key.

    Two tables, each bounded by the bytes its keys hold
    (`Summaries.entry_bytes`): the main one drops the keys whose last run is the
    oldest, with a quota per instance so that one tenant cannot flush another's
    keys; a key that holds safety state (a floor or a raise-only window) lives
    in a separate small table that the main table's eviction never touches.

    A key's last run is the latest run fed to it, in the order the runs came: a
    server feeds its runs in the order they ended. The trim never reads the
    key's name, nor the day alone: of two keys last run on one day, the one run
    earlier goes first. A row loaded from the durable store
    (`Summaries.insert_encoded`) holds no time finer than the day its summary
    was last seen, so it counts as run before every key run since on a later
    day, after every key run on an earlier one, and after the rows loaded before
    it on its own day."""

    var _lru: _Table
    var _pinned: _Table
    var _max_bytes: Int
    var _per_instance: Int
    var _max_pinned: Int
    var _next: Stamp
    """The stamp the next key that takes a run gets: the latest day seen, and
    the stamps handed out."""
    var _unpinned: UInt64
    var _cpu_counts: CpuCounts

    def __init__(out self):
        """Tables bounded by `MAX_BYTES`, `MAX_BYTES_PER_INSTANCE` and
        `MAX_PINNED_BYTES`."""
        self = Self(MAX_BYTES, MAX_BYTES_PER_INSTANCE, MAX_PINNED_BYTES)

    def __init__(out self, max_bytes: Int, per_instance: Int, max_pinned: Int):
        """Tables bounded by `max_bytes` (the main table, all instances),
        `per_instance` (one instance's keys in it) and `max_pinned` (the safety
        table), each in the bytes of `Summaries.entry_bytes`. A limit below one
        key's bytes holds no key of it: the main table drops each such key as
        it is taught, and the safety table takes none."""
        self._lru = _Table()
        self._pinned = _Table()
        self._max_bytes = max_bytes
        self._per_instance = per_instance
        self._max_pinned = max_pinned
        self._next = Stamp(Day(0), 0)
        self._unpinned = 0
        self._cpu_counts = CpuCounts()

    @staticmethod
    def with_limits(max_bytes: Int, per_instance: Int, max_pinned: Int) -> Self:
        """Tables bounded by `max_bytes`, `per_instance` and `max_pinned`."""
        return Self(max_bytes, per_instance, max_pinned)

    @staticmethod
    def entry_bytes(key: Key) -> Int:
        """The bytes one key takes in a table, which its bounds count: its
        summary, its name twice (once in the table and once in the index of last
        runs) with the names of its instance and platform class, and its stamp
        in both indexes. Every summary is the same size, so it depends only on
        the names."""
        return entry_bytes(key)

    def __len__(self) -> Int:
        """Keys held, in both tables."""
        return len(self._lru.map) + len(self._pinned.map)

    def is_empty(self) -> Bool:
        """Whether no key is held."""
        return len(self) == 0

    def bytes(self) -> Tuple[Int, Int]:
        """The bytes held by the keys of the main table and of the safety
        table, as their bounds count them (`Summaries.entry_bytes`)."""
        return (self._lru.bytes, self._pinned.bytes)

    def keys(self) -> List[Key]:
        """Every key that has a summary, those of the main table in key order
        and then those of the safety table in key order: what a server that
        keeps the summaries in its store compares with the rows it wrote, to
        delete the rows of the keys an eviction dropped."""
        var out = self._lru.map.keys()
        var pinned = self._pinned.map.keys()
        for i in range(len(pinned)):
            out.append(pinned[i].copy())
        return out^

    def get(self, key: Key) -> Optional[Summary]:
        """A copy of the summary of `key`, if held."""
        var held = self._lru.get(key)
        if held:
            return held^
        return self._pinned.get(key)

    def observe(mut self, key: Key, run: Run, now: Day, bounds: Bounds) -> Observed:
        """Feeds a finished run into `key`'s summary and into its L2 summary,
        then trims the main table to its bounds. Returns what the L1 (or only)
        summary did with it."""
        var l2 = key.l2()
        if key.has_cfg():
            _ = self._apply(l2, run, now, bounds)
        var observed = self._apply(key, run, now, bounds)
        if observed.cpu == CpuSample.Kept:
            self._cpu_counts.kept += 1
        elif observed.cpu == CpuSample.Raised:
            self._cpu_counts.kept_under_pressure += 1
        elif observed.cpu == CpuSample.Dropped:
            self._cpu_counts.dropped += 1
        self._evict(key.instance())
        return observed^

    def _apply(mut self, key: Key, run: Run, now: Day, bounds: Bounds) -> Observed:
        var taken = self._lru.take(key)
        if not taken:
            taken = self._pinned.take(key)
        var summary = Summary(key.basis(), _clamped(now))
        if taken:
            summary = taken.value().copy()
        var observed = summary.observe(run, now, bounds)
        var stamp = self._stamp(summary.last_seen())
        self._place(key.copy(), summary^, stamp)
        return observed^

    def _stamp(mut self, day: Day) -> Stamp:
        """The stamp of a key that takes a run on `day`: the latest day the
        store has seen, and the next place in the order."""
        if day > self._next.day:
            self._next.day = day
        var stamp = Stamp(self._next.day, self._next.seq)
        self._next.seq += 1
        return stamp

    def _place(mut self, var key: Key, var summary: Summary, stamp: Stamp):
        """Puts a summary where it belongs. A key with safety state goes to the
        safety table, which is never evicted from and holds at most a quarter of
        its bytes per instance; when the table or the instance's share is full
        the key stays in the main table (still answering, but evictable) and the
        refusal is counted in `Summaries.unpinned`: a floor is never dropped
        silently."""
        var bytes = entry_bytes(key)
        var room = (
            self._pinned.bytes + bytes <= self._max_pinned
            and self._pinned.bytes_of(key.instance()) + bytes <= self._max_pinned // 4
        )
        var holds = summary.holds_safety_state()
        if holds and room:
            self._pinned.put(key^, summary^, stamp)
        else:
            if holds:
                self._unpinned += 1
            self._lru.put(key^, summary^, stamp)

    def cpu_counts(self) -> CpuCounts:
        """What happened to the CPU measurements of the runs fed in so far."""
        return self._cpu_counts

    def unsampled_keys(self) -> Int:
        """Keys held (both levels) that have no CPU sample, so their CPU is not
        learned."""
        var count = 0
        var keys = self.keys()
        for i in range(len(keys)):
            if not self.get(keys[i]).value().has_cpu_sample():
                count += 1
        return count

    def unpinned(self) -> UInt64:
        """How many times a key with safety state could not be given a place in
        the safety table because it was full (an operator signal to raise the
        limit)."""
        return self._unpinned

    def _evict(mut self, instance: Instance):
        """Trims the main table: `instance`'s keys to its quota, then every key
        to the table's bound, the keys whose last run is the oldest first."""
        self._lru.trim(Optional[Instance](instance.copy()), self._per_instance)
        self._lru.trim(None, self._max_bytes)

    def expire(mut self, now: Day):
        """Drops every summary idle for more than `STALE_DAYS` days on `now`,
        except that a summary holding a floor keeps the floor (safety state does
        not expire by idleness; it goes only by decay) and loses its samples."""
        self._lru.expire(now)
        self._pinned.expire(now)

    def insert_encoded(mut self, key: Key, bytes: List[UInt8]) raises Fallback:
        """Stores a row read back from the durable store, replacing the
        in-memory row of the key unconditionally: the caller must not load a
        stored row over a newer in-memory floor. Its last run is the day its
        summary was last seen (the type docs), and the main table is trimmed to
        its bounds after it. A row that does not decode, or whose basis is not
        the key's, is not stored (the key stays cold) and is raised as
        `Fallback.Corrupt`."""
        var decoded = decode_summary(bytes)
        if not decoded:
            raise Fallback.Corrupt
        var summary = decoded.value().copy()
        if summary.basis() != key.basis():
            raise Fallback.Corrupt
        _ = self._lru.take(key)
        _ = self._pinned.take(key)
        var day = summary.last_seen()
        var stamp = Stamp(day, self._stamp(day).seq)
        self._place(key.copy(), summary^, stamp)
        self._evict(key.instance())

    def insert_encoded_bounds(mut self, key: Key, bytes: List[UInt8]) raises Fallback:
        """Gives the summary of `key`, held, the lower bounds of a record read
        back from the durable store (`encode_bounds`) in place of its own;
        nothing else of it changes. A record that does not decode is not taken
        (`Fallback.Corrupt`), nor one of a key with no summary held
        (`Fallback.Missing`): its summary keeps the bounds it has."""
        var held = self._lru.get(key)
        var in_lru = Bool(held)
        if not held:
            held = self._pinned.get(key)
        if not held:
            raise Fallback.Missing
        var updated = with_bounds(held.value(), bytes)
        if not updated:
            raise Fallback.Corrupt
        if in_lru:
            _ = self._lru.replace(key, updated.value().copy())
        else:
            _ = self._pinned.replace(key, updated.value().copy())

    def key_floor(self, key: Key, bounds: Bounds) -> UInt64:
        """The memory floor to apply to every operation of `key`'s shape that is
        not yet granted, on every path, including when `Summaries.estimate`
        raises `Fallback.Stale` or `Fallback.OverCap`: the L2 floor, strictly
        below `bounds.host_memory`; 0 when none. A floor does not expire by
        idleness, only by decay."""
        var held = self.get(key.l2())
        if held:
            return held.value().floor(bounds)
        return 0

    def _fresh_levels(self, key: Key, now: Day) -> List[Summary]:
        """The fresh summaries of the key's levels, L1 (when the key has a
        configuration) first and then L2."""
        var out = List[Summary]()
        if key.has_cfg():
            var l1 = self.get(key)
            if Bool(l1) and _fresh(l1.value(), now):
                out.append(l1.value().copy())
        var l2 = self.get(key.l2())
        if Bool(l2) and _fresh(l2.value(), now):
            out.append(l2.value().copy())
        return out^

    def peak_memory(self, key: Key, now: Day, bounds: Bounds) -> Optional[UInt64]:
        """The memory the high end of the recent samples of `key` asks for on
        `now`, whatever their number or dispersion: `round_up_256MiB(max(1.2 *
        max(p95, returning, held) + 128 MiB, floor))`, at least `MIN_MEMORY`,
        where `p95` is the nearest-rank 95th percentile of the last 32 samples
        (the largest under 20 samples, the second largest from 20 on),
        `returning` the heavy mode that came back over the last 256 or more runs
        (the second largest of their nine chunk maxima: what runs in two
        different chunks of 32 reached) and `held` the largest held sample of
        those runs, over the fresh summaries of the key's levels (the larger of
        L1 and L2). One outlier run among 20 or more does not hold it up, nor
        does a heavy run older than the last 32 that no run of another chunk
        matched; a heavy mode that comes back after longer stretches of light
        runs, a run that reached its booking and a kill's floor do. None when no
        fresh summary holds a memory sample. It ignores the default booking,
        `N_MIN` and the mixed rule, and it can reach `bounds.host_memory`: the
        caller decides what that means."""
        var levels = self._fresh_levels(key, _clamped(now))
        var best = Optional[UInt64]()
        for i in range(len(levels)):
            var peak = levels[i].peak_memory(bounds)
            if Bool(peak) and ((not best) or peak.value() > best.value()):
                best = peak
        return best

    def median_memory(self, key: Key, now: Day, bounds: Bounds) -> Optional[UInt64]:
        """The memory a typical recent sample of `key` asks for on `now`:
        `round_up_256MiB(1.2 * median + 128 MiB)` of the last 32 samples (the
        larger middle one for an even count), at least `MIN_MEMORY`, over the
        fresh summaries of the key's levels (the larger of L1 and L2). None when
        no fresh summary holds a memory sample. It is what a key that stands in
        for another books (a kind for a target with no run of its own), where
        one heavy member must not size every other. A level's kill floor counts
        only while that level is raise-only on `now`, that is while its kills
        are frequent (two own-limit kill events within `KILL_WINDOW_RUNS` runs,
        for `RAISE_ONLY_DAYS` days): one kill of one member raises that
        member's own key (`Summaries.key_floor`), not every key the level
        stands in for. It can reach `bounds.host_memory`."""
        var at = _clamped(now)
        var levels = self._fresh_levels(key, at)
        var best = Optional[UInt64]()
        for i in range(len(levels)):
            var median = levels[i].median_memory(bounds, at)
            if Bool(median) and ((not best) or median.value() > best.value()):
                best = median
        return best

    def mean_memory(self, key: Key, now: Day) -> Optional[UInt64]:
        """The flat figure of the mean memory charge of `key` on `now`, in
        bytes: the plain mean of the last 32 memory samples of the first fresh
        level (L1, then L2) that holds a memory sample, with no margin, step,
        least booking or floor; None when no fresh level holds one. It can reach
        `bounds.host_memory`: the caller decides what that means."""
        var levels = self._fresh_levels(key, _clamped(now))
        for i in range(len(levels)):
            var mean = levels[i].mean_memory()
            if mean:
                return mean
        return None

    def max_memory(self, key: Key, now: Day) -> Optional[UInt64]:
        """The highest measured memory in the summary of `key` on `now`, in bytes:
        the larger of the largest of the last 32 memory samples (each a run's
        peak; kills and held samples as recorded) and the largest lower bound of
        a recent run that ended cancelled or lost
        (`Summary.memory_lower_bound`), of the first fresh level (L1, then L2)
        that holds either, with no margin, step, least booking or floor. None
        when no fresh level holds one (no run of `key` measured its memory, or
        none recently enough). It can reach `bounds.host_memory`: the caller
        decides what that means."""
        var levels = self._fresh_levels(key, _clamped(now))
        for i in range(len(levels)):
            var most = levels[i].max_memory()
            var bound = levels[i].memory_lower_bound()
            if Bool(bound) and ((not most) or bound.value() > most.value()):
                most = bound
            if most:
                return most
        return None

    def memory_lower_bound(self, key: Key, now: Day) -> Optional[UInt64]:
        """The largest lower bound of the memory of `key` on `now`, in bytes
        (`Summary.memory_lower_bound`: the peak plus the swap peak of a recent
        run of it that ended cancelled or lost after its memory was measured,
        below the host, with no margin), from the first fresh level (L1, then
        L2) that holds one; None when no fresh level does. It is no estimate,
        mean or curve: the caller charges at least it."""
        var levels = self._fresh_levels(key, _clamped(now))
        for i in range(len(levels)):
            var bound = levels[i].memory_lower_bound()
            if bound:
                return bound
        return None

    def cpu(self, key: Key, now: Day, bounds: Bounds) -> Optional[UInt32]:
        """The CPU estimate of `key` on `now`, in millicores, from the first
        fresh level (L1, then L2) that holds a CPU sample, whatever its number
        of memory samples; None when no fresh level holds one (the caller books
        its own unlearned CPU)."""
        var levels = self._fresh_levels(key, _clamped(now))
        for i in range(len(levels)):
            if levels[i].has_cpu_sample():
                return levels[i].cpu(bounds)
        return None

    def curve_cpu_millis(self, key: Key, now: Day, bounds: Bounds) -> Optional[UInt32]:
        """What a job of `key` is charged flat by a curve host on `now`, in
        millicores (`Summary.curve_cpu_millis`), from the first fresh level (L1,
        then L2) that holds a CPU sample; None when no fresh level holds one
        (the caller charges its own unlearned CPU)."""
        var levels = self._fresh_levels(key, _clamped(now))
        for i in range(len(levels)):
            if levels[i].has_cpu_sample():
                return levels[i].curve_cpu_millis(bounds)
        return None

    def estimate(self, key: Key, now: Day, bounds: Bounds, hint: Hint) raises Fallback -> Estimate:
        """The size to book for an action of `key` on `now`, or why there is
        none (the `Fallback` it raises).

        The first level with at least `N_MIN` samples answers; failing that the
        first with enough samples to raise (the estimate is then at least the
        default booking). Both levels' floors apply, and a raise-only state at
        either level forbids lowering. The client's `hint` is never lowered. A
        result that would reach `bounds.host_memory` (hint included) is
        `Fallback.OverCap`: the package never returns a whole-host booking."""
        var at = _clamped(now)
        var l1 = Optional[Summary]()
        if key.has_cfg():
            l1 = self.get(key)
        var l2 = self.get(key.l2())
        var f1 = Optional[Summary]()
        var f2 = Optional[Summary]()
        if Bool(l1) and _fresh(l1.value(), at):
            f1 = l1.value().copy()
        if Bool(l2) and _fresh(l2.value(), at):
            f2 = l2.value().copy()
        if (not f1) and (not f2):
            if Bool(l1) or Bool(l2):
                raise Fallback.Stale
            raise Fallback.Missing
        var level = Level.L1
        var chosen = Optional[Summary]()
        if Bool(f1) and f1.value().samples() >= N_MIN:
            chosen = f1.value().copy()
        elif Bool(f2) and f2.value().samples() >= N_MIN:
            chosen = f2.value().copy()
            level = Level.L2
        elif Bool(f1) and f1.value().usable():
            chosen = f1.value().copy()
        elif Bool(f2) and f2.value().usable():
            chosen = f2.value().copy()
            level = Level.L2
        if not chosen:
            raise Fallback.Cold
        var raise_only = False
        var floor = UInt64(0)
        if f1:
            raise_only = raise_only or f1.value().raise_only(at)
            floor = max64(floor, f1.value().floor(bounds))
        if f2:
            raise_only = raise_only or f2.value().raise_only(at)
            floor = max64(floor, f2.value().floor(bounds))
        var memory = max64(chosen.value().memory(bounds, raise_only), floor)
        if hint.memory_bytes:
            memory = max64(memory, hint.memory_bytes.value())
        if memory >= bounds.host_memory:
            raise Fallback.OverCap
        var cpu = chosen.value().cpu(bounds)
        if Bool(hint.cpu_millis) and hint.cpu_millis.value() > cpu:
            cpu = hint.cpu_millis.value()
        return Estimate(memory, cpu, level, chosen.value().life_minutes())
