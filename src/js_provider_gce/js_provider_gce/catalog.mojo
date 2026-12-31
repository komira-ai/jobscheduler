# =============================================================================
# catalog.mojo: the catalog: the cloud's answers read through the port,
# selected by the settings and translated into offers.
#
# The port of `catalog.rs` of the Rust crate js-provider-gce. The Rust
# `Arc<dyn GceApi>` is the type parameter `A`: a `GceCatalog` holds the client
# it is given (a copy of a client is the same client). Machine types and
# accelerator types are ordered by name, then zone, by a stable binary
# insertion over their positions, and a name and zone listed twice keep the
# first record.
# =============================================================================

from js_elastic import Offer, ProviderError

from .api import GceApi, PurchaseKind
from .error import ApiError, CallError, SettingsError
from .gpu import attachable_counts
from .log import GceLog, LogField, LogLevel
from .method import Method
from .model import (
    AcceleratorTypeInfo,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Project,
    Region,
    Zone,
)
from .price import Prices
from .quota import RegionQuotas
from .translate import Dropped, Machine, machine, offers_for


struct GceCatalogSettings(Copyable, Movable, Equatable):
    """What the configuration selects for one Compute Engine catalog: the
    project, the zones, the provisioning models in order and the machine types
    it allows. It selects and limits, and never says what a machine type
    provides."""

    var _project: Project
    var _zones: List[Zone]
    var _purchase: List[PurchaseKind]
    var _allowed: Optional[List[MachineTypeName]]

    def __init__(
        out self,
        var project: Project,
        var zones: List[Zone],
        var purchase: List[PurchaseKind],
        var allowed: Optional[List[MachineTypeName]],
    ):
        self._project = project^
        self._zones = zones^
        self._purchase = purchase^
        self._allowed = allowed^

    @staticmethod
    def new(
        project: String,
        zones: List[String],
        purchase: List[String],
        allowed_machine_types: Optional[List[String]],
    ) raises SettingsError -> Self:
        """The settings of the `project` key, the `zones` list, the ordered
        `purchase` list and the `allowed_machine_types` list (none: not set).
        Raises the `SettingsError` naming the key: a project that is not a
        project id, an empty zone list, a zone that is not a zone name or is
        listed twice, an empty purchase list, and a purchase option that is not
        `on-demand` or `spot` or is listed twice. The allow list is kept
        sorted, a name given twice once."""
        var checked = Project.new(project)
        var parsed = List[Zone]()
        for name in zones:
            var zone = Zone.new(name)
            for known in parsed:
                if known == zone:
                    raise SettingsError.ZoneTwice(zone.as_str())
            parsed.append(zone^)
        var kinds = List[PurchaseKind]()
        for text in purchase:
            var kind = PurchaseKind.parse(text)
            for known in kinds:
                if known == kind:
                    raise SettingsError.PurchaseTwice(kind.name())
            kinds.append(kind)
        if len(parsed) == 0:
            raise SettingsError.NoZone()
        if len(kinds) == 0:
            raise SettingsError.NoPurchase()
        var allowed = Optional[List[MachineTypeName]]()
        if allowed_machine_types:
            var names = List[MachineTypeName]()
            for text in allowed_machine_types.value():
                var at = 0
                var found = False
                while at < len(names):
                    if names[at].as_str() == text:
                        found = True
                        break
                    if names[at].as_str() > text:
                        break
                    at += 1
                if not found:
                    names.insert(at, MachineTypeName(text))
            allowed = Optional[List[MachineTypeName]](names^)
        return Self(checked^, parsed^, kinds^, allowed^)

    def project(self) -> Project:
        """The project."""
        return self._project.copy()

    def zones(self) -> List[Zone]:
        """The zones, in the configured order."""
        return self._zones.copy()

    def purchase(self) -> List[PurchaseKind]:
        """The provisioning models, in the configured order."""
        return self._purchase.copy()

    def allowed(self) -> Optional[List[MachineTypeName]]:
        """The machine types the configuration allows, sorted without repeats;
        none when no allow list is set (an empty list allows nothing)."""
        return self._allowed.copy()

    def _regions(self) -> List[Region]:
        """The regions of the zones, sorted without repeats."""
        var out = List[Region]()
        for zone in self._zones:
            var region = zone.region()
            var at = 0
            var found = False
            while at < len(out):
                if out[at] == region:
                    found = True
                    break
                if out[at] > region:
                    break
                at += 1
            if not found:
                out.insert(at, region^)
        return out^

    def _lists(self, name: MachineTypeName) -> Bool:
        """Whether the allow list names `name`, or there is no allow list."""
        if not self._allowed:
            return True
        for allowed in self._allowed.value():
            if allowed == name:
                return True
        return False

    def _candidates(
        self, info: MachineTypeInfo, offered: List[AcceleratorTypeInfo]
    ) -> List[Optional[AttachedAccelerator]]:
        """The accelerators `info` is offered with: with an allow list,
        nothing for a type it does not name, and for one it names the type as
        it is (with or without built-in accelerators); with none, the type as
        it is only when it has built-in accelerators. Then, either way, one
        per accelerator of `offered` (the zone's accelerator types) and number
        of it that the type may have attached. None stands for the type as it
        is."""
        var candidates = List[Optional[AttachedAccelerator]]()
        if not self._lists(info.name):
            return candidates^
        if Bool(self._allowed) or len(info.accelerators) > 0:
            candidates.append(Optional[AttachedAccelerator]())
        for accelerator in offered:
            var counts = attachable_counts(
                info.name, accelerator.name, accelerator.max_per_instance, info.vcpus, info.memory_mib
            )
            for count in counts:
                candidates.append(
                    Optional[AttachedAccelerator](AttachedAccelerator(accelerator.name.copy(), count))
                )
        return candidates^

    def __eq__(self, other: Self) -> Bool:
        if self._project != other._project:
            return False
        if len(self._zones) != len(other._zones) or len(self._purchase) != len(other._purchase):
            return False
        for i in range(len(self._zones)):
            if self._zones[i] != other._zones[i]:
                return False
        for i in range(len(self._purchase)):
            if self._purchase[i] != other._purchase[i]:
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
    """Something the catalog could not read and did without: a region's
    quotas, so the offers of that region carry no quota."""

    # The region.
    var region: Region
    # How the read failed.
    var error: ApiError

    def __eq__(self, other: Self) -> Bool:
        return self.region == other.region and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct CatalogAnswer(Copyable, Movable):
    """A catalog that was read: the offers, and the notes of what it did
    without."""

    # The offers, ordered by machine type, zone, the accelerators (built in or
    # none first, then attached ones by name and number) and the provisioning
    # model (in the configured order).
    var offers: List[Offer]
    # What could not be read; the offers stand without it.
    var notes: List[CatalogNote]


