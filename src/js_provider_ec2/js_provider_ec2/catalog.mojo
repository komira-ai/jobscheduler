# =============================================================================
# catalog.mojo: the catalog: the cloud's answers read through the port,
# selected by the settings and translated into offers.
#
# The port of `catalog.rs` of the Rust crate js-provider-ec2. The Rust
# `BTreeMap` and `BTreeSet` of the answers are dictionaries by type name whose
# lists are kept sorted; the catalog is generic over the port instead of
# holding a trait object. The log lines of the Rust catalog (a GPU with no
# name, a GPU spelling passed through, types with no architecture) are written
# as warnings of this package.
# =============================================================================

from js_elastic import Offer, ProviderError, Quota, QuotaLimit

from .api import Ec2Api, PurchaseKind
from .action import Action
from .error import ApiError, CallError, SettingsError
from .model import BlockOffering, InstanceType, InstanceTypeInfo, Region, Zone
from .price import on_demand, spot, upfront
from .quota import QuotaFamily, quota_family
from .logs import warn
from .translate import BlockSale, Dropped, Machine, QuotaOf, Sale, SpotCents, machine, offers_for


struct Ec2CatalogSettings(Copyable, Movable, Equatable):
    """What the configuration selects for one EC2 catalog: the region, the
    purchase options in order, the instance types it allows, and the length of
    a Capacity Block. It selects and limits, and never says what an instance
    type provides."""

    var _region: Region
    var _purchase: List[PurchaseKind]
    var _allowed: Optional[List[InstanceType]]
    var _capacity_block_hours: Optional[UInt32]

    def __init__(
        out self,
        var region: Region,
        var purchase: List[PurchaseKind],
        var allowed: Optional[List[InstanceType]],
        capacity_block_hours: Optional[UInt32],
    ):
        self._region = region^
        self._purchase = purchase^
        self._allowed = allowed^
        self._capacity_block_hours = capacity_block_hours

    @staticmethod
    def new(
        region: String,
        purchase: List[String],
        allowed_instance_types: Optional[List[String]],
        capacity_block_hours: Optional[UInt32],
    ) raises SettingsError -> Self:
        """The settings of the `region` key, the ordered `purchase` list, the
        `allowed_instance_types` list (None: not set) and
        `capacity_block_hours`, the length of the Capacity Blocks to offer,
        read only when `purchase` lists `capacity-block`. Raises
        `SettingsError` naming the key: a region that is not a region code, an
        empty purchase list, a purchase option that is not `on-demand`, `spot`
        or `capacity-block` or is listed twice, and `capacity-block` without a
        length of at least one hour."""
        var parsed = Region.new(region)
        var kinds = List[PurchaseKind]()
        for text in purchase:
            var kind = PurchaseKind.parse(text)
            for listed in kinds:
                if listed == kind:
                    raise SettingsError.PurchaseTwice(kind.name())
            kinds.append(kind)
        var blocks = False
        for kind in kinds:
            if kind == PurchaseKind.CapacityBlock:
                blocks = True
        var hours = Optional[UInt32]()
        if capacity_block_hours and capacity_block_hours.value() > 0:
            hours = capacity_block_hours
        if len(kinds) == 0:
            raise SettingsError.NoPurchase()
        if blocks and not hours:
            raise SettingsError.BlockHours()
        var allowed = Optional[List[InstanceType]]()
        if allowed_instance_types:
            var names = List[InstanceType]()
            for name in allowed_instance_types.value():
                names.append(InstanceType(name))
            allowed = Optional[List[InstanceType]](names^)
        var kept_hours = Optional[UInt32]()
        if blocks:
            kept_hours = hours
        return Self(parsed^, kinds^, allowed^, kept_hours)

    def region(self) -> Region:
        """The region."""
        return self._region.copy()

    def purchase(self) -> List[PurchaseKind]:
        """The purchase options, in the configured order."""
        return self._purchase.copy()

    def wants(self, kind: PurchaseKind) -> Bool:
        """Whether the settings list the purchase option `kind`."""
        for listed in self._purchase:
            if listed == kind:
                return True
        return False

    def selects(self, info: InstanceTypeInfo) -> Bool:
        """Whether the catalog lists `info`: a type the allow list names, or,
        with no allow list, a type with a GPU."""
        if self._allowed:
            for name in self._allowed.value():
                if name == info.name:
                    return True
            return False
        return len(info.gpus) > 0

    def __eq__(self, other: Self) -> Bool:
        if self._region != other._region or self._purchase != other._purchase:
            return False
        if self._capacity_block_hours != other._capacity_block_hours:
            return False
        if Bool(self._allowed) != Bool(other._allowed):
            return False
        if self._allowed:
            var mine = self._allowed.value().copy()
            var theirs = other._allowed.value().copy()
            if len(mine) != len(theirs):
                return False
            for i in range(len(mine)):
                if mine[i] != theirs[i]:
                    return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct CatalogNote(Copyable, Movable, Equatable):
    """Something the catalog could not read and did without: a quota read that
    failed, so the offers of that quota family and purchase option carry no
    quota."""

    # The quota family.
    var family: QuotaFamily
    # The purchase option.
    var purchase: PurchaseKind
    # How the read failed.
    var error: ApiError

    def __eq__(self, other: Self) -> Bool:
        return self.family == other.family and self.purchase == other.purchase and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct CatalogAnswer(Copyable, Movable):
    """A catalog that was read: the offers, and the notes of what it did
    without."""

    # The offers, ordered by instance type, zone and purchase option (in the
    # configured order), then Capacity Block offering.
    var offers: List[Offer]
    # What could not be read; the offers stand without it.
    var notes: List[CatalogNote]


