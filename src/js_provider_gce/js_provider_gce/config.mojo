# =============================================================================
# config.mojo: how the provider is allowed to spend. Every default is the safe
# one.
#
# The port of `config.rs` of the Rust crate js-provider-gce. The builder
# methods return a changed copy and leave the configuration they are called on
# as it was (the Rust ones consume it). `max_machines` is an `Int` of at least
# 1 (Rust's `NonZeroUsize`), the unknown-insert hold is whole milliseconds, and
# the allow-list is a sorted list without repeats (Rust's `BTreeSet`).
# =============================================================================

from js_elastic import SchedulerId

from .launch import ImagePath, NetworkInterface
from .model import MachineTypeName, Project

# How long an insert that got no answer counts toward `max_machines` while no
# list shows it, by default: ten minutes.
comptime DEFAULT_HOLD_MS: UInt64 = 600_000


@fieldwise_init
struct Mode(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Whether inserts are sent."""

    var _v: UInt8

    # An insert is built and logged and not sent.
    comptime DryRun = Mode(_v=0)
    # An insert is sent, if the provider is also enabled.
    comptime Live = Mode(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a configuration was refused: no machine image is named. Written in
    the words of the `images` key."""

    def __init__(out self):
        pass

    @staticmethod
    def NoImage() -> Self:
        """No machine image is named."""
        return Self()

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence that names the key."""
        writer.write("images: must name an image for arm64 or x86_64")


struct Images(Copyable, Movable, Equatable):
    """The machine image to boot for each architecture. An architecture with
    no image is one the provider does not launch: an acquire of it is
    refused."""

    var _arm64: Optional[ImagePath]
    var _x86_64: Optional[ImagePath]

    def __init__(out self, *, _checked_arm64: Optional[ImagePath], _checked_x86_64: Optional[ImagePath]):
        self._arm64 = _checked_arm64.copy()
        self._x86_64 = _checked_x86_64.copy()

    @staticmethod
    def new(arm64: Optional[ImagePath], x86_64: Optional[ImagePath]) raises ConfigError -> Self:
        """The images for `arm64` and `x86_64` machines. Raises
        `ConfigError.NoImage` when both are absent."""
        if not arm64 and not x86_64:
            raise ConfigError.NoImage()
        return Self(_checked_arm64=arm64, _checked_x86_64=x86_64)

    def get(self, arch: String) -> Optional[ImagePath]:
        """The image for the architecture `arch`, as an offer spells it:
        `arm64` or `x86_64`. Nothing for any other text, and for an
        architecture with no image."""
        if arch == "arm64":
            return self._arm64.copy()
        if arch == "x86_64":
            return self._x86_64.copy()
        return Optional[ImagePath]()

    def __eq__(self, other: Self) -> Bool:
        return _image_eq(self._arm64, other._arm64) and _image_eq(self._x86_64, other._x86_64)

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _image_eq(a: Optional[ImagePath], b: Optional[ImagePath]) -> Bool:
    """Whether two optional images are both absent or both present and
    equal."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


struct GceConfig(Copyable, Movable):
    """The settings of a provider. Inserts happen only when it is enabled
    (`enable`) and live (`live`); it starts disabled and in dry-run mode."""

    # The scheduler that owns what the provider launches.
    var scheduler: SchedulerId
    # The project instances are inserted into.
    var project: Project
    # The machine image of each architecture.
    var images: Images
    # The network every instance is attached to.
    var network: NetworkInterface
    # The most machines the provider holds, counting the ones it cannot place
    # and the inserts it has no answer for; at least 1.
    var max_machines: Int
    # Whether the provider accepts an acquire at all.
    var enabled: Bool
    # Whether inserts are sent.
    var mode: Mode
    # How long, in milliseconds, an insert that got no answer counts toward
    # `max_machines` while no list shows it.
    var hold_ms: UInt64
    # The machine types launches are limited to, sorted and without repeats;
    # absent for any type.
    var allow_list: Optional[List[MachineTypeName]]

    def __init__(
        out self,
        var scheduler: SchedulerId,
        var project: Project,
        var images: Images,
        var network: NetworkInterface,
        max_machines: Int,
    ):
        self.scheduler = scheduler^
        self.project = project^
        self.images = images^
        self.network = network^
        self.max_machines = max_machines if max_machines > 1 else 1
        self.enabled = False
        self.mode = Mode.DryRun
        self.hold_ms = DEFAULT_HOLD_MS
        self.allow_list = Optional[List[MachineTypeName]]()

    @staticmethod
    def new(
        var scheduler: SchedulerId,
        var project: Project,
        var images: Images,
        var network: NetworkInterface,
        max_machines: Int,
    ) -> Self:
        """A configuration for the scheduler `scheduler`, which inserts into
        `project` from `images`, attaches every instance to `network`, and
        never holds more than `max_machines` machines (a number below one is
        one), counting the ones it cannot place and the inserts it has no
        answer for. There is no default."""
        return Self(scheduler^, project^, images^, network^, max_machines)

    def enable(self) -> Self:
        """A copy that is enabled. Without this every acquire is refused."""
        var out = self.copy()
        out.enabled = True
        return out^

    def live(self) -> Self:
        """A copy that sends inserts. Without this an insert is built and
        logged and refused."""
        var out = self.copy()
        out.mode = Mode.Live
        return out^

    def unknown_hold_ms(self, hold_ms: UInt64) -> Self:
        """A copy with the time, in milliseconds, an insert that got no answer
        counts toward `max_machines` while no list shows it (600,000 by
        default). After that a list is trusted to show it. This is the
        provider's own cap guard, separate from the scaler's own hold, which
        settles the pool's record of the acquire."""
        var out = self.copy()
        out.hold_ms = hold_ms
        return out^

    def allowed(self, var types: List[MachineTypeName]) -> Self:
        """A copy that limits launches to these machine types (any type by
        default); the list is kept sorted and without repeats."""
        var sorted = List[MachineTypeName]()
        for t in types:
            var at = 0
            var seen = False
            while at < len(sorted) and sorted[at] < t:
                at += 1
            if at < len(sorted) and sorted[at] == t:
                seen = True
            if not seen:
                sorted.insert(at, t.copy())
        var out = self.copy()
        out.allow_list = Optional[List[MachineTypeName]](sorted^)
        return out^
