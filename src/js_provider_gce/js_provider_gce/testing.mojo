# =============================================================================
# testing.mojo: a provider over the in-memory project, with a clock that moves
# only when told to, for the tests of the provider.
#
# The port of `tests/offline/rig.rs` and of the project wrappers of the Rust
# tests (`Wrapped`, `Spy`, `Finishing`) of the Rust crate js-provider-gce. It
# lives in the package, as `loopback.mojo` and `fake.mojo` do, because a Mojo
# test is a program of its own and cannot import another test. The project, the
# zones, the images and the networks are made up, and the made-up machine types
# (`q9-*`) are not Compute Engine's.
#
# What differs from the Rust crate: the log the Rust tests read from a captured
# subscriber is the rig's capturing `GceLog`; the three wrappers are one
# project (`Edited`) whose changes are data (`Edits`); a catalog call that
# panics has no form here.
# =============================================================================

from clock import ManualClock
from std.memory import ArcPointer
from sync import SpinMutex

from js_elastic import (
    AcquireId,
    AcquireRequest,
    BootPayload,
    HostName,
    HostRef,
    Offer,
    PriceUnit,
    Purchase,
    SchedulerId,
)
from js_types import ExecMode

from .api import GceApi
from .catalog import GceCatalogSettings
from .config import GceConfig, Images
from .error import ApiError, ErrorReason
from .fake import FakeGce
from .identity import GoogleIdentityVerifier, IdentityVerifier
from .launch import (
    ImagePath,
    InsertRequest,
    Instance,
    InstanceId,
    InstancePage,
    InstanceRef,
    InstanceStatus,
    Label,
    ListFilter,
    NetworkInterface,
    Operation,
    OperationRef,
    OperationStatus,
    host_ref,
    label_value,
)
from .log import GceLog
from .model import (
    AcceleratorTypeInfo,
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Money,
    PricedItem,
    Project,
    QuotaMetric,
    Region,
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)
from .provider import GceProvider

comptime SCHEDULER = "sched-one"
comptime PROJECT = "sample-project"
comptime ZONE = "region-one-a"
comptime OTHER_ZONE = "region-one-b"
comptime X86_IMAGE = "projects/image-project/global/images/js-agent-x86"
comptime ARM_IMAGE = "projects/image-project/global/images/family/js-agent-arm"
comptime NETWORK = "global/networks/default"
comptime SUBNETWORK = "regions/region-one/subnetworks/default"

# The rig's x86_64 CPU type, offered on demand and on Spot in `ZONE`.
comptime CPU_TYPE = "q9-standard-2"
# The rig's arm64 CPU type, offered on demand and on Spot in `ZONE`.
comptime ARM_TYPE = "q9a-standard-2"
# The rig's GPU type: two A100s of 40 GiB built in, as the translation table
# knows them.
comptime GPU_TYPE = "a2-highgpu-2g"

# How long, in milliseconds, the provider holds an insert that got no answer,
# unless a test sets it.
comptime HOLD_MS: UInt64 = 600_000


def zone(name: String) -> Zone:
    """The zone `name`, which the caller knows is a zone name."""
    return Zone(_checked=name)


def machine(name: String, vcpus: UInt32, var accelerators: List[AttachedAccelerator], arch: String) -> MachineTypeInfo:
    """A machine type in `ZONE` with `vcpus` vCPUs and 4 GiB per vCPU, the
    built-in `accelerators` and the stated `arch`."""
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=zone(ZONE),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        accelerators=accelerators^,
        arch=Optional[ArchName](ArchName(arch)),
    )


def _sku(item: PricedItem, usage: UsageType, nanos: Int32) -> SkuPrice:
    return SkuPrice(item=item.copy(), usage=usage, unit_price=Money(currency="USD", units="0", nanos=nanos))


struct _Flags(Movable):
    var mutex: SpinMutex
    var unfiltered: Bool

    def __init__(out self):
        self.mutex = SpinMutex()
        self.unfiltered = False