@fieldwise_init
struct _QuotaRead(Copyable, Movable):
    """The quota of one (family, purchase option), read once."""

    var family: QuotaFamily
    var kind: PurchaseKind
    var quota: Optional[Quota]


struct _Quotas(Movable):
    """The quotas read in one catalog call, each (family, purchase option)
    once, and the notes of the reads that failed."""

    var read: List[_QuotaRead]
    var notes: List[CatalogNote]

    def __init__(out self):
        self.read = List[_QuotaRead]()
        self.notes = List[CatalogNote]()

    def of[
        A: Ec2Api
    ](mut self, api: A, settings: Ec2CatalogSettings, info: InstanceTypeInfo, offered: Bool) -> List[QuotaOf]:
        """The quota of each of on-demand and spot that the settings list, for
        `info`, read once per family and option. None is read for a type that
        has no zone to sell it in or no quota family. A read that fails leaves
        the option without a quota and adds a note."""
        var out = List[QuotaOf]()
        var family = quota_family(info.name)
        if not offered or not family:
            return out^
        var kinds = List[PurchaseKind]()
        kinds.append(PurchaseKind.OnDemand)
        kinds.append(PurchaseKind.Spot)
        for kind in kinds:
            if not settings.wants(kind):
                continue
            var found = -1
            for i in range(len(self.read)):
                if self.read[i].family == family.value() and self.read[i].kind == kind:
                    found = i
            if found < 0:
                var quota = Optional[Quota]()
                try:
                    var limit = api.vcpu_quota(settings.region(), family.value(), kind)
                    if limit:
                        quota = Optional[Quota](
                            Quota(
                                vcpus=Optional[QuotaLimit](
                                    QuotaLimit(limit=limit.value().limit, in_use=limit.value().in_use)
                                ),
                                accelerators=None,
                            )
                        )
                except e:
                    self.notes.append(CatalogNote(family.value(), kind, e^))
                self.read.append(_QuotaRead(family.value(), kind, quota^))
                found = len(self.read) - 1
            if self.read[found].quota:
                out.append(QuotaOf(kind, self.read[found].quota.value().copy()))
        return out^


struct _Answers(Movable):
    """The answers the catalog cannot do without."""

    var types: List[InstanceTypeInfo]
    var zones: Dict[String, List[Zone]]
    var on_demand: Dict[String, UInt64]
    var spot: Dict[String, List[SpotCents]]
    var blocks: Dict[String, List[BlockSale]]

    def __init__(out self):
        self.types = List[InstanceTypeInfo]()
        self.zones = Dict[String, List[Zone]]()
        self.on_demand = Dict[String, UInt64]()
        self.spot = Dict[String, List[SpotCents]]()
        self.blocks = Dict[String, List[BlockSale]]()


def _add_zone(mut zones: List[Zone], var zone: Zone):
    """Adds `zone` to the ascending list unless it is already there."""
    var at = len(zones)
    while at > 0 and zones[at - 1] >= zone:
        if zones[at - 1] == zone:
            return
        at -= 1
    zones.insert(at, zone^)


def _add_block(mut blocks: List[BlockSale], var block: BlockSale):
    """Adds `block` to the list sorted by zone and offering id, after the ones
    that sort equal."""
    var at = len(blocks)
    while at > 0:
        var before = blocks[at - 1].offering.copy()
        if before.zone < block.offering.zone or (before.zone == block.offering.zone and before.id <= block.offering.id):
            break
        at -= 1
    blocks.insert(at, block^)


def _add_type(mut types: List[InstanceTypeInfo], var info: InstanceTypeInfo):
    """Adds `info` to the list sorted by name, unless a type of that name is
    already there (the first of a name stays)."""
    var low = 0
    var high = len(types)
    while low < high:
        var mid = (low + high) // 2
        if types[mid].name < info.name:
            low = mid + 1
        else:
            high = mid
    if low < len(types) and types[low].name == info.name:
        return
    types.insert(low, info^)


