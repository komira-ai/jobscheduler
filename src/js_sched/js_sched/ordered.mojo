# =============================================================================
# ordered.mojo: the ordered map and set the backfill and whole-host modules
# keep their state in, where the Rust code has a `BTreeMap` or a `BTreeSet`.
#
# Not a port of a Rust file: Rust has these collections in its standard
# library. `OrderedMap` keeps its keys sorted and unique, and finds one by
# bisection, as `SlotLoad` of `scorer` does. The `set_*` functions keep a
# `List` sorted and free of duplicates, so it reads in the order a `BTreeSet`
# iterates. Keys are compared with `<` only: two keys are the same key when
# neither is less than the other, as a `BTreeMap` decides by `Ord`.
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


def set_of[
    K: Comparable & Copyable & Movable & Deinitable
](items: List[K]) -> List[K]:
    """`items` sorted, each key once: the set they make."""
    var out = List[K]()
    for item in items:
        _ = set_insert(out, item.copy())
    return out^


def set_union[
    K: Comparable & Copyable & Movable & Deinitable
](a: List[K], b: List[K]) -> List[K]:
    """The keys of sorted `a` and sorted `b`, sorted, each once."""
    var out = a.copy()
    for item in b:
        _ = set_insert(out, item.copy())
    return out^