@fieldwise_init
struct _RegionPrices(Copyable, Movable):
    var region: Region
    var prices: Prices


@fieldwise_init
struct _RegionRead(Copyable, Movable):
    var region: Region
    var quotas: Optional[RegionQuotas]


struct _Quotas(Movable):
    """The quotas read in one catalog call, each region once, and the notes of
    the reads that failed."""

    var read: List[_RegionRead]
    var notes: List[CatalogNote]

    def __init__(out self):
        self.read = List[_RegionRead]()
        self.notes = List[CatalogNote]()

    def of[A: GceApi](mut self, api: A, project: Project, region: Region) -> Int:
        """The position in `read` of the quotas of `region`, read the first
        time a region is asked for. A read that fails leaves the region
        without quotas and adds a note."""
        for i in range(len(self.read)):
            if self.read[i].region == region:
                return i
        try:
            var metrics = api.region_quotas(project, region)
            self.read.append(_RegionRead(region.copy(), Optional[RegionQuotas](RegionQuotas.read(metrics))))
        except error:
            self.notes.append(CatalogNote(region.copy(), error^))
            self.read.append(_RegionRead(region.copy(), Optional[RegionQuotas]()))
        return len(self.read) - 1


def _name_zone_before(a_name: String, a_zone: Zone, b_name: String, b_zone: Zone) -> Bool:
    """Whether the key `(a_name, a_zone)` sorts before `(b_name, b_zone)`."""
    if a_name != b_name:
        return a_name < b_name
    return a_zone < b_zone


def _same_key(a_name: String, a_zone: Zone, b_name: String, b_zone: Zone) -> Bool:
    return a_name == b_name and a_zone == b_zone


def _sorted_machine_types(types: List[MachineTypeInfo], zones: List[Zone]) -> List[MachineTypeInfo]:
    """The types in `zones`, ordered by name then zone (equal keys stay in the
    order they came), the first of each key only."""
    var order = List[Int]()
    for i in range(len(types)):
        var in_zone = False
        for zone in zones:
            if zone == types[i].zone:
                in_zone = True
                break
        if not in_zone:
            continue
        var low = 0
        var high = len(order)
        while low < high:
            var mid = (low + high) // 2
            var at = order[mid]
            if _name_zone_before(types[i].name.as_str(), types[i].zone, types[at].name.as_str(), types[at].zone):
                high = mid
            else:
                low = mid + 1
        order.insert(low, i)
    var out = List[MachineTypeInfo]()
    for i in range(len(order)):
        var info = types[order[i]].copy()
        if len(out) > 0:
            ref last = out[len(out) - 1]
            if _same_key(last.name.as_str(), last.zone, info.name.as_str(), info.zone):
                continue
        out.append(info^)
    return out^


def _sorted_accelerator_types(types: List[AcceleratorTypeInfo]) -> List[AcceleratorTypeInfo]:
    """The types ordered by name then zone (equal keys stay in the order they
    came), the first of each key only."""
    var order = List[Int]()
    for i in range(len(types)):
        var low = 0
        var high = len(order)
        while low < high:
            var mid = (low + high) // 2
            var at = order[mid]
            if _name_zone_before(types[i].name.as_str(), types[i].zone, types[at].name.as_str(), types[at].zone):
                high = mid
            else:
                low = mid + 1
        order.insert(low, i)
    var out = List[AcceleratorTypeInfo]()
    for i in range(len(order)):
        var info = types[order[i]].copy()
        if len(out) > 0:
            ref last = out[len(out) - 1]
            if _same_key(last.name.as_str(), last.zone, info.name.as_str(), info.zone):
                continue
        out.append(info^)
    return out^


