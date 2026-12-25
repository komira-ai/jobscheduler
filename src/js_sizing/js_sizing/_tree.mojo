# =============================================================================
# _tree.mojo: `GrowMap`, an ordered map that holds as many entries as it is
# given. Internal to the package.
#
# What the Rust crate holds in a `BTreeMap`. The entries live in komira's
# `SortedMap`, which holds at most the capacity it was made with and cannot be
# copied; a `GrowMap` moves its entries into a map of twice the capacity when a
# new key arrives at a full one, as `TextMap` of `js_types` does. Every read is
# by key, or the first key from a bound, so no range outlives a call.
#
# The calls into `SortedMap` raise only for a negative capacity, a full map, a
# change while a range is open or a range read past its end; this module makes
# none of them, so each failure branch is unreachable and ends the process
# (`abort`), never a silent different answer.
# =============================================================================

from std.os import abort

from containers.sorted_map import SortedMap, SortedRange


def _new_map[
    K: Comparable & Copyable & Deinitable,
    V: Copyable & Deinitable,
](capacity: Int) -> SortedMap[K, V]:
    """An empty `SortedMap` of `capacity` (never negative here)."""
    try:
        return SortedMap[K, V](capacity)
    except e:
        abort(String("GrowMap: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more


struct GrowMap[
    K: Comparable & Copyable & Deinitable,
    V: Copyable & Deinitable,
](Movable, Sized):
    """An ordered map of `K` to `V` with no bound on its entries."""

    var _map: SortedMap[Self.K, Self.V]

    def __init__(out self):
        """An empty map."""
        self._map = _new_map[Self.K, Self.V](0)

    def __len__(self) -> Int:
        """The number of entries."""
        return len(self._map)

    def get(self, key: Self.K) -> Optional[Self.V]:
        """A copy of the value of `key`, or None."""
        return self._map.get(key)

    def contains(self, key: Self.K) -> Bool:
        """Whether the map holds `key`."""
        return self._map.contains(key)

    def put(mut self, var key: Self.K, var value: Self.V):
        """Sets the value of `key`, making room for a new key first."""
        if len(self._map) == self._map.capacity() and not self._map.contains(key):
            self._grow()
        try:
            _ = self._map.insert(key^, value^)
        except e:
            abort(String("GrowMap: ") + String(e))  # cov: unreachable room is made first and no range outlives a call

    def take(mut self, key: Self.K) -> Optional[Self.V]:
        """Removes `key`; its value, or None when the map did not hold it."""
        try:
            return self._map.remove(key)
        except e:
            abort(String("GrowMap: ") + String(e))  # cov: unreachable a removal raises only while a range is open

    def keys(self) -> List[Self.K]:
        """Every key, in ascending order."""
        var out = List[Self.K](capacity=len(self._map))
        var cursor = SortedRange(0, len(self._map))
        while self._map.next(cursor):
            try:
                out.append(self._map.key(cursor))
            except e:
                abort(String("GrowMap: ") + String(e))  # cov: unreachable read only after `next` returned True
        return out^

    def first_from(mut self, lo: Self.K) -> Optional[Self.K]:
        """The first key that is not before `lo`, or None."""
        var cursor = self._map.open_range_from(lo)
        var first = Optional[Self.K]()
        if self._map.next(cursor):
            try:
                first = self._map.key(cursor)
            except e:
                abort(String("GrowMap: ") + String(e))  # cov: unreachable read only after `next` returned True
        try:
            self._map.close_range(cursor^)
        except e:
            abort(String("GrowMap: ") + String(e))  # cov: unreachable the range was opened above
        return first^

    def first(self) -> Optional[Self.K]:
        """The first key, or None."""
        var cursor = SortedRange(0, len(self._map))
        if self._map.next(cursor):
            try:
                return self._map.key(cursor)
            except e:
                abort(String("GrowMap: ") + String(e))  # cov: unreachable read only after `next` returned True
        return None

    def _grow(mut self):
        """Moves the entries into a map of twice the capacity (at least 4)."""
        var want = 2 * self._map.capacity()
        if want < 4:
            want = 4
        var grown = _new_map[Self.K, Self.V](want)
        var cursor = SortedRange(0, len(self._map))
        while self._map.next(cursor):
            try:
                _ = grown.insert(self._map.key(cursor), self._map.value(cursor))
            except e:
                abort(String("GrowMap: ") + String(e))  # cov: unreachable the new map has room for every entry
        self._map = grown^
