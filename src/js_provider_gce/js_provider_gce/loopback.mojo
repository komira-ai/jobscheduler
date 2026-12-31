# =============================================================================
# loopback.mojo: a canned HTTP server on 127.0.0.1 and one call of the real
# client against it, for the tests of the client.
#
# `CannedServer`, `Reply` and `Seen` are those of `js_provider_lambdalabs`
# (see its `loopback.mojo`): a server on an ephemeral port that answers each
# route with the replies it was given and records every request it parsed. The
# real client blocks its thread, so `ask` makes one call of an `HttpGce` on a
# second thread while the first steps the server, and joins both.
#
# This is test infrastructure, not a product path; it ships in the package
# because the tests of the packages that call the cloud use it too.
# =============================================================================

from js_provider_lambdalabs.loopback import CannedServer, Reply, Seen, ServerLeg

from .error import ApiError
from .http_gce import HttpGce
from .launch import InsertRequest, Instance, InstancePage, InstanceRef, ListFilter, Operation, OperationRef
from .model import AcceleratorTypeInfo, MachineTypeInfo, Project, QuotaMetric, Region, SkuPrice, Zone


struct Ask(Copyable, Movable):
    """One call of the client: which, and its arguments."""

    # Which call: one of the constants below.
    var kind: Int
    var project: Optional[Project]
    var zones: List[Zone]
    var region: Optional[Region]
    var insert_request: Optional[InsertRequest]
    var instance: Optional[InstanceRef]
    var filter: Optional[ListFilter]
    var reference: Optional[OperationRef]

    # `machine_types`.
    comptime MACHINE_TYPES: Int = 0
    # `accelerator_types`.
    comptime ACCELERATOR_TYPES: Int = 1
    # `prices`.
    comptime PRICES: Int = 2
    # `region_quotas`.
    comptime REGION_QUOTAS: Int = 3
    # `insert_instance`.
    comptime INSERT: Int = 4
    # `get_instance`.
    comptime GET: Int = 5
    # `delete_instance`.
    comptime DELETE: Int = 6
    # `list_instances`.
    comptime LIST: Int = 7
    # `get_operation`.
    comptime OPERATION: Int = 8

    def __init__(out self, kind: Int):
        self.kind = kind
        self.project = Optional[Project]()
        self.zones = List[Zone]()
        self.region = Optional[Region]()
        self.insert_request = Optional[InsertRequest]()
        self.instance = Optional[InstanceRef]()
        self.filter = Optional[ListFilter]()
        self.reference = Optional[OperationRef]()

    @staticmethod
    def machine_types(project: Project, zones: List[Zone]) -> Self:
        """`machine_types` of `project` in `zones`."""
        var out = Self(Self.MACHINE_TYPES)
        out.project = Optional[Project](project.copy())
        out.zones = zones.copy()
        return out^

    @staticmethod
    def accelerator_types(project: Project, zones: List[Zone]) -> Self:
        """`accelerator_types` of `project` in `zones`."""
        var out = Self(Self.ACCELERATOR_TYPES)
        out.project = Optional[Project](project.copy())
        out.zones = zones.copy()
        return out^

    @staticmethod
    def prices(region: Region) -> Self:
        """`prices` of `region`."""
        var out = Self(Self.PRICES)
        out.region = Optional[Region](region.copy())
        return out^

    @staticmethod
    def region_quotas(project: Project, region: Region) -> Self:
        """`region_quotas` of `region` in `project`."""
        var out = Self(Self.REGION_QUOTAS)
        out.project = Optional[Project](project.copy())
        out.region = Optional[Region](region.copy())
        return out^

    @staticmethod
    def insert(request: InsertRequest) -> Self:
        """`insert_instance` of `request`."""
        var out = Self(Self.INSERT)
        out.insert_request = Optional[InsertRequest](request.copy())
        return out^

    @staticmethod
    def get(instance: InstanceRef) -> Self:
        """`get_instance` of `instance`."""
        var out = Self(Self.GET)
        out.instance = Optional[InstanceRef](instance.copy())
        return out^

    @staticmethod
    def delete(instance: InstanceRef) -> Self:
        """`delete_instance` of `instance`."""
        var out = Self(Self.DELETE)
        out.instance = Optional[InstanceRef](instance.copy())
        return out^

    @staticmethod
    def list(filter: ListFilter) -> Self:
        """`list_instances` of `filter`."""
        var out = Self(Self.LIST)
        out.filter = Optional[ListFilter](filter.copy())
        return out^

    @staticmethod
    def operation(reference: OperationRef) -> Self:
        """`get_operation` of `reference`."""
        var out = Self(Self.OPERATION)
        out.reference = Optional[OperationRef](reference.copy())
        return out^


