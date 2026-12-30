# =============================================================================
# fake.mojo: `GceApi` over memory, for tests of code that calls the port: one
# project's answers, built by hand from the documented response shapes, with
# failures scripted per method.
#
# The port of `fake.rs` of the Rust crate js-provider-gce. It holds no project
# id, key or endpoint of a real project. It answers every project it is asked
# for with the same data, and the machine and accelerator types of every zone
# it holds whatever zones are asked for (the calls it records say what was
# asked).
#
# It also holds the instances of the launch side: the ones this fake inserted
# and the ones someone else did, which a label list shows, and the zone
# operations an insert or a delete starts. An insert with a `requestId` the
# fake still remembers answers the first insert's operation and inserts
# nothing, as the cloud does within its window.
#
# A copy of a `FakeGce` is the same project: the state is behind an
# `ArcPointer` and one lock, taken once by each call and given back on every
# path. The setters return nothing (Mojo has no chaining here): a test writes
# one statement for each.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from .api import GceApi
from .error import ApiError, ErrorReason
from .launch import (
    InsertRequest,
    Instance,
    InstanceId,
    InstanceKey,
    InstanceRef,
    InstanceStatus,
    InstancePage,
    Label,
    ListFilter,
    Operation,
    OperationRef,
    OperationStatus,
)
from .method import Method
from .model import (
    AcceleratorTypeInfo,
    AcceleratorTypeName,
    MachineTypeInfo,
    Project,
    QuotaMetric,
    Region,
    SkuPrice,
    Zone,
)


