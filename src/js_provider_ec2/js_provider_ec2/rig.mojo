# =============================================================================
# rig.mojo: a provider over the in-memory account, with a clock that moves only
# when told to, for the tests of the provider.
#
# The port of `tests/offline/rig.rs` of the Rust crate js-provider-ec2. It lives
# in the package, as `fake.mojo` does, because a Mojo test is a program of its
# own and cannot import another test. What Rust reads from a captured log is
# returned as data instead, and the catalog call that panics has no counterpart.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from sync import SpinMutex

from js_elastic import (
    AcquireId,
    AcquireRequest,
    BlockTerms,
    BootPayload,
    HostName,
    HostRef,
    Offer,
    PriceUnit,
    Purchase,
    SchedulerId,
)
from js_types import ExecMode

from .api import Ec2Api, PurchaseKind
from .catalog import Ec2CatalogSettings
from .config import Ec2Config, Images
from .error import ApiError
from .fake import FakeEc2
from .identity import FakeIdentityVerifier
from .launch import (
    BlockPurchase,
    CapacityReservation,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    RunRequest,
    Tag,
)
from .model import (
    ArchName,
    BlockOffering,
    GpuInfo,
    InstanceType,
    InstanceTypeInfo,
    Region,
    TypePrice,
    VcpuQuota,
    Zone,
    ZoneOffering,
    ZonePrice,
)
from .provider import Ec2Provider
from .quota import QuotaFamily

comptime SCHEDULER: StaticString = "sched-one"
comptime REGION: StaticString = "region-a"
comptime ZONE: StaticString = "zone-a1"
comptime X86_IMAGE: StaticString = "ami-0123456789abcdef0"
comptime ARM_IMAGE: StaticString = "ami-0123456789abcdef1"

comptime CPU_TYPE: StaticString = "m9.large"
"""The rig's x86_64 CPU type, offered on demand and on spot in `ZONE`."""
comptime ARM_TYPE: StaticString = "c9g.large"
"""The rig's arm64 CPU type, offered on demand in `ZONE`."""
comptime GPU_TYPE: StaticString = "p9.24xlarge"
"""The rig's GPU type: eight A100s of 40 GiB, as the translation table knows
them."""

comptime KEY: StaticString = "test-key"
"""The key of the rig's identity verifier."""

comptime HOLD_MS: UInt64 = 600_000
"""How long the provider holds a launch that got no answer, in milliseconds."""

comptime BLOCK_OFFERING: StaticString = "cb-0123456789abcdef0"
"""The id of the rig's Capacity Block offering."""
comptime BLOCK_START: UInt64 = 1_800_000_000
"""When the rig's block starts, in seconds since the epoch."""
comptime BLOCK_MINUTES: UInt64 = 1440
"""How long the rig's block lasts, in minutes (one day)."""
comptime BLOCK_END: UInt64 = BLOCK_START + BLOCK_MINUTES * 60
"""When the rig's block ends, in seconds since the epoch."""


struct _Faults(Movable):
    """The faults an `Account` adds to its `FakeEc2`."""

    var lock: SpinMutex
    var extra: List[InstanceId]
    var empty_run: Bool
    var unfiltered: Bool
    var vanish: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.extra = List[InstanceId]()
        self.empty_run = False
        self.unfiltered = False
        self.vanish = False


