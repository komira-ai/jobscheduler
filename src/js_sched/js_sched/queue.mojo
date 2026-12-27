# =============================================================================
# queue.mojo: the order of a queue of jobs, with backfill (design section
# 5.4, "queue order is binding", and section 8, rows 11 and 17):
# `walk_in_order` over the hosts a `QueueBackfill` describes.
#
# The port of crates/js-sched/src/queue.rs.
#
# The walk decides only which entries may be offered which hosts, and which
# hosts an entry that waits holds. Whether an entry fits a host, which host it
# gets, the start it expects on a host and when its own use ends are the
# caller's (on the lease server, the placer's: one placement round of the
# scheduler per entry, held to the hosts the walk offers it, and the hosts'
# CPU curves).
#
# Differences from the Rust code:
# - Rust's trait `QueueBackfill<J, H>` is generic over the entry and host
#   types and has the associated type `Start`. Here all three are associated
#   types of the trait (`Entry`, `Host`, `Start`), and the walk and `Walked`
#   are parametrised by the caller's `QueueBackfill`.
# - A `BTreeSet` of hosts is a sorted `List` with each host once (`ordered`):
#   `walk_in_order` takes the hosts as any list and makes the set of them, and
#   every list of hosts it hands the caller (`offered`, `open`) is sorted with
#   each host once. A `BTreeMap` of held hosts is an `OrderedMap`.
# - `reserve` answers a list of `HostStart`, the entries of Rust's
#   `BTreeMap<H, Start>`; a host it names twice is held at the last start.
# =============================================================================

from .ordered import OrderedMap, set_insert, set_of, set_remove


@fieldwise_init
struct HostStart[
    H: Comparable & Copyable & Movable & Deinitable,
    S: Copyable & Movable & Deinitable,
](Copyable, Movable):
    """A host an entry that waits holds, and the start it expects there: one
    entry of what `QueueBackfill.reserve` answers."""

    # The host.
    var host: Self.H
    # When the entry is expected to start there.
    var start: Self.S


trait QueueBackfill:
    """What `walk_in_order` asks of its caller about the entries of a queue
    and the hosts they may be placed on."""

    # An entry of the queue.
    comptime Entry: Copyable & Movable & Deinitable
    # A host an entry may be placed on.
    comptime Host: Comparable & Copyable & Movable & Deinitable
    # When the entry a host is held for is expected to start there, from now.
    comptime Start: Copyable & Movable & Deinitable

    def can_use(self, entry: Self.Entry, host: Self.Host) -> Bool:
        """Whether `entry` could run on `host` when the host has room: it
        matches the host's platform and fits the host's size, whatever runs
        there now."""
        ...

    def same_size(self, entry: Self.Entry, other: Self.Entry) -> Bool:
        """Whether `entry` and `other` are the same size: offered the same
        hosts, each fits wherever the other fits and their use ends at the
        same time. An entry the same size as one that waited before it in the
        walk would wait too."""
        ...

    def takes_held(
        self, entry: Self.Entry, host: Self.Host, start: Self.Start
    ) -> Bool:
        """Whether `entry` may be offered `host`, held for an entry expected
        to start there at `start`: only when placing it there, should it fit,
        delays no entry held to start at `start`. The caller answers this with
        the test that places: on a host it judges with the held entry's own
        use counted from `start`, any entry it would fit beside it; on any
        other host, an entry all of whose use ends by `start` if it starts
        now."""
        ...

    def place(
        mut self, entry: Self.Entry, offered: List[Self.Host]
    ) -> Optional[Self.Host]:
        """Places `entry` on one of `offered` (sorted, each host once), the
        hosts the walk offers it, and answers that host; None when it fits
        none of them now, as always when `offered` is empty."""
        ...

    def reserve(
        mut self, entry: Self.Entry, open: List[Self.Host], behind: Bool
    ) -> List[HostStart[Self.Host, Self.Start]]:
        """The hosts of `open` (sorted, each host once) that `entry`, which
        waits, holds, each with the start it expects there; `behind` when a
        host it could use is held already, for an entry before it. An entry
        that can tell its start holds the one host where it is expected to
        start first, and only when it is not `behind`: it waits its turn
        behind the entry that holds. An entry that can tell no start holds
        every host of `open` it could use, `behind` or not."""
        ...


