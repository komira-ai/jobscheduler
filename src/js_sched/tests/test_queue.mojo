# =============================================================================
# test_queue.mojo: the order of a queue of jobs, with backfill: which entries
# are offered which hosts, and which hosts an entry that waits holds.
#
# The ported tests of crates/js-sched/src/queue.rs, in its order, over the
# same fake (`Hosts`: room left, size once empty and when each host frees):
# `the_front_entry_that_fits_a_freed_host_gets_it`,
# `a_waiting_entry_holds_only_the_hosts_it_could_use`,
# `small_entries_behind_a_large_one_that_fits_nowhere_take_the_room_it_does_
# not_hold`, `a_held_host_takes_only_what_ends_by_its_start`,
# `a_held_host_the_caller_judges_is_offered_whatever_ends_when`,
# `only_the_first_entry_waiting_for_a_host_holds_it`,
# `entries_the_size_of_one_that_waited_wait_without_a_round`,
# `a_walk_in_two_parts_decides_as_a_walk_of_the_whole_queue`. Then tests of
# what those leave unrun: the hosts a walk is given as a list with duplicates
# and out of order, and a host the caller holds that was not open.
#
# A placement reads as the host's name, or `-` for an entry that stays
# queued; the hosts offered in one round as their names in order.
#
# Catches: a walk that lets a later entry take a host the front one waits
# for; one that stops at the first entry that waits; one that opens to later
# entries a host an entry with no start waits for; one that closes every host
# the front entry could use to every entry behind it; one that lets a later
# entry use a held host past its start, or offers a held host to an entry of
# unknown end; an off-by-one at the start; a walk that asks about a held host
# without naming it; one where every waiting entry holds a host, or where a
# later entry never holds a host of its own; one that offers every entry of a
# waiting size the hosts again, or stops offering after the first entry that
# waits; a second part of a walk that forgets the hosts the first held, the
# entries that waited in it, or the hosts it left open; a walk that offers a
# host twice or out of order.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import QueueBackfill, Walked, walk_in_order, walk_on
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_sched.queue import HostStart
from js_types.sched import WorkerId


@fieldwise_init
struct _Ask(Copyable, Movable, Equatable):
    """An entry: what it asks for, and when its use ends (None: not known)."""

    var size: UInt32
    var ends: Optional[UInt32]

    def __eq__(self, other: Self) -> Bool:
        return self.size == other.size and self.ends == other.ends

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _ask(size: UInt32) -> _Ask:
    """An entry asking for `size` whose end is not known."""
    return _Ask(size=size, ends=Optional[UInt32]())


def _ending(size: UInt32, ends: UInt32) -> _Ask:
    """An entry asking for `size` whose use ends at `ends`."""
    return _Ask(size=size, ends=Optional[UInt32](ends))


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


@fieldwise_init
struct _Free(Copyable, Movable):
    """When a host frees; None: not known."""

    var at: Optional[UInt32]


@fieldwise_init
struct _Offer(Copyable, Movable):
    """One placement round: the entry and the hosts it was offered."""

    var ask: _Ask
    var offered: List[WorkerId]