struct Ec2Catalog[A: Ec2Api](Movable):
    """The EC2 catalog of one region over the port: the read half of the EC2
    provider."""

    var _api: Self.A
    var _settings: Ec2CatalogSettings

    def __init__(out self, var api: Self.A, var settings: Ec2CatalogSettings):
        """The catalog of `settings` over `api`."""
        self._api = api^
        self._settings = settings^

    def catalog(self) raises ProviderError -> CatalogAnswer:
        """What EC2 could launch now in the region, as offers in the
        scheduler's vocabulary.

        The instance types, the zone offerings and the prices of every
        purchase option the settings list (and the Capacity Block offerings,
        when they list `capacity-block`) must all be read; quotas need not be.
        With an allow list the catalog holds every type it names, GPU or not;
        with none, only the types with a GPU. A type with no architecture the
        scheduler runs, or whose GPU has no name, has no offer. Raises
        `ProviderError` naming the action that failed and the cloud's error
        code when one of the reads the catalog cannot do without fails, or a
        price in an answer is not a decimal. A failure is never an empty
        catalog, and never a part of one."""
        try:
            return self._read()
        except e:
            raise ProviderError(String(e))

    def _answers(self) raises CallError -> _Answers:
        var answers = _Answers()
        var region = self._settings.region()
        try:
            answers.types = self._api.instance_types(region)
        except e:
            raise CallError(Action.DescribeInstanceTypes(), e^)
        try:
            for offering in self._api.zone_offerings(region):
                var key = offering.instance_type.as_str()
                var zones = answers.zones.pop(key, List[Zone]())
                _add_zone(zones, offering.zone.copy())
                answers.zones[key] = zones^
        except e:
            raise CallError(Action.DescribeInstanceTypeOfferings(), e^)
        if self._settings.wants(PurchaseKind.OnDemand):
            try:
                for entry in on_demand(self._api.on_demand_prices(region)):
                    answers.on_demand[entry.instance_type.as_str()] = entry.cents
            except e:
                raise CallError(Action.GetProducts(), e^)
        if self._settings.wants(PurchaseKind.Spot):
            try:
                for entry in spot(self._api.spot_prices(region)):
                    var key = entry.instance_type.as_str()
                    var prices = answers.spot.pop(key, List[SpotCents]())
                    prices.append(SpotCents(entry.zone.copy(), entry.cents))
                    answers.spot[key] = prices^
            except e:
                raise CallError(Action.DescribeSpotPriceHistory(), e^)
        if self._settings._capacity_block_hours:
            try:
                var offerings = self._api.capacity_block_offerings(region, self._settings._capacity_block_hours.value())
                var priced = List[BlockSale]()
                for offering in offerings:
                    priced.append(BlockSale(offering.copy(), upfront(offering)))
                for block in priced:
                    var key = block.offering.instance_type.as_str()
                    var sold = answers.blocks.pop(key, List[BlockSale]())
                    _add_block(sold, block.copy())
                    answers.blocks[key] = sold^
            except e:
                raise CallError(Action.DescribeCapacityBlockOfferings(), e^)
        return answers^

    def _read(self) raises CallError -> CatalogAnswer:
        var answers = self._answers()
        var selected = List[InstanceTypeInfo]()
        for info in answers.types:
            if self._settings.selects(info):
                _add_type(selected, info.copy())
        var quotas = _Quotas()
        var offers = List[Offer]()
        var unrunnable = 0
        for info in selected:
            var made: Machine
            try:
                made = machine(info)
            except dropped:
                if dropped == Dropped.Arch:
                    unrunnable += 1
                else:
                    warn("a GPU with no name: no offer: " + info.name.as_str())
                continue
            if made.unknown_gpu:
                warn(
                    "a GPU name the translation does not know passes through as its spelling: "
                    + info.name.as_str()
                    + ": "
                    + made.unknown_gpu.value()
                )
            var key = info.name.as_str()
            var zones = answers.zones.get(key).or_else(List[Zone]())
            var on_demand_cents = answers.on_demand.get(key)
            var spot_cents = answers.spot.get(key).or_else(List[SpotCents]())
            var blocks = answers.blocks.get(key).or_else(List[BlockSale]())
            var sale = Sale(
                zones=zones.copy(),
                on_demand=on_demand_cents,
                spot=spot_cents^,
                quota=quotas.of(self._api, self._settings, info, len(zones) > 0),
                blocks=blocks^,
            )
            for offer in offers_for(made, info.name, sale, self._settings.purchase()):
                offers.append(offer.copy())
        if unrunnable > 0:
            warn(String(unrunnable) + " instance types with no architecture the scheduler runs have no offer")
        return CatalogAnswer(offers=offers^, notes=quotas.notes.copy())