struct Walked[B: QueueBackfill](Copyable, Movable):
    """Where a walk (`walk_in_order`) stands after the entries it walked: the
    hosts no entry holds, the hosts held with the start each is held for, and
    the entries that waited, each once for its size. `walk_on` walks more
    entries from it, as if they had been behind the last entry walked."""

    # The hosts no entry holds, sorted, each once.
    var open: List[Self.B.Host]
    # The hosts held, each with the start of the entry it is held for.
    var held: OrderedMap[Self.B.Host, Self.B.Start]
    # The entries that waited and were the same size as no entry that waited
    # before them, in queue order.
    var waited: List[Self.B.Entry]

    def __init__(out self, hosts: List[Self.B.Host]):
        """A walk of no entry yet over `hosts`: every host open, none held."""
        self.open = set_of(hosts)
        self.held = OrderedMap[Self.B.Host, Self.B.Start]()
        self.waited = List[Self.B.Entry]()


def walk_in_order[
    B: QueueBackfill
](queue: List[B.Entry], hosts: List[B.Host], mut walk: B) -> List[
    Optional[B.Host]
]:
    """Walks `queue` front to back over `hosts`, and returns for each entry,
    in queue order, the host it was placed on, or None for an entry that stays
    queued.

    **Backfill.** Each entry is offered every host no entry before it holds,
    and each held host it may take without delaying the entry held there
    (`QueueBackfill.takes_held`); `QueueBackfill.place` places it on one of
    them or answers None. An entry that waits holds hosts for itself
    (`QueueBackfill.reserve`): the host where it is expected to start first,
    at that start, or every host it could use when it can tell no start. An
    entry behind it then takes any other host it fits now, and a held host
    only where the caller says it leaves the start held there whole, so it
    never delays the held entry there. This is the backfill of batch
    schedulers (Slurm's `sched/backfill`): one waiting entry no longer closes
    every host it could use to every entry behind it.

    **Which entries hold.** An entry that can tell its start holds a host only
    when no host is held yet that it could use (`QueueBackfill.can_use`): the
    first such entry that waits for a set of hosts holds one of them, and an
    entry behind it that could use one waits its turn, as it waits behind it
    in the queue. An entry that can tell no start holds every host it could
    use that no entry before it holds, closed (a start that takes nothing):
    the order before backfill. Each held host is held for one entry, and the
    walk holds at most as many hosts as `hosts` has, whatever the queue's
    length. When a host frees, the front entry that fits it gets it (row 11).

    **Equal sizes keep their order.** An entry the same size as one that
    waited before it in the walk (`QueueBackfill.same_size`) is offered no
    host: it would fit nowhere the other did not.

    **No mark (row 17).** Nothing is marked or kept for an entry that waits
    beyond this walk, and nothing that runs is stopped for it: the next walk
    holds again, from the hosts as they are then."""
    var walked = Walked[B](hosts)
    return walk_on(queue, walked, walk)


def walk_on[
    B: QueueBackfill
](queue: List[B.Entry], mut walked: Walked[B], mut walk: B) -> List[
    Optional[B.Host]
]:
    """`walk_in_order` of `queue` from `walked`, where a walk of the entries
    before them left off, which it brings to where it stands after `queue`:
    for each entry of `queue`, the host it was placed on, or None. The entries
    of `walked` and of `queue` are judged by `walk` alike, so a walk of a
    queue in two parts decides as a walk of the whole does."""
    var placed = List[Optional[B.Host]](capacity=len(queue))
    for entry in queue:
        var behind_same = False
        for other in walked.waited:
            if walk.same_size(entry, other):
                behind_same = True
                break
        var offered = List[B.Host]()
        if not behind_same:
            offered = walked.open.copy()
            for i in range(len(walked.held)):
                var host = walked.held.key_at(i)
                if walk.takes_held(entry, host, walked.held.value_at(i)):
                    _ = set_insert(offered, host^)
        var host = walk.place(entry, offered)
        if not host:
            if not behind_same:
                walked.waited.append(entry.copy())
            var behind = False
            for i in range(len(walked.held)):
                if walk.can_use(entry, walked.held.key_at(i)):
                    behind = True
                    break
            var held = walk.reserve(entry, walked.open, behind)
            for i in range(len(held)):
                _ = set_remove(walked.open, held[i].host)
                walked.held.insert(held[i].host.copy(), held[i].start.copy())
        placed.append(host^)
    return placed^
