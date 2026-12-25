# =============================================================================
# members.mojo: `MemberSet`, an ordered set of values.
#
# What the Rust crate holds in a `BTreeSet<T>`: the operating systems, the
# architectures and the accelerator names of a platform's capabilities. The
# members are kept in ascending order, whatever the order they were inserted
# in, and every reader sees them in that order (rule R4: no hash order in this
# package). This module is new to the port: Rust has the set in its standard
# library, and Mojo has komira's `SortedSet`, which holds at most the capacity
# it was made with and cannot be copied. A `MemberSet` is a plain value,
# copied as the Rust set is cloned, and holds as many members as it is given:
# an insert of a new member into a full set moves the members into a set of
# twice the capacity (as `js_types.Dims` and `js_types.TextMap` do).
#
# The calls into `SortedSet` raise only for a negative capacity, a full set, a
# change while a range is open or a range read past its end; this module
# makes none of them, so each failure branch is unreachable and ends the
# process (`abort`), never a silent different answer.
# =============================================================================

from std.os import abort

from containers.sorted_map import SortedRange
from containers.sorted_set import SortedSet


struct MemberSet[K: Comparable & Copyable & Movable & Deinitable](
    Copyable, Equatable, Movable, Sized
):
    """An ordered set of `K`, read in ascending order. A copy is a new set
    with the same members.

    Parameters:
        K: The member type, ordered by its `<`, which must be a strict total
            order.
    """

    var _set: SortedSet[Self.K]

    def __init__(out self):
        """An empty set."""
        self._set = _new_set[Self.K](0)

    def __init__(out self, *, copy: Self):
        self._set = _new_set[Self.K](copy._set.capacity())
        var members = copy.to_list()
        for i in range(len(members)):
            _ = _insert(self._set, members[i].copy())

    def __len__(self) -> Int:
        """The number of members."""
        return len(self._set)

    def is_empty(self) -> Bool:
        """Whether the set has no member."""
        return len(self._set) == 0

    def contains(self, member: Self.K) -> Bool:
        """Whether the set holds `member`."""
        return self._set.contains(member)

    def insert(mut self, var member: Self.K) -> Bool:
        """Add `member`; True when it was not in the set."""
        if self._set.contains(member):
            return False
        if len(self._set) == self._set.capacity():
            self._grow()
        return _insert(self._set, member^)

    def extend(mut self, other: Self):
        """Add every member of `other`."""
        var members = other.to_list()
        for i in range(len(members)):
            _ = self.insert(members[i].copy())

    def to_list(self) -> List[Self.K]:
        """Every member, in ascending order."""
        var out = List[Self.K](capacity=len(self._set))
        var cursor = SortedRange(0, len(self._set))
        while self._set.next(cursor):
            out.append(_key(self._set, cursor))
        _ = cursor^
        return out^

    def __eq__(self, other: Self) -> Bool:
        """Whether both sets hold the same members."""
        if len(self._set) != len(other._set):
            return False
        var members = self.to_list()
        for i in range(len(members)):
            if not other._set.contains(members[i]):
                return False
        return True

    def _grow(mut self):
        """Move the members into a set of twice the capacity (at least 4)."""
        var members = self.to_list()
        var grown = _new_set[Self.K](max(4, 2 * self._set.capacity()))
        for i in range(len(members)):
            _ = _insert(grown, members[i].copy())
        self._set = grown^


def _new_set[K: Comparable & Copyable & Movable & Deinitable](capacity: Int) -> SortedSet[K]:
    """An empty `SortedSet` of `capacity` (never negative here)."""
    try:
        return SortedSet[K](capacity)
    except e:
        abort(String("MemberSet: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more, and SortedSet refuses only a negative one


def _insert[K: Comparable & Copyable & Movable & Deinitable](mut members: SortedSet[K], var member: K) -> Bool:
    """`insert` on `members`, a set with room for `member` and no range open."""
    try:
        return members.insert(member^)
    except e:
        abort(String("MemberSet: ") + String(e))  # cov: unreachable every caller makes room first and no range outlives a call


def _key[K: Comparable & Copyable & Movable & Deinitable](members: SortedSet[K], cursor: SortedRange) -> K:
    """The member at `cursor`, which `next` has just moved to one."""
    try:
        return members.key(cursor)
    except e:
        abort(String("MemberSet: ") + String(e))  # cov: unreachable read only after `next` returned True
