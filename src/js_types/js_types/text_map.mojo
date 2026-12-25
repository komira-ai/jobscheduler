# =============================================================================
# text_map.mojo: `TextMap`, an ordered map of text to text.
#
# What the Rust crate holds in a `BTreeMap<String, String>`: a host's
# `Capabilities`, a request's labels and a validated label set. The entries are
# kept in ascending key order (bytewise, as Rust orders `String`), whatever the
# order they were inserted in, and every reader sees them in that order, so two
# maps with the same entries read alike (rule R4: no hash order in this
# package).
#
# The entries live in komira's `SortedMap` (containers.sorted_map). A
# `SortedMap` holds at most the capacity it was made with and cannot be copied;
# a `TextMap` is a plain value, copied as the Rust map is cloned, and holds as
# many entries as it is given, as the Rust map does: an insert of a new key into
# a full map moves the entries into a map of twice the capacity. Every read is
# by key, or in key order through a range this module opens on positions it
# reads itself, so a reader needs no mutable map.
#
# The calls into `SortedMap` raise only for a negative capacity, a full map, a
# change while a range is open or a range read past its end; this module makes
# none of them, so each call's failure branch is unreachable and ends the
# process (`abort`), never a silent different answer.
# =============================================================================

from std.os import abort

from containers.sorted_map import SortedMap, SortedRange


struct TextMap(Copyable, Equatable, Movable, Sized):
    """An ordered map of `String` keys to `String` values, read in ascending
    key order. A copy is a new map with the same entries."""

    var _map: SortedMap[String, String]

    def __init__(out self):
        """An empty map."""
        self._map = _new_map(0)

    def __init__(out self, *, copy: Self):
        self._map = _new_map(copy._map.capacity())
        var keys = copy.keys()
        var values = copy.values()
        for i in range(len(keys)):
            _insert(self._map, keys[i], values[i])

    def __len__(self) -> Int:
        """The number of entries."""
        return len(self._map)

    def is_empty(self) -> Bool:
        """Whether the map has no entry."""
        return len(self._map) == 0

    def contains(self, key: String) -> Bool:
        """Whether the map holds `key`."""
        return self._map.contains(key)

    def get(self, key: String) -> Optional[String]:
        """The value of `key`, or None when the map does not hold it."""
        return self._map.get(key)

    def insert(mut self, var key: String, var value: String) -> Optional[String]:
        """Set the value of `key`; the value it replaced, or None when `key`
        is new."""
        var old = self._map.get(key)
        if not old and len(self._map) == self._map.capacity():
            self._grow()
        _insert(self._map, key^, value^)
        return old^

    def remove(mut self, key: String) -> Optional[String]:
        """Remove `key`; its value, or None when the map did not hold it."""
        var old = self._map.get(key)
        if old:
            try:
                _ = self._map.remove(key)
            except e:
                abort(String("TextMap: ") + String(e))  # cov: unreachable this module opens no range that outlives a call, and a removal raises only while one is open
        return old^

    def keys(self) -> List[String]:
        """Every key, in ascending order."""
        var out = List[String](capacity=len(self._map))
        var cursor = SortedRange(0, len(self._map))
        while self._map.next(cursor):
            out.append(_key(self._map, cursor))
        _ = cursor^
        return out^

    def values(self) -> List[String]:
        """Every value, in the ascending order of their keys."""
        var out = List[String](capacity=len(self._map))
        var cursor = SortedRange(0, len(self._map))
        while self._map.next(cursor):
            out.append(_value(self._map, cursor))
        _ = cursor^
        return out^

    def __eq__(self, other: Self) -> Bool:
        """Whether both maps hold the same keys with the same values."""
        if len(self._map) != len(other._map):
            return False
        var keys = self.keys()
        for i in range(len(keys)):
            var theirs = other._map.get(keys[i])
            if not theirs or theirs.value() != self._map.get(keys[i]).value():
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def _grow(mut self):
        """Move the entries into a map of twice the capacity (at least 4)."""
        var keys = self.keys()
        var values = self.values()
        var grown = _new_map(max(4, 2 * self._map.capacity()))
        for i in range(len(keys)):
            _insert(grown, keys[i], values[i])
        self._map = grown^


def _new_map(capacity: Int) -> SortedMap[String, String]:
    """An empty `SortedMap` of `capacity` (never negative here)."""
    try:
        return SortedMap[String, String](capacity)
    except e:
        abort(String("TextMap: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more, and SortedMap refuses only a negative one


def _insert(mut map: SortedMap[String, String], var key: String, var value: String):
    """`map.insert`, on a map with room for `key` and no range open."""
    try:
        _ = map.insert(key^, value^)
    except e:
        abort(String("TextMap: ") + String(e))  # cov: unreachable every caller makes room first and no range outlives a call


def _key(map: SortedMap[String, String], cursor: SortedRange) -> String:
    """The key at `cursor`, which `next` has just moved to an entry."""
    try:
        return map.key(cursor)
    except e:
        abort(String("TextMap: ") + String(e))  # cov: unreachable read only after `next` returned True


def _value(map: SortedMap[String, String], cursor: SortedRange) -> String:
    """The value at `cursor`, which `next` has just moved to an entry."""
    try:
        return map.value(cursor)
    except e:
        abort(String("TextMap: ") + String(e))  # cov: unreachable read only after `next` returned True
