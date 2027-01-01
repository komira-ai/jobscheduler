# =============================================================================
# kinds.mojo: the registry of kinds: the provider kinds a `[[pool]]` of the
# configuration file may name, compiled into the server.
#
# The port of crates/js-lease-server/src/kinds.rs. The server reads a pool's
# `provider.kind`, removes it, and hands the rest of the table to the kind's
# constructor. It never looks inside: each constructor owns the fields of its
# kind, refuses the ones it does not know, and reads the secret files through
# `BuildCtx.files`. A constructor makes no network call; what only the network can
# say is the business of the checks of a running server.
#
# What differs from the Rust crate: a constructor is not a function value, so the
# three standard kinds (`ec2`, `gce`, `lambdalabs`) are built by name in `build`,
# and a kind a test adds with `with_kind` holds the `ElasticBuilt` it answers. The
# provider is an `AnyProvider` of the three real providers over a clock of the
# server's. `SecretFiles` is `js_config.secret.SecretFiles`; the pool's `launch` is
# `js_scaler.LaunchMode`. The Compute Engine provider says what it passes over to
# a silent log: the server has no log of its own for it.
# =============================================================================

from clock import Clock
from toml import TomlValue

from js_config.secret import SecretFiles
from js_elastic import SchedulerId
from js_provider_ec2 import AwsIdentityVerifier, Ec2Provider, RealEc2
from js_provider_ec2.kind import Context as Ec2Context, build as ec2_build
from js_provider_gce import GceLog, GceProvider, GoogleIdentityVerifier, HttpGce
from js_provider_gce.kind import Context as GceContext, build as gce_build
from js_provider_lambdalabs import HttpApi, LambdaProvider
from js_provider_lambdalabs.kind import (
    Context as LambdaContext,
    SecretFiles as LambdaFiles,
    build as lambda_build,
)
from js_scaler import LaunchMode
from js_types import AcceleratorNeed, ExecMode, Model, ResourceClass

from .any_provider import AnyProvider
from .journal import debug_text

comptime _NS_PER_MS: UInt64 = 1_000_000


