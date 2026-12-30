# =============================================================================
# config.mojo: how the provider is allowed to spend. Every default is the safe
# one.
#
# The port of `config.rs` of the Rust crate js-provider-lambdalabs.
#
# What differs from the Rust crate: each builder returns a changed copy and
# leaves the configuration it was called on as it was; durations are
# milliseconds; `max_machines` is an `Int` that must be above 0 (the Rust type
# is `NonZeroUsize`), and 0 is `ConfigError.MaxMachines`.
# =============================================================================

from js_elastic import SchedulerId

comptime DEFAULT_SCRATCH_GIB: UInt32 = 200
"""The scratch file system's size when the configuration gives none, in GiB.
Lambda's smaller GPU instances have a 512 GiB disk: 200 GiB for job scratch
leaves the rest for the system, the container images and the agent's state."""

comptime MIN_SCRATCH_GIB: UInt32 = 10
"""The smallest scratch file system, in GiB."""

comptime MAX_SCRATCH_GIB: UInt32 = 4096
"""The largest scratch file system, in GiB."""


@fieldwise_init
struct Mode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether launches are sent."""

    var _v: Int

    # A launch is built and logged and not sent.
    comptime DryRun = Mode(_v=0)
    # A launch is sent, if the provider is also enabled.
    comptime Live = Mode(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        writer.write("DryRun" if self._v == 0 else "Live")


struct ConfigError(Copyable, Movable, Equatable, Writable):
    """Why a configuration was refused. `kind` is one of `SSH_KEY`,
    `SCRATCH_SIZE`, `REGION` and `MAX_MACHINES`; `gib` is the size asked for
    (`SCRATCH_SIZE`). Written as the sentence of the rule."""

    # The kind of refusal.
    var kind: Int
    # The size asked for, in GiB (`SCRATCH_SIZE`).
    var gib: UInt32

    # The ssh key name is empty, longer than 64 characters or not printable
    # ASCII.
    comptime SSH_KEY: Int = 0
    # The scratch size is outside `MIN_SCRATCH_GIB` to `MAX_SCRATCH_GIB`.
    comptime SCRATCH_SIZE: Int = 1
    # A region is not a region code: 1 to 64 lower case letters, digits or `-`.
    comptime REGION: Int = 2
    # The cap on machines is not above 0.
    comptime MAX_MACHINES: Int = 3

    def __init__(out self, kind: Int, gib: UInt32):
        self.kind = kind
        self.gib = gib

    @staticmethod
    def SshKey() -> Self:
        """The ssh key name is not a key name."""
        return Self(Self.SSH_KEY, 0)

    @staticmethod
    def ScratchSize(gib: UInt32) -> Self:
        """The scratch size `gib` is out of bounds."""
        return Self(Self.SCRATCH_SIZE, gib)

    @staticmethod
    def Region() -> Self:
        """A region is not a region code."""
        return Self(Self.REGION, 0)

    @staticmethod
    def MaxMachines() -> Self:
        """The cap on machines is 0 or less."""
        return Self(Self.MAX_MACHINES, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.gib == other.gib

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the rule."""
        if self.kind == Self.SSH_KEY:
            writer.write("the ssh key name must be 1 to 64 printable ASCII characters")
        elif self.kind == Self.SCRATCH_SIZE:
            writer.write(
                "the scratch size must be ", MIN_SCRATCH_GIB, " to ", MAX_SCRATCH_GIB, " GiB, not ", self.gib
            )
        elif self.kind == Self.REGION:
            writer.write("a region is 1 to 64 lower case letters, digits or '-'")
        else:
            writer.write("max_machines must be above 0")


