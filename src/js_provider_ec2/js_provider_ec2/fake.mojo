# =============================================================================
# fake.mojo: `Ec2Api` over memory, for tests of code that calls the port: one
# region's answers, built by hand from the documented shapes, with failures
# scripted per action. It holds no account id, key or endpoint, and answers
# every region it is asked for with the same data (the calls it records say
# which region was asked). It also holds the instances of the launch side: the
# ones this fake launched and the ones someone else did, which a tag read shows
# and a launch with a repeated client token does not duplicate. It holds the
# capacity reservations a purchase of an offering added with
# `add_block_offering` makes; a repeat of a purchase buys another, as the
# cloud's does.
#
# The port of `fake.rs` of the Rust crate js-provider-ec2. A `FakeEc2` is a
# handle over one state (`ArcPointer`, guarded by a komira `SpinMutex`), and a
# copy of it is the same account: the caller keeps one while the code under
# test holds another. Its methods take `self` and return nothing, where Rust
# chains them.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from .action import Action
from .api import Ec2Api, PurchaseKind
from .error import ApiError
from .launch import (
    BlockPurchase,
    CapacityReservation,
    CapacityReservationId,
    DescribeFilter,
    Instance,
    InstanceId,
    InstanceState,
    ReservationState,
    RunRequest,
    Tag,
)
from .model import (
    BlockOffering,
    InstanceType,
    InstanceTypeInfo,
    Region,
    TypePrice,
    VcpuQuota,
    Zone,
    ZoneOffering,
    ZonePrice,
)
from .quota import QuotaFamily

# How many actions there are.
comptime _ACTIONS: Int = 11


@fieldwise_init
struct Call(Copyable, Movable, Equatable):
    """One call the fake answered or failed: the action and the region asked
    for."""

    # The action.
    var action: Action
    # The region.
    var region: Region

    def __eq__(self, other: Self) -> Bool:
        return self.action == other.action and self.region == other.region

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct _QuotaEntry(Copyable, Movable):
    var family: QuotaFamily
    var purchase: PurchaseKind
    var quota: VcpuQuota


@fieldwise_init
struct _Token(Copyable, Movable):
    var token: String
    var ids: List[InstanceId]


@fieldwise_init
struct _Reserved(Copyable, Movable):
    var reservation: CapacityReservation
    var tags: List[Tag]


struct _State(Movable):
    """The account and what was scripted for it, shared by the handles."""

    var mutex: SpinMutex
    var types: List[InstanceTypeInfo]
    var zones: List[ZoneOffering]
    var on_demand: List[TypePrice]
    var spot: List[ZonePrice]
    var quotas: List[_QuotaEntry]
    var blocks: List[BlockOffering]
    # Per action, the failures of its next calls, first first.
    var next: List[List[ApiError]]
    # Per action, the failure of every call.
    var always: List[Optional[ApiError]]
    var calls: List[Call]
    var block_hours: List[UInt32]
    var actions: List[Action]
    var any_next: List[ApiError]
    # Per action, the errors of the next calls that take effect and then fail.
    var lose_after: List[List[ApiError]]
    var instances: List[Instance]
    var launched: Int
    var run_requests: List[RunRequest]
    var terminates: Int
    var tokens: List[_Token]
    var next_id: UInt64
    var page_size: Optional[Int]
    var fail_page: Optional[Int]
    var read_after_terminate: List[ApiError]
    var read_armed: List[ApiError]
    var reserved: List[_Reserved]
    var purchases: List[BlockPurchase]
    var next_reservation: UInt64
    var bought_as: Optional[ReservationState]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.types = List[InstanceTypeInfo]()
        self.zones = List[ZoneOffering]()
        self.on_demand = List[TypePrice]()
        self.spot = List[ZonePrice]()
        self.quotas = List[_QuotaEntry]()
        self.blocks = List[BlockOffering]()
        self.next = List[List[ApiError]]()
        self.always = List[Optional[ApiError]]()
        self.lose_after = List[List[ApiError]]()
        for _ in range(_ACTIONS):
            self.next.append(List[ApiError]())
            self.always.append(Optional[ApiError]())
            self.lose_after.append(List[ApiError]())
        self.calls = List[Call]()
        self.block_hours = List[UInt32]()
        self.actions = List[Action]()
        self.any_next = List[ApiError]()
        self.instances = List[Instance]()
        self.launched = 0
        self.run_requests = List[RunRequest]()
        self.terminates = 0
        self.tokens = List[_Token]()
        self.next_id = 0
        self.page_size = Optional[Int]()
        self.fail_page = Optional[Int]()
        self.read_after_terminate = List[ApiError]()
        self.read_armed = List[ApiError]()
        self.reserved = List[_Reserved]()
        self.purchases = List[BlockPurchase]()
        self.next_reservation = 0
        self.bought_as = Optional[ReservationState]()


