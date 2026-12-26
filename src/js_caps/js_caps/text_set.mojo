# =============================================================================
# text_set.mojo: `TextSet`, an ordered set of text.
#
# What the Rust crate holds in a `BTreeSet<String>`: a node's CPU features, the
# drivers its daemon runs, the builds of its Xcodes, the features a request
# names. The members are read in ascending order (bytewise, as Rust orders
# `String`), whatever the order they were inserted in, so two sets with the
# same members read alike (rule R4: no hash order in this package).
#
# The members live in komira's `SortedSet` (containers.sorted_set), which
# holds at most the capacity it was made with and cannot be copied. A
# `TextSet` is a plain value, copied as the Rust set is cloned, and holds as
# many members as it is given: an insert of a new member into a full set moves
# the members into a set of twice the capacity. This follows
# `js_types.text_map.TextMap` and `js_types.resources.Dims`.
#
# The calls into `SortedSet` raise only for a negative capacity, a full set, a
# change while a range is open or a range read past its end; this module makes
# none of them, so each call's failure branch is unreachable and ends the
# process (`abort`), never a silent different answer.
# =============================================================================

from std.os import abort

from containers.sorted_set import SortedSet
from containers.sorted_map import SortedRange


struct TextSet(Copyable, Equatable, Movable, Sized):
    """An ordered set of `String`, read in ascending order. A copy is a new
    set with the same members."""

    var _set: SortedSet[String]

    def __init__(out self):
        """An empty set."""
        self._set = _new_set(0)

    def __init__(out self, *, copy: Self):
        self._set = _new_set(copy._set.capacity())
        var members = copy.to_list()
        for i in range(len(members)):
            _ = _insert(self._set, members[i])

    def __len__(self) -> Int:
        """The number of members."""
        return len(self._set)

    def is_empty(self) -> Bool:
        """Whether the set has no member."""
        return len(self._set) == 0

    def contains(self, member: String) -> Bool:
        """Whether the set holds `member`."""
        return self._set.contains(member)

    def insert(mut self, member: String) -> Bool:
        """Add `member`; True when it was not in the set."""
        if self._set.contains(member):
            return False
        if len(self._set) == self._set.capacity():
            self._grow()
        return _insert(self._set, member)

    def to_list(self) -> List[String]:
        """Every member, in ascending order."""
        var out = List[String](capacity=len(self._set))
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

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def _grow(mut self):
        """Move the members into a set of twice the capacity (at least 4)."""
        var members = self.to_list()
        var grown = _new_set(max(4, 2 * self._set.capacity()))
        for i in range(len(members)):
            _ = _insert(grown, members[i])
        self._set = grown^


def _new_set(capacity: Int) -> SortedSet[String]:
    """An empty `SortedSet` of `capacity` (never negative here)."""
    try:
        return SortedSet[String](capacity)
    except e:
        abort(String("TextSet: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more, and SortedSet refuses only a negative one


def _insert(mut members: SortedSet[String], member: String) -> Bool:
    """`insert` on `members`, a set with room for `member` and no range open."""
    try:
        return members.insert(member.copy())
    except e:
        abort(String("TextSet: ") + String(e))  # cov: unreachable every caller makes room first and no range outlives a call


def _key(members: SortedSet[String], cursor: SortedRange) -> String:
    """The member at `cursor`, which `next` has just moved to one."""
    try:
        return members.key(cursor)
    except e:
        abort(String("TextSet: ") + String(e))  # cov: unreachable read only after `next` returned True
