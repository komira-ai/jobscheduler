# =============================================================================
# memory.mojo: the memory headroom of a pool: the part of a host's memory the
# pool books.
#
# The port of `js_types::memory` (crates/js-types/src/memory.rs).
#
# `MemoryPercent` is the percent of a host's memory that may be booked, a
# whole number from 1 to 100; `MemoryHeadroom` pairs the memory an operator
# configured with that percent and reads off what is bookable.
#
# `MemoryPercent.of` does not need the Rust code's fall-back to the largest
# `UInt64` for a booked part that does not fit: a percent is at most 100, so
# the part is never above the bytes it is a part of.
# =============================================================================

# The name of the configuration key that sets a `MemoryPercent`, wherever it is
# written.
comptime MEMORY_PERCENT_KEY: StaticString = "memory_schedulable_percent"


struct MemoryPercentError(Copyable, Equatable, Movable, Writable):
    """A percent outside 1 to 100. It writes `memory_schedulable_percent must
    be from 1 to 100`."""

    def __init__(out self):
        """The refusal."""
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("memory_schedulable_percent must be from 1 to 100")


struct MemoryPercent(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """The percent of a host's memory that may be booked: a whole number from
    1 to 100.

    It applies to the memory an operator configures for a pool or a host,
    never to a figure an agent reports about itself. The default is
    `MemoryPercent.POOL_DEFAULT`, 100: a pool that sets none books all of each
    host's memory. A value below 100 books that percent and leaves the rest,
    100 less the value, of each host unbooked. It writes its number.
    """

    var _v: UInt8

    # All of the memory.
    comptime FULL = MemoryPercent(_v=100)

    # What a pool that sets no `memory_schedulable_percent` books: 100, all of
    # each host's memory.
    #
    # A job's booking is no limit of its own, and the host's agent, its storage
    # service and the kernel hold memory no booking counts. Placement charges
    # the host's measured non-job memory (the heartbeat's
    # `nonjob_memory_bytes`) in its memory sum, so no share is kept unbooked
    # for it. A value below 100 is a margin: the rest of each host, 100 less
    # the value, is left unbooked.
    comptime POOL_DEFAULT = MemoryPercent(_v=100)

    def __init__(out self, *, _v: UInt8):
        """The percent of a number already known to be from 1 to 100."""
        self._v = _v

    @staticmethod
    def new(percent: UInt64) raises MemoryPercentError -> Self:
        """`percent`, when it is from 1 to 100; raises `MemoryPercentError`
        otherwise."""
        if percent < 1 or percent > 100:
            raise MemoryPercentError()
        return Self(_v=UInt8(percent))

    @staticmethod
    def default() -> Self:
        """What a pool that sets no percent books: `POOL_DEFAULT`."""
        return Self.POOL_DEFAULT

    def get(self) -> UInt8:
        """The percent, from 1 to 100."""
        return self._v

    def of(self, bytes: UInt64) -> UInt64:
        """The part of `bytes` this percent books, rounded down."""
        var booked = UInt128(bytes) * UInt128(self._v) // 100
        return UInt64(booked)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(Int(self._v))


struct MemoryHeadroom(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a host's memory is, what share of it is booked, and what that
    comes to: the three figures an operator reads off a status."""

    var _configured_bytes: UInt64
    var _percent: MemoryPercent

    def __init__(out self, *, _configured_bytes: UInt64, _percent: MemoryPercent):
        self._configured_bytes = _configured_bytes
        self._percent = _percent

    @staticmethod
    def new(configured_bytes: UInt64, percent: MemoryPercent) -> Self:
        """The memory the operator configured and the percent of it that is
        booked."""
        return Self(_configured_bytes=configured_bytes, _percent=percent)

    @staticmethod
    def full(bytes: UInt64) -> Self:
        """All of `bytes` booked."""
        return Self.new(bytes, MemoryPercent.FULL)

    def configured_bytes(self) -> UInt64:
        """The memory the operator configured."""
        return self._configured_bytes

    def percent(self) -> MemoryPercent:
        """The percent of it that is booked."""
        return self._percent

    def bookable_bytes(self) -> UInt64:
        """The memory that is booked: the configured memory at the percent,
        rounded down."""
        return self._percent.of(self._configured_bytes)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._configured_bytes == other._configured_bytes
            and self._percent == other._percent
        )
