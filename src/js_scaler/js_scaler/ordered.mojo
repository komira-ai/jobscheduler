# =============================================================================
# ordered.mojo: the ordered map and set the scaler keeps its state in, where
# the Rust crate has a `BTreeMap` or a `BTreeSet`.
#
# Not a port of a Rust file: Rust has these collections in its standard
# library. `OrderedMap` keeps its keys sorted and unique, and finds one by
# bisection. The `set_*` functions keep a `List` sorted and free of
# duplicates, so it reads in the order a `BTreeSet` iterates. Keys are
# compared with `<` only: two keys are the same key when neither is less than
# the other, as a `BTreeMap` decides by `Ord`. A `String` key orders bytewise,
# as a Rust `str` does.
#
# Differences from Rust: this is the same shape as `js_sched.ordered`, kept as
# a copy so that `js_scaler` does not depend on `js_sched` for it; `map_eq` is
# the equality a derived `PartialEq` gives a `BTreeMap`.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================


struct OrderedMap[
    K: Comparable & Copyable & Movable & Deinitable,
    V: Copyable & Movable & Deinitable,
](Copyable, Movable, Sized):
    """A map whose keys stay sorted and unique, as a Rust `BTreeMap`'s do:
    `key_at(i)` for `i` in `range(len(map))` reads them in order."""

    # The keys, sorted, no two the same.
    var _keys: List[Self.K]
    # The value of each key, at the same index.
    var _values: List[Self.V]

    def __init__(out self):
        """The empty map."""
        self._keys = List[Self.K]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        """How many keys the map holds."""
        return len(self._keys)

    def _find(self, key: Self.K) -> Int:
        """The index of `key`, or -1 when the map does not hold it."""
        var at = _lower(self._keys, key)
        if at < len(self._keys) and not (key < self._keys[at]):
            return at
        return -1

    def contains(self, key: Self.K) -> Bool:
        """Whether the map holds `key`."""
        return self._find(key) >= 0

    def get(self, key: Self.K) -> Optional[Self.V]:
        """The value of `key`, or None when the map does not hold it."""
        var at = self._find(key)
        if at < 0:
            return Optional[Self.V]()
        return Optional[Self.V](self._values[at].copy())

    def insert(mut self, var key: Self.K, var value: Self.V):
        """Sets the value of `key` to `value`, replacing any it had."""
        var at = _lower(self._keys, key)
        if at < len(self._keys) and not (key < self._keys[at]):
            self._values[at] = value^
            return
        self._keys.insert(at, key^)
        self._values.insert(at, value^)

    def remove(mut self, key: Self.K) -> Optional[Self.V]:
        """Takes `key` out of the map and answers the value it had, or None
        when the map did not hold it."""
        var at = self._find(key)
        if at < 0:
            return Optional[Self.V]()
        _ = self._keys.pop(at)
        return Optional[Self.V](self._values.pop(at))

    def key_at(self, i: Int) -> Self.K:
        """The `i`-th key in order."""
        return self._keys[i].copy()

    def value_at(self, i: Int) -> Self.V:
        """The value of the `i`-th key in order."""
        return self._values[i].copy()

    def keys(self) -> List[Self.K]:
        """Every key, in order."""
        return self._keys.copy()


def _lower[
    K: Comparable & Copyable & Movable & Deinitable
](items: List[K], key: K) -> Int:
    """The first index of sorted `items` whose item is not less than `key`."""
    var lo = 0
    var hi = len(items)
    while lo < hi:
        var mid = (lo + hi) // 2
        if items[mid] < key:
            lo = mid + 1
        else:
            hi = mid
    return lo


def map_eq[
    K: Comparable & Copyable & Movable & Deinitable,
    V: Equatable & Copyable & Movable & Deinitable,
](a: OrderedMap[K, V], b: OrderedMap[K, V]) -> Bool:
    """Whether two maps hold the same keys, each with an equal value."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        var key = a.key_at(i)
        var other = b.get(key)
        if not other:
            return False
        if a.value_at(i) != other.value():
            return False
    return True


def set_contains[
    K: Comparable & Copyable & Movable & Deinitable
](items: List[K], key: K) -> Bool:
    """Whether sorted `items` hold `key`."""
    var at = _lower(items, key)
    return at < len(items) and not (key < items[at])


def set_insert[
    K: Comparable & Copyable & Movable & Deinitable
](mut items: List[K], var key: K) -> Bool:
    """Puts `key` into sorted `items` in its place, unless they hold it
    already; answers whether it was put in."""
    var at = _lower(items, key)
    if at < len(items) and not (key < items[at]):
        return False
    items.insert(at, key^)
    return True


def set_remove[
    K: Comparable & Copyable & Movable & Deinitable
](mut items: List[K], key: K) -> Bool:
    """Takes `key` out of sorted `items`; answers whether they held it."""
    var at = _lower(items, key)
    if at < len(items) and not (key < items[at]):
        _ = items.pop(at)
        return True
    return False
