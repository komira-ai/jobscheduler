# =============================================================================
# _ordered.mojo: `OrderedMap` and `OrderedSet`, the sorted collections the
# package uses where the Rust code uses `BTreeMap` and `BTreeSet`. Internal to
# the package (its name starts with an underscore); the root re-exports
# nothing of it.
#
# The port of Rust's `BTreeMap` and `BTreeSet` (std, not files of this
# repository), as sorted lists searched by bisection; a copy of
# src/js_jobs/js_jobs/_ordered.mojo, as that one is private to its package.
# Iteration is in ascending key order, as in Rust; a `String` key orders
# bytewise, as a Rust `str` does.
#
# Differences from the Rust code:
#
#   - Insertion and removal move the entries after the key, so they cost the
#     size of the collection; the collections here hold at most the rows of
#     one scan.
#   - Mojo has no conditional conformance, so a map is compared with the free
#     function `map_eq` (which needs `V` to be `Equatable`), and a set, whose
#     key is `Comparable`, has `__eq__`.
#   - `first` and `last` answer the smallest and the largest key; read its
#     value with `get`.
# =============================================================================


def _lower[K: Copyable & Movable & Comparable & Deinitable](keys: List[K], key: K) -> Int:
    """The index of the first key that is not below `key`: where `key` is, or
    would be inserted."""
    var lo = 0
    var hi = len(keys)
    while lo < hi:
        var mid = (lo + hi) // 2
        if keys[mid] < key:
            lo = mid + 1
        else:
            hi = mid
    return lo


def _found[K: Copyable & Movable & Comparable & Deinitable](keys: List[K], key: K, at: Int) -> Bool:
    """Whether the key at `at` (from `_lower`) is `key`."""
    return at < len(keys) and not (key < keys[at])


struct OrderedMap[K: Copyable & Movable & Comparable & Deinitable, V: Copyable & Movable & Deinitable](Copyable, Movable, Sized):
    """A map from keys to values read in ascending key order. A copy is a new
    map with the same entries."""

    var _keys: List[Self.K]
    var _values: List[Self.V]

    def __init__(out self):
        """An empty map."""
        self._keys = List[Self.K]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        """The number of entries."""
        return len(self._keys)

    def is_empty(self) -> Bool:
        """Whether the map has no entry."""
        return len(self._keys) == 0

    def contains(self, key: Self.K) -> Bool:
        """Whether the map holds `key`."""
        return _found(self._keys, key, _lower(self._keys, key))

    def get(self, key: Self.K) -> Optional[Self.V]:
        """The value of `key`, or None when the map does not hold it."""
        var at = _lower(self._keys, key)
        if _found(self._keys, key, at):
            return Optional[Self.V](self._values[at].copy())
        return None

    def insert(mut self, var key: Self.K, var value: Self.V) -> Optional[Self.V]:
        """Sets the value of `key`; the value it replaced, or None when `key`
        is new."""
        var at = _lower(self._keys, key)
        if _found(self._keys, key, at):
            var old = self._values[at].copy()
            self._values[at] = value^
            return Optional[Self.V](old^)
        self._keys.insert(at, key^)
        self._values.insert(at, value^)
        return None

    def remove(mut self, key: Self.K) -> Optional[Self.V]:
        """Removes `key`; its value, or None when the map did not hold it."""
        var at = _lower(self._keys, key)
        if not _found(self._keys, key, at):
            return None
        _ = self._keys.pop(at)
        return Optional[Self.V](self._values.pop(at))

    def keys(self) -> List[Self.K]:
        """Every key, in ascending order."""
        return self._keys.copy()

    def values(self) -> List[Self.V]:
        """Every value, in the ascending order of their keys."""
        return self._values.copy()

    def key_at(self, index: Int) -> Self.K:
        """The key at `index` in ascending order; `index` is below `len`."""
        return self._keys[index].copy()

    def value_at(self, index: Int) -> Self.V:
        """The value of the key at `index` in ascending order; `index` is
        below `len`."""
        return self._values[index].copy()

    def lower_bound(self, key: Self.K) -> Int:
        """The index, in ascending order, of the first key that is not below
        `key`; `len` when every key is below it."""
        return _lower(self._keys, key)

    def remove_at(mut self, index: Int):
        """Removes the entry at `index` in ascending order; `index` is below
        `len`."""
        _ = self._keys.pop(index)
        _ = self._values.pop(index)

    def split_off(mut self, key: Self.K) -> Self:
        """Moves the entries whose key is not below `key` into the map it
        answers (Rust's `BTreeMap::split_off`); the entries below it stay."""
        var at = _lower(self._keys, key)
        var out = Self()
        for i in range(at, len(self._keys)):
            out._keys.append(self._keys[i].copy())
            out._values.append(self._values[i].copy())
        while len(self._keys) > at:
            _ = self._keys.pop()
            _ = self._values.pop()
        return out^

    def first(self) -> Optional[Self.K]:
        """The smallest key, or None when the map is empty."""
        if len(self._keys) == 0:
            return None
        return Optional[Self.K](self._keys[0].copy())

    def last(self) -> Optional[Self.K]:
        """The largest key, or None when the map is empty."""
        if len(self._keys) == 0:
            return None
        return Optional[Self.K](self._keys[len(self._keys) - 1].copy())


def map_eq[
    K: Copyable & Movable & Comparable & Deinitable, V: Copyable & Movable & Deinitable & Equatable
](a: OrderedMap[K, V], b: OrderedMap[K, V]) -> Bool:
    """Whether both maps hold the same keys with equal values."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a._keys[i] != b._keys[i] or a._values[i] != b._values[i]:
            return False
    return True


struct OrderedSet[K: Copyable & Movable & Comparable & Deinitable](Copyable, Equatable, Movable, Sized):
    """A set of keys read in ascending order. A copy is a new set with the
    same keys."""

    var _keys: List[Self.K]

    def __init__(out self):
        """An empty set."""
        self._keys = List[Self.K]()

    def __len__(self) -> Int:
        """The number of keys."""
        return len(self._keys)

    def is_empty(self) -> Bool:
        """Whether the set has no key."""
        return len(self._keys) == 0

    def contains(self, key: Self.K) -> Bool:
        """Whether the set holds `key`."""
        return _found(self._keys, key, _lower(self._keys, key))

    def insert(mut self, var key: Self.K) -> Bool:
        """Adds `key`; True when it was not there."""
        var at = _lower(self._keys, key)
        if _found(self._keys, key, at):
            return False
        self._keys.insert(at, key^)
        return True

    def remove(mut self, key: Self.K) -> Bool:
        """Removes `key`; True when it was there."""
        var at = _lower(self._keys, key)
        if not _found(self._keys, key, at):
            return False
        _ = self._keys.pop(at)
        return True

    def keys(self) -> List[Self.K]:
        """Every key, in ascending order."""
        return self._keys.copy()

    def key_at(self, index: Int) -> Self.K:
        """The key at `index` in ascending order; `index` is below `len`."""
        return self._keys[index].copy()

    def first(self) -> Optional[Self.K]:
        """The smallest key, or None when the set is empty."""
        if len(self._keys) == 0:
            return None
        return Optional[Self.K](self._keys[0].copy())

    def last(self) -> Optional[Self.K]:
        """The largest key, or None when the set is empty."""
        if len(self._keys) == 0:
            return None
        return Optional[Self.K](self._keys[len(self._keys) - 1].copy())

    def __eq__(self, other: Self) -> Bool:
        """Whether both sets hold the same keys."""
        if len(self._keys) != len(other._keys):
            return False
        for i in range(len(self._keys)):
            if self._keys[i] != other._keys[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
