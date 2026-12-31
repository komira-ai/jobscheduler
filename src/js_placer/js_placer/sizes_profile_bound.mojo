# =============================================================================
# sizes_profile_bound.mojo: the profiles of every class, bounded by a budget of
# the bytes they hold (`ProfileBudget`): each class's bytes are counted as it
# learns (`class_bytes`). The server sets the budget at its start from the
# memory limit of its own process; a placer given none bounds nothing.
#
# A class is in use while a job queued, placed or running names it: its own
# class, its target class, its target kind class or its kind (`Classes.name`).
# A class in use is never let go, at the budget or over it. The classes not in
# use go in one of two ways, the one whose last run ended earliest first, found
# through an index of those classes by the end of their last run (a class in use
# is out of the index while it is in use):
#
# - Released, in the background (`Classes.release`, at each pass over the queued
#   jobs): once the classes hold more than nine tenths of the budget, until they
#   hold four fifths of it, but never a class whose last run ended within the
#   budget's keep window (the server's history retention). The release stops at
#   the first such class: every class after it in the index ended later.
# - Evicted at the budget (`Classes.put`): once a class puts the classes over
#   the whole budget, until they are under it again, whenever their last run
#   ended. This one too, when its own last run ended before every other's and no
#   job names it.
#
# When the classes in use alone hold more than the budget, they are kept:
# `ProfileMemory.over_budget` says so, each crossing of the budget is counted and
# logged once, and nothing is let go until a job ends and its classes are no
# longer in use. `Classes.memory` says what they hold, their budget, how many
# classes went each way and whether they are over it.
#
# The port of `crates/js-sched-placer/src/sizes_profile_bound.rs`.
#
# Differences from Rust:
# - `CLASS_PROFILE_BYTES` is the `size_of::<ClassProfile>()` of the Rust build,
#   376: its two profiles (a unit of 8 bytes and two `VecDeque`s of 32 each: 72
#   apiece), its six windows, series and spans (a `VecDeque` of 32 each) and
#   its `u64`. Mojo has no size of a struct to ask. The key's own bytes are
#   `js_sizing.store.KEY_BYTES`, as `Summaries.entry_bytes` counts them.
# - The `BTreeMap`s are `OrderedMap`s; the `BTreeSet<(u64, Key)>` of the by-end
#   index is two lists kept in step, sorted by the end and then the key.
#   `by_end_index` reads it as pairs.
# - Rust's field `bytes` is `_bytes` beside the method `byte_count`; `bound` and
#   `budget` are public fields, which the tests read.
# - The most bytes a bound holds with no budget is the largest `Int`.
# - `Classes.get`, `values` and `take` answer copies or moved values, never a
#   borrow of the map's.
# - A copy of `Classes` counts its own bytes, as Rust's `Clone` does, and shares
#   the counters (`Dropped`) and the log.
# - The counters are fields of a record behind an `ArcPointer`, not atomics.
# - `Classes.retain_named` takes the jobs to keep as a list, where Rust takes
#   a predicate.
# - The warning of a crossing of the budget goes to the field `log`, which
#   `JobSizes.with_log` hands to the profiles; `carry_from` takes the log of the
#   classes it replaces.
# - `bound_to_ended_after`, which Rust compiles for tests alone, is always
#   compiled, and raises where Rust panics.
# =============================================================================

from std.memory import ArcPointer

from js_sched.ordered import OrderedMap, set_of
from js_sizing import Key
from js_sizing.store import KEY_BYTES
from js_types import JobId

from js_placer._arith import sat_sub
from js_placer.log import LogField, LogLevel, PlaceLog
from js_placer.sizes_class import ClassProfile
from js_placer.telemetry import ProfileMemory

# The target of the line this module logs.
comptime TARGET: String = "js_placer::sizes_profile_bound"

# The share of the server's memory limit the class profiles may hold: one part in
# four. The profiles are the one part of the server that grows with the farm's
# classes; the rest (the flat summaries, bounded by `js_sizing.MAX_BYTES`, the job
# tables of a pass, the runtime) is bounded by its own constants and the queue, and
# keeps three quarters, with room for the allocator's rounding that `class_bytes`
# does not count. A class that keeps 64 runs of 128 seconds in each resource holds
# about 116 KB, and the most a class holds is about 132 KB.
comptime PROFILE_SHARE_OF_MEMORY: UInt64 = 4