struct Account(Ec2Api, Copyable, Movable):
    """The in-memory account, and the faults a test can add that it does not
    script itself: an answer to a launch that names more instances, or none, a
    tag read that ignores its filter, and a terminate after which the instance
    is gone. A copy shares the account and the faults."""

    # The account itself.
    var fake: FakeEc2
    var _faults: ArcPointer[_Faults]

    def __init__(out self, var fake: FakeEc2):
        self.fake = fake^
        self._faults = ArcPointer[_Faults](_Faults())

    @staticmethod
    def new() raises -> Self:
        """An account whose catalog holds `CPU_TYPE`, `ARM_TYPE` and `GPU_TYPE`,
        each offered in `ZONE` and priced on demand, and `CPU_TYPE` on spot
        too."""
        var fake = FakeEc2()
        fake.add_instance_type(type_info(String(CPU_TYPE), 2, "x86_64", List[GpuInfo]()))
        fake.add_instance_type(type_info(String(ARM_TYPE), 2, "arm64", List[GpuInfo]()))
        var gpus = List[GpuInfo]()
        gpus.append(GpuInfo(name="A100", manufacturer="NVIDIA", count=8, memory_mib=40 * 1024))
        fake.add_instance_type(type_info(String(GPU_TYPE), 96, "x86_64", gpus^))
        var names: List[String] = [String(CPU_TYPE), String(ARM_TYPE), String(GPU_TYPE)]
        for name in names:
            fake.add_zone_offering(name, String(ZONE))
            fake.add_on_demand_price(name, "0.5")
        fake.add_spot_price(String(CPU_TYPE), String(ZONE), "0.2")
        return Self(fake^)

    def name_also(self, ids: List[InstanceId]):
        """The next launch that takes effect also names `ids`, which the account
        holds or not."""
        ref faults = self._faults[]
        faults.lock.lock()
        faults.extra = ids.copy()
        faults.lock.unlock()

    def answer_no_instance(self):
        """Every launch from now on takes effect and answers that it started
        nothing."""
        ref faults = self._faults[]
        faults.lock.lock()
        faults.empty_run = True
        faults.lock.unlock()

    def ignore_tag_filters(self):
        """Every read by tags from now on answers every instance of the
        account, whatever the tags."""
        ref faults = self._faults[]
        faults.lock.lock()
        faults.unfiltered = True
        faults.lock.unlock()

    def forget_after_terminate(self):
        """Every terminate from now on takes effect and leaves the instance
        unknown to the cloud at once."""
        ref faults = self._faults[]
        faults.lock.lock()
        faults.vanish = True
        faults.lock.unlock()

    def instance_types(self, region: Region) raises ApiError -> List[InstanceTypeInfo]:
        return self.fake.instance_types(region)

    def zone_offerings(self, region: Region) raises ApiError -> List[ZoneOffering]:
        return self.fake.zone_offerings(region)

    def on_demand_prices(self, region: Region) raises ApiError -> List[TypePrice]:
        return self.fake.on_demand_prices(region)

    def spot_prices(self, region: Region) raises ApiError -> List[ZonePrice]:
        return self.fake.spot_prices(region)

    def vcpu_quota(
        self, region: Region, family: QuotaFamily, purchase: PurchaseKind
    ) raises ApiError -> Optional[VcpuQuota]:
        return self.fake.vcpu_quota(region, family, purchase)

    def capacity_block_offerings(self, region: Region, hours: UInt32) raises ApiError -> List[BlockOffering]:
        return self.fake.capacity_block_offerings(region, hours)

    def run_instances(self, request: RunRequest) raises ApiError -> List[InstanceId]:
        var ids = self.fake.run_instances(request)
        ref faults = self._faults[]
        faults.lock.lock()
        ids.extend(faults.extra.copy())
        faults.extra = List[InstanceId]()
        var empty = faults.empty_run
        faults.lock.unlock()
        if empty:
            return List[InstanceId]()
        return ids^

    def describe_instances(self, filter: DescribeFilter) raises ApiError -> List[Instance]:
        ref faults = self._faults[]
        faults.lock.lock()
        var unfiltered = faults.unfiltered
        faults.lock.unlock()
        if unfiltered and not filter.by_ids:
            return self.fake.describe_instances(DescribeFilter.Tags(List[Tag]()))
        return self.fake.describe_instances(filter)

    def terminate_instances(self, ids: List[InstanceId]) raises ApiError:
        self.fake.terminate_instances(ids)
        ref faults = self._faults[]
        faults.lock.lock()
        var vanish = faults.vanish
        faults.lock.unlock()
        if vanish:
            for id in ids:
                self.fake.remove_instance(id)

    def purchase_capacity_block(self, request: BlockPurchase) raises ApiError -> CapacityReservation:
        return self.fake.purchase_capacity_block(request)

    def capacity_reservations(self, tags: List[Tag]) raises ApiError -> List[CapacityReservation]:
        return self.fake.capacity_reservations(tags)