struct ElasticConfig(Copyable, Movable):
    """The settings of a provider. Launches happen only when it is enabled
    (`enable`) and live (`live`); it starts disabled and in dry-run mode."""

    # The scheduler.
    var scheduler: SchedulerId
    # The name of the account's ssh key to put on what is launched; none lets
    # the provider settle on one.
    var ssh_key: Optional[String]
    # The size of the scratch file system, in GiB.
    var scratch_size_gib: UInt32
    # The regions offered and launched into; none is every region.
    var region_codes: Optional[List[String]]
    # The most machines the provider holds, counting the ones it cannot place and
    # the launches it has no answer for.
    var max_machines: Int
    # Whether the provider acts at all.
    var enabled: Bool
    # Whether launches are sent.
    var mode: Mode
    # The least time between two launches, in milliseconds.
    var interval_ms: UInt64
    # How long a launch that got no answer counts toward `max_machines` while
    # no list shows it, in milliseconds.
    var hold_ms: UInt64

    def __init__(out self, var scheduler: SchedulerId, var ssh_key: Optional[String], max_machines: Int):
        self.scheduler = scheduler^
        self.ssh_key = ssh_key^
        self.scratch_size_gib = DEFAULT_SCRATCH_GIB
        self.region_codes = Optional[List[String]]()
        self.max_machines = max_machines
        self.enabled = False
        self.mode = Mode.DryRun
        # The API allows one launch per 12 seconds.
        self.interval_ms = 12000
        self.hold_ms = 600000

    @staticmethod
    def new(var scheduler: SchedulerId, ssh_key: String, max_machines: Int) raises ConfigError -> Self:
        """A configuration for the scheduler `scheduler`, which puts the
        account's ssh key `ssh_key` on what it launches and never holds more
        than `max_machines` machines, counting the ones it cannot place and the
        launches it has no answer for. Raises `ConfigError` when `ssh_key` is
        not a key name or `max_machines` is not above 0."""
        var n = ssh_key.byte_length()
        var named = n >= 1 and n <= 64
        for b in ssh_key.as_bytes():
            if b < 0x21 or b > 0x7E:
                named = False
        if not named:
            raise ConfigError.SshKey()
        if max_machines < 1:
            raise ConfigError.MaxMachines()
        return Self(scheduler^, Optional[String](ssh_key), max_machines)

    @staticmethod
    def with_account_key(var scheduler: SchedulerId, max_machines: Int) raises ConfigError -> Self:
        """A configuration as `new` with no ssh key named. Lambda takes exactly
        one key name at launch and the key is never used to log in (the
        firewall lets nothing in), so the provider settles on one itself: the
        account's key named `js-<scheduler>` if it is there, else the account's
        only key, else (an account with no key) a key it has the API make under
        that name and keeps neither half of. An account with several keys and
        none of that name is refused until one is named with `new`. Making a key
        writes to the account, and happens at the first live launch, never in a
        dry run."""
        if max_machines < 1:
            raise ConfigError.MaxMachines()
        return Self(scheduler^, Optional[String](), max_machines)

    def scratch_gib(self, gib: UInt32) raises ConfigError -> Self:
        """A copy with the size of the scratch file system the host is prepared
        with, in GiB (`DEFAULT_SCRATCH_GIB` by default). Raises
        `ConfigError.ScratchSize` outside `MIN_SCRATCH_GIB` to
        `MAX_SCRATCH_GIB`."""
        if gib < MIN_SCRATCH_GIB or gib > MAX_SCRATCH_GIB:
            raise ConfigError.ScratchSize(gib)
        var out = self.copy()
        out.scratch_size_gib = gib
        return out^

    def regions(self, codes: List[String]) raises ConfigError -> Self:
        """A copy that offers and launches into these regions only (every
        region by default). Raises `ConfigError.Region` when `codes` is empty or
        one is not a region code."""
        if len(codes) == 0:
            raise ConfigError.Region()
        for code in codes:
            var n = code.byte_length()
            if n < 1 or n > 64:
                raise ConfigError.Region()
            for b in code.as_bytes():
                if not ((b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39) or b == 0x2D):
                    raise ConfigError.Region()
        var out = self.copy()
        out.region_codes = Optional[List[String]](codes.copy())
        return out^

    def enable(self) -> Self:
        """A copy that is enabled. Without this every acquire is refused."""
        var out = self.copy()
        out.enabled = True
        return out^

    def live(self) -> Self:
        """A copy that sends launches. Without this a launch is built and
        logged and refused."""
        var out = self.copy()
        out.mode = Mode.Live
        return out^

    def launch_interval_ms(self, ms: UInt64) -> Self:
        """A copy with the least time between two launches (12 seconds by
        default, the API's limit)."""
        var out = self.copy()
        out.interval_ms = ms
        return out^

    def unknown_hold_ms(self, ms: UInt64) -> Self:
        """A copy with how long a launch that got no answer counts toward
        `max_machines` while no list shows it (600 seconds by default). After
        that a list is trusted to show it. This is the provider's own cap
        guard, separate from the `unknown_hold` of the scaler's settings."""
        var out = self.copy()
        out.hold_ms = ms
        return out^