struct KindError(Copyable, Movable, Equatable, Writable):
    """A table that a constructor refused: the field at fault, relative to the
    provider table, and why. The reason holds nothing the table said, and no
    secret."""

    # The field at fault, such as `api_key_file`, or `kind`.
    var field: String
    # What is wrong with it.
    var reason: String

    def __init__(out self, var field: String, var reason: String):
        self.field = field^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<field>: <reason>`."""
        writer.write(self.field, ": ", self.reason)


struct BuildCtx[F: SecretFiles & Copyable & Deinitable, C: Clock & Copyable](Copyable, Movable):
    """What a constructor may use besides its table."""

    # The name of the pool being built.
    var pool: String
    # The class the pool serves.
    var class_: ResourceClass
    # The server's clock.
    var clock: Self.C
    # How the constructor reads a secret file.
    var files: Self.F
    # The scheduler's id, which marks what the pool's machines are launched as.
    var scheduler: SchedulerId
    # The pool's `max_instances`, or 0 when the file gave none (the pool is
    # refused for it after the kind is built). A kind may use it as its own
    # backstop.
    var max_instances: UInt64
    # Whether the pool launches. A kind with a second lock of its own sets it
    # from this.
    var launch: LaunchMode

    def __init__(
        out self,
        *,
        var pool: String,
        var class_: ResourceClass,
        var clock: Self.C,
        var files: Self.F,
        var scheduler: SchedulerId,
        max_instances: UInt64,
        launch: LaunchMode,
    ):
        self.pool = pool^
        self.class_ = class_^
        self.clock = clock^
        self.files = files^
        self.scheduler = scheduler^
        self.max_instances = max_instances
        self.launch = launch

    def _max_machines(self) -> Int:
        """`max_instances` as the room a provider is given: at least one."""
        if self.max_instances == 0:
            return 1
        if self.max_instances > UInt64(Int.MAX):
            return Int.MAX
        return Int(self.max_instances)


struct Floor(Copyable, Movable):
    """The least a host of an elastic pool brings, as far as the kind knows it
    offline: the fewest GPUs over the sizes the pool may launch, and their class.
    The registry books a host at what it reports and refuses a hello whose GPUs
    are of another class; it refuses none for reporting fewer. Real capacity is
    what the agent reports."""

    # The fewest GPUs of any size.
    var gpus: UInt64
    # The class of those GPUs; set exactly when `gpus` is above zero.
    var gpu_class: Optional[Model]

    def __init__(out self, *, gpus: UInt64, var gpu_class: Optional[Model]):
        self.gpus = gpus
        self.gpu_class = gpu_class^

    def need(self) -> Optional[AcceleratorNeed]:
        """The accelerators a demand at the floor asks for: its GPUs of its
        class; none when the floor has no class."""
        if not self.gpu_class:
            return Optional[AcceleratorNeed]()
        var need = AcceleratorNeed.default()
        need.model = self.gpu_class.copy()
        need.count = UInt32.MAX if self.gpus > UInt64(UInt32.MAX) else UInt32(self.gpus)
        return Optional[AcceleratorNeed](need^)


struct ProviderClock[C: Clock & Copyable](Clock, Copyable, Movable):
    """The Lambda provider's clock over the server's: the whole milliseconds the
    server's clock reads, in nanoseconds."""

    var _server: Self.C

    def __init__(out self, var server: Self.C):
        self._server = server^

    def now_ns(self) -> UInt64:
        return self._server.now_ns() // _NS_PER_MS * _NS_PER_MS


struct Ec2Clock[C: Clock & Copyable](Clock, Copyable, Movable):
    """The EC2 provider's clock over the server's: the whole milliseconds the
    server's clock reads, in nanoseconds."""

    var _server: Self.C

    def __init__(out self, var server: Self.C):
        self._server = server^

    def now_ns(self) -> UInt64:
        return self._server.now_ns() // _NS_PER_MS * _NS_PER_MS


struct GceClock[C: Clock & Copyable](Clock, Copyable, Movable):
    """The Compute Engine provider's clock over the server's: the whole
    milliseconds the server's clock reads, in nanoseconds."""

    var _server: Self.C

    def __init__(out self, var server: Self.C):
        self._server = server^

    def now_ns(self) -> UInt64:
        return self._server.now_ns() // _NS_PER_MS * _NS_PER_MS


comptime KindProvider[C: Clock & Copyable] = AnyProvider[
    LambdaProvider[HttpApi, ProviderClock[C]],
    Ec2Provider[RealEc2, Ec2Clock[C], AwsIdentityVerifier],
    GceProvider[HttpGce, GceClock[C], GoogleIdentityVerifier],
]
"""The provider a kind builds, over the server's clock `C`."""


struct ElasticBuilt[C: Clock & Copyable](Copyable, Movable):
    """An elastic provider and what the server learns of it offline."""

    # The provider.
    var provider: KindProvider[Self.C]
    # The pool floor its sizes give.
    var floor: Floor
    # The execution modes its hosts can run jobs in. A pool whose `exec` is not
    # among them is refused at start.
    var exec: List[ExecMode]
    # Whether an idle host of this kind costs money by the hour even though the
    # floor reports no GPU, as when a catalog mixes sizes with and without
    # accelerators. The pool is then held to the lifetime bounds a pool with
    # accelerators is.
    var idle_costs: Bool

    def __init__(
        out self,
        *,
        var provider: KindProvider[Self.C],
        var floor: Floor,
        var exec: List[ExecMode],
        idle_costs: Bool,
    ):
        self.provider = provider^
        self.floor = floor^
        self.exec = exec^
        self.idle_costs = idle_costs


struct PlatformKind(ImplicitlyCopyable, Copyable, Movable):
    """A kind of container platform a `[[platform]]` table may name, and whether
    its jobs run on hosts of ours. Only `default` is built; the kinds that run
    jobs with no host of ours are refused as not built."""

    var _name: StaticString
    var _hosts: Bool

    # `default`: hosts of ours, from its ordered machine providers.
    comptime DEFAULT = PlatformKind(_name="default", _hosts=True)

    def __init__(out self, *, _name: StaticString, _hosts: Bool):
        self._name = _name
        self._hosts = _hosts

    @staticmethod
    def hostless(name: StaticString) -> Self:
        """A kind called `name` whose jobs run with no host of ours. None is
        built into the server; a test registers one to reach the checks of a
        pool that names only hostless platforms."""
        return Self(_name=name, _hosts=False)

    def name(self) -> StaticString:
        """The name a `[[platform]]` table's `kind` spells it with."""
        return self._name

    def has_hosts(self) -> Bool:
        """Whether the platform's jobs run on hosts of ours, so that the keys of
        a pool that describe hosts (`max_machines`, the queue settings, ...)
        apply."""
        return self._hosts


struct _Entry[C: Clock & Copyable](Copyable, Movable):
    """One provider kind: its name, and either the standard constructor it is
    built by (0 `lambdalabs`, 1 `ec2`, 2 `gce`) or the `ElasticBuilt` it
    answers."""

    var name: String
    var standard: Int
    var built: Optional[ElasticBuilt[Self.C]]

    def __init__(out self, var name: String, standard: Int, var built: Optional[ElasticBuilt[Self.C]]):
        self.name = name^
        self.standard = standard
        self.built = built^


struct Kinds[C: Clock & Copyable](Copyable, Movable):
    """The kinds the server knows, by name: the provider kinds of a pool's
    `provider` and the kinds of a `[[platform]]`."""

    var _kinds: List[_Entry[Self.C]]
    var _platforms: List[PlatformKind]

    def __init__(out self):
        """No kind."""
        self._kinds = List[_Entry[Self.C]]()
        self._platforms = List[PlatformKind]()

    @staticmethod
    def standard() -> Self:
        """The kinds compiled into the server: provider kinds `lambdalabs`,
        `ec2` and `gce`, and platform kind `default`. The provider kind `static`
        of the removed agentless hosts-file pool is refused by the file reader
        with the migration."""
        var kinds = Self()
        kinds._put(_Entry[Self.C](String("lambdalabs"), 0, None))
        kinds._put(_Entry[Self.C](String("ec2"), 1, None))
        kinds._put(_Entry[Self.C](String("gce"), 2, None))
        return kinds^.with_platform(PlatformKind.DEFAULT.copy())

    def _put(mut self, var entry: _Entry[Self.C]):
        """Adds `entry`, in the order of the names, in place of the one of its
        name."""
        var place = len(self._kinds)
        for i in range(len(self._kinds)):
            if self._kinds[i].name == entry.name:
                self._kinds[i] = entry^
                return
            if entry.name < self._kinds[i].name:
                place = i
                break
        self._kinds.insert(place, entry^)

    def with_kind(var self, name: String, var built: ElasticBuilt[Self.C]) -> Self:
        """These kinds and `name`, which builds `built` for any table; a kind of
        the name already there is replaced."""
        self._put(_Entry[Self.C](name.copy(), -1, Optional[ElasticBuilt[Self.C]](built^)))
        return self^

    def with_platform(var self, var kind: PlatformKind) -> Self:
        """These kinds and the platform kind `kind`, in place of the one of its
        name."""
        var place = len(self._platforms)
        for i in range(len(self._platforms)):
            if self._platforms[i].name() == kind.name():
                self._platforms[i] = kind^
                return self^
            if kind.name() < self._platforms[i].name():
                place = i
                break
        self._platforms.insert(place, kind^)
        return self^

    def platform(self, name: String) -> Optional[PlatformKind]:
        """The platform kind called `name`, when it is one."""
        for ref each in self._platforms:
            if each.name() == name:
                return Optional[PlatformKind](each.copy())
        return Optional[PlatformKind]()

    def platform_names(self) -> List[String]:
        """The names of the platform kinds, in order."""
        var names = List[String]()
        for ref each in self._platforms:
            names.append(String(each.name()))
        return names^

    def has(self, name: String) -> Bool:
        """Whether a provider kind called `name` is compiled in."""
        for ref each in self._kinds:
            if each.name == name:
                return True
        return False

    def names(self) -> List[String]:
        """The names of the provider kinds, in order."""
        var names = List[String]()
        for ref each in self._kinds:
            names.append(each.name.copy())
        return names^

    def build[
        F: SecretFiles & Copyable & Deinitable
    ](
        self, kind: String, table: TomlValue, ctx: BuildCtx[F, Self.C]
    ) raises KindError -> ElasticBuilt[Self.C]:
        """Builds the kind `kind` from `table`.

        Raises `KindError` on field `kind` when `kind` is not one of `names`,
        else the constructor's."""
        for ref each in self._kinds:
            if each.name != kind:
                continue
            if each.built:
                return each.built.value().copy()
            if each.standard == 0:
                return _lambdalabs_kind(table, ctx)
            if each.standard == 1:
                return _ec2_kind(table, ctx)
            return _gce_kind(table, ctx)
        var known = String("")
        var names = self.names()
        for i in range(len(names)):
            if i > 0:
                known += ", "
            known += names[i]
        raise KindError(
            String("kind"), debug_text(kind) + " is not a kind; known: " + known
        )


struct _Reader[F: SecretFiles & Copyable & Deinitable](LambdaFiles, Movable):
    """The server's reader of secret files, as the Lambda kind asks for it."""

    var _files: Self.F

    def __init__(out self, var files: Self.F):
        self._files = files^

    def read(self, path: String) raises -> List[UInt8]:
        try:
            return self._files.read_private(path)
        except refused:
            raise Error(refused.reason)


def _lambdalabs_kind[
    F: SecretFiles & Copyable & Deinitable, C: Clock & Copyable
](table: TomlValue, ctx: BuildCtx[F, C]) raises KindError -> ElasticBuilt[C]:
    """The `lambdalabs` kind: `js_provider_lambdalabs.kind.build` over the
    pool's table. The provider is built disabled and in dry-run unless the pool's
    `launch` is `live`; the hosts it launches run containers."""
    try:
        var built = lambda_build(
            table,
            LambdaContext(
                scheduler=ctx.scheduler.copy(),
                max_machines=ctx._max_machines(),
                live=ctx.launch == LaunchMode.Live,
                clock=ProviderClock[C](ctx.clock.copy()),
                files=_Reader[F](ctx.files.copy()),
            ),
        )
        return ElasticBuilt[C](
            provider=KindProvider[C].lambdalabs(built.provider.copy()),
            floor=Floor(gpus=built.gpus, gpu_class=Optional[Model](built.gpu_class.copy())),
            exec=[ExecMode.Container],
            idle_costs=False,
        )
    except refused:
        raise KindError(refused.field.copy(), refused.reason.copy())


def _ec2_kind[
    F: SecretFiles & Copyable & Deinitable, C: Clock & Copyable
](table: TomlValue, ctx: BuildCtx[F, C]) raises KindError -> ElasticBuilt[C]:
    """The `ec2` kind: `js_provider_ec2.kind.build` over the pool's table. The
    provider is built disabled and in dry-run unless the pool's `launch` is
    `live`; the hosts it launches run containers, and the kind promises no GPU, so
    its floor is zero; but its catalog has GPU sizes and EC2 has no run-duration
    limit, so `idle_costs` holds the pool to the lifetime keys."""
    try:
        var built = ec2_build(
            table,
            Ec2Context(
                scheduler=ctx.scheduler.copy(),
                max_machines=ctx._max_machines(),
                live=ctx.launch == LaunchMode.Live,
                clock=Ec2Clock[C](ctx.clock.copy()),
            ),
        )
        return ElasticBuilt[C](
            provider=KindProvider[C].ec2(built.provider.copy()),
            floor=Floor(gpus=0, gpu_class=Optional[Model]()),
            exec=[ExecMode.Container],
            idle_costs=True,
        )
    except refused:
        raise KindError(refused.field.copy(), refused.reason.copy())


def _gce_kind[
    F: SecretFiles & Copyable & Deinitable, C: Clock & Copyable
](table: TomlValue, ctx: BuildCtx[F, C]) raises KindError -> ElasticBuilt[C]:
    """The `gce` kind: `js_provider_gce.kind.build` over the pool's table. The
    provider is built disabled and in dry-run unless the pool's `launch` is
    `live`; the hosts it launches run containers, and the kind promises no GPU, so
    its floor is zero; but its catalog has GPU sizes, so `idle_costs` holds the
    pool to the lifetime keys, as an `ec2` pool is."""
    try:
        var built = gce_build(
            table,
            GceContext(
                scheduler=ctx.scheduler.copy(),
                max_machines=ctx._max_machines(),
                live=ctx.launch == LaunchMode.Live,
                clock=GceClock[C](ctx.clock.copy()),
                log=GceLog.silent(),
            ),
        )
        return ElasticBuilt[C](
            provider=KindProvider[C].gce(built.provider.copy()),
            floor=Floor(gpus=0, gpu_class=Optional[Model]()),
            exec=[ExecMode.Container],
            idle_costs=True,
        )
    except refused:
        raise KindError(refused.field.copy(), refused.reason.copy())
