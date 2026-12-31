# =============================================================================
# rank.mojo: which machine provider of the Default platform a registered host
# is of, and where the platform lists that provider (design section 5.6,
# steps 3 and 4): the rank the job pass gives each open host.
#
# The port of crates/js-lease-server/src/sched/rank.rs: `STATIC`,
# `static_then`, `order_of` and `rank`.
#
# The order is the Default platform's `machine_providers`, first to last
# (`order_of`); a configuration that names no platform keeps the order the
# server always had, `static` first and then the pool's launched hosts
# (`static_then`). A host's provider comes from its binding alone (`rank`): a
# host whose binding names no instance is of the `static` provider, and one
# whose binding names an instance (its hello carried the `instance` of the
# machine that was launched) is of the pool's launching providers. A binding
# does not say which launching provider launched its machine, so a pool that
# launches with several ranks every launched host at the place of the first of
# them the platform lists; the engine's score decides among them. Nothing here
# reads a host's name, its address, the provider text its instance carries or
# a catalog. Pure: no I/O, no clock.
#
# Differences from the Rust code:
# - Rust reads the server's resolved configuration file (`Resolved`). The Mojo
#   port reads the part of it the order is made from, as `RankConfig`: the
#   pools and the platforms each names, the declared platforms (with whether
#   their jobs run on hosts of ours, `PlatformKind::has_hosts`, and their
#   machine providers) and the declared machine providers (with whether each
#   launches machines, `ResolvedMachineProvider::launches`). Whoever resolves
#   a configuration builds it.
# - `STATIC` is the function `static_provider`.
# - `rank` answers a `js_sched.provider_rank.ProviderRank`.
# =============================================================================

from js_registry import Binding
from js_sched.provider_rank import ProviderRank
from js_types import ProviderId


def static_provider() -> ProviderId:
    """The `static` machine provider: the hosts whose binding names no
    instance. Every other provider of an order is the pool's launching one."""
    return ProviderId(_checked=String("static"))


@fieldwise_init
struct RankProvider(Copyable, Movable):
    """A declared machine provider: its name and whether it launches machines
    (every kind but `static` does)."""

    # The name platforms list it by.
    var name: String
    # Whether it launches machines.
    var launches: Bool


@fieldwise_init
struct RankPlatform(Copyable, Movable):
    """A declared platform: its id, whether its jobs run on hosts of ours, and
    the names of its machine providers, first to last."""

    # The platform's id.
    var id: String
    # Whether the platform's jobs run on hosts of ours.
    var has_hosts: Bool
    # The names of its machine providers, first to last.
    var machine_providers: List[String]


@fieldwise_init
struct RankPool(Copyable, Movable):
    """A pool: its name and the ids of the platforms it lists, in order."""

    # The pool's name.
    var name: String
    # The ids of the platforms the pool lists, in order.
    var platforms: List[String]


struct RankConfig(Copyable, Movable):
    """The part of a resolved configuration that the order of a pool is made
    from."""

    # The pools of the file.
    var pools: List[RankPool]
    # The platforms the file declares, or makes for a pool that names its
    # provider directly.
    var platforms: List[RankPlatform]
    # The machine providers the file declares, or makes.
    var machine_providers: List[RankProvider]

    def __init__(out self):
        """A configuration that declares nothing."""
        self.pools = List[RankPool]()
        self.platforms = List[RankPlatform]()
        self.machine_providers = List[RankProvider]()


def static_then(pool: ProviderId) -> List[ProviderId]:
    """The order of a configuration that names no platform: `static`, then the
    hosts launched for the pool `pool` (those whose bindings name an
    instance)."""
    var out = List[ProviderId]()
    out.append(static_provider())
    out.append(pool.copy())
    return out^


def _contains(order: List[ProviderId], provider: ProviderId) -> Bool:
    """Whether `order` lists `provider`."""
    for i in range(len(order)):
        if order[i] == provider:
            return True
    return False


def order_of(resolved: RankConfig, pool: ProviderId) -> Optional[List[ProviderId]]:
    """The machine providers of the pool `pool`, first to last: those of each
    of its platforms whose jobs run on hosts of ours, in the order the pool
    lists its platforms and each platform its `machine_providers`, each once,
    as the provider a binding names: a `static` machine provider as `static`,
    each one that launches as `pool`, the provider the scaler mints the pool's
    machines under, so that several launching providers are one entry at the
    place of the first. None when `resolved` holds no such pool, or no such
    platform for it: the order is then `static_then`."""
    var named = Optional[Int]()
    for i in range(len(resolved.pools)):
        if resolved.pools[i].name == pool.as_str():
            named = Optional[Int](i)
            break
    if not named:
        return Optional[List[ProviderId]]()
    var order = List[ProviderId]()
    ref wanted = resolved.pools[named.value()].platforms
    for p in range(len(wanted)):
        var platform = Optional[Int]()
        for k in range(len(resolved.platforms)):
            if resolved.platforms[k].id == wanted[p]:
                platform = Optional[Int](k)
                break
        if not platform or not resolved.platforms[platform.value()].has_hosts:
            continue
        ref names = resolved.platforms[platform.value()].machine_providers
        for n in range(len(names)):
            for d in range(len(resolved.machine_providers)):
                if resolved.machine_providers[d].name != names[n]:
                    continue
                var provider = static_provider()
                if resolved.machine_providers[d].launches:
                    provider = pool.copy()
                if not _contains(order, provider):
                    order.append(provider^)
                break
    if len(order) == 0:
        return Optional[List[ProviderId]]()
    return Optional[List[ProviderId]](order^)


def rank(order: List[ProviderId], binding: Optional[Binding]) -> Optional[ProviderRank]:
    """The rank of a host whose binding is `binding` in the platform whose
    machine providers are `order`, first to last, each as `order_of` names it:
    the position of the `static` provider for a host whose binding names no
    instance (or that has none), the position of the launching provider (the
    first that is not `static`) for one whose binding names an instance. None
    when the platform lists no provider of that kind: such a host is no
    candidate on this platform (it stays in the host table)."""
    var launched = False
    if binding:
        launched = Bool(binding.value().instance())
    var is_static = static_provider()
    for position in range(len(order)):
        if (order[position] != is_static) == launched:
            var at = UInt32(0)
            if UInt64(position) >= UInt64(UInt32.MAX):
                at = UInt32.MAX
            else:
                at = UInt32(position)
            return Optional[ProviderRank](
                ProviderRank(order[position].copy(), at)
            )
    return Optional[ProviderRank]()
