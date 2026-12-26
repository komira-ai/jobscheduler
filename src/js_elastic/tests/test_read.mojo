# =============================================================================
# test_read.mojo: the read half of a provider (`ReadHandle`).
#
# The port of the test of crates/js-elastic/src/read.rs. `Recorder` writes down
# the name of every call made on it; a copy of it shares its log, as a copy of
# a provider is the same provider.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_types import Accelerator, ExecMode, IsaLevel, ProviderId

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootPayload,
    BootStep,
    CapacityProvider,
    Capacity,
    CheckResult,
    Held,
    Hello,
    HostName,
    HostRef,
    NoEvents,
    Observed,
    Offer,
    PriceUnit,
    ProviderCaps,
    ProviderError,
    Purchase,
    Quota,
    ReadHandle,
    ReadyCatalog,
    Released,
    SchedulerId,
    SignedIdentity,
    block_on,
)


struct Recorder(CapacityProvider, Copyable, Movable):
    """A provider that writes down the name of every call made on it."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var log: ArcPointer[List[String]]

    def __init__(out self):
        self.log = ArcPointer[List[String]](List[String]())

    def note(self, call: String):
        self.log[].append(call)

    def id(self) -> ProviderId:
        self.note("id")
        return ProviderId(_checked="recorder")

    def can_launch(self) -> Bool:
        self.note("can_launch")
        return True

    def capabilities(self) -> ProviderCaps:
        self.note("capabilities")
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        self.note("catalog")
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        self.note("capacity")
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def checks(self) -> List[CheckResult]:
        self.note("checks")
        return List[CheckResult]()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        self.note("host_prep")
        return List[BootStep]()

    def payload_limit(self) -> Int:
        self.note("payload_limit")
        return 7

    def acquire(self, request: AcquireRequest) -> Acquired:
        self.note("acquire")
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        self.note("list")
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        self.note("release")
        return Released.Unknown()

    def unresolved(self) -> List[AcquireId]:
        self.note("unresolved")
        return List[AcquireId]()

    def observe(self, id: HostRef) -> Observed:
        self.note("observe")
        return Observed.Absent()

    def is_gone(self, id: HostRef) -> Bool:
        self.note("is_gone")
        return True

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        self.note("verify_instance")
        return Optional[HostRef]()


def _offer() -> Offer:
    return Offer(
        id="o",
        zone=Optional[String](),
        cpu_millis=1,
        memory_bytes=1,
        disk_bytes=1,
        accelerator=Optional[Accelerator](),
        os="linux",
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


def _tail(log: List[String], start: Int) -> List[String]:
    """The entries of `log` from `start` on."""
    var out = List[String]()
    for i in range(start, len(log)):
        out.append(log[i])
    return out^


def _list_count(handle: ReadHandle[Recorder]) -> String:
    """The count of machines the handle lists; the error text when it
    raises."""
    try:
        return String(len(handle.list()))
    except e:
        return String(e)


def test_a_read_handle_makes_the_seven_reads_and_nothing_else() raises:
    """Every method of the read handle reaches the provider's method of the
    same name with the provider's answer, and the calls made through a handle
    are exactly the seven reads, while the same provider called directly does
    log an acquire and a release; catches a read wired to the wrong call and
    a handle that grew a purchase."""
    var provider = Recorder()
    var handle = ReadHandle[Recorder](provider.copy())
    var copy = handle.copy()
    var offer = _offer()
    assert_equal(len(block_on(handle.catalog(), CancellationToken.never())), 0)
    assert_equal(len(handle.checks()), 0)
    assert_equal(len(handle.host_prep(offer)), 0)
    assert_equal(copy.payload_limit(), 7)
    assert_equal(_list_count(handle), "0")
    assert_equal(len(handle.unresolved()), 0)
    assert_true(handle.is_gone(HostRef("i")))
    var reads: List[String] = [
        "catalog",
        "checks",
        "host_prep",
        "payload_limit",
        "list",
        "unresolved",
        "is_gone",
    ]
    assert_true(provider.log[] == reads)

    var scheduler = SchedulerId.new("s")
    var acquire = AcquireId.new("a")
    var request = AcquireRequest(
        acquire=acquire.copy(),
        pool="p",
        name=HostName.derive(scheduler, acquire),
        offer=offer.copy(),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("x"),
    )
    assert_true(provider.acquire(request).is_unknown())
    assert_true(provider.release(HostRef("i")).is_unknown())
    var after: List[String] = ["acquire", "release"]
    assert_true(_tail(provider.log[], len(reads)) == after)

    # The calls the handle does not offer, made on the provider itself, are
    # logged too.
    assert_equal(provider.id().as_str(), "recorder")
    assert_true(provider.can_launch())
    assert_true(provider.capabilities() == ProviderCaps())
    assert_equal(provider.capacity().supplied, 0)
    assert_true(provider.observe(HostRef("i")).is_absent())
    var hello = Hello(
        name="n",
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )
    assert_false(Bool(provider.verify_instance(hello)))
    var direct: List[String] = [
        "id",
        "can_launch",
        "capabilities",
        "capacity",
        "observe",
        "verify_instance",
    ]
    assert_true(_tail(provider.log[], len(reads) + 2) == direct)


def main() raises:
    test_a_read_handle_makes_the_seven_reads_and_nothing_else()
    print("test_read: PASS")
