# =============================================================================
# book.mojo: `HostBook`, the table of hosts a server lists.
#
# The port of the part of `crates/js-provider/src/book.rs` that the registry
# (`crates/js-registry`) reads: which hosts are listed and what they offer, a
# host's shape and its memory rules. The registry calls `new`,
# `insert_host_with`, `remove_free`, `contains` and `shape_of`; `insert_host`
# (the same listing with all of the memory booked) and `hosts` (the listing as
# `HostCapacity` rows, which the table's own Rust tests read) are kept with
# them.
#
# Not ported, because no server code calls them (the scheduler books work on a
# host through its job tables, not through this table; design section 1.2):
# the booking calls `start_where`, `start_by`, `start_over`, `seat`, `seat_as`
# and `stop`, with `SeatError` and `ChooseOver` that only they use; the reads
# `read`, `held`, `booked`, `leases` and `candidates`; `set_cpu_slack`; and
# the class gates `class_gate` and `listed_gate`. With them go the leases of a
# host and the set of stopped leases. So, as nothing in this port books a
# host, a listed host is always free: `remove_free` unlists any listed host,
# and `hosts` reports `leased_to` empty and `leases` empty for each.
#
# The hosts are in komira's `SortedMap`, as the Rust `BTreeMap` keeps them, in
# id order. A `SortedMap` holds at most the capacity it was made with: an
# insert of a new host into a full table moves the hosts into a map of twice
# the capacity (as `js_types.TextMap` does). Its calls raise only for a
# negative capacity, a full map, a change while a range is open or a range
# read past its end; this module makes none of them, so each failure branch is
# unreachable and ends the process (`abort`).
# =============================================================================

from std.os import abort

from containers.sorted_map import SortedMap, SortedRange
from js_types import HostCapacity, HostId, LeaseId, MemoryHeadroom, Shape


struct _Host(Copyable, Movable):
    """A listed host: what it offers, and the memory rules it was listed
    with."""

    var shape: Shape
    var memory: MemoryHeadroom

    def __init__(out self, var shape: Shape, memory: MemoryHeadroom):
        self.shape = shape^
        self.memory = memory


struct HostBook(Movable):
    """The table of hosts a server lists: each host's shape and memory. The
    registry of self-registered hosts lists its hosts in one, so the rules of a
    host's shape and its memory are in one place."""

    var _hosts: SortedMap[HostId, _Host]

    def __init__(out self):
        """An empty table."""
        self._hosts = _new_map(0)

    def insert_host(mut self, var id: HostId, var shape: Shape):
        """Lists `id` with `shape`, free, all of whose memory is booked. A host
        already listed keeps its shape and its memory."""
        var memory = MemoryHeadroom.full(shape.resources().memory_bytes())
        self.insert_host_with(id^, shape^, memory)

    def insert_host_with(mut self, var id: HostId, var shape: Shape, memory: MemoryHeadroom):
        """Lists `id` with `shape`, free, as `insert_host` does, and remembers
        `memory`: the memory the operator configured and the percent of it that
        `shape` books. The caller has already cut the memory of `shape`; the
        table books `shape` and never applies the percent itself, so the cut
        is made once. A host already listed keeps its shape and its memory."""
        if self._hosts.contains(id):
            return
        if len(self._hosts) == self._hosts.capacity():
            self._grow()
        _insert(self._hosts, id^, _Host(shape^, memory))

    def remove_free(mut self, id: HostId) -> Bool:
        """Unlists `id` when it is listed and free; answers whether it did. In
        this port nothing books a host, so a listed host is always free."""
        if not self._hosts.contains(id):
            return False
        try:
            _ = self._hosts.remove(id)
        except e:
            abort(String("HostBook: ") + String(e))  # cov: unreachable this module opens no range that outlives a call, and a removal raises only while one is open
        return True

    def contains(self, id: HostId) -> Bool:
        """Whether `id` is listed."""
        return self._hosts.contains(id)

    def shape_of(self, host: HostId) -> Optional[Shape]:
        """The shape `host` is listed with, or empty when it is not listed."""
        var listed = self._hosts.get(host)
        if not listed:
            return Optional[Shape]()
        return Optional[Shape](listed.value().shape.copy())

    def hosts(self) -> List[HostCapacity]:
        """Every listed host, in id order, with its shape and memory. No lease
        is booked in this port, so `leased_to` is empty and `leases` is empty
        for each."""
        var out = List[HostCapacity](capacity=len(self._hosts))
        var cursor = SortedRange(0, len(self._hosts))
        while self._hosts.next(cursor):
            var id = _key(self._hosts, cursor)
            var host = _value(self._hosts, cursor)
            out.append(
                HostCapacity(
                    host=id^,
                    shape=host.shape.copy(),
                    memory=host.memory,
                    leased_to=None,
                    leases=List[LeaseId](),
                )
            )
        _ = cursor^
        return out^

    def _grow(mut self):
        """Move the hosts into a map of twice the capacity (at least 4)."""
        var grown = _new_map(max(4, 2 * self._hosts.capacity()))
        var cursor = SortedRange(0, len(self._hosts))
        while self._hosts.next(cursor):
            _insert(grown, _key(self._hosts, cursor), _value(self._hosts, cursor))
        _ = cursor^
        self._hosts = grown^


def _new_map(capacity: Int) -> SortedMap[HostId, _Host]:
    """An empty `SortedMap` of `capacity` (never negative here)."""
    try:
        return SortedMap[HostId, _Host](capacity)
    except e:
        abort(String("HostBook: ") + String(e))  # cov: unreachable every capacity this module asks for is 0 or more, and SortedMap refuses only a negative one


def _insert(mut map: SortedMap[HostId, _Host], var id: HostId, var host: _Host):
    """`map.insert`, on a map with room for `id` and no range open."""
    try:
        _ = map.insert(id^, host^)
    except e:
        abort(String("HostBook: ") + String(e))  # cov: unreachable every caller makes room first and no range outlives a call


def _key(map: SortedMap[HostId, _Host], cursor: SortedRange) -> HostId:
    """The id at `cursor`, which `next` has just moved to an entry."""
    try:
        return map.key(cursor)
    except e:
        abort(String("HostBook: ") + String(e))  # cov: unreachable read only after `next` returned True


def _value(map: SortedMap[HostId, _Host], cursor: SortedRange) -> _Host:
    """The host at `cursor`, which `next` has just moved to an entry."""
    try:
        return map.value(cursor)
    except e:
        abort(String("HostBook: ") + String(e))  # cov: unreachable read only after `next` returned True