def _begin(mut state: _State, action: Action) -> Optional[ApiError]:
    """Records a call of `action` and takes the failure scripted for it: the
    next call of any kind first, then the next of this action, then the
    standing one."""
    state.actions.append(action)
    if len(state.any_next) > 0:
        return Optional[ApiError](state.any_next.pop(0))
    if len(state.next[action._v]) > 0:
        return Optional[ApiError](state.next[action._v].pop(0))
    return state.always[action._v].copy()


def _finish(mut state: _State, action: Action) -> Optional[ApiError]:
    """The error of an answer scripted to be lost: the call has taken effect
    and the caller is told the error. None when the answer comes."""
    if len(state.lose_after[action._v]) > 0:
        return Optional[ApiError](state.lose_after[action._v].pop(0))
    return Optional[ApiError]()


def _call(mut state: _State, action: Action, region: Region) -> Optional[ApiError]:
    """Records a call of the catalog's `action` for `region`, then `_begin`."""
    state.calls.append(Call(action, region.copy()))
    return _begin(state, action)


def _raise(var failure: Optional[ApiError]) raises ApiError:
    """Raises the error of `failure`."""
    var error = failure.take()
    raise error^


def _held(state: _State, id: InstanceId) -> Bool:
    for row in state.instances:
        if row.id == id:
            return True
    return False


def _has_tags(row: Instance, tags: List[Tag]) -> Bool:
    for tag in tags:
        var found = False
        for held in row.tags:
            if held == tag:
                found = True
        if not found:
            return False
    return True


def _listed(ids: List[InstanceId], id: InstanceId) -> Bool:
    for listed in ids:
        if listed == id:
            return True
    return False


def _launch(mut state: _State, request: RunRequest) -> List[InstanceId]:
    """Launches the instance `request` asks for and answers its id."""
    var id = InstanceId.numbered(state.next_id)
    state.next_id += 1
    state.instances.append(
        Instance(
            id=id,
            state=InstanceState.Pending,
            tags=request.tags.copy(),
            instance_type=request.instance_type.copy(),
            zone=request.zone.copy(),
            image=request.image,
        )
    )
    var ids = List[InstanceId]()
    ids.append(id)
    state.tokens.append(_Token(request.client_token.as_str(), ids.copy()))
    state.run_requests.append(request.copy())
    state.launched += 1
    return ids^


def _buy(mut state: _State, purchase: BlockPurchase, mut bought: CapacityReservation) raises ApiError:
    """Buys the offering `purchase` names, if the account offers it: the
    reservation lasts from the offering's start for its length, in the state
    set for purchases."""
    var at = -1
    for i in range(len(state.blocks)):
        if state.blocks[i].id == purchase.offering:
            at = i
            break
    if at < 0:
        raise ApiError.answered("InvalidParameterValue")
    var end = state.blocks[at].start_unix_seconds + state.blocks[at].duration_minutes * 60
    var reservation_state = ReservationState.Active()
    if state.bought_as:
        reservation_state = state.bought_as.value().copy()
    var reservation = CapacityReservation(
        id=CapacityReservationId.numbered(state.next_reservation),
        state=reservation_state^,
        end_unix_seconds=end,
    )
    state.next_reservation += 1
    state.reserved.append(_Reserved(reservation.copy(), purchase.tags.copy()))
    state.purchases.append(purchase.copy())
    bought = reservation^