struct Asked(Movable):
    """What one call of the client got: the error it raised, or the answer of
    the call that was made."""

    # The error the call raised, if it did.
    var error: Optional[ApiError]
    # What `machine_types` returned.
    var machine_types: List[MachineTypeInfo]
    # What `accelerator_types` returned.
    var accelerator_types: List[AcceleratorTypeInfo]
    # What `prices` returned.
    var prices: List[SkuPrice]
    # What `region_quotas` returned.
    var quotas: List[QuotaMetric]
    # What `insert_instance`, `delete_instance` or `get_operation` returned.
    var operation: Optional[Operation]
    # What `get_instance` returned.
    var instance: Optional[Instance]
    # What `list_instances` returned.
    var page: Optional[InstancePage]

    def __init__(out self):
        self.error = Optional[ApiError]()
        self.machine_types = List[MachineTypeInfo]()
        self.accelerator_types = List[AcceleratorTypeInfo]()
        self.prices = List[SkuPrice]()
        self.quotas = List[QuotaMetric]()
        self.operation = Optional[Operation]()
        self.instance = Optional[Instance]()
        self.page = Optional[InstancePage]()


struct _Leg(ServerLeg):
    """The client half of `ask`: one call."""

    var api: HttpGce
    var call: Ask
    var asked: Asked

    def __init__(out self, var api: HttpGce, var call: Ask):
        self.api = api^
        self.call = call^
        self.asked = Asked()

    def take(mut self) -> Asked:
        var out = self.asked^
        self.asked = Asked()
        return out^

    def run(mut self) raises:
        try:
            var kind = self.call.kind
            if kind == Ask.MACHINE_TYPES:
                self.asked.machine_types = self.api.machine_types(self.call.project.value(), self.call.zones)
            elif kind == Ask.ACCELERATOR_TYPES:
                self.asked.accelerator_types = self.api.accelerator_types(self.call.project.value(), self.call.zones)
            elif kind == Ask.PRICES:
                self.asked.prices = self.api.prices(self.call.region.value())
            elif kind == Ask.REGION_QUOTAS:
                self.asked.quotas = self.api.region_quotas(self.call.project.value(), self.call.region.value())
            elif kind == Ask.INSERT:
                self.asked.operation = Optional[Operation](self.api.insert_instance(self.call.insert_request.value()))
            elif kind == Ask.GET:
                self.asked.instance = Optional[Instance](self.api.get_instance(self.call.instance.value()))
            elif kind == Ask.DELETE:
                self.asked.operation = Optional[Operation](self.api.delete_instance(self.call.instance.value()))
            elif kind == Ask.LIST:
                self.asked.page = Optional[InstancePage](self.api.list_instances(self.call.filter.value()))
            else:
                self.asked.operation = Optional[Operation](self.api.get_operation(self.call.reference.value()))
        except e:
            self.asked.error = Optional[ApiError](e^)


def ask(mut server: CannedServer, api: HttpGce, call: Ask) raises -> Asked:
    """Makes one `call` of `api` on a second thread while this thread serves
    it from `server`, and returns what the call got."""
    var leg = _Leg(api.copy(), call.copy())
    server.serve(leg)
    return leg.take()
