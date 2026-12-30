# =============================================================================
# sizes_profile_bound.mojo: the profiles of every class, bounded by the bytes
# they hold (`PROFILE_BYTES`): each class's bytes are counted as it learns
# (`class_bytes`), and once a class puts the store over its bound the classes
# whose last run ended earliest go until it is under it again. An index of the
# classes by the end of their last run finds the earliest by bisection.
#
# The port of `crates/js-sched-placer/src/sizes_profile_bound.rs`.
#
# Differences from Rust:
# - `CLASS_PROFILE_BYTES` is the `size_of::<ClassProfile>()` of the Rust build,
#   376: its two profiles (a unit of 8 bytes and two `VecDeque`s of 32 each: 72
#   apiece), its six windows, series and spans (a `VecDeque` of 32 each) and
#   its `u64`. Mojo has no size of a struct to ask. The key's own bytes are
#   `js_sizing.store.KEY_BYTES`, as `Summaries.entry_bytes` counts them.
# - The `BTreeMap<Key, ClassProfile>` is an `OrderedMap`; the
#   `BTreeSet<(u64, Key)>` of the by-end index is two lists kept in step, sorted
#   by the end and then the key. `by_end_index` reads it as pairs.
# - Rust's field `bytes` is `_bytes` beside the method `byte_count`; `bound`
#   is a public field, which the tests read and set (`set_bound`).
# - `Classes.get`, `values` and `take` answer copies or moved values, never a
#   borrow of the map's.
# - A copy of `Classes` counts its own bytes, as Rust's `Clone` does.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_sizing import Key
from js_sizing.store import KEY_BYTES

from js_placer.sizes_class import ClassProfile

# The most bytes the profiles of all classes hold (`class_bytes`). A class that
# learned one run holds about 1 KB, one that keeps 64 runs of 128 s or more
# about 44 KB, and one whose 64 runs also last past 1888 s (each holding all 56
# of its memory spans after 128 s) under 61 KB, all without the series of its
# runs (below). The 27,579 classes the farm ran in three days needed about 140
# MiB before the spans and the series were kept, and all 70,219 its job store
# kept over seven days about 273 MiB, a third of them classes that no job names
# any more. That 140 MiB counts neither the spans nor the series, so it is not
# known whether 256 MiB still holds the three days: the classes' mix of runs
# and lengths is not measured with them, and a class the bound drops loses its
# history. Each run a class keeps also keeps its series of each resource: at
# most 128 points of 4 bytes and a record of 48 bytes, so 64 runs add at most
# about 72 KB for both: a class of runs of 128 points in each resource holds
# about 116 KB (116,114 bytes measured) and the most a class holds is about 132
# KB (131,730 bytes measured, runs past 1888 s with their spans too): about
# 2,000 such classes in the bound, where the most a class held before the
# series was 61 KB, 4,400 classes, three times the 1,467 classes that ran 24
# times or more in a day. The bound is not changed for the series: that is the
# most a class holds, not a measure of the farm's classes.
comptime PROFILE_BYTES: Int = 256 << 20

# The bytes of a `ClassProfile` itself (`size_of` in the Rust build).
comptime CLASS_PROFILE_BYTES: Int = 376

# The bytes of the end of a class's last run in the by-end index.
comptime _END_BYTES: Int = 8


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


struct Classes(Copyable, Movable):
    """The classes' profiles, the index of their last runs, and the bytes they
    hold."""

    var _map: OrderedMap[Key, ClassProfile]
    # The end of each class's last run, so the earliest comes first (of two that
    # ended at once, the smaller key), and the class's key at the same index.
    var _end_at: List[UInt64]
    var _end_key: List[Key]
    # The sum of `class_bytes` over the classes held.
    var _bytes: Int
    var bound: Int
    """The most bytes held once a class is put."""

    def __init__(out self):
        """No class, bounded at `PROFILE_BYTES`."""
        self._map = OrderedMap[Key, ClassProfile]()
        self._end_at = List[UInt64]()
        self._end_key = List[Key]()
        self._bytes = 0
        self.bound = PROFILE_BYTES

    def __init__(out self, *, bound: Int):
        """No class, bounded at `bound` bytes."""
        self._map = OrderedMap[Key, ClassProfile]()
        self._end_at = List[UInt64]()
        self._end_key = List[Key]()
        self._bytes = 0
        self.bound = bound

    def __init__(out self, *, copy: Self):
        """A copy counts its own bytes: a cloned buffer holds only what it
        keeps, often less than the original's, and `take` subtracts what the
        copy's class counts now."""
        self._map = copy._map.copy()
        self._end_at = copy._end_at.copy()
        self._end_key = copy._end_key.copy()
        self.bound = copy.bound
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
        """The by-end index: each class's last run's end and key, earliest
        first (of two that ended at once, the smaller key)."""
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

    def take(mut self, key: Key) -> Optional[ClassProfile]:
        """Takes the class `key` out, with its bytes; None when it has no
        profiles. A caller that changes a class takes it, changes it and `put`s
        it back, so its bytes are counted again as they now stand."""
        var taken = self._map.remove(key)
        if not taken:
            return Optional[ClassProfile]()
        var class_ = taken.take()
        var at = self._lower(class_.last_ended_ms, key)
        if (
            at < len(self._end_at)
            and self._end_at[at] == class_.last_ended_ms
            and self._end_key[at] == key
        ):
            _ = self._end_at.pop(at)
            _ = self._end_key.pop(at)
        self._bytes -= class_bytes(key, class_)
        return Optional[ClassProfile](class_^)

    def put(mut self, key: Key, var class_: ClassProfile):
        """Holds `class_` as the profiles of `key`, which has none (it was taken
        or is new), then removes the classes whose last run ended earliest while
        the classes hold more than the bound: `class_` too, when its own last
        run ended before every other's."""
        self._bytes += class_bytes(key, class_)
        var at = self._lower(class_.last_ended_ms, key)
        if not (
            at < len(self._end_at)
            and self._end_at[at] == class_.last_ended_ms
            and self._end_key[at] == key
        ):
            self._end_at.insert(at, class_.last_ended_ms)
            self._end_key.insert(at, key.copy())
        self._map.insert(key.copy(), class_^)
        while len(self._end_key) > 0 and self._bytes > self.bound:
            var oldest = self._end_key[0].copy()
            _ = self.take(oldest)