struct Account(GceApi, Copyable, Movable):
    """The in-memory project, and the fault a test can add that it does not
    script itself: a list that ignores its label filter. A copy of it is the
    same project."""

    var fake: FakeGce
    var _flags: ArcPointer[_Flags]

    def __init__(out self):
        """A project whose catalog holds `CPU_TYPE`, `ARM_TYPE` and `GPU_TYPE`,
        each in `ZONE` and priced on demand and on Spot (the GPU type only: the
        `q9` series has no billing row, so its offers are listed unpriced)."""
        self.fake = FakeGce()
        self._flags = ArcPointer[_Flags](_Flags())
        self.fake.add_machine_type(machine(CPU_TYPE, 2, List[AttachedAccelerator](), "X86_64"))
        self.fake.add_machine_type(machine(ARM_TYPE, 2, List[AttachedAccelerator](), "ARM64"))
        var gpus = List[AttachedAccelerator]()
        gpus.append(AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-tesla-a100"), count=2))
        self.fake.add_machine_type(machine(GPU_TYPE, 24, gpus^, "X86_64"))
        var region = zone(ZONE).region()
        var usages = List[UsageType]()
        usages.append(UsageType.OnDemand)
        usages.append(UsageType.Preemptible)
        for usage in usages:
            self.fake.add_price(region, _sku(PricedItem.Cores(SeriesName("a2")), usage, 500_000_000))
            self.fake.add_price(region, _sku(PricedItem.Memory(SeriesName("a2")), usage, 50_000_000))
            self.fake.add_price(
                region,
                _sku(PricedItem.Accelerator(AcceleratorTypeName("nvidia-tesla-a100")), usage, 900_000_000),
            )

    def ignore_label_filters(self):
        """Every list from now on answers every instance of the project,
        whatever its labels."""
        ref flags = self._flags[]
        flags.mutex.lock()
        flags.unfiltered = True
        flags.mutex.unlock()

    def _unfiltered(self) -> Bool:
        ref flags = self._flags[]
        flags.mutex.lock()
        var on = flags.unfiltered
        flags.mutex.unlock()
        return on

    def machine_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
        return self.fake.machine_types(project, zones)

    def accelerator_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[AcceleratorTypeInfo]:
        return self.fake.accelerator_types(project, zones)

    def prices(self, region: Region) raises ApiError -> List[SkuPrice]:
        return self.fake.prices(region)

    def region_quotas(self, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
        return self.fake.region_quotas(project, region)

    def insert_instance(self, request: InsertRequest) raises ApiError -> Operation:
        return self.fake.insert_instance(request)

    def get_instance(self, instance: InstanceRef) raises ApiError -> Instance:
        return self.fake.get_instance(instance)

    def delete_instance(self, instance: InstanceRef) raises ApiError -> Operation:
        return self.fake.delete_instance(instance)

    def list_instances(self, filter: ListFilter) raises ApiError -> InstancePage:
        if self._unfiltered():
            return self.fake.list_instances(ListFilter(filter.project.copy(), List[Label](), filter.page_token.copy()))
        return self.fake.list_instances(filter)

    def get_operation(self, operation: OperationRef) raises ApiError -> Operation:
        return self.fake.get_operation(operation)


struct Edits(Copyable, Movable):
    """What an `Edited` project changes in the answers it passes on, for the
    answers the in-memory project never gives. Every field starts off."""

    # The first list answers an empty page, as a list that lags the project
    # does.
    var hide_first_list: Bool
    # The insert's answer is done with these error codes (nothing changes when
    # there are none).
    var insert_codes: List[String]
    # The insert's answer names no instance.
    var insert_without_target: Bool
    # The answer of a read of the operation names no instance.
    var read_without_target: Bool
    # Every list page names this next page.
    var next_token: Optional[String]
    # A delete finishes at once: the instance is `Terminated` by the time it is
    # read back.
    var finish_deletes: Bool

    def __init__(out self):
        self.hide_first_list = False
        self.insert_codes = List[String]()
        self.insert_without_target = False
        self.read_without_target = False
        self.next_token = None
        self.finish_deletes = False


struct _Seen(Movable):
    var mutex: SpinMutex
    var hidden: Bool
    var filters: List[ListFilter]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.hidden = False
        self.filters = List[ListFilter]()


struct Edited(GceApi, Copyable, Movable):
    """The in-memory project with some of its answers changed by `Edits`, and
    a note of every list filter it is asked for. A copy of it is the same
    project."""

    var inner: Account
    var edits: Edits
    var _seen: ArcPointer[_Seen]

    def __init__(out self, var inner: Account, var edits: Edits):
        self.inner = inner^
        self.edits = edits^
        self._seen = ArcPointer[_Seen](_Seen())

    def filters(self) -> List[ListFilter]:
        """The list filters the project was asked for, oldest first."""
        ref seen = self._seen[]
        seen.mutex.lock()
        var out = seen.filters.copy()
        seen.mutex.unlock()
        return out^

    def _hide_now(self) -> Bool:
        """Whether this is the first list and it is to be hidden."""
        ref seen = self._seen[]
        seen.mutex.lock()
        var hide = self.edits.hide_first_list and not seen.hidden
        seen.hidden = True
        seen.mutex.unlock()
        return hide

    def machine_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
        return self.inner.machine_types(project, zones)

    def accelerator_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[AcceleratorTypeInfo]:
        return self.inner.accelerator_types(project, zones)

    def prices(self, region: Region) raises ApiError -> List[SkuPrice]:
        return self.inner.prices(region)

    def region_quotas(self, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
        return self.inner.region_quotas(project, region)

    def insert_instance(self, request: InsertRequest) raises ApiError -> Operation:
        var operation = self.inner.insert_instance(request)
        if len(self.edits.insert_codes) > 0:
            operation.status = OperationStatus.Done
            operation.error_codes = List[ErrorReason]()
            for code in self.edits.insert_codes:
                operation.error_codes.append(ErrorReason.new(code))
        if self.edits.insert_without_target:
            operation.target_id = None
        return operation^

    def get_instance(self, instance: InstanceRef) raises ApiError -> Instance:
        return self.inner.get_instance(instance)

    def delete_instance(self, instance: InstanceRef) raises ApiError -> Operation:
        var operation = self.inner.delete_instance(instance)
        if self.edits.finish_deletes and operation.target_id:
            self.inner.fake.set_status(operation.target_id.value(), InstanceStatus.Terminated())
        return operation^

    def list_instances(self, filter: ListFilter) raises ApiError -> InstancePage:
        ref seen = self._seen[]
        seen.mutex.lock()
        seen.filters.append(filter.copy())
        seen.mutex.unlock()
        var page = self.inner.list_instances(filter)
        if self._hide_now():
            page.items = List[Instance]()
            page.next_page_token = None
        if self.edits.next_token:
            page.next_page_token = self.edits.next_token.copy()
        return page^

    def get_operation(self, operation: OperationRef) raises ApiError -> Operation:
        var read = self.inner.get_operation(operation)
        if self.edits.read_without_target:
            read.target_id = None
        return read^


struct Rig[V: IdentityVerifier](Movable):
    """A provider over the in-memory project and a clock that moves only when
    told to. `fake` is the same project as `account`."""

    var account: Account
    var fake: FakeGce
    var clock: ManualClock
    var log: GceLog
    var provider: GceProvider[Account, ManualClock, Self.V]

    def __init__(
        out self,
        var account: Account,
        var clock: ManualClock,
        var log: GceLog,
        var provider: GceProvider[Account, ManualClock, Self.V],
    ):
        self.fake = account.fake.copy()
        self.account = account^
        self.clock = clock^
        self.log = log^
        self.provider = provider^


struct EditedRig(Movable):
    """A provider over an `Edited` project and a clock that moves only when
    told to. `fake` is the same project as `account`."""

    var account: Account
    var fake: FakeGce
    var clock: ManualClock
    var log: GceLog
    var edited: Edited
    var provider: GceProvider[Edited, ManualClock, GoogleIdentityVerifier]

    def __init__(
        out self,
        var account: Account,
        var edited: Edited,
        var clock: ManualClock,
        var log: GceLog,
        var provider: GceProvider[Edited, ManualClock, GoogleIdentityVerifier],
    ):
        self.fake = account.fake.copy()
        self.account = account^
        self.edited = edited^
        self.clock = clock^
        self.log = log^
        self.provider = provider^

    def filters(self) -> List[ListFilter]:
        """The list filters the project was asked for, oldest first."""
        return self.edited.filters()


def image(text: String) -> ImagePath:
    """The image path `text`, which the caller knows is one."""
    return ImagePath.new(text).value().copy()


def images() raises -> Images:
    """The images of the rig: one for each architecture."""
    return Images.new(Optional[ImagePath](image(ARM_IMAGE)), Optional[ImagePath](image(X86_IMAGE)))


def network() -> NetworkInterface:
    """The network every instance of the rig is attached to."""
    return NetworkInterface(network=String(NETWORK), subnetwork=String(SUBNETWORK))


def config_with(max_machines: Int, var images: Images) raises -> GceConfig:
    """The config of a disabled, dry-run provider with these images."""
    return GceConfig.new(
        SchedulerId.new(String(SCHEDULER)), Project.new(String(PROJECT)), images^, network(), max_machines
    )


def config(max_machines: Int) raises -> GceConfig:
    """The config a provider starts from: disabled and in dry-run mode."""
    return config_with(max_machines, images())


def live(max_machines: Int) raises -> GceConfig:
    """The config of a live, enabled provider with room for `max_machines`
    machines."""
    return config(max_machines).enable().live()


def live_x86_only(max_machines: Int) raises -> GceConfig:
    """The config of a live, enabled provider whose only image is the x86_64
    one."""
    return config_with(max_machines, Images.new(None, Optional[ImagePath](image(X86_IMAGE)))).enable().live()


def settings() raises -> GceCatalogSettings:
    """The catalog settings of the rig: on demand and Spot, the rig's three
    types, in `ZONE` and `OTHER_ZONE`."""
    var zones: List[String] = [String(ZONE), String(OTHER_ZONE)]
    var purchase: List[String] = ["on-demand", "spot"]
    var names: List[String] = [String(CPU_TYPE), String(ARM_TYPE), String(GPU_TYPE)]
    return GceCatalogSettings.new(String(PROJECT), zones, purchase, Optional[List[String]](names^))


def rig_over_checking[
    V: IdentityVerifier
](var account: Account, var config: GceConfig, var verifier: V) raises -> Rig[V]:
    """A provider that restarted over `account` (it remembers nothing),
    checking identities with `verifier`."""
    return rig_settings_checking(account, settings(), config^, verifier^)


def rig_settings_checking[
    V: IdentityVerifier
](account: Account, var settings: GceCatalogSettings, var config: GceConfig, var verifier: V) raises -> Rig[V]:
    """A provider over `account` offering what `settings` select, checking
    identities with `verifier`."""
    var clock = ManualClock()
    var log = GceLog.capturing()
    var provider = GceProvider[Account, ManualClock, V].new(
        account.copy(), clock.copy(), settings^, config^, verifier^, log.copy()
    )
    return Rig[V](account.copy(), clock^, log^, provider^)


def rig_checking[V: IdentityVerifier](var config: GceConfig, var verifier: V) raises -> Rig[V]:
    """A provider over a new project, checking identities with `verifier`."""
    return rig_over_checking(Account(), config^, verifier^)


def rig_over(var account: Account, var config: GceConfig) raises -> Rig[GoogleIdentityVerifier]:
    """A provider that restarted over `account` (it remembers nothing)."""
    return rig_over_checking(account^, config^, GoogleIdentityVerifier.new())


def rig(var config: GceConfig) raises -> Rig[GoogleIdentityVerifier]:
    """A provider over a new project."""
    return rig_over(Account(), config^)


def rig_settings(
    account: Account, settings: GceCatalogSettings, var config: GceConfig
) raises -> Rig[GoogleIdentityVerifier]:
    """A provider over `account` offering what `settings` select."""
    return rig_settings_checking(account, settings.copy(), config^, GoogleIdentityVerifier.new())


def rig_edited(account: Account, edits: Edits, var config: GceConfig) raises -> EditedRig:
    """A provider over `account` whose answers are changed by `edits`."""
    var clock = ManualClock()
    var log = GceLog.capturing()
    var edited = Edited(account.copy(), edits.copy())
    var provider = GceProvider[Edited, ManualClock, GoogleIdentityVerifier].new(
        edited.copy(), clock.copy(), settings(), config^, GoogleIdentityVerifier.new(), log.copy()
    )
    return EditedRig(account.copy(), edited^, clock^, log^, provider^)


def offer_as(id: String, arch: String, purchase: Purchase) -> Offer:
    """An offer with the id `id` and the architecture `arch`, bought as
    `purchase`, in `ZONE`."""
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
        purchase=Optional[Purchase](purchase.copy()),
        quota=None,
        block=None,
    )


def offer(id: String, arch: String) -> Offer:
    """An offer with the id `id` and the architecture `arch`, on demand, in
    `ZONE`."""
    return offer_as(id, arch, Purchase.OnDemand())


def candidate() -> Offer:
    """The offer the rig's acquires are for: `CPU_TYPE` on demand in `ZONE`,
    x86_64."""
    return offer(String(CPU_TYPE) + "/on-demand", "x86_64")


def ask_as(scheduler: String, acquire: String) -> AcquireRequest:
    """An acquire as the scheduler `scheduler` makes it, with the name it
    derives and the payload `user-data`; the caller knows both are ids."""
    var id = AcquireId(_checked=acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool="pool-a",
        name=HostName.derive(SchedulerId(_checked=scheduler), id),
        offer=candidate(),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("user-data"),
    )


def ask(acquire: String) -> AcquireRequest:
    """An acquire of the rig's scheduler."""
    return ask_as(String(SCHEDULER), acquire)


def id(text: String) -> InstanceId:
    """The instance id `text`, which the caller knows is one."""
    return InstanceId.new(text).value().copy()


def host(text: String) -> HostRef:
    """The scheduler's reference to the instance `text` of `ZONE`."""
    return host_ref(zone(ZONE), id(text))


def label(key: String, value: String) -> Label:
    """The label `key` = `value`."""
    return Label(key=key, value=value)


def name_of(scheduler: String, acquire: String) -> String:
    """The name `scheduler` derives for `acquire`; the caller knows both are
    ids."""
    return HostName.derive(SchedulerId(_checked=scheduler), AcquireId(_checked=acquire)).as_str()


def marks(scheduler: String, acquire: String) -> List[Label]:
    """The two labels an insert for `acquire` by `scheduler` carries."""
    var out = List[Label]()
    out.append(label("js-scheduler", label_value(scheduler)))
    out.append(label("js-acquire-id", label_value(acquire)))
    return out^


def row(id_text: String, var status: InstanceStatus, name: String, var labels: List[Label]) -> Instance:
    """An instance of the project in `ZONE` in `status`, named `name`, with
    these labels, of the rig's CPU type."""
    return Instance(
        id=id(id_text),
        name=name,
        status=status^,
        labels=labels^,
        machine_type=MachineTypeName(String(CPU_TYPE)),
        zone=zone(ZONE),
    )


def ours(id_text: String, var status: InstanceStatus, acquire: String) -> Instance:
    """An instance this scheduler launched for `acquire`, as the project shows
    it."""
    return row(id_text, status^, name_of(String(SCHEDULER), acquire), marks(String(SCHEDULER), acquire))


def stranger(n: Int) -> String:
    """The id of the `n`th instance nothing of the rig launched: `9000` and
    `n` in three digits, far above the ids the fake gives its own inserts."""
    var digits = String(n)
    while digits.byte_length() < 3:
        var joined = "0" + digits
        digits = joined^
    return "9000" + digits
