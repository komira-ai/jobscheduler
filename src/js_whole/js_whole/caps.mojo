# =============================================================================
# caps.mojo: the caps of design section 6: how many hosts may be reserved or
# held whole at once, and the rule that keeps the last capable host of an older
# ordinary request.
#
# The port of `js_whole::caps` (crates/js-whole/src/caps.rs). Pure functions of
# plain structs and integers.
#
# Differences from the Rust code: a Rust enum is a struct with a tag, built by
# the static method of its variant (`Capability.Lost()`, `Mark.Held(host, at)`)
# and asked with its `is_` method, as in `js_types`; a Rust `usize` is a
# `UInt64`; `may_reserve` returns an `Optional[Blocked]` for the Rust
# `Result<(), Blocked>`: absent is `Ok`, a value is the `Err`; `Mark` keeps the
# request id or the host id in one `name` field, which the tag says the meaning
# of. The sort of `ceiling_excess` is a written insertion sort on the pair
# `(at, request)`, newest first.
# =============================================================================

comptime _CAPABLE: UInt8 = 0
comptime _LOST: UInt8 = 1
comptime _TAINTED: UInt8 = 2
comptime _DENIED: UInt8 = 3
comptime _RELEASING: UInt8 = 4

comptime _CEILING: UInt8 = 0
comptime _KEEP_FOR_ORDINARY: UInt8 = 1
comptime _MAX_DRAINING: UInt8 = 2
comptime _PER_CONSUMER: UInt8 = 3

comptime _RESERVED: UInt8 = 0
comptime _HELD: UInt8 = 1


struct Capability(Copyable, Movable, Equatable, Writable):
    """Whether a host counts toward the capable hosts of a pool's ordinary
    class. Build a variant with the static method of its name."""

    var _tag: UInt8

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag

    @staticmethod
    def Capable() -> Self:
        """Capable."""
        return Self(_tag=_CAPABLE)

    @staticmethod
    def Lost() -> Self:
        """Lost: counted, since it may come back."""
        return Self(_tag=_LOST)

    @staticmethod
    def Tainted() -> Self:
        """Tainted: excluded."""
        return Self(_tag=_TAINTED)

    @staticmethod
    def Denied() -> Self:
        """Denied: excluded."""
        return Self(_tag=_DENIED)

    @staticmethod
    def Releasing() -> Self:
        """Releasing (leaving the pool): excluded."""
        return Self(_tag=_RELEASING)

    def counts(self) -> Bool:
        """Whether a host of this kind is one of the capable hosts: capable or
        lost."""
        return self._tag == _CAPABLE or self._tag == _LOST

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag

    def write_to[W: Writer](self, mut writer: W):
        """Writes the variant's name, as Rust's `Debug` does."""
        if self._tag == _CAPABLE:
            writer.write("Capable")
        elif self._tag == _LOST:
            writer.write("Lost")
        elif self._tag == _TAINTED:
            writer.write("Tainted")
        elif self._tag == _DENIED:
            writer.write("Denied")
        else:
            writer.write("Releasing")


def capable_hosts(hosts: List[Capability]) -> UInt64:
    """The number of hosts that count as capable: tainted, denied and
    releasing excluded, lost counted."""
    var n = UInt64(0)
    for i in range(len(hosts)):
        if hosts[i].counts():
            n += 1
    return n


def ceiling(
    max_whole_node: Optional[UInt64],
    capable_hosts: UInt64,
    keep_for_ordinary: UInt64,
) -> UInt64:
    """`min(max_whole_node, capable_hosts - keep_for_ordinary)`, saturating at
    zero; with no `max_whole_node` (absent), `capable_hosts -
    keep_for_ordinary`: the hosts counted now are the only bound."""
    var room = UInt64(0)
    if capable_hosts > keep_for_ordinary:
        room = capable_hosts - keep_for_ordinary
    if max_whole_node and max_whole_node.value() < room:
        return max_whole_node.value()
    return room


