# =============================================================================
# fixtures.mojo: the fixtures the tests of this package share.
#
# The port of crates/js-scaler/tests/common/mod.rs, as far as the modules of
# this package go (the rig that drives `step` comes with `step`). Every test
# builds its input by hand and names the time it runs at; none reads a clock or
# waits. The records the golden files hold are built here too (`sample`), so the
# tests of the file's text and of the shared fixtures build one set of records.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from std.os import abort

from js_elastic import AcquireId, Demand, Held, Offer, PriceUnit, SchedulerId
from js_types import (
    Accelerator,
    AcceleratorNeed,
    ExecMode,
    FormFactor,
    HostId,
    HostMark,
    HostState,
    Interconnect,
    JobNetwork,
    Model,
    ProviderId,
    RequestId,
    Resources,
    Vendor,
    accelerator_of,
)

from .budget import Budgets
from .input import AcquireResult, HostFacts, Input, PoolInput, ReleaseResult, Waiting
from .millis import Millis
from .ordered import OrderedMap
from .record import Phase, Record, StoredExec, StoredOffer
from .records import Cooldown, CooldownReason, Records
from .settings import Health, LaunchMode, Settings

# The time the tests start at: well past one day, so a day window has room
# behind it.
comptime START: UInt64 = 1000000000000

# A second, a minute, an hour and a day, in milliseconds.
comptime SECOND: UInt64 = 1000
comptime MINUTE: UInt64 = 60000
comptime HOUR: UInt64 = 3600000
comptime DAY: UInt64 = 86400000

# 1 GiB.
comptime GIB: UInt64 = 1073741824


def at(millis: UInt64) -> Millis:
    """The instant `millis` after the start."""
    return Millis.new(START + millis)


def accel(class_: String, count: UInt32) raises -> Optional[Accelerator]:
    """`count` accelerators of the spelling `class_`, as a provider reports
    them."""
    return Optional[Accelerator](
        accelerator_of(Model.parse(class_), count, Optional[UInt64]())
    )


def offer(id: String, price: UInt64) raises -> Offer:
    """An offer of a linux x86_64 machine with one a10 gpu, at `price` cents
    per hour."""
    return Offer(
        id=id.copy(),
        zone=Optional[String]("z1"),
        cpu_millis=8000,
        memory_bytes=64 * GIB,
        disk_bytes=512 * GIB,
        accelerator=accel("nvidia-a10", 1),
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](price),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def gb300_offer(id: String, price: UInt64) raises -> Offer:
    """An offer of the same machine as `offer` with one `nvidia-gb300`, a model
    the alias table does not know, whose 80 GiB of memory per device, vendor,
    interconnect and form factor the offer states and its class spelling
    cannot."""
    var made = offer(id, price)
    made.accelerator = Optional[Accelerator](
        Accelerator(
            vendor=Vendor.parse("nvidia"),
            model=Model.parse("nvidia-gb300"),
            variant=Optional[Model](),
            count=1,
            memory_per_device=Optional[UInt64](80 * GIB),
            form_factor=Optional[FormFactor](FormFactor.Sxm),
            interconnect=Optional[Interconnect](Interconnect.new("nvlink", 8)),
        )
    )
    return made^


