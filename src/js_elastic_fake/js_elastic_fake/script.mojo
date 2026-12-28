# =============================================================================
# script.mojo: what a call of the fake cloud is scripted to do: the kinds of
# call it counts (`Call`), the step a call takes (`Step`) and the steps queued
# for one kind (`_Script`).
#
# The port of `crates/js-elastic-fake/src/script.rs`. Rust's `Duration` of the
# wait of a 429 is `THROTTLE_WAIT_MS`, in milliseconds.
# =============================================================================

from js_elastic import RefusalCode

# How long the fake asks a caller to wait when it answers a 429, in
# milliseconds.
comptime THROTTLE_WAIT_MS: UInt64 = 30_000


struct Call(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """One of the calls the fake counts. Only `Acquire`, `List`, `Release` and
    `IsGone` can be scripted; the others are only counted. Written as its
    variant name; ordered as the variants are declared."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # `id`.
    comptime Id = Call(_v=0)
    # `can_launch`.
    comptime CanLaunch = Call(_v=1)
    # `capabilities`.
    comptime Capabilities = Call(_v=2)
    # `catalog`.
    comptime Catalog = Call(_v=3)
    # `capacity`.
    comptime Capacity = Call(_v=4)
    # `checks`.
    comptime Checks = Call(_v=5)
    # `host_prep`.
    comptime HostPrep = Call(_v=6)
    # `payload_limit`.
    comptime PayloadLimit = Call(_v=7)
    # `list`.
    comptime List = Call(_v=8)
    # `acquire`: the call that makes a machine, the purchase.
    comptime Acquire = Call(_v=9)
    # `release`.
    comptime Release = Call(_v=10)
    # `unresolved`.
    comptime Unresolved = Call(_v=11)
    # `observe`: a read of one machine by id, which `is_gone` makes too.
    comptime IsGone = Call(_v=12)
    # `verify_instance`.
    comptime VerifyInstance = Call(_v=13)
    # `events`.
    comptime Events = Call(_v=14)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Id")
        elif self._v == 1:
            writer.write("CanLaunch")
        elif self._v == 2:
            writer.write("Capabilities")
        elif self._v == 3:
            writer.write("Catalog")
        elif self._v == 4:
            writer.write("Capacity")
        elif self._v == 5:
            writer.write("Checks")
        elif self._v == 6:
            writer.write("HostPrep")
        elif self._v == 7:
            writer.write("PayloadLimit")
        elif self._v == 8:
            writer.write("List")
        elif self._v == 9:
            writer.write("Acquire")
        elif self._v == 10:
            writer.write("Release")
        elif self._v == 11:
            writer.write("Unresolved")
        elif self._v == 12:
            writer.write("IsGone")
        elif self._v == 13:
            writer.write("VerifyInstance")
        else:
            writer.write("Events")


struct Step(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What one call does, as a script gives it. `code` is that of `Refuse`
    (`RefusalCode.Quota` for any other step) and `landed` that of `Lost`
    (`False` for any other)."""

    var _tag: UInt8
    # The refusal code of `Refuse`.
    var code: RefusalCode
    # Whether the effect of a `Lost` call happened.
    var landed: Bool

    def __init__(out self, *, _tag: UInt8, code: RefusalCode, landed: Bool):
        self._tag = _tag
        self.code = code
        self.landed = landed

    @staticmethod
    def Pass() -> Self:
        """The call works as the cloud's state says it should (limits, lag and
        all)."""
        return Self(_tag=0, code=RefusalCode.Quota, landed=False)

    @staticmethod
    def Refuse(code: RefusalCode) -> Self:
        """An acquire is refused with this code and makes nothing. A list
        fails. A release is refused and ends nothing. A read by id has no
        answer."""
        return Self(_tag=1, code=code, landed=False)

    @staticmethod
    def Lost(landed: Bool) -> Self:
        """The caller gets no answer. `landed` says whether the call took
        effect all the same: an acquire makes its machine, a release ends it.
        A list and a read by id fail either way."""
        return Self(_tag=2, code=RefusalCode.Quota, landed=landed)

    @staticmethod
    def Throttled() -> Self:
        """The cloud answers 429. Nothing happens: an acquire is answered with
        a deferral of `THROTTLE_WAIT_MS`, a list fails, a release and a read by
        id are not answered."""
        return Self(_tag=3, code=RefusalCode.Quota, landed=False)

    def is_pass(self) -> Bool:
        """Whether this is `Pass`."""
        return self._tag == 0

    def is_refuse(self) -> Bool:
        """Whether this is `Refuse`."""
        return self._tag == 1

    def is_lost(self) -> Bool:
        """Whether this is `Lost`."""
        return self._tag == 2

    def is_throttled(self) -> Bool:
        """Whether this is `Throttled`."""
        return self._tag == 3

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return self.code == other.code
        if self._tag == 2:
            return self.landed == other.landed
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Debug` form: `Pass`, `Refuse(Quota)`,
        `Lost { landed: true }` or `Throttled`."""
        if self._tag == 0:
            writer.write("Pass")
        elif self._tag == 1:
            writer.write("Refuse(", self.code, ")")
        elif self._tag == 2:
            writer.write("Lost { landed: ", "true" if self.landed else "false", " }")
        else:
            writer.write("Throttled")


struct _Script(Copyable, Movable):
    """The steps queued for one call, then the step it repeats once they are
    used up."""

    var queue: List[Step]
    var rest: Step

    def __init__(out self):
        self.queue = List[Step]()
        self.rest = Step.Pass()

    def take(mut self) -> Step:
        """The next step: the oldest queued, else the one repeated forever."""
        if len(self.queue) > 0:
            return self.queue.pop(0)
        return self.rest

    def enqueue(mut self, steps: List[Step]):
        """Queues `steps` after the ones already queued."""
        for i in range(len(steps)):
            self.queue.append(steps[i])

    def repeat(mut self, step: Step):
        """Sets the step repeated once the queue is empty."""
        self.rest = step
