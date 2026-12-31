# =============================================================================
# headroom.mojo: the share of a worker's memory capacity that admission may
# book.
#
# The port of crates/js-sched/src/headroom.rs: `MEMORY_SCHEDULABLE_PERCENT`,
# `PercentError`, `MemoryPercent` and its `runnable_on`.
#
# Differences from the Rust code:
# - `MemoryPercent` is this package's own, as in Rust; it is not
#   `js_types.MemoryPercent`, whose `new` takes a `UInt64` and which has no
#   `clamped` or `of_capacity`.
# - `MemoryPercent.new` raises `PercentError` where Rust returns
#   `Err(PercentError)`; `PercentError` writes its message as Rust's `Display`
#   does and is not an `Error` type.
# - `Default` is `MemoryPercent.default()`; `FULL` is a `comptime` constant.
# =============================================================================

from js_caps import NodeCaps
from js_sched.input import Request
from js_types.sched import Resources

# The name of the key, as errors and logs spell it.
comptime MEMORY_SCHEDULABLE_PERCENT = "memory_schedulable_percent"


@fieldwise_init
struct PercentError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A `memory_schedulable_percent` outside 1 to 100. It writes its message,
    as the Rust `Display` does."""

    # The value that was refused.
    var value: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message, naming the key and the value."""
        writer.write(
            MEMORY_SCHEDULABLE_PERCENT,
            " must be an integer from 1 to 100, got ",
            self.value,
        )


@fieldwise_init
struct MemoryPercent(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The share of a worker's reported memory capacity that admission books
    against, in whole percent from 1 to 100; the rest is headroom. It applies
    to the capacity a worker reports and never to a figure an agent measures
    or a job's learned memory."""

    var _p: UInt8
    # All of the capacity: admission is unchanged.
    comptime FULL = MemoryPercent(_p=100)

    @staticmethod
    def new(percent: UInt32) raises PercentError -> Self:
        """`percent`, refusing 0 and anything above 100."""
        if percent < 1 or percent > 100:
            raise PercentError(value=percent)
        return Self(_p=UInt8(percent))

    @staticmethod
    def clamped(percent: UInt32) -> Self:
        """`percent` held to 1 to 100: 0 becomes 1 and anything above becomes
        100. For a caller that cannot fail; `new` refuses instead."""
        if percent < 1:
            return Self(_p=1)
        if percent > 100:
            return Self(_p=100)
        return Self(_p=UInt8(percent))

    @staticmethod
    def default() -> Self:
        """All of the capacity (`FULL`)."""
        return Self.FULL

    def get(self) -> UInt8:
        """The percent."""
        return self._p

    def of_bytes(self, bytes: UInt64) -> UInt64:
        """`floor(bytes * percent / 100)`, without overflow: with bytes =
        100 q + r, the floor is q p + floor(r p / 100)."""
        var p = UInt64(self._p)
        return bytes // 100 * p + bytes % 100 * p // 100

    def of_capacity(self, capacity: Resources) -> Resources:
        """`capacity` with its memory cut to the share; cores, GPUs, disk, VM
        slots and the lease cap are as they were."""
        var cut = capacity.copy()
        cut.memory_bytes = self.of_bytes(capacity.memory_bytes)
        return cut^

    def runnable_on(
        self, request: Request, caps: NodeCaps, capacity: Resources
    ) -> Bool:
        """Whether a worker with `caps` and the reported `capacity` could run
        `request` under this share: `Request.runnable_on` against the cut
        capacity. The one test that every look at another frontend's daemons
        uses, so none judges the raw figure."""
        return request.runnable_on(caps, self.of_capacity(capacity))

    def __eq__(self, other: Self) -> Bool:
        return self._p == other._p

    def __ne__(self, other: Self) -> Bool:
        return self._p != other._p
