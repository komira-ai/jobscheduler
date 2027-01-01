# =============================================================================
# launch.mojo: the launch side's records: the ids of instances, images and
# capacity reservations, the state an instance is in, the tags that mark what
# this scheduler launched, and the request that launches an instance. They are
# the package's own words; the cloud's XML is read into them once, by the
# client of the port.
#
# The port of `launch.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from crypto import hex_lower_array_32, sha256_string
from js_elastic import AcquireId, HostRef, HostStatus, SchedulerId

from .model import InstanceType, Zone

comptime SCHEDULER_TAG: StaticString = "js-scheduler"
"""The tag that holds the id of the scheduler that launched the instance."""

comptime ACQUIRE_TAG: StaticString = "js-acquire-id"
"""The tag that holds the id of the acquire the instance was launched for."""

comptime NAME_TAG: StaticString = "Name"
"""The tag that holds the host name; the console shows it as the instance's
name."""

comptime BLOCK_END_TAG: StaticString = "js-block-end"
"""The tag that holds the end of the Capacity Block an instance runs in, in
seconds since the Unix epoch. Only an instance launched into a block carries
it."""

comptime LABEL_PREFIX: StaticString = "js-label:"
"""The prefix of the key of a tag made from a label."""


def _hex_after(text: String, prefix: String, low: Int, high: Int) -> Bool:
    """Whether `text` is `prefix` and then between `low` and `high` lower-case
    hexadecimal digits."""
    if not text.startswith(prefix):
        return False
    var bytes = text.as_bytes()
    var rest = len(bytes) - prefix.byte_length()
    if rest < low or rest > high:
        return False
    for i in range(prefix.byte_length(), len(bytes)):
        var b = bytes[i]
        if not ((b >= 0x30 and b <= 0x39) or (b >= 0x61 and b <= 0x66)):
            return False
    return True


def _numbered(prefix: String, n: UInt64) -> String:
    """`prefix` and `n` as 17 lower-case hexadecimal digits."""
    var digits = "0123456789abcdef".as_bytes()
    var out = List[UInt8]()
    for i in range(17):
        var shift = UInt64(4 * (16 - i))
        out.append(digits[Int((n >> shift) & 0xF)] if shift < 64 else digits[0])
    return prefix + String(unsafe_from_utf8=Span(out))


struct InstanceId(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """The id of an instance: `i-` and 8 or 17 lower-case hexadecimal
    digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The id `text`, or None when it is not an instance id."""
        if _hex_after(text, "i-", 8, 8) or _hex_after(text, "i-", 17, 17):
            return Optional[Self](Self(_checked=text))
        return Optional[Self]()

    @staticmethod
    def numbered(n: UInt64) -> Self:
        """The id of the `n`th instance the fake cloud launches: `i-` and 17
        hexadecimal digits."""
        return Self(_checked=_numbered("i-", n))

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def host_ref(self) -> HostRef:
        """The scheduler's reference to the instance: its id."""
        return HostRef(self._text)

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self._text)


struct ImageId(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """The id of a machine image: `ami-` and 8 to 17 lower-case hexadecimal
    digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The id `text`, or None when it is not an image id."""
        if _hex_after(text, "ami-", 8, 17):
            return Optional[Self](Self(_checked=text))
        return Optional[Self]()

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self._text)