def _project_eq(a: Optional[Project], b: Optional[Project]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


def _region_eq(a: Optional[Region], b: Optional[Region]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


@fieldwise_init
struct Call(Copyable, Movable, Equatable):
    """One call the fake answered or failed: the method, the project and the
    region asked for (none for a call that names none), and the zones asked
    for (the zone of the instance or operation, for a call of the launch side
    that names one)."""

    # The method.
    var method: Method
    # The project, for a Compute Engine call.
    var project: Optional[Project]
    # The region, for a price or quota call.
    var region: Optional[Region]
    # The zones, for a machine or accelerator type call, or the zone of a launch call.
    var zones: List[Zone]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.method != other.method
            or not _project_eq(self.project, other.project)
            or not _region_eq(self.region, other.region)
            or len(self.zones) != len(other.zones)
        ):
            return False
        for i in range(len(self.zones)):
            if self.zones[i] != other.zones[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct _RegionSkus(Copyable, Movable):
    var region: Region
    var skus: List[SkuPrice]


@fieldwise_init
struct _RegionMetrics(Copyable, Movable):
    var region: Region
    var metrics: List[QuotaMetric]


@fieldwise_init
struct _Scripted(Copyable, Movable):
    """The errors scripted for one method, in the order they are taken."""

    var method: Method
    var errors: List[ApiError]


@fieldwise_init
struct _Seen(Copyable, Movable):
    """An operation by the text that names it: a request id or an operation
    name."""

    var key: String
    var operation: Operation


def _scripted_at(mut table: List[_Scripted], method: Method) -> Int:
    """The position of the queue of `method`, made when there is none."""
    for i in range(len(table)):
        if table[i].method == method:
            return i
    table.append(_Scripted(method, List[ApiError]()))
    return len(table) - 1


def _take(mut table: List[_Scripted], method: Method) -> Optional[ApiError]:
    """The first error scripted for `method`, taken out."""
    for i in range(len(table)):
        if table[i].method == method and len(table[i].errors) > 0:
            return Optional[ApiError](table[i].errors.pop(0))
    return Optional[ApiError]()


def _page_start(token: Optional[String]) -> Int:
    """The first row of the page a token names: `page-<n>` is row `n`, and
    anything else is the first page."""
    if not token:
        return 0
    var text = token.value()
    if not text.startswith("page-"):
        return 0
    var digits = text.as_bytes()[5:]
    if len(digits) == 0:
        return 0
    var at = 0
    for b in digits:
        if b < 0x30 or b > 0x39:
            return 0
        if at > (Int.MAX - 9) // 10:
            return 0
        at = at * 10 + Int(b - 0x30)
    return at


struct _State(Movable):
    var machine_types: List[MachineTypeInfo]
    var accelerator_types: List[AcceleratorTypeInfo]
    var prices: List[_RegionSkus]
    var quotas: List[_RegionMetrics]
    var next: List[_Scripted]
    var always: List[_Scripted]
    var calls: List[Call]
    var any_next: List[ApiError]
    var lose_after: List[_Scripted]
    var instances: List[Instance]
    var inserts: List[InsertRequest]
    var deletes: Int
    var request_ids: List[_Seen]
    var operations: List[_Seen]
    var failing_operations: List[ErrorReason]
    var next_id: UInt64
    var next_operation: UInt64
    var page_size: Optional[Int]
    var fail_page: Optional[Int]
    var unreachable: Bool
    var read_after_delete: List[ApiError]
    var read_armed: List[ApiError]

    def __init__(out self):
        self.machine_types = List[MachineTypeInfo]()
        self.accelerator_types = List[AcceleratorTypeInfo]()
        self.prices = List[_RegionSkus]()
        self.quotas = List[_RegionMetrics]()
        self.next = List[_Scripted]()
        self.always = List[_Scripted]()
        self.calls = List[Call]()
        self.any_next = List[ApiError]()
        self.lose_after = List[_Scripted]()
        self.instances = List[Instance]()
        self.inserts = List[InsertRequest]()
        self.deletes = 0
        self.request_ids = List[_Seen]()
        self.operations = List[_Seen]()
        self.failing_operations = List[ErrorReason]()
        self.next_id = 0
        self.next_operation = 0
        self.page_size = Optional[Int]()
        self.fail_page = Optional[Int]()
        self.unreachable = False
        self.read_after_delete = List[ApiError]()
        self.read_armed = List[ApiError]()

    def begin(mut self, var call: Call) -> Optional[ApiError]:
        """Records `call` and takes the failure scripted for it: the next call
        of any kind first, then the next of this method, then the standing
        one."""
        var method = call.method
        self.calls.append(call^)
        if len(self.any_next) > 0:
            return Optional[ApiError](self.any_next.pop(0))
        var queued = _take(self.next, method)
        if queued:
            return queued^
        for i in range(len(self.always)):
            if self.always[i].method == method:
                return Optional[ApiError](self.always[i].errors[0].copy())
        return Optional[ApiError]()

    def finish(mut self, method: Method) raises ApiError:
        """Fails with the error scripted to be lost after `method`: the call
        has taken effect and the caller is told the error."""
        var lost = _take(self.lose_after, method)
        if lost:
            raise lost.take()

    def operation(mut self, project: Project, zone: Zone, var target: Optional[InstanceId]) -> Operation:
        """A new operation in `zone` of `project`, pending, about `target`."""
        self.next_operation += 1
        return Operation(
            reference=OperationRef(project.copy(), zone.copy(), String("operation-", self.next_operation)),
            status=OperationStatus.Pending,
            target_id=target^,
            error_codes=List[ErrorReason](),
        )

    def position(self, instance: InstanceRef) -> Optional[Int]:
        """The position of the instance `instance` names, in its zone."""
        for i in range(len(self.instances)):
            var row = self.instances[i].copy()
            var same = False
            if instance.instance.by_id:
                same = row.id.as_str() == instance.instance.as_str()
            else:
                same = row.name == instance.instance.as_str()
            if same and row.zone == instance.zone:
                return Optional[Int](i)
        return Optional[Int]()

    def remember(mut self, name: String, done: Operation):
        """Keeps `done` as what a read of the operation `name` shows."""
        for i in range(len(self.operations)):
            if self.operations[i].key == name:
                self.operations[i].operation = done.copy()
                return
        self.operations.append(_Seen(name, done.copy()))

    def insert(mut self, request: InsertRequest) raises ApiError -> Operation:
        """Inserts what `request` asks for and answers its operation, as it was
        when the insert answered; the operation as a later read shows it is
        kept."""
        for seen in self.request_ids:
            if seen.key == request.request_id.as_str():
                return seen.operation.copy()
        for row in self.instances:
            if row.name == request.name.as_str() and row.zone == request.zone:
                raise ApiError.answered("alreadyExists")
        var target = Optional[InstanceId]()
        var failing = Optional[ErrorReason]()
        if len(self.failing_operations) > 0:
            failing = Optional[ErrorReason](self.failing_operations.pop(0))
        else:
            self.next_id += 1
            var id = InstanceId.numbered(self.next_id)
            self.instances.append(
                Instance(
                    id=id.copy(),
                    name=request.name.as_str(),
                    status=InstanceStatus.Provisioning(),
                    labels=request.labels.copy(),
                    machine_type=request.machine_type.copy(),
                    zone=request.zone.copy(),
                )
            )
            self.inserts.append(request.copy())
            target = Optional[InstanceId](id^)
        var answer = self.operation(request.project, request.zone, target^)
        var done = answer.copy()
        done.status = OperationStatus.Done
        if failing:
            done.error_codes.append(failing.take())
        var replaced = False
        for i in range(len(self.request_ids)):
            if self.request_ids[i].key == request.request_id.as_str():
                self.request_ids[i].operation = answer.copy()
                replaced = True
        if not replaced:
            self.request_ids.append(_Seen(request.request_id.as_str(), answer.copy()))
        self.remember(answer.reference.name, done)
        return answer^


struct _Cell(Movable):
    """The lock and what it guards, shared by the copies of one fake."""

    var mutex: SpinMutex
    var state: _State

    def __init__(out self):
        self.mutex = SpinMutex()
        self.state = _State()


def _launch_call(method: Method, project: Project, zone: Optional[Zone]) -> Call:
    """The record of a launch-side call of `method` in `zone` of `project`."""
    var zones = List[Zone]()
    if zone:
        zones.append(zone.value().copy())
    return Call(method, Optional[Project](project.copy()), Optional[Region](), zones^)


struct FakeGce(GceApi, Copyable, Movable):
    """One project in memory. The answers are in the order they were added, as
    a cloud's answers are in its own order; instances are listed in the order
    they were inserted or added, whatever their status. A copy is the same
    project."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        """A project with nothing in it: every list is empty and every region
        has no quota."""
        self._cell = ArcPointer[_Cell](_Cell())

    def add_machine_type(self, var info: MachineTypeInfo):
        """Adds a machine type in one zone to `machineTypes.aggregatedList`."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.machine_types.append(info^)
        cell.mutex.unlock()

    def add_accelerator_type(self, name: String, zone: Zone, max_per_instance: UInt32):
        """Offers the accelerator type `name` in `zone`, at most
        `max_per_instance` to a machine (`acceleratorTypes.aggregatedList`)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.accelerator_types.append(
            AcceleratorTypeInfo(AcceleratorTypeName(name), zone.copy(), max_per_instance)
        )
        cell.mutex.unlock()

    def add_price(self, region: Region, var price: SkuPrice):
        """Adds a SKU to the prices of `region` (`services.skus.list`)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        for i in range(len(cell.state.prices)):
            if cell.state.prices[i].region == region:
                cell.state.prices[i].skus.append(price^)
                cell.mutex.unlock()
                return
        var skus = List[SkuPrice]()
        skus.append(price^)
        cell.state.prices.append(_RegionSkus(region.copy(), skus^))
        cell.mutex.unlock()

    def add_quota(self, region: Region, var metric: QuotaMetric):
        """Adds a quota metric to `region` (`regions.get`)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        for i in range(len(cell.state.quotas)):
            if cell.state.quotas[i].region == region:
                cell.state.quotas[i].metrics.append(metric^)
                cell.mutex.unlock()
                return
        var metrics = List[QuotaMetric]()
        metrics.append(metric^)
        cell.state.quotas.append(_RegionMetrics(region.copy(), metrics^))
        cell.mutex.unlock()

    def fail_next(self, method: Method, var error: ApiError):
        """Makes the next call of `method` fail with `error`, nothing having
        happened; several queue in order. With `ApiError.answered(reason)` it
        is the cloud refusing the call with that reason."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var at = _scripted_at(cell.state.next, method)
        cell.state.next[at].errors.append(error^)
        cell.mutex.unlock()

    def fail_always(self, method: Method, var error: ApiError):
        """Makes every call of `method` fail with `error`, after any
        `fail_next`."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var at = _scripted_at(cell.state.always, method)
        cell.state.always[at].errors.clear()
        cell.state.always[at].errors.append(error^)
        cell.mutex.unlock()

    def fail_next_call(self, var error: ApiError):
        """Makes the next call of any kind fail with `error`, nothing having
        happened; several queue in order. It is the call whose answer was lost
        before it landed."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.any_next.append(error^)
        cell.mutex.unlock()

    def lose_after_next(self, method: Method, var error: ApiError):
        """Makes the next call of `method` take effect and then answer
        `error`: the answer is lost after the call landed. Several queue in
        order."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var at = _scripted_at(cell.state.lose_after, method)
        cell.state.lose_after[at].errors.append(error^)
        cell.mutex.unlock()

    def fail_next_operation(self, code: String):
        """Makes the operation of the next insert that is not a repeat finish
        with the error `code` (such as `ZONE_RESOURCE_POOL_EXHAUSTED`): the
        insert answers a pending operation, inserts no instance, and a read of
        the operation shows it done with that error. Several queue in order."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.failing_operations.append(ErrorReason.new(code))
        cell.mutex.unlock()

    def fail_read_after_next_delete(self, var error: ApiError):
        """Makes the first `get_instance` after the next `delete_instance`
        that takes effect fail with `error`. Several queue in order, one per
        delete."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.read_after_delete.append(error^)
        cell.mutex.unlock()

    def paginate(self, size: Int):
        """Makes `list_instances` answer in pages of `size` instances (at
        least one): each page names the token of the next, which the caller
        follows."""
        ref cell = self._cell[]
        cell.mutex.lock()
        if size < 1:
            cell.state.page_size = Optional[Int](1)
        else:
            cell.state.page_size = Optional[Int](size)
        cell.mutex.unlock()

    def fail_page(self, page: Int):
        """Makes the next `list_instances` that asks for the page `page` (the
        first is 1) fail with `ApiError.Incomplete`. It fails one call."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.fail_page = Optional[Int](page)
        cell.mutex.unlock()

    def answer_unreachable_once(self):
        """Makes the next `list_instances` answer a page that names a scope it
        could not reach."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.unreachable = True
        cell.mutex.unlock()

    def forget_request_ids(self):
        """Makes the fake forget every `requestId` it has seen, as the cloud
        does after its window: the same request id inserts again."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.request_ids.clear()
        cell.mutex.unlock()

    def add_instance(self, var instance: Instance):
        """Adds an instance that someone else inserted. It is not counted in
        `inserted`."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.state.instances.append(instance^)
        cell.mutex.unlock()

    def set_status(self, id: InstanceId, var status: InstanceStatus):
        """Puts the instance `id` in `status`; nothing happens when there is
        none."""
        ref cell = self._cell[]
        cell.mutex.lock()
        for i in range(len(cell.state.instances)):
            if cell.state.instances[i].id == id:
                cell.state.instances[i].status = status.copy()
        cell.mutex.unlock()

    def remove_instance(self, id: InstanceId):
        """Makes the cloud forget the instance `id`: a read of it answers
        `notFound`."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var kept = List[Instance]()
        for row in cell.state.instances:
            if row.id != id:
                kept.append(row.copy())
        cell.state.instances = kept^
        cell.mutex.unlock()

    def instances(self) -> List[Instance]:
        """Every instance the fake holds, in order."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.state.instances.copy()
        cell.mutex.unlock()
        return out^

    def inserts(self) -> List[InsertRequest]:
        """Every insert that created an instance, in order. A repeat of a
        request id is not in it."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.state.inserts.copy()
        cell.mutex.unlock()
        return out^

    def inserted(self) -> Int:
        """How many instances the fake inserted."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = len(cell.state.inserts)
        cell.mutex.unlock()
        return out

    def deletes(self) -> Int:
        """How many delete calls reached the fake and took effect (a call that
        failed before it was sent does not count; one whose answer was lost
        does)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.state.deletes
        cell.mutex.unlock()
        return out

    def calls(self) -> List[Call]:
        """Every call made so far, in order, failed ones included."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.state.calls.copy()
        cell.mutex.unlock()
        return out^

    def methods(self) -> List[Method]:
        """Every method called so far, in order, failed calls included."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = List[Method]()
        for call in cell.state.calls:
            out.append(call.method)
        cell.mutex.unlock()
        return out^

    def machine_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
        """Every machine type added, whatever zones are asked for."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var call = Call(Method.MachineTypes, Optional[Project](project.copy()), Optional[Region](), zones.copy())
        var failed = cell.state.begin(call^)
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var value = cell.state.machine_types.copy()
        try:
            cell.state.finish(Method.MachineTypes)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return value^

    def accelerator_types(self, project: Project, zones: List[Zone]) raises ApiError -> List[AcceleratorTypeInfo]:
        """Every accelerator type added, whatever zones are asked for."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var call = Call(Method.AcceleratorTypes, Optional[Project](project.copy()), Optional[Region](), zones.copy())
        var failed = cell.state.begin(call^)
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var value = cell.state.accelerator_types.copy()
        try:
            cell.state.finish(Method.AcceleratorTypes)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return value^

    def prices(self, region: Region) raises ApiError -> List[SkuPrice]:
        """The SKUs added for `region`; none when there are none."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var call = Call(Method.Prices, Optional[Project](), Optional[Region](region.copy()), List[Zone]())
        var failed = cell.state.begin(call^)
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var value = List[SkuPrice]()
        for entry in cell.state.prices:
            if entry.region == region:
                value = entry.skus.copy()
        try:
            cell.state.finish(Method.Prices)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return value^

    def region_quotas(self, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
        """The quota metrics added for `region`; none when there are none."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var call = Call(
            Method.RegionQuotas, Optional[Project](project.copy()), Optional[Region](region.copy()), List[Zone]()
        )
        var failed = cell.state.begin(call^)
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var value = List[QuotaMetric]()
        for entry in cell.state.quotas:
            if entry.region == region:
                value = entry.metrics.copy()
        try:
            cell.state.finish(Method.RegionQuotas)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return value^

    def insert_instance(self, request: InsertRequest) raises ApiError -> Operation:
        """Inserts the instance, or answers the first insert's operation for a
        request id it still remembers."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var failed = cell.state.begin(
            _launch_call(Method.InsertInstance, request.project, Optional[Zone](request.zone.copy()))
        )
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        try:
            var operation = cell.state.insert(request)
            cell.state.finish(Method.InsertInstance)
            cell.mutex.unlock()
            return operation^
        except error:
            cell.mutex.unlock()
            raise error^

    def get_instance(self, instance: InstanceRef) raises ApiError -> Instance:
        """Reads the instance by name or id within its zone; `notFound` when
        the zone holds none."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var failed = cell.state.begin(
            _launch_call(Method.GetInstance, instance.project, Optional[Zone](instance.zone.copy()))
        )
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        if len(cell.state.read_armed) > 0:
            var armed = cell.state.read_armed.pop(0)
            cell.mutex.unlock()
            raise armed^
        var at = cell.state.position(instance)
        if not at:
            cell.mutex.unlock()
            raise ApiError.answered("notFound")
        var row = cell.state.instances[at.value()].copy()
        try:
            cell.state.finish(Method.GetInstance)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return row^

    def delete_instance(self, instance: InstanceRef) raises ApiError -> Operation:
        """Deletes the instance: it is `Stopping` from then on, and the
        operation of the delete reads done; `notFound` when the zone holds
        none."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var failed = cell.state.begin(
            _launch_call(Method.DeleteInstance, instance.project, Optional[Zone](instance.zone.copy()))
        )
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var at = cell.state.position(instance)
        if not at:
            cell.mutex.unlock()
            raise ApiError.answered("notFound")
        cell.state.deletes += 1
        cell.state.instances[at.value()].status = InstanceStatus.Stopping()
        var target = Optional[InstanceId](cell.state.instances[at.value()].id.copy())
        var operation = cell.state.operation(instance.project, instance.zone, target^)
        var done = operation.copy()
        done.status = OperationStatus.Done
        cell.state.remember(operation.reference.name, done)
        if len(cell.state.read_after_delete) > 0:
            cell.state.read_armed.append(cell.state.read_after_delete.pop(0))
        try:
            cell.state.finish(Method.DeleteInstance)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return operation^

    def list_instances(self, filter: ListFilter) raises ApiError -> InstancePage:
        """One page of the instances that carry every label of the filter, in
        pages of the size `paginate` set (one page without it)."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var failed = cell.state.begin(_launch_call(Method.ListInstances, filter.project, Optional[Zone]()))
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var rows = List[Instance]()
        for row in cell.state.instances:
            var all = True
            for wanted in filter.labels:
                var has = False
                for label in row.labels:
                    if label == wanted:
                        has = True
                        break
                if not has:
                    all = False
                    break
            if all:
                rows.append(row.copy())
        var start = _page_start(filter.page_token)
        var size = len(rows) + 1
        if cell.state.page_size:
            size = cell.state.page_size.value()
        var page = start // size + 1
        if cell.state.fail_page and cell.state.fail_page.value() == page:
            cell.state.fail_page = Optional[Int]()
            cell.mutex.unlock()
            raise ApiError.Incomplete()
        var end = len(rows)
        if size < len(rows) - start:
            end = start + size
        var items = List[Instance]()
        for i in range(start, end):
            items.append(rows[i].copy())
        var next_page_token = Optional[String]()
        if end < len(rows):
            next_page_token = Optional[String](String("page-", end))
        var unreachable = cell.state.unreachable
        cell.state.unreachable = False
        try:
            cell.state.finish(Method.ListInstances)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return InstancePage(items^, next_page_token^, unreachable)

    def get_operation(self, operation: OperationRef) raises ApiError -> Operation:
        """Reads the operation an insert or a delete started: done after the
        call that started it; `notFound` for a name it did not make."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var failed = cell.state.begin(
            _launch_call(Method.GetOperation, operation.project, Optional[Zone](operation.zone.copy()))
        )
        if failed:
            cell.mutex.unlock()
            raise failed.take()
        var found = Optional[Operation]()
        for seen in cell.state.operations:
            if seen.key == operation.name:
                found = Optional[Operation](seen.operation.copy())
        if not found:
            cell.mutex.unlock()
            raise ApiError.answered("notFound")
        try:
            cell.state.finish(Method.GetOperation)
        except error:
            cell.mutex.unlock()
            raise error^
        cell.mutex.unlock()
        return found.take()