@fieldwise_init
struct Limits(Copyable, Movable, Equatable):
    """The limits a reservation is checked against."""

    # `max_whole_node`; absent sets no count of its own, so `ceiling` is the
    # capable hosts less `keep_for_ordinary`.
    var max_whole_node: Optional[UInt64]
    # The capable hosts, as `capable_hosts` counts them.
    var capable_hosts: UInt64
    # `keep_for_ordinary`.
    var keep_for_ordinary: UInt64
    # `max_draining`.
    var max_draining: UInt64
    # `max_whole_node_per_consumer`; absent never blocks.
    var per_consumer: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_whole_node == other.max_whole_node
            and self.capable_hosts == other.capable_hosts
            and self.keep_for_ordinary == other.keep_for_ordinary
            and self.max_draining == other.max_draining
            and self.per_consumer == other.per_consumer
        )


@fieldwise_init
struct Counts(Copyable, Movable, Equatable):
    """The counts a reservation is checked against."""

    # Hosts whole: reserved plus held.
    var whole: UInt64
    # Hosts reserved and not yet held.
    var reserved: UInt64
    # Hosts the asking consumer has whole.
    var consumer_whole: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.whole == other.whole
            and self.reserved == other.reserved
            and self.consumer_whole == other.consumer_whole
        )


struct Blocked(Copyable, Movable, Comparable, Equatable, Writable):
    """The cap that stops a reservation, so a status view can say why a
    request waits. Variants order as the checks do: ceiling, keep for
    ordinary, draining, consumer."""

    var _tag: UInt8

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag

    @staticmethod
    def Ceiling() -> Self:
        """Whole hosts are at `max_whole_node`, or at the capable hosts when
        nothing is kept for ordinary work (always the capable hosts when
        `max_whole_node` is not set)."""
        return Self(_tag=_CEILING)

    @staticmethod
    def KeepForOrdinary() -> Self:
        """Whole hosts are at what the pool keeps for ordinary work: capable
        hosts minus `keep_for_ordinary`."""
        return Self(_tag=_KEEP_FOR_ORDINARY)

    @staticmethod
    def MaxDraining() -> Self:
        """Reserved hosts are at `max_draining`."""
        return Self(_tag=_MAX_DRAINING)

    @staticmethod
    def PerConsumer() -> Self:
        """The consumer is at its limit."""
        return Self(_tag=_PER_CONSUMER)

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag

    def __lt__(self, other: Self) -> Bool:
        return self._tag < other._tag

    def __le__(self, other: Self) -> Bool:
        return self._tag <= other._tag

    def __gt__(self, other: Self) -> Bool:
        return self._tag > other._tag

    def __ge__(self, other: Self) -> Bool:
        return self._tag >= other._tag

    def write_to[W: Writer](self, mut writer: W):
        """Writes the variant's name, as Rust's `Debug` does."""
        if self._tag == _CEILING:
            writer.write("Ceiling")
        elif self._tag == _KEEP_FOR_ORDINARY:
            writer.write("KeepForOrdinary")
        elif self._tag == _MAX_DRAINING:
            writer.write("MaxDraining")
        else:
            writer.write("PerConsumer")


def may_reserve(counts: Counts, limits: Limits) -> Optional[Blocked]:
    """Absent when a reservation may start, else the first cap that blocks it,
    checked in the order ceiling, keep for ordinary, draining, consumer."""
    if limits.max_whole_node and counts.whole >= limits.max_whole_node.value():
        return Optional[Blocked](Blocked.Ceiling())
    if counts.whole >= ceiling(
        limits.max_whole_node, limits.capable_hosts, limits.keep_for_ordinary
    ):
        if limits.keep_for_ordinary == 0:
            return Optional[Blocked](Blocked.Ceiling())
        return Optional[Blocked](Blocked.KeepForOrdinary())
    if counts.reserved >= limits.max_draining:
        return Optional[Blocked](Blocked.MaxDraining())
    if limits.per_consumer:
        if counts.consumer_whole >= limits.per_consumer.value():
            return Optional[Blocked](Blocked.PerConsumer())
    return Optional[Blocked]()