struct Hosts(QueueBackfill, Copyable, Movable):
    """Hosts with room left, entries asking for some, hosts big enough for
    each entry once empty, and when each host frees: places an entry on the
    first offered host with room for it; an entry that waits expects to start,
    on a host it fits once empty, when the host frees."""

    comptime Entry = _Ask
    comptime Host = WorkerId
    comptime Start = UInt32

    var room: OrderedMap[WorkerId, UInt32]
    var size: OrderedMap[WorkerId, UInt32]
    var frees: OrderedMap[WorkerId, _Free]
    # The hosts whose room already counts what the entry held there will use
    # from its start: held, each is offered any entry, which it takes when it
    # has room for it.
    var judged: List[WorkerId]
    # Each placement round, as the entry and the hosts it was offered.
    var offers: List[_Offer]

    def __init__(out self):
        self.room = OrderedMap[WorkerId, UInt32]()
        self.size = OrderedMap[WorkerId, UInt32]()
        self.frees = OrderedMap[WorkerId, _Free]()
        self.judged = List[WorkerId]()
        self.offers = List[_Offer]()

    def add(mut self, name: String, room: UInt32, size: UInt32):
        """A host with `room` left and `size` once empty, freeing at a time
        not known."""
        self.room.insert(_w(name), room)
        self.size.insert(_w(name), size)
        self.frees.insert(_w(name), _Free(at=Optional[UInt32]()))

    def add_freeing(mut self, name: String, room: UInt32, size: UInt32, frees: UInt32):
        """The same, the host freeing at `frees`."""
        self.add(name, room, size)
        self.frees.insert(_w(name), _Free(at=Optional[UInt32](frees)))

    def names(self) -> List[WorkerId]:
        return self.room.keys()

    def walk(mut self, asks: List[_Ask]) -> String:
        """Walks `asks` and says where each went."""
        var names = self.names()
        return _placed(walk_in_order[Hosts](asks, names, self))

    def offered(self) -> String:
        """The hosts offered in each round, rounds split by `|`."""
        var out = String()
        for i in range(len(self.offers)):
            if i > 0:
                out += "|"
            out += _names(self.offers[i].offered)
        return out^

    def can_use(self, entry: Self.Entry, host: Self.Host) -> Bool:
        return self.size.get(host).value() >= entry.size

    def same_size(self, entry: Self.Entry, other: Self.Entry) -> Bool:
        return entry == other

    def takes_held(self, entry: Self.Entry, host: Self.Host, start: Self.Start) -> Bool:
        if set_contains(self.judged, host):
            return True
        return Bool(entry.ends) and entry.ends.value() <= start

    def place(mut self, entry: Self.Entry, offered: List[Self.Host]) -> Optional[Self.Host]:
        self.offers.append(_Offer(ask=entry.copy(), offered=offered.copy()))
        for host in offered:
            var room = self.room.get(host).value()
            if room >= entry.size:
                self.room.insert(host.copy(), room - entry.size)
                return Optional[WorkerId](host.copy())
        return Optional[WorkerId]()

    def reserve(
        mut self, entry: Self.Entry, open: List[Self.Host], behind: Bool
    ) -> List[HostStart[Self.Host, Self.Start]]:
        var usable = List[WorkerId]()
        for host in open:
            if self.can_use(entry, host):
                usable.append(host.copy())
        var known = -1
        var known_at = UInt32(0)
        for i in range(len(usable)):
            var at = self.frees.get(usable[i]).value().at
            if at and (known < 0 or at.value() < known_at):
                known = i
                known_at = at.value()
        var out = List[HostStart[WorkerId, UInt32]]()
        if known >= 0:
            if not behind:
                out.append(HostStart[WorkerId, UInt32](host=usable[known].copy(), start=known_at))
            return out^
        for host in usable:
            out.append(HostStart[WorkerId, UInt32](host=host.copy(), start=0))
        return out^