struct GceCatalog[A: GceApi](Movable):
    """The Compute Engine catalog of one project's zones over the port: the
    read half of the Compute Engine provider."""

    var _api: Self.A
    var _settings: GceCatalogSettings
    var _log: GceLog

    def __init__(out self, var api: Self.A, var settings: GceCatalogSettings, var log: GceLog):
        """The catalog of `settings` over `api`, which says what it passes
        over to `log`."""
        self._api = api^
        self._settings = settings^
        self._log = log^

    def catalog(self) raises ProviderError -> CatalogAnswer:
        """What Compute Engine could launch now in the zones, as offers in the
        scheduler's vocabulary.

        The machine types, the accelerator types and the prices of every
        region of the zones must all be read; quotas need not be. With an allow
        list the catalog holds every type it names, with or without
        accelerators; with none, only the offers with an accelerator (a zone
        has hundreds of machine types, and the list is how the configuration
        selects CPU types). A type whose architecture cannot be determined, or
        whose accelerator has no name, has no offer, and is logged.

        Raises `ProviderError` naming the method that failed and the cloud's
        error reason when one of the reads the catalog cannot do without
        fails, or a price in an answer cannot be read. A failure is never an
        empty catalog, and never a part of one."""
        try:
            return self._read()
        except error:
            raise ProviderError(String(error))

    def _read(self) raises CallError -> CatalogAnswer:
        var project = self._settings.project()
        var zones = self._settings.zones()
        var types = List[MachineTypeInfo]()
        try:
            types = self._api.machine_types(project, zones)
        except error:
            raise CallError(Method.MachineTypes, error^)
        var accelerators = List[AcceleratorTypeInfo]()
        try:
            accelerators = self._api.accelerator_types(project, zones)
        except error:
            raise CallError(Method.AcceleratorTypes, error^)
        var prices = List[_RegionPrices]()
        for region in self._settings._regions():
            try:
                var skus = self._api.prices(region)
                prices.append(_RegionPrices(region.copy(), Prices.read(skus)))
            except error:
                raise CallError(Method.Prices, error^)
        types = _sorted_machine_types(types, zones)
        accelerators = _sorted_accelerator_types(accelerators)
        var none = Prices()
        var quotas = _Quotas()
        var offers = List[Offer]()
        var unknown = List[String]()
        var no_arch = 0
        for info in types:
            var offered = List[AcceleratorTypeInfo]()
            for accelerator in accelerators:
                if accelerator.zone == info.zone:
                    offered.append(accelerator.copy())
            var candidates = self._settings._candidates(info, offered)
            if len(candidates) == 0:
                continue
            var region = info.zone.region()
            var priced_at = -1
            for i in range(len(prices)):
                if prices[i].region == region:
                    priced_at = i
                    break
            var quotas_at = quotas.of(self._api, project, region)
            for attached in candidates:
                var accelerator = attached.copy()
                if not accelerator and len(info.accelerators) > 0:
                    accelerator = Optional[AttachedAccelerator](info.accelerators[0].copy())
                var made = Optional[Machine]()
                try:
                    made = Optional[Machine](machine(info, accelerator))
                except dropped:
                    if dropped == Dropped.Arch:
                        no_arch += 1
                        break
                    var fields = List[LogField]()
                    fields.append(LogField("machine_type", String(info.name)))
                    self._log.say(LogLevel.Warn, "an accelerator with no name: no offer", fields)
                    continue
                var spelling = made.value().unknown_accelerator.copy()
                if spelling:
                    var seen = False
                    for known in unknown:
                        if known == spelling.value():
                            seen = True
                            break
                    if not seen:
                        unknown.append(spelling.value())
                        var fields = List[LogField]()
                        fields.append(LogField("spelling", spelling.value()))
                        self._log.say(
                            LogLevel.Warn,
                            "an accelerator name the translation does not know passes through as its spelling",
                            fields,
                        )
                if priced_at >= 0:
                    offers.extend(
                        offers_for(
                            info,
                            attached,
                            made.value(),
                            prices[priced_at].prices,
                            quotas.read[quotas_at].quotas,
                            self._settings._purchase,
                        )
                    )
                else:
                    offers.extend(
                        offers_for(
                            info,
                            attached,
                            made.value(),
                            none,
                            quotas.read[quotas_at].quotas,
                            self._settings._purchase,
                        )
                    )
        if no_arch > 0:
            var fields = List[LogField]()
            fields.append(LogField("count", String(no_arch)))
            self._log.say(
                LogLevel.Warn, "machine types whose architecture cannot be determined have no offer", fields
            )
        return CatalogAnswer(offers^, quotas.notes.copy())