def demand() raises -> Demand:
    """What a job needs: a linux x86_64 machine with the a10 and a little of the
    rest."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse("nvidia-a10"))
    need.count = 1
    return Demand(
        resources=Resources.new(4000, 16 * GIB, 1, Optional[String]("nvidia-a10")),
        disk_bytes=Optional[UInt64](100 * GIB),
        os=Optional[String]("linux"),
        arch=Optional[String]("x86_64"),
        isa_level=None,
        os_version=None,
        exec=Optional[ExecMode](ExecMode.Container),
        accelerator=Optional[AcceleratorNeed](need^),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def gb300_request(id: String) raises -> Waiting:
    """A request that needs one nvidia accelerator with 80 GiB of memory,
    whatever the model."""
    var waiting = request(id)
    waiting.demand.resources = Resources.new(
        4000, 16 * GIB, 1, Optional[String]("nvidia-gb300")
    )
    var need = AcceleratorNeed.default()
    need.vendor = Optional[Vendor](Vendor.parse("nvidia"))
    need.memory_per_device = Optional[UInt64](80 * GIB)
    need.count = 1
    waiting.demand.accelerator = Optional[AcceleratorNeed](need^)
    return waiting^


def request(id: String) raises -> Waiting:
    """A request that needs `demand()`."""
    return Waiting(
        id=RequestId.new(id), demand=demand(), reserved=Optional[HostId]()
    )


def reserved(id: String, host: String) raises -> Waiting:
    """A request that holds a reservation on `host`."""
    var waiting = request(id)
    waiting.reserved = Optional[HostId](HostId.new(host))
    return waiting^


def settings(pool: String) -> Settings:
    """Live settings with room: four machines, 1000 cents an hour, 100000 a
    day."""
    var made = Settings.new(pool, 4, 1000, 100000)
    made.launch = LaunchMode.Live
    return made^


def pool(var settings: Settings) raises -> PoolInput:
    """A pool whose checks pass, whose list is empty and whose catalog is one a10
    offer at 60 cents an hour (a cent a minute)."""
    var offers = List[Offer]()
    offers.append(offer("a10", 60))
    return PoolInput(
        settings=settings^,
        health=Health.Available,
        offers=offers^,
        later_offers=OrderedMap[ProviderId, List[Offer]](),
        held=Optional[List[Held]](List[Held]()),
        listed_by=OrderedMap[String, ProviderId](),
        unresolved=List[AcquireId](),
        catalog_refreshed=False,
    )


def host(name: String, pool: String) raises -> HostFacts:
    """A host of the shape of `offer("a10", _)`: live, unmarked, doing
    nothing."""
    var shape = offer("a10", 0)
    shape.price_cents_per_hour = Optional[UInt64]()
    return HostFacts(
        id=HostId.new(name),
        pool=pool.copy(),
        state=HostState.Live,
        shape=Optional[Offer](shape^),
        mark=Optional[HostMark](),
        busy=False,
        lease_given_up=False,
        heard_since_hello=True,
    )


def input(var pool: PoolInput) raises -> Input:
    """An input with one pool and nothing waiting."""
    var pools = List[PoolInput]()
    pools.append(pool^)
    return Input(
        scheduler=SchedulerId.new("sched"),
        pools=pools^,
        waiting=List[Waiting](),
        hosts=List[HostFacts](),
        registry_complete=True,
        acquired=List[AcquireResult](),
        released=List[ReleaseResult](),
        not_found=List[String](),
        entropy=List[List[UInt8]](),
        budgets=Budgets.default(),
        brake_resets=List[String](),
        reclaimed=List[String](),
    )


def draw(n: UInt64) -> List[UInt8]:
    """The random value number `n`: 16 bytes, big-endian, so an acquire id made
    from it is the pool, a dash and `draw_text(n)`."""
    var out = List[UInt8](length=16, fill=0)
    for i in range(8):
        out[15 - i] = UInt8((n >> UInt64(8 * i)) & 0xFF)
    return out^


def draw_text(n: UInt64) -> String:
    """The 32 hex digits of `draw(n)`."""
    var digits = String("0123456789abcdef").as_bytes()
    var out = List[UInt8]()
    for b in draw(n):
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 15)])
    return String(unsafe_from_utf8=Span(out))


def has(text: String, part: String) -> Bool:
    """Whether `text` holds `part`."""
    return text.find(part).or_else(-1) >= 0


def replace_once(text: String, old: String, new: String) -> String:
    """`text` with the first `old` in it replaced by `new` (Rust's `replacen`
    with a count of 1). `old` must be in `text`: a test that edits a text names
    a part of it."""
    var at = text.find(old).or_else(-1)
    if at < 0:
        abort(String("replace_once: not found: ", old))
    return String(text[byte=0:at]) + new + String(text[byte = at + old.byte_length() :])


def trim_end(text: String) -> String:
    """`text` without the newlines at its end."""
    var end = text.byte_length()
    var bytes = text.as_bytes()
    while end > 0 and bytes[end - 1] == 10:
        end -= 1
    return String(text[byte=0:end])


def read_text(path: String) raises -> String:
    """The text of the file `path` (a path of the test's staged data)."""
    with open(path, "r") as f:
        return f.read()


def record(phase: Phase, price: UInt64, launched: UInt64) raises -> Record:
    """A record of a machine of the pool "gpu" in `phase`, launched `launched`
    milliseconds after the start at `price` cents an hour. Its name and acquire
    id are made from the two, so two records differ."""
    var tag = String(launched, "-", price)
    return Record(
        pool=String("gpu"),
        acquire=Optional[AcquireId](AcquireId.new(String("made-", tag))),
        name=String("js-made-", tag),
        offer=StoredOffer.from_offer(offer("a10", price)),
        price_cents_per_hour=price,
        phase=phase,
        since=at(launched),
        launched_at=at(launched),
        token_expires=Optional[Millis](),
        cloud_id=Optional[String](String("i-", tag)),
        retry_at=Optional[Millis](),
        attempt=0,
        gone_at=Optional[Millis](),
        registered=False,
        condemned=False,
        clean_lists=0,
        last_clean=Optional[Millis](),
        seen_live=False,
        ends_at=Optional[Millis](),
        provider=Optional[String](),
    )


def sample() raises -> Records:
    """The records the golden files hold: one launch with every optional field
    empty, and an orphan with every one of them set, in the other execution
    mode, one silent machine and one missing machine."""
    var launching = record(Phase.Launching, 60, 0)
    var orphan = record(Phase.Orphan, 90, MINUTE)
    orphan.acquire = Optional[AcquireId]()
    orphan.name = String("")
    orphan.offer.exec = StoredExec.SandboxExec
    orphan.token_expires = Optional[Millis](at(2 * MINUTE))
    orphan.cloud_id = Optional[String]("i-stray")
    orphan.retry_at = Optional[Millis](at(4 * MINUTE))
    orphan.attempt = 3
    orphan.gone_at = Optional[Millis](at(5 * MINUTE))
    orphan.registered = True
    orphan.condemned = True
    orphan.clean_lists = 2
    orphan.last_clean = Optional[Millis](at(3 * MINUTE))
    orphan.seen_live = True
    var records = Records()
    records.instances.append(launching^)
    records.instances.append(orphan^)
    records.last_step = Optional[Millis](at(40 * SECOND))
    records.cooldowns.insert(
        String("gpu"), Cooldown(at(10 * MINUTE), CooldownReason.BootFailed)
    )
    records.silent_since.insert(String("js-made-0-60"), at(30 * SECOND))
    records.missing_since.insert(String("js-gone-away"), at(2 * MINUTE))
    return records^
