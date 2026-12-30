# =============================================================================
# provider.mojo: the provider: `CapacityProvider` over `Ec2Api`, with the
# launch guard.
#
# The port of `provider.rs` of the Rust crate js-provider-ec2.
#
# What differs from the Rust crate: the provider is generic over its API, its
# clock and its identity verifier (`Ec2Provider[A, K, V]`) where Rust holds trait
# objects, and is a handle over one shared state (`ArcPointer`), so a copy is the
# same provider. Each of the three locks (the launch lock, the records, the
# dry-run flag) is a komira `SpinMutex` next to what it guards (the launch
# lock is held across the cloud's calls, so a waiter spins for their length: komira
# has no parking mutex); no path raises
# while holding one, and none is held across a call of a different lock's
# protected state except the records after the launch lock. The guard's times are
# the nanoseconds of the clock, and a wait the provider answers is in
# milliseconds rounded up. `catalog` makes its call when it is called and answers
# an already complete future (Rust runs it on tokio's blocking pool).
# =============================================================================

from clock import Clock
from std.memory import ArcPointer
from sync import SpinMutex

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    Extra,
    Held,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    Purchase,
    ReadyCatalog,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)
from js_types import Model, ProviderId, accelerator_of

from .api import Ec2Api
from .catalog import Ec2Catalog, Ec2CatalogSettings
from .config import Ec2Config, Mode
from .error import ApiError
from .gpu import gpu_rows
from .identity import IdentityVerifier
from .launch import (
    ACQUIRE_TAG,
    BLOCK_END_TAG,
    NAME_TAG,
    SCHEDULER_TAG,
    BlockPurchase,
    CapacityReservation,
    ClientToken,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    LaunchPurchase,
    ReservationState,
    RunRequest,
    Tag,
    UserData,
)
from .logs import debug, error as log_error, info, warn
from .model import InstanceType, Zone
from .own import Owner
from .records import Records, Seen
from .refusal import launch_answer

comptime PROVIDER_NAME: StaticString = "ec2"
"""The provider's name: the kind a configuration names it by."""

comptime PAYLOAD_LIMIT: Int = 16_384
"""The most bytes of boot payload this provider carries: the user data of a
launch, which EC2 limits to 16 KB before it is base64 encoded (the EC2 user
guide, "Run commands on your Linux instance at launch")."""

comptime _NS_PER_MS: UInt64 = 1_000_000


def _refuse(code: RefusalCode, var reason: Reason) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=reason^))


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if b >= a:
        return 0
    return a - b


