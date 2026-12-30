# =============================================================================
# api.mojo: the calls the provider makes: a narrow port over EC2 and the
# services beside it (the Pricing API and Service Quotas). The catalog side
# reads; the launch side launches, reads and terminates instances.
#
# The port of `api.rs` of the Rust crate js-provider-ec2. Every method raises
# an `ApiError`; a failure is never an empty answer. A copy of a client is the
# same client.
# =============================================================================

from js_elastic import Purchase

from .action import Action
from .error import ApiError, SettingsError
from .launch import BlockPurchase, CapacityReservation, DescribeFilter, Instance, InstanceId, RunRequest, Tag
from .model import BlockOffering, InstanceTypeInfo, Region, TypePrice, VcpuQuota, ZoneOffering, ZonePrice
from .quota import QuotaFamily


@fieldwise_init
struct PurchaseKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """How an instance is bought, among the ways this provider sells."""

    var _v: Int

    # On demand.
    comptime OnDemand = PurchaseKind(_v=0)
    # Spot.
    comptime Spot = PurchaseKind(_v=1)
    # A Capacity Block.
    comptime CapacityBlock = PurchaseKind(_v=2)

    def name(self) -> String:
        """The option as the configuration spells it."""
        var names: List[String] = ["on-demand", "spot", "capacity-block"]
        return names[self._v]

    @staticmethod
    def parse(text: String) raises SettingsError -> Self:
        """The option the configuration calls `text`. Raises
        `SettingsError.Purchase(text)` for any other text."""
        for v in range(3):
            var kind = Self(_v=v)
            if kind.name() == text:
                return kind
        raise SettingsError.Purchase(text)

    def purchase(self) -> Purchase:
        """The purchase an offer of this option states."""
        if self._v == 0:
            return Purchase.OnDemand()
        if self._v == 1:
            return Purchase.Spot()
        return Purchase.CapacityBlock()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the option."""
        writer.write(self.name())


trait Ec2Api(Copyable, Movable, Deinitable):
    """The calls of the cloud the provider makes. A copy of a client is the
    same client."""

    def instance_types(self, region: Region) raises ApiError -> List[InstanceTypeInfo]:
        """Every instance type of the region (`DescribeInstanceTypes`, every
        page)."""
        ...

    def zone_offerings(self, region: Region) raises ApiError -> List[ZoneOffering]:
        """The zones each type is offered in (`DescribeInstanceTypeOfferings`
        by location)."""
        ...

    def on_demand_prices(self, region: Region) raises ApiError -> List[TypePrice]:
        """The on-demand prices of the Linux types (`GetProducts`)."""
        ...

    def spot_prices(self, region: Region) raises ApiError -> List[ZonePrice]:
        """The current spot prices (`DescribeSpotPriceHistory`)."""
        ...

    def vcpu_quota(
        self, region: Region, family: QuotaFamily, purchase: PurchaseKind
    ) raises ApiError -> Optional[VcpuQuota]:
        """The running-vCPU quota of a family group for a purchase option
        (`GetServiceQuota`); None when the quota does not exist."""
        ...

    def capacity_block_offerings(self, region: Region, hours: UInt32) raises ApiError -> List[BlockOffering]:
        """The Capacity Block offerings of `hours` hours
        (`DescribeCapacityBlockOfferings`)."""
        ...

    def run_instances(self, request: RunRequest) raises ApiError -> List[InstanceId]:
        """Launches one instance (`RunInstances`); the ids the answer
        lists."""
        ...

    def describe_instances(self, filter: DescribeFilter) raises ApiError -> List[Instance]:
        """The instances that match `filter` (`DescribeInstances`, every
        page)."""
        ...

    def terminate_instances(self, ids: List[InstanceId]) raises ApiError:
        """Terminates the instances `ids` (`TerminateInstances`)."""
        ...

    def purchase_capacity_block(self, request: BlockPurchase) raises ApiError -> CapacityReservation:
        """Buys a Capacity Block (`PurchaseCapacityBlock`)."""
        ...

    def capacity_reservations(self, tags: List[Tag]) raises ApiError -> List[CapacityReservation]:
        """The capacity reservations that carry every one of `tags`
        (`DescribeCapacityReservations`)."""
        ...
