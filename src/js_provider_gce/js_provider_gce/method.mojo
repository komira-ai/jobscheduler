# =============================================================================
# method.mojo: the nine calls of the cloud, named by the cloud's API method.
#
# The port of `Method` of `api.rs` of the Rust crate js-provider-gce. It is in
# a module of its own so that `error.mojo` (which names the method of a failed
# call) and `api.mojo` (whose calls fail with an `ApiError`) do not import each
# other; `api.mojo` re-exports it.
# =============================================================================


@fieldwise_init
struct Method(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """One call of `GceApi`, named by the cloud's API method. Written as the
    method's name."""

    var _v: UInt8

    # `GceApi.machine_types`: Compute Engine `machineTypes.aggregatedList`.
    comptime MachineTypes = Method(_v=0)
    # `GceApi.accelerator_types`: Compute Engine `acceleratorTypes.aggregatedList`.
    comptime AcceleratorTypes = Method(_v=1)
    # `GceApi.prices`: the Cloud Billing Catalog API's `services.skus.list`.
    comptime Prices = Method(_v=2)
    # `GceApi.region_quotas`: Compute Engine `regions.get`.
    comptime RegionQuotas = Method(_v=3)
    # `GceApi.insert_instance`: Compute Engine `instances.insert`.
    comptime InsertInstance = Method(_v=4)
    # `GceApi.get_instance`: Compute Engine `instances.get`.
    comptime GetInstance = Method(_v=5)
    # `GceApi.delete_instance`: Compute Engine `instances.delete`.
    comptime DeleteInstance = Method(_v=6)
    # `GceApi.list_instances`: Compute Engine `instances.aggregatedList`.
    comptime ListInstances = Method(_v=7)
    # `GceApi.get_operation`: Compute Engine `zoneOperations.get`.
    comptime GetOperation = Method(_v=8)

    def name(self) -> String:
        """The API method's name, as the cloud spells it."""
        if self._v == 0:
            return "machineTypes.aggregatedList"
        if self._v == 1:
            return "acceleratorTypes.aggregatedList"
        if self._v == 2:
            return "services.skus.list"
        if self._v == 3:
            return "regions.get"
        if self._v == 4:
            return "instances.insert"
        if self._v == 5:
            return "instances.get"
        if self._v == 6:
            return "instances.delete"
        if self._v == 7:
            return "instances.aggregatedList"
        return "zoneOperations.get"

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
