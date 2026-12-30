# =============================================================================
# view.mojo: what the watcher may know of a cloud: reads only.
#
# The port of crates/js-watch/src/view.rs. The trait below has the three calls
# of a cloud that can be read and no call that makes, changes or ends anything,
# so a watcher built from it can only count and report. `LambdaView` is Lambda
# over the provider's read-only `Reader`.
# =============================================================================

from js_elastic import HostStatus
from js_provider_lambdalabs import LambdaRead, Reader, Tagged


@fieldwise_init
struct ViewError(Copyable, Movable, Equatable, Writable):
    """A cloud could not be read."""

    var message: String
    """The words."""

    def __eq__(self, other: Self) -> Bool:
        """Whether the words are equal."""
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the words differ."""
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the words."""
        writer.write(self.message)


@fieldwise_init
struct Seen(Copyable, Movable, Equatable):
    """An instance of the scheduler that the cloud lists, still running or
    booting."""

    var id: String
    """The cloud's id for it."""
    var name: Optional[String]
    """The name it carries, when it has one."""
    var region: String
    """The region or zone it runs in."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same instance."""
        if self.id != other.id or self.region != other.region:
            return False
        if self.name and other.name:
            return self.name.value() == other.name.value()
        return (not self.name) and (not other.name)

    def __ne__(self, other: Self) -> Bool:
        """Whether the instances differ."""
        return not (self == other)


struct StrayKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What kind of leftover a `Stray` is. Every kind bills while it exists."""

    var _v: Int

    def __init__(out self, *, _v: Int):
        self._v = _v

    comptime Instance = StrayKind(_v=0)
    """An instance with some of the scheduler's marks, not all."""
    comptime Volume = StrayKind(_v=1)
    """A block volume."""
    comptime NetworkInterface = StrayKind(_v=2)
    """A network interface."""
    comptime Address = StrayKind(_v=3)
    """A public address."""
    comptime FileSystem = StrayKind(_v=4)
    """A file system (Lambda's persistent file systems bill after the instance
    is gone)."""
    comptime Disk = StrayKind(_v=5)
    """A disk."""
    comptime QueuedResource = StrayKind(_v=6)
    """A queued resource."""

    @staticmethod
    def all() -> List[StrayKind]:
        """Every kind, in the order above."""
        var kinds = List[StrayKind]()
        for i in range(7):
            kinds.append(StrayKind(_v=i))
        return kinds^

    def as_str(self) -> String:
        """The word that names the kind in keys and texts."""
        var words: List[String] = [
            "instance",
            "volume",
            "network-interface",
            "address",
            "file-system",
            "disk",
            "queued-resource",
        ]
        return words[self._v].copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same kind."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether the kinds differ."""
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the word of the kind."""
        writer.write(self.as_str())


@fieldwise_init
struct Stray(Copyable, Movable, Equatable):
    """A leftover that carries the scheduler's marks and is not an instance
    the server runs."""

    var kind: StrayKind
    """What it is."""
    var id: String
    """The cloud's id for it."""
    var region: String
    """The region or zone it is in."""
    var cents_per_hour: Optional[UInt64]
    """What it costs per hour in US cents, when the cloud says."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same leftover."""
        if self.kind != other.kind or self.id != other.id or self.region != other.region:
            return False
        if self.cents_per_hour and other.cents_per_hour:
            return self.cents_per_hour.value() == other.cents_per_hour.value()
        return (not self.cents_per_hour) and (not other.cents_per_hour)

    def __ne__(self, other: Self) -> Bool:
        """Whether the leftovers differ."""
        return not (self == other)


trait CloudView(Movable, Deinitable):
    """A cloud as the watcher sees it. Every call reads."""

    def cloud(self) -> String:
        """The cloud's name, such as `lambda`."""
        ...

    def instances(self) raises ViewError -> List[Seen]:
        """The scheduler's instances that run or boot now, in every region it
        may launch in. Raises `ViewError` when the list cannot be had whole:
        an error is never an empty list."""
        ...

    def strays(self) raises ViewError -> List[Stray]:
        """The leftovers of the scheduler besides its running instances:
        instances with partial marks, and the kinds of `StrayKind` a cloud
        lists. Counted and reported, never released. Raises `ViewError` when
        they cannot be listed whole."""
        ...


struct LambdaView[R: LambdaRead](CloudView, Movable):
    """Lambda, over the read-only `Reader`. Lambda's persistent file systems
    are not modelled by the client yet, so its leftovers are the instances with
    partial marks."""

    var _reader: Reader[Self.R]

    def __init__(out self, var reader: Reader[Self.R]):
        """A view over `reader`."""
        self._reader = reader^

    def cloud(self) -> String:
        """`lambda`."""
        return "lambda"

    def instances(self) raises ViewError -> List[Seen]:
        """The instances of the scheduler that run or boot, in the order the
        account lists them, those being terminated left out."""
        var tagged: Tagged
        try:
            tagged = self._reader.tagged()
        except e:
            raise ViewError(String(e))
        var seen = List[Seen]()
        for ref held in tagged.ours:
            if held.status == HostStatus.Terminating():
                continue
            var region = held.zone.value().copy() if held.zone else String()
            seen.append(Seen(held.id.as_str(), held.name.copy(), region^))
        return seen^

    def strays(self) raises ViewError -> List[Stray]:
        """The instances with some of the scheduler's marks and not all, each
        priced by its type when the catalogue can be read: a price is a
        nicety, and a leftover is reported without one."""
        var tagged: Tagged
        try:
            tagged = self._reader.tagged()
        except e:
            raise ViewError(String(e))
        var prices = Dict[String, UInt64]()
        try:
            prices = self._reader.prices()
        except:
            pass
        var strays = List[Stray]()
        for ref held in tagged.suspects:
            var price = Optional[UInt64]()
            var found = prices.get(held.offer)
            if found:
                price = Optional[UInt64](found.value())
            var region = held.zone.value().copy() if held.zone else String()
            strays.append(Stray(StrayKind.Instance, held.id.as_str(), region^, price))
        return strays^
