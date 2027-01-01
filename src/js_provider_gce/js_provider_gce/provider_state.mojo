# =============================================================================
# provider_state.mojo: what the handles of one provider share, and the small
# readers and writers of it: the log, the table of inserts with no answer, the
# reading of an offer into what an acquire would launch, and the claims of the
# rows a list shows.
#
# The state of `GceProvider` of the Rust crate js-provider-gce (`provider.rs`).
#
# What differs from the Rust crate: the provider is generic over its API, its
# clock and its identity check where Rust holds trait objects. Each of the two
# locks (the launch lock with the table of inserts with no answer, and the
# records) is a komira `SpinMutex` next to what it guards; no path raises while
# holding one. Times are the nanoseconds of the clock.
# =============================================================================

from clock import Clock
from sync import SpinMutex

from js_elastic import AcquireId, Claim, Held, HostName, Offer, Purchase

from .api import GceApi
from .catalog import GceCatalog, GceCatalogSettings
from .config import GceConfig
from .identity import IdentityVerifier
from .launch import Instance, Label, ProvisioningModel
from .log import GceLog, LogField, LogLevel
from .model import AcceleratorTypeName, AttachedAccelerator, MachineTypeName, Zone
from .own import Owner
from .records import Records


@fieldwise_init
struct Sent(Copyable, Movable):
    """An insert that got no answer: its acquire id and when it was sent, in
    the nanoseconds of the clock."""

    var acquire: String
    var at_ns: UInt64


struct Unknown(Movable):
    """The inserts sent that got no answer, by acquire id, with the time they
    were sent. An entry ends when a read shows the instance, when the insert is
    answered, or when the hold runs out. The table sits behind the launch
    lock: holding the lock across the read and the insert is what lets one
    launch run at a time."""

    var rows: List[Sent]

    def __init__(out self):
        self.rows = List[Sent]()

    def get(self, acquire: String) -> Optional[UInt64]:
        """When the insert of `acquire` was sent, if it is unanswered."""
        for row in self.rows:
            if row.acquire == acquire:
                return Optional[UInt64](row.at_ns)
        return None

    def remove(mut self, acquire: String):
        """Ends the entry of `acquire`."""
        for i in range(len(self.rows)):
            if self.rows[i].acquire == acquire:
                _ = self.rows.pop(i)
                return

    def put(mut self, acquire: String, at_ns: UInt64):
        """Notes that the insert of `acquire` was sent at `at_ns`, keeping the
        rows sorted by acquire id."""
        var at = 0
        while at < len(self.rows) and self.rows[at].acquire < acquire:
            at += 1
        if at < len(self.rows) and self.rows[at].acquire == acquire:
            self.rows[at].at_ns = at_ns
        else:
            self.rows.insert(at, Sent(acquire, at_ns))

    def retain(mut self, now_ns: UInt64, hold_ns: UInt64):
        """Drops the entries whose hold has run out."""
        var kept = List[Sent]()
        for row in self.rows:
            var age = now_ns - row.at_ns if now_ns > row.at_ns else UInt64(0)
            if age < hold_ns:
                kept.append(row.copy())
        self.rows = kept^


@fieldwise_init
struct Launchable(Copyable, Movable):
    """What an acquire of an offer would launch."""

    var zone: Zone
    var machine_type: MachineTypeName
    var accelerators: Optional[AttachedAccelerator]
    var model: ProvisioningModel


def _parse_count(text: String) -> Optional[UInt32]:
    """`text` as the whole number Rust's `str::parse::<u32>` reads: decimal
    digits with one optional leading `+`."""
    var bytes = text.as_bytes()
    var at = 1 if len(bytes) > 0 and bytes[0] == 0x2B else 0
    if at >= len(bytes):
        return None
    var value: UInt64 = 0
    while at < len(bytes):
        if bytes[at] < 0x30 or bytes[at] > 0x39:
            return None
        value = value * 10 + UInt64(bytes[at] - 0x30)
        if value > 4294967295:
            return None
        at += 1
    return Optional[UInt32](UInt32(value))


