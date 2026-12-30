# =============================================================================
# config.mojo: how the provider is allowed to spend. Every default is the safe
# one.
#
# The port of `config.rs` of the Rust crate js-provider-ec2. A duration is
# whole nanoseconds, as the clock of this repository counts them.
# =============================================================================

from js_elastic import SchedulerId

from .launch import ImageId
from .model import InstanceType, Region

# How long an unknown launch holds its acquire, in nanoseconds: ten minutes.
comptime DEFAULT_UNKNOWN_HOLD_NS: UInt64 = 600_000_000_000


@fieldwise_init
struct Mode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a launch is made."""

    var _v: Int

    # Every launch is refused and nothing is sent.
    comptime DryRun = Mode(_v=0)
    # Launches are made.
    comptime Live = Mode(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the mode."""
        if self._v == 0:
            writer.write("DryRun")
        else:
            writer.write("Live")


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a configuration is refused: no architecture has an image."""

    def __init__(out self):
        pass

    @staticmethod
    def NoImage() -> Self:
        """The images name no image for `arm64` or `x86_64`."""
        return Self()

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal, naming the configuration key."""
        writer.write("images: must name an image for arm64 or x86_64")


struct Images(Copyable, Movable):
    """The machine image to launch for each architecture. At least one is
    named."""

    var _arm64: Optional[ImageId]
    var _x86_64: Optional[ImageId]

    def __init__(out self, var arm64: Optional[ImageId], var x86_64: Optional[ImageId]):
        self._arm64 = arm64^
        self._x86_64 = x86_64^

    @staticmethod
    def new(var arm64: Optional[ImageId], var x86_64: Optional[ImageId]) raises ConfigError -> Self:
        """The images. Raises `ConfigError.NoImage()` when neither is named."""
        if not arm64 and not x86_64:
            raise ConfigError.NoImage()
        return Self(arm64^, x86_64^)

    def get(self, arch: String) -> Optional[ImageId]:
        """The image for the architecture an offer spells (`arm64` or
        `x86_64`); None for any other text or an architecture with no
        image."""
        if arch == "arm64":
            return self._arm64.copy()
        if arch == "x86_64":
            return self._x86_64.copy()
        return Optional[ImageId]()


struct Ec2Config(Copyable, Movable):
    """The scheduler, the region, the images and the limits the provider
    works within. A configuration starts disabled, in dry-run mode, holding an
    unknown launch for ten minutes and allowing every type; each builder
    returns a changed copy and leaves its receiver as it was."""

    # The scheduler whose instances these are.
    var scheduler: SchedulerId
    # The region the provider works in.
    var region: Region
    # The image to launch per architecture.
    var images: Images
    # The most machines this provider holds at once (at least one).
    var max_machines: Int
    # Whether the provider may launch at all.
    var enabled: Bool
    # Whether a launch is made or only refused.
    var mode: Mode
    # How long an unknown launch holds its acquire, in nanoseconds.
    var unknown_hold_ns: UInt64
    # The instance types that may be launched, ordered by name; None: every
    # type.
    var allowed: Optional[List[InstanceType]]

    def __init__(out self, var scheduler: SchedulerId, var region: Region, var images: Images, max_machines: Int):
        self.scheduler = scheduler^
        self.region = region^
        self.images = images^
        self.max_machines = max_machines
        self.enabled = False
        self.mode = Mode.DryRun
        self.unknown_hold_ns = DEFAULT_UNKNOWN_HOLD_NS
        self.allowed = Optional[List[InstanceType]]()

    @staticmethod
    def new(var scheduler: SchedulerId, var region: Region, var images: Images, max_machines: Int) -> Self:
        """The safe configuration: disabled, in dry-run mode, holding an
        unknown launch for ten minutes, allowing every type."""
        return Self(scheduler^, region^, images^, max_machines)

    def enable(self) -> Self:
        """This configuration, enabled."""
        var out = self.copy()
        out.enabled = True
        return out^

    def live(self) -> Self:
        """This configuration, in live mode."""
        var out = self.copy()
        out.mode = Mode.Live
        return out^

    def with_unknown_hold(self, ns: UInt64) -> Self:
        """This configuration, holding an unknown launch for `ns`
        nanoseconds."""
        var out = self.copy()
        out.unknown_hold_ns = ns
        return out^

    def with_allowed(self, types: List[InstanceType]) -> Self:
        """This configuration, allowing only `types` (a type listed twice is
        kept once, and the list is ordered by name)."""
        var out = self.copy()
        var sorted = List[InstanceType]()
        for kind in types:
            var at = len(sorted)
            for i in range(len(sorted)):
                if sorted[i] >= kind:
                    at = i
                    break
            if at == len(sorted) or sorted[at] != kind:
                sorted.insert(at, kind.copy())
        out.allowed = Optional[List[InstanceType]](sorted^)
        return out^
