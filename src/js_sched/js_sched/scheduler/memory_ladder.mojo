# =============================================================================
# memory_ladder.mojo: the memory rungs of an action, and the constants of the
# memory kills.
#
# The port of the part of crates/js-sched/src/scheduler/memory.rs that reads no
# scheduler: `GIB`, `FARM_RERUNS`, `NOT_STARTED_RERUNS`, `MemoryLadder` (with
# `DEFAULT_GIB`, `from_gib`, `first`, `raised` and the default) and
# `LadderError`.
#
# A `MemoryLadder` is the fixed list of memory bookings an action climbs
# through each time it passes its own memory limit: an action that names no
# size books the first rung, a kill books the first rung above what the killed
# run booked and below the cap (the memory of the largest node that could run
# it), else the cap, a whole host.
#
# Differences from the Rust code:
# - `from_gib` raises `LadderError` where Rust returns `Err(LadderError)`; it
#   takes a `List[UInt64]` for the slice.
# - `LadderError` is a tag and a position, built by `empty`, `zero`,
#   `not_ascending` and `too_large`; it writes the message of Rust's
#   `Display` and is not an `Error` type. `at` is an `Int`.
# - `DEFAULT_GIB` is the function `default_gib()`, which answers a new list;
#   `Default` is `MemoryLadder.default()`.
# - The checked multiplication of a rung by `GIB` is the test
#   `n > UInt64.MAX // GIB`.
# =============================================================================

# One GiB, the unit of a rung and of a booking that names a size.
comptime GIB: UInt64 = 1 << 30

# How many times an operation runs again after runs that ended as the farm's
# fault (so at most `1 + FARM_RERUNS` runs end that way): busy-node memory
# kills and lost runs together, one budget. The ladder of the action's own
# memory kills does not count here.
comptime FARM_RERUNS: UInt32 = 2

# How many times an operation runs again after leases given up as not started
# (the node heartbeats but never listed the lease): its own budget, apart from
# `FARM_RERUNS`; the give-up past it ends the operation.
comptime NOT_STARTED_RERUNS: UInt32 = 3

comptime _EMPTY: UInt8 = 0
comptime _ZERO: UInt8 = 1
comptime _NOT_ASCENDING: UInt8 = 2
comptime _TOO_LARGE: UInt8 = 3


struct LadderError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a list of rungs is not a `MemoryLadder`. It writes the message of
    the Rust `Display`."""

    # Which of the four it is.
    var _tag: UInt8
    # The position of the rung in the list, from 0, for `not_ascending` and
    # `too_large`; 0 for the others.
    var at: Int

    def __init__(out self, *, _tag: UInt8, at: Int):
        self._tag = _tag
        self.at = at

    @staticmethod
    def empty() -> Self:
        """No rung: an unsized action would book nothing."""
        return Self(_tag=_EMPTY, at=0)

    @staticmethod
    def zero() -> Self:
        """A rung of 0 GiB."""
        return Self(_tag=_ZERO, at=0)

    @staticmethod
    def not_ascending(at: Int) -> Self:
        """The rung at position `at` does not rise above the one before it
        (equal or lower)."""
        return Self(_tag=_NOT_ASCENDING, at=at)

    @staticmethod
    def too_large(at: Int) -> Self:
        """The rung at position `at` is too large to count in bytes."""
        return Self(_tag=_TOO_LARGE, at=at)

    def is_empty(self) -> Bool:
        """Whether it is `empty`."""
        return self._tag == _EMPTY

    def is_zero(self) -> Bool:
        """Whether it is `zero`."""
        return self._tag == _ZERO

    def is_not_ascending(self) -> Bool:
        """Whether it is `not_ascending`."""
        return self._tag == _NOT_ASCENDING

    def is_too_large(self) -> Bool:
        """Whether it is `too_large`."""
        return self._tag == _TOO_LARGE

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self.at == other.at

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        if self._tag == _EMPTY:
            writer.write("a memory ladder needs at least one rung")
        elif self._tag == _ZERO:
            writer.write("a memory rung must be at least 1 GiB")
        elif self._tag == _NOT_ASCENDING:
            writer.write(
                "memory rung ", self.at, " does not rise above the one before it"
            )
        else:
            writer.write("memory rung ", self.at, " is too large to book")


struct MemoryLadder(Copyable, Movable, Equatable, Writable):
    """The fixed memory rungs of an action: what an unsized action books first
    (the front books it), and the bookings it climbs through each time it
    passes its own memory limit, before a whole host (the cap of `raised`). A
    rung is a whole number of GiB; the rungs ascend."""

    # The rungs in bytes, strictly ascending, at least one.
    var _rungs: List[UInt64]

    def __init__(out self, *, _rungs: List[UInt64]):
        self._rungs = _rungs.copy()

    @staticmethod
    def default_gib() -> List[UInt64]:
        """The default rungs, in GiB: an unsized action books 4, then 16, then
        32, then a whole host."""
        var out = List[UInt64]()
        out.append(4)
        out.append(16)
        out.append(32)
        return out^

    @staticmethod
    def default() -> Self:
        """The ladder of `default_gib`."""
        var rungs = List[UInt64]()
        for n in Self.default_gib():
            rungs.append(n * GIB)
        return Self(_rungs=rungs)

    @staticmethod
    def from_gib(gib: List[UInt64]) raises LadderError -> Self:
        """The ladder of `gib` rungs, each in GiB. Raises when `gib` is empty,
        holds a 0, does not ascend strictly, or holds a rung that overflows a
        count of bytes."""
        if len(gib) == 0:
            raise LadderError.empty()
        var rungs = List[UInt64]()
        for at in range(len(gib)):
            var n = gib[at]
            if n == 0:
                raise LadderError.zero()
            if n > UInt64.MAX // GIB:
                raise LadderError.too_large(at)
            var bytes = n * GIB
            if len(rungs) > 0 and bytes <= rungs[len(rungs) - 1]:
                raise LadderError.not_ascending(at)
            rungs.append(bytes)
        return Self(_rungs=rungs)

    def first(self) -> UInt64:
        """The booking of an action that names no size, in bytes: the first
        rung."""
        return self._rungs[0]

    def raised(self, booked: UInt64, cap: UInt64) -> Optional[UInt64]:
        """The booking after a run that booked `booked` bytes passed its own
        limit, when the largest node that could run it has `cap`: the first
        rung above `booked` and below `cap`, else `cap` (a whole host). None
        when `booked` is already the cap or more: no node could give it more.
        """
        if booked >= cap:
            return Optional[UInt64]()
        for rung in self._rungs:
            if rung > booked and rung < cap:
                return Optional[UInt64](rung)
        return Optional[UInt64](cap)

    def __eq__(self, other: Self) -> Bool:
        return self._rungs == other._rungs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the rungs in bytes."""
        writer.write("MemoryLadder { rungs: [")
        for i in range(len(self._rungs)):
            if i > 0:
                writer.write(", ")
            writer.write(self._rungs[i])
        writer.write("] }")
