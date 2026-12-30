# =============================================================================
# http_gce.mojo: the real client of the port: `HttpGce` makes each call of
# `GceApi` as one JSON request over `https` (or one walk over the pages of one
# list), and reads the answer into the crate's own records.
#
# The port of `http.rs` of the Rust crate js-provider-gce. The endpoints,
# the token, the error of a failed call and the read of an answer are in
# `http_call.mojo`, `credential.mojo`, `http_error.mojo` and `http_json.mojo`;
# the reads of the catalog are `http_catalog.mojo` and `http_skus.mojo`, the
# launch side `http_launch.mojo`.
#
# A call is made once and never retried; the caller decides. A copy of the
# client is the same client. No written form, error or log line holds an access
# token, a private key, an assertion or the boot payload of an instance.
# =============================================================================

from .api import GceApi
from .credential import Credentials, TokenTime
from .error import ApiError
from .http_call import Cloud, Endpoints, SetupError
from .http_catalog import read_accelerator_types, read_machine_types, read_region_quotas
from .http_launch import delete, insert, list_instances, read_instance, read_operation
from .http_skus import COMPUTE_ENGINE_SERVICE, read_prices
from .launch import InsertRequest, Instance, InstancePage, InstanceRef, ListFilter, Operation, OperationRef
from .model import AcceleratorTypeInfo, MachineTypeInfo, Project, QuotaMetric, Region, SkuPrice, Zone


struct HttpGce(GceApi, Copyable, Movable, Writable):
    """The cloud over HTTP, with the credential of `Credentials`. Written as
    `HttpGce`, never with an address or a credential."""

    var _cloud: Cloud

    def __init__(out self, var cloud: Cloud):
        self._cloud = cloud^

    @staticmethod
    def new(
        credentials: Credentials, var endpoints: Endpoints, limit_ms: Int, time: TokenTime
    ) raises SetupError -> Self:
        """A client calling `endpoints` with `credentials`, each call bound by
        `limit_ms` milliseconds, reading the clock of `time` for the expiry of
        its tokens.

        Raises `SetupError` when the TLS roots or the token transport cannot
        be set up."""
        return Self(Cloud.new(credentials, endpoints^, limit_ms, time))

    def machine_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
        """`machineTypes.aggregatedList`, every page."""
        return read_machine_types(self._cloud, project, zones)

    def accelerator_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[AcceleratorTypeInfo]:
        """`acceleratorTypes.aggregatedList`, every page."""
        return read_accelerator_types(self._cloud, project, zones)

    def prices(self, region: Region) raises ApiError -> List[SkuPrice]:
        """`services.skus.list`, every page."""
        return read_prices(self._cloud, region)

    def region_quotas(self, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
        """`regions.get`, its `quotas`."""
        return read_region_quotas(self._cloud, project, region)

    def insert_instance(self, request: InsertRequest) raises ApiError -> Operation:
        """`instances.insert`."""
        return insert(self._cloud, request)

    def get_instance(self, instance: InstanceRef) raises ApiError -> Instance:
        """`instances.get`."""
        return read_instance(self._cloud, instance)

    def delete_instance(self, instance: InstanceRef) raises ApiError -> Operation:
        """`instances.delete`."""
        return delete(self._cloud, instance)

    def list_instances(self, filter: ListFilter) raises ApiError -> InstancePage:
        """One page of `instances.aggregatedList`."""
        return list_instances(self._cloud, filter)

    def get_operation(self, operation: OperationRef) raises ApiError -> Operation:
        """`zoneOperations.get`."""
        return read_operation(self._cloud, operation)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `HttpGce` and nothing else."""
        writer.write("HttpGce")