struct FakeEc2(Ec2Api, Copyable, Movable):
    """One region of an account in memory. The answers are in the order they
    were added, as a cloud's answers are in its own order; a Capacity Block
    offering is answered whatever length is asked for, and the length asked is
    recorded (`block_hours_asked`). Instances are listed in the order they
    were launched or added, whatever their state."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        """An account with nothing in it: every list is empty and there is no
        quota entry."""
        self._state = ArcPointer[_State](_State())

    def add_instance_type(self, var info: InstanceTypeInfo):
        """Adds an instance type to `DescribeInstanceTypes`."""
        ref state = self._state[]
        state.mutex.lock()
        state.types.append(info^)
        state.mutex.unlock()

    def add_zone_offering(self, instance_type: String, zone: String):
        """Offers `instance_type` in `zone` (`DescribeInstanceTypeOfferings`)."""
        ref state = self._state[]
        state.mutex.lock()
        state.zones.append(ZoneOffering(InstanceType(instance_type), Zone(zone)))
        state.mutex.unlock()

    def add_on_demand_price(self, instance_type: String, usd_per_hour: String):
        """Prices `instance_type` on demand at `usd_per_hour`, the decimal
        text the Pricing API would give."""
        ref state = self._state[]
        state.mutex.lock()
        state.on_demand.append(TypePrice(InstanceType(instance_type), usd_per_hour))
        state.mutex.unlock()

    def add_spot_price(self, instance_type: String, zone: String, usd_per_hour: String):
        """Prices `instance_type` in `zone` on spot at `usd_per_hour`."""
        ref state = self._state[]
        state.mutex.lock()
        state.spot.append(ZonePrice(InstanceType(instance_type), Zone(zone), usd_per_hour))
        state.mutex.unlock()

    def set_quota(self, family: QuotaFamily, purchase: PurchaseKind, quota: VcpuQuota):
        """Gives the account a quota entry for `family` and `purchase`."""
        ref state = self._state[]
        state.mutex.lock()
        var done = False
        for i in range(len(state.quotas)):
            if state.quotas[i].family == family and state.quotas[i].purchase == purchase:
                state.quotas[i].quota = quota
                done = True
        if not done:
            state.quotas.append(_QuotaEntry(family, purchase, quota))
        state.mutex.unlock()

    def add_block_offering(self, var offering: BlockOffering):
        """Adds a Capacity Block offering."""
        ref state = self._state[]
        state.mutex.lock()
        state.blocks.append(offering^)
        state.mutex.unlock()

    def fail_next(self, action: Action, var error: ApiError):
        """Makes the next call of `action` fail with `error`; several queue in
        order."""
        ref state = self._state[]
        state.mutex.lock()
        state.next[action._v].append(error^)
        state.mutex.unlock()

    def fail_always(self, action: Action, var error: ApiError):
        """Makes every call of `action` fail with `error`, after any
        `fail_next`."""
        ref state = self._state[]
        state.mutex.lock()
        state.always[action._v] = Optional[ApiError](error^)
        state.mutex.unlock()

    def fail_next_call(self, var error: ApiError):
        """Makes the next call of any kind fail with `error`, nothing having
        happened; several queue in order. It is the call that failed before it
        was sent."""
        ref state = self._state[]
        state.mutex.lock()
        state.any_next.append(error^)
        state.mutex.unlock()

    def lose_after_next(self, action: Action, var error: ApiError):
        """Makes the next call of `action` take effect and then answer
        `error`: the answer is lost after the call landed. Several queue in
        order."""
        ref state = self._state[]
        state.mutex.lock()
        state.lose_after[action._v].append(error^)
        state.mutex.unlock()

    def fail_read_after_next_terminate(self, var error: ApiError):
        """Makes the first `describe_instances` after the next
        `terminate_instances` that takes effect fail with `error`. Several
        queue in order, one per terminate."""
        ref state = self._state[]
        state.mutex.lock()
        state.read_after_terminate.append(error^)
        state.mutex.unlock()

    def paginate(self, size: Int):
        """Makes `describe_instances` answer in pages of `size` instances (at
        least one), the walk the client hides. The answer is the same; only
        `fail_page` can tell."""
        ref state = self._state[]
        state.mutex.lock()
        state.page_size = Optional[Int](max(size, 1))
        state.mutex.unlock()

    def fail_page(self, page: Int):
        """Makes the page `page` (the first is 1) of the next walk of
        `describe_instances` that reaches it fail, so the whole call fails with
        `ApiError.Incomplete()`. Without `paginate` a walk is one page. It
        fails one walk."""
        ref state = self._state[]
        state.mutex.lock()
        state.fail_page = Optional[Int](page)
        state.mutex.unlock()

    def forget_client_tokens(self):
        """Makes the fake forget every client token it has seen, as the cloud
        does after its window: the same token launches again."""
        ref state = self._state[]
        state.mutex.lock()
        state.tokens.clear()
        state.mutex.unlock()

    def add_instance(self, var instance: Instance):
        """Adds an instance that someone else launched. It is not counted in
        `launched`."""
        ref state = self._state[]
        state.mutex.lock()
        state.instances.append(instance^)
        state.mutex.unlock()

    def set_state(self, id: InstanceId, state: InstanceState):
        """Puts the instance `id` in `state`; nothing happens when there is
        none."""
        ref held = self._state[]
        held.mutex.lock()
        for i in range(len(held.instances)):
            if held.instances[i].id == id:
                held.instances[i].state = state
        held.mutex.unlock()

    def remove_instance(self, id: InstanceId):
        """Makes the cloud forget the instance `id`: a read by its id answers
        `InvalidInstanceID.NotFound`."""
        ref state = self._state[]
        state.mutex.lock()
        var kept = List[Instance]()
        for row in state.instances:
            if row.id != id:
                kept.append(row.copy())
        state.instances = kept^
        state.mutex.unlock()

    def buy_blocks_as(self, var state: ReservationState):
        """Makes every purchase from now on come back in `state` instead of
        active."""
        ref held = self._state[]
        held.mutex.lock()
        held.bought_as = Optional[ReservationState](state^)
        held.mutex.unlock()

    def set_reservation_state(self, id: CapacityReservationId, var state: ReservationState):
        """Puts the reservation `id` in `state`; nothing happens when there is
        none."""
        ref held = self._state[]
        held.mutex.lock()
        for i in range(len(held.reserved)):
            if held.reserved[i].reservation.id == id:
                held.reserved[i].reservation.state = state.copy()
        held.mutex.unlock()

    def purchases(self) -> List[BlockPurchase]:
        """Every purchase that took effect, in order (one whose answer was
        lost is in it; one that failed before it landed is not)."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.purchases.copy()
        state.mutex.unlock()
        return out^

    def reservations(self) -> List[CapacityReservation]:
        """Every reservation the fake holds, in the order they were made."""
        ref state = self._state[]
        state.mutex.lock()
        var out = List[CapacityReservation]()
        for held in state.reserved:
            out.append(held.reservation.copy())
        state.mutex.unlock()
        return out^

    def instances(self) -> List[Instance]:
        """Every instance the fake holds, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.instances.copy()
        state.mutex.unlock()
        return out^

    def run_requests(self) -> List[RunRequest]:
        """Every launch that created an instance, in order. A repeat of a
        client token is not in it."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.run_requests.copy()
        state.mutex.unlock()
        return out^

    def launched(self) -> Int:
        """How many instances the fake launched."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.launched
        state.mutex.unlock()
        return out

    def terminates(self) -> Int:
        """How many terminate calls reached the fake and took effect (a call
        that failed before it was sent does not count; one whose answer was
        lost does)."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.terminates
        state.mutex.unlock()
        return out

    def actions(self) -> List[Action]:
        """Every action called so far, in order: the catalog's and the launch
        side's, failed calls included. `calls` holds the catalog's alone, with
        their regions."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.actions.copy()
        state.mutex.unlock()
        return out^

    def calls(self) -> List[Call]:
        """Every call of the catalog's actions made so far, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.calls.copy()
        state.mutex.unlock()
        return out^

    def block_hours_asked(self) -> List[UInt32]:
        """The block length, in hours, of every Capacity Block offering read
        so far, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.block_hours.copy()
        state.mutex.unlock()
        return out^

    def instance_types(self, region: Region) raises ApiError -> List[InstanceTypeInfo]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _call(state, Action.DescribeInstanceTypes(), region)
        var out = List[InstanceTypeInfo]()
        if not failure:
            out = state.types.copy()
            failure = _finish(state, Action.DescribeInstanceTypes())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def zone_offerings(self, region: Region) raises ApiError -> List[ZoneOffering]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _call(state, Action.DescribeInstanceTypeOfferings(), region)
        var out = List[ZoneOffering]()
        if not failure:
            out = state.zones.copy()
            failure = _finish(state, Action.DescribeInstanceTypeOfferings())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def on_demand_prices(self, region: Region) raises ApiError -> List[TypePrice]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _call(state, Action.GetProducts(), region)
        var out = List[TypePrice]()
        if not failure:
            out = state.on_demand.copy()
            failure = _finish(state, Action.GetProducts())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def spot_prices(self, region: Region) raises ApiError -> List[ZonePrice]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _call(state, Action.DescribeSpotPriceHistory(), region)
        var out = List[ZonePrice]()
        if not failure:
            out = state.spot.copy()
            failure = _finish(state, Action.DescribeSpotPriceHistory())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def vcpu_quota(
        self, region: Region, family: QuotaFamily, purchase: PurchaseKind
    ) raises ApiError -> Optional[VcpuQuota]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _call(state, Action.GetServiceQuota(), region)
        var out = Optional[VcpuQuota]()
        if not failure:
            for entry in state.quotas:
                if entry.family == family and entry.purchase == purchase:
                    out = Optional[VcpuQuota](entry.quota)
            failure = _finish(state, Action.GetServiceQuota())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def capacity_block_offerings(self, region: Region, hours: UInt32) raises ApiError -> List[BlockOffering]:
        ref state = self._state[]
        state.mutex.lock()
        state.block_hours.append(hours)
        var failure = _call(state, Action.DescribeCapacityBlockOfferings(), region)
        var out = List[BlockOffering]()
        if not failure:
            out = state.blocks.copy()
            failure = _finish(state, Action.DescribeCapacityBlockOfferings())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return out^

    def run_instances(self, request: RunRequest) raises ApiError -> List[InstanceId]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _begin(state, Action.RunInstances())
        var ids = List[InstanceId]()
        if not failure:
            var seen = False
            for entry in state.tokens:
                if entry.token == request.client_token.as_str():
                    ids = entry.ids.copy()
                    seen = True
            if not seen:
                ids = _launch(state, request)
            failure = _finish(state, Action.RunInstances())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return ids^

    def describe_instances(self, filter: DescribeFilter) raises ApiError -> List[Instance]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _begin(state, Action.DescribeInstances())
        var rows = List[Instance]()
        if not failure and len(state.read_armed) > 0:
            failure = Optional[ApiError](state.read_armed.pop(0))
        if not failure:
            if filter.by_ids:
                var all_held = True
                for id in filter.ids:
                    if not _held(state, id):
                        all_held = False
                if not all_held:
                    failure = Optional[ApiError](ApiError.answered("InvalidInstanceID.NotFound"))
                else:
                    for row in state.instances:
                        if _listed(filter.ids, row.id):
                            rows.append(row.copy())
            else:
                for row in state.instances:
                    if _has_tags(row, filter.tags):
                        rows.append(row.copy())
        if not failure:
            var pages = 1
            if Bool(state.page_size) and len(rows) > 0:
                var size = state.page_size.value()
                pages = (len(rows) + size - 1) // size
            if state.fail_page:
                var page = state.fail_page.value()
                if page >= 1 and page <= pages:
                    state.fail_page = Optional[Int]()
                    failure = Optional[ApiError](ApiError.Incomplete())
        if not failure:
            failure = _finish(state, Action.DescribeInstances())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return rows^

    def terminate_instances(self, ids: List[InstanceId]) raises ApiError:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _begin(state, Action.TerminateInstances())
        if not failure:
            var all_held = True
            for id in ids:
                if not _held(state, id):
                    all_held = False
            if not all_held:
                failure = Optional[ApiError](ApiError.answered("InvalidInstanceID.NotFound"))
        if not failure:
            state.terminates += 1
            for i in range(len(state.instances)):
                if _listed(ids, state.instances[i].id):
                    state.instances[i].state = InstanceState.ShuttingDown
            if len(state.read_after_terminate) > 0:
                state.read_armed.append(state.read_after_terminate.pop(0))
            failure = _finish(state, Action.TerminateInstances())
        state.mutex.unlock()
        if failure:
            _raise(failure^)

    def purchase_capacity_block(self, request: BlockPurchase) raises ApiError -> CapacityReservation:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _begin(state, Action.PurchaseCapacityBlock())
        var bought = CapacityReservation(
            id=CapacityReservationId.numbered(0), state=ReservationState.Active(), end_unix_seconds=0
        )
        if not failure:
            try:
                _buy(state, request, bought)
            except e:
                failure = Optional[ApiError](e^)
        if not failure:
            failure = _finish(state, Action.PurchaseCapacityBlock())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return bought^

    def capacity_reservations(self, tags: List[Tag]) raises ApiError -> List[CapacityReservation]:
        ref state = self._state[]
        state.mutex.lock()
        var failure = _begin(state, Action.DescribeCapacityReservations())
        var rows = List[CapacityReservation]()
        if not failure:
            for held in state.reserved:
                var all_tags = True
                for tag in tags:
                    var found = False
                    for have in held.tags:
                        if have == tag:
                            found = True
                    if not found:
                        all_tags = False
                if all_tags:
                    rows.append(held.reservation.copy())
            failure = _finish(state, Action.DescribeCapacityReservations())
        state.mutex.unlock()
        if failure:
            _raise(failure^)
        return rows^
