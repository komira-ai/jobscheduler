# =============================================================================
# testing_capacity.mojo: the pieces the capacity tests of this package share:
# pools that require little, hellos that report an operating system, an
# architecture, a GPU or an instance, acquire requests and offers for the
# `static` provider, the host table as the conformance suite's rig, and
# comparisons of what the registry lists. Test-only; nothing in the library
# builds on it.
#
# Differences from Rust: Rust's `Holding` placer is `TestPlacer.hold`. The rig
# of the conformance suite is in test_capacity, since the conformance package is
# a dependency of the tests only.
# =============================================================================

from std.os import abort

from clock import ManualClock
from js_elastic import (
    AcquireId,
    AcquireRequest,
    BlockTerms,
    BootPayload,
    Hello as ElasticHello,
    HostName,
    HostRef,
    Offer,
    PriceUnit,
    Purchase,
    Quota,
    SchedulerId,
    SignedIdentity,
    block_on,
)
from async_api.token import CancellationToken
from js_types import (
    Accelerator,
    ExecMode,
    HostId,
    IsaLevel,
    Model,
    Resources,
    Shape,
    TextMap,
)
from js_types import accelerator_of
from js_wire import Hello, InstanceIdentity, Taint

from .capacity import StaticCapacity
from .config import PoolConfig
from .credential import Binding
from .host_view import HostView
from .ordered import OrderedMap
from .session import SequentialSessions
from .testing import (
    Fixture,
    TestPlacer,
    class_,
    cred,
    fixture_of,
    hello,
    host,
    provider_id,
    resources,
)

# The provider of the tests: over a registry on the test placer, sessions and
# manual clock.
comptime Provider = StaticCapacity[TestPlacer, SequentialSessions, ManualClock]

# One hour on the manual clock: well within the default lost-host retention.
comptime HOUR_MS: UInt64 = 3_600_000


def provider(fx: Fixture) -> Provider:
    """The `static` provider over the registry of `fx`."""
    return Provider(fx.registry)


def reference(id: String) -> HostRef:
    """The reference of the host `id`."""
    return HostRef(id)


def restore_awaiting(fx: Fixture, name: String):
    """Puts `name` back as a host that reported a taint before a restart and
    has not said hello since: an awaiting host (`Registry.restore_tainted`)."""
    var taint = Taint("check", Optional[String](), Optional[String]())
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint^))
    fx.registry.restore_tainted(host(name), binding^)


def pool_over(os: Optional[String], max_machines: Int) -> PoolConfig:
    """A pool of up to `max_machines` hosts that requires the operating system
    `os` when set, and no architecture."""
    var caps = TextMap()
    if os:
        _ = caps.insert("os", os.value())
    var shape = Shape.new(resources(4000, UInt64(8) << 30, 0, Optional[String]()), caps^)
    try:
        return PoolConfig.new(provider_id("builders"), class_(), shape^, max_machines)
    except:
        abort("testing_capacity: a valid pool")


def macos_pool(max_machines: Int) -> Fixture:
    """A pool of up to `max_machines` hosts that requires macOS and no
    architecture, so hosts of different architectures join it."""
    return fixture_of(pool_over(Optional[String]("macos"), max_machines))


def open_pool(max_machines: Int, retention_ms: UInt64) raises -> Fixture:
    """A pool of up to `max_machines` hosts that requires no operating system,
    with the lost-host retention `retention_ms`."""
    var config = pool_over(Optional[String](), max_machines).with_lost_retention(retention_ms)
    return fixture_of(config^)


def on_arch(name: String, arch: String) -> Hello:
    """A hello from `name` that also reports `arch`."""
    var out = hello(name)
    _ = out.capabilities.insert("arch", arch)
    return out^


def with_gpu(name: String, class_name: String) -> Hello:
    """A hello from `name` that also reports one GPU of `class_name`."""
    var out = on_arch(name, "x86_64")
    out.shape.gpus = 1
    out.shape.gpu_class = Optional[String](class_name)
    return out^


def on_instance(name: String, id: String) -> Hello:
    """A hello from `name` that names the instance `id` it runs on."""
    var out = hello(name)
    out.instance = Optional[InstanceIdentity](InstanceIdentity("builders", id))
    return out^


def reporting(
    name: String, os: Optional[String], arch: Optional[String], gpu: Optional[String]
) -> Hello:
    """A hello from `name` reporting `os`, `arch` and one GPU of `gpu`, each
    only when set."""
    var out = hello(name)
    out.capabilities = TextMap()
    if os:
        _ = out.capabilities.insert("os", os.value())
    if arch:
        _ = out.capabilities.insert("arch", arch.value())
    out.shape.gpus = 1 if gpu else 0
    out.shape.gpu_class = gpu
    return out^


def offer_of(os: String, gpus: UInt32, class_name: Optional[String]) raises -> Offer:
    """An offer of `os` on x86_64 with `gpus` accelerators of `class_name`."""
    var accelerator = Optional[Accelerator]()
    if class_name:
        accelerator = Optional[Accelerator](
            accelerator_of(Model.parse(class_name.value()), gpus, Optional[UInt64]())
        )
    return Offer(
        id="any",
        zone=Optional[String](),
        cpu_millis=1000,
        memory_bytes=UInt64(1) << 30,
        disk_bytes=0,
        accelerator=accelerator^,
        os=os,
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


def acquire_of(id: String, var offer: Offer) raises -> AcquireRequest:
    """An acquire of `id` for `offer`, named as a scheduler `sched` names it."""
    var scheduler = SchedulerId.new("sched")
    var acquire = AcquireId.new(id)
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="builders",
        name=HostName.derive(scheduler, acquire),
        offer=offer^,
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(String("payload")),
    )


def hello_of(name: String, instance: Optional[String]) -> ElasticHello:
    """A hello by `name` that names `instance` when set."""
    return ElasticHello(name=name, instance_id=instance, identity=Optional[SignedIdentity]())


def operator_removes(fx: Fixture, name: String) raises:
    """The operator's way to give a host back: retire, release, remove."""
    var id = host(name)
    fx.registry.retire(id)
    fx.registry.release_host(id)
    fx.registry.remove(id)


def same_hosts(a: List[HostView], b: List[HostView]) -> Bool:
    """Whether the listings agree view for view."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def same_bindings(a: OrderedMap[HostId, Binding], b: OrderedMap[HostId, Binding]) -> Bool:
    """Whether the bindings agree host for host."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i) or a.value_at(i) != b.value_at(i):
            return False
    return True


def offers_of(provider: Provider) raises -> Int:
    """How many offers the provider's catalog answers."""
    return len(block_on(provider.catalog(), CancellationToken.never()))
