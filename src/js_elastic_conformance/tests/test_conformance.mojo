# =============================================================================
# test_conformance.mojo: the conformance suite against a provider that breaks
# its rules (`acquire_is_idempotent_on_the_acquire_id`,
# `refused_codes_are_the_plain_constants`, `release_terminates_then_reads_back`).
#
# The port of crates/js-elastic/tests/conformance.rs. A case must fail on a
# provider that breaks the rule it pins, so that a green run on a real provider
# means something; the text a case raises starts with its name and its
# assertion message, so each test also pins why the case failed. `Broken`
# keeps its count of launches behind an `ArcPointer`, so a copy of it is the
# same provider. The cases on a launching provider that keeps the rules, and
# one test per assertion of every case, are in test_conformance_flaws.mojo.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from js_types import Accelerator, ExecMode, IsaLevel, ProviderId

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BlockTerms,
    BootPayload,
    BootStep,
    Capacity,
    CapacityProvider,
    Extra,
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
    Purchase,
    Quota,
    ReadyCatalog,
    RefusalCode,
    Released,
    SchedulerId,
)

from js_elastic_conformance import (
    FOREIGN_ACQUIRE,
    OTHER_SCHEDULER,
    Rig,
    acquire_is_idempotent_on_the_acquire_id,
    refused_codes_are_the_plain_constants,
    release_terminates_then_reads_back,
)

# What `_run` answers when the case did not raise.
comptime _NO_RAISE: StaticString = "<the case did not raise>"

# The cases, by the number `_run` takes.
comptime _IDEMPOTENT = 0
comptime _REFUSED = 1
comptime _RELEASE_READS_BACK = 2

# How the stand-in breaks the contract.
# Every acquire launches a new machine, a retry with the same acquire id included.
comptime _B_LAUNCHES_ON_EVERY_ACQUIRE = 0
# No acquire is ever answered.
comptime _B_NEVER_ANSWERS = 1
# A release answers what a terminate would say, without reading the machine back.
comptime _B_ANSWERS_FROM_TERMINATE = 2


def _offer(id: String) -> Offer:
    return Offer(
        id=id,
        zone=Optional[String](),
        cpu_millis=1000,
        memory_bytes=1 << 30,
        disk_bytes=1 << 30,
        accelerator=Optional[Accelerator](),
        os="linux",
        arch="x86_64",
        isa_level=Optional[IsaLevel](),
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(1)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=Optional[Purchase](),
        quota=Optional[Quota](),
        block=Optional[BlockTerms](),
    )


def _request_of(
    scheduler: SchedulerId, acquire: AcquireId, offer_id: String
) -> AcquireRequest:
    return AcquireRequest(
        acquire=acquire.copy(),
        pool="pool",
        name=HostName.derive(scheduler, acquire),
        offer=_offer(offer_id),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload(""),
    )