def type_info(name: String, vcpus: UInt32, arch: String, var gpus: List[GpuInfo]) -> InstanceTypeInfo:
    """An instance type of `vcpus` vCPUs and 4 GiB per vCPU on the architecture
    `arch`."""
    var arches = List[ArchName]()
    arches.append(ArchName(arch))
    return InstanceTypeInfo(
        name=InstanceType(name),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        architectures=arches^,
        gpus=gpus^,
        instance_storage_gb=Optional[UInt64](),
        bare_metal=False,
    )


struct Rig(Movable):
    """A provider over the in-memory account and a clock that moves only when
    told to."""

    var account: Account
    var clock: ManualClock
    var verifier: FakeIdentityVerifier
    var provider: Ec2Provider[Account, ManualClock, FakeIdentityVerifier]

    def __init__(
        out self,
        var account: Account,
        var clock: ManualClock,
        var verifier: FakeIdentityVerifier,
        var provider: Ec2Provider[Account, ManualClock, FakeIdentityVerifier],
    ):
        self.account = account^
        self.clock = clock^
        self.verifier = verifier^
        self.provider = provider^


def image(text: String) raises -> ImageId:
    """The image id `text`."""
    var made = ImageId.new(text)
    if not made:
        raise Error("not an image id: " + text)
    return made.value()


def images() raises -> Images:
    """The images of the rig: one for each architecture."""
    return Images.new(Optional[ImageId](image(String(ARM_IMAGE))), Optional[ImageId](image(String(X86_IMAGE))))


def config(max_machines: Int) raises -> Ec2Config:
    """The config a provider starts from: disabled and in dry-run mode."""
    return Ec2Config.new(SchedulerId.new(String(SCHEDULER)), Region.new(String(REGION)), images(), max_machines)


def live(max_machines: Int) raises -> Ec2Config:
    """The config of a live, enabled provider with room for `max_machines`
    machines."""
    return config(max_machines).enable().live()


def live_x86_only(max_machines: Int) raises -> Ec2Config:
    """The config of a live, enabled provider whose only image is the x86_64
    one."""
    return (
        Ec2Config.new(
            SchedulerId.new(String(SCHEDULER)),
            Region.new(String(REGION)),
            Images.new(Optional[ImageId](), Optional[ImageId](image(String(X86_IMAGE)))),
            max_machines,
        )
        .enable()
        .live()
    )


def settings() raises -> Ec2CatalogSettings:
    """The catalog settings of the rig: on demand and spot, the rig's three
    types and `g9g.xlarge`."""
    var names: List[String] = [String(CPU_TYPE), String(ARM_TYPE), String(GPU_TYPE), "g9g.xlarge"]
    var purchase: List[String] = ["on-demand", "spot"]
    return Ec2CatalogSettings.new(String(REGION), purchase, Optional[List[String]](names^), Optional[UInt32]())


def rig(var config: Ec2Config) raises -> Rig:
    """A rig over a fresh account."""
    return rig_over(Account.new(), config^)


def rig_over(var account: Account, var config: Ec2Config) raises -> Rig:
    """A rig whose provider works over `account`, with a clock of its own."""
    var clock = ManualClock()
    var verifier = FakeIdentityVerifier.new(String(KEY))
    var provider = Ec2Provider[Account, ManualClock, FakeIdentityVerifier](
        account.copy(), clock.copy(), settings(), config^, verifier.copy()
    )
    return Rig(account^, clock^, verifier^, provider^)


def candidate() raises -> Offer:
    """An offer of the rig's on-demand `m9.large` in `ZONE`, as the catalog
    gives it."""
    return offer(String(CPU_TYPE) + "/on-demand", "x86_64")


def offer(id: String, arch: String) raises -> Offer:
    """An offer with the id `id` and the architecture `arch`, on demand, in
    `ZONE`."""
    return Offer(
        id=id,
        zone=Optional[String](String(ZONE)),
        cpu_millis=2000,
        memory_bytes=UInt64(8) << 30,
        disk_bytes=0,
        accelerator=None,
        os="linux",
        arch=arch,
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](50),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](Purchase.OnDemand()),
        quota=None,
        block=None,
    )


