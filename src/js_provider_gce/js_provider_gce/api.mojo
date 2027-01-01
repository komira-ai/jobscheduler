# =============================================================================
# api.mojo: the calls the provider makes: a narrow port over the Compute
# Engine API and the Cloud Billing Catalog API. The catalog side reads; the
# launch side inserts, reads, lists and deletes instances and reads the zone
# operations they answer with.
#
# The port of `api.rs` of the Rust crate js-provider-gce. `Method` is in
# `method.mojo` and re-exported here. A copy of a client is the same client
# (the same project): the state behind it is shared.
# =============================================================================

from js_elastic import Purchase

from .error import ApiError, SettingsError
from .launch import InsertRequest, Instance, InstancePage, InstanceRef, ListFilter, Operation, OperationRef
from .method import Method
from .model import AcceleratorTypeInfo, MachineTypeInfo, Project, QuotaMetric, Region, SkuPrice, Zone


@fieldwise_init
struct PurchaseKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """A provisioning model that this provider's configuration may list in
    `purchase`. Written as the option's name."""

    var _v: UInt8

    # `on-demand`: the standard provisioning model.
    comptime OnDemand = PurchaseKind(_v=0)
    # `spot`: Spot VMs, which the cloud may preempt.
    comptime Spot = PurchaseKind(_v=1)

    def name(self) -> String:
        """The option as the configuration spells it."""
        if self._v == 0:
            return "on-demand"
        return "spot"

    @staticmethod
    def parse(text: String) raises SettingsError -> Self:
        """The option the configuration spells `text`. Raises
        `SettingsError.Purchase` when it is neither `on-demand` nor `spot`."""
        if text == "on-demand":
            return Self.OnDemand
        if text == "spot":
            return Self.Spot
        raise SettingsError.Purchase(text)

    def purchase(self) -> Purchase:
        """The purchase option an offer of this kind states."""
        if self._v == 0:
            return Purchase.OnDemand()
        return Purchase.Spot()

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
        """Writes `name()`."""
        writer.write(self.name())


trait GceApi(Copyable, Movable, Deinitable):
    """The calls of the provider. Every call blocks, answers or fails within
    the client's bound (`ApiError.Timeout` when it runs out), and makes exactly
    one request; a catalog list is one walk over every page that it hides,
    never cut short in silence (a walk that ends early, or an aggregated list
    that names an unreachable scope, is `ApiError.Incomplete`). Nothing is
    retried here, and a failure is never an empty answer. The catalog's calls
    only read. The launch side, the last five calls, holds no logic: one call
    of the cloud each, and `insert_instance` and `delete_instance` are the
    only calls that change anything."""

    def machine_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
        """Every machine type of `project` in each of `zones`, one record per
        type and zone (`machineTypes.aggregatedList`, every page)."""
        ...

    def accelerator_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[AcceleratorTypeInfo]:
        """Every accelerator type of `project` in each of `zones`, one record
        per type and zone (`acceleratorTypes.aggregatedList`, every page)."""
        ...

    def prices(self, region: Region) raises ApiError -> List[SkuPrice]:
        """The on-demand and Spot price of every core, memory and accelerator
        SKU of the Compute Engine service offered in `region`
        (`services.skus.list`, every page)."""
        ...

    def region_quotas(self, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
        """The quotas of `project` in `region` (`regions.get`, its
        `quotas`)."""
        ...

    def insert_instance(self, request: InsertRequest) raises ApiError -> Operation:
        """Inserts one instance (`instances.insert` with the request's
        `requestId`) and answers the zone operation the cloud started for it.
        A repeat with the same `requestId` within the cloud's window answers
        the first insert's operation and inserts nothing. A name taken already
        is the reason `alreadyExists`. A failure that is not a cloud answer (a
        timeout, a transport error) may have inserted the instance."""
        ...

    def get_instance(self, instance: InstanceRef) raises ApiError -> Instance:
        """Reads one instance (`instances.get`). An instance the cloud does
        not know is the reason `notFound`."""
        ...

    def delete_instance(self, instance: InstanceRef) raises ApiError -> Operation:
        """Deletes one instance (`instances.delete`) and answers the zone
        operation the cloud started for it; an instance the cloud does not
        know is the reason `notFound`."""
        ...

    def list_instances(self, filter: ListFilter) raises ApiError -> InstancePage:
        """One page of the instances of every zone of the project that carry
        the filter's labels (`instances.aggregatedList` with a label `filter`
        and the page token), of every status the cloud still shows. The caller
        asks for the next page with `InstancePage.next_page_token`."""
        ...

    def get_operation(self, operation: OperationRef) raises ApiError -> Operation:
        """Reads one zone operation (`zoneOperations.get`)."""
        ...
