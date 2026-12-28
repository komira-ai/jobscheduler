# =============================================================================
# test_provider.mojo: the contract of a provider that launches machines
# (`ProviderError`, `CheckResult`, `AcquireRequest`, `ProviderEvent`,
# `NoEvents`, `CapacityProvider` and its default methods).
#
# The port of the tests of crates/js-elastic/src/provider.rs. `Bare` is the
# stand-in that implements only the required calls.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_types import (
    Accelerator,
    ExecMode,
    IsaLevel,
    Model,
    ProviderId,
    accelerator_of,
)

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
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    PriceUnit,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    Purchase,
    Quota,
    ReadyCatalog,
    Released,
    SchedulerId,
    SignedIdentity,
    block_on,
)


def _offer() raises -> Offer:
    return Offer(
        id="type",
        zone=Optional[String](),
        cpu_millis=1,
        memory_bytes=1,
        disk_bytes=1,
        accelerator=Optional[Accelerator](
            accelerator_of(Model.parse("x"), 1, Optional[UInt64]())
        ),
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


def _request() raises -> AcquireRequest:
    var scheduler = SchedulerId.new("s")
    var acquire = AcquireId.new("a")
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="gpu",
        name=HostName.derive(scheduler, acquire),
        offer=_offer(),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("join-token-MARKER"),
    )