def _names(items: List[WorkerId]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += items[i].as_str()
    return out^


def _placed(placed: List[Optional[WorkerId]]) -> String:
    var out = String()
    for i in range(len(placed)):
        if i > 0:
            out += ","
        if placed[i]:
            out += placed[i].value().as_str()
        else:
            out += "-"
    return out^


def _asks(*sizes: UInt32) -> List[_Ask]:
    var out = List[_Ask]()
    for size in sizes:
        out.append(_ask(size))
    return out^


def test_the_front_entry_that_fits_a_freed_host_gets_it() raises:
    """(ported) When a host frees, the front entry that fits it gets it and an
    entry behind it that would also fit does not, when no start can be told
    on the host."""
    var hosts = Hosts()
    hosts.add("a", 4, 8)
    assert_equal(hosts.walk(_asks(6, 2)), "-,-")
    hosts.room.insert(_w("a"), 8)
    assert_equal(hosts.walk(_asks(6, 2)), "a,a")


def test_a_waiting_entry_holds_only_the_hosts_it_could_use() raises:
    """(ported) A waiting entry that can tell no start holds only the hosts it
    could use: an entry behind it still takes a host the waiting one fits
    nowhere on, and every host stays open when nothing waits; an entry that
    can tell no start holds the hosts it could use even behind another that
    holds (the small host, closed to the entry of 1 behind both)."""
    var hosts = Hosts()
    hosts.add("big", 2, 16)
    hosts.add("small", 4, 4)
    assert_equal(_names(hosts.names()), "big small")
    assert_equal(hosts.walk(_asks(12, 2, 2, 1)), "-,small,small,-")
    var behind = Hosts()
    behind.add("big", 2, 16)
    behind.add("small", 2, 4)
    assert_equal(behind.walk(_asks(12, 3, 1)), "-,-,-")
    var empty = Hosts()
    assert_equal(empty.walk(_asks(1)), "-")
    assert_equal(empty.walk(List[_Ask]()), "")


def test_small_entries_behind_a_large_one_that_fits_nowhere_take_the_room_it_does_not_hold() raises:
    """(ported) The measured shape: a large entry at the front fits no host
    now, and the hosts have room for the small ones behind it. It holds only
    the host that frees first, and the small entries are placed at once on
    the others; one whose use ends by the held start is placed on the held
    host too, and one that ends after it, or whose end is not known, is
    not."""
    var hosts = Hosts()
    hosts.add_freeing("a", 2, 16, 30)
    hosts.add_freeing("b", 2, 16, 10)
    hosts.add_freeing("c", 2, 16, 20)
    var asks = List[_Ask]()
    asks.append(_ask(12))
    asks.append(_ask(2))
    asks.append(_ask(2))
    asks.append(_ending(1, 10))
    asks.append(_ending(1, 11))
    asks.append(_ask(1))
    assert_equal(hosts.walk(asks), "-,a,c,b,-,-")
    assert_equal(hosts.offered(), "a b c|a c|a c|a b c|a c|a c")


def test_a_held_host_takes_only_what_ends_by_its_start() raises:
    """(ported) The held start bounds what a held host takes: an entry whose
    use ends exactly at the start is offered the host, and one a unit later is
    not; a host held with no start it can tell (start 0) takes nothing whose
    end is not 0."""
    var hosts = Hosts()
    hosts.add_freeing("a", 0, 8, 5)
    var asks = List[_Ask]()
    asks.append(_ask(4))
    asks.append(_ending(1, 6))
    asks.append(_ending(1, 5))
    asks.append(_ask(1))
    assert_equal(hosts.walk(asks), "-,-,-,-")
    assert_equal(hosts.offered(), "a||a|")
    var closed = Hosts()
    closed.add("a", 1, 8)
    var more = List[_Ask]()
    more.append(_ask(4))
    more.append(_ending(1, 1))
    more.append(_ending(1, 0))
    assert_equal(closed.walk(more), "-,-,a")


def test_a_held_host_the_caller_judges_is_offered_whatever_ends_when() raises:
    """(ported) The walk asks about each held host on its own: of two hosts
    held for two large entries (`a` for the entry of 6 at 5, `b` for the entry
    of 12 at 7), the one whose room already counts its held entry's use is
    offered the small entries behind them whatever their end, and takes the
    one it has room for, while the other is offered only the entry that ends
    by its start."""
    var hosts = Hosts()
    hosts.add_freeing("a", 2, 8, 5)
    hosts.add_freeing("b", 2, 16, 7)
    _ = set_insert(hosts.judged, _w("a"))
    var asks = List[_Ask]()
    asks.append(_ask(6))
    asks.append(_ask(12))
    asks.append(_ask(2))
    asks.append(_ending(2, 7))
    asks.append(_ask(1))
    assert_equal(hosts.walk(asks), "-,-,a,b,-")
    assert_equal(hosts.offered(), "a b|a b|a|a b|a")


def test_only_the_first_entry_waiting_for_a_host_holds_it() raises:
    """(ported) Only the first entry that waits for a set of hosts holds them:
    a second large entry that could use the held host holds nothing, so the
    small entry behind both still takes the other host; an entry that could
    use none of the held hosts holds its own (the large entry behind one that
    holds the small host holds the big one, so an entry ending after the big
    host's start is offered nothing)."""
    var hosts = Hosts()
    hosts.add_freeing("a", 1, 16, 10)
    hosts.add_freeing("b", 1, 16, 20)
    hosts.add_freeing("gpu", 1, 4, 5)
    var asks = List[_Ask]()
    asks.append(_ask(12))
    asks.append(_ending(11, 50))
    asks.append(_ask(1))
    assert_equal(hosts.walk(asks), "-,-,b")
    assert_equal(hosts.offered(), "a b gpu|b gpu|b gpu")
    var split = Hosts()
    split.add_freeing("big", 0, 16, 10)
    split.add_freeing("small", 0, 4, 5)
    var more = List[_Ask]()
    more.append(_ask(3))
    more.append(_ask(12))
    more.append(_ending(1, 5))
    more.append(_ending(1, 11))
    assert_equal(split.walk(more), "-,-,-,-")
    assert_equal(split.offered(), "big small|big|big small|")


def test_entries_the_size_of_one_that_waited_wait_without_a_round() raises:
    """(ported) An entry the same size as one that waited before it is offered
    no host, so entries of one size keep their order and a queue of many tries
    the hosts once; an entry of another size behind them is still offered the
    hosts it may use."""
    var hosts = Hosts()
    hosts.add_freeing("a", 4, 8, 10)
    hosts.add_freeing("b", 3, 8, 20)
    assert_equal(hosts.walk(_asks(6, 6, 6, 5, 3)), "-,-,-,-,b")
    var rounds = String()
    for i in range(len(hosts.offers)):
        if i > 0:
            rounds += " "
        rounds += String(hosts.offers[i].ask.size, ":", len(hosts.offers[i].offered))
    assert_equal(rounds, "6:2 6:0 6:0 5:1 3:1")


def _three() -> Hosts:
    var hosts = Hosts()
    hosts.add_freeing("a", 2, 16, 30)
    hosts.add_freeing("b", 2, 16, 10)
    hosts.add_freeing("c", 3, 4, 20)
    return hosts^


def _same_walk(a: Walked[Hosts], b: Walked[Hosts]) -> Bool:
    """Whether two walks stand at the same place: the same open hosts, the
    same held hosts at the same starts, the same entries that waited."""
    if _names(a.open) != _names(b.open) or len(a.held) != len(b.held):
        return False
    for i in range(len(a.held)):
        if a.held.key_at(i) != b.held.key_at(i):
            return False
        if a.held.value_at(i) != b.held.value_at(i):
            return False
    if len(a.waited) != len(b.waited):
        return False
    for i in range(len(a.waited)):
        if a.waited[i] != b.waited[i]:
            return False
    return True


def test_a_walk_in_two_parts_decides_as_a_walk_of_the_whole_queue() raises:
    """(ported) A walk of a queue in two parts, the second going on from where
    the first ended (`walk_on`), places every entry where a walk of the whole
    queue places it and ends where that walk ends, at every split."""
    var asks = List[_Ask]()
    asks.append(_ask(12))
    asks.append(_ending(2, 10))
    asks.append(_ask(2))
    asks.append(_ask(12))
    asks.append(_ending(1, 10))
    asks.append(_ending(3, 40))
    asks.append(_ask(1))
    asks.append(_ask(2))
    var names = _three().names()
    var whole = Walked[Hosts](names)
    var whole_hosts = _three()
    var expected = _placed(walk_on[Hosts](asks, whole, whole_hosts))
    var again = _three()
    assert_equal(_placed(walk_in_order[Hosts](asks, names, again)), expected)
    assert_true("-" in expected, expected)
    assert_true(expected != "-,-,-,-,-,-,-,-", expected)
    for split in range(len(asks) + 1):
        var parts = _three()
        var walked = Walked[Hosts](names)
        var first = List[_Ask]()
        var second = List[_Ask]()
        for i in range(len(asks)):
            if i < split:
                first.append(asks[i].copy())
            else:
                second.append(asks[i].copy())
        var placed = walk_on[Hosts](first, walked, parts)
        var rest = walk_on[Hosts](second, walked, parts)
        for host in rest:
            placed.append(host.copy())
        assert_equal(_placed(placed), expected, String("split at ", split))
        assert_true(_same_walk(walked, whole), String("split at ", split))


def test_the_hosts_of_a_walk_are_a_set_in_order() raises:
    """The hosts a walk is given as a list, out of order and with a host
    twice, are offered each once and in order, and a walk starts with every
    one of them open and none held. Catches a walk that offers a host twice,
    or in the order the caller listed them."""
    var hosts = Hosts()
    hosts.add("a", 0, 1)
    hosts.add("b", 0, 1)
    hosts.add("c", 0, 1)
    var listed = List[WorkerId]()
    listed.append(_w("c"))
    listed.append(_w("a"))
    listed.append(_w("c"))
    listed.append(_w("b"))
    var walked = Walked[Hosts](listed)
    assert_equal(_names(walked.open), "a b c")
    assert_equal(len(walked.held), 0)
    assert_equal(len(walked.waited), 0)
    var asks = List[_Ask]()
    asks.append(_ask(1))
    assert_equal(_placed(walk_in_order[Hosts](asks, listed, hosts)), "-")
    assert_equal(hosts.offered(), "a b c")


struct _Stray(QueueBackfill, Copyable, Movable):
    """A caller that holds, for every entry that waits, the host `z`, which
    the walk was not given, at the entry's size."""

    comptime Entry = _Ask
    comptime Host = WorkerId
    comptime Start = UInt32

    var offers: List[_Offer]

    def __init__(out self):
        self.offers = List[_Offer]()

    def can_use(self, entry: Self.Entry, host: Self.Host) -> Bool:
        return True

    def same_size(self, entry: Self.Entry, other: Self.Entry) -> Bool:
        return False

    def takes_held(self, entry: Self.Entry, host: Self.Host, start: Self.Start) -> Bool:
        return entry.size <= start

    def place(mut self, entry: Self.Entry, offered: List[Self.Host]) -> Optional[Self.Host]:
        self.offers.append(_Offer(ask=entry.copy(), offered=offered.copy()))
        return Optional[WorkerId]()

    def reserve(
        mut self, entry: Self.Entry, open: List[Self.Host], behind: Bool
    ) -> List[HostStart[Self.Host, Self.Start]]:
        var out = List[HostStart[WorkerId, UInt32]]()
        out.append(HostStart[WorkerId, UInt32](host=_w("z"), start=entry.size))
        out.append(HostStart[WorkerId, UInt32](host=_w("z"), start=entry.size + 1))
        return out^


def test_a_host_held_that_was_not_open_is_held_at_its_last_start() raises:
    """A host the caller holds that the walk was not given is held all the
    same, at the last start the caller named for it, as a Rust `BTreeMap`
    built from those entries keeps the last; taking it out of the open hosts
    changes nothing. Catches a walk that drops such a hold, keeps the first
    start named, or closes an open host for it."""
    var stray = _Stray()
    var hosts = List[WorkerId]()
    hosts.append(_w("a"))
    var walked = Walked[_Stray](hosts)
    var asks = List[_Ask]()
    asks.append(_ask(5))
    asks.append(_ask(7))
    asks.append(_ask(6))
    assert_equal(_placed(walk_on[_Stray](asks, walked, stray)), "-,-,-")
    assert_equal(_names(walked.open), "a")
    assert_equal(len(walked.held), 1)
    assert_equal(walked.held.key_at(0).as_str(), "z")
    assert_equal(walked.held.value_at(0), 7)
    assert_equal(len(walked.waited), 3)
    var offered = String()
    for i in range(len(stray.offers)):
        if i > 0:
            offered += "|"
        offered += _names(stray.offers[i].offered)
    # The entry of 5 holds `z` at 6, the last start named for it. The entry
    # of 7 does not end by 6, so it is offered only `a`, and holds `z` at 8;
    # the entry of 6 ends by 8, so it is offered `z` too, and holds it at 7.
    assert_equal(offered, "a|a|a z")
    assert_false(set_contains(walked.open, _w("z")))


def main() raises:
    test_the_front_entry_that_fits_a_freed_host_gets_it()
    test_a_waiting_entry_holds_only_the_hosts_it_could_use()
    test_small_entries_behind_a_large_one_that_fits_nowhere_take_the_room_it_does_not_hold()
    test_a_held_host_takes_only_what_ends_by_its_start()
    test_a_held_host_the_caller_judges_is_offered_whatever_ends_when()
    test_only_the_first_entry_waiting_for_a_host_holds_it()
    test_entries_the_size_of_one_that_waited_wait_without_a_round()
    test_a_walk_in_two_parts_decides_as_a_walk_of_the_whole_queue()
    test_the_hosts_of_a_walk_are_a_set_in_order()
    test_a_host_held_that_was_not_open_is_held_at_its_last_start()
    print("test_queue: PASS")