# Milliseconds in a day.
comptime MILLIS_PER_DAY: UInt64 = 86_400_000

# The largest `Int`: the bound of classes that are bounded by no budget.
comptime _UNBOUNDED: Int = 9223372036854775807

# The bytes of a `ClassProfile` itself (`size_of` in the Rust build).
comptime CLASS_PROFILE_BYTES: Int = 376

# The bytes of the end of a class's last run in the by-end index.
comptime _END_BYTES: Int = 8


@fieldwise_init
struct ProfileBudget(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What the class profiles may hold, and which classes the background
    release keeps."""

    var bytes: Optional[UInt64]
    """The most bytes the profiles hold, as the placer counts a class's bytes;
    None bounds nothing, as the default does."""
    var keep_ms: UInt64
    """How long after its last run ended a class is kept by the background
    release, in milliseconds."""

    def __init__(out self):
        """No bound, no keep window."""
        self.bytes = Optional[UInt64]()
        self.keep_ms = 0

    @staticmethod
    def of_memory_limit(limit_bytes: UInt64, keep_days: UInt64) -> Self:
        """The budget of a server whose memory limit is `limit_bytes`: a quarter
        of it, rounded down, keeping from the background release every class
        whose last run ended within `keep_days` days (the server's history
        retention)."""
        var keep = UInt64(18446744073709551615)
        if keep_days <= keep // MILLIS_PER_DAY:
            keep = keep_days * MILLIS_PER_DAY
        return Self(Optional[UInt64](limit_bytes // PROFILE_SHARE_OF_MEMORY), keep)

    def bound(self) -> Int:
        """The bound of the classes' bytes: the budget's, or the largest `Int`
        with none."""
        if not self.bytes:
            return _UNBOUNDED
        var bytes = self.bytes.value()
        if bytes > UInt64(_UNBOUNDED):
            return _UNBOUNDED
        return Int(bytes)

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.bytes) != Bool(other.bytes):
            return False
        if Bool(self.bytes) and self.bytes.value() != other.bytes.value():
            return False
        return self.keep_ms == other.keep_ms

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def class_bytes(key: Key, class_: ClassProfile) -> Int:
    """The bytes the class `key` holds with its profiles `class_`, which the
    bound counts: the class itself, its key twice (in the map and in the index)
    with the names it holds, the end of its last run in the index, and the
    buffers of its two profiles, the series of their runs, its memory spans and
    its four windows. The allocator's rounding and the trees' spare slots are
    not counted."""
    return (
        2 * (KEY_BYTES + key.heap_bytes())
        + CLASS_PROFILE_BYTES
        + _END_BYTES
        + class_.cpu.heap_bytes()
        + class_.cpu_curves.heap_bytes()
        + class_.memory.heap_bytes()
        + class_.memory_curves.heap_bytes()
        + class_.memory_spans.heap_bytes()
        + class_.series.heap_bytes()
        + class_.held_out.heap_bytes()
        + class_.memory_series.heap_bytes()
        + class_.scored.heap_bytes()
    )


def _before(end_a: UInt64, key_a: Key, end_b: UInt64, key_b: Key) -> Bool:
    """Whether the index puts (`end_a`, `key_a`) before (`end_b`, `key_b`)."""
    return end_a < end_b or (end_a == end_b and key_a < key_b)


struct Dropped(Movable):
    """How many classes went each way, counted once for every copy of the
    classes: a copy (a teaching's history) and the classes a load puts in their
    place (`Classes.carry_from`) count on the same counters, so the counts never
    go down when one takes the other's place."""

    var released: UInt64
    """The classes the background release let go (`Classes.release`)."""
    var evicted: UInt64
    """The classes the budget evicted (`Classes.put`)."""
    var over: Bool
    """Whether the classes held more than the budget at the last count
    (`Classes.counted`)."""
    var crossings: UInt64
    """How many times the classes went over the budget, each time none of them
    could be let go."""

    def __init__(out self):
        """Nothing counted, not over the budget."""
        self.released = 0
        self.evicted = 0
        self.over = False
        self.crossings = 0


struct Classes(Copyable, Movable):
    """The classes' profiles, the index of their last runs, and the bytes they
    hold."""

    var _map: OrderedMap[Key, ClassProfile]
    # The end of each held class's last run, by key: what the index is made from,
    # read without a copy of the class.
    var _last: OrderedMap[Key, UInt64]
    # The end of each class not in use's last run, so the earliest comes first
    # (of two that ended at once, the smaller key), and the class's key at the
    # same index. A class in use is not in it.
    var _end_at: List[UInt64]
    var _end_key: List[Key]
    # The classes each job queued, placed or running names (`Classes.name`).
    var _named: OrderedMap[JobId, List[Key]]
    # How many of those jobs name each class: the classes in use.
    var _in_use: OrderedMap[Key, Int]
    # The sum of `class_bytes` over the classes held.
    var _bytes: Int
    var bound: Int
    """The most bytes held once a class is put: the budget's
    (`ProfileBudget.bound`)."""
    var budget: ProfileBudget
    """The budget the bound and the keep window of the background release come
    from."""
    var _dropped: ArcPointer[Dropped]
    var log: PlaceLog
    """Where the crossing of the budget is said."""

    def __init__(out self):
        """No class, bounded by no budget."""
        self._map = OrderedMap[Key, ClassProfile]()
        self._last = OrderedMap[Key, UInt64]()
        self._end_at = List[UInt64]()
        self._end_key = List[Key]()
        self._named = OrderedMap[JobId, List[Key]]()
        self._in_use = OrderedMap[Key, Int]()
        self._bytes = 0
        self.bound = _UNBOUNDED
        self.budget = ProfileBudget()
        self._dropped = ArcPointer[Dropped](Dropped())
        self.log = PlaceLog.silent()

    def __init__(out self, *, bound: Int):
        """No class, bounded at `bound` bytes."""
        self._map = OrderedMap[Key, ClassProfile]()
        self._last = OrderedMap[Key, UInt64]()
        self._end_at = List[UInt64]()
        self._end_key = List[Key]()
        self._named = OrderedMap[JobId, List[Key]]()
        self._in_use = OrderedMap[Key, Int]()
        self._bytes = 0
        self.bound = bound
        self.budget = ProfileBudget()
        self._dropped = ArcPointer[Dropped](Dropped())
        self.log = PlaceLog.silent()

    def __init__(out self, *, copy: Self):
        """A copy counts its own bytes: a cloned buffer holds only what it
        keeps, often less than the original's, and `take` subtracts what the
        copy's class counts now."""
        self._map = copy._map.copy()
        self._last = copy._last.copy()
        self._end_at = copy._end_at.copy()
        self._end_key = copy._end_key.copy()
        self._named = copy._named.copy()
        self._in_use = copy._in_use.copy()
        self.bound = copy.bound
        self.budget = copy.budget
        self._dropped = copy._dropped.copy()
        self.log = copy.log.copy()
        var sum = 0
        for i in range(len(self._map)):
            sum += class_bytes(self._map.key_at(i), self._map.value_at(i))
        self._bytes = sum

    @staticmethod
    def with_bound(bound: Int) -> Self:
        """No class, bounded at `bound` bytes."""
        return Self(bound=bound)

    def get(self, key: Key) -> Optional[ClassProfile]:
        """The profiles of the class `key`, if it has them (a copy)."""
        return self._map.get(key)

    def contains(self, key: Key) -> Bool:
        """Whether the class `key` has profiles."""
        return self._map.contains(key)

    def len(self) -> Int:
        """How many classes have profiles."""
        return len(self._map)

    def keys(self) -> List[Key]:
        """Every class that has profiles, in key order."""
        return self._map.keys()

    def values(self) -> List[ClassProfile]:
        """Every class's profiles, in key order (copies)."""
        var out = List[ClassProfile]()
        for i in range(len(self._map)):
            out.append(self._map.value_at(i))
        return out^

    def byte_count(self) -> Int:
        """The bytes the classes held count (`class_bytes`)."""
        return self._bytes

    def set_bound(mut self, bound: Int):
        """The classes bounded at `bound` bytes from the next `put` on."""
        self.bound = bound

    def by_end_index(self) -> List[Tuple[UInt64, Key]]:
        """The by-end index: each class not in use's last run's end and key,
        earliest first (of two that ended at once, the smaller key)."""
        var out = List[Tuple[UInt64, Key]]()
        for i in range(len(self._end_at)):
            out.append((self._end_at[i], self._end_key[i].copy()))
        return out^

    def _lower(self, end: UInt64, key: Key) -> Int:
        """The first place of the index that is not before (`end`, `key`)."""
        var lo = 0
        var hi = len(self._end_at)
        while lo < hi:
            var mid = (lo + hi) // 2
            if _before(self._end_at[mid], self._end_key[mid], end, key):
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _index_insert(mut self, end: UInt64, key: Key):
        """Puts (`end`, `key`) in the index unless it is there."""
        var at = self._lower(end, key)
        if not (at < len(self._end_at) and self._end_at[at] == end and self._end_key[at] == key):
            self._end_at.insert(at, end)
            self._end_key.insert(at, key.copy())

    def _index_remove(mut self, end: UInt64, key: Key):
        """Takes (`end`, `key`) out of the index when it is there."""
        var at = self._lower(end, key)
        if at < len(self._end_at) and self._end_at[at] == end and self._end_key[at] == key:
            _ = self._end_at.pop(at)
            _ = self._end_key.pop(at)

    def take(mut self, key: Key) -> Optional[ClassProfile]:
        """Takes the class `key` out, with its bytes; None when it has no
        profiles. A caller that changes a class takes it, changes it and `put`s
        it back, so its bytes are counted again as they now stand."""
        var taken = self._map.remove(key)
        if not taken:
            return Optional[ClassProfile]()
        var class_ = taken.take()
        _ = self._last.remove(key)
        self._index_remove(class_.last_ended_ms, key)
        self._bytes -= class_bytes(key, class_)
        return Optional[ClassProfile](class_^)

    def put(mut self, key: Key, var class_: ClassProfile):
        """Holds `class_` as the profiles of `key`, which has none (it was taken
        or is new), then evicts the classes not in use whose last run ended
        earliest while the classes hold more than the bound: `class_` too, when
        no job names it and its own last run ended before every other's."""
        self._bytes += class_bytes(key, class_)
        if not self._in_use.contains(key):
            self._index_insert(class_.last_ended_ms, key)
        self._last.insert(key.copy(), class_.last_ended_ms)
        self._map.insert(key.copy(), class_^)
        self._evict_over_bound()

    def is_named(self, job: JobId) -> Bool:
        """Whether `job` is named: its classes are in use (`Classes.name`)."""
        return self._named.contains(job)

    def name(mut self, job: JobId, keys: List[Key]):
        """Names `keys` as the classes the job `job`, queued, placed or running,
        reads its curves from: they are in use until `retain_named` lets the job
        go. A job already named names nothing more."""
        if self._named.contains(job):
            return
        var named = set_of(keys)
        for i in range(len(named)):
            var jobs = 0
            var held = self._in_use.get(named[i])
            if held:
                jobs = held.value()
            jobs += 1
            self._in_use.insert(named[i].copy(), jobs)
            if jobs == 1:
                var ended = self._last.get(named[i])
                if ended:
                    self._index_remove(ended.value(), named[i])
        self._named.insert(job.copy(), named^)

    def retain_named(mut self, keep: List[JobId]):
        """Lets go the jobs `keep` does not say are still queued, placed or
        running: the classes only they named are no longer in use, and go by the
        order of their last run when the classes hold more than the bound."""
        var kept = set_of(keep)
        var gone = List[JobId]()
        var jobs = self._named.keys()
        for i in range(len(jobs)):
            if not _contains(kept, jobs[i]):
                gone.append(jobs[i].copy())
        if len(gone) == 0:
            return
        for i in range(len(gone)):
            var removed = self._named.remove(gone[i])
            if not removed:
                continue
            var keys = removed.take()
            for k in range(len(keys)):
                var count = 1
                var held = self._in_use.get(keys[k])
                if held:
                    count = held.value()
                count -= 1
                if count == 0:
                    _ = self._in_use.remove(keys[k])
                    var ended = self._last.get(keys[k])
                    if ended:
                        self._index_insert(ended.value(), keys[k])
                else:
                    self._in_use.insert(keys[k].copy(), count)
        self._evict_over_bound()

    def set_budget(mut self, budget: ProfileBudget):
        """Bounds the classes by `budget` from now on, evicting at once the
        classes whose last run ended earliest while they hold more than it."""
        self.budget = budget
        self.bound = budget.bound()
        self._evict_over_bound()

    def carry_from(mut self, replaced: Classes):
        """Takes the place of `replaced`: names the classes its jobs name, bounds
        these classes by its budget, evicting at once while they hold more than
        it, and counts on its counters and says its crossings to its log from now
        on."""
        self._dropped = replaced._dropped.copy()
        self.log = replaced.log.copy()
        self._named = replaced._named.copy()
        self._in_use = replaced._in_use.copy()
        self._end_at = List[UInt64]()
        self._end_key = List[Key]()
        for i in range(len(self._last)):
            var key = self._last.key_at(i)
            if not self._in_use.contains(key):
                self._index_insert(self._last.value_at(i), key)
        self.set_budget(replaced.budget)

    def release(mut self, now_ms: UInt64) -> Int:
        """The background release at `now_ms` (the module header): when the
        classes hold more than nine tenths of the bound, lets the classes whose
        last run ended earliest go until they hold four fifths of it, stopping at
        the first class whose last run ended within the budget's keep window.
        Answers how many went."""
        if self._bytes <= self.bound - self.bound // 10:
            return 0
        var low = self.bound - self.bound // 5
        var kept_from = sat_sub(now_ms, self.budget.keep_ms)
        var released = 0
        while (
            len(self._end_at) > 0
            and self._bytes > low
            and self._end_at[0] < kept_from
        ):
            var oldest = self._end_key[0].copy()
            _ = self.take(oldest)
            released += 1
        ref dropped = self._dropped[]
        dropped.released += UInt64(released)
        self._counted()
        return released

    def memory(self) -> ProfileMemory:
        """What the classes hold, their budget and how many went each way."""
        ref dropped = self._dropped[]
        return ProfileMemory(
            UInt64(self._bytes),
            self.budget.bytes.copy(),
            dropped.released,
            dropped.evicted,
            self._bytes > self.bound,
            dropped.crossings,
        )

    def bound_to_ended_after(mut self, ended_ms: UInt64) raises:
        """Bounds the classes at the bytes of those whose last run ended after
        `ended_ms`, and puts the class whose last run ended latest back, so that
        `put` drops the classes whose last run ended by then, the earliest first,
        as a farm's profiles drop a class idle for hours while busier classes
        learn. The classes hold at least one class."""
        var bound = 0
        for i in range(len(self._map)):
            if self._last.value_at(i) > ended_ms:
                bound += class_bytes(self._map.key_at(i), self._map.value_at(i))
        self.bound = bound
        if len(self._end_key) == 0:
            raise Error("a class")
        var latest = self._end_key[len(self._end_key) - 1].copy()
        var taken = self.take(latest)
        self.put(latest, taken.take())

    def _evict_over_bound(mut self):
        """Evicts the classes not in use whose last run ended earliest while the
        classes hold more than the bound, counting each; when none is left to
        evict and they still hold more, they are over the budget
        (`Classes._counted`)."""
        while len(self._end_key) > 0 and self._bytes > self.bound:
            var oldest = self._end_key[0].copy()
            _ = self.take(oldest)
            ref dropped = self._dropped[]
            dropped.evicted += 1
        self._counted()

    def _counted(mut self):
        """Counts a crossing of the budget, and logs it once, when the classes
        hold more than the bound where the last count found them under it; the
        classes in use are all that is left to let go, and they are kept."""
        var over = self._bytes > self.bound
        ref dropped = self._dropped[]
        var was = dropped.over
        dropped.over = over
        if over and not was:
            dropped.crossings += 1
            var budget = UInt64(0)
            if self.budget.bytes:
                budget = self.budget.bytes.value()
            var fields = List[LogField]()
            fields.append(LogField("held_bytes", String(self._bytes)))
            fields.append(LogField("budget_bytes", String(budget)))
            fields.append(LogField("classes_in_use", String(len(self._map) - len(self._end_at))))
            self.log.say(
                LogLevel.Warn,
                TARGET,
                "the class profiles hold more than their budget, every class left is one a job names, so none is let go",
                fields,
            )


def _contains(sorted_jobs: List[JobId], job: JobId) -> Bool:
    """Whether `job` is in the sorted list `sorted_jobs`."""
    var lo = 0
    var hi = len(sorted_jobs)
    while lo < hi:
        var mid = (lo + hi) // 2
        if sorted_jobs[mid] < job:
            lo = mid + 1
        else:
            hi = mid
    return lo < len(sorted_jobs) and not (job < sorted_jobs[lo])