def _launchable_of(
    offer: Offer, zones: List[Zone], allowed: Optional[List[MachineTypeName]]
) -> Optional[Launchable]:
    """What an acquire of `offer` would launch: the machine type and the
    attached accelerators its id names (`<type>/<model>` or
    `<type>+<accelerator>x<n>/<model>`), its zone and how it is bought. None
    when the offer has no zone or one the configuration does not list, is not
    on demand or Spot, or is of a type the allow list leaves out."""
    if not offer.zone:
        return None
    var parsed = Optional[Zone]()
    try:
        parsed = Optional[Zone](Zone.new(offer.zone.value()))
    except:
        return None
    var zone = parsed.take()
    var model = ProvisioningModel.Standard
    if not offer.purchase:
        return None
    if offer.purchase.value() == Purchase.Spot():
        model = ProvisioningModel.Spot
    elif offer.purchase.value() != Purchase.OnDemand():
        return None
    var slash = offer.id.find("/").or_else(-1)
    var head = offer.id if slash < 0 else String(offer.id[byte=:slash])
    var machine_type = head
    var accelerators = Optional[AttachedAccelerator]()
    var plus = head.find("+").or_else(-1)
    if plus >= 0:
        machine_type = String(head[byte=:plus])
        var attached = String(head[byte = plus + 1 :])
        var x = attached.rfind("x").or_else(-1)
        if x < 0:
            return None
        var count = _parse_count(String(attached[byte = x + 1 :]))
        if not count or count.value() == 0:
            return None
        accelerators = Optional[AttachedAccelerator](
            AttachedAccelerator(type_name=AcceleratorTypeName(String(attached[byte=:x])), count=count.value())
        )
    if machine_type.byte_length() == 0:
        return None
    var wanted = MachineTypeName(machine_type)
    if allowed:
        var listed = False
        for name in allowed.value():
            if name == wanted:
                listed = True
        if not listed:
            return None
    var inside = False
    for each in zones:
        if each == zone:
            inside = True
    if not inside:
        return None
    return Optional[Launchable](Launchable(zone^, wanted^, accelerators^, model))


struct ProviderState[A: GceApi, K: Clock & Copyable, V: IdentityVerifier](Movable):
    """What the handles of one provider share."""

    var api: Self.A
    var clock: Self.K
    var catalog: GceCatalog[Self.A]
    var zones: List[Zone]
    var config: GceConfig
    var owner: Owner
    var verifier: Self.V
    var log: GceLog
    # The launch lock and what it protects: held across the list and the
    # insert.
    var launch_lock: SpinMutex
    var unknown: Unknown
    var dry_run_logged: Bool
    # What it knows of the instances it holds, for the calls that make no
    # request. Never held while a request is in flight, so those calls never
    # wait for one; taken after the launch lock when both are held.
    var records_lock: SpinMutex
    var records: Records

    def __init__(
        out self,
        var api: Self.A,
        var clock: Self.K,
        var settings: GceCatalogSettings,
        var config: GceConfig,
        var verifier: Self.V,
        var log: GceLog,
    ):
        self.owner = Owner.new(config.scheduler)
        self.zones = settings.zones()
        self.catalog = GceCatalog[Self.A](api.copy(), settings^, log.copy())
        self.api = api^
        self.clock = clock^
        self.config = config^
        self.verifier = verifier^
        self.log = log^
        self.launch_lock = SpinMutex()
        self.unknown = Unknown()
        self.dry_run_logged = False
        self.records_lock = SpinMutex()
        self.records = Records()

    def say(self, level: LogLevel, message: String, var fields: List[LogField]):
        """Says `message` to the log."""
        self.log.say(level, message, fields)

    def launchable(self, offer: Offer) -> Optional[Launchable]:
        """What an acquire of `offer` would launch, if it is launchable."""
        return _launchable_of(offer, self.zones, self.config.allow_list)

    def claimed(self, rows: List[Instance]) -> List[Tuple[Claim, Held]]:
        """Each of `rows` with the claim its marks make, as the scheduler
        holds it."""
        var out = List[Tuple[Claim, Held]]()
        for row in rows:
            out.append((self.owner.claim(row), held_of(row)))
        return out^

    def selecting(self, acquire: Optional[AcquireId]) -> List[Label]:
        """The labels that select what this scheduler launched, and with
        `acquire` what it launched for that acquire."""
        var labels = List[Label]()
        labels.append(self.owner.scheduler_label())
        if acquire:
            labels.append(Owner.acquire_label(acquire.value()))
        return labels^

    def unresolved_names(self, unknown: Unknown) -> List[String]:
        """The names of the instances of the acquires with an insert that got
        no answer."""
        var names = List[String]()
        for row in unknown.rows:
            try:
                names.append(HostName.derive(self.config.scheduler, AcquireId.new(row.acquire)).as_str())
            except:
                pass
        return names^

    def note_unresolved(mut self, var names: List[String]):
        """Hands the records the names of the inserts with no answer."""
        self.records_lock.lock()
        self.records.unresolved(names^)
        self.records_lock.unlock()

    def note_seen(mut self, var rows: List[Tuple[Claim, Held]]):
        """Hands the records what a read showed."""
        self.records_lock.lock()
        self.records.seen(rows^)
        self.records_lock.unlock()


def held_of(instance: Instance) -> Held:
    """The scheduler's view of an instance. Its offer is the machine type: a
    read of an instance does not say which offer it was launched from."""
    var acquire = Owner.acquire_of(instance)
    return Held(
        id=instance.host_ref(),
        acquire=acquire.value() if acquire else String(),
        name=Optional[String](instance.name),
        offer=instance.machine_type.as_str(),
        zone=Optional[String](instance.zone.as_str()),
        status=instance.status.status(),
        ends_unix_seconds=Optional[UInt64](),
    )


def field(name: String, value: String) -> LogField:
    """The log field `name` = `value`."""
    return LogField(name, value)


def fields_of(*items: LogField) -> List[LogField]:
    """A list of the log fields `items`, in order."""
    var out = List[LogField]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^