def _ms_up(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in milliseconds, rounded up."""
    return _saturating_add(ns, _NS_PER_MS - 1) // _NS_PER_MS


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _number(text: String) -> Optional[UInt64]:
    """The unsigned number `text` spells: digits, with one leading `+` allowed;
    `None` for anything else or a number that does not fit."""
    var digits = text.as_bytes()
    var start = 0
    if len(digits) > 0 and digits[0] == 0x2B:
        start = 1
    if start == len(digits):
        return None
    var value = UInt64(0)
    for i in range(start, len(digits)):
        var b = digits[i]
        if b < 0x30 or b > 0x39:
            return None
        var digit = UInt64(b - 0x30)
        if value > (UInt64.MAX - digit) // 10:
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)


def held_of(instance: Instance) -> Held:
    """The scheduler's view of an instance. Its offer is the instance type: a
    read of an instance does not say which offer it was launched from. Its block
    end is the number in the `BLOCK_END_TAG` tag; an instance with no such tag,
    or one that holds no number, has none."""
    var acquire = Owner.acquire_of(instance)
    var end = Optional[UInt64]()
    var tagged = instance.tag(String(BLOCK_END_TAG))
    if tagged:
        end = _number(tagged.value())
    return Held(
        id=instance.id.host_ref(),
        acquire=acquire.value() if acquire else String(),
        name=instance.tag(String(NAME_TAG)),
        offer=instance.instance_type.as_str(),
        zone=Optional[String](instance.zone.as_str()),
        status=instance.state.status(),
        ends_unix_seconds=end,
    )


@fieldwise_init
struct _Sent(Copyable, Movable):
    """A launch sent that got no answer: its acquire id and the time it was
    sent, in nanoseconds of the clock."""

    var acquire: String
    var at: UInt64


struct _Buy(Copyable, Movable):
    """How an acquire buys its instance, before anything is bought."""

    var _v: Int
    # The id of the offering a Capacity Block is bought from.
    var offering: String

    comptime ON_DEMAND: Int = 0
    comptime SPOT: Int = 1
    comptime BLOCK: Int = 2

    def __init__(out self, v: Int, var offering: String):
        self._v = v
        self.offering = offering^


@fieldwise_init
struct _Plan(Movable):
    """What an acquire of an offer would launch: its instance type, its zone and
    how it is bought."""

    var instance_type: InstanceType
    var zone: Zone
    var buy: _Buy


struct _Prepared(Copyable, Movable):
    """What a launch needs but its purchase: everything of a `RunRequest` that
    is known before a Capacity Block is bought, and how the instance is to be
    bought."""

    var image: ImageId
    var instance_type: InstanceType
    var zone: Zone
    var buy: _Buy
    var user_data: UserData
    var tags: List[Tag]
    var client_token: ClientToken

    def __init__(
        out self,
        image: ImageId,
        var instance_type: InstanceType,
        var zone: Zone,
        var buy: _Buy,
        var user_data: UserData,
        var tags: List[Tag],
        var client_token: ClientToken,
    ):
        self.image = image
        self.instance_type = instance_type^
        self.zone = zone^
        self.buy = buy^
        self.user_data = user_data^
        self.tags = tags^
        self.client_token = client_token^

    def run(self, var purchase: LaunchPurchase) -> RunRequest:
        """The launch of this instance bought as `purchase`."""
        return RunRequest(
            image=self.image,
            instance_type=self.instance_type.copy(),
            zone=self.zone.copy(),
            purchase=purchase^,
            user_data=self.user_data.copy(),
            tags=self.tags.copy(),
            client_token=self.client_token.copy(),
        )


struct _Found(Movable):
    """What a read of one instance by id found."""

    var row: Optional[Instance]
    # Whether the cloud said it does not know the instance.
    var gone: Bool

    def __init__(out self, var row: Optional[Instance], gone: Bool):
        self.row = row^
        self.gone = gone

    def observed(self) -> Observed:
        """What the scheduler reads from this."""
        if self.row:
            return Observed.Present(self.row.value().state.status())
        if self.gone:
            return Observed.Absent()
        return Observed.Unknown()


struct _Reserve(Movable):
    """The Capacity Block of an acquire, or the answer that stops it."""

    var reservation: Optional[CapacityReservation]
    var answer: Optional[Acquired]

    def __init__(out self, var reservation: Optional[CapacityReservation], var answer: Optional[Acquired]):
        self.reservation = reservation^
        self.answer = answer^


struct _Shared[A: Ec2Api, K: Clock, V: IdentityVerifier](Movable):
    """What the handles of one provider share."""

    var api: Self.A
    var clock: Self.K
    var catalog: Ec2Catalog[Self.A]
    var config: Ec2Config
    var owner: Owner
    var verifier: Self.V
    # The launch lock and what it protects: held across the read and the
    # launch, which is what lets one launch run at a time. The launches sent
    # with no answer, sorted by acquire id.
    var launch_lock: SpinMutex
    var unknown: List[_Sent]
    # What it knows of the instances it holds, for the calls that make no
    # request. Never held while a request is in flight, so those calls never
    # wait for one; taken after the launch lock when both are held.
    var records_lock: SpinMutex
    var records: Records
    # Whether the dry run was logged at info level.
    var flags_lock: SpinMutex
    var dry_run_logged: Bool

    def __init__(
        out self,
        var api: Self.A,
        var clock: Self.K,
        var catalog: Ec2CatalogSettings,
        var config: Ec2Config,
        var verifier: Self.V,
    ):
        self.owner = Owner.new(config.scheduler)
        self.catalog = Ec2Catalog[Self.A](api.copy(), catalog^)
        self.api = api^
        self.clock = clock^
        self.config = config^
        self.verifier = verifier^
        self.launch_lock = SpinMutex()
        self.unknown = List[_Sent]()
        self.records_lock = SpinMutex()
        self.records = Records()
        self.flags_lock = SpinMutex()
        self.dry_run_logged = False

    def first_dry_run(mut self) -> Bool:
        """Whether this is the first dry run to be logged."""
        self.flags_lock.lock()
        var first = not self.dry_run_logged
        self.dry_run_logged = True
        self.flags_lock.unlock()
        return first

    def unknown_at(self, acquire: String) -> Optional[UInt64]:
        """The time the unanswered launch of `acquire` was sent."""
        for entry in self.unknown:
            if entry.acquire == acquire:
                return Optional[UInt64](entry.at)
        return None

    def forget_unknown(mut self, acquire: String):
        """Ends the unanswered launch of `acquire`."""
        for i in range(len(self.unknown)):
            if self.unknown[i].acquire == acquire:
                _ = self.unknown.pop(i)
                return

    def mark_unknown(mut self, acquire: String, at: UInt64):
        """Notes that a launch of `acquire` was sent at `at`."""
        var i = 0
        while i < len(self.unknown) and self.unknown[i].acquire < acquire:
            i += 1
        if i < len(self.unknown) and self.unknown[i].acquire == acquire:
            self.unknown[i].at = at
        else:
            self.unknown.insert(i, _Sent(acquire, at))

    def unknown_keys(self) -> List[String]:
        """The acquire ids of the unanswered launches, sorted."""
        var keys = List[String]()
        for entry in self.unknown:
            keys.append(entry.acquire)
        return keys^

    def sync_unresolved(mut self):
        """Copies the acquire ids of the unanswered launches to the records."""
        var keys = self.unknown_keys()
        self.records_lock.lock()
        self.records.unresolved(keys)
        self.records_lock.unlock()

    def claimed(self, rows: List[Instance]) -> List[Seen]:
        """Each of `rows` with the claim its marks make, as the scheduler holds
        it, and the image it runs."""
        var out = List[Seen]()
        for row in rows:
            out.append(Seen(self.owner.claim(row), held_of(row), row.image))
        return out^

    def selecting(self, acquire: Optional[String]) -> DescribeFilter:
        """The tags that select what this scheduler launched, and with
        `acquire` what it launched for that acquire."""
        var tags = List[Tag]()
        tags.append(_tag(String(SCHEDULER_TAG), self.config.scheduler.as_str()))
        if acquire:
            tags.append(_tag(String(ACQUIRE_TAG), acquire.value()))
        return DescribeFilter.Tags(tags^)

    def find(self, id: InstanceId) -> _Found:
        """Reads one instance by id."""
        var ids = List[InstanceId]()
        ids.append(id)
        try:
            var rows = self.api.describe_instances(DescribeFilter.Ids(ids^))
            for row in rows:
                if row.id == id:
                    return _Found(Optional[Instance](row.copy()), False)
            return _Found(None, False)
        except why:
            if why.is_not_found():
                return _Found(None, True)
            warn("the read of an instance failed: " + String(why) + ": " + String(id))
            return _Found(None, False)

    def release_instance(self, id: InstanceId) -> Released:
        """Terminates one instance, if it is ours, and reads it back."""
        var before = self.find(id)
        if not before.row:
            if before.gone:
                return Released.Gone()
            return Released.Unknown()
        var claim = self.owner.claim(before.row.value())
        if claim != Claim.Ours:
            return Released.Refused(claim)
        # Tags can change between this read and the terminate below. The window
        # is one request wide and is accepted.
        var ids = List[InstanceId]()
        ids.append(id)
        try:
            self.api.terminate_instances(ids^)
        except why:
            warn("terminate failed: " + String(why) + ": " + String(id))
            return Released.Unknown()
        var after = self.find(id)
        if after.row:
            return Released.Terminating(after.row.value().state.status())
        if after.gone:
            return Released.Gone()
        return Released.Unknown()

    def reserve(mut self, wanted: String, offering: String) -> _Reserve:
        """The Capacity Block for the acquire `wanted`, under the launch lock:
        the reservation an earlier attempt of this acquire bought, found by its
        tags, else the one a purchase of `offering` makes. A block bought twice
        is paid twice and the purchase has no client token, so the read comes
        first, and a read that fails buys nothing. The reservation is returned
        only when it is active; any other answer is the acquire's, with the
        launch not sent."""
        var tags = List[Tag]()
        tags.append(_tag(String(SCHEDULER_TAG), self.config.scheduler.as_str()))
        tags.append(_tag(String(ACQUIRE_TAG), wanted))
        var found = List[CapacityReservation]()
        try:
            found = self.api.capacity_reservations(tags)
        except why:
            warn("no launch: the capacity reservations of this acquire cannot be listed: " + String(why))
            self.forget_unknown(wanted)
            return _Reserve(None, Optional[Acquired](Acquired.Unknown()))
        var reservation: CapacityReservation
        if len(found) > 0:
            reservation = found[0].copy()
        else:
            info("buying a capacity block: " + offering)
            try:
                reservation = self.api.purchase_capacity_block(BlockPurchase(offering, tags.copy()))
            except why:
                # A purchase that got no answer may have landed; the unknown
                # entry stays, so a retry is deferred until the hold passes, and
                # then reads the reservations before it buys.
                var answer = launch_answer(why)
                if answer.is_refused():
                    self.forget_unknown(wanted)
                warn("the purchase of a capacity block failed: " + String(why))
                return _Reserve(None, Optional[Acquired](answer^))
        if reservation.state != ReservationState.Active():
            self.forget_unknown(wanted)
            warn(
                "no launch: the capacity reservation is not active: "
                + String(reservation.id)
                + " is "
                + reservation.state.name()
            )
            return _Reserve(
                None,
                Optional[Acquired](_refuse(RefusalCode.Capacity, Reason.Api(reservation.state.name()))),
            )
        return _Reserve(Optional[CapacityReservation](reservation^), None)

    def launch_locked(mut self, request: AcquireRequest, prepared: _Prepared) -> Acquired:
        """The launch of `prepared` for `request`, under the launch lock: it
        answers the machine a read of the acquire shows, defers while an earlier
        launch of it is unresolved, refuses at the cap and half-marked
        instances, buys the Capacity Block of a block offer, and otherwise sends
        the launch."""
        var wanted = request.acquire.as_str()
        var rows = List[Instance]()
        try:
            rows = self.api.describe_instances(self.selecting(Optional[String](wanted)))
        except why:
            warn("no launch: the instances of this acquire cannot be listed: " + String(why))
            return Acquired.Unknown()
        var now = self.clock.now_ns()
        var hold = self.config.unknown_hold_ns
        var kept = List[_Sent]()
        for entry in self.unknown:
            if _saturating_sub(now, entry.at) < hold:
                kept.append(entry.copy())
        self.unknown = kept^
        self.sync_unresolved()
        var claimed = self.claimed(rows)
        var half = 0
        var earlier = Optional[Held]()
        for seen in claimed:
            if seen.held.status == HostStatus.Terminated():
                continue
            if seen.claim == Claim.Suspect:
                half += 1
            if seen.claim == Claim.Ours and not earlier:
                earlier = Optional[Held](seen.held.copy())
        self.records_lock.lock()
        self.records.seen(claimed)
        self.records_lock.unlock()
        if half > 0:
            log_error("no launch: instances of this acquire carry some of this scheduler's marks, not all")
            return _refuse(RefusalCode.Denied, Reason.HalfMarked(half))
        if earlier:
            self.forget_unknown(wanted)
            return Acquired.Accepted(earlier.take(), List[Extra]())
        var sent = self.unknown_at(wanted)
        if sent:
            # An earlier launch of this acquire got no answer and no read shows
            # it yet: it may have landed. A second launch would be a second
            # instance under the same acquire id, and one `max_machines` does
            # not count.
            var wait = _saturating_sub(_saturating_add(sent.value(), hold), now)
            warn("no launch: an earlier launch of this acquire is unresolved")
            return Acquired.Deferred(_ms_up(wait))
        self.records_lock.lock()
        var counted = self.records.counted()
        self.records_lock.unlock()
        var max_machines = self.config.max_machines
        if counted >= max_machines:
            warn("no launch: max_machines is reached: " + String(counted) + " of " + String(max_machines))
            return _refuse(RefusalCode.Denied, Reason.AtMaxMachines(counted, max_machines))
        self.mark_unknown(wanted, now)
        var run: RunRequest
        var ends = Optional[UInt64]()
        if prepared.buy._v == _Buy.BLOCK:
            var reserved = self.reserve(wanted, prepared.buy.offering)
            if reserved.answer:
                return reserved.answer.take()
            var reservation = reserved.reservation.take()
            run = prepared.run(LaunchPurchase.CapacityBlock(reservation.id))
            run.tags.append(_tag(String(BLOCK_END_TAG), String(reservation.end_unix_seconds)))
            ends = Optional[UInt64](reservation.end_unix_seconds)
        elif prepared.buy._v == _Buy.SPOT:
            run = prepared.run(LaunchPurchase.Spot())
        else:
            run = prepared.run(LaunchPurchase.OnDemand())
        info(
            "launching one instance: "
            + run.instance_type.as_str()
            + " in "
            + run.zone.as_str()
            + " named "
            + request.name.as_str()
        )
        var ids = List[InstanceId]()
        try:
            ids = self.api.run_instances(run)
        except why:
            var answer = launch_answer(why)
            if answer.is_refused():
                self.forget_unknown(wanted)
            warn("the launch failed: " + String(why))
            return answer^
        if len(ids) == 0:
            warn("the launch answered success with no instance")
            return Acquired.Unknown()
        self.forget_unknown(wanted)
        var held = Held(
            id=ids[0].host_ref(),
            acquire=String(wanted),
            name=Optional[String](request.name.as_str()),
            offer=request.offer.id.copy(),
            zone=Optional[String](run.zone.as_str()),
            status=HostStatus.Booting(),
            ends_unix_seconds=ends,
        )
        # A launch asks for one instance; any other id it returns is an extra,
        # released at once and counted all the same.
        var extras = List[Extra]()
        for i in range(1, len(ids)):
            log_error("a launch started more than one instance; releasing the extra: " + String(ids[i]))
            # A not-found right after a launch may be a read that lags the
            # write, so for an extra it is not evidence of "gone".
            var released = self.release_instance(ids[i])
            if released.is_gone():
                released = Released.Unknown()
            extras.append(Extra(ids[i].host_ref(), released^))
        self.records_lock.lock()
        self.records.launched(held, run.image)
        for extra in extras:
            var more = held.copy()
            more.id = extra.id.copy()
            self.records.launched(more^, run.image)
            self.records.released(extra.id, extra.released)
        self.records_lock.unlock()
        return Acquired.Accepted(held^, extras^)


struct Ec2Provider[A: Ec2Api, K: Clock, V: IdentityVerifier](CapacityProvider, Copyable, Movable):
    """The EC2 provider for one scheduler. A copy of it is the same provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _state: ArcPointer[_Shared[Self.A, Self.K, Self.V]]

    def __init__(
        out self,
        var api: Self.A,
        var clock: Self.K,
        var catalog: Ec2CatalogSettings,
        config: Ec2Config,
        var verifier: Self.V,
    ):
        """A provider that calls `api`, reads time from `clock`, offers what
        `catalog` selects, obeys `config` and checks the identity of a machine
        with `verifier`."""
        self._state = ArcPointer[_Shared[Self.A, Self.K, Self.V]](
            _Shared[Self.A, Self.K, Self.V](api^, clock^, catalog^, config.copy(), verifier^)
        )

    def _launchable(self, offer: Offer) -> Optional[_Plan]:
        """What an acquire of `offer` would launch: its instance type (the part
        of the offer id before the first `/`), its zone and how it is bought.
        `None` when the offer has no zone, is not on demand, spot or a Capacity
        Block with its terms, or is of a type the allow list leaves out."""
        ref state = self._state[]
        if not offer.zone or not offer.purchase:
            return None
        var zone = Zone(offer.zone.value())
        var parts = offer.id.split("/")
        var kind = InstanceType(String(parts[0]))
        var buy = _Buy(_Buy.ON_DEMAND, String())
        var purchase = offer.purchase.value().copy()
        if purchase == Purchase.OnDemand():
            buy = _Buy(_Buy.ON_DEMAND, String())
        elif purchase == Purchase.Spot():
            buy = _Buy(_Buy.SPOT, String())
        elif purchase == Purchase.CapacityBlock() and offer.block:
            buy = _Buy(_Buy.BLOCK, offer.block.value().offering.copy())
        else:
            return None
        if state.config.allowed:
            var listed = False
            for each in state.config.allowed.value():
                if each == kind:
                    listed = True
            if not listed:
                return None
        return Optional[_Plan](_Plan(kind^, zone^, buy^))

    # --- CapacityProvider ----------------------------------------------------

    def id(self) -> ProviderId:
        """The provider's name: `ec2`."""
        return ProviderId(_checked=String(PROVIDER_NAME))

    def can_launch(self) -> Bool:
        """Always `True`."""
        return True

    def capabilities(self) -> ProviderCaps:
        """Linux, `x86_64` and `arm64`, and the canonical accelerator model of
        each GPU the translation table of the package names. A GPU the table
        does not name passes through as its own spelling and reaches the catalog
        as such; once a catalog has carried it, it is in the capabilities too,
        so every offer the catalog has returned is inside them. No call is
        made."""
        ref state = self._state[]
        state.records_lock.lock()
        var arch = state.records.arches()
        var accelerators = state.records.models()
        state.records_lock.unlock()
        arch.append(String("x86_64"))
        arch.append(String("arm64"))
        for row in gpu_rows():
            try:
                accelerators.append(accelerator_of(Model.parse(row.spelling), 1, None).model.copy())
            except:
                pass
        var os: List[String] = ["linux"]
        # A machine runs the agent, so it can be had whole and its jobs may
        # declare host ports.
        return ProviderCaps.new(os, arch, accelerators, True, True)

    def catalog(self) -> ReadyCatalog:
        """The API calls are made when `catalog` is called and the answer is an
        already complete future. The quota reads that failed are logged and the
        offers stand without a quota."""
        ref state = self._state[]
        try:
            var answer = state.catalog.catalog()
            for note in answer.notes:
                warn(
                    "a quota read failed; the offers carry no quota: "
                    + note.purchase.name()
                    + ": "
                    + String(note.error)
                )
            state.records_lock.lock()
            state.records.offered(answer.offers)
            state.records_lock.unlock()
            return ReadyCatalog.offers(answer.offers.copy())
        except why:
            return ReadyCatalog.failed(why)

    def capacity(self) -> Capacity:
        """From what the provider last listed, launched, released and read by
        id; `can_add` is what `max_machines` leaves once the launch guard's count
        is taken off it (ours and not terminated, the suspects and the launches
        with no answer)."""
        ref state = self._state[]
        state.records_lock.lock()
        var found = state.records.capacity(state.config.max_machines)
        state.records_lock.unlock()
        return found^

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """Nothing: the machine image carries the driver stack and the agent's
        requirements, so the boot payload has no step to add for an offer."""
        return List[BootStep]()

    def payload_limit(self) -> Int:
        """`PAYLOAD_LIMIT`."""
        return PAYLOAD_LIMIT

    # `request.lifetime_ms` is not read: `RunInstances` has no run-duration
    # limit, so only `max_age` with a live scheduler bounds the cost. An instance
    # in a Capacity Block ends with the block, whatever the lifetime.
    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches one instance for `request`, or finds the one an earlier
        acquire of its id launched: the checks that need no call, then the
        launch under the launch lock."""
        ref state = self._state[]
        if not state.config.enabled:
            return _refuse(RefusalCode.Denied, Reason.Disabled())
        var launchable = self._launchable(request.offer)
        if not launchable:
            return _refuse(RefusalCode.Shape, Reason.NotAllowed())
        var plan = launchable.take()
        if not state.owner.owns_name(request.name):
            return _refuse(RefusalCode.Shape, Reason.Name())
        var size = request.payload.byte_length()
        var limit = self.payload_limit()
        if size > limit:
            return _refuse(RefusalCode.Shape, Reason.PayloadTooLarge(size, limit))
        var image = state.config.images.get(request.offer.arch)
        if not image:
            warn(
                "no image is configured for the architecture "
                + request.offer.arch
                + " of "
                + plan.instance_type.as_str()
            )
            return _refuse(RefusalCode.Shape, Reason.NotAllowed())
        var labels = List[Tag]()
        for label in request.labels:
            labels.append(Tag(label[0], label[1]))
        var tags = List[Tag]()
        try:
            tags = state.owner.tags(request.acquire, request.name, labels)
        except why:
            return _refuse(RefusalCode.Shape, Reason.Label(String(why)))
        if state.config.mode == Mode.DryRun:
            # Once at info level, then quietly: a pool asks again every tick.
            var text = (
                "dry run: a launch would be sent: "
                + plan.instance_type.as_str()
                + " in "
                + plan.zone.as_str()
                + " named "
                + request.name.as_str()
            )
            if state.first_dry_run():
                info(text + " with " + String(len(tags)) + " tags")
            else:
                debug(text)
            return _refuse(RefusalCode.Denied, Reason.DryRun())
        var prepared = _Prepared(
            image.value(),
            plan.instance_type.copy(),
            plan.zone.copy(),
            plan.buy.copy(),
            UserData(List[UInt8](request.payload.expose().as_bytes())),
            tags^,
            ClientToken.derive(request.acquire, state.config.scheduler),
        )
        state.launch_lock.lock()
        var answer = state.launch_locked(request, prepared)
        state.sync_unresolved()
        state.launch_lock.unlock()
        return answer^

    def list(self) raises ProviderError -> List[Held]:
        """The instances that are wholly ours, with their states. A list that
        cannot be had is an error, never an empty list."""
        ref state = self._state[]
        var rows = List[Instance]()
        try:
            rows = state.api.describe_instances(state.selecting(None))
        except why:
            raise ProviderError(String(why))
        var claimed = state.claimed(rows)
        var ours = List[Held]()
        for seen in claimed:
            if seen.claim == Claim.Ours and seen.held.status != HostStatus.Terminated():
                ours.append(seen.held.copy())
        state.records_lock.lock()
        state.records.listed(claimed)
        state.records_lock.unlock()
        return ours^

    def release(self, id: HostRef) -> Released:
        """Terminates one instance, if it is ours, and reads it back. A
        reference that is no id of this cloud is not an instance of it and not
        ours: `Refused(Foreign)`, a definite answer that is never `Gone`, and
        nothing is asked of the cloud."""
        ref state = self._state[]
        var instance = InstanceId.new(id.as_str())
        var released: Released
        if instance:
            released = state.release_instance(instance.value())
        else:
            released = Released.Refused(Claim.Foreign)
        state.records_lock.lock()
        state.records.released(id, released)
        state.records_lock.unlock()
        return released^

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids of launches that got no answer and may have
        landed."""
        ref state = self._state[]
        state.launch_lock.lock()
        var keys = state.unknown_keys()
        state.launch_lock.unlock()
        var ids = List[AcquireId]()
        for key in keys:
            try:
                ids.append(AcquireId.new(key))
            except:
                pass
        return ids^

    def observe(self, id: HostRef) -> Observed:
        """A reference that is no id of the cloud is not read and is `Unknown`;
        only a not-found answer is `Absent`."""
        ref state = self._state[]
        var instance = InstanceId.new(id.as_str())
        if not instance:
            return Observed.Unknown()
        var observed = state.find(instance.value()).observed()
        state.records_lock.lock()
        state.records.observed(id, observed)
        state.records_lock.unlock()
        return observed^

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        """The instance launched, or listed, under the hello's name, which must
        be one this scheduler derives: with the hello's instance id when it
        carries one, else the one such instance that is not ending (none when
        several are). A hello that carries a signed identity must also carry one
        the verifier accepts, naming that instance, the configured region and
        the image the instance was launched from."""
        ref state = self._state[]
        var name = HostName.parse(state.config.scheduler, hello.name)
        if not name:
            return None
        state.records_lock.lock()
        var found = state.records.verify(name.value(), hello.instance_id)
        var image = Optional[ImageId]()
        if found:
            image = state.records.image_of(found.value())
        state.records_lock.unlock()
        if not found:
            return None
        if not hello.identity:
            return found^
        var document = state.verifier.verify(hello.identity.value())
        if not document:
            return None
        var named = document.value().copy()
        if named.instance_id != found.value().as_str():
            return None
        if named.region != state.config.region.as_str():
            return None
        if not image or image.value().as_str() != named.image_id:
            return None
        return found^