struct Bare(CapacityProvider, Copyable, Movable):
    """A provider that implements only the required calls."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    def __init__(out self):
        pass

    def id(self) -> ProviderId:
        return ProviderId(_checked="bare")

    def can_launch(self) -> Bool:
        return False

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        if id.as_str() == "i-gone":
            return Observed.Absent()
        if id.as_str() == "i-off":
            return Observed.Present(HostStatus.Terminated())
        return Observed.Unknown()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()


def _list_text(provider: Bare) -> String:
    """The error text of `Bare.list`; the count of machines it lists when it
    answers."""
    try:
        return String(len(provider.list()))
    except e:
        return String(e)


def test_an_error_reads_as_its_message_and_a_request_hides_its_payload() raises:
    """An error reads as the provider's words and compares by them, and a
    request writes its payload as `***` and not as text; catches a request
    that shows its secret."""
    var error = ProviderError("the list is not complete")
    assert_equal(String(error), "the list is not complete")
    assert_true(error == ProviderError("the list is not complete"))
    assert_true(error != ProviderError("another"))

    var request = _request()
    var shown = String(request)
    assert_false("MARKER" in shown, shown)
    assert_true("***" in shown, shown)
    assert_true("gpu" in shown)
    assert_true("BootPayload(***)" in shown)


def test_a_provider_that_says_nothing_has_no_unresolved_call_and_finds_nothing_gone() raises:
    """The defaults of the optional calls: no unresolved call, no event
    stream, and a machine gone only when its read by id answers absent, a read
    with no answer and a terminated machine are not gone; catches a default
    that reads no answer or terminated as gone."""
    var bare = Bare()
    var id = HostRef("i-1")
    assert_equal(len(bare.unresolved()), 0)
    assert_false(Bool(bare.events()))
    assert_false(bare.is_gone(id))
    assert_false(bare.is_gone(HostRef("i-off")))
    assert_true(bare.is_gone(HostRef("i-gone")))
    assert_equal(len(bare.checks()), 0)
    # The required calls of the stand-in, so that it is whole.
    assert_equal(bare.id().as_str(), "bare")
    assert_false(bare.can_launch())
    assert_true(bare.capabilities() == ProviderCaps())
    assert_true(bare.capacity().can_add == Optional[UInt32]())
    assert_equal(
        len(block_on(bare.catalog(), CancellationToken.never())), 0
    )
    assert_equal(len(bare.host_prep(_offer())), 0)
    assert_equal(bare.payload_limit(), 0)
    assert_equal(_list_text(bare), "0")
    assert_true(bare.release(id).is_unknown())
    assert_true(bare.acquire(_request()).is_unknown())
    var hello = Hello(
        name="js-0-0",
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )
    assert_false(Bool(bare.verify_instance(hello)))
    assert_true(bare.observe(id).is_unknown())


def test_a_reclaim_notice_names_its_machine() raises:
    """A notice names the machine it is about and compares by it; catches a
    notice that forgets its machine."""
    var notice = ProviderEvent.Reclaimed(HostRef("i-1"))
    assert_true(notice == ProviderEvent.Reclaimed(HostRef("i-1")))
    assert_true(notice != ProviderEvent.Reclaimed(HostRef("i-2")))
    assert_true(notice.reclaimed() == HostRef("i-1"))
    assert_equal(String(notice), "Reclaimed(i-1)")


def test_a_check_is_held_noted_or_failed() raises:
    """A check that held has neither failure nor note, one that held with a
    note keeps the note, and a failed one keeps its reason; catches a check
    that mixes its note and its failure."""
    var held = CheckResult.held("ssh_key")
    assert_equal(held.name, "ssh_key")
    assert_false(Bool(held.failure))
    assert_false(Bool(held.note))
    var noting = CheckResult.held_noting("ssh_key", "makes one")
    assert_equal(noting.note.value(), "makes one")
    assert_false(Bool(noting.failure))
    var failed = CheckResult.failed("ssh_key", "missing")
    assert_equal(failed.failure.value(), "missing")
    assert_false(Bool(failed.note))
    assert_true(held == CheckResult.held("ssh_key"))
    assert_true(held != noting)
    assert_true(held != failed)
    assert_true(held != CheckResult.held("firewall"))
    assert_true(noting != CheckResult.held_noting("ssh_key", "other"))
    assert_true(failed != CheckResult.failed("ssh_key", "other"))


def test_the_default_events_stream_has_no_notice() raises:
    """The stream of a provider that sends no notices answers none, every
    time; catches a stream that invents a notice."""
    var events = NoEvents()
    assert_false(Bool(events.next()))
    assert_false(Bool(events.next()))


def test_a_check_and_a_request_write_their_full_text() raises:
    """A check writes its name, failure and note and a request writes its lifetime and every label in order. Catches a text that drops the failure, the lifetime or a label."""
    assert_equal(
        String(CheckResult.held_noting("ssh_key", "makes one")),
        'CheckResult { name: "ssh_key", failure: None, note: Some("makes one") }',
    )
    assert_equal(
        String(CheckResult.failed("ssh_key", "missing")),
        'CheckResult { name: "ssh_key", failure: Some("missing"), note: None }',
    )
    var labels = List[Tuple[String, String]]()
    labels.append((String("k1"), String("v1")))
    labels.append((String("k2"), String("v2")))
    var scheduler = SchedulerId.new("s")
    var acquire = AcquireId.new("a")
    var name = HostName.derive(scheduler, acquire)
    var request = AcquireRequest(
        acquire=acquire.copy(),
        pool="gpu",
        name=name.copy(),
        offer=_offer(),
        lifetime_ms=Optional[UInt64](UInt64(900)),
        labels=labels^,
        payload=BootPayload("join-token-MARKER"),
    )
    assert_equal(
        String(request),
        "AcquireRequest { acquire: "
        + String(acquire)
        + ', pool: "gpu", name: '
        + String(name)
        + ", offer: "
        + String(_offer())
        + ', lifetime: Some(900ms), labels: [("k1", "v1"), ("k2", "v2")],'
        " payload: BootPayload(***) }",
    )


def main() raises:
    test_an_error_reads_as_its_message_and_a_request_hides_its_payload()
    test_a_provider_that_says_nothing_has_no_unresolved_call_and_finds_nothing_gone()
    test_a_reclaim_notice_names_its_machine()
    test_a_check_is_held_noted_or_failed()
    test_the_default_events_stream_has_no_notice()
    test_a_check_and_a_request_write_their_full_text()
    print("test_provider: PASS")