def _held_by(
    id: String, request: AcquireRequest, status: HostStatus
) -> Held:
    return Held(
        id=HostRef(id),
        acquire=request.acquire.as_str(),
        name=Optional[String](request.name.as_str()),
        offer=request.offer.id,
        zone=Optional[String](),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


struct Broken(CapacityProvider, Copyable, Movable):
    """A provider with one flaw, which counts its launches."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var flaw: Int
    var launched: ArcPointer[Int]

    def __init__(out self, flaw: Int):
        self.flaw = flaw
        self.launched = ArcPointer[Int](0)

    def id(self) -> ProviderId:
        return ProviderId(_checked="broken")

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        var offers = List[Offer]()
        offers.append(_offer("broken-type"))
        return ReadyCatalog.offers(offers^)

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        if self.flaw == _B_NEVER_ANSWERS:
            return Acquired.Unknown()
        self.launched[] += 1
        return Acquired.Accepted(
            _held_by(
                "broken-" + String(self.launched[]),
                request,
                HostStatus.Booting(),
            ),
            List[Extra](),
        )

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        if self.flaw == _B_ANSWERS_FROM_TERMINATE:
            return Released.Terminating(HostStatus.Terminating())
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        return Observed.Unknown()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()


struct BrokenRig(Rig, Movable):
    """The rig of the stand-in: its cloud is the provider itself, and no state
    can be scripted (the cases run here never ask for one)."""

    comptime P = Broken

    var broken: Broken
    var sched: SchedulerId

    def __init__(out self, flaw: Int) raises:
        self.broken = Broken(flaw)
        self.sched = SchedulerId.new("broken-scheduler")

    def provider(self) raises -> Broken:
        return self.broken.copy()

    def scheduler(self) raises -> SchedulerId:
        return self.sched.copy()

    def request(self, acquire: AcquireId) raises -> AcquireRequest:
        return _request_of(self.sched, acquire, "broken-type")

    def make_room(mut self, machines: UInt32) raises:
        self.broken.launched[] = 0

    def refuse_next(mut self, code: RefusalCode) raises:
        pass

    def lose_next_answer_that_landed(mut self) raises:
        pass

    def lose_next_answer_that_did_not_land(mut self) raises:
        pass

    def lose_next_launch_that_did_not_land(mut self) raises:
        pass

    def fail_read_after_next_terminate(mut self) raises:
        pass

    def foreign_machine_exists(mut self) raises -> List[HostRef]:
        return List[HostRef]()

    def fail_list(mut self) raises:
        pass

    def forget(mut self, id: HostRef) raises:
        pass

    def throttle_reads(mut self) raises:
        pass

    def outwait_unresolved(mut self) raises:
        pass

    def launches(self) raises -> Int:
        return self.broken.launched[]

    def terminates(self) raises -> Int:
        return 0



def _run[R: Rig](mut rig: R, which: Int) -> String:
    """The text a case raises on `rig`, or `_NO_RAISE`."""
    try:
        if which == _IDEMPOTENT:
            acquire_is_idempotent_on_the_acquire_id(rig)
        elif which == _REFUSED:
            refused_codes_are_the_plain_constants(rig)
        else:
            release_terminates_then_reads_back(rig)
        return String(_NO_RAISE)
    except e:
        return String(e)


def _broken_fails(flaw: Int, which: Int, expected: String) raises:
    var rig = BrokenRig(flaw)
    var text = _run(rig, which)
    assert_true(
        text.startswith(expected),
        "expected a failure starting `" + expected + "`, got `" + text + "`",
    )


def test_a_conformance_case_fails_on_a_provider_that_breaks_its_rule() raises:
    """The idempotency case fails on a provider that launches a new machine on
    a retry with the same acquire id; catches a case that cannot fail, which
    would make a green run of the suite on a real provider prove nothing."""
    _broken_fails(
        _B_LAUNCHES_ON_EVERY_ACQUIRE,
        _IDEMPOTENT,
        "acquire_is_idempotent_on_the_acquire_id: a retry answers the machine of the first acquire",
    )


def test_a_case_fails_on_a_provider_whose_acquire_never_answers() raises:
    """A case that needs a launch fails, naming the answer, on a provider
    whose acquire never answers; catches a case that reads a missing launch as
    a pass."""
    _broken_fails(
        _B_NEVER_ANSWERS,
        _IDEMPOTENT,
        "acquire_is_idempotent_on_the_acquire_id: an acquire the cloud has room for answers Unknown, not Accepted",
    )


def test_the_refusal_case_fails_on_a_provider_that_launches_instead() raises:
    """The refusal case fails, naming the constant it wanted, on a provider
    that launches where its cloud refused; catches a refusal that reads as a
    pass when the provider answers something else."""
    _broken_fails(
        _B_LAUNCHES_ON_EVERY_ACQUIRE,
        _REFUSED,
        "refused_codes_are_the_plain_constants: a refusal for Capacity answers Accepted",
    )


def test_the_release_case_fails_on_a_provider_that_answers_from_the_terminate() raises:
    """The release case fails on a provider that answers a release from the
    terminate call alone, one that still says terminating when the read after
    the terminate got no answer; catches a release that never reads back."""
    _broken_fails(
        _B_ANSWERS_FROM_TERMINATE,
        _RELEASE_READS_BACK,
        "release_terminates_then_reads_back: a release whose read after the terminate got no answer is Unknown",
    )


def test_the_other_schedulers_names_are_fixed() raises:
    """The scheduler and the acquire id of the foreign machine are the
    constants the cases and the rigs share; catches a rename that would let a
    rig make a machine no case looks for."""
    assert_equal(String(OTHER_SCHEDULER), "another-scheduler")
    assert_equal(String(FOREIGN_ACQUIRE), "foreign-acquire")


def main() raises:
    test_a_conformance_case_fails_on_a_provider_that_breaks_its_rule()
    test_a_case_fails_on_a_provider_whose_acquire_never_answers()
    test_the_refusal_case_fails_on_a_provider_that_launches_instead()
    test_the_release_case_fails_on_a_provider_that_answers_from_the_terminate()
    test_the_other_schedulers_names_are_fixed()
    print("test_conformance: PASS")