@fieldwise_init
struct InstanceState(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The state of an instance, as `instanceState/name` of
    `DescribeInstances` spells it."""

    var _v: Int

    # `pending`: starting.
    comptime Pending = InstanceState(_v=0)
    # `running`.
    comptime Running = InstanceState(_v=1)
    # `shutting-down`: being terminated.
    comptime ShuttingDown = InstanceState(_v=2)
    # `terminated`: gone, and shown for a while.
    comptime Terminated = InstanceState(_v=3)
    # `stopping`: being stopped.
    comptime Stopping = InstanceState(_v=4)
    # `stopped`.
    comptime Stopped = InstanceState(_v=5)

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The state the cloud calls `text`, or None for a name this release
        does not know."""
        for v in range(6):
            var state = Self(_v=v)
            if state.name() == text:
                return Optional[Self](state)
        return Optional[Self]()

    def name(self) -> String:
        """The state as the cloud spells it."""
        var names: List[String] = ["pending", "running", "shutting-down", "terminated", "stopping", "stopped"]
        return names[self._v]

    def status(self) -> HostStatus:
        """The status the scheduler reads the state as. A stopped instance is
        read as terminated: this provider never stops one, and one stopped by
        someone else is not running work."""
        if self._v == 0:
            return HostStatus.Booting()
        if self._v == 1:
            return HostStatus.Active()
        if self._v == 2 or self._v == 4:
            return HostStatus.Terminating()
        return HostStatus.Terminated()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the state as the cloud spells it."""
        writer.write(self.name())


struct CapacityReservationId(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """The id of a capacity reservation, which a purchased Capacity Block is:
    `cr-` and 17 lower-case hexadecimal digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The id `text`, or None when it is not a capacity reservation id."""
        if _hex_after(text, "cr-", 17, 17):
            return Optional[Self](Self(_checked=text))
        return Optional[Self]()

    @staticmethod
    def numbered(n: UInt64) -> Self:
        """The id of the `n`th reservation the fake cloud makes: `cr-` and 17
        hexadecimal digits."""
        return Self(_checked=_numbered("cr-", n))

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self._text)


struct ReservationState(Copyable, Movable, Equatable, Writable):
    """The state of a capacity reservation, as `state` of
    `DescribeCapacityReservations` and `PurchaseCapacityBlock` spells it. Only
    an active reservation can be launched into. A name this release does not
    know is `Other`, kept as the cloud spelled it."""

    # The index of the documented state, or `OTHER`.
    var _v: Int
    # The name, for `Other`.
    var _other: String

    comptime OTHER: Int = 11

    def __init__(out self, v: Int, var other: String):
        self._v = v
        self._other = other^

    @staticmethod
    def Active() -> Self:
        """`active`: the capacity is there to launch into."""
        return Self(0, String())

    @staticmethod
    def Expired() -> Self:
        """`expired`: the reservation ended."""
        return Self(1, String())

    @staticmethod
    def Cancelled() -> Self:
        """`cancelled`."""
        return Self(2, String())

    @staticmethod
    def Pending() -> Self:
        """`pending`: the request is being handled."""
        return Self(3, String())

    @staticmethod
    def Failed() -> Self:
        """`failed`."""
        return Self(4, String())

    @staticmethod
    def Scheduled() -> Self:
        """`scheduled`: the reservation starts later."""
        return Self(5, String())

    @staticmethod
    def PaymentPending() -> Self:
        """`payment-pending`."""
        return Self(6, String())

    @staticmethod
    def PaymentFailed() -> Self:
        """`payment-failed`."""
        return Self(7, String())

    @staticmethod
    def Assessing() -> Self:
        """`assessing`."""
        return Self(8, String())

    @staticmethod
    def Delayed() -> Self:
        """`delayed`."""
        return Self(9, String())

    @staticmethod
    def Unsupported() -> Self:
        """`unsupported`."""
        return Self(10, String())

    @staticmethod
    def Other(text: String) -> Self:
        """A name this release does not know, as the cloud spelled it."""
        return Self(Self.OTHER, text)

    @staticmethod
    def parse(text: String) -> Self:
        """The state the cloud calls `text`; a name this release does not know
        is `Other`, so a new state is read and refused, not unreadable."""
        for v in range(Self.OTHER):
            var state = Self(v, String())
            if state.name() == text:
                return state^
        return Self.Other(text)

    def name(self) -> String:
        """The state as the cloud spells it."""
        if self._v == Self.OTHER:
            return self._other
        var names: List[String] = [
            "active",
            "expired",
            "cancelled",
            "pending",
            "failed",
            "scheduled",
            "payment-pending",
            "payment-failed",
            "assessing",
            "delayed",
            "unsupported",
        ]
        return names[self._v]

    def __eq__(self, other: Self) -> Bool:
        if self._v != other._v:
            return False
        return self._v != Self.OTHER or self._other == other._other

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the state as the cloud spells it."""
        writer.write(self.name())


@fieldwise_init
struct CapacityReservation(Copyable, Movable, Equatable):
    """One capacity reservation, as `PurchaseCapacityBlock` and
    `DescribeCapacityReservations` state it."""

    # `capacityReservationId`.
    var id: CapacityReservationId
    # `state`.
    var state: ReservationState
    # `endDate`, in seconds since the Unix epoch (UTC).
    var end_unix_seconds: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.state == other.state
            and self.end_unix_seconds == other.end_unix_seconds
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Tag(Copyable, Movable, Equatable, Writable):
    """One tag of an instance."""

    # The key.
    var key: String
    # The value.
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the tag as `key=value`."""
        writer.write(self.key, "=", self.value)


def _tags_equal(a: List[Tag], b: List[Tag]) -> Bool:
    """Whether two tag lists hold the same tags in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


@fieldwise_init
struct BlockPurchase(Copyable, Movable, Equatable):
    """One purchase of a Capacity Block: `PurchaseCapacityBlock` for a Linux
    block. The call has no client token, so a repeat of it buys a second
    block."""

    # The offering bought (`CapacityBlockOfferingId`).
    var offering: String
    # The tags the reservation is created with.
    var tags: List[Tag]

    def __eq__(self, other: Self) -> Bool:
        return self.offering == other.offering and _tags_equal(self.tags, other.tags)

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Instance(Copyable, Movable, Equatable):
    """One instance of `DescribeInstances`."""

    # `instanceId`.
    var id: InstanceId
    # `instanceState/name`.
    var state: InstanceState
    # `tagSet`.
    var tags: List[Tag]
    # `instanceType`.
    var instance_type: InstanceType
    # `placement/availabilityZone`.
    var zone: Zone
    # `imageId`.
    var image: ImageId

    def tag(self, key: String) -> Optional[String]:
        """The value of the first tag of key `key`, if the instance has
        one."""
        for t in self.tags:
            if t.key == key:
                return Optional[String](t.value)
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.state == other.state
            and _tags_equal(self.tags, other.tags)
            and self.instance_type == other.instance_type
            and self.zone == other.zone
            and self.image == other.image
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct LaunchPurchase(Copyable, Movable, Equatable, Writable):
    """How an instance is bought, among the ways this provider launches:
    `OnDemand`, `Spot` (at the market price, no maximum price is set) or
    `CapacityBlock`, into the block already bought, the reservation of which
    is named: the launch cannot be made without it."""

    # 0 on demand, 1 spot, 2 capacity block.
    var _v: Int
    # The reservation, for a capacity block.
    var reservation: Optional[CapacityReservationId]

    def __init__(out self, v: Int, var reservation: Optional[CapacityReservationId]):
        self._v = v
        self.reservation = reservation^

    @staticmethod
    def OnDemand() -> Self:
        """On demand."""
        return Self(0, Optional[CapacityReservationId]())

    @staticmethod
    def Spot() -> Self:
        """Spot, at the market price."""
        return Self(1, Optional[CapacityReservationId]())

    @staticmethod
    def CapacityBlock(var id: CapacityReservationId) -> Self:
        """Into the Capacity Block of the reservation `id`."""
        return Self(2, Optional[CapacityReservationId](id^))

    def is_on_demand(self) -> Bool:
        """Whether this is `OnDemand`."""
        return self._v == 0

    def is_spot(self) -> Bool:
        """Whether this is `Spot`."""
        return self._v == 1

    def is_capacity_block(self) -> Bool:
        """Whether this is `CapacityBlock`."""
        return self._v == 2

    def __eq__(self, other: Self) -> Bool:
        if self._v != other._v:
            return False
        if self._v == 2:
            return self.reservation.value() == other.reservation.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the way of buying."""
        if self._v == 0:
            writer.write("OnDemand")
        elif self._v == 1:
            writer.write("Spot")
        else:
            writer.write("CapacityBlock(", self.reservation.value(), ")")


struct ClientToken(Copyable, Movable, Equatable, Writable):
    """The token that makes a repeated `RunInstances` the same launch: the
    cloud answers the instances of the first call and starts none, for as long
    as it remembers the token (it documents hours, not days). It is derived
    from the scheduler and the acquire, so every retry of one acquire carries
    the same one."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def derive(acquire: AcquireId, scheduler: SchedulerId) -> Self:
        """The token of the launch for `acquire` by `scheduler`: the
        lower-case hexadecimal SHA-256 of the scheduler id, a newline and the
        acquire id (64 characters)."""
        var digest = sha256_string(scheduler.as_str() + "\n" + acquire.as_str())
        return Self(_checked=hex_lower_array_32(digest))

    def as_str(self) -> String:
        """The token as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the token."""
        writer.write(self._text)


struct UserData(Copyable, Movable, Equatable, Writable):
    """The user data of a launch: the bytes the machine reads at boot. They
    can hold a join token, so the text of it says how many bytes there are and
    never what they are."""

    var _bytes: List[UInt8]

    def __init__(out self, var bytes: List[UInt8]):
        self._bytes = bytes^

    @staticmethod
    def new(var bytes: List[UInt8]) -> Self:
        """The user data `bytes`."""
        return Self(bytes^)

    def expose(self) -> List[UInt8]:
        """The bytes. Call it only to send them, or to check what was
        sent."""
        return self._bytes.copy()

    def len(self) -> Int:
        """How many bytes there are."""
        return len(self._bytes)

    def is_empty(self) -> Bool:
        """Whether there are none."""
        return len(self._bytes) == 0

    def __eq__(self, other: Self) -> Bool:
        return self._bytes == other._bytes

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `UserData(<n> bytes)`."""
        writer.write("UserData(", len(self._bytes), " bytes)")


@fieldwise_init
struct RunRequest(Copyable, Movable, Equatable, Writable):
    """One launch: `RunInstances` for a single instance."""

    # The machine image.
    var image: ImageId
    # The instance type.
    var instance_type: InstanceType
    # The availability zone.
    var zone: Zone
    # How the instance is bought.
    var purchase: LaunchPurchase
    # What the machine reads at boot.
    var user_data: UserData
    # The tags the instance is created with.
    var tags: List[Tag]
    # The token that makes a repeat of the call the same launch.
    var client_token: ClientToken

    def __eq__(self, other: Self) -> Bool:
        return (
            self.image == other.image
            and self.instance_type == other.instance_type
            and self.zone == other.zone
            and self.purchase == other.purchase
            and self.user_data == other.user_data
            and _tags_equal(self.tags, other.tags)
            and self.client_token == other.client_token
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the request; the user data as its size only."""
        writer.write(
            "RunRequest { image: ", self.image, ", instance_type: ", self.instance_type, ", zone: ", self.zone,
            ", purchase: ", self.purchase, ", user_data: ", self.user_data, ", tags: [",
        )
        for i in range(len(self.tags)):
            if i > 0:
                writer.write(", ")
            writer.write(self.tags[i])
        writer.write("], client_token: ", self.client_token, " }")


struct DescribeFilter(Copyable, Movable, Equatable):
    """Which instances `DescribeInstances` is asked for: those that carry
    every one of some tags (`tag:<key>=<value>` filters), or some instances by
    id (the cloud answers an error when it knows none of them)."""

    # Whether this is by ids.
    var by_ids: Bool
    # The tags, for `Tags`.
    var tags: List[Tag]
    # The ids, for `Ids`.
    var ids: List[InstanceId]

    def __init__(out self, by_ids: Bool, var tags: List[Tag], var ids: List[InstanceId]):
        self.by_ids = by_ids
        self.tags = tags^
        self.ids = ids^

    @staticmethod
    def Tags(var tags: List[Tag]) -> Self:
        """The instances that carry every one of `tags`."""
        return Self(False, tags^, List[InstanceId]())

    @staticmethod
    def Ids(var ids: List[InstanceId]) -> Self:
        """These instances, by id."""
        return Self(True, List[Tag](), ids^)

    def __eq__(self, other: Self) -> Bool:
        if self.by_ids != other.by_ids:
            return False
        if self.by_ids:
            if len(self.ids) != len(other.ids):
                return False
            for i in range(len(self.ids)):
                if self.ids[i] != other.ids[i]:
                    return False
            return True
        return _tags_equal(self.tags, other.tags)

    def __ne__(self, other: Self) -> Bool:
        return not self == other