struct Mark(Copyable, Movable, Equatable):
    """A whole-host mark, as `ceiling_excess` reads it. A reservation is keyed
    by the request it is set aside for and a held lease by its host, so the
    two can never be taken for one another, whatever the ids are.

    `name` is the request id of a `Reserved` mark and the host id of a `Held`
    one; `at` is when the mark was made (a reservation) or the lease committed
    (a held lease), on the scheduler's clock."""

    var _tag: UInt8
    var name: String
    var at: UInt64

    def __init__(out self, *, _tag: UInt8, var name: String, at: UInt64):
        self._tag = _tag
        self.name = name^
        self.at = at

    @staticmethod
    def Reserved(var request: String, at: UInt64) -> Self:
        """A host set aside for the request `request`, not yet held."""
        return Self(_tag=_RESERVED, name=request^, at=at)

    @staticmethod
    def Held(var host: String, at: UInt64) -> Self:
        """A host held by a committed lease."""
        return Self(_tag=_HELD, name=host^, at=at)

    def is_reserved(self) -> Bool:
        """Whether this is `Reserved`."""
        return self._tag == _RESERVED

    def is_held(self) -> Bool:
        """Whether this is `Held`."""
        return self._tag == _HELD

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.name == other.name
            and self.at == other.at
        )


def _newer(at_a: UInt64, name_a: String, at_b: UInt64, name_b: String) -> Bool:
    """Whether `(at_a, name_a)` sorts before `(at_b, name_b)` newest first: a
    later `at`, then the greater name."""
    if at_a != at_b:
        return at_a > at_b
    return name_a > name_b


def ceiling_excess(marks: List[Mark], ceiling: UInt64) -> List[String]:
    """The requests whose reservations to drop now, newest first (a later
    `at`, then the greater request id), so that whole hosts fall to the
    `ceiling`. A held mark is never returned: when held marks alone exceed the
    ceiling, every reservation is dropped and the held ones stay.

    `marks` must hold ALL the whole marks of the pool, reserved and held, not
    just the reservations: the excess is the count of every mark over the
    ceiling, and a partial list undercounts it and drops too few."""
    var whole = UInt64(len(marks))
    var ats = List[UInt64]()
    var names = List[String]()
    for i in range(len(marks)):
        if not marks[i].is_reserved():
            continue
        var at = marks[i].at
        var name = marks[i].name
        # Insert in order, after every entry that is not older than it.
        var pos = len(ats)
        while pos > 0 and _newer(at, name, ats[pos - 1], names[pos - 1]):
            pos -= 1
        ats.insert(pos, at)
        names.insert(pos, name)
    var take = UInt64(0)
    if whole > ceiling:
        take = whole - ceiling
    var out = List[String]()
    for i in range(len(names)):
        if UInt64(i) >= take:
            break
        out.append(names[i])
    return out^


@fieldwise_init
struct OrdinaryRequest(Copyable, Movable, Equatable):
    """An ordinary request queued in the pool, as the last-capable rule reads
    it."""

    # Queue position: smaller is older.
    var position: UInt64
    # The capable hosts of the request that no reservation holds.
    var unreserved_capable: List[String]

    def __eq__(self, other: Self) -> Bool:
        if self.position != other.position:
            return False
        if len(self.unreserved_capable) != len(other.unreserved_capable):
            return False
        for i in range(len(self.unreserved_capable)):
            if self.unreserved_capable[i] != other.unreserved_capable[i]:
                return False
        return True


def last_capable_blocks(
    host: String,
    whole_position: UInt64,
    ordinary: List[OrdinaryRequest],
    allow_last_capable: Bool,
) -> Bool:
    """Whether a reservation by the whole-node request at `whole_position` may
    not start on `host`: some ordinary request queued ahead of it has `host` as
    its only unreserved capable host. Never blocks when `allow_last_capable`."""
    if allow_last_capable:
        return False
    for i in range(len(ordinary)):
        if (
            ordinary[i].position < whole_position
            and len(ordinary[i].unreserved_capable) == 1
            and ordinary[i].unreserved_capable[0] == host
        ):
            return True
    return False