def block_offering() -> BlockOffering:
    """The Capacity Block offering of `CPU_TYPE` in `ZONE` the account can be
    given."""
    return BlockOffering(
        id=String(BLOCK_OFFERING),
        instance_type=InstanceType(String(CPU_TYPE)),
        zone=Zone(String(ZONE)),
        instance_count=1,
        start_unix_seconds=BLOCK_START,
        duration_minutes=BLOCK_MINUTES,
        upfront_fee="100.00",
        currency="USD",
    )


def block_offer() raises -> Offer:
    """The offer the catalog makes of `block_offering`."""
    var made = offer(String(CPU_TYPE) + "/capacity-block/" + String(BLOCK_OFFERING), "x86_64")
    made.purchase = Optional[Purchase](Purchase.CapacityBlock())
    made.block = Optional[BlockTerms](
        BlockTerms(
            offering=String(BLOCK_OFFERING),
            start_unix_seconds=BLOCK_START,
            duration_minutes=BLOCK_MINUTES,
            upfront_cents=10_000,
            instances=1,
        )
    )
    return made^


def account_with_block() raises -> Account:
    """A fresh account that offers `block_offering`."""
    var account = Account.new()
    account.fake.add_block_offering(block_offering())
    return account^


def ask(acquire: String) raises -> AcquireRequest:
    """An acquire of the rig's scheduler, with the name it derives and the
    payload `user-data`."""
    return ask_as(String(SCHEDULER), acquire)


def ask_as(scheduler: String, acquire: String) raises -> AcquireRequest:
    """An acquire as the scheduler `scheduler` makes it."""
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId.new(scheduler), id),
        offer=candidate(),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("user-data"),
    )


def ask_block(acquire: String) raises -> AcquireRequest:
    """An acquire of the rig's scheduler for `block_offer`."""
    var request = ask(acquire)
    request.offer = block_offer()
    return request^


def id(text: String) raises -> InstanceId:
    """The instance id `text`."""
    var made = InstanceId.new(text)
    if not made:
        raise Error("not an instance id: " + text)
    return made.value()


def host(text: String) raises -> HostRef:
    """The scheduler's reference to the instance `text`."""
    return id(text).host_ref()


def tag(key: String, value: String) -> Tag:
    """The tag `key` = `value`."""
    return Tag(key, value)


def name_of(scheduler: String, acquire: String) raises -> String:
    """The name the scheduler `scheduler` derives for `acquire`."""
    return String(HostName.derive(SchedulerId.new(scheduler), AcquireId.new(acquire)).as_str())


def marks(scheduler: String, acquire: String) raises -> List[Tag]:
    """The three tags a launch for `acquire` by `scheduler` carries."""
    var tags = List[Tag]()
    tags.append(tag("js-scheduler", scheduler))
    tags.append(tag("js-acquire-id", acquire))
    tags.append(tag("Name", name_of(scheduler, acquire)))
    return tags^


def row(id_text: String, state: InstanceState, var tags: List[Tag]) raises -> Instance:
    """An instance of the account in `state` with these tags, of the rig's CPU
    type and x86_64 image."""
    return Instance(
        id=id(id_text),
        state=state,
        tags=tags^,
        instance_type=InstanceType(String(CPU_TYPE)),
        zone=Zone(String(ZONE)),
        image=image(String(X86_IMAGE)),
    )


def ours(id_text: String, state: InstanceState, acquire: String) raises -> Instance:
    """An instance this scheduler launched for `acquire`, as the account shows
    it."""
    return row(id_text, state, marks(String(SCHEDULER), acquire))


def stranger(n: Int) -> String:
    """The id of an instance nothing launched: `i-0000000000000f` and the three
    lower-case hexadecimal digits of `n`."""
    var digits = "0123456789abcdef"
    var out = String("i-0000000000000f")
    out += String(digits[byte = (n >> 8) & 15])
    out += String(digits[byte = (n >> 4) & 15])
    out += String(digits[byte = n & 15])
    return out^
