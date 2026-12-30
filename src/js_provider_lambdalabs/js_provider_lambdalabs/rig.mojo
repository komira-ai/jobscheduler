# =============================================================================
# rig.mojo: a provider over the in-memory account, with a clock that moves only
# when told to, for the tests of the provider.
#
# The port of `tests/offline/rig.rs` of the Rust crate js-provider-lambdalabs.
# It lives in the package, as `loopback.mojo` and `fake.mojo` do, because a
# Mojo test is a program of its own and cannot import another test. The
# warnings Rust's rig reads from a captured log are returned as data instead
# (`Offered.faults`, `Parsed.warnings`).
# =============================================================================

from clock import ManualClock

from js_elastic import (
    AcquireId,
    AcquireRequest,
    BootPayload,
    HostName,
    HostRef,
    HostStatus,
    Offer,
    PriceUnit,
    Purchase,
    SchedulerId,
)
from js_types import Accelerator, ExecMode, Interconnect, Model, accelerator_of

from .config import ElasticConfig
from .fake import FakeLambda
from .model import Architecture, Instance, InstanceId, InstanceTypeOffer, Region, Tag
from .options import OptionTable
from .provider import LambdaProvider

comptime SCHEDULER: StaticString = "sched-one"
"""The scheduler of the rig."""

comptime KEY: StaticString = "fixture-key"
"""The ssh key the rig's configuration names."""

comptime INTERVAL_MS: UInt64 = 12000
"""The interval the rigs use between launches, in milliseconds."""

comptime TABLE: StaticString = """
[[option]]
instance_type = "gpu_1x_h100_sxm5"

[[option]]
instance_type = "gpu_8x_h100_sxm5"
"""
"""The allow list most tests use: two instance types of one GPU model, the H100
SXM5."""

comptime H100: StaticString = "nvidia-h100"
"""The canonical model of the rig's GPUs, as a request names it."""


def h100(count: UInt32) raises -> Accelerator:
    """The accelerator the catalog table gives `count` H100 SXM5 GPUs: the
    `nvidia-smi` spelling of the variant, and the NVLink domain of the eight-GPU
    board."""
    var accelerator = accelerator_of(Model.parse("nvidia-h100-80gb-hbm3"), count, None)
    if count == 8:
        accelerator.interconnect = Optional[Interconnect](Interconnect.new("nvlink-domain", 8))
    return accelerator^


def offer(
    name: String, price: UInt64, gpus: Int, architecture: Architecture, regions: List[String]
) -> InstanceTypeOffer:
    """An instance type of the account, with 8 vCPUs and 64 GiB per GPU."""
    var listed = List[Region]()
    for region in regions:
        listed.append(Region(region.copy(), String()))
    return InstanceTypeOffer(
        name=name,
        description=String(),
        gpu_description=String(),
        price_cents_per_hour=price,
        vcpus=8 * gpus,
        memory_gib=64 * gpus,
        storage_gib=100,
        gpus=gpus,
        architecture=architecture.copy(),
        regions=listed^,
    )


def offers() -> List[InstanceTypeOffer]:
    """The instance types the rig's account offers: the two types of `TABLE`,
    each with the GPU count the catalog table gives it."""
    var found = List[InstanceTypeOffer]()
    found.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), ["region-b", "region-a"]))
    found.append(offer("gpu_8x_h100_sxm5", 1200, 8, Architecture.X86_64(), ["region-a"]))
    return found^


struct Rig(Movable):
    """A provider over the in-memory account and a clock that moves only when
    told to."""

    var fake: FakeLambda
    var clock: ManualClock
    var provider: LambdaProvider[FakeLambda, ManualClock]

    def __init__(
        out self, var fake: FakeLambda, var clock: ManualClock, var provider: LambdaProvider[FakeLambda, ManualClock]
    ):
        self.fake = fake^
        self.clock = clock^
        self.provider = provider^


def config(max_machines: Int) raises -> ElasticConfig:
    """The config a provider starts from: disabled and in dry-run mode."""
    return ElasticConfig.new(SchedulerId.new(String(SCHEDULER)), String(KEY), max_machines)


def live(max_machines: Int) raises -> ElasticConfig:
    """The config of a live, enabled provider with room for `max_machines`
    machines."""
    return config(max_machines).enable().live().launch_interval_ms(INTERVAL_MS)


def rig(var settings: ElasticConfig) raises -> Rig:
    """A rig over `TABLE`."""
    return rig_with(settings^, String(TABLE))


def rig_with(var settings: ElasticConfig, table: String) raises -> Rig:
    """A rig whose provider obeys `settings` and has the allow list `table`."""
    var fake = FakeLambda()
    fake.set_offers(offers())
    var clock = ManualClock()
    var provider = LambdaProvider[FakeLambda, ManualClock].new(
        fake.copy(), clock.copy(), OptionTable.parse(table), settings^
    )
    return Rig(fake^, clock^, provider^)


def candidate(region: String) raises -> Offer:
    """The offer of `gpu_1x_h100_sxm5` in `region`, as the catalog gives it."""
    return Offer(
        id="gpu_1x_h100_sxm5",
        zone=Optional[String](region),
        cpu_millis=8000,
        memory_bytes=UInt64(64) << 30,
        disk_bytes=UInt64(100) << 30,
        accelerator=Optional[Accelerator](h100(1)),
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](75),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](Purchase.OnDemand()),
        quota=None,
        block=None,
    )


def ask(acquire: String) raises -> AcquireRequest:
    """An acquire of the rig's scheduler, with the name it derives and no
    payload."""
    return ask_as(String(SCHEDULER), acquire)


def ask_as(scheduler: String, acquire: String) raises -> AcquireRequest:
    """An acquire as the scheduler `scheduler` makes it."""
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId.new(scheduler), id),
        offer=candidate("region-a"),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(String()),
    )


def id(text: String) raises -> InstanceId:
    """The instance id `text`."""
    return InstanceId.new(text)


def host(text: String) raises -> HostRef:
    """The scheduler's reference to the instance `text`."""
    return id(text).host_ref()


def tag(key: String, value: String) -> Tag:
    """The tag `key` = `value`."""
    return Tag(key, value)


def row(id_text: String, name: Optional[String], var status: HostStatus, var tags: List[Tag]) raises -> Instance:
    """An instance of the account with these tags and name, as `GET /instances`
    shows it."""
    return Instance(
        id=id(id_text),
        name=name.copy(),
        status=status^,
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=None,
        private_ip=None,
        hostname=None,
        first_healthy=None,
        tags=tags^,
    )


def instance_of(fake: FakeLambda, text: String) raises -> Instance:
    """The instance `text` of the account, as it is held now (no call is
    logged)."""
    for each in fake.instances():
        if each.id == id(text):
            return each.copy()
    raise Error("no instance " + text)
